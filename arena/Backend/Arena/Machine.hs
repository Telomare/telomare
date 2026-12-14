-- Experimental fixed-size payload heap for the graph backend.
module Backend.Arena.Machine
  ( Plan, prepare, prepareChecked, prepareScheduled, rootProgram, Layout(..), layout, Mode(..), Failure(..), Stats(..), execute, executeWithScratch, defaultWords
  , Actions(..), stepWith, Flat(..), flatten, fuelSlots, instructionCount, executeFlat
  , Arena, V, Context(Loading,Staging), work, cap, stack, marks, ordinary, address, left, right
  , inputCons, loadBank, saveBank, startBoundary, dispatchBoundary
  , dispatchWithin, pinState, reclaim, beginStep, counters, hostPair, hostSplit, addSizes
  , limitSweeps, indexCells, memoTable, clearMarks
  , Stage(..), flattenStaged
  , snapshotBoundary, primitive, tailV, frame, fuels
  , Pause(..), instrument, occupancy
  ) where

import Control.Monad (forM_,when,unless)
import Control.Monad.ST
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import qualified Control.Monad.State.Strict as State
import Data.Array.ST
import Data.Array.Base (unsafeRead, unsafeWrite)
import qualified Data.Array as Arr
import qualified Data.Array.Unboxed as U
import Data.Bits
import qualified Data.IntSet as S
import qualified Data.Map.Strict as M
import Data.STRef
import Data.Word
import Numeric.Natural
import Backend.Arena.Workspace (Failure(..),VM,Bank(..))
import qualified Backend.Arena.Workspace as W
import Core.Library
import Core.Value
import Backend.Arena.Graph (Graph,Op(..),Release(Reuse),lastUse,frameSize,valid)
import qualified Backend.Arena.Roots as R

-- Instructions retain site numbers, never the compiler's live sets.
data Block a = Block [(Int,Instruction)] a
data Instruction = Simple !Op !Int | Choice !Int !(Block Int) !(Block Int)
                 | Loop !Int !Int !Int !Int !(Block (Int,Int))
data Layout = Layout { slots :: !Int, sites :: !Int, distinct :: !Int,
                       bitmapBytes :: !Int, indexBytes :: !Int } deriving Show
data Plan = Plan { layout :: !Layout, table :: !(U.UArray Int Word8),
                   indices :: !(Maybe (U.UArray Int Word16)), code :: !(Block Int) }

-- Snd may decrement a large numeral. Every loop has a fuel safepoint.
safe :: Op -> Bool
safe Const = False
safe (LeftOf _) = False
safe _ = True

rootProgram :: Graph -> R.CodeBlock Int
rootProgram = R.programWith safe

encode :: R.CodeBlock a -> State.State (Int,[S.IntSet]) (Block a)
encode (R.CodeBlock ops out) = do
  result <- mapM convert ops
  pure (Block result out)
  where
    record roots = do
      (k,acc) <- State.get
      State.put (k+1,roots:acc)
      pure k
    convert (dst,i) = do
      instr <- case i of
        R.Do op roots -> Simple op <$> if safe op then record roots else pure (-1)
        R.If c yes no -> Choice c <$> encode yes <*> encode no
        R.Repeat n s p roots body -> Loop n s p <$> record roots <*> encode body
      pure (dst,instr)

-- Count the flat instructions before assigning Int program counters.
-- Each choice has a test and two moves. Loops have entry and back edge.
tapeLength :: Block a -> Integer
tapeLength (Block ops _) = foldl' count 0 ops
  where
    count k (_,Simple _ _) = k+1
    count k (_,Choice _ l r) = k+3+tapeLength l+tapeLength r
    count k (_,Loop _ _ _ _ b) = k+2+tapeLength b

-- Convenience entry point for standalone studies.
prepare :: Graph -> Plan
prepare = either (error . show) id . prepareChecked

-- Choose a flat bit table or intern equal rows with 16-bit row indices.
-- Include halt in the tape and allow a machine word per instruction
-- pointer. The maximum fuel depth is bounded by the tape length.
prepareChecked :: Graph -> Either Failure Plan
prepareChecked = fmap fst . prepareScheduled

-- Return the exact slot schedule consumed by root-map encoding. A caller
-- that only needs execution can discard it immediately.
prepareScheduled :: Graph -> Either Failure (Plan, Graph)
prepareScheduled g
  | not (valid g) = error "invalid SSA graph"
  | size <= 0 || size > maxBound `div` 8 = Left InvalidCapacity
  | (tapeLength body+1)*8 > limit || allocation > limit = Left InvalidCapacity
  | otherwise = Right (Plan info bits ids body, physical)
  where
    physical = lastUse Reuse g
    size = frameSize physical
    width = (size+7) `div` 8
    (body,(n,rev)) = State.runState (encode (rootProgram physical)) (0,[])
    rows = reverse rev
    dict = M.fromList (zip (M.keys (M.fromList [(r,()) | r <- rows])) [0::Int ..])
    d = M.size dict
    limit = toInteger (maxBound :: Int)
    direct = toInteger n * toInteger width
    packed = toInteger d * toInteger width + 2 * toInteger n
    shared = d <= 65536 && packed < direct
    allocation = if shared then packed else direct
    bytes = width * (if shared then d else n)
    info = Layout size n d bytes (if shared then 2*n else 0)
    ids | shared = Just (U.listArray (0,n-1) [fromIntegral (dict M.! r) | r <- rows])
        | otherwise = Nothing
    bits = U.listArray (0,bytes-1) (concatMap bitmap (if shared then M.keys dict else rows))
    bitmap r = [foldl' (\w b -> if S.member (8*j+b) r then setBit w b else w)
                     0 [0..7] | j <- [0..width-1]]

type V = Word64
data Mode = OnFull | EveryAllocation deriving Eq
data Stats = Stats { pairCells :: !Int, limbCells :: !Int, highWater :: !Int,
                     collections :: !Int, marked :: !Int, swept :: !Int,
                     maxPending :: !Int } deriving (Eq,Show)
-- Optional diagnostic hook. The caller supplies a monotonic clock.
data Pause = Pause { boundaryGC :: !Bool, elapsedNS :: !Word64, liveCells :: !Int,
                     sweepSlots :: !Int, rootTests :: !Int, mapBytes :: !Int } deriving Show
data Probe s = Probe (ST s Word64) (Pause -> ST s ())

-- Allocation changes several counters together. Keep them unboxed and
-- construct a Stats snapshot only when a caller asks for it.
data Meter = NextFree | InUse | Upper | Pairs | Limbs | Peak
           | Passes | Marks | Sweeps | Pending | Divisor | Remainder | ReverseBD deriving (Enum,Bounded)

-- newArena allocates exactly [0 .. fromEnum (maxBound :: Meter)].
-- Only an enumerated Meter can supply an offset, never an arena address.
{-# INLINE readMeter #-}
readMeter :: Arena s -> Meter -> ST s Int
readMeter a m = unsafeRead (meters a) (fromEnum m)

{-# INLINE setMeter #-}
setMeter :: Arena s -> Meter -> Int -> ST s ()
setMeter a m = unsafeWrite (meters a) (fromEnum m)

{-# INLINE adjust #-}
adjust :: Arena s -> Meter -> (Int -> Int) -> ST s ()
adjust a m f = readMeter a m >>= setMeter a m . f

data Arena s = Arena
  { work :: !(W.Work s), plan :: !Plan, cap :: !Int, mode :: !Mode
  , first :: !(STUArray s Int V), second :: !(STUArray s Int V)
  , marks :: !(STUArray s Int Word8), stack :: !(STUArray s Int V)
  , fuels :: !(STUArray s Int V), deepest :: !(STRef s Int)
  , frame :: !(STUArray s Int V), meters :: !(STUArray s Int Int), pinned :: !(STRef s (V,V))
  , limited :: !Bool
  , indexed :: !(Maybe (STUArray s Int Int,STUArray s Int V)), probe :: !(Maybe (Probe s)) }

-- 0..2^63-1 are immediate. Tags 10 and 11 address pairs and limbs.
pairTag,limbTag :: V
pairTag = bit 63
limbTag = bit 63 .|. bit 62

address :: V -> Int
address v = fromIntegral (v .&. (bit 62-1))

ordinary :: V -> Bool
ordinary v = v >= pairTag && v < limbTag

newArena :: Plan -> Mode -> Int -> Int -> Int -> ST s (Arena s)
newArena p m n wordsPerBank depth = do
  scratch <- W.new (2*wordsPerBank)
  let range = (1,n)
  links <- newArray range 0
  forM_ [1..n-1] $ \i -> writeArray links i (fromIntegral (i+1))
  counts <- newArray (0,fromEnum (maxBound :: Meter)) 0
  writeArray counts (fromEnum NextFree) (min 1 n)
  Arena scratch p n m <$> newArray range 0 <*> pure links <*> newArray range 0
    <*> newArray range 0 <*> newArray (0,depth-1) 0 <*> newSTRef 0
    <*> newArray (0,slots (layout p)-1) 0
    <*> pure counts <*> newSTRef (0,0) <*> pure False <*> pure Nothing <*> pure Nothing

-- A cell is enqueued only once. The worklist fits in cap entries even
-- when many parents share a child. No object moves during collection.
collect :: Arena s -> Int -> Int -> [V] -> ST s ()
collect a site active roots = do
  setMeter a Divisor 0
  start <- case probe a of
    Nothing -> pure 0
    Just (Probe clock _) -> clock
  when (site < 0) (clearMarks a)
  let p = plan a
      width = (slots (layout p)+7) `div` 8
      row = maybe site (\ids -> fromIntegral (ids U.! site)) (indices p)
  top <- newSTRef 0
  maximumTop <- newSTRef 0
  let push v = when (v >= pairTag) $ do
        let i = address v
        old <- readArray (marks a) i
        when (old == 0) $ do
          writeArray (marks a) i 1
          k <- readSTRef top
          writeArray (stack a) (k+1) v
          writeSTRef top (k+1)
          modifySTRef' maximumTop (max (k+1))
      visit !count = do
        k <- readSTRef top
        if k == 0 then pure count else do
          v <- readArray (stack a) k
          writeSTRef top (k-1)
          let i = address v
          when (ordinary v) (readArray (first a) i >>= push)
          readArray (second a) i >>= push
          visit (count+1)
  (old,count) <- readSTRef (pinned a)
  push old
  push count
  mapM_ push roots
  let scanFuel 0 = pure ()
      scanFuel k = do
        readArray (fuels a) (k-1) >>= push
        scanFuel (k-1)
  scanFuel active
  when (site >= 0) $ forM_ [0..width-1] $ \j -> do
    let bits = table p U.! (row*width+j)
        scan 0 = pure ()
        scan w = do
          readArray (frame a) (8*j+countTrailingZeros w) >>= push
          scan (w .&. (w-1))
    scan bits
  live <- visit 0
  depth <- readSTRef maximumTop
  upper <- activeRange a
  let recycle i = do
        link <- readMeter a NextFree
        writeArray (second a) i (fromIntegral link)
        setMeter a NextFree i
  case (indexed a,limited a) of
    (Just (addresses,_),False) -> do
      -- Compact only the index. Live cell addresses never change.
      let sweep !i !j
            | i > upper = when (j /= live) (error "arena index out of sync")
            | otherwise = do
                slot <- readArray addresses i
                keep <- readArray (marks a) slot
                if keep == 1 then do
                  writeArray (marks a) slot 0
                  writeArray addresses (j+1) slot
                  sweep (i+1) (j+1)
                else recycle slot >> sweep (i+1) j
      sweep 1 0
    (Nothing,False) -> do
      setMeter a NextFree 0
      forM_ [1..upper] $ \i -> do
        keep <- readArray (marks a) i
        if keep == 1 then writeArray (marks a) i 0 else recycle i
    (_,True) -> do
      -- All slots above upper are already linked in increasing order.
      -- Prepend holes from high to low, preserving that suffix even
      -- when the highest surviving address drops after a large step.
      setMeter a NextFree (if upper == cap a then 0 else upper+1)
      let sweep 0 !hi = setMeter a Upper hi
          sweep i !hi = do
            keep <- readArray (marks a) i
            if keep == 1 then do
              writeArray (marks a) i 0
              sweep (i-1) (max hi i)
            else recycle i >> sweep (i-1) hi
      sweep upper 0
  setMeter a InUse live
  adjust a Passes (+1)
  adjust a Marks (+live)
  adjust a Sweeps (+upper)
  adjust a Pending (max depth)
  forM_ (probe a) $ \(Probe clock record) -> do
    finish <- clock
    let bytes = if site < 0 then 0 else width
        slotsRead = sum [popCount (table p U.! (row*width+j)) | j <- [0..bytes-1]]
        tests = 2+length roots+active+slotsRead
    record $! Pause (site < 0) (finish-start) live upper tests bytes

instrument :: ST s Word64 -> (Pause -> ST s ()) -> Arena s -> Arena s
instrument clock record a = a {probe=Just (Probe clock record)}

occupancy :: Arena s -> ST s Int
occupancy a = readMeter a InUse

-- Loading never triggers tracing. The parser explicitly recycles replaced limbs.
data Context = Loading | Staging | At !Int !Int [V]

protect :: V -> Context -> Context
protect _ Loading = Loading
protect _ Staging = Staging
protect v (At pc depth roots) = At pc depth (v:roots)

{-# INLINE allocate #-}
allocate :: Arena s -> Context -> V -> V -> V -> VM s V
allocate a ctx tag x y = do
  before <- lift (readMeter a NextFree)
  case ctx of
    Staging -> pure ()
    Loading -> when (before == 0) (throwE InputTooLarge)
    At pc depth roots -> when (before == 0 || mode a == EveryAllocation) $
      lift (collect a pc depth (if tag == pairTag then x:y:roots else y:roots))
  i <- lift (readMeter a NextFree)
  when (i == 0) (throwE Exhausted)
  lift (installCell a i tag x y)
  pure (tag .|. fromIntegral i)

installCell :: Arena s -> Int -> V -> V -> V -> ST s ()
installCell a i tag x y = do
    link <- readArray (second a) i
    setMeter a NextFree (fromIntegral link)
    when (limited a) (adjust a Upper (max i))
    writeArray (first a) i x
    writeArray (second a) i y
    k <- readMeter a InUse
    setMeter a InUse (k+1)
    forM_ (indexed a) $ \(addresses,_) -> writeArray addresses (k+1) i
    adjust a (if tag == pairTag then Pairs else Limbs) (+1)
    adjust a Peak (max (k+1))

-- Each limb stores 64 payload bits and a link. Build from the low end.
-- Only the boundary adapters use Natural.
number :: Arena s -> Context -> Natural -> VM s V
number a ctx n | n < fromIntegral pairTag = pure (fromIntegral n)
               | otherwise = go n 0
  where
    go 0 !acc = pure acc
    go !k !acc = allocate a ctx limbTag (fromIntegral k) acc >>= go (shiftR k 64)

readNum :: Arena s -> V -> VM s Natural
readNum a v | v < pairTag = pure (fromIntegral v)
            | ordinary v = error "pair in numeral decoder"
            | otherwise = go 0 v
  where
    go !acc 0 = pure acc
    go !acc ptr = do
      w <- left a ptr
      next <- right a ptr
      go (shiftL acc 64 + fromIntegral w) next

{-# INLINE left #-}
{-# INLINE right #-}
left,right :: Arena s -> V -> VM s V
left a = lift . readArray (first a) . address
right a = lift . readArray (second a) . address

-- Read the chain without gathering a variable-length host list.
loadBank :: Arena s -> Bank -> V -> VM s ()
loadBank a r v
  | v < pairTag = W.load w r 1 (\x -> pure (x,0)) v
  | otherwise = do
      let count !n 0 = pure n
          count !n p = right a p >>= count (n+1)
      n <- count 0 v
      W.load w r n (\p -> (,) <$> left a p <*> right a p) v
  where w = work a

saveBank :: Arena s -> Context -> Bank -> VM s V
saveBank a ctx r = W.save (work a) r (allocate a ctx limbTag)

{-# INLINE word #-}
word :: Arena s -> Context -> Word64 -> VM s V
word a ctx n | n < pairTag = pure n
             | otherwise = allocate a ctx limbTag n 0

{-# INLINE cons #-}
cons :: Arena s -> Context -> V -> V -> VM s V
cons a ctx 0 y
  | y < pairTag = word a ctx (y+1)
  | y >= limbTag = do
      loadBank a A y
      W.increment (work a) A 1
      saveBank a ctx A
cons a ctx x y = allocate a ctx pairTag x y

{-# INLINE tailV #-}
tailV :: Arena s -> Context -> V -> VM s V
tailV a ctx v
  | ordinary v = right a v
  | v < pairTag = pure (v-min 1 v)
  | otherwise = wideTail a ctx v

-- Keep the chain transfer out of the inlined immediate and pair paths.
{-# NOINLINE wideTail #-}
wideTail :: Arena s -> Context -> V -> VM s V
wideTail a ctx v = W.predecessor (work a) next (allocate a ctx limbTag) v
  where next p = (,) <$> left a p <*> right a p

-- The ordinary prefix cannot exceed the cell capacity. Its length plus
-- an immediate always fits a Word64 under executeWithScratch's size guard.
spine :: Arena s -> V -> VM s (Word64,V)
spine a = go 0
  where
    go !n v | ordinary v = right a v >>= go (n+1)
            | otherwise = pure (n,v)

primitive :: Arena s -> Context -> Prim -> V -> VM s V
primitive a ctx op x = do
  let w = work a
      takeTail = not (ordinary x)
      fill r (k,t) = loadBank a r t >> when (k /= 0) (W.increment w r k)
      prepend k v
        | k > fromIntegral (cap a) = throwE Exhausted
        | otherwise = go k v
        where go 0 !z = pure z
              go n !z = allocate a ctx pairTag 0 z >>= go (n-1)
      -- A short drop should not traverse the unconsumed list.
      dropWord 0 v = pure v
      dropWord k v
        | ordinary v = right a v >>= dropWord (k-1)
        | v < pairTag = pure (v-min v k)
        | otherwise = do
            loadBank a A v
            W.load w B 1 (\x -> pure (x,0)) k
            W.subtractN w A B
            saveBank a ctx A
      skip 0 v = pure v
      skip k v = right a v >>= skip (k-1)
      -- Preserve a shared suffix when dropping exactly the ordinary prefix.
      suffix l prefix amount remainder = case amount of
        Just k | k <= prefix -> skip k l
        _ -> remainder
      answer q r = cons a ctx q r
  l <- if takeTail then pure 0 else left a x
  rb@(pb,tb) <- if takeTail then pure (0,x) else right a x >>= spine a
  let b = if takeTail then tb-min 1 tb else pb+tb
      smallB = tb < pairTag
      loadB = fill B rb >> when takeTail (W.decrement w B)
      wide la@(pa,_) = do
        fill A la
        loadB
        let save = saveBank a ctx
        case op of
          PAdd -> W.add w A B >> save A
          PMonus -> do
            k <- W.tiny w B
            suffix l pa k (W.subtractN w A B >> save A)
          PMul -> W.multiply w >> save C
          PLt -> do cmp <- W.compareN w A B
                    pure (if cmp == LT then 1 else 0)
          PEq -> do cmp <- W.compareN w A B
                    pure (if cmp == EQ then 1 else 0)
          PDivmod -> do
            cmp <- W.compareN w A B
            if cmp == LT then answer 0 l else do
              W.divide w
              -- A positive quotient drops at least one element. A pure
              -- numeral has no ordinary prefix that could survive the drop.
              r <- if pa == 0 then save D else do
                W.subtractN w A D
                k <- W.tiny w A
                suffix l pa k (save D)
              q <- saveBank a (protect r ctx) C
              answer q r
  case op of
    PAdd | smallB && b == 0 -> pure l
         | ordinary l -> if smallB then prepend b l else throwE Exhausted
    PMonus | smallB -> dropWord b l
    PDivmod | smallB && b == 0 -> answer 0 l
    _ -> do
      la@(pa,ta) <- spine a l
      let n = pa+ta
          dropN k rest = suffix l pa (Just k) (word a ctx rest)
      if not smallB || ta >= pairTag then wide la else case op of
        PAdd | n > maxBound-b -> wide la
             | otherwise -> word a ctx (n+b)
        PMonus -> dropN b (n-min n b)
        PMul | b /= 0 && n > maxBound `div` b -> wide la
             | otherwise -> word a ctx (n*b)
        PLt -> pure (if n < b then 1 else 0)
        PEq -> pure (if n == b then 1 else 0)
        PDivmod -> do
          let (q,r) = n `divMod` b
          z <- dropN (n-r) r
          k <- word a (protect z ctx) q
          answer k z


-- A continuing division may reuse B and D. Neither is touched by
-- projections, constructors or fuel decrements. Keys are weak: any
-- collection, new dispatch or general primitive invalidates the pair.
{-# NOINLINE consecutive #-}
consecutive :: Arena s -> Context -> V -> V -> VM s V
consecutive a ctx l r = do
  key <- lift (readMeter a Divisor)
  other <- lift (readMeter a Remainder)
  let w = work a
      hit = key == address l && other == address r
  lift (setMeter a Divisor 0)
  rev <- lift (readMeter a ReverseBD)
  let swapped = hit && rev /= 0
      (x,y) = if swapped then (D,B) else (B,D)
  unless hit (loadBank a B l >> loadBank a D r)
  cmp <- W.compareN w x y
  if cmp == LT then cons a ctx 0 l else do
      W.divideInPlace w x y
      lift (setMeter a ReverseBD (if swapped then 0 else 1))
      -- Publish the first key before allocating. Collection clears it
      -- even if the saved divisor's address is recycled during this call.
      lift (setMeter a Divisor (address r))
      t <- saveBank a ctx x
      lift (setMeter a Remainder (if t >= limbTag then address t else 0))
      q <- saveBank a (protect t ctx) C
      allocate a ctx pairTag q t

-- Handle two immediate operands without building a collection context
-- on the paths that only write a word into the destination slot.
{-# NOINLINE compute #-}
compute :: Arena s -> Int -> Int -> Int -> Prim -> Int -> VM s ()
compute a !site !depth !dst op !src = do
  x <- lift (readArray (frame a) src)
  let ctx = At site depth []
      put !v = lift (writeArray (frame a) dst v)
      general = lift (setMeter a Divisor 0) >> primitive a ctx op x >>= put
      small !l !r = case op of
        PAdd -> word a ctx (l+r) >>= put
        PMonus -> put (l-min l r)
        PMul | r /= 0 && l > maxBound `div` r -> general
             | otherwise -> word a ctx (l*r) >>= put
        PLt -> put (if l < r then 1 else 0)
        PEq -> put (if l == r then 1 else 0)
        PDivmod | l < r || r == 0 -> word a ctx (l+1) >>= put
                | otherwise -> case l `quotRem` r of
                    (!q,!t) -> allocate a ctx pairTag q t >>= put
  if ordinary x then do
    l <- left a x
    r <- right a x
    if l < pairTag && r < pairTag then small l r else case op of
      PDivmod | l >= limbTag && r >= limbTag -> consecutive a ctx l r >>= put
      _ -> general
  else if x < pairTag then small 0 (x-min x 1) else general

{-# INLINE simple #-}
simple :: Arena s -> Context -> Op -> VM s V
simple a ctx op = case op of
  Const -> pure 0
  LeftOf i -> do v <- get i
                 if ordinary v then left a v else pure 0
  RightOf i -> get i >>= tailV a ctx
  Cons i j -> do x <- get i
                 get j >>= cons a ctx x
  Apply p i -> get i >>= primitive a ctx p
  where get = lift . readArray (frame a)

-- The code array contains all continuations. Indices in the fuel array
-- are lexical loop depths. Choices and sequences need no dynamic slots.
type PC = Int
data Jump
  = MakePair !Int !Int !Int !Int !Int
  | GetLeft !Int !Int
  | GetRight !Int !Int !Int !Int
  | Compute !Int !Int !Prim !Int !Int
  | SetZero !Int
  | Test !Int !PC                 -- nonzero target
  | Move !Int !Int !PC            -- destination, source, join
  | Enter !Int !Int !Int !Int !Int !PC -- depth, fuel, state, parameter, destination, exit
  | Back !Int !Int !Int !Int !Int !Int !PC -- depth, flag, state, parameter, destination, site, body
  | Halt !Int
data Flat = Flat !Plan !Int !(Arr.Array PC Jump)

fuelSlots :: Flat -> Int
fuelSlots (Flat _ depth _) = depth

instructionCount :: Flat -> Int
instructionCount (Flat _ _ tape) = Arr.rangeSize (Arr.bounds tape)

-- Build the tape at preparation time, including both arms of every
-- choice. Forcing the jumps here avoids deferred compilation at dispatch.
flatten :: Plan -> Flat
flatten = fst . lowerPlan

-- The planner identifies the terminal choices. Lowering assigns their
-- test PCs while emitting the tape. No addresses enter portable reports.
data Stage a = Whole | Child | Fork !a !(Stage a) !(Stage a) deriving (Eq,Show)

flattenStaged :: Plan -> Stage () -> Either String (Flat,Stage Int)
flattenStaged p stage = do
  let (flat,link) = lowerPlan p
  route <- link stage
  pure (flat,route)

type Link = Int -> Stage () -> Either String (Stage PC)

lowerPlan :: Plan -> (Flat,Stage () -> Either String (Stage PC))
lowerPlan p =
  let b@(Block _ out) = code p
      (end,depth,emit,link) = lowerBlock 0 0 b
      jumps = emit [Halt out]
      tape = Arr.listArray (0,end) jumps
      metadata = p {code=Block [] out}
      flat = foldl' (\() j -> j `seq` ()) () jumps `seq` Flat metadata depth tape
  in (flat,link out)

-- Only a final choice returning the block result forwards its arms.
-- A later operation supersedes the link, including a repeat exit.
lowerBlock :: Int -> PC -> Block a -> (PC,Int,[Jump] -> [Jump],Link)
lowerBlock depth start (Block ops _) = foldl' step (start,depth,id,leaf) ops
  where
    leaf _ Whole = Right Whole
    leaf _ Child = Right Child
    leaf _ Fork{} = Left "unexpected terminal choice"
    step (!pc,!high,emit,_) (dst,ins) = case ins of
      Simple op site ->
        let jump = case op of
              Const -> SetZero dst
              LeftOf i -> GetLeft dst i
              RightOf i -> GetRight depth dst i site
              Cons i j -> MakePair depth dst i j site
              Apply p i -> Compute depth dst p i site
        in (pc+1,high,emit . (jump :),leaf)
      Choice c yes@(Block _ y) no@(Block _ n) ->
        let (left,dy,l,linkL) = lowerBlock depth (pc+1) yes
            (right,dn,r,linkR) = lowerBlock depth (left+1) no
            join = right+1
            link result stage
              | dst /= result = leaf result stage
              | Fork () a b <- stage = Fork pc <$> linkL y a <*> linkR n b
              | otherwise = Left "missing terminal choice"
        in (join,max high (max dy dn),emit . (Test c (left+1):) .
            l . (Move dst y join:) . r . (Move dst n join:),link)
      Loop fuel state arg site body@(Block _ (flag,z)) ->
        let (end,d,b,_) = lowerBlock (depth+1) (pc+1) body
        in (end+1,max high d,emit . (Enter depth fuel state arg dst (end+1):) .
            b . (Back depth flag z arg dst site (pc+1):),leaf)

dispatch :: Arena s -> Arr.Array PC Jump -> VM s Int
dispatch a tape = dispatchWith a tape Nothing

-- Only for bounded Back. With n >= 2 limbs and leading word >= 2,
-- fuel is at least 2*S where S = 2^(64*(n-1)). Each decrement costs
-- an instruction, so even maxBound :: Int decrements leave fuel above S.
-- An all-ones chain of the same width stays nonzero and the same size
-- too, even if subsequent collections force exact decrements. Only the
-- driver sees this new chain. Aliases still point at the original value.
-- Keep the scratch check and pop the same free slots in the same order.
-- If collection is possible the normal path must handle partial failure.
{-# NOINLINE bulkTail #-}
bulkTail :: Arena s -> Context -> V -> VM s V
bulkTail a ctx v = do
  top <- left a v
  rest <- right a v
  let slow = wideTail a ctx v
  if top < 2 || rest == 0 then slow else do
    let count !k 0 = pure k
        count !k p = right a p >>= count (k+1)
    n <- count 1 rest
    W.checkChain (work a) n
    used <- lift (readMeter a InUse)
    if n > cap a - used then slow else do
      free <- lift (readMeter a NextFree)
      let build !k !slot !hi !acc
            | k == 0 = do
                lift $ do
                  setMeter a NextFree slot
                  setMeter a InUse (used+n)
                  when (limited a) (adjust a Upper (max hi))
                  adjust a Limbs (+n)
                  adjust a Peak (max (used+n))
                pure acc
            | otherwise = do
                link <- lift $ do
                  nextFree <- readArray (second a) slot
                  writeArray (first a) slot maxBound
                  writeArray (second a) slot acc
                  pure (fromIntegral nextFree)
                build (k-1) link (max slot hi) (limbTag .|. fromIntegral slot)
      build n free 0 0

-- Each caller owns the instruction budget and the recursive driver.
-- Inline the shared instruction semantics into each driver's worker.
data Actions s e = Actions
  { simpleTick :: ExceptT e (ST s) ()
  , entering :: Int -> ExceptT e (ST s) ()
  , readLeft :: V -> ExceptT e (ST s) V
  , readRight :: Int -> Int -> V -> ExceptT e (ST s) V
  , makePair :: Int -> Int -> V -> V -> ExceptT e (ST s) V
  , intrinsic :: Int -> Int -> Int -> Prim -> Int -> ExceptT e (ST s) ()
  , decrement :: Int -> Int -> V -> V -> ExceptT e (ST s) V
  }

{-# INLINE stepWith #-}
stepWith :: Actions s e -> STUArray s Int V -> STUArray s Int V
         -> Arr.Array PC Jump -> (PC -> ExceptT e (ST s) Int)
         -> PC -> ExceptT e (ST s) Int
stepWith ops registers drivers tape go !pc = case tape Arr.! pc of
  Halt r -> simpleTick ops >> pure r
  SetZero dst -> simpleTick ops >> put dst 0 >> next
  GetLeft dst i -> do
    simpleTick ops
    v <- get i
    if ordinary v then readLeft ops v >>= put dst else put dst 0
    next
  GetRight d dst i site -> get i >>= readRight ops site d >>= put dst >> next
  MakePair d dst i j site -> do
    x <- get i
    y <- get j
    makePair ops site d x y >>= put dst
    next
  Compute d dst p i site -> intrinsic ops site d dst p i >> next
  Test c target -> do
    simpleTick ops
    v <- get c
    go (if v == 0 then pc+1 else target)
  Move dst src target -> simpleTick ops >> get src >>= put dst >> go target
  Enter d n s arg dst exit -> do
    simpleTick ops
    -- Both operands may alias the physical parameter or result slot.
    fuel <- get n
    state <- get s
    if fuel == 0 then put dst state >> go exit else do
      entering ops d
      save d fuel
      put arg state
      next
  Back d k z arg dst site target -> do
    flag <- get k
    state <- get z
    let leave = put dst state >> next
    if flag == 0 then simpleTick ops >> leave else do
      fuel <- lift (readArray drivers d)
      let resume !f = if f == 0 then leave else do
            save d f
            put arg state
            go target
      -- The immediate case neither allocates nor adds a width charge.
      if fuel < pairTag then simpleTick ops >> resume (fuel-1)
        else decrement ops site (d+1) state fuel >>= resume
  where
    next = go (pc+1)
    get = lift . readArray registers
    put i = lift . writeArray registers i
    save d v = lift (writeArray drivers d v)

dispatchWith :: Arena s -> Arr.Array PC Jump -> Maybe Int -> VM s Int
dispatchWith a tape limit = lift (setMeter a Divisor 0) >> drive (maybe (-1) id limit) 0
  where
    bounded = maybe False (>= 0) limit
    noIndex = case indexed a of
      Nothing -> True
      Just _ -> False
    actions = Actions (pure ()) (\d -> lift (modifySTRef' (deepest a) (max (d+1))))
      (left a) (\site d -> tailV a (At site d []))
      (\site d -> cons a (At site d [])) (compute a) back
    -- The old fuel and next state must survive a collecting decrement.
    -- Enter and Back store only nonzero active fuel.
    back site depth state fuel
      | fuel >= limbTag && mode a == OnFull && noIndex && bounded =
          bulkTail a (At site depth [state]) fuel
      | otherwise = tailV a (At site depth [state]) fuel
    drive 0 !_ = throwE InstructionLimit
    drive !remaining !pc = stepWith actions (frame a) (fuels a) tape
      (drive (if remaining < 0 then remaining else remaining-1)) pc

run :: Arena s -> [V] -> Block b -> VM s b
run a drivers (Block ops out) = mapM_ step ops >> pure out
  where
    get = lift . readArray (frame a)
    put i = lift . writeArray (frame a) i
    step (dst,instr) = do
      y <- case instr of
        Simple op site -> simple a (At site 0 drivers) op
        Choice c yes no -> do
          v <- get c
          run a drivers (if v == 0 then yes else no) >>= get
        Loop n s arg site body -> do
          let loop 0 !v = pure v
              loop !fuel !v = do
                put arg v
                (k,z) <- run a (fuel:drivers) body
                flag <- get k
                next <- get z
                if flag == 0 then pure next else do
                  fuel' <- tailV a (At site 0 (next:fuel:drivers)) fuel
                  loop fuel' next
          fuel <- get n
          get s >>= loop fuel
      put dst y

execute :: Mode -> Int -> Plan -> Val -> (Either Failure Val,Stats)
execute m n = executeWithScratch m n (defaultWords n)

-- One bank per input, plus two for quotient and remainder or product.
defaultWords :: Int -> Int
defaultWords n = 1 + max 1 (min n (maxBound `div` 32))

executeWithScratch :: Mode -> Int -> Int -> Plan -> Val -> (Either Failure Val,Stats)
executeWithScratch m n width p x = fst (evaluatePlan m n width p Nothing x)

-- Reject undersized control storage before loading any input. Only the
-- statically required prefix is reserved, even with a larger limit.
executeFlat :: Mode -> Int -> Int -> Int -> Flat -> Val -> ((Either Failure Val,Stats),Int)
executeFlat m n width limit (Flat p depth tape) x
  | limit < 0 = rejected InvalidCapacity
  | limit < depth = rejected ControlTooSmall
  | otherwise = evaluatePlan m n width p (Just (depth,tape)) x

rejected :: Failure -> ((Either Failure Val,Stats),Int)
rejected reason = ((Left reason,Stats 0 0 0 0 0 0 0),0)

evaluatePlan :: Mode -> Int -> Int -> Plan -> Maybe (Int,Arr.Array PC Jump)
             -> Val -> ((Either Failure Val,Stats),Int)
evaluatePlan m n width p flat x
  | n < 0 || n > maxBound `div` 8 || width < 0 || width > maxBound `div` 32 =
      rejected InvalidCapacity
  | otherwise = runST $ do
      a <- newArena p m n width (maybe 0 fst flat)
      let load (N k) = number a Loading k
          load (P l r) = do
            u <- load l
            load r >>= allocate a Loading pairTag u
          unload v | ordinary v = do
                       l <- left a v >>= unload
                       r <- right a v >>= unload
                       pure (P l r)
                   | otherwise = N <$> readNum a v
      result <- runExceptT $ do
        input <- load x
        lift (writeArray (frame a) 0 input)
        dst <- case flat of
          Nothing -> run a [] (code p)
          Just (_,tape) -> dispatch a tape
        lift (readArray (frame a) dst) >>= unload
      stats' <- counters a
      peak <- readSTRef (deepest a)
      pure ((result,stats'),peak)

-- Single-value streaming entry point. Keep arena addresses internal to
-- the boundary adapter and stop allocating once the result is available.
startBoundary :: Mode -> Int -> Int -> Flat -> VM s (Arena s)
startBoundary m n width (Flat p depth _)
  | n < 0 || n > maxBound `div` 8 || width < 1 || width > maxBound `div` 32 =
      throwE InvalidCapacity
  | otherwise = lift (newArena p m n width depth)

dispatchBoundary :: Flat -> Arena s -> V -> VM s (V,Stats,Int)
dispatchBoundary = dispatchWithin Nothing

dispatchWithin :: Maybe Int -> Flat -> Arena s -> V -> VM s (V,Stats,Int)
dispatchWithin limit (Flat _ _ tape) a x = do
  lift (writeArray (frame a) 0 x)
  dst <- dispatchWith a tape limit
  lift $ (,,) <$> readArray (frame a) dst <*> counters a <*> readSTRef (deepest a)

-- Parser-only ownership transfer. An unshared suffix leaves the parse
-- stack exactly once. A leading zero replaces a large numeral, so return
-- its old cells to the free list after copying the digits into scratch.
-- This would be unsound for a general graph value with other live aliases.
inputCons :: Arena s -> V -> V -> VM s V
inputCons a 0 suffix | suffix >= limbTag = do
  loadBank a A suffix
  W.increment (work a) A 1
  let release 0 = pure ()
      release ptr = do
        next <- right a ptr
        lift $ do
          headSlot <- readMeter a NextFree
          writeArray (second a) (address ptr) (fromIntegral headSlot)
          setMeter a NextFree (address ptr)
          forM_ (indexed a) $ \(addresses,_) -> do
            n <- readMeter a InUse
            -- Freshly parsed limbs are normally at the end in reverse
            -- release order. Swap with the last entry if necessary.
            let remove j = do
                  slot <- readArray addresses j
                  if slot == address ptr then readArray addresses n >>= writeArray addresses j
                    else remove (j-1)
            remove n
          adjust a InUse (subtract 1)
        release next
  release suffix
  saveBank a Loading A
inputCons a x y = cons a Loading x y

-- A host transaction retains the previous state and its exact annotation.
-- All collections during execution also trace this pair of host roots.
pinState :: Arena s -> (V,V) -> ST s ()
pinState a = writeSTRef (pinned a)

-- Outside dispatch there are no machine roots. Clear traversal metadata
-- even on a failed preflight before reusing the tracing worklist.
reclaim :: Arena s -> [V] -> ST s Int
reclaim a roots = do
  collect a (-1) 0 roots
  readMeter a InUse

beginStep :: Arena s -> ST s ()
beginStep a = do
  n <- readMeter a InUse
  forM_ [Pairs .. maxBound] $ \m -> setMeter a m 0
  setMeter a Peak n
  writeSTRef (deepest a) 0

counters :: Arena s -> ST s Stats
counters a = Stats <$> readMeter a Pairs <*> readMeter a Limbs <*> readMeter a Peak
                   <*> readMeter a Passes <*> readMeter a Marks <*> readMeter a Sweeps
                   <*> readMeter a Pending

-- No tracing during staging. The host may have temporary unregistered
-- references while constructing a boundary or memoizing its sizes.
hostPair :: Arena s -> V -> V -> VM s V
hostPair a = cons a Staging

hostSplit :: Arena s -> V -> VM s (V,V)
hostSplit a v
  | ordinary v = (,) <$> left a v <*> right a v
  | otherwise = (,) 0 <$> tailV a Staging v

addSizes :: Arena s -> V -> V -> VM s V
addSizes a l r
  | l < pairTag && r < pairTag && l+r+1 < pairTag = pure (l+r+1)
  | otherwise = do
      loadBank a A l
      loadBank a B r
      W.add (work a) A B
      W.increment (work a) A 1
      saveBank a Staging A

-- Enable only on a newly initialized arena with its original free list.
limitSweeps :: Arena s -> ST s (Arena s)
limitSweeps a = pure a {limited=True}

-- Alternative for sparse heaps. The two scratch tables used for sizes
-- and output lengths have disjoint lifetimes and share one allocation.
indexCells :: Arena s -> ST s (Arena s)
indexCells a = do
  addresses <- newArray (1,cap a) 0
  memo <- newArray (1,cap a) 0
  pure a {indexed=Just (addresses,memo)}

activeRange :: Arena s -> ST s Int
activeRange a = case indexed a of
  Just _ -> readMeter a InUse
  Nothing -> if limited a then readMeter a Upper else pure (cap a)

-- Copy a staged root without changing the live heap. Preserve addresses
-- and sharing. An indexed heap's active count is not an address bound.
-- The destination is private, unpinned, prefix-swept predictor scratch.
snapshotBoundary :: Arena s -> Arena s -> V -> VM s Int
snapshotBoundary src dst root = do
  pins <- lift (readSTRef (pinned dst))
  when (first src == first dst || not (limited dst) || pins /= (0,0)) (throwE InvalidCapacity)
  forM_ (indexed dst) (const (throwE InvalidCapacity))
  high <- lift $ case indexed src of
    Nothing -> activeRange src
    Just _ -> pure (cap src)
  when (high > cap dst) (throwE Exhausted)
  lift $ do
    -- Keep the prior prefix covered until reclaim has rebuilt its free
    -- list, even if a previous attempt was interrupted during the copy.
    previous <- activeRange dst
    setMeter dst Upper (max high previous)
    forM_ [1..high] $ \i -> do
      readArray (first src) i >>= writeArray (first dst) i
      readArray (second src) i >>= writeArray (second dst) i
    _ <- reclaim dst [root]
    beginStep dst
    pure high

memoTable :: Arena s -> ST s (STUArray s Int V)
memoTable a = case indexed a of
  Just (_,memo) -> pure memo
  Nothing -> do
    upper <- activeRange a
    newArray (1,upper) 0

clearMarks :: Arena s -> ST s ()
clearMarks a = do
  upper <- activeRange a
  case indexed a of
    Just (addresses,_) -> forM_ [1..upper] $ \j -> do
      i <- readArray addresses j
      writeArray (marks a) i 0
    Nothing -> forM_ [1..upper] $ \i -> writeArray (marks a) i 0

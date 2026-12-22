-- | Physical slot scheduling, precise GC safepoint root maps, and register promotion.
module Backend.X86.RegAlloc
  ( Loc(..), FuelLoc(..), Safepoint(..), SBlock(..), SInstr(..), STail(..)
  , CompiledPlan(..), preparePlan
  , callerSaved, calleeSavedAlloc
  ) where

import Backend.Arena.Workspace (Failure(..))
import Backend.X86.Encode (Reg(..))
import Backend.X86.IR
import Control.Monad.State.Strict
import Data.Bits (setBit)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (sortOn)
import qualified Data.Map.Strict as M
import Data.Ord (Down(..))
import Data.Word (Word8, Word16)

data Loc = InReg !Reg | InFrame !Int
  deriving (Eq, Ord, Show)

data FuelLoc = FuelInReg !Reg | FuelInMem !Int
  deriving (Eq, Ord, Show)

data Safepoint = Safepoint
  { spSite   :: !Int
  , spDepth  :: !Int         -- number of active fuels to trace (0..fuelSlots)
  , spRoots  :: !IS.IntSet   -- physical frame slots live BEFORE the slow call
  , spReload :: !IS.IntSet   -- physical frame slots live AFTER the slow call
  } deriving (Eq, Show)

data STail
  = STailDynamic !Int !Int !Safepoint              -- flagSlot, stateSlot, backTailSP
  | STailStop !Int                                 -- resultSlot
  | STailContinue ![Int] !PackTree !Safepoint !(Maybe Safepoint) !(Maybe Safepoint)
    -- nextStateSlots, exhaustPack, backTailSP, exhaustPackSP, exhaustExtraSP (for balanced 4-leaf)
  | STailChoose !Int !(SBlock STail) !(SBlock STail)
  deriving (Eq, Show)

data SInstr
  = SSimple !Int !XOp !(Maybe Safepoint)
  | SChoose ![Int] !Int !(SBlock [Int]) !(SBlock [Int])
  | SLoop
      { slDst          :: !Int
      , slDepth        :: !Int
      , slFuel         :: !Int
      , slInit         :: ![Int]
      , slInitPack     :: !PackTree
      , slInitPackSP   :: !(Maybe Safepoint)
      , slInitExtraSP  :: !(Maybe Safepoint)
      , slParams       :: ![Int]
      , slBody         :: !(SBlock STail)
      }
  deriving (Eq, Show)

data SBlock a = SBlock [SInstr] !a
  deriving (Eq, Show)

data CompiledPlan = CompiledPlan
  { cpSlots     :: !Int
  , cpSites     :: !Int
  , cpFuelSlots :: !Int
  , cpExtraSlot :: !(Maybe Int)
  , cpBitmap    :: ![Word8]
  , cpIndices   :: !(Maybe [Word16])
  , cpSlotLoc   :: !(IM.IntMap Loc)
  , cpFuelLoc   :: !(IM.IntMap FuelLoc)
  , cpBody      :: !(SBlock Int)
  } deriving (Show)

-- Allocatable registers: RBX is callee-saved (zero reload cost on cold calls).
calleeSavedAlloc :: [Reg]
calleeSavedAlloc = [RBX]

callerSaved :: [Reg]
callerSaved = [R8, R9, R10, R11, RSI, RDI]

allocPool :: [Reg]
allocPool = calleeSavedAlloc ++ callerSaved

--------------------------------------------------------------------------------
-- Step 1: Last-use physical slot scheduling (generalized from Backend.Arena.Graph)
--------------------------------------------------------------------------------

type Env = IM.IntMap Int
type Live = IS.IntSet

scheduleGraph :: XGraph -> XGraph
scheduleGraph g = snd (schedBlock (:[]) (\f -> f) g) (IM.singleton 0 0)

vacantMany :: Int -> Env -> [Int]
vacantMany k env = take k [n | n <- [0..], IS.notMember n used]
  where used = IS.fromList (IM.elems env)

reserve :: Env -> Env
reserve env = IM.fromList [(-1 - n, n) | n <- IM.elems env]

schedBlock :: (a -> [Ref]) -> ((Ref -> Ref) -> a -> a) -> XBlock a -> (Live, Env -> XBlock a)
schedBlock roots rename (XBlock ops out) = foldr plan finish ops
  where
    finish = (IS.fromList (roots out), \e -> XBlock [] (rename (e IM.!) out))
    plan (ds, ins) (after, rest) = (IS.union through needed, build)
      where
        through = foldl' (flip IS.delete) after ds
        (needed, lowerIns) = prepInstr ds ins
        build env =
          let keep = IM.union (IM.restrictKeys env through) (fst (IM.split 0 env))
              dsts = vacantMany (length ds) keep
              ins' = lowerIns env keep dsts
              envNext = foldl' (\e (r, s) -> IM.insert r s e) keep (zip ds dsts)
              XBlock more ans = rest envNext
          in XBlock ((dsts, ins') : more) ans

schedTailBlock :: XBlock XLoopTail -> (Live, Env -> XBlock XLoopTail)
schedTailBlock (XBlock ops tl) =
  let (tailLive, buildTail) = schedTail tl
      finish = (tailLive, \e -> XBlock [] (buildTail e))
      plan (ds, ins) (after, rest) = (IS.union through needed, build)
        where
          through = foldl' (flip IS.delete) after ds
          (needed, lowerIns) = prepInstr ds ins
          build env =
            let keep = IM.union (IM.restrictKeys env through) (fst (IM.split 0 env))
                dsts = vacantMany (length ds) keep
                ins' = lowerIns env keep dsts
                envNext = foldl' (\e (r, s) -> IM.insert r s e) keep (zip ds dsts)
                XBlock more ans = rest envNext
            in XBlock ((dsts, ins') : more) ans
  in foldr plan finish ops

schedTail :: XLoopTail -> (Live, Env -> XLoopTail)
schedTail tl = case tl of
  XTailDynamic fl st -> (IS.fromList [fl, st], \e -> XTailDynamic (e IM.! fl) (e IM.! st))
  XTailStop r -> (IS.singleton r, \e -> XTailStop (e IM.! r))
  XTailContinue vs pk ->
    ( IS.fromList (vs ++ packUses pk)
    , \e -> XTailContinue (map (e IM.!) vs) (mapPack (e IM.!) pk)
    )
  XTailChoose c l r ->
    let (ll, bl) = schedTailBlock l
        (rl, br) = schedTailBlock r
    in ( IS.insert c (IS.union ll rl)
       , \e ->
           let res = reserve (fst (IM.split 0 e))
               arm needed b = b (IM.union (IM.restrictKeys e needed) res)
           in XTailChoose (e IM.! c) (arm ll bl) (arm rl br)
       )

mapPack :: (Ref -> Ref) -> PackTree -> PackTree
mapPack f (PLeaf r)   = PLeaf (f r)
mapPack f (PCons a b) = PCons (mapPack f a) (mapPack f b)

prepInstr :: [Ref] -> XInstr -> (Live, Env -> Env -> [Int] -> XInstr)
prepInstr _ (XSimple op) = (IS.fromList (xopUses op), \env _ _ -> XSimple (mapOp (env IM.!) op))
  where
    mapOp f o = case o of
      XImm k       -> XImm k
      XCopy a      -> XCopy (f a)
      XLeft a      -> XLeft (f a)
      XRight a     -> XRight (f a)
      XCons a b    -> XCons (f a) (f b)
      XConsNZ a b  -> XConsNZ (f a) (f b)
      XSucc a      -> XSucc (f a)
      XCall t a    -> XCall t (f a)
      XPrim1 p a   -> XPrim1 p (f a)
      XPrim2 p a b -> XPrim2 p (f a) (f b)
prepInstr _ (XChoose c l r) = (IS.insert c (IS.union ll rl), lowerOp)
  where
    (ll, yes) = schedBlock id map l
    (rl, no)  = schedBlock id map r
    lowerOp env keep _ =
      let arm needed b =
            let entry = IM.union keep (IM.restrictKeys env needed)
            in b (IM.union entry (reserve keep))
      in XChoose (env IM.! c) (arm ll yes) (arm rl no)
prepInstr _ (XLoop fuel inits initPk ps body) =
  (IS.unions [IS.singleton fuel, IS.fromList inits, IS.fromList (packUses initPk), captures], lowerOp)
  where
    (inputs, buildBody) = schedTailBlock body
    captures = foldl' (flip IS.delete) inputs ps
    lowerOp env keep _ =
      let pinned = IM.union keep (IM.restrictKeys env captures)
          paramSlots = vacantMany (length ps) pinned
          bodyEnv = foldl' (\e (p, s) -> IM.insert p s e) (IM.union pinned (reserve pinned)) (zip ps paramSlots)
          body' = buildBody bodyEnv
      in XLoop (env IM.! fuel) (map (env IM.!) inits) (mapPack (env IM.!) initPk) paramSlots body'

--------------------------------------------------------------------------------
-- Step 2: Precise GC safepoint root maps & bitmap encoding
--------------------------------------------------------------------------------

type Roots = IS.IntSet

data RState = RState
  { rsNextSite :: !Int
  , rsRows     :: ![Roots]
  , rsMaxDepth :: !Int
  }

recordSite :: Int -> Roots -> Roots -> State RState Safepoint
recordSite depth roots reload = do
  st <- get
  let k = rsNextSite st
  put st { rsNextSite = k + 1, rsRows = roots : rsRows st }
  pure (Safepoint k depth roots reload)

noteDepth :: Int -> State RState ()
noteDepth d = modify' (\s -> s { rsMaxDepth = max (rsMaxDepth s) d })

-- Balanced 4-leaf PackTree (PCons (PCons _ _) (PCons _ _)) needs an extra safepoint
-- that protects dst (which holds the materialized left pair while right is built).
needsExtraPackSP :: PackTree -> Bool
needsExtraPackSP (PCons (PCons _ _) (PCons _ _)) = True
needsExtraPackSP _ = False

annotateBlock :: Int -> Int -> (a -> [Int]) -> XBlock a -> (Roots, Roots -> State RState (SBlock a))
annotateBlock extraSlot depth outRoots (XBlock ops out) =
  foldr plan (IS.fromList (outRoots out), \_ -> pure (SBlock [] out)) ops
  where
    plan (ds, ins) (after, rest) = (before, build)
      where
        through = foldl' (flip IS.delete) after ds
        (needed, emitIns) = case ins of
          XSimple op ->
            let dst = head ds
                u = IS.fromList (xopUses op)
            in (u, \outer -> do
                  let liveAfter = IS.union outer through
                      liveBefore = IS.union liveAfter u
                  mSp <- if xopSafe op
                           then Just <$> recordSite depth liveBefore liveAfter
                           else pure Nothing
                  pure (SSimple dst op mSp))
          XChoose c l r ->
            let (lu, bl) = annotateBlock extraSlot depth id l
                (ru, br) = annotateBlock extraSlot depth id r
            in (IS.insert c (IS.union lu ru), \outer -> do
                  let keep = IS.union through outer
                  l' <- bl keep
                  r' <- br keep
                  pure (SChoose ds c l' r'))
          XLoop fuel inits initPk ps body ->
            let dst = head ds
                (bLive, buildBody) = annotateTailBlock extraSlot (depth + 1) body
                pinned = foldl' (flip IS.delete) bLive ps
                used = IS.unions [IS.singleton fuel, IS.fromList inits, IS.fromList (packUses initPk), pinned]
            in (used, \outer -> do
                  noteDepth (depth + 1)
                  let afterLoop = IS.union through outer
                      keepInside = IS.union pinned afterLoop
                  initSP <- if packSafe initPk
                              then Just <$> recordSite depth (IS.union afterLoop (IS.fromList (packUses initPk))) afterLoop
                              else pure Nothing
                  initExtraSP <- if needsExtraPackSP initPk
                                   then Just <$> recordSite depth (IS.insert extraSlot (IS.union afterLoop (IS.fromList (packUses initPk)))) (IS.union afterLoop (IS.fromList (packUses initPk)))
                                   else pure Nothing
                  body' <- buildBody afterLoop keepInside
                  pure (SLoop dst depth fuel inits initPk initSP initExtraSP ps body'))
        before = IS.union through needed
        build outer = do
          sIns <- emitIns outer
          SBlock more res <- rest outer
          pure (SBlock (sIns : more) res)

annotateTailBlock
  :: Int -> Int -> XBlock XLoopTail
  -> (Roots, Roots -> Roots -> State RState (SBlock STail))
annotateTailBlock extraSlot depth (XBlock ops tl) =
  let (tLive, buildTail) = annotateTail extraSlot depth tl
      finish = (tLive, \afterLoop keepInside -> SBlock [] <$> buildTail afterLoop keepInside)
      plan (ds, ins) (after, rest) = (before, build)
        where
          through = foldl' (flip IS.delete) after ds
          (needed, emitIns) = case ins of
            XSimple op ->
              let dst = head ds
                  u = IS.fromList (xopUses op)
              in (u, \keepInside -> do
                    let liveAfter = IS.union keepInside through
                        liveBefore = IS.union liveAfter u
                    mSp <- if xopSafe op
                             then Just <$> recordSite depth liveBefore liveAfter
                             else pure Nothing
                    pure (SSimple dst op mSp))
            XChoose c l r ->
              let (lu, bl) = annotateBlock extraSlot depth id l
                  (ru, br) = annotateBlock extraSlot depth id r
              in (IS.insert c (IS.union lu ru), \keepInside -> do
                    let keep = IS.union through keepInside
                    l' <- bl keep
                    r' <- br keep
                    pure (SChoose ds c l' r'))
            XLoop fuel inits initPk ps body ->
              let dst = head ds
                  (bLive, buildBody) = annotateTailBlock extraSlot (depth + 1) body
                  pinned = foldl' (flip IS.delete) bLive ps
                  used = IS.unions [IS.singleton fuel, IS.fromList inits, IS.fromList (packUses initPk), pinned]
              in (used, \keepInside -> do
                    noteDepth (depth + 1)
                    let afterLoop = IS.union through keepInside
                        keepIn = IS.union pinned afterLoop
                    initSP <- if packSafe initPk
                                then Just <$> recordSite depth (IS.union afterLoop (IS.fromList (packUses initPk))) afterLoop
                                else pure Nothing
                    initExtraSP <- if needsExtraPackSP initPk
                                     then Just <$> recordSite depth (IS.insert extraSlot (IS.union afterLoop (IS.fromList (packUses initPk)))) (IS.union afterLoop (IS.fromList (packUses initPk)))
                                     else pure Nothing
                    body' <- buildBody afterLoop keepIn
                    pure (SLoop dst depth fuel inits initPk initSP initExtraSP ps body'))
          before = IS.union through needed
          build afterLoop keepInside = do
            sIns <- emitIns keepInside
            SBlock more res <- rest afterLoop keepInside
            pure (SBlock (sIns : more) res)
  in foldr plan finish ops

annotateTail
  :: Int -> Int -> XLoopTail
  -> (Roots, Roots -> Roots -> State RState STail)
annotateTail extraSlot depth tl = case tl of
  XTailStop r ->
    (IS.singleton r, \_ _ -> pure (STailStop r))
  XTailDynamic fl st ->
    (IS.fromList [fl, st], \_ keepInside -> do
      let live = IS.insert st keepInside
      sp <- recordSite depth live live
      pure (STailDynamic fl st sp))
  XTailContinue vs pk ->
    (IS.fromList (vs ++ packUses pk), \afterLoop keepInside -> do
      let backLive = IS.unions [keepInside, IS.fromList vs, IS.fromList (packUses pk)]
      backSP <- recordSite depth backLive backLive
      exhSP <- if packSafe pk
                 then Just <$> recordSite (depth - 1) (IS.union afterLoop (IS.fromList (packUses pk))) afterLoop
                 else pure Nothing
      exhExtraSP <- if needsExtraPackSP pk
                      then Just <$> recordSite (depth - 1) (IS.insert extraSlot (IS.union afterLoop (IS.fromList (packUses pk)))) (IS.union afterLoop (IS.fromList (packUses pk)))
                      else pure Nothing
      pure (STailContinue vs pk backSP exhSP exhExtraSP))
  XTailChoose c l r ->
    let (lu, bl) = annotateTailBlock extraSlot depth l
        (ru, br) = annotateTailBlock extraSlot depth r
    in (IS.insert c (IS.union lu ru), \afterLoop keepInside -> do
          l' <- bl afterLoop keepInside
          r' <- br afterLoop keepInside
          pure (STailChoose c l' r'))

--------------------------------------------------------------------------------
-- Step 3: Weighted register promotion for physical slots & loop fuels
--------------------------------------------------------------------------------

data RegCand = CandSlot !Int | CandFuel !Int
  deriving (Eq, Ord, Show)

weightAt :: Int -> Int
weightAt d = 10 ^ min d 5

scoreBlock :: Int -> SBlock [Int] -> M.Map RegCand Int -> M.Map RegCand Int
scoreBlock d (SBlock ops outs) m0 =
  let m1 = foldl' (scoreInstr d) m0 ops
  in foldl' (\acc s -> addScore (CandSlot s) (weightAt d) acc) m1 outs

scoreTailBlock :: Int -> SBlock STail -> M.Map RegCand Int -> M.Map RegCand Int
scoreTailBlock d (SBlock ops tl) m0 =
  let m1 = foldl' (scoreInstr d) m0 ops
  in scoreTail d tl m1

scoreTail :: Int -> STail -> M.Map RegCand Int -> M.Map RegCand Int
scoreTail d tl m = case tl of
  STailStop r -> addScore (CandSlot r) (weightAt d) m
  STailDynamic fl st _ ->
    addScore (CandSlot fl) (weightAt d) (addScore (CandSlot st) (weightAt d) m)
  STailContinue vs _ _ _ _ ->
    foldl' (\acc s -> addScore (CandSlot s) (weightAt d) acc) m vs
  STailChoose c l r ->
    scoreTailBlock d r (scoreTailBlock d l (addScore (CandSlot c) (weightAt d) m))

scoreInstr :: Int -> M.Map RegCand Int -> SInstr -> M.Map RegCand Int
scoreInstr d m ins = case ins of
  SSimple dst op _ ->
    let w = weightAt d
        m1 = addScore (CandSlot dst) w m
    in foldl' (\acc s -> addScore (CandSlot s) w acc) m1 (xopUses op)
  SChoose ds c l r ->
    let w = weightAt d
        m1 = foldl' (\acc s -> addScore (CandSlot s) w acc) (addScore (CandSlot c) w m) ds
    in scoreBlock d r (scoreBlock d l m1)
  SLoop dst ld fuel inits _ _ _ ps body ->
    let w = weightAt d
        wIn = weightAt (d + 1)
        m1 = addScore (CandSlot dst) w
           $ addScore (CandSlot fuel) w
           $ addScore (CandFuel ld) (wIn * 2)
           $ foldl' (\acc s -> addScore (CandSlot s) w acc) m inits
        m2 = foldl' (\acc s -> addScore (CandSlot s) wIn acc) m1 ps
    in scoreTailBlock (d + 1) body m2

addScore :: RegCand -> Int -> M.Map RegCand Int -> M.Map RegCand Int
addScore k v = M.insertWith (+) k v

assignRegs :: Int -> Int -> SBlock Int -> (IM.IntMap Loc, IM.IntMap FuelLoc)
assignRegs numSlots numFuels (SBlock ops out) =
  let scores = scoreBlock 0 (SBlock ops [out]) (M.singleton (CandSlot 0) 1)
      ranked = map fst (sortOn (Down . snd) (M.toList scores))
      promoted = zip ranked allocPool
      slotMap0 = IM.fromList [(s, InFrame s) | s <- [0 .. numSlots - 1]]
      fuelMap0 = IM.fromList [(f, FuelInMem f) | f <- [0 .. numFuels - 1]]
      apply (sm, fm) (CandSlot s, r) = (IM.insert s (InReg r) sm, fm)
      apply (sm, fm) (CandFuel f, r) = (sm, IM.insert f (FuelInReg r) fm)
  in foldl' apply (slotMap0, fuelMap0) promoted

--------------------------------------------------------------------------------
-- Top-level preparation
--------------------------------------------------------------------------------

preparePlan :: XGraph -> Either Failure CompiledPlan
preparePlan g
  | not (validXGraph g) = error "invalid x86 SSA graph"
  | numSlots <= 0 || numSlots > maxBound `div` 8 = Left InvalidCapacity
  | allocation > lim = Left InvalidCapacity
  | otherwise = Right CompiledPlan
      { cpSlots     = numSlots
      , cpSites     = nSites
      , cpFuelSlots = maxDepth
      , cpExtraSlot = mExtra
      , cpBitmap    = bits
      , cpIndices   = mIds
      , cpSlotLoc   = slotLocs
      , cpFuelLoc   = fuelLocs
      , cpBody      = body
      }
  where
    scheduled = scheduleGraph g
    baseSlots = maxRef scheduled + 1
    hasExtra = graphNeedsExtra scheduled
    mExtra = if hasExtra then Just baseSlots else Nothing
    numSlots = if hasExtra then baseSlots + 1 else baseSlots
    (body, RState nSites revRows maxDepth) =
      runState (snd (annotateBlock baseSlots 0 (:[]) scheduled) IS.empty) (RState 0 [] 0)
    rows = reverse revRows
    width = (numSlots + 7) `div` 8
    dict = M.fromList (zip (M.keys (M.fromList [(r, ()) | r <- rows])) [0 :: Int ..])
    d = M.size dict
    lim = toInteger (maxBound :: Int)
    direct = toInteger nSites * toInteger width
    packed = toInteger d * toInteger width + 2 * toInteger nSites
    shared = d <= 65536 && packed < direct
    allocation = if shared then packed else direct
    mIds | shared    = Just [fromIntegral (dict M.! r) | r <- rows]
         | otherwise = Nothing
    bitmapRow r =
      [ foldl' (\w b -> if IS.member (8 * j + b) r then setBit w b else w) (0 :: Word8) [0..7]
      | j <- [0 .. width - 1]
      ]
    bits = concatMap bitmapRow (if shared then M.keys dict else rows)
    (slotLocs, fuelLocs) = assignRegs baseSlots maxDepth body

graphNeedsExtra :: XBlock a -> Bool
graphNeedsExtra (XBlock ops _) = any (insNeedsExtra . snd) ops
  where
    insNeedsExtra (XSimple _) = False
    insNeedsExtra (XChoose _ l r) = graphNeedsExtra l || graphNeedsExtra r
    insNeedsExtra (XLoop _ _ pk _ b) = needsExtraPackSP pk || tailBlockNeedsExtra b
    tailBlockNeedsExtra (XBlock bops tl) = any (insNeedsExtra . snd) bops || tailNeedsExtra tl
    tailNeedsExtra (XTailContinue _ pk) = needsExtraPackSP pk
    tailNeedsExtra (XTailChoose _ l r) = tailBlockNeedsExtra l || tailBlockNeedsExtra r
    tailNeedsExtra _ = False

-- One UTF-8 value in, one canonical ASCII value out. The callbacks do
-- not have to retain either the input or the serialized result.
module Backend.Arena.Boundary (Limits(..),Report(..),stream,Heap,Host,parse,vm,st,writeValue,
                               Parser,newParser,parseWith) where

import Backend.Arena.Machine
import Control.Monad (when,unless)
import Control.Monad.ST (RealWorld,ST,stToIO)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Data.Array.IO
import Data.Array.ST (STUArray)
import Data.Bits
import Data.Char (isDigit,isSpace,ord,chr)
import Data.Word
import qualified Backend.Arena.Workspace as W

type Heap = Arena RealWorld
type Host = ExceptT Failure IO

data Limits = Limits { cells :: !Int, bankWords :: !Int, inputBytes :: !Int,
                       parseSlots :: !Int, outputBytes :: !Int } deriving Show
data Report = Report { consumed :: !Int, parserPeak :: !Int, emitted :: !Int,
                       visitedPairs :: !Int, arenaStats :: !Stats, activeFuel :: !Int }
  deriving Show

vm :: W.VM RealWorld a -> Host a
vm = ExceptT . stToIO . runExceptT

st :: ST RealWorld a -> Host a
st = lift . stToIO

data Phase = Want | Done | Decimal !Word64 | WideDecimal !Word64 !Word64 !Word64 | Quoted | Escaped

data Parser = Parser !Limits !(IOUArray Int Word8) !(IOUArray Int Word64)

newParser :: Limits -> Host Parser
newParser limits = do
  let bounds = (0,parseSlots limits-1)
  lift (Parser limits <$> newArray bounds 0 <*> newArray bounds 0)

parse :: Heap -> Limits -> IO (Maybe Char) -> Host (V,Int,Int)
parse a limits source = newParser limits >>= \p -> parseWith p a source

-- Stack entries are open delimiters or completed values. On close, fold
-- the values right-to-left directly into the arena. No tree of tokens.
-- Each call starts at depth zero. Push writes both arrays before making
-- a slot visible, so stale addresses after rollback are never roots.
parseWith :: Parser -> Heap -> IO (Maybe Char) -> Host (V,Int,Int)
parseWith (Parser limits kinds values) a source = do
  let n = parseSlots limits
      push !d tag v = do
        when (d == n) (throwE ParseStackFull)
        lift (writeArray kinds d (fromIntegral (ord tag)) >> writeArray values d v)
      finishWide d factor chunk = do
        when (factor > 1) (vm (W.appendDecimal (work a) factor chunk) >> pure ())
        v <- vm (saveBank a Loading W.A)
        push d 'v' v
      close !d end = do
        let walk 0 _ _ = throwE InvalidSyntax
            walk i first !acc = do
              tag <- chr . fromIntegral <$> lift (readArray kinds (i-1))
              if tag == 'v' then do
                v <- lift (readArray values (i-1))
                acc' <- if first && end == ')' then pure v else vm (inputCons a v acc)
                walk (i-1) False acc'
              else do
                unless (tag == end) (throwE InvalidSyntax)
                push (i-1) 'v' acc
                pure i
        walk d True 0
      digit c = fromIntegral (ord c-48)
      flush factor chunk = do
        limit <- vm (W.appendDecimal (work a) factor chunk)
        pure (WideDecimal limit 1 0)
      width c | c <= '\x7f' = 1
              | c <= '\x7ff' = 2
              | c <= '\xffff' = 3
              | otherwise = 4
      step !bytes !peak !d phase = do
        next <- lift source
        case next of
          Nothing -> do
            count <- case phase of
              Decimal v -> push d 'v' v >> pure (d+1)
              WideDecimal _ factor chunk -> finishWide d factor chunk >> pure (d+1)
              Done -> pure d
              _ -> throwE InvalidSyntax
            unless (count == 1) (throwE InvalidSyntax)
            v <- lift (readArray values 0)
            pure (v,bytes,max peak count)
          Just c -> do
            let k = width c
            when (k > inputBytes limits-bytes) (throwE InputLimit)
            let more i = step (bytes+k) (max peak i) i
                enclose i = close i c >>= \j -> more j Done
                quoted x = push d 'v' (fromIntegral (ord x)) >> more (d+1) Quoted
                after i high
                  | isSpace c = step (bytes+k) high i Done
                  | c == ',' && i > 1 = step (bytes+k) high i Want
                  | c == ')' || c == ']' = close i c >>= \j -> step (bytes+k) high j Done
                  | otherwise = throwE InvalidSyntax
            case phase of
              Decimal v
                | not (isDigit c) -> push d 'v' v >> after (d+1) (max peak (d+1))
                -- Test before multiplying. The first digit that would
                -- reach the tag bit goes through checked bank arithmetic.
                | v <= (bit 63 - 1 - digit c) `quot` 10 -> more d (Decimal (10*v + digit c))
                | otherwise -> vm (loadBank a W.A v) >> flush 10 (digit c) >>= more d
              WideDecimal limit factor chunk
                | not (isDigit c) -> finishWide d factor chunk >> after (d+1) (max peak (d+1))
                | otherwise ->
                    let f = factor*10
                        value = chunk*10 + digit c
                    in if f == limit then flush f value >>= more d
                       else more d (WideDecimal limit f value)
              Done -> after d peak
              Escaped -> quoted (if c == 'n' then '\n' else c)
              Quoted | c == '"' -> enclose d
                     | c == '\\' -> more d Escaped
                     | otherwise -> quoted c
              Want | isSpace c -> more d Want
                   | isDigit c -> more d (Decimal (digit c))
                   | c == '(' -> push d ')' 0 >> more (d+1) Want
                   | c == '[' -> push d ']' 0 >> more (d+1) Want
                   | c == '"' -> push d '"' 0 >> more (d+1) Quoted
                   | c == ')' || c == ']' -> enclose d
                   | otherwise -> throwE InvalidSyntax
  step 0 0 0 Want

-- Conversion consumes A and writes the digits in reverse order. A bank of
-- W words contains at most 20W decimal digits. No output digits escape
-- before the complete size check has succeeded.
type Digits = STUArray RealWorld Int Word8

decimal :: Heap -> Digits -> V -> Host Int
decimal a buf v = vm (loadBank a W.A v) >> decimalLoaded a buf

decimalLoaded :: Heap -> Digits -> Host Int
decimalLoaded a buf = vm $ do
  let go !i = do
        (chunk,final) <- W.popDecimal (work a)
        -- Lower groups occupy exactly nine places, including zeroes.
        let emit j x = do
              let (q,d) = x `quotRem` 10
              lift (writeArray buf j (fromIntegral d))
              if final && q == 0 then pure (j+1)
              else if j == i+8 then go (j+1)
              else emit (j+1) q
        emit i chunk
  go 0

decimalLength :: Word64 -> Int
decimalLength = count 1
  where
    count !k v | v < 10 = k
               | otherwise = count (k+1) (v `quot` 10)

-- At most 19 digits. Only call after checking the entire output budget.
emitSmall :: (Char -> IO ()) -> Word64 -> IO ()
emitSmall sink v = do
  let (q,r) = v `quotRem` 10
  when (q /= 0) (emitSmall sink q)
  sink (chr (48+fromIntegral r))

-- Reuse the idle GC worklist and marks. After dispatch no arena allocation
-- can occur. Marks 1 and 2 describe pending children, 3 is a tuple spine,
-- 4 is a spine ending in zero. A singleton list prints as a tuple.
measure :: Heap -> Digits -> Int -> V -> Host (Int,Int)
measure a buf budget root = do
  lengths <- st (memoTable a)
  let mark v = st (readArray (marks a) (address v))
      add x y | y > budget-x = throwE OutputLimit
              | otherwise = pure (x+y)
      bytes v | ordinary v = fromIntegral <$> st (readArray lengths (address v))
              | v >= bit 63 = decimal a buf v >>= add 0
              | otherwise = add 0 (decimalLength v)
      visit !depth !seen v
        | not (ordinary v) = resume depth seen
        | otherwise = do
            status <- mark v
            if status >= 3 then resume depth seen else do
              st (writeArray (stack a) (depth+1) v)
              st (writeArray (marks a) (address v) 1)
              vm (left a v) >>= visit (depth+1) (seen+1)
      resume 0 seen = do
        size <- bytes root
        pure (size,seen)
      resume !depth !seen = do
        v <- st (readArray (stack a) depth)
        status <- mark v
        b <- vm (right a v)
        if status == 1 then do
          st (writeArray (marks a) (address v) 2)
          visit depth seen b
        else do
          x <- vm (left a v) >>= bytes
          y <- bytes b
          list <- if ordinary b then (==4) <$> mark b else pure (b == 0)
          singleton <- if ordinary b then (==0) <$> vm (right a b) else pure False
          -- When a singleton becomes the suffix of a list, omit its ", 0".
          total <- if singleton then add (x-1) y
                   else add x y >>= add (if ordinary b then 2 else 4)
          st (writeArray lengths (address v) (fromIntegral total))
          st (writeArray (marks a) (address v) (if list then 4 else 3))
          resume (depth-1) seen
  visit 0 0 root

emitDigits :: Digits -> (Char -> IO ()) -> Int -> Host ()
emitDigits buf sink = go
  where
    go 0 = pure ()
    go i = do
      d <- st (readArray buf (i-1))
      lift (sink (chr (48+fromIntegral d)))
      go (i-1)

-- Flatten a right spine into one tuple or list. Stack entries store an
-- ordinary pair address and use bit 62 to remember its closing delimiter.
render :: Heap -> Digits -> (Char -> IO ()) -> V -> Host ()
render a buf sink = start 0
  where
    out = lift . sink
    number v | v < bit 63 = lift (emitSmall sink v)
    number v = decimal a buf v >>= emitDigits buf sink
    descend d list v = do
      st (writeArray (stack a) d (if list then setBit v 62 else v))
      vm (left a v) >>= start d
    start !d v
      | not (ordinary v) = number v >> resume d
      | otherwise = do
          tag <- st (readArray (marks a) (address v))
          b <- vm (right a v)
          let list = tag == 4 && ordinary b
          out (if list then '[' else '(')
          descend (d+1) list v
    resume 0 = pure ()
    resume !d = do
      item <- st (readArray (stack a) d)
      b <- vm (right a (clearBit item 62))
      let list = testBit item 62
      if list && b == 0 then out ']' >> resume (d-1) else do
        out ','
        out ' '
        if ordinary b then descend d list b
          else number b >> out ')' >> resume (d-1)

stream :: Mode -> Limits -> Flat -> IO (Maybe Char) -> (Char -> IO ()) -> IO (Either Failure Report)
stream mode limits flat source sink = runExceptT $ do
  let n = cells limits
      w = bankWords limits
      d = parseSlots limits
  when (inputBytes limits < 0 || outputBytes limits < 0 || d < 0 || d > maxBound `div` 8)
    (throwE InvalidCapacity)
  a <- vm (startBoundary mode n w flat)
  (x,bytes,high) <- parse a limits source
  (v,stats,depth) <- vm (dispatchBoundary flat a x)
  (total,seen) <- writeValue a limits v sink
  pure (Report bytes high total seen stats depth)

writeValue :: Heap -> Limits -> V -> (Char -> IO ()) -> Host (Int,Int)
writeValue _ limits v sink | v < bit 63 = do
  let total = decimalLength v
  when (total > outputBytes limits) (throwE OutputLimit)
  lift (emitSmall sink v)
  pure (total,0)
-- A wide scalar needs only one conversion. Size its temporary buffer
-- from the loaded digits, then check the exact length before emitting.
writeValue a limits v sink | not (ordinary v) = do
  capacity <- vm (loadBank a W.A v >> W.decimalBound (work a))
  buf <- st (newArray (0,capacity-1) 0)
  total <- decimalLoaded a buf
  when (total > outputBytes limits) (throwE OutputLimit)
  emitDigits buf sink total
  pure (total,0)
writeValue a limits v sink = do
  buf <- st (newArray (0,20*bankWords limits-1) 0)
  (total,seen) <- measure a buf (outputBytes limits) v
  render a buf sink v
  pure (total,seen)

-- Follow the logical path with the physical slot maps used at collection.
module SurvivorPrediction (Policy(..), Forecast(..), forecast, FrameMode(..), scheduledForecast, required) where

import ArenaPrediction
import Backend.Arena.Graph
import qualified Backend.Arena.Roots as R
import Control.Monad (foldM,when)
import Control.Monad.ST
import Core.Library (primVal)
import Core.Value
import Data.Array.ST
import qualified Data.IntSet as I
import qualified Data.Set as S
import Data.STRef
import Numeric.Natural
import qualified SumWindowRule as Core
import qualified SiteWindowRule as Site

-- Window takes the arena capacity and maximum extra cells to allow
-- between root checks. The first allocating instruction always checks.
data Policy = Sum | Union | Trace | Window !Natural !Natural
            | SumWindow !Natural !Natural | CoreSumWindow !Natural !Natural deriving Show
data Forecast = Forecast
  { result :: !Val, attempts :: !Natural, live :: !Natural
  , current :: !Natural, allowance :: !Natural
  , checks :: !Natural, walks :: !Natural }
  deriving (Eq,Show)

required :: Envelope -> Forecast -> Natural
required env f = min (cells env) (max (staging env) dispatchNeed)
  where dispatchNeed = if attempts f == 0 then 0 else live f + 1

-- The same label may be reused only by following a known reference.
-- An expanded input and a newly described primitive result get distinct
-- labels per occurrence, even if the actual machine reuses a suffix.
data D s = D { value :: !Val, size :: !Natural, labels :: !(S.Set Natural)
           , stamp :: !(Maybe (STRef s Natural)), children :: !(Maybe (D s,D s)) }

zero :: D s
zero = D zeroV 0 S.empty Nothing Nothing

forecast :: Policy -> Graph -> Val -> Forecast
forecast = forecastWith Nothing

data FrameMode = Always | OnRefresh

scheduledForecast :: FrameMode -> Site.Style -> Natural -> Natural -> Graph -> Val -> Forecast
scheduledForecast mode style c w = forecastWith (Just (mode,style,c,w)) (SumWindow c w)

forecastWith :: Maybe (FrameMode,Site.Style,Natural,Natural) -> Policy -> Graph -> Val -> Forecast
forecastWith generated policy graph = run
  where
    scheduled = lastUse Reuse graph
    -- Extra maps at nonallocating instructions are never consulted.
    program = R.programWith (const True) scheduled
    handler = case generated of
      Nothing -> site
      Just (mode,style,c,w) -> generatedSite mode (Site.prepare style program) c w
    run x = runST $ do
      mem <- newArray (0,frameSize scheduled-1) zero
      serial <- newSTRef 0
      totals <- newSTRef (Forecast zeroV 0 0 0 0 0 0)
      let pinned = storage (fstV (sndV x)) + storage (fstV (fstV x))
          machine = Model policy mem serial totals pinned
      describe machine x >>= writeArray mem 0
      dst <- block handler machine [] program
      v <- readArray mem dst
      f <- readSTRef totals
      pure f {result=value v}

data Model s = Model !Policy !(STArray s Int (D s)) !(STRef s Natural)
                     !(STRef s Forecast) !Natural

newLabels :: Model s -> Natural -> ST s (S.Set Natural)
newLabels _ 0 = pure S.empty
newLabels (Model Union _ serial _ _) n = do
  i <- readSTRef serial
  writeSTRef serial $! i+n
  pure (if n == 1 then S.singleton i else S.fromDistinctAscList [i..i+n-1])
newLabels _ _ = pure S.empty

-- A chain has no independently exposed limb suffix. One mark covers
-- all its limbs. Immediates need no mark.
newMark :: Model s -> Natural -> ST s (Maybe (STRef s Natural))
newMark (Model Trace _ _ _ _) n | n > 0 = Just <$> newSTRef 0
newMark (Model Window{} _ _ _ _) n | n > 0 = Just <$> newSTRef 0
newMark _ _ = pure Nothing

traceRoot :: Natural -> Natural -> D s -> ST s Natural
traceRoot epoch !count node = case stamp node of
  Nothing -> pure count
  Just mark -> do
    seen <- readSTRef mark
    if seen == epoch then pure count else do
      writeSTRef mark epoch
      case children node of
        Nothing -> pure (count + size node)
        Just (l,r) -> do
          after <- traceRoot epoch (count+1) l
          traceRoot epoch after r

describe :: Model s -> Val -> ST s (D s)
describe m v@(N _) = do
  let n = storage v
  ids <- newLabels m n
  mark <- newMark m n
  pure (D v n ids mark Nothing)
describe m (P l r) = do
  a <- describe m l
  b <- describe m r
  assemble m a b

assemble :: Model s -> D s -> D s -> ST s (D s)
assemble m l r = case pairV (value l) (value r) of
  n@(N _) -> describe m n
  y -> do
    tag <- newLabels m 1
    mark <- newMark m 1
    pure (D y (1+size l+size r) (S.unions [tag,labels l,labels r]) mark (Just (l,r)))

tailD :: Model s -> D s -> ST s (D s)
tailD m x = maybe (describe m (sndV (value x))) (pure . snd) (children x)

-- All old temporary operands are reachable from the entry map, active
-- fuels or the explicit Back result. At the last allocation of an
-- instruction with bound a, at most a-1 new cells can also be roots.
site :: Model s -> [D s] -> I.IntSet -> Charge -> ST s ()
-- Differential oracle. Supply the actual list on every call so the
-- core rule itself must decide when to skip it.
site (Model (CoreSumWindow c slack) mem _ totals pinned) extra roots (Charge a _ _) = do
  f <- readSTRef totals
  frame <- mapM (readArray mem) (I.toList roots)
  let before = Core.State (current f) (allowance f) (live f) (attempts f) (checks f)
      Core.State b k l n j = Core.step c slack pinned a (map size (extra ++ frame)) before
  writeSTRef totals $! f { current=b, allowance=k, live=l, attempts=n, checks=j }
site (Model policy mem _ totals pinned) extra roots (Charge a _ _) =
  when (a > 0) $ do
    f <- readSTRef totals
    let epoch = attempts f+a
        save bound left count traversals =
          writeSTRef totals $! f { attempts=epoch, live=max (live f) bound
                                 , current=bound, allowance=left
                                 , checks=count, walks=traversals }
    -- The previous bound includes every partial allocation except the
    -- last. Carry that last cell and at most a-1 new partial cells.
    -- No intervening projection, move or control edge revives a dead root.
    if a <= allowance f then
      save (current f+a) (allowance f-a) (checks f) (walks f)
    else do
      frame <- mapM (readArray mem) (I.toList roots)
      let allRoots = extra ++ frame
          upper = sum (map size allRoots)
          other = pinned + (a-1)
          -- Reusing a loose sum and then granting another window can
          -- compound slack. Skip tracing only if the entire next window
          -- fits the old peak, or there are no graph cells to recount.
          margin = case policy of Window _ slack -> slack
                                  _ -> 0
          finish reach traversals =
            let bound = other+reach
                left = case policy of
                  Window c slack | bound < c -> min slack (c-bound-1)
                  SumWindow c slack | bound < c -> min slack (c-bound-1)
                  _ -> 0
            in save bound left (checks f+1) traversals
      case policy of
        Sum -> finish upper (walks f)
        SumWindow{} -> finish upper (walks f)
        Union -> finish (fromIntegral (S.size (S.unions (map labels allRoots)))) (walks f)
        _ | upper == 0 || other + upper + margin <= live f -> finish upper (walks f)
          | otherwise -> do
              n <- foldM (traceRoot epoch) 0 allRoots
              finish n (walks f+1)

type Handler s = Model s -> [D s] -> I.IntSet -> Charge -> ST s ()

-- Always supplies every slot, including stale ones. OnRefresh tests
-- whether delaying the adapter's frame construction matters. Both
-- invoke the same core update, even when the vectors are omitted.
generatedSite :: FrameMode -> (Site.Key -> Val -> Val) -> Natural -> Natural -> Handler s
generatedSite mode run c w (Model _ mem _ totals pinned) extra roots (Charge a _ _) = do
  f <- readSTRef totals
  (frame,temps) <- case mode of
    OnRefresh | a <= allowance f -> pure ([],[])
    _ -> (,extra) <$> getElems mem
  let old = Core.State (current f) (allowance f) (live f) (attempts f) (checks f)
      x = Site.input c w pinned a (map size frame) (map size temps) old
      Core.State b k l n j = Core.decode (run (length extra,roots) x)
  writeSTRef totals $! f { current=b, allowance=k, live=l, attempts=n, checks=j }

block :: Handler s -> Model s -> [D s] -> R.CodeBlock a -> ST s a
block update m@(Model _ mem _ _ _) fuels (R.CodeBlock ops out) = mapM_ visit ops >> pure out
  where
    get = readArray mem
    put = writeArray mem
    visit (dst,ins) = do
      !v <- case ins of
        R.Do op roots -> do
          let charge = update m fuels roots
          case op of
            Const -> pure zero
            LeftOf i -> maybe zero fst . children <$> get i
            RightOf i -> do
              x <- get i
              charge (tailCost (value x))
              tailD m x
            Cons i j -> do
              l <- get i
              r <- get j
              y <- assemble m l r
              charge (consCost (value y))
              pure y
            Apply p i -> do
              x <- value <$> get i
              let y = primVal p x
              charge (primitive p x y)
              describe m y
        R.If c l h -> do
          x <- get c
          block update m fuels (if isZero (value x) then l else h) >>= get
        R.Repeat n s arg roots body -> do
          fuel <- get n
          state <- get s
          let loop !f !z
                | isZero (value f) = pure z
                | otherwise = do
                    put arg z
                    (k,r) <- block update m (f:fuels) body
                    flag <- get k
                    next <- get r
                    if isZero (value flag) then pure next else do
                      update m (next:f:fuels) roots (tailCost (value f))
                      t <- tailD m f
                      loop t next
          loop fuel state
      put dst v

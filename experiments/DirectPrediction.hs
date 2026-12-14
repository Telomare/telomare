-- Metered, read-only prediction on an already staged step boundary.
module DirectPrediction (Stop(..), Result(..), predict) where

import qualified Backend.Arena.Cost as C
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import Control.Monad (when,unless)
import Control.Monad.ST
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Core.Library
import Core.Value
import Data.Array.ST
import Data.Bits
import Data.STRef
import Numeric.Natural
import Backend.Arena.Requirements (Result(..))
import qualified Backend.Arena.Requirements as R

data Stop = OutOfFuel | TooWide | BadBoundary deriving (Eq,Show)
type Run s = ExceptT Stop (ST s)
data Meter s = Meter !(STRef s Int) !Natural

spend :: Meter s -> Natural -> Run s ()
spend (Meter ref _) amount = do
  left <- lift (readSTRef ref)
  when (amount > fromIntegral left) (throwE OutOfFuel)
  lift (writeSTRef ref $! left-fromIntegral amount)

check :: Meter s -> Natural -> Run s ()
check (Meter _ limit) n = when (n >= limit) (throwE TooWide)

-- Repeated references are visited per incoming edge. Charge before
-- descending and before reading each limb, including shared suffixes.
load :: Meter s -> M.Arena s -> M.V -> Run s Val
load meter heap = visit
  where
    vm = withExceptT (const BadBoundary)
    visit v = do
      spend meter 1
      if M.ordinary v then do
        a <- vm (M.left heap v) >>= visit
        b <- vm (M.right heap v) >>= visit
        pure $! P a b
      else if v < bit 63 then pure (N (fromIntegral v))
      else numeral 0 v
    numeral !n 0 = pure (N n)
    numeral !n v = do
      spend meter 1
      w <- vm (M.left heap v)
      let n' = shiftL n 64 + fromIntegral w
      check meter n'
      vm (M.right heap v) >>= numeral n'

root :: Val -> Natural
root P{} = 1
root v = C.storage v

-- Bound work in host traversals independently of simulated instructions.
-- The list is an explicit DFS stack. Visit both edges, as in BlockPrediction.
measure :: Meter s -> Val -> Run s (Natural,Natural)
measure meter x = loop 0 0 [x]
  where
    loop !nodes !cells [] = pure (nodes,cells)
    loop !nodes !cells (v:vs) = do
      spend meter 1
      let next size rest = do
            let n = nodes+size
            check meter n
            loop n (cells+root v) rest
      case v of
        P a b -> next 1 (a:b:vs)
        N n -> next n vs

-- Core.Library and Cost.primitive both traverse spines. Check those
-- lengths before calling either. An ordinary PAdd can build an arbitrary
-- number of links in a single instruction. Reserve all of them first.
apply :: Meter s -> Prim -> Val -> Run s (C.Charge,Val)
apply meter p x = do
  let a = fstV x
      b = sndV x
      scan !k (N n) = check meter (k+n) >> pure (k+n)
      scan !k (P _ t) = spend meter 1 >> scan (k+1) t
  _ <- scan 0 a
  lb <- scan 0 b
  case (p,a) of
    (PAdd,P{}) -> spend meter lb
    _ -> pure ()
  let !y = primVal p x
  case y of
    N n -> check meter n
    P{} -> pure ()
  pure (C.primitive p x y,y)

data Totals = Totals !Natural !Natural !Natural !Natural

plain :: C.Charge
plain = C.Charge 0 0 0

tick :: STRef s Totals -> C.Charge -> Run s ()
tick ref (C.Charge a w t) = lift $ modifySTRef' ref $
  \(Totals k cells width cost) -> Totals (k+1) (cells+a) (max width w) (cost+1+a+t)

block :: Meter s -> STRef s Totals -> STArray s Int Val -> G.Block a -> Run s a
block meter ref mem (G.Block ops result) = mapM_ visit ops >> pure result
  where
    get = lift . readArray mem
    put i = lift . writeArray mem i
    done charge v = tick ref charge >> pure v
    visit (dst,op) = do
      spend meter 1
      !v <- case op of
        G.Simple G.Const -> done plain zeroV
        G.Simple (G.LeftOf i) -> get i >>= done plain . fstV
        G.Simple (G.RightOf i) -> do
          x <- get i
          done (C.tailCost x) (sndV x)
        G.Simple (G.Cons i j) -> do
          x <- pairV <$> get i <*> get j
          case x of N n -> check meter n; _ -> pure ()
          done (C.consCost x) x
        G.Simple (G.Apply p i) -> get i >>= apply meter p >>= uncurry done
        G.Choose i yes no -> do
          test <- get i
          tick ref plain
          r <- block meter ref mem (if isZero test then yes else no)
          spend meter 1
          get r >>= done plain
        G.Loop i j arg body -> do
          f <- get i
          z <- get j
          tick ref plain
          let loop !fuel !state
                | isZero fuel = pure state
                | otherwise = do
                    put arg state
                    (flag,out) <- block meter ref mem body
                    spend meter 1
                    stop <- isZero <$> get flag
                    next <- get out
                    if stop then done plain next else do
                      tick ref (C.tailCost fuel)
                      loop (sndV fuel) next
          loop f z
      put dst v

-- A final direct Cons always supplies its child descriptions. For other
-- exits keep both possible staging policies unless they agree numerically.
constructed :: G.Graph -> Bool
constructed (G.Block ops out) = case reverse ops of
  (dst,G.Simple (G.Cons _ _)):_ -> dst == out
  _ -> False

-- The width limit is a fixed study parameter (16 64-bit words).
-- The scheduled graph and array constant must belong to the same plan.
predict :: Natural -> G.Graph -> M.Arena s -> M.V -> Int -> ST s (Either Stop (Result,Int))
predict fixed graph heap boundary budget = runExceptT $ do
  when (budget < 0) (throwE OutOfFuel)
  remaining <- lift (newSTRef budget)
  let meter = Meter remaining (bit 1024)
  x <- load meter heap boundary
  let sizes = fstV x
      values = sndV x
      s = fstV values
      i = sndV values
      limbs = C.storage . N
      countCost N{} _ _ = 0
      countCost P{} nodes cells = cells*limbs nodes
  (ns,cs) <- measure meter s
  (ni,ci) <- measure meter i
  unless (sizes == pairV (N ns) (N ni)) (throwE BadBoundary)
  mem <- lift $ newArray (0,G.frameSize graph-1) zeroV
  ref <- lift $ newSTRef (Totals 0 0 1 0)
  lift (writeArray mem 0 x)
  dst <- block meter ref mem graph
  spend meter 1
  tick ref plain
  y <- lift (readArray mem dst)
  Totals k fresh bank work <- lift (readSTRef ref)
  (ny,cy) <- measure meter y
  (nn,cn) <- measure meter (fstV y)
  let loaded = cs+limbs ns+ci
      entry = loaded+limbs ni+root sizes+root values+root x
      capacity stage = maximum [cs+countCost s ns cs,loaded+countCost i ni ci,entry+fresh+stage]
      width = maximum [bank,limbs ns,limbs ni,root sizes,root values,root x,limbs ny]
      report stage = let c = capacity stage in R.Demand work (fixed+25*c+32*width) k fresh c width
      full = report (cy*limbs ny)
      narrow = report (countCost (fstV y) nn cn)
      result = case y of
        N{} -> Exact (report (limbs ny))
        P{} | narrow == full || constructed graph -> Exact narrow
            | otherwise -> NeedCore narrow full
  left <- lift (readSTRef remaining)
  pure $! (result,budget-left)

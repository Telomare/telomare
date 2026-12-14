-- Interpret the step tape in a private reusable scratch arena.
-- The driver snapshots first. No pointer into the live session is followed.
module Backend.Arena.Prediction (fixed, Workspace, forStep, loadBoundary, Stop(..), predict) where

import qualified Backend.Arena.ArithmeticRule as Rule
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Requirements as R
import Control.Monad (when)
import Control.Monad.ST
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Core.Library (Prim(..))
import Data.Array.ST
import Data.Bits
import Data.STRef
import Numeric.Natural (Natural)

n :: Int -> Natural
n = fromIntegral

fixed :: M.Plan -> M.Flat -> Natural
fixed plan tape = n (M.bitmapBytes l) + n (M.indexBytes l)
  + 8 * (17 + n (M.slots l) + n (M.fuelSlots tape) + n (M.instructionCount tape))
  where l = M.layout plan

data Stop = OutOfFuel | TooWide | Capacity | BadBoundary deriving (Eq, Show)
type Run s = ExceptT Stop (ST s)

data Workspace s = Workspace
  { scratch :: !(M.Arena s)
  , program :: !M.Flat
  , baseBytes :: !Natural }

forStep :: Int -> Int -> M.Flat -> Natural -> ExceptT M.Failure (ST s) (Workspace s)
forStep cells wordsPerBank tape base = do
  heap <- M.startBoundary M.OnFull cells wordsPerBank tape
  pure (Workspace heap tape base)

loadBoundary :: Workspace s -> M.Arena s -> M.V -> ExceptT M.Failure (ST s) Int
loadBoundary ws live = M.snapshotBoundary live (scratch ws)

vm :: ExceptT M.Failure (ST s) a -> Run s a
vm = withExceptT $ \err -> case err of
  M.Exhausted -> Capacity
  M.ScratchExhausted -> TooWide
  _ -> BadBoundary

type Meter s = STRef s Int

spend :: Meter s -> Natural -> Run s ()
spend m amount = do
  left <- lift (readSTRef m)
  when (amount > fromIntegral left) (throwE OutOfFuel)
  lift (writeSTRef m $! left - fromIntegral amount)

fit :: Natural -> Run s Natural
fit x | x >= bit 1024 = throwE TooWide
      | otherwise = pure x

limbs :: Natural -> Natural
limbs x | x < bit 63 = 0
        | otherwise = go 0 x
  where go !k 0 = k
        go !k y = go (k + 1) (shiftR y 64)

number :: M.Arena s -> M.V -> Run s Natural
number a v
  | v < bit 63 = pure (fromIntegral v)
  | M.ordinary v = throwE BadBoundary
  | otherwise = loop 0 v
  where
    loop !x 0 = pure x
    loop !x p = do
      digit <- vm (M.left a p)
      y <- fit (shiftL x 64 + fromIntegral digit)
      vm (M.right a p) >>= loop y

root :: M.Arena s -> M.V -> Run s Natural
root a v | M.ordinary v = pure 1
         | otherwise = limbs <$> number a v

-- No GC during simulation. One pending right child per ancestor fits
-- the collector stack even in a shared DAG. Count both incoming edges.
measure :: Meter s -> M.Arena s -> M.V -> Run s (Natural, Natural)
measure meter a = visit 0 0 0
  where
    visit !d !nodes !cells x = do
      spend meter 1
      if M.ordinary x then do
        y <- vm (M.right a x)
        lift (writeArray (M.stack a) (d + 1) y)
        nodes' <- fit (nodes + 1)
        vm (M.left a x) >>= visit (d + 1) nodes' (cells + 1)
      else do
        k <- number a x
        nodes' <- fit (nodes + k)
        let !c = cells + limbs k
        if d == 0 then pure (nodes', c)
          else lift (readArray (M.stack a) d) >>= visit (d - 1) nodes' c

data Totals = Totals !Natural !Natural !Natural !Natural
type Cost s = STRef s Totals

charge :: Cost s -> Natural -> Natural -> Natural -> Run s ()
charge ref fresh width extra = lift $ modifySTRef' ref $
  \(Totals k cells w t) -> Totals (k + 1) (cells + fresh) (max w width) (t + 1 + fresh + extra)

plain :: Cost s -> Run s ()
plain ref = charge ref 0 0 0

tailStep :: Cost s -> M.Arena s -> M.V -> Run s M.V
tailStep ref a v
  | M.ordinary v = plain ref >> vm (M.right a v)
  | otherwise = do
      w <- root a v
      y <- vm (M.tailV a M.Staging v)
      cells <- root a y
      charge ref cells w w
      pure y

-- The score allows for a numeric suffix even when the machine shares it.
-- Never derive the reported allocation allowance from physical counters.
primitive :: Meter s -> Cost s -> M.Arena s -> Prim -> M.V -> Run s M.V
primitive meter ref a op x = do
  let scan !p v
        | M.ordinary v = spend meter 1 >> (vm (M.right a v) >>= scan (p + 1))
        | otherwise = do len <- number a v >>= fit . (+ p)
                         pure (p, len)
  ((pa, la), (pb, lb)) <- if M.ordinary x then do
      l <- vm (M.left a x) >>= scan 0
      r <- vm (M.right a x) >>= scan 0
      pure (l, r)
    else do len <- number a x
            pure ((0, 0), (0, len - min len 1))
  when (op == PAdd && pa /= 0) (spend meter lb)
  y <- vm (M.primitive a M.Staging op x)
  rx <- root a x
  ry <- root a y
  (q, r) <- if op == PDivmod && M.ordinary y then do
      q <- vm (M.left a y) >>= root a
      r <- vm (M.right a y)
      z <- if M.ordinary r then pure 0 else root a r
      pure (q, z)
    else pure (0, 0)
  let result = if M.ordinary y then Rule.Result ry 1 0 q r else Rule.Result ry 0 ry 0 0
      (alloc, w, extra) = Rule.charge op rx (Rule.Operand pa la (limbs la))
        (Rule.Operand pb lb (limbs lb)) result
  charge ref alloc w extra
  pure y

dispatch :: Workspace s -> Meter s -> Cost s -> M.V -> Run s M.V
dispatch ws meter ref input = do
  let a = scratch ws
      M.Flat _ _ tape = program ws
      get i = lift (readArray (M.frame a) i)
      put i v = lift (writeArray (M.frame a) i v)
      pair _ _ x z = do
        y <- vm (M.hostPair a x z)
        w <- root a y
        let k = if M.ordinary y then 0 else w
        charge ref w k k
        pure y
      compute _ _ dst p i = get i >>= primitive meter ref a p >>= put dst
      actions = M.Actions (plain ref) (const (pure ())) (vm . M.left a)
        (\_ _ -> tailStep ref a) pair compute (\_ _ _ -> tailStep ref a)
      go !pc = do
        spend meter 1
        M.stepWith actions (M.frame a) (M.fuels a) tape go pc
  put 0 input
  go 0 >>= get

-- Only the staged boundary from Session is accepted. Its left child
-- contains exact sizes and is nonzero, hence the outer pair is ordinary.
predict :: Workspace s -> M.V -> Int -> ST s (Either Stop R.Demand)
predict ws boundary budget = runExceptT $ do
  when (budget < 0) (throwE OutOfFuel)
  let a = scratch ws
      countCost v cnt c = if M.ordinary v then c * limbs cnt else 0
  meter <- lift (newSTRef budget)
  ref <- lift (newSTRef (Totals 0 0 1 0))
  sizes <- vm (M.left a boundary)
  values <- vm (M.right a boundary)
  (ns, ni) <- if M.ordinary sizes then do
      s <- vm (M.left a sizes) >>= number a
      i <- vm (M.right a sizes) >>= number a
      pure (s, i)
    else do len <- number a sizes
            pure (0, len - 1)
  (cs, ci, ts, ti) <- if M.ordinary values then do
      s <- vm (M.left a values)
      i <- vm (M.right a values)
      (ls, u) <- measure meter a s
      (li, v) <- measure meter a i
      when (ls /= ns || li /= ni) (throwE BadBoundary)
      pure (u, v, countCost s ns u, countCost i ni v)
    else do
      len <- number a values
      when (ns /= 0 || len /= ni + 1) (throwE BadBoundary)
      pure (0, limbs ni, 0, 0)
  rs <- root a sizes
  rv <- root a values
  y <- dispatch ws meter ref boundary
  Totals k fresh bank work <- lift (readSTRef ref)
  (ny, stage) <- if M.ordinary y then do
      l <- vm (M.left a y)
      (nl, cl) <- measure meter a l
      (nr, _) <- vm (M.right a y) >>= measure meter a
      len <- fit (1 + nl + nr)
      pure (len, countCost l nl cl)
    else do len <- number a y
            pure (len, limbs len)
  let loaded = cs + limbs ns + ci
      entry = loaded + limbs ni + rs + rv + 1
      width = maximum [bank, limbs ns, limbs ni, rs, rv, limbs ny]
      c = maximum [cs + ts, loaded + ti, entry + fresh + stage]
  pure (R.Demand work (baseBytes ws + 25 * c + 32 * width) k fresh c width)

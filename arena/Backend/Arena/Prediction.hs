-- Interpret the step tape in the core predictor's reusable scratch arena.
-- The driver snapshots first. No pointer into the live session is followed.
module Backend.Arena.Prediction (fixed, Workspace, prepare, planned, forStep, loadBoundary, extraBytes, Stop(..), predict) where

import qualified Backend.Arena.ArithmeticRule as Rule
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Graph as G
import Control.Monad (when)
import Control.Monad.ST
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Core.Library (Prim(..))
import Data.Array.ST
import Data.Bits
import Data.STRef
import Backend.Arena.Requirements (Result(..))
import Numeric.Natural
import qualified Backend.Arena.Requirements as R

n :: Int -> Natural
n = fromIntegral

fixed :: M.Plan -> M.Flat -> Natural
fixed plan tape = n (M.bitmapBytes l)+n (M.indexBytes l)
  + 8*(17+n (M.slots l)+n (M.fuelSlots tape)+n (M.instructionCount tape))
  where l = M.layout plan

type Route = M.Stage Int

data Stop = OutOfFuel | TooWide | Capacity | BadBoundary deriving (Eq,Show)
type Run s = ExceptT Stop (ST s)
type Slots s = STUArray s Int M.V

data Workspace s = Workspace
  { scratch :: !(M.Arena s), regs :: !(Slots s), loops :: !(Slots s)
  , program :: !M.Flat, constructed :: !Bool, route :: !(Maybe Route), baseBytes :: !Natural, extraBytes :: !Natural }

-- The core fallback can have a different physical frame and loop nesting.
-- Keep its root maps intact. Allocate a separate vector only if necessary.
prepare :: M.Arena s -> M.Flat -> G.Graph -> Natural -> ST s (Workspace s)
prepare heap tape@(M.Flat p depth _) (G.Block ops out) base = do
  let reuse :: Slots s -> Int -> ST s (Slots s,Natural)
      reuse a size = do
        (_,hi) <- getBounds a
        if size <= hi+1 then pure (a,0)
          else do v <- newArray (0,size-1) 0
                  pure (v,8*fromIntegral size)
      known = case reverse ops of
        (dst,G.Simple (G.Cons _ _)):_ -> dst == out
        _ -> False
  (r,b) <- reuse (M.frame heap) (M.slots (M.layout p))
  (l,d) <- reuse (M.fuels heap) depth
  pure (Workspace heap r l tape known Nothing base (b+d))

-- Native-only sessions use one tape. Allocate the heap and its register
-- vectors together so a workspace cannot inherit a different frame size.
forStep :: Int -> Int -> M.Flat -> Route -> Natural
        -> ExceptT M.Failure (ST s) (Workspace s)
forStep cells wordsPerBank tape policy base = do
  raw <- M.startBoundary M.OnFull cells wordsPerBank tape
  heap <- lift (M.limitSweeps raw)
  pure (Workspace heap (M.frame heap) (M.fuels heap) tape False (Just policy) base 0)

loadBoundary :: Workspace s -> M.Arena s -> M.V -> ExceptT M.Failure (ST s) Int
loadBoundary ws live = M.snapshotBoundary live (scratch ws)

planned :: Route -> Workspace s -> Workspace s
planned r ws = ws { route = Just r }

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
  lift (writeSTRef m $! left-fromIntegral amount)

fit :: Natural -> Run s Natural
fit x | x >= bit 1024 = throwE TooWide
      | otherwise = pure x

limbs :: Natural -> Natural
limbs n | n < bit 63 = 0
        | otherwise = go 0 n
  where go !k 0 = k
        go !k x = go (k+1) (shiftR x 64)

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
measure :: Meter s -> M.Arena s -> M.V -> Run s (Natural,Natural)
measure meter a = visit 0 0 0
  where
    visit !d !nodes !cells x = do
      spend meter 1
      if M.ordinary x then do
        y <- vm (M.right a x)
        lift (writeArray (M.stack a) (d+1) y)
        n <- fit (nodes+1)
        vm (M.left a x) >>= visit (d+1) n (cells+1)
      else do
        k <- number a x
        n <- fit (nodes+k)
        let !c = cells+limbs k
        if d == 0 then pure (n,c)
          else lift (readArray (M.stack a) d) >>= visit (d-1) n c

data Totals = Totals !Natural !Natural !Natural !Natural
type Cost s = STRef s Totals

charge :: Cost s -> Natural -> Natural -> Natural -> Run s ()
charge ref fresh width extra = lift $ modifySTRef' ref $
  \(Totals k cells w t) -> Totals (k+1) (cells+fresh) (max w width) (t+1+fresh+extra)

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
        | M.ordinary v = spend meter 1 >> (vm (M.right a v) >>= scan (p+1))
        | otherwise = do n <- number a v >>= fit . (+p)
                         pure (p,n)
  ((pa,la),(pb,lb)) <- if M.ordinary x then do
      l <- vm (M.left a x) >>= scan 0
      r <- vm (M.right a x) >>= scan 0
      pure (l,r)
    else do n <- number a x
            pure ((0,0),(0,n-min n 1))
  when (op == PAdd && pa /= 0) (spend meter lb)
  y <- vm (M.primitive a M.Staging op x)
  rx <- root a x
  ry <- root a y
  (q,r) <- if op == PDivmod && M.ordinary y then do
      q <- vm (M.left a y) >>= root a
      r <- vm (M.right a y)
      z <- if M.ordinary r then pure 0 else root a r
      pure (q,z)
    else pure (0,0)
  let result = if M.ordinary y then Rule.Result ry 1 0 q r else Rule.Result ry 0 ry 0 0
      (alloc,w,extra) = Rule.native op rx (Rule.Operand pa la (limbs la))
        (Rule.Operand pb lb (limbs lb)) result
  charge ref alloc w extra
  pure y

-- Run an iterative PC loop. Staging allocation fails on full and never
-- consults the core predictor's (different) safepoint and root maps.
dispatch :: Workspace s -> Meter s -> Cost s -> M.V -> Run s (M.V,Maybe Route)
dispatch ws meter ref input = do
  choice <- lift (newSTRef (route ws))
  let a = scratch ws
      M.Flat _ _ tape = program ws
      get i = lift (readArray (regs ws) i)
      put i v = lift (writeArray (regs ws) i v)
      pair _ _ x z = do
        y <- vm (M.hostPair a x z)
        w <- root a y
        let k = if M.ordinary y then 0 else w
        charge ref w k k
        pure y
      compute _ _ dst p i = get i >>= primitive meter ref a p >>= put dst
      actions = M.Actions (plain ref) (const (pure ())) (vm . M.left a)
        (\_ _ -> tailStep ref a) pair compute (\_ _ _ -> tailStep ref a)
      go !r !pc = do
        spend meter 1
        let resume = case r of
              Just (M.Fork test l h) | pc == test -> \next -> do
                let selected = Just (if next == pc+1 then l else h)
                lift (writeSTRef choice selected)
                go selected next
              _ -> go r
        M.stepWith actions (regs ws) (loops ws) tape resume pc
  put 0 input
  y <- go (route ws) 0 >>= get
  (y,) <$> lift (readSTRef choice)

-- Only the staged boundary from Session is accepted. Its left child
-- contains exact sizes and is nonzero, hence the outer pair is ordinary.
predict :: Workspace s -> M.V -> Int -> ST s (Either Stop (Result,Int,Int))
predict ws boundary budget = runExceptT $ do
  when (budget < 0) (throwE OutOfFuel)
  let a = scratch ws
      countCost v n c = if M.ordinary v then c*limbs n else 0
  meter <- lift (newSTRef budget)
  ref <- lift (newSTRef (Totals 0 0 1 0))
  sizes <- vm (M.left a boundary)
  values <- vm (M.right a boundary)
  (ns,ni) <- if M.ordinary sizes then do
      s <- vm (M.left a sizes) >>= number a
      i <- vm (M.right a sizes) >>= number a
      pure (s,i)
    else do n <- number a sizes
            pure (0,n-1)
  (cs,ci,ts,ti) <- if M.ordinary values then do
      s <- vm (M.left a values)
      i <- vm (M.right a values)
      (ls,u) <- measure meter a s
      (li,v) <- measure meter a i
      when (ls /= ns || li /= ni) (throwE BadBoundary)
      pure (u,v,countCost s ns u,countCost i ni v)
    else do
      n <- number a values
      when (ns /= 0 || n /= ni+1) (throwE BadBoundary)
      pure (0,limbs ni,0,0)
  rs <- root a sizes
  rv <- root a values
  (y,selected) <- dispatch ws meter ref boundary
  Totals k fresh bank work <- lift (readSTRef ref)
  (ny,small,big) <- if M.ordinary y then do
      l <- vm (M.left a y)
      (nl,cl) <- measure meter a l
      (nr,cr) <- vm (M.right a y) >>= measure meter a
      n <- fit (1+nl+nr)
      pure (n,countCost l nl cl,(1+cl+cr)*limbs n)
    else do n <- number a y
            pure (n,limbs n,limbs n)
  let loaded = cs+limbs ns+ci
      entry = loaded+limbs ni+rs+rv+1
      width = maximum [bank,limbs ns,limbs ni,rs,rv,limbs ny]
      report stage =
        let c = maximum [cs+ts,loaded+ti,entry+fresh+stage]
        in R.Demand work (baseBytes ws+25*c+32*width) k fresh c width
      narrow = report small
      full = report big
  result <- case selected of
    Just M.Child -> pure (Exact narrow)
    Just M.Whole -> pure (Exact full)
    Just M.Fork{} -> throwE BadBoundary
    Nothing | narrow == full || constructed ws -> pure (Exact narrow)
            | otherwise -> pure (NeedCore narrow full)
  left <- lift (readSTRef meter)
  stats <- lift (M.counters a)
  pure (result,budget-left,M.highWater stats)

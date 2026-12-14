-- | The reference machine and its cost semantics (spec item 6), and the
-- intrinsic ("digits") cost model published by the interpreter backend
-- (item 7). Exact cost is obtained by running the program here (1.4).
module Core.Cost
  ( Model (..), modelName
  , Cost (..)
  , measure, measureTime, measureFresh, measureFreshFor, measureAllocation, measureAllocationFor
  ) where

import Control.Monad (foldM, when)
import Control.Monad.State.Strict
import qualified Data.IntSet as IS
import Numeric.Natural (Natural)

import Core.Library
import Core.Term
import Core.Value

-- | Cost models.
--
-- * 'Reference' is item 6 as written: no intrinsics, every term charged in
--   full.
-- * 'Digits' recognizes the Appendix A library and charges it by the number
--   of binary digits of its numeral arguments (see 'primCV' for the table).
data Model = Reference | Digits
  deriving (Eq, Show)

modelName :: Model -> String
modelName Reference = "reference"
modelName Digits    = "digits"

data Cost = Cost { costTime :: !Natural, costSpace :: !Natural }
  deriving (Eq, Show)

-- Heap values: every cell has an identity, so shared cells count once (6.4).
data CV
  = CZ
  | CN !Int !Natural        -- numeral cell, N >= 1
  | CP !Int CV CV           -- pair cell

data St = St { stNext :: !Int, stTime :: !Natural, stPeak :: !Natural, stSpace :: !Bool, stInherited :: !Int, stAllocated :: !Natural }

type M = State St

tick :: Natural -> M ()
tick k = modify' (\s -> s { stTime = stTime s + k })

fresh :: Natural -> M Int
fresh size = state (\s -> (stNext s, s { stNext = stNext s + 1, stAllocated = stAllocated s + size }))

-- | Record a machine state: the cells reachable from these roots.
observe :: [CV] -> M ()
observe roots = do
  sp <- gets stSpace
  when sp $ modify' (\s -> s { stPeak = max (stPeak s) (reach (stInherited s) roots) })

reach :: Int -> [CV] -> Natural
reach inherited = goR IS.empty 0
  where
    goR _ !acc [] = acc
    goR seen !acc (v : vs) = case v of
      CZ -> goR seen acc vs
      CN i n | i < inherited || IS.member i seen -> goR seen acc vs
             | otherwise -> goR (IS.insert i seen) (acc + digits n) vs
      CP i a b | i < inherited || IS.member i seen -> goR seen acc vs
               | otherwise -> goR (IS.insert i seen) (acc + 1) (a : b : vs)

-- | A fresh numeral cell; returns its size. N = 0 is no cell.
numeral :: Natural -> M (CV, Natural)
numeral 0 = pure (CZ, 0)
numeral n = do i <- fresh (digits n); pure (CN i n, digits n)

-- | Pair construction (6.2a); returns the cell and its size.
mkPair :: CV -> CV -> M (CV, Natural)
mkPair CZ CZ       = numeral 1
mkPair CZ (CN _ n) = numeral (n + 1)
mkPair a b         = do i <- fresh 1; pure (CP i a b, 1)

cfst :: CV -> CV
cfst (CP _ a _) = a
cfst _          = CZ

-- | snd (6.2b); returns the result and the size of the cell created, if any.
csnd :: CV -> M (CV, Natural)
csnd v = case v of
  CP _ _ b -> pure (b, 0)
  CZ       -> pure (CZ, 0)
  CN _ n   -> numeral (n - 1)

isZ :: CV -> Bool
isZ CZ = True
isZ _  = False

-- | @exec code frames x@: frames are the values held by enclosing frames.
exec :: Code -> [CV] -> CV -> M CV
exec c fr x = case c of
  KSeq cs -> foldM (\v k -> exec k fr v) x cs
  KZero -> tick 1 >> pure CZ
  KFst  -> tick 1 >> pure (cfst x)
  KSnd  -> do
    (r, sz) <- csnd x
    tick (max 1 sz)
    when (sz > 0) $ observe (r : fr)
    pure r
  KPair f g -> do
    a <- exec f (x : fr) x
    b <- exec g (a : fr) x
    (r, sz) <- mkPair a b
    tick sz
    observe (r : fr)
    pure r
  KRepeat h -> loop x
    where
      loop v = do
        tick 1                                   -- test one spine node
        case v of
          CP _ n s | not (isZ n) -> do
            r <- exec h (n : fr) s
            (s', k) <- csnd r                    -- split of h's result (6.3)
            tick k
            when (k > 0) $ observe (s' : fr)
            if isZ (cfst r) then pure s' else do
              (b, kb) <- csnd n                  -- tail of n, as snd
              tick (max 1 kb)
              when (kb > 0) $ observe (b : s' : fr)
              (v', kc) <- mkPair b s'            -- build (b, s')
              tick kc
              observe (v' : fr)
              loop v'
          _ -> do
            (s, k) <- csnd v                     -- split of x (6.3)
            tick k
            when (k > 0) $ observe (s : fr)
            pure s
  KPrim p -> do
    r <- primCV p x
    observe (r : fr)
    pure r

-- Spine length, and the work needed to learn it: the digits of a numeral,
-- or one step per pair cell walked.
spineW :: CV -> (Natural, Natural)
spineW = goS 0
  where
    goS !k v = case v of
      CZ       -> (k, k)
      CN _ n   -> (k + n, k + digits n)
      CP _ _ b -> goS (k + 1) b

-- Drop k spine nodes; returns the result and the work done.
cdrop :: Natural -> CV -> M (CV, Natural)
cdrop k v = case v of
  _ | k == 0 -> pure (v, 0)
  CZ       -> pure (CZ, 0)
  CN _ n   -> numeral (if n > k then n - k else 0)
  CP _ _ b -> do (r, w) <- cdrop (k - 1) b; pure (r, w + 1)

-- | The Digits model's price list. Each intrinsic costs 1, plus the work
-- below, plus the size of every cell it creates.
--
--   add (a, b)     w(b)
--   monus (a, b)   w(b), plus one per pair cell of a walked
--   mul (a, b)     w1(a) * w(b)
--   lt, eq         min(w(a), w(b))
--   divmod (a, b)  0 if b = 0; min(w(a), w(b)) if a < b; else
--                  w1(a) * w(b), plus one per pair cell of a walked
--
-- where w(v) counts ordinary pairs along the spine plus the digits of its
-- terminal numeral, and w1 = max 1 w.
primCV :: Prim -> CV -> M CV
primCV p x = do
  let a = cfst x
      (la, wa) = spineW a
      (lb, wb) = case x of       -- reading the arguments creates no cell
                   CN _ n   -> (n - 1, digits (n - 1))
                   CP _ _ b -> spineW b
                   CZ       -> (0, 0)
      w1 = max 1 wa
      flag t = do (r, sz) <- numeral (if t then 1 else 0); pure (r, sz)
  (r, work) <- case p of
    PAdd -> case a of
      _ | lb == 0 -> pure (a, wb)
      CZ     -> do (r, sz) <- numeral lb; pure (r, wb + sz)
      CN _ m -> do (r, sz) <- numeral (m + lb); pure (r, wb + sz)
      _      -> do r <- consN lb a; pure (r, wb + lb)
    PMonus -> do (r, w) <- cdrop lb a; pure (r, wb + w)
    PMul -> do
      (r, sz) <- numeral (la * lb)
      pure (r, (if lb == 0 then 0 else w1 * wb) + sz)
    PLt -> do (r, sz) <- flag (la < lb); pure (r, min wa wb + sz)
    PEq -> do (r, sz) <- flag (la == lb); pure (r, min wa wb + sz)
    PDivmod
      | lb == 0 -> do (r, sz) <- mkPair CZ a; pure (r, sz)
      | la < lb -> do (r, sz) <- mkPair CZ a; pure (r, min wa wb + sz)
      | otherwise -> do
          let q = la `div` lb
          (qc, sq) <- numeral q
          (rm, w) <- cdrop (q * lb) a
          (r, sz) <- mkPair qc rm
          pure (r, w1 * wb + sq + w + sz)
  tick (1 + work)
  pure r
  where
    consN 0 v = pure v
    consN k v = do i <- fresh 1; consN (k - 1 :: Natural) (CP i CZ v)

load :: Val -> M CV
load v = case v of
  N 0 -> pure CZ
  N n -> do i <- fresh 0; pure (CN i n)
  P a b -> do a' <- load a; b' <- load b; i <- fresh 0; pure (CP i a' b')

unload :: CV -> Val
unload v = case v of
  CZ -> zeroV
  CN _ n -> natV n
  CP _ a b -> pairV (unload a) (unload b)

data SpaceMode = NoSpace | AllLive | FreshOnly deriving Eq

runMachine :: SpaceMode -> Model -> Term -> Val -> (Val, St)
runMachine mode model t v =
  let code = compile (model == Digits) t
      act = do
        x <- load v
        when (mode == FreshOnly) $ modify' (\s -> s { stInherited = stNext s })
        observe [x]                 -- the initial state holds the input (6.4)
        exec code [] x
      (r, st) = runState act (St 0 0 0 (mode /= NoSpace) 0 0)
  in (unload r, st)

-- | Cumulative reference storage allocated after loading the boundary.
measureAllocation :: Term -> Val -> Natural
measureAllocation = measureAllocationFor Reference

measureAllocationFor :: Model -> Term -> Val -> Natural
measureAllocationFor model t = stAllocated . snd . runMachine NoSpace model t

runM :: SpaceMode -> Model -> Term -> Val -> (Val, Cost)
runM mode model t v =
  let (r, st) = runMachine mode model t v
  in (r, Cost (stTime st) (stPeak st))

-- | Run a term under a cost model: its value and its exact time and space.
measure :: Model -> Term -> Val -> (Val, Cost)
measure = runM AllLive

-- | As 'measure', but without tracking space (much faster); space is 0.
measureTime :: Model -> Term -> Val -> (Val, Cost)
measureTime = runM NoSpace

-- | Reference peak restricted to cells allocated after loading the input.
-- Inherited cells are immutable, so none can point to a later allocation.
measureFresh :: Term -> Val -> (Val, Cost)
measureFresh = measureFreshFor Reference

-- | Peak live storage allocated during the step under the selected model.
measureFreshFor :: Model -> Term -> Val -> (Val, Cost)
measureFreshFor = runM FreshOnly

module ControlChecks (long, controls) where

import Backend.Arena.Machine
import qualified Backend.Arena.Boundary as B
import BoundaryChecks (prepareTerm, sourceFor)
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Except (runExceptT)
import Data.IORef
import MachineChecks (build)
import Control.Monad (forM_,unless)
import Core.Eval
import Core.Library
import Core.Term
import Core.Value
import System.IO

-- Input and output stay small even when control nesting is deep.
nest :: Int -> Term
nest n = iterate (\t -> Pair one Id >>> Repeat (stop t)) Id !! n

long :: IO ()
long = do
  let flat = flatten (build (compile True (Repeat (go Id))))
      check n = do
        let ((got,_),high) = executeFlat OnFull 1 0 1 flat (pairV (N n) (N 7))
        unless (got == Right (N 7) && high == fromEnum (n /= 0)) (fail (show n))
  unless (fuelSlots flat == 1) (fail "unexpected loop depth")
  mapM_ check [0,1,1000,1000000]
  hPutStrLn stderr "Long loop passed"

controls :: IO ()
controls = do
  stagingChecks
  wideFuel
  forM_ [0,1,8,64,512] $ \n -> do
    let flat = flatten (build (compile True (nest n)))
        ((got,_),high) = executeFlat OnFull 0 0 n flat (N 3)
    unless (fuelSlots flat == n && high == n && got == Right (N 3)) (fail (show n))
  let branch = cond Id (nest 3) (nest 7)
      sequenceT = nest 5 >>> nest 3
      validate t bound v actual = do
        let flat = flatten (build (compile True t))
            f k = executeFlat OnFull 32 4 k flat v
            ((got,_),peak) = f bound
            ((short,s),used) = f (bound-1)
        unless (fuelSlots flat == bound && peak == actual && got == Right v &&
                short == Left ControlTooSmall && highWater s == 0 && used == 0)
          (fail (show (bound,v,got,peak,short)))
  validate branch 7 zeroV 3
  validate branch 7 (N 1) 7
  validate sequenceT 5 (N 2) 5
  -- The inner decrement allocates while both loops have heap fuel.
  let big = N (2^(128::Int))
      inner = Repeat (Pair Fst (Pair Zero Id))
      outer = Repeat (stop inner)
      p = build (compile True outer)
      flat = flatten p
      x = pairV (listV [N 1,N 2]) (pairV big (pairV (N 1) (N 4)))
  forM_ [0..24] $ \n -> forM_ [0,1,3] $ \width -> do
    let old = executeWithScratch EveryAllocation n width p x
        (new,d) = executeFlat EveryAllocation n width 2 flat x
    unless (old == new && d <= 2) (fail (show (n,width,old,new,d)))
  let ((result,_),peak) = executeFlat EveryAllocation 24 3 2 flat x
  unless (result == Right (evalWith True outer x) && peak == 2) (fail "nested fuel")
  -- At exit the old list fuel must stop being a root. Its reclaimed
  -- slots are needed for the following expansion to fit.
  let discard = Repeat (stop Id) >>> Pair (Pair one Zero) Id >>> addT
      input = pairV (listV (replicate 20 (N 1))) (N 18)
      after = build (compile True discard)
      ((got,counters),used) = executeFlat OnFull 22 0 1 (flatten after) input
  unless (used == 1 && collections counters > 0 && got == Right (evalWith True discard input) &&
          (got,counters) == executeWithScratch OnFull 22 0 after input) (fail "dead driver retained")
  hPutStrLn stderr "Nesting, alternatives, capacity and forced GC passed"

-- Compare the bounded driver with exact decrements on fresh heaps, down
-- to collection statistics on failure. All loops stop via their flag.
wideFuel :: IO ()
wideFuel = do
  let countdown = Repeat (Pair Id Snd)
      nested = Repeat (Pair Snd (Pair Fst (Pair Fst Snd >>> countdown)))
      runCase tape raw capacity width budget = do
        let limits = B.Limits capacity width 4096 128 4096
        source <- sourceFor raw
        heap <- stToIO (runExceptT (startBoundary OnFull capacity width tape))
                  >>= either (fail . show) (stToIO . limitSweeps)
        buf <- newIORef []
        result <- runExceptT $ do
          (x,_,_) <- B.parse heap limits source
          (v,_,depth) <- B.vm (dispatchWithin budget tape heap x)
          _ <- B.writeValue heap limits v (\c -> modifyIORef' buf (c:))
          pure depth
        stats <- stToIO (counters heap)
        output <- reverse <$> readIORef buf
        pure (result,stats,output)
      compareRuns term x = do
        let tape = prepareTerm term
            raw = showVal x
        forM_ [(6,4),(10,4),(17,4),(64,2),(128,16)] $ \(cap',width) -> do
          let check = runCase tape raw cap' width
          exact <- check Nothing
          bounded <- check (Just maxBound)
          unless (exact == bounded) (fail (show (raw,cap',width,exact,bounded)))
  forM_ [63,64,65,127,129,193,1023::Int] $ \k -> do
    let fuel = N (2^k)
    compareRuns (Pair countdown Fst) (pairV fuel (N 9))
    compareRuns countdown (pairV (pairV (N 1) fuel) (N 8))
    compareRuns nested (pairV fuel (pairV fuel (N 5)))
  -- A double-width product can be too wide for the decrement scratch.
  compareRuns (Pair (Fst >>> Pair Id Id >>> mulT) Snd >>> countdown)
    (pairV (N (2^(128::Int)-1)) (N 3))

-- Empty arms still have moves. A fork after a projection must not
-- capture an earlier choice or any tests in a loop body.
stagingChecks :: IO ()
stagingChecks = do
  let plan = build . compile True
      nested = plan (cond Id Zero (cond Fst Id Snd))
      stage = Fork () Whole (Fork () Child Whole)
      reject p s = case flattenStaged p s of
        Left _ -> pure ()
        Right _ -> fail "accepted inconsistent terminal staging"
  Right (flat,Fork outer Whole (Fork inner Child Whole)) <- pure (flattenStaged nested stage)
  unless (outer == 0 && inner > outer) (fail "terminal test addresses")
  forM_ [zeroV,N 2,pairV (N 1) (N 3)] $ \v ->
    unless (executeFlat OnFull 32 4 0 flat v == executeFlat OnFull 32 4 0 (flatten nested) v)
      (fail "staged lowering changed dispatch")
  reject nested Whole
  reject nested (Fork () Whole Whole)
  reject (plan (cond Id Zero one >>> Snd)) (Fork () Whole Whole)
  reject (plan (Repeat (go (cond Id Zero one)))) (Fork () Whole Whole)

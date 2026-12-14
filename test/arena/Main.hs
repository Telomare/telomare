module Main (main) where

import qualified Backend.Arena as A
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as Machine
import qualified Backend.Arena.Session as Session
import Control.Monad (foldM, forM_, unless)
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (runExceptT)
import Core.Eval (eval)
import Core.Library (compile, addT, mulT, divmodT)
import Core.Term (Term(..))
import Core.Text (parseTerm, printTerm)
import Core.Value
import Data.Bits (bit)
import Data.IORef
import Data.List (isPrefixOf, isSuffixOf, sort)
import Surface.Compile (compileFile, cStep)
import System.Directory (listDirectory)
import System.IO.Error (tryIOError, ioeGetErrorString)
import qualified LifetimeChecks
import qualified MachineChecks
import qualified ControlChecks
import qualified ScratchChecks
import qualified ArithmeticChecks
import qualified DivisionChecks
import qualified ReuseChecks
import qualified DecimalChecks
import qualified BoundaryChecks
import qualified SessionChecks
import qualified ScalarMapChecks
import qualified RecursiveChecks
import qualified GateChecks
import qualified PlannerChecks
import qualified ReclaimChecks
import qualified ConformanceChecks

profiles :: [A.Limits]
profiles = [A.Limits 4096 8 4096 1024 4096 2000000, A.defaultLimits]

checkFile :: FilePath -> IO Int
checkFile file = do
  src <- readFile file
  let directive prefix = [drop (length prefix) l | l <- lines src, prefix `isPrefixOf` l]
      inputs = directive "-- input: "
      outputs = directive "-- output: "
      records = zip inputs outputs
      require ok why = unless ok (fail (file ++ " " ++ why))
  if not (null (directive "-- expect-error: ")) then pure 0 else do
    require (not (null inputs) && length inputs == length outputs) "bad fixture"
    term <- cStep <$> (compileFile file >>= either fail pure)
    saved <- either fail pure (parseTerm (printTerm "step" term))
    (prepared,estimate) <- either (fail . show) pure (A.prepareForecast term)
    let oracle s (raw,want) = do
          i <- either fail pure (parseVal raw)
          let sizes = pairV (N (nodeCount s)) (N (nodeCount i))
              result = eval term (pairV sizes (pairV s i))
          require (showVal (sndV result) == want) ("reference mismatch on " ++ raw)
          checkForecast prepared (estimate s i) s raw want
          pure (fstV result)
    _ <- foldM oracle zeroV records
    forM_ [term,saved] $ \t -> do
      let program = A.prepare t
          flat = Machine.flatten (Machine.prepare (G.lower G.Branch (compile True t)))
      forM_ profiles $ \limits -> do
        normal <- A.open limits program >>= either (fail . show) pure
        let boundary = B.Limits (A.cells limits) (A.bankWords limits) (A.inputBytes limits)
                         (A.parseSlots limits) (A.outputBytes limits)
        forced <- Session.openWith Session.Deferred Machine.EveryAllocation boundary
                    (A.instructions limits) flat >>= either (fail . show) pure
        forM_ records $ \(raw,want) -> do
          checkRecord require raw want (A.advance normal)
          checkRecord require raw want (Session.advance forced)
    pure (length inputs)

-- Seed the public host with the logical previous state. No information
-- about heap addresses, collection or the previous step enters the forecast.
checkForecast :: A.Program -> A.Forecast -> Val -> String -> String -> IO ()
checkForecast program f state raw want = do
  let limit = A.defaultLimits
        { A.cells = fromIntegral (A.capacityCells f)
        , A.bankWords = fromIntegral (A.scratchWords f)
        , A.outputBytes = fromIntegral (A.resultBytes f)
        , A.instructions = fromIntegral (A.dispatchInstructions f) }
      trial n = do
        seed <- BoundaryChecks.sourceFor (showVal state)
        session <- A.openSeeded limit{A.instructions=n} program seed >>= either (fail . show) pure
        source <- BoundaryChecks.sourceFor raw
        buf <- newIORef []
        result <- A.advance session source (\c -> modifyIORef' buf (c:)) (pure ())
        output <- reverse <$> readIORef buf
        pure (result,output)
      problem = show (state,raw,f)
  unless (A.dispatchWork f >= A.dispatchInstructions f + A.freshCells f &&
          A.dispatchCells f <= A.capacityCells f &&
          A.resultBytes f == fromIntegral (length want)) (fail problem)
  full <- trial (A.instructions limit)
  case full of
    (Right step,output) | output == want &&
      A.collections (A.arenaStats (A.report step)) <= 2 -> pure ()
    _ -> fail (problem ++ show full)
  short <- trial (A.instructions limit-1)
  case short of
    (Left A.InstructionLimit,"") -> pure ()
    _ -> fail (problem ++ show short)

-- Exercise the installed public API and a separate forced-GC build of
-- the private modules against the same fixtures.
checkRecord :: Show e => (Bool -> String -> IO ()) -> String -> String
            -> (IO (Maybe Char) -> (Char -> IO ()) -> IO () -> IO (Either e a)) -> IO ()
checkRecord require raw want runStep = do
  source <- BoundaryChecks.sourceFor raw
  output <- newIORef []
  finishes <- newIORef (0 :: Int)
  let sink c = modifyIORef' output (c:)
      finish = modifyIORef' finishes (+1)
  r <- runStep source sink finish
  actual <- reverse <$> readIORef output
  count <- readIORef finishes
  case r of
    Left e -> require False ("on " ++ raw ++ " refused " ++ show e)
    Right _ -> require (actual == want && count == 1)
      ("on " ++ raw ++ " got " ++ show (actual,count))

-- Check the public policy separately from the differential fixture loop.
-- This step installs the input as state and emits the previous state.
publicChecks :: IO ()
publicChecks = do
  let operand = N (bit 63 - 1)
      wide = N (bit 192 + 9)
      value = Comp Snd Snd
      keep op = Pair (Comp Snd Fst) (Comp value op)
      -- A size pair (0,2^64-1) carries into the second bank word.
      carry = pairV operand operand
  forM_ [(keep addT,zeroV,carry,N (bit 64 - 2)),
         (keep mulT,wide,pairV wide wide,N ((bit 192 + 9)^ (2::Int))),
         (keep divmodT,wide,pairV wide (N (bit 128)),pairV (N (bit 64)) (N 9)),
         (Pair (Pair value value) value,zeroV,carry,carry),
         (value,zeroV,wide,N (bit 192 + 8)),
         (Zero,zeroV,zeroV,zeroV)] $ \(term,s,i,out) -> do
    (p,estimate) <- either (fail . show) pure (A.prepareForecast term)
    checkForecast p (estimate s i) s (showVal i) (showVal out)
  let program = A.prepare (Pair (Comp Snd Snd) (Comp Snd Fst))
      l = A.defaultLimits
      invalid = [l {A.cells = -1}, l {A.cells = maxBound},
                 l {A.bankWords = 0}, l {A.bankWords = maxBound},
                 l {A.inputBytes = -1}, l {A.parseSlots = -1}, l {A.parseSlots = maxBound},
                 l {A.outputBytes = -1}, l {A.instructions = -1}]
      require ok why = unless ok (fail why)
  forM_ invalid $ \bad -> do
    result <- A.open bad program
    case result of
      Left A.InvalidCapacity -> pure ()
      _ -> fail ("expected invalid configuration " ++ show bad)
  first <- A.open l program >>= either (fail . show) pure
  second <- A.open l program >>= either (fail . show) pure
  checkRecord require "[1,2]" "0" (A.advance first)
  checkRecord require "7" "0" (A.advance second)
  checkRecord require "8" "[1, 2]" (A.advance first)
  checkRecord require "0" "7" (A.advance second)

  -- A failed acknowledgement must preserve both the seed and its
  -- multi-limb size. Observe both roots through the public interface.
  let seed = pairV (N (2^(70::Int))) (N 3)
      probe = A.prepare (Pair SessionChecks.inputT (Pair SessionChecks.stateT (Comp Fst Fst)))
      limits = l {A.cells = 24, A.bankWords = 2, A.parseSlots = 16}
  initial <- BoundaryChecks.sourceFor (showVal seed)
  resumed <- A.openSeeded limits probe initial >>= either (fail . show) pure
  input <- BoundaryChecks.sourceFor "[1,2]"
  result <- tryIOError (A.advance resumed input (const (pure ())) (ioError (userError "flush")))
  case result of
    Left e | ioeGetErrorString e == "flush" -> pure ()
    _ -> fail ("expected failed acknowledgement, got " ++ show result)
  checkRecord require "0" (showVal (pairV seed (N (nodeCount seed)))) (A.advance resumed)
  checkRecord require "0" "1" (A.advance resumed)

-- A new step resets statistics while retaining both pinned cells and
-- the free list and sweep bound needed by the next collection.
checkStepCounters :: IO ()
checkStepCounters = do
  actual <- stToIO $ runExceptT $ do
    initial <- Machine.startBoundary Machine.OnFull 8 2 (BoundaryChecks.prepareTerm Id)
    a <- lift (Machine.limitSweeps initial)
    pair <- Machine.hostPair a 1 2
    wide <- Machine.hostPair a 0 (2^(63 :: Int) - 1)
    (before,reset) <- lift $ do
      Machine.pinState a (pair,wide)
      _ <- Machine.reclaim a []
      before <- Machine.counters a
      Machine.beginStep a
      reset <- Machine.counters a
      pure (before,reset)
    _ <- Machine.hostPair a 3 4
    lift $ do
      live <- Machine.reclaim a []
      after <- Machine.counters a
      pure (before,reset,after,live)
  let expected = (Machine.Stats 1 1 2 1 2 2 2, Machine.Stats 0 0 2 0 0 0 0,
                  Machine.Stats 1 0 3 1 2 3 2, 2)
  unless (actual == Right expected) (fail ("arena step counters " ++ show actual))

main :: IO ()
main = do
  forM_ [("examples/gcd.nl",True),("examples/sumlist.nl",True),
         ("test/cases/ok_fib.nl",True),("examples/tree.nl",False),
         ("examples/counter.nl",False)] $ \(path,expected) -> do
    term <- cStep <$> (compileFile path >>= either fail pure)
    unless (A.preservesState (A.prepare term) == expected) (fail ("state proof " ++ path))
  checkStepCounters
  ScalarMapChecks.checks
  RecursiveChecks.checks
  publicChecks
  ConformanceChecks.checks
  files <- sort . filter (\s -> take 1 s >= "a" && ".nl" `isSuffixOf` s) <$> listDirectory "test/cases"
  counts <- mapM (checkFile . ("test/cases/" ++)) files
  unless (sum counts > 0) (fail "no successful cases")
  putStrLn (show (length (filter (>0) counts)) ++ " programs, " ++ show (sum counts) ++
            " records, " ++ show (length profiles * 4 * sum counts) ++ " arena checks passed")
  LifetimeChecks.small
  LifetimeChecks.poisonChecks
  MachineChecks.tests
  ControlChecks.controls
  ControlChecks.long
  ScratchChecks.checks
  ArithmeticChecks.checks
  DivisionChecks.checks
  ReuseChecks.checks
  DecimalChecks.checks
  BoundaryChecks.tests
  BoundaryChecks.stress (\_ _ -> pure ())
  SessionChecks.regression
  GateChecks.checks
  PlannerChecks.checks
  ReclaimChecks.checks
  ReclaimChecks.shrink
  forM_ ReclaimChecks.policies SessionChecks.rollbackWith
  forM_ [Machine.OnFull, Machine.EveryAllocation] $ \mode ->
    SessionChecks.stress Session.Deferred mode (\_ _ _ -> pure ())

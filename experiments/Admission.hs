-- Private experiment. Build with run-admission-study.sh for the diagnostic meters.
module Admission
  ( Engine, Limits(..), Budget(..), Reason(..), Evidence(..), Outcome(..)
  , prepare, advance, prepareNative, prepareHybrid, advanceHybrid, predictionBytes, sessionBytes
  , snapshot, readResult, fixed ) where

import qualified Backend.Arena.Planner as Planner
import ArenaReport (Model(Requirements), Schema(Resources), generateFor)
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Session as S
import Control.Monad
import Control.Monad.IO.Class (liftIO)
import Control.Monad.ST
import Control.Monad.Trans.Except
import Core.Library (compile)
import Core.Term
import Core.Value
import PredictionStorage (fixed,snapshot)
import Data.IORef
import Data.STRef
import qualified DirectPrediction as D
import qualified WorkspacePrediction as W
import Numeric.Natural
import qualified Reservation as R

data Limits = Limits B.Limits Int Int Int -- step limits, step ticks, predictor cells and words
data Budget = Budget Natural Natural Int -- program work, program bytes, predictor ticks
data Engine = Engine S.Session Predictor B.Heap Natural Natural
data Predictor = Core M.Flat | Native (W.Workspace RealWorld)
               | Hybrid M.Flat (W.Workspace RealWorld)
data Strategy = CoreOnly | NativeOnly | WithFallback deriving Eq

data Reason = NativeIncomplete W.Stop | Incomplete M.Failure | SnapshotTooLarge | InvalidReport
            | WorkBound | SpaceBound | StepTicks | CellAllowance | BankAllowance
            | Runtime M.Failure deriving (Eq,Show)

-- Only this private exception signals a decline. User exceptions propagate.

data Evidence = Evidence
  { copied :: !Int, predictorTicks :: !Int, predictorPeak :: !Int
  , predictorPasses :: !Int, snapshotGC :: !Natural, dispatchGC :: !Natural
  , nativeUsed :: !(Maybe Int), nativePeak :: !Int, demand :: !(Maybe R.Demand) } deriving Show
data Outcome = Outcome (Either Reason S.Step) Evidence Int deriving Show

predictionBytes, sessionBytes :: Engine -> Natural
predictionBytes (Engine _ _ _ bytes _) = bytes
sessionBytes (Engine _ _ _ _ bytes) = bytes

n :: Int -> Natural
n = fromIntegral

-- Charge both arrays even though dispatch and prediction are sequential.
-- The host memory limit is checked before either mutable heap is created.
prepare, prepareNative, prepareHybrid :: Limits -> Natural -> Term -> IO (Either String Engine)
prepare = prepareWith CoreOnly
prepareNative = prepareWith NativeOnly
prepareHybrid = prepareWith WithFallback

prepareWith :: Strategy -> Limits -> Natural -> Term -> IO (Either String Engine)
prepareWith strategy (Limits limits ticks pc pw) limit step = runExceptT $ do
  let planFor = except . either (Left . show) Right . M.prepareScheduled . G.lower G.Branch . compile True
      c = B.cells limits
      w = B.bankWords limits
      p = B.parseSlots limits
  when (minimum [ticks,c,p,pc,B.inputBytes limits,B.outputBytes limits] < 0 ||
        min w pw < 1) (throwE "invalid profile")
  let logical = G.lower G.Branch (compile True step)
  (plan,graph) <- except (either (Left . show) Right (M.prepareScheduled logical))
  (tape,predictor,reserved,extra,make) <- case strategy of
    NativeOnly -> do
      let stage = Planner.staging logical
      (flat,route) <- except (M.flattenStaged plan stage)
      -- Only mutable arrays are additional. Both heaps share one tape.
      let bytes = 8*(17+n (M.slots (M.layout plan))+n (M.fuelSlots flat))
      pure (flat,flat,bytes,0,Native . W.planned route)
    _ -> do
      program <- except (generateFor Requirements Resources step)
      (predPlan,_) <- planFor program
      let flat = M.flatten plan
          coreTape = M.flatten predPlan
          vector need have = if strategy == WithFallback && need > have then 8*n need else 0
          vectors = vector (M.slots (M.layout plan)) (M.slots (M.layout predPlan))
                  + vector (M.fuelSlots flat) (M.fuelSlots coreTape)
      pure (flat,coreTape,fixed predPlan coreTape+vectors,vectors,Hybrid coreTape)
  let scratch = reserved + 25*n pc + 32*n pw
      session = fixed plan tape + 49*n c + 52*n w + 9*n p
  when (scratch+session > limit) (throwE "session and prediction arrays exceed allowance")
  session0 <- withExceptT show $ ExceptT $ S.openWith S.Deferred M.OnFull limits ticks tape
  heap <- withExceptT show $ do
    raw <- B.vm (M.startBoundary M.OnFull pc pw predictor)
    B.st (M.limitSweeps raw)
  engine <- if strategy == CoreOnly then pure (Core predictor) else do
    ws <- liftIO (stToIO (W.prepare heap tape graph (fixed plan tape)))
    when (W.extraBytes ws /= extra) (throwE "workspace reservation mismatch")
    pure (make ws)
  pure (Engine session0 engine heap scratch session)

-- Read only the fixed six-field report. Compressed tails are decoded by
-- the schema reader. Never expand an arbitrary output tree on the host.
readResult :: B.Heap -> M.V -> IO (Either M.Failure Val)
readResult heap root = runExceptT $ B.vm (walk (6::Int) root)
  where
    number v | M.ordinary v = throwE M.InvalidSyntax
             | otherwise = N <$> M.readNum heap v
    walk k v | k == 1 || not (M.ordinary v) = number v
             | otherwise = pairV <$> (M.left heap v >>= number)
                                 <*> (M.right heap v >>= walk (k-1))

advance :: Engine -> Budget -> IO (Maybe Char) -> (Char -> IO ()) -> IO () -> IO Outcome
advance = run Nothing

-- Native simulation and core dispatch use distinct units. No transfer of
-- unused prediction fuel between the two, even on an ambiguous result.
advanceHybrid :: Engine -> Int -> Budget -> IO (Maybe Char) -> (Char -> IO ()) -> IO () -> IO Outcome
advanceHybrid engine fuel = run (Just fuel) engine

run :: Maybe Int -> Engine -> Budget -> IO (Maybe Char) -> (Char -> IO ()) -> IO () -> IO Outcome
run nativeLimit (Engine session@(S.Session _ limits stepTicks _ live _ _) predictor heap _ _)
        (Budget time bytes fuel) source sink finish = do
  ref <- newIORef (Evidence 0 0 0 0 0 0 Nothing 0 Nothing)
  let decline = throwE
      gate src root = runExceptT $ do
        when (fuel < 0 || maybe False (<0) nativeLimit) (decline (Incomplete M.InvalidCapacity))
        high <- liftIO $ stToIO (M.activeRange src)
        when (high > M.cap heap) (decline SnapshotTooLarge)
        -- Keep snapshot and in-prediction collector charges distinct.
        setup <- liftIO $ stToIO (newSTRef 0)
        during <- liftIO $ stToIO (newSTRef 0)
        let observe p =
              let cost = 1+n (M.rootTests p)+n (M.mapBytes p)+3*n (M.liveCells p)
                       + n (M.sweepSlots p)*(if M.boundaryGC p then 2 else 1)
              in modifySTRef' (if M.boundaryGC p then setup else during) (+cost)
            instrumented = M.instrument (pure 0) observe heap
        let evidence used peak ticks top passes report = liftIO $ do
              setupCost <- stToIO (readSTRef setup)
              duringCost <- stToIO (readSTRef during)
              writeIORef ref (Evidence high ticks top passes setupCost duringCost used peak report)
            core tape used peak = do
              -- Native staging may have overwritten any scratch slot.
              liftIO $ snapshot src instrumented root high
              result <- liftIO $ runExceptT $ B.vm (M.dispatchWithin (Just fuel) tape instrumented root)
              ticks <- liftIO $ stToIO (M.readMeter heap M.Ticks)
              stats <- liftIO $ stToIO (M.counters heap)
              evidence used peak ticks (M.highWater stats) (M.collections stats) Nothing
              (value,_,_) <- either (decline . Incomplete) pure result
              raw <- liftIO (readResult heap value) >>= either (const (decline InvalidReport)) pure
              either (const (decline InvalidReport)) pure (R.readDemand raw)
            native workspace cap fallback = do
              liftIO $ snapshot src instrumented root high
              evidence Nothing 0 0 0 0 Nothing
              trial <- liftIO $ stToIO (W.predict workspace root cap)
              (choice,used,peak) <- either (decline . NativeIncomplete) pure trial
              case choice of
                D.Exact exact -> evidence (Just used) peak 0 0 0 Nothing >> pure exact
                D.NeedCore child whole -> case fallback of
                  Nothing -> decline InvalidReport
                  Just tape -> do
                    resolved <- core tape (Just used) peak
                    unless (resolved == child || resolved == whole) (decline InvalidReport)
                    pure resolved
        d <- case (predictor,nativeLimit) of
          (Core tape,Nothing) -> core tape Nothing 0
          (Native workspace,Nothing) -> native workspace fuel Nothing
          (Hybrid tape workspace,Just cap) -> native workspace cap (Just tape)
          _ -> decline (Incomplete M.InvalidCapacity)
        liftIO $ modifyIORef' ref (\ev -> ev { demand = Just d })
        when (R.work d > time) (decline WorkBound)
        when (R.space d > bytes) (decline SpaceBound)
        when (R.instructions d > n stepTicks) (decline StepTicks)
        when (R.capacity d > n (B.cells limits)) (decline CellAllowance)
        when (R.width d > n (B.bankWords limits)) (decline BankAllowance)
  result <- liftIO $ S.advanceGuarded gate session source sink finish
  -- Diagnostic meter sampled after settlement in this single-owner study.
  actual <- stToIO (M.readMeter live M.Ticks)
  evidence <- readIORef ref
  pure $ Outcome (case result of
    S.Rejected reason -> Left reason
    S.StagingFailed err -> Left (Runtime err)
    S.Admitted () r -> either (Left . Runtime) Right r) evidence actual

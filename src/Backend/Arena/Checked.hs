-- | Experimental checked execution of a core step. Import this module
-- qualified alongside "Backend.Arena" for execution limits and statistics.
-- Each call predicts from the staged input and current state while holding
-- the session lock. Only a successful admitted step commits state.
--
-- 'requirementsModel' identifies the model used by t'Demand' and t'Budget'.
-- Its work and space bounds give no wall-clock or process memory guarantee.
-- The host separately limits session arrays at opening and simulation fuel
-- per record. The ordinary arena forecast cannot authorize a checked step.
module Backend.Arena.Checked
  ( Program, prepare, Session, Scratch(..), reservation, open, openSeeded
  , OpenError(..), Budget(..), advance, Result(..), Limit(..), Stop(..)
  , requirementsModel, Demand(..)
  ) where

import qualified Backend.Arena as A
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Planner as Planner
import qualified Backend.Arena.Prediction as W
import Backend.Arena.Requirements (requirementsModel, Demand(..))
import qualified Backend.Arena.Requirements as D
import qualified Backend.Arena.Session as S
import Control.Monad (when)
import Control.Monad.ST
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except
import Core.Library (compile)
import Core.Term (Term)
import Numeric.Natural (Natural)

-- | Immutable step tape and storage decisions, shareable across sessions.
data Program = Program !M.Flat !(M.Stage Int) !Natural

-- | Serialized access to one state and a private prediction workspace.
-- A checked session can only be advanced through this module.
data Session = Session !S.Session !A.Limits !(W.Workspace RealWorld)

-- | Separate storage for the boundary snapshot and simulated execution.
data Scratch = Scratch
  { predictionCells :: !Int -- ^ Value cells, including the copied address range.
  , predictionWords :: !Int -- ^ 64-bit words per scratch bank, at least one.
  } deriving (Eq,Show)

-- | Inclusive per-record limits. Fuel pays for simulated instructions,
-- value visits, arithmetic prefix scans and addition expansion. It excludes
-- parsing, snapshot copying, reclamation, live execution and callbacks.
data Budget = Budget
  { maxWork :: !Natural  -- ^ Upper bound on 'work' in dispatch work units.
  , maxSpace :: !Natural -- ^ Upper bound on 'space' in logical payload bytes.
  , fuel :: !Int         -- ^ Native prediction units. Negative values are invalid.
  } deriving (Eq,Show)

-- | Preparation and initialization failures.
data OpenError
  = InvalidProfile          -- ^ Invalid limits or unrepresentable array sizes.
  | ArraysRequired !Natural -- ^ Required combined array allowance in bytes.
  | SeedFailure !A.Failure  -- ^ Parsing or counting the initial state failed.
  | PlanError !String       -- ^ Step preparation or staging linkage failed.
  deriving (Eq,Show)

-- | Exceeded limits in report order. The first two come from t'Budget',
-- the remaining three from the session's 'A.Limits'.
data Limit = Work | Space | Instructions | Cells | BankWords deriving (Eq,Show)

-- | Prediction stopped without establishing a demand.
data Stop
  = SnapshotTooLarge -- ^ The staged address range exceeds scratch capacity.
  | OutOfFuel        -- ^ The prediction budget ran out.
  | TooWide          -- ^ Scratch banks or the predictor's 1024-bit measurement limit were exceeded.
  | StorageFull      -- ^ The simulation exhausted scratch cells.
  | Inconsistent     -- ^ An internal boundary or staging invariant failed.
  deriving (Eq,Show)

-- | Only 'Declined' and 'Admitted' carry a completed report.
data Result
  = InvalidBudget             -- ^ Negative fuel. No input was read.
  | StagingFailed !A.Failure  -- ^ Parsing, counting or building the boundary failed.
  | Incomplete !Stop          -- ^ No decision about the program budget.
  | Declined !Demand ![Limit] -- ^ All exceeded limits. No live step ran.
  | Admitted !Demand !(Either A.Failure A.Step)
    -- ^ Execution was authorized. A failure preserves state and a successful step commits.
  deriving Show

-- | Compile a core step and link each terminal storage choice to its tape.
prepare :: Term -> Either OpenError Program
prepare step = do
  let graph = G.lower G.Branch (compile True step)
  plan <- either (Left . PlanError . show) Right (M.prepareChecked graph)
  (flat,route) <- either (Left . PlanError) Right (M.flattenStaged plan (Planner.staging graph))
  pure (Program flat route (W.fixed plan flat))

-- | Combined array payload allowance in bytes for one session. Includes
-- the plan once, live and scratch arrays, parser, temporary memo tables
-- and output digit buffer. Excludes compilation, boxed values, callbacks
-- and runtime overhead. Compare this with a host allowance separately
-- from the per-step 'maxSpace' limit.
reservation :: Program -> A.Limits -> Scratch -> Either OpenError Natural
reservation (Program flat@(M.Flat plan _ _) _ base) l (Scratch pc pw) = do
  let c = A.cells l
      p = A.parseSlots l
      w = A.bankWords l
      n = fromIntegral :: Int -> Natural
  when (minimum [c,p,pc,A.inputBytes l,A.outputBytes l,A.instructions l] < 0 ||
        maximum [c,p,pc] > maxBound `div` 8 ||
        min w pw < 1 || max w pw > maxBound `div` 32) (Left InvalidProfile)
  let vectors = 8*(17+n (M.slots (M.layout plan))+n (M.fuelSlots flat))
  pure (base+49*n c+52*n w+9*n p+vectors+25*n pc+32*n pw)

-- | Start at state zero. The last argument caps combined array payload
-- bytes. Invalid limits and insufficient allowances fail before allocation.
open :: Program -> A.Limits -> Scratch -> Natural -> IO (Either OpenError Session)
open program l scratch allowance = initialize program l scratch allowance Nothing

-- | Start from one serialized state, subject to the ordinary input limits.
-- Validation and the allowance check precede the first seed callback.
openSeeded :: Program -> A.Limits -> Scratch -> Natural -> IO (Maybe Char)
           -> IO (Either OpenError Session)
openSeeded program l scratch allowance seed = initialize program l scratch allowance (Just seed)

initialize :: Program -> A.Limits -> Scratch -> Natural -> Maybe (IO (Maybe Char))
           -> IO (Either OpenError Session)
initialize program@(Program flat route base) l scratch@(Scratch c w) allowance seed = runExceptT $ do
  required <- except (reservation program l scratch)
  when (required > allowance) (throwE (ArraysRequired required))
  let limits = B.Limits (A.cells l) (A.bankWords l) (A.inputBytes l) (A.parseSlots l) (A.outputBytes l)
  ws <- withExceptT (const InvalidProfile) $
    B.vm (W.forStep c w flat route base)
  session <- withExceptT SeedFailure $ ExceptT $
    S.initialize S.Deferred M.OnFull limits (A.instructions l) flat seed
  pure (Session session l ws)

-- | Read a record up to 'Nothing', predict, then run the step only if all
-- limits hold. The sink receives canonical output. The final callback must
-- acknowledge framing and flushing before commit. Neither output callback
-- runs on a refusal or incomplete prediction.
--
-- Calls on one session serialize. Callbacks must not re-enter that session.
-- Exceptions propagate after rollback. Input already read and output
-- already delivered cannot be rolled back. Resupply the record on retry.
advance :: Session -> Budget -> IO (Maybe Char) -> (Char -> IO ()) -> IO () -> IO Result
advance (Session session l ws) (Budget t s k) source sink finish
  | k < 0 = pure InvalidBudget
  | otherwise = do
      outcome <- S.advanceGuarded gate session source sink finish
      pure $ case outcome of
        S.StagingFailed err -> StagingFailed err
        S.Rejected reason -> reason
        S.Admitted d result -> Admitted d result
  where
    gate live root = runExceptT $ do
      let snapshotError M.Exhausted = Incomplete SnapshotTooLarge
          snapshotError _ = Incomplete Inconsistent
      _ <- withExceptT snapshotError (B.vm (W.loadBoundary ws live root))
      attempt <- liftIO (stToIO (W.predict ws root k))
      d <- case attempt of
        Left err -> throwE $ Incomplete $ case err of
          W.OutOfFuel -> OutOfFuel
          W.TooWide -> TooWide
          W.Capacity -> StorageFull
          W.BadBoundary -> Inconsistent
        Right (D.NeedCore{},_,_) -> throwE (Incomplete Inconsistent)
        Right (D.Exact r,_,_) -> pure r
      let failed = [Work | work d > t] ++ [Space | space d > s] ++
            [Instructions | instructions d > fromIntegral (A.instructions l)] ++
            [Cells | capacity d > fromIntegral (A.cells l)] ++
            [BankWords | width d > fromIntegral (A.bankWords l)]
      if null failed then pure d else throwE (Declined d failed)

-- | Experimental, fixed-capacity execution of a core step. Limits and
-- counters describe this engine only. The opt-in native forecast is
-- experimental and provides no physical time or process memory guarantee.
-- See "Backend.Arena.Checked" for sessions with per-record budget checks.
module Backend.Arena
  ( Program, prepare, prepareCompiled, preservesState, Session, Limits(..), defaultLimits, open, openSeeded, advance, advanceVal
  , prepareForecast, Forecast(..), forecastModel, dispatchCells
  , Failure(..), Step(..), Report(..), Stats(..)
  ) where

import Backend.Arena.Boundary (Report(..))
import qualified Backend.Arena.Boundary as B
import Backend.Arena.Cost (Forecast(..), forecast, forecastModel)
import qualified Backend.Arena.Graph as G
import Backend.Arena.Machine (Failure(..), Stats(..))
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Recursive as Recursive
import qualified Backend.Arena.ScalarMap as Map
import Backend.Arena.Session (Session, Step(..), advance, advanceVal)
import qualified Backend.Arena.Session as S
import Control.Applicative ((<|>))
import Core.Library (compile)
import Core.Term (Term)
import Core.Value (Val)
import qualified Data.IntSet as IS
import Numeric.Natural (Natural)
import Surface.Compile (Compiled, cStep, cRecursion)

-- | Immutable code and root maps. A program can serve multiple sessions.
data Program = Program !M.Flat !Bool !(Maybe S.Specialization) | Invalid !Failure

-- | Select intrinsics, lower branches and prepare a flat instruction tape.
prepare :: Term -> Program
prepare = either Invalid fst . prepareForecast

-- | Also consider sharing recursive calls using surface compiler metadata.
prepareCompiled :: Compiled -> Program
prepareCompiled = either Invalid fst . prepareWith . Right

-- | Compile once for execution and forecasting. The function accepts
-- canonical previous state and input, in that order. It follows the full
-- logical path without session limits and may itself be expensive.
prepareForecast :: Term -> Either Failure (Program, Val -> Val -> Forecast)
prepareForecast = prepareWith . Left

prepareWith :: Either Term Compiled -> Either Failure (Program, Val -> Val -> Forecast)
prepareWith source = do
  let term = either id cStep source
      graph = G.lower (compile True term)
  (plan,scheduled) <- M.prepareScheduled graph
  let tape = M.flatten plan
      scalar p steps heap state input = B.vm (Map.execute p steps heap state input)
      specialized = (scalar <$> Map.recognize graph tape) <|>
                    (either (const Nothing) cRecursion source >>= \p -> Recursive.prepare p scheduled)
  pure (Program tape (unchanged graph) specialized, forecast scheduled)

-- | Conservative value-cell peak during dispatch, allowing no reclamation.
dispatchCells :: Forecast -> Natural
dispatchCells f = entryCells f + freshCells f

-- | 'open' validates the configuration before allocating a session.
-- All limits except bank width can be zero. Framing is the caller's work.
data Limits = Limits
  { cells :: !Int          -- ^ Shared cells for values, annotations and staging.
  , bankWords :: !Int      -- ^ 64-bit words per arithmetic bank, at least one.
  , inputBytes :: !Int     -- ^ UTF-8 bytes per record.
  , parseSlots :: !Int     -- ^ Pending values and delimiters.
  , outputBytes :: !Int    -- ^ Canonical ASCII bytes per output.
  , instructions :: !Int   -- ^ Flat instructions per step, including halt.
  } deriving (Eq, Show)

-- | Starting policy for experimentation. No guarantee that any given
-- program fits, or that the limits bound elapsed time or process memory.
defaultLimits :: Limits
defaultLimits = Limits 65536 256 1048576 65536 1048576 2000000

-- | Start an independent session at state zero. Collections during
-- dispatch occur on exhaustion. Host reclamation uses deferred sweeps.
-- Supply one record per 'advance' call. Its last callback acknowledges
-- output completion before state commits. Callbacks must not re-enter
-- this session. Exceptions propagate after rollback, which cannot undo
-- bytes already accepted by the sink.
open :: Limits -> Program -> IO (Either Failure Session)
open l program = initialize l program Nothing

-- | Resume from one serialized state, subject to the same parsing and
-- storage limits as input. No step runs during initialization.
openSeeded :: Limits -> Program -> IO (Maybe Char) -> IO (Either Failure Session)
openSeeded l program source = initialize l program (Just source)

initialize :: Limits -> Program -> Maybe (IO (Maybe Char)) -> IO (Either Failure Session)
initialize _ (Invalid err) _ = pure (Left err)
initialize l (Program program _ specialization) seed =
  S.open specialization M.OnFull boundary (instructions l) program seed
  where
    boundary = B.Limits (cells l) (bankWords l) (inputBytes l) (parseSlots l) (outputBytes l)

-- | True proves that every step returns its original state. False also
-- covers programs for which the proof is inconclusive.
preservesState :: Program -> Bool
preservesState (Program _ same _) = same
preservesState (Invalid _) = False

-- Before last-use slot reuse, SSA ref 0 is ((|s|,|i|),(s,i)).
-- Track projections and results in scope. Branch-local facts cannot escape
-- except through a result proved in both arms.
unchanged :: G.Graph -> Bool
unchanged = check IS.empty IS.empty IS.empty
  where
    check values states results (G.Block ops out) = go values states results ops
      where
        go _ _ rs [] = IS.member out rs
        go vs ss rs ((r,instr):rest) = case instr of
          G.Simple (G.RightOf 0) -> go (IS.insert r vs) ss rs rest
          G.Simple (G.LeftOf v) | IS.member v vs -> go vs (IS.insert r ss) rs rest
          G.Simple (G.Cons s _) | IS.member s ss -> proved
          G.Choose _ l h | check vs ss rs l && check vs ss rs h -> proved
          _ -> go vs ss rs rest
          where proved = go vs ss (IS.insert r rs) rest

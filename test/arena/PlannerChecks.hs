module PlannerChecks (checks) where

import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Planner as P
import qualified Backend.Arena.Prediction as W
import Backend.Arena.Requirements (Demand(..),Result(..))
import qualified Backend.Arena.Session as S
import BoundaryChecks (sourceFor)
import Control.Monad (forM_,unless)
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Except (runExceptT)
import Core.Eval (evalWith)
import Core.Library (compile,divmodT)
import Core.Term
import Core.Value
import Data.Bits (bit)

-- Reuse one workspace across both arms. Refuse each record so the
-- reference boundary always has zero state, even after a wide input.
compareReports :: Term -> M.Stage () -> [Val] -> IO ()
compareReports body expected inputs = do
  let graph = G.lower G.Branch (compile True (Snd >>> Snd >>> body))
      stages = P.staging graph
      oracle = evalWith True (P.accounting graph)
      plan = M.prepare graph
  unless (stages == expected) (fail (show (body,stages,expected)))
  Right (flat,route) <- pure (M.flattenStaged plan stages)
  let base = W.fixed plan flat
      limits = B.Limits 256 8 1024 64 1024
  Right ws <- runExceptT (B.vm (W.forStep 256 8 flat route base))
  Right session <- S.openWith S.Deferred M.OnFull limits 1000 flat
  let gate heap root = do
        Right _ <- runExceptT (B.vm (W.loadBoundary ws heap root))
        Right (Exact report,_,_) <- stToIO (W.predict ws root 20000)
        pure (Left report)
  forM_ inputs $ \v -> do
    src <- sourceFor (showVal v)
    S.Rejected actual <- S.advanceGuarded gate session src (const (fail "output")) (fail "ack")
    let boundary = pairV (pairV zeroV (N (nodeCount v))) (pairV zeroV v)
        c = capacity actual
        w = width actual
        fields = foldr (pairV . N) (N w) [work actual,instructions actual,fresh actual,c]
    unless (oracle boundary == fields && space actual == base+25*c+32*w)
      (fail (show (body,v,actual,oracle boundary)))

checks :: IO ()
checks = do
  let wide = pairV (N 1) (N (bit 128))
      choose = cond Fst Snd (Pair (Snd >>> Fst) (Snd >>> Snd))
  -- The last instruction can construct a pair without defining the result.
  let ops = [(1,G.Simple G.Const),(2,G.Simple (G.Cons 1 1))]
  unless (P.staging (G.Block ops 1) == M.Whole && P.staging (G.Block ops 2) == M.Child)
    (fail "final pair ignored the result slot")
  -- A loop followed by a pair can produce either a tree or a compressed numeral.
  compareReports (Pair Zero (Repeat (go Id))) M.Child
    [pairV (N n) v | n <- [0,3], v <- [wide,N 3,N (bit 128)]]
  compareReports choose (M.Fork () M.Whole M.Child)
    [pairV flag v | v <- [wide,N 3,zeroV], flag <- [zeroV,N 1]]
  compareReports divmodT M.Child [wide,N 3]
  compareReports (Repeat (go Id)) M.Whole [pairV (N n) wide | n <- [0,1,3]]

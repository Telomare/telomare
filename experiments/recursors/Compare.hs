-- Use the seed as an independent checker. Probe is a temporary copy of
-- Surface.Prove exposing its internal operations, without changing them.
module Compare (survey, direct, baseline) where

import Data.Graph (SCC(..))
import Data.List (transpose)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import qualified Data.Map as M
import Data.Maybe (isJust)
import qualified Data.Set as S

import qualified Probe as P
import Surface.IR
import Surface.Linear (Lin)
import qualified Surface.Transition as T
import Recursor
import Lengths

-- A cheaper alternative for the body proof alone. Forget each self-call
-- result without reconstructing a recursor. Still needs a descent proof!
baseline :: Int -> Block -> Block
baseline i (Block ss a) = Block (map stmt ss) a
  where
    sub = baseline i
    stmt (SLet x (RCall j _ _ _)) | j == i = SUniversal x
    stmt (SLet x (RIf c t e)) = SLet x (RIf c (sub t) (sub e))
    stmt (SOblig ob b) = SOblig ob (sub b)
    stmt (SAssume b) = SAssume (sub b)
    stmt s = s

-- Only the independent body obligation, with no facts from callers.
-- The original loop membership keeps SDecr live even after abstraction.
direct :: P.Cx -> Inst -> Block -> Bool
direct cx f body
  | not (P.needsProof IS.empty body) = True
  | otherwise = P.gBudget end > 0 && S.null (P.gFails end)
  where
    ctx = cx { P.cxZero = IM.empty, P.cxSpine = IM.empty }
    block = fst (P.slice (P.InstanceProof IS.empty) P.Unused body)
    start = P.G 0 S.empty 4096 2000 False IS.empty M.empty
    (_,end) = P.unPM action P.emptyW start
    action = do
      args <- mapM (const (P.SAt <$> P.freshAtom)) (instParams f)
      P.execBlock ctx P.Direct (instId f) (M.fromList (zip (instParams f) args)) block

-- Erasure of a proof host can leave a free name where a callback
-- supplied an arbitrary answer. Keep its binder in this proof view.
computations :: Block -> Block
computations (Block ss a) = Block (concatMap keep ss) a
  where
    keep (SLet x (RIf c t e)) = [SLet x (RIf c (computations t) (computations e))]
    keep s@SLet{} = [s]
    keep s@SUniversal{} = [s]
    keep _ = []

-- Compare equation candidates under the same one-step proof, without
-- borrowing facts about helpers. Only the body used for checking varies.
evidence :: P.Cx -> Inst -> Rec -> (Maybe Lin,Maybe Lin,Maybe Lin,Maybe Lin,Bool)
evidence cx f rec = (seed g,seed sliced,seed scoped,eq,maybe False (valid scoped . P.Exact) eq)
  where
    i = instId f
    g = f { instBody = erase (instBody f) }
    bare = cx { P.cxZero = IM.empty, P.cxSpine = IM.empty }
    view b = g { instBody = fst (P.slice (P.InstanceProof IS.empty) P.Spine b) }
    sliced = view (instBody g)
    scoped = view (computations (instBody f))
    valid body c = P.checkSpine (bare { P.cxSpine = IM.singleton i [c] }) c i body
    candidates = P.equations bare i g
    seed body = case [l | c@(P.Exact l) <- candidates, valid body c] of
      l:_ -> Just l
      [] -> Nothing
    eq = equation f rec

-- Counts are per specialized recursive body before erasure. The
-- self-hosting entries currently have only singleton components.
survey :: String -> Program -> String
survey label p = unwords (label : map show totals)
  where
    fs = progInsts p
    groups = T.bodyGroups fs
    rows = map row [i | CyclicSCC [i] <- groups]
    totals = map (length . filter id) (transpose (replicate 13 False : rows))
    erased = progInsts (eraseProgram p)
    cx = P.context fs groups erased
    recs = schemes p
    row i = True : case IM.lookup i recs of
      Nothing -> replicate 12 False
      Just rec ->
        let f = fs IM.! i
            b = instBody f
            goal = P.needsProof IS.empty b
            (old,small,scoped,new,valid) = evidence (cx { P.cxInsts = erased }) f rec
        in [True, null (updates rec), isJust (instMeasure f), goal,
            goal && direct cx f b, goal && direct cx f (baseline i b),
            goal && direct cx f (abstractCases f rec), isJust old,
            isJust small, isJust scoped, isJust new, scoped /= new || (isJust new && not valid)]

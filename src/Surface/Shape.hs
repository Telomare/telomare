-- | Sufficient conditions for nonzero results of successful calls.
-- The prover uses their contrapositives when splitting on a folded result.
module Surface.Shape (Claims, summaries, Causes(..), lower, infer, check, conditional) where

import Data.Graph (SCC, flattenSCC)
import qualified Data.IntMap.Lazy as Lazy
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import qualified Data.Map.Lazy as M

import Surface.IR

-- Each formula gives a sufficient condition for a nonzero value.
-- Keep let sharing. Inlining arguments here can duplicate whole subgraphs.
data Rule = Unknown | Certain | Ref Name | Let Name Rule Rule
          | Both Rule Rule | EitherOf Rule Rule | Call Int [Rule]
type Rules = IM.IntMap ([Name], Rule)
type Claims = IM.IntMap IS.IntSet

-- The only part that knows the computational IR. Work on erased instances.
lower :: IM.IntMap Inst -> Rules
lower = IM.map (\i -> (instParams i, block (instBody i)))
  where
    atom (AVar name) = Ref name
    atom (ANat 0) = Unknown
    atom (ANat _) = Certain
    block (Block ss a) = foldr bind (atom a) ss
    bind (SLet name r) = Let name (rhs r)
    bind (SUniversal name) = Let name Unknown
    bind _ = id
    rhs (RAtom a) = atom a
    rhs (RPair _ _) = Certain
    rhs (RFst _) = Unknown
    rhs (RSnd _) = Unknown
    rhs (RPrim _ _ _) = Unknown
    rhs (RCall f args _ _) = Call f (map atom args)
    -- A nonzero test selects yes. Otherwise we need both alternatives.
    rhs (RIf c yes no) = Both (block yes) (EitherOf (atom c) (block no))

-- Keep unconditional evidence distinct from the set of all parameters.
data Causes = Always | From IS.IntSet deriving (Eq)
type Evidence = IM.IntMap Causes

both, eitherOf :: Causes -> Causes -> Causes
both Always b = b
both a@(From ps) _ | IS.null ps = a
both a Always = a
both (From a) (From b) = From (IS.intersection a b)
eitherOf Always _ = Always
eitherOf _ Always = Always
eitherOf (From a) (From b) = From (IS.union a b)

positions :: [Name] -> IS.IntSet
positions names = IS.fromDistinctAscList [0 .. length names - 1]

-- Keep the results lazy. A query should force only the relevant groups.
conditional :: Rules -> Evidence -> Claims
conditional rules = Lazy.intersectionWith project rules
  where
    project (names,_) Always = positions names
    project _ (From ps) = ps

derive :: Evidence -> ([Name], Rule) -> Causes
derive claims (names, rule) =
  go (M.fromList (zip names [From (IS.singleton i) | i <- [0..]])) rule
  where
    none = From IS.empty
    go env r = case r of
      Unknown -> none
      Certain -> Always
      Ref x -> M.findWithDefault none x env
      Let x v body -> go (M.insert x (go env v) env) body
      Both a b -> both (go env a) (go env b)
      EitherOf a b -> eitherOf (go env a) (go env b)
      Call f args -> case IM.findWithDefault none f claims of
        Always -> Always
        From ps -> foldr eitherOf none [go env a | (i,a) <- zip [0..] args, IS.member i ps]

-- Remove unsupported candidates simultaneously, including across mutual
-- recursion. Each changing round drops an unconditional or positional claim.
infer :: Evidence -> Rules -> Evidence
infer known rules = loop (IM.map (const Always) rules)
  where
    loop cs =
      let step = IM.map (derive (Lazy.union cs known)) rules
          next = IM.intersectionWith both cs step
      in if next == cs then cs else loop next

-- Replay one input hypothesis at a time with Booleans. This checker does
-- not trust the search order, the set operations, or convergence.
check :: Evidence -> Rules -> Evidence -> Bool
check known rules cs = all valid (IM.toList cs)
  where
    available = Lazy.union cs known
    valid (f, claim) = case IM.lookup f rules of
      Nothing -> False
      Just (names, r) -> case claim of
        Always -> run M.empty r
        From ps -> ps `IS.isSubsetOf` positions names &&
          all (\p -> run (M.fromList (zip names [i == p | i <- [0..]])) r) (IS.toList ps)
    run env r = case r of
      Unknown -> False
      Certain -> True
      Ref x -> M.findWithDefault False x env
      Let x v body -> run (M.insert x (run env v) env) body
      Both a b -> run env a && run env b
      EitherOf a b -> run env a || run env b
      Call f args -> case IM.lookup f available of
        Nothing -> False
        Just Always -> True
        Just (From ps) -> or [run env a | (i,a) <- zip [0..] args, IS.member i ps]

-- | Reuse the prover's callee-first groups. Erasure can only remove edges.
-- Install a shared, deferred solution per group so overlapping queries
-- never re-solve a callee or force erasure of unrelated bodies.
summaries :: [SCC Int] -> IM.IntMap Inst -> Claims
summaries groups insts = conditional rules (foldl' add IM.empty groups)
  where
    rules = lower insts
    add known group =
      let local = IM.restrictKeys rules (IS.fromList (flattenSCC group))
          proposed = infer known local
          verified = check known local proposed
          result f _ | verified = proposed IM.! f
                     | otherwise = From IS.empty
      in Lazy.union (Lazy.mapWithKey result local) known

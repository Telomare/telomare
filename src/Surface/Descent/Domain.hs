-- | Abstract values for structural descent. Local alternatives are scoped
-- to one SSA instance. Only implications about formal parameters cross calls.
module Surface.Descent.Domain
  ( Facts, shapes, empty, refine
  , Value, Shape(Projection, Literal, Pair), one, unknown, feasible
  , path, origin, outcome, merge, field, primitive
  , Summary, summarize, instantiate
  ) where

import Control.Monad (foldM)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (inits)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import Numeric.Natural (Natural)

import Core.Library (Prim(..))
import Surface.IR

-- Parameter paths have a known shape (True means pair), with pair
-- facts closed under prefixes. A conditional result can additionally
-- have a restricted set of alternatives. Missing keys are unconstrained.
data Facts = Facts
  { shapes :: M.Map Origin Bool
  , choices :: M.Map Name IS.IntSet
  }

empty :: Facts
empty = Facts M.empty M.empty

-- Nothing is an infeasible edge. Just empty is an unconstrained edge.
type Edge = Maybe Facts

-- Sequential composition accumulates facts, rejecting contradictions.
refine :: Facts -> Facts -> Edge
refine (Facts a xs) (Facts b ys)
  | or (M.intersectionWith (/=) a b) = Nothing
  | or (M.intersectionWith IS.disjoint xs ys) = Nothing
  | otherwise = Just (Facts (M.union a b) (M.unionWith IS.intersection xs ys))

-- At a join keep only facts that hold on every feasible incoming edge.
-- An alternative possible on either edge is still possible afterwards.
join :: Edge -> Edge -> Edge
join Nothing b = b
join a Nothing = a
join (Just (Facts a xs)) (Just (Facts b ys)) =
  Just (Facts (M.filterWithKey (\k v -> M.lookup k b == Just v) a)
              (M.intersectionWith IS.union xs ys))

-- Keep a constructed pair's fields together, including the facts under
-- which it was returned. Only a projection can identify a parameter
-- subtree. In particular a freshly built pair never has an origin.
type Value = [(Facts, Shape)]
data Shape
  = Projection Origin
  | Literal Natural
  | Pair Value Value
  | Opaque Edge Edge  -- only implications for nonzero and zero remain

one :: Shape -> Value
one v = [(empty,v)]

unknown :: Value
unknown = one (Opaque (Just empty) (Just empty))

-- Substituting one value for another still requires a single exact path.
path :: Value -> Maybe Origin
path ((_,Projection o):rest) | all agrees rest = Just o
  where
    agrees (_,Projection p) = o == p
    agrees _ = False
path _ = Nothing

outcome :: Bool -> Value -> Edge
outcome yes = foldl' join Nothing . map possible
  where
    possible (given,v) = evidence v >>= refine given
    evidence (Projection o@(i,p)) = Just (empty { shapes = known })
      where
        known | yes = M.fromDistinctAscList [((i,q),True) | q <- inits p]
              | otherwise = M.singleton o False
    evidence (Opaque t f) = if yes then t else f
    evidence (Literal n) | (n /= 0) == yes = Just empty
    evidence Pair{} | yes = Just empty
    evidence _ = Nothing

under :: Facts -> Value -> Value
under env vs = [(both,v) | (given,v) <- vs, Just both <- [refine env given]]

-- Bound the width at each join and projection. Never truncate the list:
-- an omitted alternative could be the only one returning the parent.
-- Retain the ordinary must analysis even when field tracking gives up.
bounded :: Value -> Value
bounded vs
  | null (drop 32 vs) = vs
  | Just o <- path vs = one (Projection o)
  | otherwise = one (Opaque (outcome True vs) (outcome False vs))

-- The fresh SSA name identifies this choice, even when the condition
-- itself is opaque. Projections inherit its index, so testing a tag
-- also narrows a payload that was extracted before the test.
merge :: Name -> Facts -> Value -> Facts -> Value -> Value
merge x yes t no f = bounded (zipWith mark [0..] (under yes t ++ under no f))
  where
    mark i (fs,v) = (fs { choices = M.insert x (IS.singleton i) (choices fs) },v)

field :: Bool -> Value -> Value
field side vs = bounded [r | (given,v) <- vs, r <- under given (child v)]
  where
    child (Projection (i,p)) = one (Projection (i,p ++ [side]))
    child (Pair l r) = if side then r else l
    child (Literal n) = one (Literal (if side && n > 0 then n - 1 else 0))
    child Opaque{} = unknown

feasible :: Facts -> Value -> Value
feasible env = filter (\(given,_) -> isJust (refine env given))

-- A call can choose among strict paths. Check each parent under both
-- the facts at the call and those on the edge that produced this value.
-- A single unknown or unguarded alternative invalidates the evidence.
origin :: Facts -> Value -> Maybe CallOrigin
origin env vs = traverse strict vs >>= callOrigin
  where
    strict (given,Projection o@(i,p@(_:_)))
      | let parent = (i,init p)
      , any (\fs -> M.lookup parent (shapes fs) == Just True) [env,given] = Just o
    strict _ = Nothing

-- Spine length is zero exactly for the empty tree. Comparisons transmit
-- truth, never a projection. A sum is zero iff both operands are zero.
primitive :: Prim -> Value -> Value -> Value
primitive PLt [(_,Literal 0)] v = one (Opaque (outcome True v) (outcome False v))
primitive PEq [(_,Literal 0)] v = one (Opaque (outcome False v) (outcome True v))
primitive PEq v [(_,Literal 0)] = one (Opaque (outcome False v) (outcome True v))
primitive PAdd a b = one (Opaque positive zero)
  where
    positive = join (outcome True a) (outcome True b)
    zero = do
      x <- outcome False a
      y <- outcome False b
      refine x y
primitive _ _ _ = unknown

-- Keep impossible outcomes distinct from outcomes without implications.
-- In particular, never export a callee's local choice identifiers.
type Implication = Maybe (M.Map Origin Bool)
data Summary = Summary Implication Implication

summarize :: Value -> Summary
summarize v = Summary (edge True) (edge False)
  where
    edge b = compact . shapes <$> outcome b v
    -- Calling the same helper on both children can double the number
    -- of paths at each dependency level. On overflow, weaken the
    -- implication to facts about whole parameters only.
    compact xs
      | M.size xs <= 32 = xs
      | otherwise = M.filterWithKey (\(_,p) _ -> null p) xs

-- Interpret each formal path using the caller's actual values. This also
-- works for constructed arguments and for arguments with several origins.
-- The result itself has no known path, even when both outcomes are precise.
instantiate :: Summary -> [Value] -> Value
instantiate (Summary yes no) args = one (Opaque (apply yes) (apply no))
  where
    actuals = IM.fromDistinctAscList (zip [0..] args)
    apply edge = edge >>= foldM require empty . M.toList
    require fs ((i,p),b) = do
      let actual = IM.findWithDefault unknown i actuals
      evidence <- outcome b (foldl' (flip field) actual p)
      refine fs evidence

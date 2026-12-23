-- | Abstract values for structural descent. Local alternatives are scoped
-- to one SSA instance. Only implications about formal parameters cross calls.
module Surface.Descent.Domain
  ( Facts, shapes, empty, refine
  , Value, Shape(Projection, Literal, Pair), one, unknown, feasible
  , path, origin, outcome, merge, field, primitive
  , Summary, summarize, instantiate, hypothesis, suffixParams
  ) where

import Control.Applicative ((<|>))
import Control.Monad (foldM)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (inits)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust, listToMaybe, mapMaybe)
import Numeric.Natural (Natural)

import Runtime.Primitive (Prim(..))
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

meet :: Edge -> Edge -> Edge
meet x y = do
  a <- x
  b <- y
  refine a b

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
  | Opaque Edge Edge Suffixes  -- truth implications and right-spine containment

one :: Shape -> Value
one v = [(empty,v)]

unknown :: Value
unknown = opaque (Just empty) (Just empty)

opaque :: Edge -> Edge -> Value
opaque t f = one (Opaque t f M.empty)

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
    evidence (Opaque t f _) = if yes then t else f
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
  | otherwise = opaque (outcome True vs) (outcome False vs)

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
    -- The tail of any suffix omits at least the original first cell
    -- when one exists. The head has no such relationship.
    child (Opaque _ _ bases) | side =
      one (Opaque (Just empty) (Just empty) (M.map (const Nothing) bases))
    child Opaque{} = unknown

feasible :: Facts -> Value -> Value
feasible env = filter (\(given,_) -> isJust (refine env given))

-- A call can choose among strict paths. Check each parent under both
-- the facts at the call and those on the edge that produced this value.
-- Failing that, try a common suffix base, just as for a helper result.
-- This covers further tails of a strict child, including a zero arm
-- from a partial projection whose precondition is checked separately.
origin :: Facts -> Value -> Maybe CallOrigin
origin env vs = (traverse strict vs >>= callOrigin)
            <|> (suffix env (suffixes vs) >>= callOrigin . pure)
  where
    strict (given,Projection o@(i,p@(_:_)))
      | let parent = (i,init p)
      , any (\fs -> M.lookup parent (shapes fs) == Just True) [env,given] = Just o
    strict (given,Opaque _ _ bases) = refine env given >>= \here -> suffix here bases
    strict _ = Nothing
    suffix here bases =
      let pair o = M.lookup o (shapes here) == Just True
          -- Prefer the most specific enclosing subtree on a spine.
          witness (o@(i,p),same)
            | pair o, Nothing <- same >>= refine here = Just (i,p ++ [True])
            | not (null p), pair (i,init p) = Just o
            | otherwise = Nothing
      in listToMaybe (mapMaybe witness (M.toDescList bases))

-- Spine length is zero exactly for the empty tree. Comparisons transmit
-- truth, never a projection. Only the cut between zero and one determines
-- the shape on both edges. Other thresholds can still prove nonemptiness.
primitive :: Prim -> Value -> Value -> Value
primitive PLt [(_,Literal 0)] v = opaque (outcome True v) (outcome False v)
primitive PLt v [(_,Literal k)] | k > 0 =
  opaque (if k == 1 then outcome False v else Just empty) (outcome True v)
-- Even with a variable lower bound, a < b implies b has a cell.
-- Conversely a >= b requires a cell in a or an empty b. Keep the
-- common consequences even when b is a computed bound.
primitive PLt a b = opaque (outcome True b) (join (outcome True a) (outcome False b))
primitive PEq [(_,Literal k)] v = equalLiteral k v
primitive PEq v [(_,Literal k)] = equalLiteral k v
primitive PAdd a b = opaque positive zero
  where
    positive = join (outcome True a) (outcome True b)
    zero = meet (outcome False a) (outcome False b)
primitive _ _ _ = unknown

equalLiteral :: Natural -> Value -> Value
equalLiteral 0 v = opaque (outcome False v) (outcome True v)
equalLiteral _ v = opaque (outcome True v) (Just empty)

-- Keep impossible outcomes distinct from outcomes without implications.
-- In particular, never export a callee's local choice identifiers.
type Implication = Maybe (M.Map Origin Bool)
data Summary = Summary Implication Implication (IM.IntMap Implication)

-- A key says the result is a suffix of that projection, possibly the
-- entire value. The edge is necessary for returning it unchanged AND
-- nonempty. Nothing therefore guarantees progress on a nonempty base.
type Suffixes = M.Map Origin Edge

-- Zero is a suffix of every tree. Only alternatives that can return a
-- pair constrain the choice of base. If none can, claim no particular base.
suffixes :: Value -> Suffixes
suffixes vs = case mapMaybe bases vs of
  [] -> M.empty
  m:ms -> foldl' (M.intersectionWith join) m ms
  where
    bases alt@(_,v) = do
      fs <- outcome True [alt]
      pure (M.map (meet (Just fs)) (ofShape fs v))
    ofShape _ (Projection o) = spine o
    ofShape _ (Opaque _ _ known) = known
    -- A helper can return the matched cons by rebuilding its two
    -- fields. Without the pair guard, rebuilding zero produces (0,0).
    ofShape fs (Pair l r)
      | Just (i,p) <- path l, not (null p), not (last p)
      , let q = init p
      , path r == Just (i,q ++ [True])
      , M.lookup (i,q) (shapes fs) == Just True = spine (i,q)
    ofShape _ _ = M.empty
    spine o@(i,p) = M.insert o (Just empty) (parents p)
      where
        parents q | not (null q), last q = M.insert (i,init q) Nothing (parents (init q))
                  | otherwise = M.empty

-- For induction over an already bounded component assume only weak
-- suffix containment. Never assume progress or a particular truth value.
hypothesis :: IS.IntSet -> Summary
hypothesis positions = Summary anyShape anyShape (IM.fromSet (const anyShape) positions)
  where anyShape = Just M.empty

suffixParams :: Summary -> IS.IntSet
suffixParams (Summary _ _ bases) = IM.keysSet bases

summarize :: Value -> Summary
summarize v = Summary (edge True) (edge False) roots
  where
    roots = IM.fromList [ (i,compact . shapes <$> same)
                        | ((i,[]),same) <- M.toList (suffixes v) ]
    edge b = compact . shapes <$> outcome b v
    -- Calling the same helper on both children can double the number
    -- of paths at each dependency level. On overflow, weaken the
    -- implication to facts about whole parameters only.
    compact xs
      | M.size xs <= 32 = xs
      | otherwise = M.filterWithKey (\(_,p) _ -> null p) xs

-- Interpret each formal path using the caller's actual values. This also
-- works for constructed arguments and for arguments with several origins.
-- A returned suffix never identifies an exact projection for substitution.
instantiate :: Summary -> [Value] -> Value
instantiate (Summary yes no bases) args = one (Opaque (apply yes) (apply no) inherited)
  where
    actuals = IM.fromDistinctAscList (zip [0..] args)
    -- A suffix of a suffix is a suffix. If both ends are equal and
    -- nonempty, every intermediate suffix must be equal and nonempty.
    inherited = M.unionsWith meet (IM.elems (IM.intersectionWith inherit bases actuals))
    inherit same v = M.map (meet (apply same)) (suffixes v)
    apply edge = edge >>= foldM require empty . M.toList
    require fs ((i,p),b) = do
      let actual = IM.findWithDefault unknown i actuals
      evidence <- outcome b (foldl' (flip field) actual p)
      refine fs evidence

-- | Forward must analysis on specialized, single-assignment blocks. The
-- only control-flow joins within an instance are the results of RIf.
-- Recursive calls are uses, not back edges here. Surface.Termination
-- solves the constraints between instances using the resulting origins.
module Surface.Descent (Descent(..), analyzeDescent) where

import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (inits)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, isJust, listToMaybe)
import Numeric.Natural (Natural)

import Surface.IR
import Surface.Termination (unboundedInstances)

-- Preserve the shape and cost of code already justified by direct
-- matches. Only groups needing more evidence (including specialization
-- retries) need guard propagation and normalization. Always start from
-- the original IR, never from another pass's call annotations.
data Mode = Direct | Guards deriving Eq

data Descent = Descent
  { analyzed :: Program
  , guarded :: IS.IntSet   -- ^ groups that needed more than direct matches
  , unbounded :: IS.IntSet -- ^ groups still lacking a bound
  }

analyzeDescent :: IS.IntSet -> Program -> Descent
analyzeDescent retried prog
  | IS.null targets = Descent direct targets IS.empty
  | otherwise = Descent updated targets (unboundedInstances updated)
  where
    raw = progInsts prog
    direct = prog { progInsts = IM.map (analyze Direct) raw }
    targets = IS.union retried (unboundedInstances direct)
    updated = direct { progInsts = IM.union
      (IM.map (analyze Guards) (IM.restrictKeys raw targets)) (progInsts direct) }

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

data Scope = Scope
  { mode :: Mode
  , values :: M.Map Name Value
  , sources :: M.Map Origin Atom
  , facts :: Facts
  }

analyze :: Mode -> Inst -> Inst
analyze how inst = inst { instBody = fst (block initial (instBody inst)) }
  where
    initial = foldr (uncurry bind) (Scope how M.empty M.empty empty)
      [ (x, one (Projection (i,[]))) | (i,x) <- zip [0..] (instParams inst) ]

bind :: Name -> Value -> Scope -> Scope
bind x v env = env { values = M.insert x v (values env), sources = src }
  where
    src = case path v of
      Just o -> M.insertWith (flip const) o (AVar x) (sources env)
      Nothing -> sources env

value :: Scope -> Atom -> Value
value _ (ANat n) = one (Literal n)
value env (AVar x) = filter feasible (M.findWithDefault unknown x (values env))
  where feasible (given,_) = isJust (refine (facts env) given)

-- A call can choose among strict paths. Check each parent under both
-- the facts at the call and those on the edge that produced this value.
-- A single unknown or unguarded alternative invalidates the evidence.
origin :: Scope -> Atom -> Maybe CallOrigin
origin env a = traverse strict (value env a) >>= callOrigin
  where
    strict (given,Projection o@(i,p@(_:_)))
      | let parent = (i,init p)
      , any (\fs -> M.lookup parent (shapes fs) == Just True) [facts env,given] = Just o
    strict _ = Nothing

block :: Scope -> Block -> (Block, Value)
block env (Block ss r) = go env ss
  where
    go scope [] = (Block [] r, value scope r)
    go scope (SLet x rhs : rest) =
      let result@(Block out a,v) = binding scope x rhs
          (Block more b,w) = go (bind x v scope) rest
          alias = [SLet x (RAtom a) | a /= AVar x]
      -- Returning the selected arm directly preserves tail calls.
      in if null rest && r == AVar x then result
         else (Block (out ++ alias ++ more) b,w)
    go scope (s:rest) =
      -- Check calls in proofs under the current facts. Never import a
      -- proof's assumptions or result into the enclosing computation.
      let check = fst . block scope
          stmt = case s of
            SOblig ob b -> SOblig ob (check b)
            SAssume b -> SAssume (check b)
            _ -> s
          (Block more a,v) = go scope rest
      in (Block (stmt:more) a,v)

emit :: Name -> Rhs -> Value -> (Block, Value)
emit x rhs v = (Block [SLet x rhs] (AVar x),v)

binding :: Scope -> Name -> Rhs -> (Block, Value)
binding env x rhs = case rhs of
  RAtom a -> keep (value env a)
  RPair l r -> keep (one (Pair (value env l) (value env r)))
  RFst a -> project False a
  RSnd a -> project True a
  RPrim{} -> keep unknown
  RIf c t f -> branch env x c t f
  RCall g args _ fuel -> emit x (RCall g (map argument args) (map (origin env) args) fuel) unknown
  where
    keep = emit x rhs
    -- Restore the literal for an empty child after recording which
    -- child it denotes. Leave parameters forwarded as-is.
    argument a | Just o@(_,_:_) <- path (value env a)
               , M.lookup o (shapes (facts env)) == Just False = ANat 0
               | otherwise = a
    project side a =
      let v = field side (value env a)
          r | mode env == Guards, Just o <- path v
              , Just src <- M.lookup o (sources env) = RAtom src
            | otherwise = rhs
      in emit x r v

branch :: Scope -> Name -> Atom -> Block -> Block -> (Block, Value)
branch env x c t f = case mode env of
  -- Keep both arms and forget their result in the direct pass. A
  -- computed guard can only contribute evidence in the full analysis.
  Direct -> emit x (RIf c (arm True t) (arm False f)) unknown
  Guards -> case (enter True, enter False) of
    (Nothing, _) -> block env f
    (_, Nothing) -> block env t
    (Just yes, Just no) ->
      let (a,u) = block (env { facts = yes }) t
          (b,v) = block (env { facts = no }) f
          rhs = case equivalent (sources env) yes no of
            Just (source,True) -> RIf source a b
            Just (source,False) -> RIf source b a
            Nothing -> RIf c a b
      in emit x rhs (merge x yes u no v)
  where
    enter yes = outcome yes (value env c) >>= refine (facts env)
    arm yes = fst . block (env { facts = fromMaybe (facts env) (enter yes) })

-- A one-way implication suffices for descent, but rewriting a test
-- requires opposite facts about the same in-scope value on both edges.
equivalent :: M.Map Origin Atom -> Facts -> Facts -> Maybe (Atom,Bool)
equivalent src yes no = listToMaybe
  [ (a,b) | (o,b) <- M.toList (shapes yes), M.lookup o (shapes no) == Just (not b)
          , Just a <- [M.lookup o src] ]

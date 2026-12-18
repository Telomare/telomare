-- | Forward must analysis on specialized, single-assignment blocks. The
-- only control-flow joins within an instance are the results of RIf.
-- Recursive calls are uses, not back edges here. Surface.Termination
-- solves the constraints between instances using the resulting origins.
module Surface.Descent (analyzeDescent) where

import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (inits)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, listToMaybe)

import Surface.IR
import Surface.Termination (unboundedInstances)

-- Preserve the shape and cost of code already justified by direct
-- matches. Only groups needing more evidence (including specialization
-- retries) need guard propagation and normalization. Always start from
-- the original IR, never from another pass's call annotations.
data Mode = Direct | Guards deriving Eq

analyzeDescent :: IS.IntSet -> Program -> (Program, IS.IntSet)
analyzeDescent retried prog
  | IS.null targets = (direct,IS.empty)
  | otherwise = (updated,unboundedInstances updated)
  where
    raw = progInsts prog
    direct = prog { progInsts = IM.map (analyze Direct) raw }
    targets = IS.union retried (unboundedInstances direct)
    updated = direct { progInsts = IM.union
      (IM.map (analyze Guards) (IM.restrictKeys raw targets)) (progInsts direct) }

-- A fact describes the shape at a parameter path (True means pair).
-- Missing keys are unknown. Pair facts are closed under taking prefixes.
type Facts = M.Map Origin Bool

-- Nothing is an infeasible edge. Just empty is an unconstrained edge.
type Edge = Maybe Facts

-- Sequential composition accumulates facts, rejecting contradictions.
refine :: Edge -> Edge -> Edge
refine (Just a) (Just b)
  | not (or (M.intersectionWith (/=) a b)) = Just (M.union a b)
refine _ _ = Nothing

-- At a join keep only facts that hold on every feasible incoming edge.
join :: Edge -> Edge -> Edge
join Nothing b = b
join a Nothing = a
join (Just a) (Just b) = Just (M.filterWithKey (\k v -> M.lookup k b == Just v) a)

-- The exact value and its two implications are independent. A Boolean
-- mask can establish that xs is a pair without being xs or even testing
-- precisely for a pair. In particular its other outcome may say nothing.
data Value = Value
  { path :: Maybe Origin
  , nonzero :: Edge
  , zero :: Edge
  }

unknown :: Value
unknown = Value Nothing (Just M.empty) (Just M.empty)

literal :: Bool -> Value
literal True = unknown { zero = Nothing }
literal False = unknown { nonzero = Nothing }

projection :: Origin -> Value
projection o@(i,p) = Value (Just o)
  (Just (M.fromDistinctAscList [((i,q),True) | q <- inits p]))
  (Just (M.singleton o False))

-- Include the condition on the way out of each arm, separately for
-- each possible truth value of the result. No arm-local names escape.
merge :: Facts -> Value -> Facts -> Value -> Value
merge yes t no f = Value identical (outcome nonzero) (outcome zero)
  where
    identical | path t == path f = path t
              | otherwise = Nothing
    outcome get = join (refine (Just yes) (get t)) (refine (Just no) (get f))

data Scope = Scope
  { mode :: Mode
  , values :: M.Map Name Value
  , sources :: M.Map Origin Atom
  , facts :: Facts
  }

analyze :: Mode -> Inst -> Inst
analyze how inst = inst { instBody = fst (block initial (instBody inst)) }
  where
    initial = foldr (uncurry bind) (Scope how M.empty M.empty M.empty)
      [ (x, projection (i,[])) | (i,x) <- zip [0..] (instParams inst) ]

bind :: Name -> Value -> Scope -> Scope
bind x v env = env { values = M.insert x v (values env), sources = src }
  where
    src = case path v of
      Just o -> M.insertWith (flip const) o (AVar x) (sources env)
      Nothing -> sources env

value :: Scope -> Atom -> Value
value _ (ANat n) = literal (n /= 0)
value env (AVar x) = M.findWithDefault unknown x (values env)

-- Both projections of zero yield zero. A path can therefore be known
-- well before it is strict. Check its parent at the point of use.
origin :: Scope -> Atom -> Maybe Origin
origin env a = case path (value env a) of
  Just o@(i,p) | null p || M.lookup (i,init p) (facts env) == Just True -> Just o
  _ -> Nothing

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
  RPair{} -> keep (literal True)
  RFst a -> project False a
  RSnd a -> project True a
  RPrim{} -> keep unknown
  RIf c t f -> branch env x c t f
  RCall g args _ fuel -> emit x (RCall g (map argument args) (map (origin env) args) fuel) unknown
  where
    keep = emit x rhs
    -- Restore the literal for an empty child after recording which
    -- child it denotes. Leave parameters forwarded as-is.
    argument a | Just o@(_,_:_) <- path (value env a), M.lookup o (facts env) == Just False = ANat 0
               | otherwise = a
    project side a = case path (value env a) of
      Just (i,p) ->
        let o = (i,p ++ [side])
            r | mode env == Guards = maybe rhs RAtom (M.lookup o (sources env))
              | otherwise = rhs
        in emit x r (projection o)
      Nothing -> keep unknown

branch :: Scope -> Name -> Atom -> Block -> Block -> (Block, Value)
branch env x c t f = case mode env of
  -- Keep both arms and forget their result in the direct pass. A
  -- computed guard can only contribute evidence in the full analysis.
  Direct -> emit x (RIf c (arm nonzero t) (arm zero f)) unknown
  Guards -> case (enter nonzero, enter zero) of
    (Nothing, _) -> block env f
    (_, Nothing) -> block env t
    (Just yes, Just no) ->
      let (a,u) = block (env { facts = yes }) t
          (b,v) = block (env { facts = no }) f
          rhs = case equivalent (sources env) yes no of
            Just (source,True) -> RIf source a b
            Just (source,False) -> RIf source b a
            Nothing -> RIf c a b
      in emit x rhs (merge yes u no v)
  where
    enter get = refine (Just (facts env)) (get (value env c))
    arm get = fst . block (env { facts = fromMaybe (facts env) (enter get) })

-- A one-way implication suffices for descent, but rewriting a test
-- requires opposite facts about the same in-scope value on both edges.
equivalent :: M.Map Origin Atom -> Facts -> Facts -> Maybe (Atom,Bool)
equivalent src yes no = listToMaybe
  [ (a,b) | (o,b) <- M.toList yes, M.lookup o no == Just (not b), Just a <- [M.lookup o src] ]

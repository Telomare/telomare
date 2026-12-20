-- | Calls made by one invocation. Keep the two arms of a choice separate
-- and share their continuation. No path enumeration or recursive expansion.
module Surface.Transition
  ( Edge(..), Flow(..), lower, bodyGroups, groupCalls
  , Component, component, assignments, Loop(..), loops, headers
  ) where

import Control.Monad (guard)
import Data.Foldable (toList)
import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (elemIndex)
import Data.Maybe (mapMaybe)

import Surface.IR

data Edge = Edge { target :: Int, arguments :: [Atom], origins :: [Maybe CallOrigin] }

-- A proof block can contain a recursive edge even when its result and
-- all its computations will disappear. Keep it until erasure.
data Flow a
  = Return Atom
  | Invoke Name a (Flow a)
  | Branch Atom (Flow a) (Flow a) (Flow a)
  | Proof (Flow a) (Flow a)
  deriving Foldable

lower :: IS.IntSet -> Block -> Flow Edge
lower members (Block ss r) = foldr step (Return r) ss
  where
    sub = lower members
    step (SLet x (RCall i args os _)) | IS.member i members = Invoke x (Edge i args os)
    step (SLet _ (RIf c a b)) = Branch c (sub a) (sub b)
    step (SOblig _ b) = Proof (sub b)
    step (SAssume b) = Proof (sub b)
    step _ = id

groupCalls :: IS.IntSet -> Block -> [(Int,[Maybe CallOrigin])]
groupCalls members b = [(target e,origins e) | e <- toList (lower members b)]

-- Measure dependencies are checked separately before using body groups.
bodyGroups :: IM.IntMap Inst -> [SCC Int]
bodyGroups insts = stronglyConnComp
  [ (i,i,IS.toList (blockCalls (instBody f))) | (i,f) <- IM.toList insts ]

type Component = IM.IntMap (Flow Edge)

component :: IM.IntMap Inst -> IS.IntSet -> Component
component insts members = IM.map (lower members . instBody) (IM.restrictKeys insts members)

-- One position per member. Each incoming edge determines which caller
-- parameter corresponds to the selected callee parameter. In a strongly
-- connected group following these edges from any root reaches every
-- member. Reject conflicts, including two different self-call updates.
assignments :: IM.IntMap Inst -> Component -> Int
            -> (Inst -> Edge -> Int -> Maybe Int) -> [IM.IntMap Int]
assignments insts flows root source = mapMaybe start [0 .. arity root-1]
  where
    start k = follow IM.empty [(root,k)]
    arity i = length (instParams (insts IM.! i))
    incoming = IM.fromListWith (++)
      [(target e,[(i,e)]) | (i,flow) <- IM.toList flows, e <- toList flow]
    follow pos [] = pos <$ guard (IM.size pos == IM.size flows)
    follow pos ((g,k):todo) = case IM.lookup g pos of
      Just j -> guard (j == k) >> follow pos todo
      Nothing -> do
        guard (k >= 0 && k < arity g)
        callers <- traverse (parent k) (IM.findWithDefault [] g incoming)
        follow (IM.insert g k pos) (callers ++ todo)
    parent k (f,e) = (f,) <$> source (insts IM.! f) e k

-- Only the very same SSA parameter, forwarded verbatim on every edge,
-- belongs to the environment. Equal actuals at entry prove nothing.
data Loop = Loop
  { members :: IS.IntSet
  , environment :: [IM.IntMap Int]
  }

loops :: IM.IntMap Inst -> [SCC Int] -> IM.IntMap Loop
loops insts groups = IM.unions (map build groups)
  where
    build (CyclicSCC ms@(root:_)) =
      let ids = IS.fromList ms
          flows = component insts ids
          fixed = assignments insts flows root unchanged
          loop = Loop ids fixed
      in IM.fromSet (const loop) ids
    build _ = IM.empty
    unchanged f e k = do
      AVar x : _ <- pure (drop k (arguments e))
      elemIndex x (instParams f)

-- Cut the cycle at the chosen entry. Between cuts we can check calls on
-- their actual arguments, e.g. even -> odd -> even. Any remaining cycle
-- needs its own induction premises, one per member for simplicity.
headers :: IM.IntMap Inst -> Loop -> Int -> IS.IntSet
headers insts loop entry = IS.insert entry $ IS.fromList
  [i | CyclicSCC ms <- bodyGroups rest, i <- ms]
  where rest = IM.restrictKeys insts (IS.delete entry (members loop))

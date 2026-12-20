-- A spine recursor over specialized SSA. This view is made before erasure.
-- Previous has no callee or cursor argument. Only the new state is supplied.
module Recursor
  ( Rec, cursor, captures, updates, emptyCase, cellCase
  , Body(..), Step(..), schemes, abstractCases, priorCalls
  ) where

import Control.Monad (guard)
import Data.Graph (SCC(..))
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import qualified Data.Map as M
import Data.Foldable (toList)
import Data.Maybe (listToMaybe, mapMaybe)
import Data.Void (Void, absurd)

import Core.Library (Prim(..))
import Surface.IR
import qualified Surface.Transition as T

data Rec = Rec
  { cursor :: Int, captures :: [Int], updates :: [Int]
  , emptyCase :: Body Void
  , cellCase :: Body [Atom] }

data Body a = Body [Step a] Atom deriving Foldable
data Step a
  = Plain Stmt                 -- no blocks and no self-call
  | Choose Name Atom (Body a) (Body a)
  | Check (Maybe Oblig) (Body a)
  | Previous Name a
  deriving Foldable

priorCalls :: Rec -> [[Atom]]
priorCalls = toList . cellCase

-- Only singleton recursive components. Calls to dependencies remain
-- ordinary calls. The seed checks measure dependencies separately.
schemes :: Program -> IM.IntMap Rec
schemes p = IM.fromList (mapMaybe lower (T.bodyGroups fs))
  where
    fs = progInsts p
    lower (CyclicSCC [i]) = (i,) <$> recognize (fs IM.! i)
    lower _ = Nothing

-- Exact identities. A CallOrigin is only a bound on a path and is
-- insufficient to identify the immediately preceding answer.
data Fact = Root | Tail | Zero | Positive | Other deriving Eq

recognize :: Inst -> Maybe Rec
recognize f = listToMaybe (mapMaybe at positions)
  where
    i = instId f
    params = instParams f
    positions = [0 .. length params - 1]
    body = instBody f
    edges = toList (T.lower (IS.singleton i) body)
    same j = all (\e -> T.arguments e !! j == AVar (params !! j)) edges
    at k = do
      guard (all ((== length params) . length . T.arguments) edges)
      guard (not (same k))
      let fixed = [j | j <- positions, j /= k, same j]
          varying = [j | j <- positions, j /= k, not (same j)]
          env = M.singleton (params !! k) Root
      base <- specialize i k Nothing env body
      step <- specialize i k (Just (\args -> map (args !!) varying)) env body
      guard (not (null (toList step)))
      pure (Rec k fixed varying base step)

-- In the zero case no reachable self-call is allowed. In the cell
-- case both snd x and monus x 1 are the exact tail, even on trees.
-- Keep branch scopes separate. Do not learn from an assumption or
-- from a partial projection's precondition.
specialize :: Int -> Int -> Maybe ([Atom] -> a) -> M.Map Name Fact -> Block -> Maybe (Body a)
specialize i k supply initial block = walk False initial block
  where
    walk empty env (Block ss result) = Body <$> go empty env ss <*> pure result
    fact _ (ANat 0) = Zero
    fact _ (ANat _) = Positive
    fact env (AVar x) = M.findWithDefault Other x env
    truth Root = Just (maybe False (const True) supply)
    truth Zero = Just False
    truth Positive = Just True
    truth _ = Nothing
    infer env rhs = case rhs of
      RAtom a -> fact env a
      RSnd a | fact env a == Root -> Tail
      RPrim PMonus a (ANat 1) | fact env a == Root -> Tail
      RPair{} -> Positive
      _ -> Other
    go _ _ [] = pure []
    go empty env (s:rest) =
      let next stmt = (stmt :) <$> go empty env rest
          bind x v stmt = (stmt :) <$> go empty (M.insert x v env) rest
          unreachable = Body [] (ANat 0)
      in case s of
        SLet x (RCall j args _ _) | i == j -> do
          state <- supply
          let arg = fact env (args !! k)
          guard (arg == Tail || (empty && arg == Zero))
          bind x Other (Previous x (state args))
        SLet x (RIf c a b) -> do
          let known = truth (fact env c)
          yes <- if known == Just False then pure unreachable else walk empty env a
          no <- if known == Just True then pure unreachable else walk (empty || fact env c == Tail) env b
          bind x Other (Choose x (maybe c (ANat . fromBool) known) yes no)
        SLet x rhs -> bind x (infer env rhs) (Plain s)
        SUniversal x -> bind x Other (Plain s)
        SOblig ob b -> walk empty env b >>= next . Check (Just ob)
        SAssume b -> walk empty env b >>= next . Check Nothing
        _ -> next (Plain s)
    fromBool True = 1
    fromBool False = 0

-- For proof only. Every occurrence of the unique preceding result
-- can share one unknown when there is no varying state. Otherwise
-- use a fresh unknown at each use. Leave all checks and explicitly
-- instantiated contracts in place. The input uses fresh SSA names.
abstractCases :: Inst -> Rec -> Block
abstractCases f rec = Block [SLet out (RIf root step base)] (AVar out)
  where
    root = AVar (instParams f !! cursor rec)
    out = "$cases"
    answer = "$previous"
    step
      | null (updates rec) =
          let Body ss a = cellCase rec
              use x _ = SLet x (RAtom (AVar answer))
          in emit use (Body (Plain (SUniversal answer) : ss) a)
      | otherwise = emit (\x _ -> SUniversal x) (cellCase rec)
    base = emit (const absurd) (emptyCase rec)
    emit prev (Body ss a) = Block (map stmt ss) a
      where
        stmt (Plain s) = s
        stmt (Choose x c t e) = SLet x (RIf c (emit prev t) (emit prev e))
        stmt (Check ob b) = maybe SAssume SOblig ob (emit prev b)
        stmt (Previous x state) = prev x state

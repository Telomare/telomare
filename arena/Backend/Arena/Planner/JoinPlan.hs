-- Trace children to the entry frame, never to matching arm-local slots.
module Backend.Arena.Planner.JoinPlan (Side(..),Route(..),Policy(..),demand,builtResult,returnsPair,returnReads,rebuilds,advancesLeft,flatSeeds,plan) where

import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Roots as R
import qualified Data.IntMap.Strict as M
import qualified Data.Set as S

data Side = L | R deriving (Eq,Ord)
data Policy = StaticOnly | SendOnly | Both | Available deriving Eq
data Route a = Skip | Reuse a | Carry

-- A path starts at a slot before Test. Built records a pair made in
-- this arm. Do not fold Pair Fst Snd into Id on a possibly zero input.
data Source = Entry Int [Side] | Built Source Source | Empty | Unknown

project :: Side -> Source -> Source
project L (Built a _) = a
project R (Built _ b) = b
project side (Entry i path) = Entry i (side:path)
project _ Empty = Empty
project _ Unknown = Unknown

agree :: Source -> Source -> Source
agree x@(Entry i a) (Entry j b) | i == j && a == b = x
agree _ _ = Unknown

traceBlock :: M.IntMap Source -> R.CodeBlock Int -> Source
traceBlock env (R.CodeBlock ops out) = traceOps env ops M.! out

traceOps :: M.IntMap Source -> [(Int,R.Action)] -> M.IntMap Source
traceOps = foldl' step
  where
    step slots (dst,action) = M.insert dst result slots
      where
        at = (slots M.!)
        result = case action of
          R.Do G.Const _ -> Empty
          R.Do (G.LeftOf i) _ -> project L (at i)
          R.Do (G.RightOf i) _ -> project R (at i)
          R.Do (G.Cons i j) _ -> Built (at i) (at j)
          R.If _ a b -> agree (traceBlock slots a) (traceBlock slots b)
          _ -> Unknown

-- A direct pair producer already has both descriptions at Back.
builtResult :: Int -> [(Int,R.Action)] -> Bool
builtResult out ops = case lookup out (reverse ops) of
  Just (R.Do (G.Cons _ _) _) -> True
  _ -> False

-- Direct consumers until the first overwrite. Reads on the overwriting
-- instruction itself still refer to the old binding. Other uses retain
-- the normal descriptor and can always fall back to exact projection.
demand :: Int -> [(Int,R.Action)] -> S.Set Side
demand _ [] = S.empty
demand slot ((dst,action):rest) =
  here <> if dst == slot then S.empty else demand slot rest
  where
    here = case action of
      R.Do (G.LeftOf i) _ | i == slot -> S.singleton L
      R.Do (G.RightOf i) _ | i == slot -> S.singleton R
      R.Do (G.Apply _ i) _ | i == slot -> S.fromList [L,R]
      R.If _ (R.CodeBlock a _) (R.CodeBlock b _) -> demand slot a <> demand slot b
      _ -> S.empty

plan :: Policy -> (a -> a -> Bool) -> (Side -> a -> Maybe a) -> M.IntMap a -> Int
     -> R.CodeBlock Int -> R.CodeBlock Int -> [(Int,R.Action)] -> (Route a,Route a)
plan policy same child incoming dst yes no rest = (route L,route R)
  where
    wanted = demand dst rest
    entry = M.mapWithKey (\i _ -> Entry i []) incoming
    a = traceBlock entry yes
    b = traceBlock entry no
    resolve (Entry i path) = foldr (\s x -> x >>= child s) (M.lookup i incoming) path
    resolve _ = Nothing
    common side = do
      let l = project side a
          r = project side b
      x <- resolve l
      case agree l r of
        Entry {} -> Just x
        _ -> do
          -- A projection already computed before the branch may
          -- have its own slot and still name the same value.
          y <- resolve r
          if same x y then Just x else Nothing
    ready _ (Built _ _) = True
    ready _ Empty = True
    ready side src = case resolve (project side src) of
      Just _ -> True
      _ -> False
    route side
      | S.notMember side wanted = Skip
      | policy /= SendOnly, Just x <- common side = Reuse x
      | policy == StaticOnly = Skip
      | policy == Available && not (ready side a && ready side b) = Skip
      | otherwise = Carry

-- The compiler often returns (flag,state) through one or more choices.
-- Require a fresh pair at every leaf so both projections are available.
returnsPair :: Bool -> R.CodeBlock Int -> Bool
returnsPair nested (R.CodeBlock ops out) = case reverse ops of
  (dst,R.If _ a b):_ | nested && dst == out -> returnsPair nested a && returnsPair nested b
  _ -> builtResult out ops

-- These must be the final uses of the choice. The first projection
-- cannot overwrite the source before the second one reads it.
returnReads :: Int -> Int -> Int -> [(Int,R.Action)] -> Bool
returnReads src flag out [(f,R.Do (G.LeftOf i) _),(y,R.Do (G.RightOf j) _)] =
  f == flag && y == out && f /= y && f /= src && i == src && j == src
returnReads _ _ _ _ = False

-- Profitability only. Inspect each return separately, before the
-- ordinary join would discard which arms constructed the next state.
-- Require at least one potential continuation and a pair on each one.
rebuilds :: M.IntMap Bool -> Int -> [(Int,R.Action)] -> Bool
rebuilds zeros arg ops =
  let outcomes = returns zeros arg ops
      built (Built _ _) = True
      built _ = False
  in not (null outcomes) && all built outcomes

-- A binding at body entry is distinct from every later reuse of
-- the same physical slot. Paths are stored in reverse projection order.
advancesLeft :: M.IntMap Bool -> Int -> [(Int,R.Action)] -> Bool
advancesLeft zeros arg ops =
  let outcomes = returns zeros arg ops
      tailOfLeft (Built (Entry i [R,L]) _) = i == arg
      tailOfLeft _ = False
  in not (null outcomes) && all tailOfLeft outcomes

-- Omit only statically zero flags. Unknown flags may continue.
returns :: M.IntMap Bool -> Int -> [(Int,R.Action)] -> [Source]
returns zeros arg ops = case reverse ops of
  _:_:(_,R.If _ a b):prefix ->
    let slots = traceOps (M.insert arg (Entry arg []) (M.mapWithKey seed zeros)) (reverse prefix)
        outcomes = leaves slots a ++ leaves slots b
    in outcomes
  _ -> []
  where
    seed i empty = if empty then Empty else Entry i []
    leaves slots arm@(R.CodeBlock body out) = case reverse body of
      (dst,R.If _ a b):prefix | dst == out ->
        let local = traceOps slots (reverse prefix)
        in leaves local a ++ leaves local b
      _ -> case traceBlock slots arm of
        Built Empty _ -> []
        Built _ state -> [state]
        _ -> [Unknown]

-- A preparation hint only. The certificate is attached to the actual
-- boundary value and the loop must independently prove tail transfer.
flatSeeds :: R.CodeBlock Int -> S.Set Int
flatSeeds = walk (M.singleton 0 (Built Unknown (Built (Entry 0 []) (Entry 1 []))))
  where
    walk env (R.CodeBlock ops _) = snd (foldl' step (env,S.empty) ops)
    step (env,found) op@(_,action) =
      let more = case action of
            R.If _ a b -> walk env a <> walk env b
            R.Repeat _ z arg _ (R.CodeBlock body (_,y)) ->
              let local = walk (M.insert arg Unknown env) (R.CodeBlock body y)
                  empty Empty = True
                  empty _ = False
              in case env M.! z of
                Built (Entry i []) _ | advancesLeft (M.map empty env) arg body -> S.insert i local
                _ -> local
            _ -> S.empty
      in (traceOps env [op],found <> more)

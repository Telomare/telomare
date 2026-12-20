-- Shared inputs for the two shape inference experiments.
module Fixtures (groups, load, trees, inputs, loops, Outcome(..), cases, example) where

import Data.Graph (SCC, stronglyConnComp)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS

import Core.Value
import Surface.Compile
import Surface.Elab (elaborate)
import Surface.IR
import Surface.Syntax (noPos)

groups :: IM.IntMap Inst -> [SCC Int]
groups insts = stronglyConnComp
  [(i,i,IS.toList (blockCalls (instBody inst))) | (i,inst) <- IM.toList insts]

load :: FilePath -> IO Program
load file = do
  src <- loadProgram file >>= either fail pure
  (p,_) <- either fail pure (elaborate (ldPrelude src) (ldModules src) (ldMain src))
  pure p

trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV a b | k <- [0..n-1], a <- trees k, b <- trees (n-1-k)]

inputs :: [(Val,Val,Val)]
inputs = [(a,b,pairV (pairV (natV (nodeCount a)) (natV (nodeCount b))) (pairV a b))
         | let vals = concatMap trees [0..3] ++ map natV [4,7,8], a <- vals, b <- vals]

-- All combinations of base result and two accumulator updates. Recursion
-- always consumes a tail. The branch depends on the head of the input.
loops :: [Program]
loops = [program base yes no | base <- [a,z,one,xs], yes <- updates, no <- updates]
  where
    a = AVar "a"
    xs = AVar "xs"
    z = ANat 0
    one = ANat 1
    updates = [RAtom a, RAtom xs, RAtom z, RAtom one, RPair a xs, RFst xs, RSnd xs, RSnd a]
    result r = Block [SLet "r" r] (AVar "r")
    call u v = RCall 0 [u,v] [Nothing,Nothing] Nothing
    program base yes no =
      let step = Block [ SLet "h" (RFst xs), SLet "t" (RSnd xs)
                       , SLet "u" (RIf (AVar "h") (result yes) (result no))
                       , SLet "v" (call (AVar "u") (AVar "t")) ] (AVar "v")
          body = result (RIf xs step (Block [] base))
          inst = Inst 0 "go" noPos ["a","xs"] body Nothing False False False
      in Program (IM.singleton 0 inst) (result (call a xs)) ("sa","sx","a","xs") noPos

data Outcome = Both | TrialOnly | Unsafe | Unproved deriving (Eq,Show)

cases :: [(String,Outcome,String,String)]
cases =
  [ ("reverse", Both, "reverse xs", "")
  , ("map", Both, "map (\\x -> x) xs", "")
  , ("nested", Both, "reverse (map (\\x -> x) xs)", "")
  , ("singleton", Both, "foldl (\\_ x -> [x]) [] xs", "")
  , ("two cells", Both, "foldl (\\ys x -> x:x:ys) [] xs", "")
  , ("branch", Both, "foldl (\\ys x -> if isPair x then x:ys else [x]) [] xs", "")
  , ("mutual", Both, "ping [] xs", mutual "a")
  , ("tested value", TrialOnly, "foldl (\\_ x -> if isPair x then forest x else [x]) [] xs", "")
  , ("negation", TrialOnly, "foldl (\\ys x -> if null ys then [x] else ys) [] xs", "")
  , ("two inputs", Unproved, "foldl (\\_ x -> if isPair x then forest i else [x]) [] xs", "")
  , ("wrong arm", Unsafe, "foldl (\\ys x -> if null ys then ys else [x]) [] xs", "")
  , ("different value", Unsafe, "foldl (\\_ x -> if isPair x then forest (firstTree i) else [x]) [] xs", "")
  , ("ignore", Unsafe, "foldl (\\ys _ -> ys) [] xs", "")
  , ("reset", Unsafe, "foldl (\\ys x -> if isPair x then x:ys else []) [] xs", "")
  , ("bad base", Unsafe, "go [] xs", "go _ [] = []\ngo a (x:xs) = go (x:a) xs")
  , ("tail", Unsafe, "reverse (skip xs)", "skip [] = []\nskip (_:xs) = xs")
  , ("filter", Unsafe, "filter (\\_ -> False) xs", "")
  , ("shadow", Unsafe, "reverse xs", "reverse _ = forest emptyTree")
  , ("bad mutual", Unsafe, "ping [] xs", mutual "[]")
  , ("changed accumulator", Unsafe, "reverse xs", "") ]
  where
    mutual base = unlines ["ping a [] = a", "ping a (x:xs) = pong (x:a) xs",
                           "pong a [] = " ++ base, "pong a (x:xs) = ping (x:a) xs"]

example :: String -> String -> String -> String
example name guard defs =
  let patternArgs = if name == "changed accumulator" then "_ []" else "[] _"
  in unlines
    [ "step (_, (s,i)) = let xs = forest s in if null (" ++ guard ++
      ") then (s,foldl (pick xs) xs (forest i)) else (s,xs)"
    , "pick " ++ patternArgs ++ " _ = [emptyTree]", defs ]

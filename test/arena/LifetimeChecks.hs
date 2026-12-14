module LifetimeChecks (variants, check, small, poison, poisonChecks, smallCases, stress) where

import Control.Monad (forM_,unless)
import Core.Eval
import Core.Library
import Core.Term
import Core.Value
import Backend.Arena.Graph
import Backend.Arena.Roots (Policy(Poison), executeGC, program)
import Numeric.Natural (Natural)
import System.IO

variants :: [(String,Graph -> Graph)]
variants = [("packed",packed),("reuse",lastUse Reuse),("edges",lastUse Edges),("clear",lastUse Eager)]

check :: String -> Code -> [Val] -> IO ()
check name code xs = forM_ [Basic,Branch] $ \mode -> do
  let g = lower mode code
  unless (valid g) (fail name)
  forM_ (drop 1 variants) $ \(label,layout) -> do
    let f = execute (layout g)
    forM_ xs $ \x -> unless (f x == run code x) (fail (show (name,label,x)))

-- Use the same small terms and inputs for slot reuse, root deletion
-- and the actual recursive and flat arena evaluators.
smallCases :: (Term -> Code -> [Val] -> IO ()) -> IO Int
smallCases compareCode = do
  let values = map N [0..7] ++ [pairV (N a) (N b) | a <- [1..3], b <- [0..3]]
      atoms = [Zero,Id,Fst,Snd,one,swap,Pair Fst Snd,Repeat Id]
      terms = atoms ++ [op a b | a <- atoms,b <- atoms,
        op <- [Pair,Comp,\p q -> cond p q swap,\p q -> Repeat (Pair p q),
               \p q -> Pair p q >>> Pair Fst Fst,
               \p q -> Pair (cond Fst p q) (Pair Id Snd),
               \p q -> Pair (Repeat (go (cond Id p q))) Id]]
        ++ map primTerm allPrims
  forM_ terms $ \t -> forM_ [True,False] $ \fast -> compareCode t (compile fast t) values
  pure (length terms * length values * 4)

small :: IO ()
small = do
  n <- smallCases (check . show)
  hPutStrLn stderr (show (3*n) ++ " slot reuse comparisons passed")

poison :: Code -> [Val] -> IO ()
poison code xs = forM_ [Basic,Branch] $ \mode -> do
  let g = lower mode code
      f = executeGC Poison 1 (program (lastUse Reuse g))
  unless (valid g) (fail "scope")
  forM_ xs $ \v -> unless (fst (f v) == run code v) (fail (show (code,v)))

poisonChecks :: IO ()
poisonChecks = do
  n <- smallCases (const poison)
  -- Both driver fuels are ordinary spines during inner allocations.
  let fuel = listV [N 1,N 2,N 3]
      inner = Pair Id Id >>> Repeat (go (Pair one Id))
      outer = Repeat (go inner)
  poison (compile True outer) [pairV fuel fuel]
  hPutStrLn stderr (show (n + 2) ++ " poisoning checks passed")

-- Temporarily expand a numeral to an ordinary spine ending in (1,0).
-- Multiplication by one reduces it back to a numeral one larger.
expand, roundTrip :: Term
expand = Pair (Pair one Zero) Id >>> addT
roundTrip = expand >>> Pair Id one >>> mulT

stress :: Natural -> String -> (Term,Val)
stress size name = case name of
  "chain" -> (comps (replicate 12 roundTrip),N size)
  "stale" -> (foldr (\k acc -> Pair (natT k) acc >>> addT) (cond expand Zero Id) [2..9] >>> roundTrip,N size)
  "taken" -> (branch,pairV zeroV (N size))
  "skipped" -> (branch,pairV (N 1) (N size))
  "early" -> (Repeat (stop roundTrip) >>> roundTrip,pairV (N 1000000) (N size))
  "loop" -> (Repeat (go roundTrip),pairV (N 12) (N size))
  _ -> error name
  where branch = cond Fst (Snd >>> roundTrip) Snd >>> roundTrip

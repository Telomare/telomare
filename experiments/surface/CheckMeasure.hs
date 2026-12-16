-- Run from the repository root. See surface-measure.md for scope and limits.
module Main where

import Control.Monad (forM_, unless)
import Core.Cost (Model(Reference), costTime, measureFresh)
import Core.Eval (evalWith)
import Core.Value
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import Numeric.Natural (Natural)
import Surface.Compile
import Surface.Linear
import Surface.Parser (parseTyped)
import Surface.Syntax
import System.Process (readProcess)
import Trees (Tree(..))

-- The generic proof uses only natural ranks. Each row denotes e >= 0.
-- Refute the negation of the goal with the compiler's linear solver.
strict :: Lin -> Lin -> Lin
strict a b = lsub (lsub b a) (lconst 1)

entails :: [Lin] -> Lin -> Bool
entails assumptions goal = unsat (strict goal (lconst 0) : assumptions)

checkInvariant :: IO ()
checkInvariant = do
  let parent = lvar 0
      child = lvar 1
      fuel = lvar 2
      succN x = ladd x (lconst 1)
      inv = strict parent fuel
      rest = lsub fuel (lconst 1)
      smaller = strict child parent
      fits = strict child rest
      prove label ok = unless ok (fail label)
  prove "entry" (entails [] (strict parent (succN parent)))
  prove "empty fuel impossible" (entails [inv] (strict (lconst 0) fuel))
  prove "tail invariant" (entails [inv,smaller] fits)
  prove "missing entry unit" (not (entails [] (strict parent parent)))
  prove "non-strict decrease" (not (entails [inv,lsub parent child] fits))
  prove "spare fuel is insufficient evidence" (not (entails [inv,fits] smaller))
  -- Euclid's step with an abstract remainder satisfying the public bound.
  let a = lvar 0
      b = lvar 1
      r = lvar 2
      facts = [strict (lconst 0) b, strict r b]
      candidates = [i | (i,old,new) <- [(1::Int,a,b),(2,b,r)], entails facts (strict new old)]
  prove "abstract remainder" (candidates == [2])
  putStrLn "Checked entry, coverage, tail invariant and Euclid's two projections."

-- Discard the stated measure and try each argument in isolation. Use the
-- example's unrestricted entry point and retain the ordinary compiler checks.
projections :: Loaded -> String -> IO [Int]
projections loaded local = do
  let key = ldMain loaded
      name = "@" ++ key ++ "." ++ local
      m = ldModules loaded M.! key
  d <- case filter ((== name) . defName) (modDefs m) of
    [f] -> pure f
    _ -> fail "expected one definition"
  let params = ["arg" ++ show i | i <- [1..defArity d]]
      attempt x =
        let h = Header (defPos d) (map (PVar noPos) params) Nothing Nothing (Just (EVar noPos x))
            replace f | defName f == name = f { defHeader = Just h }
                      | otherwise = f
            updated = m { modDefs = map replace (modDefs m) }
        in compileLoaded loaded { ldModules = M.insert key updated (ldModules loaded) }
  case defHeader d of
    Just (Header _ _ Nothing Nothing _) -> pure ()
    Nothing -> pure ()
    _ -> fail "projection probe only supports a bare measure header"
  let results = [(i,attempt x) | (i,x) <- zip [1..] params]
  forM_ results $ \(_,r) -> case r of
    Left msg | not ("measure must decrease" `isInfixOf` msg) -> fail msg
    _ -> pure ()
  pure [i | (i,Right _) <- results]

-- The boundary supplies a numeral size n, even for an arbitrary raw input.
-- A numeral input has its own value as its size.
probe :: Loaded -> String -> Either String Compiled
probe = probeAt "step ((_,n), (s,_)) = (s, byMeasure id visit n)"

probeAt :: String -> Loaded -> String -> Either String Compiled
probeAt step loaded body = do
  client <- parseTyped "Probe.surface" $ unlines
    ["import ByMeasure","visit call n = " ++ body,step]
  (program,_) <- fromSources (M.insert "Probe" client (ldSources loaded)) "Probe"
  compileLoaded program

checkLowering :: Loaded -> IO ()
checkLowering library = do
  let rejects reason result = case result of
        Left msg | reason `isInfixOf` msg -> pure ()
                 | otherwise -> fail msg
        Right _ -> fail ("unexpected acceptance, expected " ++ reason)
  rejects "measure must decrease" (probe library "call n")
  rejects "measure must decrease" (probe library "call (n + 1)")
  forM_ [("bad_circular_measure","measure must decrease"),("bad_fuel_cycle","cyclic dependency")] $
    \(name,reason) -> compileFile ("test/cases/" ++ name ++ ".surface") >>= rejects reason
  spread <- compileFile "test/cases/ok_split.surface" >>= either fail pure
  split <- loadProgram "experiments/surface/Split.surface" >>= either fail pure
  viaWalk <- either fail pure (compileLoaded split)
  let repeatStep = "if n < 2 then n else call (n - 1) + call (n - 1)"
  repeated <- either fail pure (probe library repeatStep)
  -- On the successful branch 0 + n is the same numeral. It gives the
  -- symbolic prover a numeric length without exposing raw constructors.
  normalized <- either fail pure (probeAt
    "step (_, (s,n)) = (s, if Nat n then byMeasure id visit (0 + n) else 0)"
    library repeatStep)
  direct <- either fail pure (probeAt
    "step (_, (s,n)) = (s, if Nat n then byMeasure id visit n else 0)"
    library repeatStep)
  let exponential = any (isInfixOf "exponential") . cWarnings
  unless (not (exponential spread) && not (exponential viaWalk) &&
          all exponential [repeated,normalized,direct])
    (fail "unexpected fuel selection for a stated rank")
  let run c input = evalWith True (cStep c) (boundary zeroV input)
  forM_ [0..5] $ \n -> do
    let expected = pairV zeroV (N (if n == 0 then 0 else 2 ^ (n-1)))
    forM_ [repeated,normalized,direct] $ \c ->
      unless (run c (N n) == expected) (fail "repeated descent")
  forM_ [normalized,direct] $ \c ->
    unless (run c (pairV (N 1) zeroV) == pairV zeroV zeroV)
      (fail "expected non-numeral rejection")
  putStrLn "Repeated descent passed the size, normalized and direct input checks"
  putStrLn ("Split warning for exponential fuel, direct " ++ show (exponential spread) ++
            ", via walk " ++ show (exponential viaWalk))
  forM_ [0..5] $ \n ->
    forM_ [spread,viaWalk] $ \c ->
      unless (evalWith True (cStep c) (boundary zeroV (N n)) == pairV zeroV (N n))
        (fail "split result")

boundary :: Val -> Val -> Val
boundary state input = pairV (pairV (N (nodeCount state)) (N (nodeCount input))) (pairV state input)

checkEuclid :: Compiled -> Compiled -> IO ()
checkEuclid direct library = do
  let inputs = [(a,b) | a <- [0..31::Natural], b <- [0..31]]
      expected = [show (gcd a b) | (a,b) <- inputs]
  forM_ ["arena","interpreter"] $ \backend ->
    forM_ ["examples/gcd.surface","experiments/surface/Measured.surface"] $ \program -> do
      rows <- lines <$> readProcess "result/bin/newlang" ["run",program,"--backend",backend]
                (unlines (map show inputs))
      unless (rows == expected) (fail (backend ++ " disagrees on " ++ program))
      putStrLn (backend ++ " passed " ++ show (length rows) ++ " pairs on " ++ program)
  forM_ [(0,0),(12,18),(89,144)] $ \(a,b) -> do
    let input = boundary zeroV (pairV (N a) (N b))
        time c = costTime (snd (measureFresh Reference (cStep c) input))
    putStrLn ("Reference time " ++ show (a,b) ++ " direct " ++ show (time direct)
              ++ ", via walk " ++ show (time library))

-- Compare the entire saved state, since the output size cannot detect
-- swapping the subtrees or inserting equal keys on the wrong side.
encode :: Tree Natural -> Val
encode Leaf = N 1
encode (Node l v r) = pairV (N 1) (listV [encode l,N v,encode r])

checkInsertion :: IO ()
checkInsertion = do
  let grow ts = Leaf : [Node l x r | l <- ts, x <- [0..2], r <- ts]
      insert x Leaf = Node Leaf x Leaf
      insert x (Node l v r)
        | x < v = Node (insert x l) v r
        | otherwise = Node l v (insert x r)
      size Leaf = 0
      size (Node l _ r) = 1 + size l + size r
      cases = [(boundary (encode t) (N x),pairV (encode result) (N (size result)))
              | t <- grow (grow [Leaf]), x <- [0..2], let result = insert x t]
  forM_ ["examples/tree.surface","experiments/surface/Insertion.surface"] $ \file -> do
    c <- compileFile file >>= either fail pure
    let step = evalWith True (cStep c)
    forM_ cases $ \(input,expected) ->
      unless (step input == expected) (fail (file ++ " on " ++ show input))
    unless (step (boundary zeroV (N 1)) == pairV (encode (insert 1 Leaf)) (N 1) &&
            step (boundary (encode (insert 1 Leaf)) (pairV (N 1) zeroV)) == pairV (encode Leaf) zeroV)
      (fail "initialization or reset")
    putStrLn (file ++ " passed " ++ show (length cases) ++ " insertions and boundary checks")

main :: IO ()
main = do
  checkInvariant
  example <- loadProgram "examples/gcd.surface" >>= either fail pure
  choices <- projections example "gcd"
  unless (choices == [2]) (fail ("unexpected measures " ++ show choices))
  library <- loadProgram "experiments/surface/Measured.surface" >>= either fail pure
  checkLowering library
  direct <- either fail pure (compileLoaded example)
  viaWalk <- either fail pure (compileLoaded library)
  checkEuclid direct viaWalk
  checkInsertion

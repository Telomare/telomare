-- Compare the production prover with the component-by-component trial.
module Main (main) where

import Control.Monad (forM_, unless)
import qualified Data.IntSet as IS
import Data.List (intercalate, isInfixOf)
import qualified Data.Map as M
import System.Environment (getArgs)

import Core.Content (termId)
import Core.Eval (evalWith)
import Core.Value
import Surface.Compile (Compiled(..), compileFile, compileLoaded, fromSources)
import Surface.Interp (interp)
import Surface.Parser (parseTyped)
import Surface.Prove (prove)

-- Use a fresh helper at each depth. Every wrapper recurses over its own list.
chain :: Int -> String -> String
chain depth body =
  let name i = "layer" ++ show i
      defs i = [name i ++ " [] = 0", name i ++ " (x:xs) = " ++
                (if i==0 then "assert (\\v -> v < 4) x" else name (i-1) ++ " x") ++ " + " ++ name i ++ " xs"]
      wrap = replicate (depth+1) '[' ++ "n" ++ replicate (depth+1) ']'
  in "step (_, (s,i)) =\n  let " ++ intercalate "\n      " (concatMap defs [0..depth]) ++
     "\n      n = readNat 0 i\n  in (s,if n < " ++ body ++ " then " ++ name depth ++ " " ++ wrap ++ " else 0)\n"

replace :: String -> String -> String -> String
replace old new source
  | old `notElem` lines source = error ("missing test line " ++ old)
  | otherwise = unlines (map change (lines source))
  where change s = if s == old then new else s

check :: String -> Bool -> String -> IO ()
check label success src = do
  let compiled = do
        m <- parseTyped "Trial.surface" src
        (l,_) <- fromSources (M.singleton "Trial" m) "Trial"
        compileLoaded l
  case compiled of
    Left e | not success && "must satisfy its annotation" `isInfixOf` e -> pure ()
           | otherwise -> fail (label ++ " " ++ e)
    Right c -> do
      unless success (fail (label ++ " accepted an invalid program"))
      let pairs = [listV [N a,N b] | a <- [0..5], b <- [0..5]]
          inputs = map N [0..8] ++ pairs ++ [listV [xs,xs] | xs <- pairs]
          run = evalWith True (cStep c)
      forM_ inputs $ \i -> do
        let x = pairV (pairV (N 1) (N (nodeCount i))) (pairV (N 1) i)
        unless (interp (cIR c) x == Right (run x)) (fail (label ++ " failed on " ++ show i))

main :: IO ()
main = do
  (mode:report:files) <- getArgs
  let trial = mode == "trial"
  forM_ [0,1,2,4,8,16,32] $ \n -> do
    check ("guard " ++ show n) (n == 0 || trial) (chain n "4")
    check ("bad guard " ++ show n) False (chain n "5")
  source <- readFile "experiments/caller-facts/All.surface"
  let output s = unlines (init (lines source) ++ ["  in (s," ++ s ++ ")"])
      guarded expr = output ("if all (\\x -> x < 4) ns then " ++ expr ++ " else 0")
  check "predicate directly" True (guarded "bounded ns")
  check "predicate through wrapper" trial source
  check "predicate twice" trial (guarded "outer [ns,ns]")
  check "later element" False (guarded "outer [ns,[4]]")
  check "weaker predicate" False (output "if all (\\x -> x < 5) ns then outer [ns] else 0")
  check "unrestricted input" False (output "outer [ns]")
  check "two calls" False (guarded "outer [ns] + outer [[4]]")
  check "unused result" False (replace "      outer (x:xs) = bounded x + outer xs"
    "      outer (x:xs) = let dead = bounded x in outer xs" (output "outer [[1],[4]]"))
  check "explicit promise" False (replace "      outer [] = 0"
    "      outer xs requires True\n      outer [] = 0" source)
  let nested bound = replace "      ns = map (readNat 0) (rawList i)"
        "      ns = map (compose (map (readNat 0)) rawList) (rawList i)"
        (output ("if all (all (\\x -> x < " ++ bound ++ ")) ns then outer ns else 0"))
  check "arbitrary nested lists" trial (nested "4")
  check "weaker nested predicate" False (nested "5")
  mutual <- readFile "experiments/caller-facts/Mutual.surface"
  check "mutual" trial mutual
  check "mutual violation" False (replace "  in (s,even [9,3,8,2])" "  in (s,even [9,3,8,4])" mutual)
  let folded bound args = unlines (init (lines mutual) ++
        ["      ns = map (readNat 0) (rawList i)"
        ,"  in (s,if all (\\x -> x < " ++ bound ++ ") ns then even " ++ args ++ " else 0)"])
  check "mutual induction" trial (folded "4" "ns")
  check "weaker mutual predicate" False (folded "5" "ns")
  check "changed mutual input" False (folded "4" "(9:4:ns)")
  putStrLn (mode ++ " passed 30 caller checks")
  -- The helper has its own rank. It cannot pay for either recursive
  -- call in f. A one-pass prototype credited f with a linear bound.
  measured <- compileFile "experiments/caller-facts/Measures.surface" >>= either fail pure
  let (errors,linear) = prove (cIR measured)
      input = pairV (pairV zeroV (N 5)) (pairV zeroV (N 5))
      expected = pairV zeroV (N 1500)
  unless (null errors && IS.null linear &&
          evalWith True (cStep measured) input == expected &&
          interp (cIR measured) input == Right expected) (fail "mixed recursion measures")
  putStrLn "Independent measure check passed"
  results <- mapM (\path -> do
    result <- compileFile path
    pure (path ++ " " ++ either id (\c -> show (termId (cStep c),prove (cIR c))) result)) files
  writeFile report (unlines results)
  putStrLn (mode ++ " checked " ++ show (length results) ++ " fixture reports")

-- Run through run-prover-performance.sh. Inputs are elaborated before timing.
module Main (main) where

import Control.Exception (evaluate)
import Control.Monad (forM_, replicateM, unless)
import qualified Data.IntSet as IS
import Data.IORef
import Data.List (intercalate, isInfixOf, sort)
import qualified Data.Map as M
import GHC.Stats
import System.CPUTime
import System.Environment (getArgs)
import System.Mem (performGC)
import Text.Printf (printf)

import Core.Value (natV, pairV)
import Surface.Compile (Loaded(..), loadProgram)
import Surface.Elab (elaborate)
import Surface.Interp (interp)
import Surface.IR (Program)
import Surface.Parser (parseModule)
import Surface.Prelude (kernelSource)
import Surface.Prove (prove)

load :: Loaded -> IO Program
load l = either fail (pure . fst) (elaborate (ldPrelude l) (ldModules l) (ldMain l))

source :: String -> IO Program
source s = do
  pre <- either fail pure (parseModule "<prelude>" kernelSource)
  m <- either fail pure (parseModule "<performance probe>" s)
  either fail (pure . fst) (elaborate pre (M.singleton "Perf" m) "Perf")

branches :: Int -> Bool -> String
branches n checked =
  let term j = "if (a + " ++ show j ++ ") * b then 1 else 0"
      xs = "[" ++ intercalate "," (map term [1..n]) ++ "]"
      output = if checked then "(" ++ xs ++ " :: (\\x -> x == " ++ show n ++ "))" else xs
  in "step ((a,b), (s,i)) = (s, " ++ output ++ ")"

gap :: Int -> String
gap k = "step ((a,b), (s,i)) = (s, (" ++ show k ++ " * a + " ++ show (k+1) ++
  " * b :: (\\x -> x < " ++ show (k `div` 4) ++ " || x > " ++ show (k `div` 2) ++ ")))"

-- A fresh proof search on the same immutable IR each time.
{-# NOINLINE once #-}
once :: IORef [Program] -> IO Int
once ref = do
  ps <- readIORef ref
  evaluate (sum [length fs + IS.size lin | p <- ps, let (fs,lin) = prove p])

bench :: String -> [Program] -> IO ()
bench label ps = do
  ref <- newIORef ps
  result <- once ref
  let batch :: Int -> IO (Double, Double)
      batch n = do
        performGC
        a <- allocated_bytes <$> getRTSStats
        start <- getCPUTime
        values <- replicateM n (once ref)
        end <- getCPUTime
        performGC
        b <- allocated_bytes <$> getRTSStats
        unless (all (==result) values) (fail "inconsistent proof result")
        pure (fromIntegral (end-start) / 1e9, fromIntegral (b-a) / 1024 :: Double)
  (t,_) <- batch 1
  let n = max 1 (min 1000 (ceiling (15 / max 0.001 t))) :: Int
  samples <- replicateM 5 (batch n)
  let median f = sort (map f samples) !! 2 / fromIntegral n :: Double
  printf "%s,%.5f,%.1f,%d,%d\n" label (median fst) (median snd) n result

-- Force the diagnostic text, including the location, on budget exhaustion.
checkBudget :: IO ()
checkBudget = do
  program <- source (branches 15 True)
  case prove program of
    ([],_) -> putStrLn "15 checks completed"
    (fs,_) -> do
      let msg = unlines (map show fs)
      unless ("<performance probe>:1:1: cannot prove: the prover gave up on step" `isInfixOf` msg) (fail msg)
      putStrLn "15 checks reached the budget with a located diagnostic"

report :: FilePath -> IO ()
report path = do
  result <- loadProgram path
  let checked = do
        loaded <- result
        elaborate (ldPrelude loaded) (ldModules loaded) (ldMain loaded)
  putStrLn (path ++ " " ++ either id (show . prove . fst) checked)

main :: IO ()
main = do
  args <- getArgs
  case args of
    "--report":paths -> mapM_ report paths
    "--suite":paths -> mapM (\p -> loadProgram p >>= either fail load) paths >>= bench "suite"
    ["--budget-check"] -> checkBudget
    ["--shared"] -> sharedChecks
    "--branches":sizes -> branchBench (map read sizes)
    paths -> benchmark paths

-- Only zero/nonzero tests on the two sizes affect control flow. The four
-- boundaries below therefore cover all paths of each generated source.
sharedChecks :: IO ()
sharedChecks = do
  let programs =
        [ "step ((a,b), (s,i)) = let v = if a then " ++ show t ++ " else " ++ show f ++
          " in (s, ([if " ++ guard ++ " then " ++ yes ++ " else " ++ no ++
          ", v] :: (\\xs -> xs == 2)))"
        | t <- [0..2 :: Int], f <- [0..2 :: Int]
        , guard <- ["a","b","v","if a then b else 0"]
        , goal <- ["0","1","2","if a then " ++ show t ++ " else " ++ show f]
        , let ann = "(v :: (\\h -> h == (" ++ goal ++ ")))"
        , (yes,no) <- [(ann,"v"),("v",ann)] ]
      boundaries = [pairV sizes sizes | a <- [0,1], b <- [0,1]
                   , let sizes = pairV (natV a) (natV b)]
  forM_ programs $ \src -> do
    p <- source src
    let valid = all (either (const False) (const True) . interp p) boundaries
        accepted = null (fst (prove p))
    unless (valid == accepted) (fail (show (valid,accepted) ++ " " ++ src))
  putStrLn ("Shared binding checks passed: " ++ show (length programs))

-- The same constructed list with three distinct demands and a second
-- guard shape that does not directly test a product for nonzero.
branchBench :: [Int] -> IO ()
branchBench sizes = do
  putStrLn "case,cpu_ms,allocated_KiB,batch,checksum"
  let run label n program = do
        p <- source program
        case prove p of
          ([],_) -> bench (label ++ "-" ++ show n) [p]
          (fs,_) | "too many cases" `isInfixOf` show fs ->
            putStrLn (label ++ "-" ++ show n ++ ",budget")
          (fs,_) | label `elem` ["elements","elements-threshold"]
                 , "must satisfy its annotation" `isInfixOf` show fs ->
            putStrLn (label ++ "-" ++ show n ++ ",unproved")
          (fs,_) -> fail (show fs)
      list n suffix predicate =
        let item j = "if (a + " ++ show j ++ ") * b" ++ suffix ++ " then 1 else 0"
        in "step ((a,b), (s,i)) = (s, ([" ++ intercalate "," (map item [1..n])
           ++ "] :: (\\x -> " ++ predicate ++ ")))"
  forM_ sizes $ \n -> do
    run "spine" n (branches n True)
    run "threshold" n (list n " > 2" ("x == " ++ show n))
    run "head" n (list n "" "fst x < 2")
    run "elements" n (list n "" "List (\\h -> h < 2) x")
    run "elements-threshold" n (list n " > 2" "List (\\h -> h < 2) x")
  forM_ negative $ \src -> do
    p <- source ("step ((a,b), (s,i)) = (s, " ++ src ++ ")")
    case prove p of
      (fs,_) | "must satisfy its annotation" `isInfixOf` show fs -> pure ()
      result -> fail (src ++ " " ++ show result)
  putStrLn "False claims rejected"
  -- The result interval [0,1] alone cannot prove the selected value.
  correlated <- source "step ((a,b), (s,i)) = (s, ((if a then 1 else 0) :: (\\r -> if a then r == 1 else r == 0)))"
  unless (null (fst (prove correlated))) (fail "lost guard correlation")
  putStrLn "Correlated claim proved"
  where
    negative =
      [ "([if a then 1 else 0] :: (\\x -> fst x == 1))"
      , "([if a then 1 else 0] :: (\\x -> x == 2))"
      , "([if a then (1 :: (\\x -> 0)) else 0] :: (\\x -> x == 1))"
      , "([if a then 0 else (1 :: (\\x -> 0))] :: (\\x -> x == 1))"
      , "(if a * b then (b :: (\\x -> x == 0)) else 0)"
      , "(if a * b then 0 else (b :: (\\x -> x == 0)))"
      , "([if a then 1 else 0] :: (\\x -> Nat x))" ]

benchmark :: [FilePath] -> IO ()
benchmark paths = do
  programs <- mapM (\path -> loadProgram path >>= either fail load) paths
  putStrLn "case,cpu_ms,allocated_KiB,batch,checksum"
  bench "suite" programs
  forM_ ["test/cases/ok_tree.surface","test/cases/ok_induct_map_length.surface","examples/gcd.surface"] $ \p ->
    loadProgram p >>= either fail load >>= bench p . pure
  forM_ [5,8,11,13] $ \n -> forM_ [False,True] $ \checked ->
    source (branches n checked) >>= bench ((if checked then "checked-" else "output-") ++ show n) . pure
  forM_ [100,1000,10000,100000] $ \k ->
    source (gap k) >>= bench ("gap-" ++ show k) . pure

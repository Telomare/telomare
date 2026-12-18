module Main (main) where

import Control.Monad (forM_, unless, when)
import Core.Cost (Cost(..), Model(Digits), measure)
import Core.Eval (evalWith)
import Core.Term (Term)
import Core.Text (parseTerm)
import Core.Value
import System.Environment (getArgs)
import System.FilePath ((</>))

load :: FilePath -> IO Term
load file = readFile file >>= either fail pure . parseTerm

trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV l r | k <- [0..n-1], l <- trees k, r <- trees (n-1-k)]

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

-- Feed the actual saved state back into both programs after every step.
traceSteps :: (Val -> Val) -> (Val -> Val) -> Val -> [Val] -> IO ()
traceSteps _ _ _ [] = pure ()
traceSteps old new s (i:is) = do
  let x = boundary s i
      before = old x
  unless (before == new x) (fail ("different step at " ++ showVal x))
  traceSteps old new (fstV before) is

cost :: Term -> (Integer,Integer)
cost t = let (_,Cost time space) = measure Digits t (boundary (N 2) (N 3))
         in (toInteger time, toInteger space)

main :: IO ()
main = do
  [dir] <- getArgs
  files <- lines <$> readFile (dir </> "programs")
  changed <- lines <$> readFile (dir </> "changed")
  let small = concatMap trees [0..4]
      malformed = pairV (N 1) zeroV
      tag n fields = pairV (N n) (listV fields)
      play n = tag 1 [N n]
      leaf = tag 0 []
      node v = tag 1 [leaf, v, leaf]
  forM_ files $ \file -> do
    old <- load (dir </> "ref" </> file ++ ".core")
    new <- load (dir </> "results" </> file ++ ".core")
    let compareSteps = traceSteps (evalWith True old) (evalWith True new)
    forM_ small $ \s -> forM_ small $ \i -> compareSteps s [i]
    case file of
      "examples/tictactoe.surface" ->
        compareSteps zeroV ([leaf] ++ map play [1,1,4,2,5,3,9,0] ++ [tag 2 []])
      "examples/tree.surface" ->
        forM_ [zeroV, node (N 2), node malformed] $ \s ->
          compareSteps s [N 3, N 1, N 2, malformed, N 4]
      "examples/shapes.surface" ->
        compareSteps zeroV [listV [tag 0 [N 3], tag 1 [N 2,N 5]], listV [tag 1 [malformed,N 1]]]
      "examples/surface/WrappingCounter.surface" ->
        compareSteps (N 14) [N 1,N 2,N 3]
      _ -> pure ()
    when (file `elem` changed) $
      putStrLn (file ++ "  " ++ show (cost old) ++ " -> " ++ show (cost new))
  putStrLn (show (length small ^ (2 :: Int)) ++ " boundaries per step, " ++
            show (length files - length changed) ++ " identical Core files")
  forM_ ["RawCounter","Checked","Counter"] $ \name -> do
    term <- load (dir </> name ++ ".core")
    putStrLn (name ++ "  " ++ show (cost term))
  stats <- evalWith True <$> load (dir </> "Stats.core")
  let saved a b = listV [N a,N b]
      check s i expected =
        unless (stats (boundary s i) == expected) (fail ("bad Stats step at " ++ showVal (boundary s i)))
  check zeroV (N 3) (pairV (saved 1 3) (N 1))
  check (saved 1 3) (N 4) (pairV (saved 2 7) (N 2))
  check (saved 2 7) malformed (pairV (saved 2 7) (N 2))
  forM_ [listV [N 9, malformed], listV [malformed, N 9], N 3, N 1] $ \s ->
    check s (N 4) (pairV (saved 1 4) (N 1))

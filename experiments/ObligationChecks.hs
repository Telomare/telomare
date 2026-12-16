-- Run with cabal exec --offline -- runghc experiments/ObligationChecks.hs
module Main (main) where

import Control.Monad (forM, forM_, unless)
import qualified Data.Map as M
import Core.Value
import Surface.Compile
import Surface.Interp
import Surface.Parser
import Surface.Prelude

-- All trees through three pair nodes, plus some longer spines.
trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV a b | k <- [0..n-1], a <- trees k, b <- trees (n-1-k)]

sources :: [String]
sources =
  [ "step (_, (s, i)) = if " ++ guard ++ " then (s, ((" ++ expr ++
    ") :: (\\x -> " ++ goal ++ "))) else (s, 0)"
  | guard <- ["1","Nat i","i","i < s","i == s","s > 0","List Nat i","same i s"]
  , expr <- ["i","s","fst i","snd i","i + s","i - s","i * s","i % s","i / s","(s, i)"]
  , goal <- ["Nat x","x","x == i","x < s","x > i","same x i","x == 0","x < i + 1"] ]
  ++ [ "step (_, (s, i)) = if " ++ guard ++ " then (s, (map (\\x -> " ++
       body ++ ") i :: List Nat)) else (s, 0)"
     | guard <- ["1","List Nat i","Nat i","List Nat (snd i)"]
     , body <- ["x","x + 1","(x, x)","x * 2","fst x","snd x"] ]

main :: IO ()
main = do
  pre <- either fail pure (parseModule "<prelude>" (kernelSource ++
    "map _ [] = []\nmap f (x:xs) = f x : map f xs\n"))
  let vals = concatMap trees [0..3] ++ map natV [4,7,8]
      boundaries = [pairV (pairV (natV (nodeCount s)) (natV (nodeCount i))) (pairV s i)
                   | s <- vals, i <- vals]
  counts <- forM sources $ \src -> do
    m <- either (fail . (++ src)) pure (parseModule "<check>" src)
    case compileLoaded (Loaded pre (M.singleton "Check" m) "Check") of
      Left _ -> pure (0 :: Int)
      Right c -> do
        forM_ boundaries $ \x -> case interp (cIR c) x of
          Left e -> fail (src ++ "\n" ++ showVal x ++ "\n" ++ e)
          Right _ -> pure ()
        pure 1
  let accepted = sum counts
  unless (accepted > 0 && accepted < length sources) (fail "expected both outcomes")
  print (length sources, accepted, accepted * length boundaries)

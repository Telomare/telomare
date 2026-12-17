module Main where

import Control.Monad (forM, forM_, unless)
import Data.List (isInfixOf)
import Data.Maybe (fromMaybe)
import Numeric.Natural (Natural)
import System.Environment (getArgs)
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)

import Core.Content (termId)
import Core.Cost
import Core.Eval
import Core.Report
import Core.Term (termSize)
import Core.Value
import Surface.Compile
import Surface.Interp (interp)

program :: String -> FilePath
program name = "experiments/fixed-points/" ++ name ++ ".surface"

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

samples :: [Val]
samples = [listV (take k (cycle [N 2,N 1,N 3,N 0])) | k <- [0,1,4,16]]

number :: Val -> Natural
number = fromMaybe 0 . asNat

answers :: [(String, Val -> Natural)]
answers = [(kind ++ shape, sum . map number . fromListV)
          | shape <- ["Tree","Calls"], kind <- ["Direct","Project","Visit","Fold"]] ++
          [(name,\i -> if i == N 7 then 0 else 1) | name <- ["Scope","VisitScope"]] ++
          [("Bindings", const 4)
          ,("Numbers",spineLen), ("OriginalChild",\i -> 2 * number i + 2)]

-- Use an independent expected answer as well as both execution semantics.
exercise :: String -> (Val -> Natural) -> IO String
exercise name expected = do
  c <- compileFile (program name) >>= either fail pure
  let term = cStep c
      inputs = samples ++ [N 7, pairV (N 1) (N 2), listV [pairV (N 2) zeroV,N 3]]
      check x want = unless (interp (cIR c) x == Right want && evalWith True term x == want)
                       (fail (name ++ " wrong answer on " ++ showVal x))
  forM_ inputs $ \i -> forM_ [zeroV, pairV (N 1) (N 2)] $ \s ->
    check (boundary s i) (pairV s (N (expected i)))
  forM_ [Reference,Digits] $ \model -> do
    let predict = preparePredictor (predictor model Standard term)
    forM_ (take 2 samples) $ \i -> do
      let x = boundary zeroV i
          (r, Cost t s) = measure model term x
          p = predict x
          bound n v = maybe False (>= n) (asNat v)
      unless (r == pairV zeroV (N (expected i)) && bound t (fstV p) && bound s (sndV p))
        (fail (name ++ " failed " ++ show model ++ " on " ++ showVal i))
  let cost i = let (_,Cost t s) = measure Digits term (boundary zeroV i) in show t ++ "/" ++ show s
  putStrLn (unwords (name : show (termSize term) : map cost samples))
  pure (show (termId term))

reject :: String -> String -> IO ()
reject name function = do
  result <- compileFile (program name)
  case result of
    Left err | ("cannot bound the recursion of @Fixed." ++ function) `isInfixOf` err ->
      putStrLn (name ++ " rejected by termination check")
    Left err -> fail err
    Right _ -> fail (name ++ " unexpectedly accepted")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  case args of
    [] -> do
      putStrLn "Program Core-nodes digits-time/space at lengths 0, 1, 4, 16"
      ids <- forM answers $ \(name,expected) -> (name,) <$> exercise name expected
      forM_ [("DirectTree","ProjectTree"),("DirectTree","VisitTree"),("Scope","VisitScope")] $
        \(left,right) -> case (lookup left ids,lookup right ids) of
          (Just a,Just b) | a == b -> pure ()
          _ -> fail (left ++ " and " ++ right ++ " expected identical Core")
      reject "Rose" "cata"
      reject "Identity" "cata"
      reject "Revisit" "walk"
    ["descent"] -> do
      _ <- exercise "Rose" (const 3)
      reject "Identity" "cata"
      reject "Revisit" "walk"
    _ -> fail "expected no arguments or descent"

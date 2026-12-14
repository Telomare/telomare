module LifetimeStudy where

import Control.Exception (evaluate)
import Control.Monad (forM_,unless)
import Core.Cost
import Core.Eval
import Core.Library
import Core.Report hiding (Branch)
import Core.Value
import Data.List (intercalate)
import GraphIR
import qualified Main as B
import System.Environment
import System.IO
import System.Mem
import GHC.Stats

import LifetimeChecks (variants, check, small, stress)


study :: String -> String -> Code -> [Val] -> IO ()
study name kind code xs = do
  let g = lower Branch code
  unless (valid g) (fail name)
  forM_ variants $ \(label,layout) -> do
    let plan = layout g
        f = execute plan
    forM_ xs $ \v -> unless (f v == run code v) (fail (show (name,kind,label,v)))
    timings <- B.bench (head xs) f
    let extra = head (counts plan) - head (counts g)
    putStrLn (intercalate "," ([name,kind,label,show (frameSize plan),show extra] ++ timings))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  case args of
    [name,label] -> do
      let (t,x) = stress 100000 name
          layout = maybe (error label) id (lookup label variants)
          plan = layout (lower Branch (compile True t))
      evaluate (frameSize plan)
      performGC
      result <- evaluate (execute plan x)
      performGC
      stats <- getRTSStats
      unless (result == evalWith True t x) (fail name)
      putStrLn (intercalate "," [name,label,show (frameSize plan),show (max_live_bytes stats)])
    [] -> do
      small
      putStrLn "case,kind,layout,slots,clear_sites,ns,bytes"
      forM_ B.cases $ \(name,build,input,_) -> do
        t <- build
        let size = case name of
              "reverse" -> 64
              "sum" -> 32
              "gcd" -> 8
              "fib" -> 7
              _ -> 32
            xs = map (B.boundary . input) [size,0,1,3]
        study name "step" (compile True t) xs
        forM_ [Reference,Digits] $ \m -> do
          let cost schema = compile True (predictionTerm (predictorFor m schema t))
          study name (modelName m) (cost Standard) xs
          check name (cost WithAllocation) xs
    _ -> fail "expected no arguments or stress case and layout"

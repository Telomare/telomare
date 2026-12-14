module ControlStudy where

import Arena
import MachineChecks (build,tests)
import Control.Monad (forM_,unless)
import Core.Cost
import Core.Eval
import Core.Library
import Core.Report hiding (layout)
import Core.Value
import Data.List (intercalate)
import qualified Main as B
import System.Environment
import System.IO

import ControlChecks (long, controls)

study :: String -> Code -> Val -> IO ()
study name c x = do
  let plan = build c
      flat = flatten plan
      depth = fuelSlots flat
      old = execute OnFull 512 plan
      new = executeFlat OnFull 512 (defaultWords 512) depth flat
      (answer,peak) = new x
  unless (peak <= depth && answer == old x && fst answer == Right (run c x)) (fail name)
  a <- B.bench x (fst . old)
  b <- B.bench x (fst . fst . new)
  putStrLn (intercalate "," ([name] ++ map show [instructionCount flat,depth,8*depth,peak] ++ a ++ b))

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["long"] -> long
    [] -> do
      hSetBuffering stdout LineBuffering
      tests
      controls
      putStrLn "case,instructions,static_depth,fuel_bytes,observed_depth,recursive_ns,recursive_bytes,flat_ns,flat_bytes"
      forM_ B.cases $ \(name,source,input,_) -> do
        t <- source
        let size = case name of
              "reverse" -> 64
              "sum" -> 32
              "gcd" -> 8
              "fib" -> 7
              _ -> 32
            v = B.boundary (input size)
        study (name ++ "-step") (compile True t) v
        forM_ [Reference,Digits] $ \m -> do
          let cost s = compile True (predictionTerm (predictorFor m s t))
          study (name ++ "-" ++ modelName m) (cost Standard) v
          let ext = build (cost WithAllocation)
              flat = flatten ext
              small = B.boundary (input 3)
              old = execute EveryAllocation 512 ext small
              (new,d) = executeFlat EveryAllocation 512 (defaultWords 512) (fuelSlots flat) flat small
          unless (new == old && fst new == Right (run (cost WithAllocation) small) &&
                  d <= fuelSlots flat) (fail name)
    _ -> fail "expected no arguments or long"

module Main where

import Control.Exception (evaluate)
import Control.Monad (forM_, replicateM, replicateM_, unless)
import Data.IORef
import Data.List (intercalate, sort)
import GHC.Stats
import Numeric.Natural
import System.CPUTime
import System.Environment
import System.IO
import System.Mem
import Core.Cost
import Core.Eval
import Core.Report
import Core.Term
import Core.Value
import Surface.Compile

data Bounds = Bounds !Natural !Natural

reader :: Model -> Term -> Val -> Bounds
reader m t = let runP = preparePredictor (predictorFor m Standard t)
             in \x -> case decodeReport Standard (runP x) of
               Left e -> error e
               Right r -> case (lookupBound "time" r, lookupBound "space" r) of
                 (Just a, Just b) -> Bounds a b
                 _ -> error "missing bounds"

{-# NOINLINE once #-}
once :: IORef Val -> (Val -> a) -> IO ()
once ref f = readIORef ref >>= evaluate . f >> pure ()

bench :: Val -> (Val -> a) -> IO [String]
bench x f = do
  ref <- newIORef x
  let batch k = do
        performGC
        before <- getRTSStats
        start <- getCPUTime
        replicateM_ k (once ref f)
        end <- getCPUTime
        performGC
        after <- getRTSStats
        pure ((end-start) `div` (1000 * toInteger k),
              (allocated_bytes after - allocated_bytes before) `div` fromIntegral k)
  once ref f
  (pilot,_) <- batch 2
  let k = fromInteger (max 1 (min 200000 (5000000 `div` max 1 pilot)))
  samples <- replicateM 5 (batch k)
  let (ns,bytes) = sort samples !! 2
  pure [show ns, show bytes]

cases :: [(String, IO Term, Natural -> Val, [Natural])]
cases =
  [ ("ignore-list",constant,ones,large)
  , ("ignore-num",constant,N . (*2),large)
  , ("reverse",source "test/cases/ok_local_rev.surface",ones,[8,16,32,64,128,256])
  , ("sum",source "examples/sumlist.surface",ones,[4,8,16,32,64,128])
  , ("gcd",source "examples/gcd.surface",adjacent,[4,6,8,10,12])
  , ("fib",source "test/cases/ok_fib.surface",N,[3,5,7,9,11]) ]
  where
    constant = pure (Pair Zero Zero)
    ones n = listV (replicate (fromIntegral n) (N 1))
    large = [32,256,2048,16384,65536]
    adjacent n = (\(a,b) -> pairV (N a) (N b)) (iterate (\(a,b) -> (a+b,a)) (1,0) !! fromIntegral n)
    source path = compileFile path >>= either fail (pure . cStep)

boundary :: Val -> Val
boundary i = pairV (pairV zeroV (N (nodeCount i))) (pairV zeroV i)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  case args of
    [] -> do
      putStrLn "case,model,n,exec_ns,exec_bytes,predict_ns,predict_bytes,time,bound_time,space,bound_space"
      forM_ cases $ \(name,build,input,sizes) -> do
        t <- build
        forM_ [Reference,Digits] $ \m -> do
          let execute = evalWith (m == Digits) t
              predictStep = reader m t
          forM_ sizes $ \n -> do
            x <- evaluate (boundary (input n))
            a <- bench x execute
            b <- bench x predictStep
            let (y,Cost w s) = measure m t x
                Bounds u v = predictStep x
            unless (y == execute x && u >= w && v >= s) (fail (name ++ show (m,n)))
            putStrLn (intercalate "," ([name,modelName m,show n] ++ a ++ b ++ map show [w,u,s,v]))
    [name,model,size,mode] -> do
      (_,build,input,_) <- case filter (\(key,_,_,_) -> key == name) cases of
        [c] -> pure c
        _ -> fail name
      m <- either fail pure (parseModel model)
      t <- build
      x <- evaluate (boundary (input (read size)))
      performGC
      case mode of
        "execute" -> evaluate (evalWith (m == Digits) t x) >> pure ()
        "predict" -> evaluate (reader m t x) >> pure ()
        _ -> fail mode
      performGC
      stats <- getRTSStats
      putStrLn (intercalate "," [name,model,size,mode,show (max_live_bytes stats)])
    _ -> fail "expected no arguments or CASE MODEL SIZE execute|predict"

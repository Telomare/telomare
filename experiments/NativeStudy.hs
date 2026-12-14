module NativeStudy where

import Control.Exception (evaluate)
import Control.Monad (forM_, unless)
import Core.Cost
import Core.Eval
import Core.Library
import Core.Report
import Core.Term
import Core.Value
import Data.IORef
import Data.List (intercalate)
import GHC.Stats
import qualified Main as B
import NativePrediction
import System.CPUTime
import System.IO
import System.Mem

type Runner = Val -> Val

portable :: Model -> Schema -> Term -> Runner
portable m s = preparePredictor . predictorFor m s

decoded :: Runner -> Val -> Report
decoded f = either error id . decodeReport Standard . f

cold :: Term -> Val -> (Term -> Runner) -> IO [String]
cold t x build = do
  ref <- newIORef t
  input <- newIORef x
  performGC
  before <- getRTSStats
  start <- getCPUTime
  step <- readIORef ref
  B.once input (decoded (build step))
  end <- getCPUTime
  performGC
  after <- getRTSStats
  pure [show ((end-start) `div` 1000),show (allocated_bytes after-allocated_bytes before)]

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

check :: String -> Model -> Term -> [Val] -> IO ()
check name m t xs = forM_ [Standard,WithAllocation] $ \schema -> do
  let oracle = portable m schema t
      candidate = native m schema t
  forM_ xs $ \x -> do
    let a = oracle x
        b = candidate x
    unless (a == b) (fail (show (name,m,schema,x,a,b)))

extras :: [Val]
extras = [boundary s i | s <- [zeroV,N 7,pairV (N 1) (N 2)], i <- inputs]
  where
    inputs = map N [0,1,2,3,4,7,8,15,16,31,32] ++
      [listV [N 0,N 0,N 2,N 0],listV [pairV (N 2) (N 3),N 1,N 0],
       pairV (N 3) (N 9),pairV (N 0) (pairV (N 7) (N 3))]

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  putStrLn "case,model,n,portable_ns,portable_bytes,native_ns,native_bytes,first_portable_ns,first_portable_bytes,first_native_ns,first_native_bytes"
  forM_ B.cases $ \(name,build,input,sizes) -> do
    t <- build
    evaluate (termSize t)
    forM_ [Reference,Digits] $ \m -> do
      let oracle = portable m Standard t
          candidate = native m Standard t
      forM_ sizes $ \n -> do
        x <- evaluate (B.boundary (input n))
        c <- cold t x (portable m Standard)
        d <- cold t x (native m Standard)
        a <- B.bench x (decoded oracle)
        b <- B.bench x (decoded candidate)
        unless (oracle x == candidate x) (fail (show (name,m,n)))
        putStrLn (intercalate "," ([name,modelName m,show n] ++ a ++ b ++ c ++ d))
      check name m t (map (B.boundary . input) sizes ++ if name == "reverse" then extras else [])
  forM_ allPrims $ \p -> do
    let values = map N [0,1,2,3,7,8,15,16] ++ [listV [N 0,N 3,N 1],pairV (N 1) (N 4)]
        args = [boundary (N 3) (pairV a b) | a <- values,b <- values]
        term = Snd >>> Snd >>> primTerm p >>> Pair Fst Snd
    check (show p) Digits term args
  hPutStrLn stderr "All native reports matched."

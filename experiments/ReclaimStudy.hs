module ReclaimStudy where

import Arena
import Boundary
import Control.Monad (forM_,replicateM,replicateM_)
import Core.Term
import Data.List (intercalate,sort)
import GHC.Stats
import ReclaimChecks (checks, policies, start, shrink)
import SessionChecks (accept,inputT,stateT,loadStep,rollbackWith)
import Stateful
import System.CPUTime
import System.IO
import System.Mem

bench :: String -> Int -> Term -> String -> String -> IO ()
bench name n term input expected = benchAfter [] name n term input expected

benchAfter :: [(String,String)] -> String -> Int -> Term -> String -> String -> IO ()
benchAfter setup name n term input expected = forM_ policies $ \p -> do
  h <- start p OnFull (Limits n 4 50000 (if null setup then 512 else 12000) 2048) term
  forM_ setup $ \(x,y) -> accept h x y
  let once = accept h input expected
  replicateM_ 3 once
  sample <- once
  let batch k = do
        performGC
        before <- getRTSStats
        t0 <- getCPUTime
        replicateM_ k once
        t1 <- getCPUTime
        performGC
        after <- getRTSStats
        pure ((t1-t0) `div` (1000*toInteger k),
              (allocated_bytes after-allocated_bytes before) `div` fromIntegral k)
  (pilot,_) <- batch 2
  let k = fromInteger (min 3000 (max 2 (8000000 `div` max 1 pilot)))
  samples <- replicateM 5 (batch k)
  let (ns,bytes) = sort samples !! 2
      s = arenaStats (report sample)
  putStrLn (intercalate "," ([name,show n,show p,show ns,show bytes] ++
    map show [collections s,marked s,swept s,highWater s,retainedCells sample]))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  checks
  mapM_ rollbackWith policies
  counter <- loadStep "examples/counter.surface"
  let item = "[1, 2, 3, 4, 5]"
      echo = Pair inputT inputT
      wide = "[" ++ intercalate ", " (replicate 200 "1") ++ "]"
  putStrLn "case,cells,policy,cpu_ns,allocated_bytes,collections,marked,swept,peak,retained"
  forM_ [64,4096,65536,262144] $ \n -> do
    bench "counter" n counter "0" "0"
    bench "replace" n echo item item
  forM_ [416,4096,65536] $ \n -> bench "wide" n echo wide wide
  let repeated = Pair (Pair inputT Zero >>> Repeat (go (Pair one Id))) Zero
  forM_ [64,4096,65536] $ \n -> bench "build" n repeated "24" "0"
  let stranded = Pair (cond inputT stateT (Pair (inputT >>> Fst) Zero)) Zero
      large = "[" ++ intercalate "," (replicate 10000 "1") ++ "]"
  benchAfter [(large,"0")] "stranded" 65536 stranded "0" "0"
  shrink

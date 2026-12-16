-- Build with cabal exec -- ghc -O1 -package newlang experiments/RecursiveStudy.hs
module Main where

import qualified Backend.Arena as A
import Control.Monad (forM,forM_,replicateM_,unless,void)
import Data.IORef
import Data.List (sort)
import Surface.Compile (compileFile,cStep)
import System.CPUTime (getCPUTime)
import System.Mem (performGC)
import Text.Printf (printf)

record :: A.Session -> String -> (Char -> IO ()) -> IO A.Report
record h raw sink = do
  source <- newIORef raw
  let next = do
        remaining <- readIORef source
        case remaining of
          [] -> pure Nothing
          x:xs -> writeIORef source xs >> pure (Just x)
  A.advance h next sink (pure ()) >>= either (fail . show) (pure . A.report)

main :: IO ()
main = do
  putStrLn "program,input,tape_ns,shared_ns,tape_pairs,shared_pairs"
  forM_ [("fib",[2,7,12,17,20,21]),("split",[2,16,128,1027,4096])] $ \(name,ns) -> do
    c <- compileFile ("test/cases/ok_" ++ name ++ ".surface") >>= either fail pure
    let open p = A.open A.defaultLimits p >>= either (fail . show) pure
    tape <- open (A.prepare (cStep c))
    shared <- open (A.prepareCompiled c)
    forM_ ns $ \n -> do
      let raw = show (n :: Int)
          check h = do
            buf <- newIORef []
            report <- record h raw (\ch -> modifyIORef' buf (ch:))
            result <- readIORef buf
            pure (result,A.activeFuel report,A.pairCells (A.arenaStats report))
          measure h reps = do
            performGC
            start <- getCPUTime
            replicateM_ reps (void (record h raw (const (pure ()))))
            end <- getCPUTime
            pure (fromIntegral (end-start) / (1000 * fromIntegral reps) :: Double)
      (ref,depth,pairs) <- check tape
      (out,active,actual) <- check shared
      unless (out == ref && depth > 0 && active == 0) (fail (name ++ raw))
      let plain = measure tape (max 2 (min 1000 (div 100000 pairs)))
          fast = measure shared 2000
      samples <- forM [0..8::Int] $ \i ->
        if even i then (,) <$> plain <*> fast else flip (,) <$> fast <*> plain
      let median field = sort (map field samples) !! 4
      printf "%s,%d,%.1f,%.1f,%d,%d\n" name n (median fst) (median snd) pairs actual

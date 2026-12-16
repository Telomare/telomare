module Main where

import qualified Backend.Arena as A
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Session as S
import Control.Monad (forM,forM_,replicateM_,unless,void)
import Core.Library (compile)
import Data.IORef
import Data.List (sort)
import Surface.Compile (compileFile,cStep)
import System.CPUTime (getCPUTime)
import System.Mem (performGC)
import Text.Printf (printf)

run :: S.Session -> String -> (Char -> IO ()) -> IO S.Step
run session raw sink = do
  pending <- newIORef raw
  let source = do
        xs <- readIORef pending
        case xs of
          [] -> pure Nothing
          c:cs -> writeIORef pending cs >> pure (Just c)
  S.advance session source sink (pure ()) >>= either (fail . show) pure

measure :: Int -> IO () -> IO Double
measure n action = do
  performGC
  begin <- getCPUTime
  replicateM_ n action
  end <- getCPUTime
  pure (fromIntegral (end-begin) / (1000 * fromIntegral n))

main :: IO ()
main = do
  putStrLn "map,elements,tape_ns,scalar_ns,tape_pairs,scalar_pairs"
  forM_ ["add","less","square","chain","composed","mixed","five"] $ \name -> do
    term <- cStep <$> (compileFile ("test/cases/ok_map_" ++ name ++ ".surface") >>= either fail pure)
    let tape = M.flatten (M.prepare (G.lower G.Branch (compile True term)))
        l = A.defaultLimits
        limits = B.Limits (A.cells l) (A.bankWords l) (A.inputBytes l) (A.parseSlots l) (A.outputBytes l)
    base <- S.openWith S.Deferred M.OnFull limits (A.instructions l) tape >>= either (fail . show) pure
    fast <- A.open l (A.prepare term) >>= either (fail . show) pure
    forM_ [8,128,1024] $ \n -> do
      let values = case name of
            "five" -> [0,1,2,1,0,2,1,0]
            "chain" -> [0,1,2,3,9,19,7,0]
            "composed" -> [0,1,2,3,9,19,7,0]
            _ -> [0,1,7,8,9,19,3,0]
          raw = show (take n (cycle (values :: [Int])))
          verify session = do
            buf <- newIORef []
            step <- run session raw (\c -> modifyIORef' buf (c:))
            output <- readIORef buf
            pure (output,A.report step)
          sample session = measure (32768 `div` n) (void (run session raw (const (pure ()))))
      (ref,r) <- verify base
      (actual,f) <- verify fast
      unless (ref == actual && A.activeFuel r > 0 && A.activeFuel f == 0) (fail name)
      samples <- forM [1..7::Int] $ \i ->
        if odd i then (,) <$> sample base <*> sample fast
        else flip (,) <$> sample fast <*> sample base
      let median field = sort (map field samples) !! 3
      printf "%s,%d,%.1f,%.1f,%d,%d\n" name n (median fst) (median snd)
        (A.pairCells (A.arenaStats r)) (A.pairCells (A.arenaStats f))

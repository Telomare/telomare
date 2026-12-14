module ReclaimChecks (checks, shrink) where

import Backend.Arena.Machine
import MachineChecks (build)
import Backend.Arena.Boundary
import Backend.Arena.Session
import Control.Monad (forM_, unless)
import Data.List (intercalate)
import SessionChecks (accept, call, inputT, stateT)
import Core.Library
import Core.Term
import System.IO

start :: Mode -> Limits -> Term -> IO Session
start mode limits term =
  open Nothing mode limits 10000 (flatten (build (compile True term))) Nothing >>= either (fail . show) pure

-- Compare OnFull against EveryAllocation across complete sequences,
-- including the state observed after refusals and staging retries.
compareRuns :: Limits -> Term -> [String] -> IO ()
compareRuns limits t inputs = do
  h1 <- start OnFull limits t
  h2 <- start EveryAllocation limits t
  forM_ inputs $ \input -> do
    results <- mapM (\h -> do
      (r, y) <- call h input
      pure (fmap (\s -> (retainedCells s, inputPairs s, statePairs s, emitted (report s))) r, y)) [h1, h2]
    unless (head results == last results) (fail (show (limits, input, results)))

checks :: IO ()
checks = do
  let big = show (2^(64::Int)+5::Integer)
      x = "(0," ++ big ++ ")"
      inputs = ["0","1","[1,2,3]",big,x,"1","[1,","[2,4]","0","15",big,"0"]
      fan = Pair inputT one >>> Repeat (go (Pair Id Id))
      cases = [(Pair inputT stateT,inputs),(Pair inputT Fst,inputs),
               (Pair inputT inputT,inputs),(Pair Zero inputT,inputs),
               (Pair (Pair stateT inputT) stateT,inputs),
               (Pair fan (Fst >>> Fst),["63","0","64","0","70","0"])]
      capacities = [0..24] ++ [64..84] ++ [128]
  forM_ capacities $ \n -> forM_ cases $ \(t, values) ->
    compareRuns (Limits n 3 100 32 24) t values
  -- Force staging retries: splitting a compressed result and counting
  -- new shared state both require limbs after dispatch fills the heap.
  let wide = show (2^(128::Int)+3::Integer)
  forM_ [3..22] $ \n -> compareRuns (Limits n 4 100 32 64)
    (Pair Zero inputT) [wide,"1",wide,"3"]
  hPutStrLn stderr "Capacity, forced collection and recovery comparisons passed"

-- Dropping the high-address state must shorten subsequent sweeps.
shrink :: IO ()
shrink = do
  let item = "[1, 2, 3, 4, 5]"
      echo = Pair inputT inputT
      wide = "[" ++ intercalate ", " (replicate 200 "1") ++ "]"
  h <- start OnFull (Limits 65536 4 2048 512 2048) echo
  _ <- accept h wide wide
  _ <- accept h item item
  a <- accept h item item
  b <- accept h item item
  let sweeps = map (swept . arenaStats . report) [a, b]
  unless (last sweeps < head sweeps) (fail (show sweeps))

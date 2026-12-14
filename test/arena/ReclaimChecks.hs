module ReclaimChecks (policies, start, checks, shrink) where

import Backend.Arena.Machine
import MachineChecks (build)
import Backend.Arena.Boundary
import Control.Monad (forM_,unless)
import Data.List (intercalate)
import SessionChecks (accept,call,inputT,stateT)
import Core.Library
import Core.Term
import Backend.Arena.Session
import System.IO

policies :: [Policy]
policies = [Full,Prefix,Deferred,Indexed]

start :: Policy -> Mode -> Limits -> Term -> IO Session
start policy mode limits term =
  openWith policy mode limits 10000 (flatten (build (compile True term))) >>= either (fail . show) pure

-- Compare complete sequences, including the state observed after refusals.
compareRuns :: Mode -> Limits -> Term -> [String] -> IO ()
compareRuns mode limits t inputs = do
  hosts <- mapM (\p -> start p mode limits t) policies
  forM_ inputs $ \input -> do
    results <- mapM (\h -> do
      (r,y) <- call h input
      pure (fmap (\s -> (retainedCells s,inputPairs s,statePairs s,emitted (report s))) r,y)) hosts
    unless (all (==head results) results) (fail (show (limits,input,results)))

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
  forM_ [OnFull,EveryAllocation] $ \mode ->
    forM_ capacities $ \n -> forM_ cases $ \(t,values) ->
      compareRuns mode (Limits n 3 100 32 24) t values
  -- Force staging retries: splitting a compressed result and counting
  -- new shared state both require limbs after dispatch fills the heap.
  let wide = show (2^(128::Int)+3::Integer)
  forM_ [3..22] $ \n -> compareRuns OnFull (Limits n 4 100 32 64)
    (Pair Zero inputT) [wide,"1",wide,"3"]
  hPutStrLn stderr "Capacity, forced collection and recovery comparisons passed"

-- Dropping the high-address state must shorten subsequent sweeps.
shrink :: IO ()
shrink = do
  let item = "[1, 2, 3, 4, 5]"
      echo = Pair inputT inputT
      wide = "[" ++ intercalate ", " (replicate 200 "1") ++ "]"
  forM_ policies $ \p -> do
    h <- start p OnFull (Limits 65536 4 2048 512 2048) echo
    _ <- accept h wide wide
    _ <- accept h item item
    a <- accept h item item
    b <- accept h item item
    let sweeps = map (swept . arenaStats . report) [a,b]
    unless (case p of
      Full -> sweeps == [327680,327680]
      Indexed -> sweeps == [14,14]
      _ -> last sweeps < head sweeps) (fail (show (p,sweeps)))

module StateStudy where

import BlockPrediction
import qualified BlockStudy as B
import qualified ChildStudy as C
import Control.Monad
import Data.Bits (bit)
import Core.Term
import Core.Value
import qualified RepeatStudy as R
import System.Environment
import System.IO

modes :: [Mode]
modes = [WindowFuel,TrimState,ChildState,LeanState,BuiltState]

jobs :: [(String,Term,Val,Val)]
jobs = R.jobs ++
  [(name ++ show n,R.loop (go body),N n,pairV xs zeroV)
    | n <- [0,1,8,24], let xs = listV (replicate 12 (N 1)),
      (name,body) <- [("swap",Pair Snd Fst),("push",Pair Fst (Pair one Snd)),
                      ("rebuild",Pair Fst Snd)]]

-- Project after the exit, including the zero-trip path where BuiltState
-- has deliberately left child fields empty. Alternate which side holds
-- a wide value, and stop both before and after the first swap.
extra :: [(Term,[(Val,Val)])]
extra = [(R.loop body >>> Pair Snd Fst,inputs) |
          body <- [go swap,Pair Fst swap,go (Pair Fst (Pair one Snd))]]
  where
    swap = Pair Snd Fst
    values = [zeroV,N 1,N (bit 64),listV [N 1,N 2]]
    inputs = [(N f,pairV a b) | f <- [0..3],a <- values,b <- values]

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  source <- R.sources
  let report f = forM_ (jobs ++ source) $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      R.controlsWith (drop 1 modes) extra
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing or space"

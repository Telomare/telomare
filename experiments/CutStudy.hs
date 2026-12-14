module CutStudy where

import BlockPrediction
import qualified BlockStudy as B
import qualified ChildStudy as C
import Control.Monad
import Core.Term
import Core.Value
import qualified ProfileStudy as P
import qualified RepeatStudy as R
import qualified StateStudy as T
import System.Environment
import System.IO

modes :: [Mode]
modes = [BuiltState,BoundCut,StrictCut]

jobs :: [(String,Term,Val,Val)]
jobs = [job | job@(name,_,_,_) <- T.jobs, name `elem` ["drop","early","nested","wideBack"]]

guards :: [(String,Term,Val,Val)]
guards = [(name ++ suffix,R.loop body,N n,pairV h xs) |
  (name,body) <- [("guard",cond Fst (stop Id) (stop (Pair Snd Fst))),
                  ("single",cond Fst (stop Snd) (stop Fst))],
  (suffix,n,h) <- [("Zero",0,N 1),("Left",1,zeroV),("Right",1,N 1)]]
  where xs = listV (replicate 16 (N 1))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  source <- P.jobs
  let report f = forM_ (jobs ++ guards ++ source) $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      R.controlsWith (drop 1 modes) (T.extra ++ [(t,[(s,i)]) | (_,t,s,i) <- guards])
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["profile"] -> P.report modes (guards ++ source)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing, profile or space"

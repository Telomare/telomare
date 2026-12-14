module JointStudy where

import BlockPrediction
import qualified BlockStudy as B
import qualified ChildStudy as C
import Control.Monad
import qualified CutStudy as K
import Data.Bits (bit)
import Core.Term
import Core.Value
import qualified ProfileStudy as P
import qualified RepeatStudy as R
import qualified StateStudy as T
import System.Environment
import System.IO

modes :: [Mode]
modes = [StrictCut,PairSurvey,EagerSurvey,TailSurvey,BranchSurvey,RightFirst]

jobs :: [(String,Term,Val,Val)]
jobs = K.jobs ++ K.guards ++ skew

skew :: [(String,Term,Val,Val)]
skew = [(name ++ side,R.loop (stop body),N 1,pairV a b) |
  (name,a,b) <- [("largeHead",xs,N 3),("largeTail",N 3,xs),
                 ("wideTail",xs,N (bit 128)),("twoLists",xs,xs),
                 ("numeric",zeroV,N 3)],
  (side,body) <- [("Fst",Fst),("Snd",Snd),("Swap",Pair Snd Fst)]]
  ++ [("testHead",R.loop (cond Fst (stop Id) (stop Snd)),N 1,pairV xs (N 3)),
      ("testTail",R.loop (cond Snd (stop Id) (stop Fst)),N 1,pairV (N 3) xs)]
  where xs = listV (replicate 24 (N 1))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  source <- P.jobs
  let report f = forM_ (jobs ++ source) $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      R.controlsWith (drop 1 modes) (T.extra ++ [(t,[(s,i)]) | (_,t,s,i) <- K.guards ++ skew])
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["profile"] -> P.report modes (K.guards ++ skew ++ source)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing, profile or space"

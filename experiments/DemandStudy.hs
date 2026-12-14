module DemandStudy where

import BlockPrediction
import qualified BlockStudy as B
import qualified ChildStudy as C
import Control.Monad
import Core.Build (E(..))
import qualified SurveyDemand as D
import Core.Term
import Core.Value
import qualified CutStudy as K
import qualified JointStudy as J
import qualified ProfileStudy as P
import qualified RepeatStudy as R
import qualified StateStudy as T
import System.Environment
import System.IO

modes :: [Mode]
modes = [PairSurvey,BranchSurvey,LiveSurvey,ArmSurvey,StorageSurvey,ArmTail,GuardTail]

-- A joint use is possible, but the selected arm can need just one side.
mixed :: [(String,Term,Val,Val)]
mixed = [(name ++ suffix,R.loop (cond Fst (stop swapChildren) (stop result)),N 1,pairV h xs)
          | (name,result) <- [("maybeHead",Fst),("maybeTail",Snd)],
            (suffix,h) <- [("Both",zeroV),("One",N 1)]]
  ++ [("twoTrees",R.loop (cond Fst (stop Id) (stop Snd)),N 1,pairV xs xs)]
  where
    swapChildren = Pair Snd Fst
    xs = listV (replicate 24 (N 1))

-- Directly exercise the decision rule independently of profitability.
decisions :: IO ()
decisions = do
  let site = [2,1,3]
      l = D.mark site False Z
      r = D.mark site True Z
      check expr want = unless (D.eligible True True True expr site == want)
                          (fail ("unexpected joint survey decision " ++ show expr))
  check (l :& r) D.Joint
  check (IfZ Z l r) D.Separate
  check (IfZ Z (l :& r) l) D.Separate
  check (IfZ Z (l :& r) r) D.Joint
  check (l :& Loop Z Z ("optional",r)) D.Separate
  check (l :& D.mark [2,0,3] True Z) D.Separate
  check r D.Tail

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  source <- P.jobs
  let report f = forM_ (J.jobs ++ mixed ++ source) $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      decisions
      R.controlsWith (drop 2 modes) (T.extra ++ [(t,[(s,i)]) | (_,t,s,i) <- K.guards ++ J.skew ++ mixed])
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["profile"] -> P.report modes (K.guards ++ J.skew ++ mixed ++ source)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing, profile or space"

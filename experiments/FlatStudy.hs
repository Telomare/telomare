module FlatStudy where

import BlockPrediction
import qualified BlockStudy as B
import qualified ChildStudy as C
import Control.Monad
import Core.Value
import Core.Term
import Core.Library
import Core.Eval (evalWith)
import Core.Text
import qualified PredictionStudy as Predict
import qualified SurveyStudy as Survey
import qualified CutStudy as K
import qualified DemandStudy as D
import Data.Bits (bit)
import qualified JointStudy as J
import qualified ProfileStudy as P
import qualified ReturnStudy as X
import qualified RepeatStudy as R
import qualified StateStudy as T
import System.Environment
import System.IO

modes :: [Mode]
modes = [RelayBuilt,CellHeads,LoopHeads,ScanHeads,HybridHeads,QuickHeads]

lists :: [(String,Val)]
lists =
  [("unit32",listV (replicate 32 (N 1))),
   ("zeroHeads",listV (concat (replicate 8 [zeroV,N 3]))),
   ("zeroEnd",listV [N 1,N 2,zeroV,zeroV]),
   ("nested",listV (replicate 12 (pairV (N 1) (N 3)))),
   ("nestedFirst",listV (pairV (N 1) (N 3):map N [1..15])),
   ("nestedLast",listV (map N [1..15] ++ [pairV (N 1) (N 3)])),
   ("wideHeads",listV (replicate 8 (N (bit 64)))),
   ("wideFirst",listV (N (bit 128):map N [1..15])),
   ("wideLast",listV (map N [1..15] ++ [N (bit 128)])),
   ("mixed",listV [N (bit 64),zeroV,pairV (N 1) (N 2),N 1])]

-- The input can start flat but a continuing arm may replace it with
-- a nested list. Never propagate the incoming proof through that edge.
edges :: [(Term,[(Val,Val)])]
edges = [(build body,[(N n,v) | n <- [0,1,2,4],v <- values]) |
         body <- [step,cond Fst (stop Snd) (cond Snd (go update) (go change)),
                  cond Fst (stop Snd) (go change)]]
  where
    build body = Snd >>> Pair Fst (Pair Snd Zero) >>> Repeat body
    update = Pair (Fst >>> Snd) (Pair (Fst >>> Fst) Snd)
    change = Pair (Pair (Pair one one) (Fst >>> Snd)) (Pair (Fst >>> Fst) Snd)
    step = cond Fst (stop Snd) (go update)
    values = [zeroV,N 2,listV [N 1,N 2,N 3]] ++ map snd lists

controls :: IO ()
controls = do
  t <- either fail pure (parseTerm (printTerm "gap" headGap))
  let (_,flat) = Predict.prepare (compile True t)
      big = N (bit 128)
      trees = concatMap Survey.trees [0..9] ++ map snd lists ++
              [big,pairV big big,pairV (pairV zeroV (pairV big big)) big]
      residual (P h v) = nodeCount h - spineLen h + residual v
      residual (N _) = 0
  forM_ trees $ \v -> do
    let x = foldr1 pairV [N (Survey.prefix v),N (nodeCount v - spineLen v),v]
        want = N (residual v)
    unless (evalWith True t x == want && B.raw flat x == want) (fail (show (v,want)))
  hPutStrLn stderr (show (length trees) ++ " head checks passed")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  compiled <- P.jobs
  let source = compiled ++ [("reverse" ++ show n,t,s,listV (map N [1..n])) |
                  ("reverse",t,s,_) <- compiled,n <- [0,1,32]] ++
               [("rev_" ++ name,t,s,v) | ("reverse",t,s,_) <- compiled,(name,v) <- lists]
      probes = K.guards ++ J.skew ++ D.mixed ++ X.extra
      report f = forM_ (K.jobs ++ probes ++ source) $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      controls
      R.controlsWith (drop 1 modes) (edges ++ X.edges ++ T.extra ++ [(t,[(s,i)]) | (_,t,s,i) <- probes])
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["profile"] -> P.report modes (probes ++ source)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing, profile or space"

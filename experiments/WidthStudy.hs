module WidthStudy where

import BlockPrediction
import qualified BlockStudy as B
import qualified FlatStudy as F
import qualified ChildStudy as C
import Control.Monad
import Core.Value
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

import qualified LinkStudy as L
import qualified FrontStudy as H
import qualified ArenaPrediction as A
import qualified PredictionStudy as Predict
import Core.Eval (eval,evalWith)
import Core.Library
import Core.Text

modes :: [Mode]
modes = FreeHeads : widthModes

lists :: [(String,Val)]
lists = [("width" ++ show b,listV (replicate 16 (N (bit b)))) |
         b <- [8,16,32,62,64,127,128,255,256]] ++
        [("boundary" ++ show b,listV (map N [bit b-1,bit b,bit b+1])) |
         b <- [63,64,127,128,191,192,255,256]]

controls :: IO ()
controls = do
  let ns = [0..512] ++ [n | b <- [10..257] ++ [511,512,513,1023,1024],
                         n <- [bit b-1,bit b,bit b+1,bit b+bit (b-1)]]
      values = [v | n <- ns,v <- [N n,pairV (N 3) (N n)]]
  forM_ modes $ \mode -> do
    saved <- either fail pure (parseTerm (printTerm "width" (widthTerm mode)))
    let (_,flat) = Predict.prepare (compile True saved)
    when (mode /= FreeHeads) $ forM_ [64,256,4096] $ \n ->
      unless (eval saved (N n) == zeroV) (fail ("defining term " ++ show (mode,n)))
    forM_ values $ \v -> do
      let want = N (A.storage (N (spineLen v)))
          (answer,_) = Predict.raw flat 4096 64 v
      unless (evalWith True saved v == want && answer == Right want)
        (fail (show (mode,v,want,answer)))
  hPutStrLn stderr (show (length values * length modes) ++ " width checks passed")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  compiled <- P.jobs
  let source = compiled ++ [("reverse" ++ show n,t,s,listV (map N [1..n])) |
                  ("reverse",t,s,_) <- compiled,n <- [0,1,32]] ++
               [("rev_" ++ name,t,s,v) | ("reverse",t,s,_) <- compiled,(name,v) <- F.lists ++ H.lists ++ lists]
      probes = K.guards ++ J.skew ++ D.mixed ++ X.extra ++ L.extra
      scale = [(name ++ show n,t,s,listV (map N xs)) | ("reverse",t,s,_) <- compiled,
               n <- [32,63,64,96,128], (name,xs) <- [("ascending",[1..n]),("unit",replicate (fromIntegral n) 1)]]
      report f = forM_ (K.jobs ++ probes ++ source ++ scale) $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      controls
      R.controlsWith (drop 1 modes) (L.edges ++ F.edges ++ X.edges ++ T.extra ++ [(t,[(s,i)]) | (_,t,s,i) <- probes])
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["scale"] -> P.report modes scale
    ["profile"] -> P.report modes (probes ++ source)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing, profile, scale or space"

module FrontStudy where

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
import qualified SurveyStudy as S
import qualified ArenaPrediction as A
import qualified PredictionStudy as Predict
import Core.Eval (evalWith)
import Core.Library
import Core.Text

modes :: [Mode]
modes = [LinkFuel,LargerHeads,MaxHeads,SumHeads,FreeHeads]

lists :: [(String,Val)]
lists = [("repeat" ++ show n,listV (replicate 16 (N n))) |
         n <- [63,64,4095,4096,bit 63-1,bit 63]] ++
  [("cross",listV (map N [bit 63-1,bit 63,bit 64-1,bit 64])),
   ("lateWide",listV (map N [1..31] ++ [N (bit 128)])),
   ("hidden",listV [N 64,pairV zeroV (pairV (N 3) oneV),N 65]),
   ("zeroRun",listV (replicate 12 zeroV ++ [N 4096])),
   ("lastZero",listV [N 64,N 65,zeroV])]
  where oneV = N 1

controls :: IO ()
controls = do
  let big = N (bit 128)
      values = concatMap S.trees [0..8] ++ map snd (lists ++ F.lists) ++
        [foldr pairV t [N 65,h] | t <- [zeroV,big], b <- [6,12,63,64,127,128],
          n <- [bit b-1,bit b,bit b+1], h <- [N n,pairV zeroV (pairV (N 1) (N n))]]
      nested (P (P _ _) _) = True
      nested (P _ t) = nested t
      nested _ = False
  forM_ (tail modes) $ \m -> do
    saved <- either fail pure (parseTerm (printTerm "front" (frontSurvey m)))
    let (_,flat) = Predict.prepare (compile True saved)
    forM_ values $ \v -> do
      let x = foldr1 pairV [N (nodeCount v),N (spineLen v),v]
          want = foldr1 pairV [N (S.prefix v),N (A.storage v),if nested v then oneV else zeroV]
          oneV = N 1
      unless (evalWith True saved x == want && B.raw flat x == want) (fail (show (m,v,want)))
  hPutStrLn stderr (show (length values * length (tail modes)) ++ " front surveys passed")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  compiled <- P.jobs
  let source = compiled ++ [("reverse" ++ show n,t,s,listV (map N [1..n])) |
                  ("reverse",t,s,_) <- compiled,n <- [0,1,32]] ++
               [("rev_" ++ name,t,s,v) | ("reverse",t,s,_) <- compiled,(name,v) <- F.lists ++ lists]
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

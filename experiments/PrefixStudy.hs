module PrefixStudy where

import qualified ArenaPrediction as A
import BlockPrediction
import qualified BlockStudy as B
import qualified ChildStudy as C
import Control.Monad
import Core.Eval (evalWith)
import Core.Library
import Core.Term
import Core.Text
import Core.Value
import qualified CutStudy as K
import qualified DemandStudy as D
import Data.Bits (bit)
import qualified JointStudy as J
import qualified ProfileStudy as P
import qualified PredictionStudy as Predict
import qualified RepeatStudy as R
import qualified SurveyStudy as S
import qualified StateStudy as T
import System.Environment
import System.IO

modes :: [Mode]
modes = [ShortSide,CountLeft,PrefixLeft,NumericTail]

extra :: [(String,Term,Val,Val)]
extra = [(name,R.loop (cond Fst (stop Id) (stop (Pair Snd Fst))),N 1,pairV a b) |
         (name,a,b) <- [("smallHead",N 1,xs),("smallTail",xs,listV [N 1]),
                        ("deepHead",ys,xs),("deepTail",xs,ys),
                        ("wideHead",big,xs),("wideBoth",pairV big big,pairV big big),
                        ("zeroRun",xs,foldr pairV xs (replicate 12 zeroV)),
                        ("leftZeros",foldr pairV xs (replicate 12 zeroV),ys),
                        ("leftList",xs,N 2),("leftNested",ys,big),
                        ("leftLong",listV (replicate 96 (N 1)),N 1)]]
  ++ [(name,R.loop (cond Fst (stop (Pair Snd Fst)) (stop Id)),N 1,v) |
       (name,v) <- [("empty",zeroV),("zeroHead",pairV zeroV xs),
                    ("immediate",N (bit 63)),("limb",N (bit 64)),("wide",big)]]
  ++ [("nestedSplit",R.loop (Snd >>> cond Fst (stop Id) (stop (Pair Snd Fst))),
       N 1,pairV xs (pairV ys xs)),
      ("alternating",R.loop (cond Fst (stop Id) (go (Pair Snd Fst))),
       N 6,pairV (N 1) xs)]
  where
    xs = listV (replicate 24 (N 1))
    ys = listV (replicate 8 (pairV (N 1) (N 2)))
    big = N (bit 128)

controls :: IO ()
controls = do
  t <- either fail pure (parseTerm (printTerm "side" prefixSide))
  let (_,flat) = Predict.prepare (compile True t)
      run = evalWith True t
      wide = [N (bit b+k) | b <- [63,64,127,128], k <- [0,1]]
      vals = wide ++ [pairV a b | a <- [N 1,zeroV],b <- wide]
      cases = [(fstV v,sndV v) | v <- concatMap S.trees [0..9]] ++
              [(a,b) | a <- vals,b <- vals] ++
              [(a,b) | (_,_,_,v) <- extra, (a,b) <- [(fstV v,sndV v),(sndV v,fstV v)]]
  forM_ cases $ \(a,b) -> do
    let x = foldr1 pairV [N (nodeCount a + nodeCount b),N (spineLen a),N (spineLen b),a,b]
        want = foldr1 pairV [N (nodeCount a),N (A.storage a),N (S.prefix a)]
    unless (run x == want && B.raw flat x == want) (fail (show (x,want,run x)))
  hPutStrLn stderr (show (length cases) ++ " selected subtree checks passed")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  source <- P.jobs
  let probes = K.guards ++ J.skew ++ D.mixed ++ extra
      report f = forM_ (K.jobs ++ probes ++ source) $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      controls
      R.controlsWith (drop 1 modes) (T.extra ++ [(t,[(s,i)]) | (_,t,s,i) <- probes])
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

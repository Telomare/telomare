module SurveyStudy where

import qualified ArenaPrediction as A
import BlockPrediction
import qualified BlockStudy as B
import Control.Monad
import Core.Eval (evalWith)
import Core.Library
import Core.Term
import Core.Text
import Core.Value
import Data.Bits (bit)
import Numeric.Natural
import qualified PredictionStudy as P
import SessionChecks (stateT,inputT)
import System.Environment
import System.IO

trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV a b | k <- [0..n-1], a <- trees k, b <- trees (n-1-k)]

prefix :: Val -> Natural
prefix (N _) = 0
prefix (P _ t) = 1 + prefix t

controls :: IO ()
controls = do
  term <- either fail pure (parseTerm (printTerm "survey" survey))
  cut <- either fail pure (parseTerm (printTerm "suffix" suffixNodes))
  let (_,flat) = P.prepare (compile True term)
      run = evalWith True term
      (_,cutFlat) = P.prepare (compile True cut)
      count = evalWith True cut
      wide = [N (bit b + k) | b <- [63,64,127,128], k <- [0,1]]
      cases = concatMap trees [0..8] ++
        [pairV (pairV a b) (pairV c d) | a <- wide, b <- wide,
          c <- [N 1,pairV zeroV (pairV a b)], d <- wide]
  forM_ cases $ \v -> do
    let x = pairV (N (nodeCount v)) (pairV (N (spineLen v)) v)
        want = pairV (N (prefix v)) (N (A.storage v))
    unless (run x == want && B.raw flat x == want) (fail (show (v,want)))
    forM_ [0,1,2,3,spineLen v,spineLen v+1] $ \k -> do
      let y = pairV (N (nodeCount v)) (pairV (N (spineLen v)) (pairV (N k) v))
          nodes = N (nodeCount (primVal PMonus (pairV v (N k))))
      unless (count y == nodes && B.raw cutFlat y == nodes) (fail (show (v,k,nodes)))
  hPutStrLn stderr (show (length cases) ++ " surveys and six cuts per tree passed")
  B.controls [Fair,Exact]

jobs :: [(String,Term,Val,Val)]
jobs = [(n,t,s,i) | (n,t,s,i) <- B.jobs,
         n `elem` ["sum","swap","wide","drop","tail16","tail128","tail1024","fan16"]] ++
  [(name,step,s,N 1) | (name,s) <-
    [("late128",foldr pairV (pairV (N 1) (N 128)) (replicate 127 zeroV))
    ,("nested",pairV (pairV (N 2) (N 1024)) (N 1024))
    ,("siblings",pairV (N 1024) (pairV (pairV (N 1) (N 1024)) (N 1024)))
    ,("dense",listV (replicate 32 (N 1)))]] ++
  [("project",Pair (stateT >>> Fst) inputT,pairV (N 1024) (N 1),N 1)]
  where step = Pair stateT (Snd >>> monusT)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  timing <- case args of
    [] -> controls >> pure False
    ["timing"] -> pure True
    _ -> fail "expected no argument or timing"
  putStrLn $ if timing
    then "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
    else "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
  forM_ jobs $ \(name,t,s,i) -> B.trial [Compact,Fair,Exact] timing name t s i
  forM_ [63,128] $ \b ->
    B.trial [Fair,Exact] timing ("huge" ++ show b) (Pair stateT (Snd >>> monusT))
      (pairV (N 1) (N (bit b))) (N 1)
  let big = N (bit 128)
  B.trial [Exact] timing "hugeProject" (Pair (stateT >>> Fst) inputT)
    (pairV big (pairV big big)) (N 1)
  B.trial [Exact] timing "hugeDrop" (Pair stateT (Snd >>> monusT))
    (pairV big (pairV (N 1) big)) (N 1)

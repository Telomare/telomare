module TailStudy where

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
import Data.Bits (bit)
import qualified PredictionStudy as P
import SessionChecks (stateT,inputT)
import qualified SurveyStudy as S
import System.Environment
import System.IO

modes :: [Mode]
modes = [Guarded,Cached,Final,Selective]

at :: Int -> Term
at n = stateT >>> comps (replicate n Snd)

lastOnly,keep :: Int -> Term
lastOnly n = Pair stateT (at n)
keep n = foldr (Pair . at) Zero [1..n]

-- Exercise roots live across other allocations, head reads, cuts after
-- a chain, and independently scheduled paths on both boundary values.
probes :: [Term]
probes =
  [at 4,lastOnly 4,keep 4,Pair (at 2 >>> Fst) (at 4),
   Pair (Pair (at 1) inputT) (Pair (at 3) (at 5)),
   Pair (at 3) (inputT >>> Snd >>> Snd >>> Snd),
   Pair (at 2) inputT >>> monusT, Pair (at 3) (at 1) >>> divmodT]

-- Check the shortcut predicate independently. Always falling back
-- produces correct reports but defeats incremental accounting.
checkTag :: IO ()
checkTag = do
  saved <- either fail pure (parseTerm (printTerm "tag" taggedSurvey))
  let (_,f) = P.prepare (compile True saved)
      run = evalWith True saved
      nested (P (P _ _) _) = True
      nested (P _ b) = nested b
      nested _ = False
      big = N (bit 128)
      trees = concatMap S.trees [0..8] ++
        [listV [big,zeroV,big],pairV (pairV zeroV (pairV big big)) big,
         pairV zeroV (pairV big big),pairV big (pairV (pairV big big) big)]
  forM_ trees $ \v -> do
    let x = pairV (N (nodeCount v)) (pairV (N (spineLen v)) v)
        want = pairV (N (S.prefix v)) (pairV (N (A.storage v)) (N (if nested v then 1 else 0)))
    unless (run x == want && B.raw f x == want) (fail (show (v,want,run x)))
  hPutStrLn stderr (show (length trees) ++ " tagged survey comparisons passed")

controls :: [Mode] -> IO ()
controls variants = do
  checkTag
  let wide = [N (bit b+k) | b <- [63,64,127,128],k <- [0,1,3,5]]
      values = concatMap S.trees [0..5] ++ wide ++
        [pairV a (pairV zeroV (pairV b a)) | a <- wide, b <- [N 1,pairV a a]]
      inputs = [P.boundary v (pairV (N 1) v) | v <- values]
      configs = [(8,0),(65536,32)]
  forM_ probes $ \t -> do
    let (g,_) = P.prepare (compile True t)
    forM_ configs $ \(c,w) -> forM_ variants $ \mode -> do
      term <- B.build mode c w g
      saved <- either fail pure (parseTerm (printTerm "path" term))
      let (_,f) = P.prepare (compile True saved)
          run = evalWith True saved
      forM_ inputs $ \x -> do
        let want = B.expected c w g x
        unless (run x == want && B.raw f x == want && fstV want == evalWith True t x)
          (fail (show (mode,t,c,x,want,run x)))
  hPutStrLn stderr (show (length probes * length inputs * length configs * length variants)
    ++ " serialized tail comparisons passed")
  B.controls variants

jobs :: [(String,Term,Val,Val)]
jobs = [("depth" ++ show n,lastOnly n,dense,N 1) | n <- [2,4,8,16]] ++
  [("keep" ++ show n,keep n,dense,N 1) | n <- [4,8]] ++
  [("bare",at 8,dense,N 1)
  ,("nested",lastOnly 4,nested,N 1)
  ,("nestedKeep",keep 4,nested,N 1)
  ,("pastEnd",lastOnly 8,listV [N 1,N 2],N 1)
  ,("wideHeads",lastOnly 4,listV (replicate 8 big),N 1)
  ,("cross",lastOnly 4,pairV (N 1) (N (bit 63+1)),N 1)
  ,("number",lastOnly 4,big,N 1)
  ,("twoPaths",Pair (at 4) (inputT >>> comps (replicate 4 Snd)),dense,dense)]
  where
    big = N (bit 128)
    dense = listV (replicate 32 (N 1))
    nested = listV (replicate 16 (pairV (N 1) (N 7)))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let report f = forM_ jobs $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      controls (tail modes)
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing or space"

module HeadStudy where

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
import qualified SurveyStudy as S
import System.Environment
import System.IO
import qualified TailStudy as T

limits :: [Int]
limits = [2,4,8]

modes :: [Mode]
modes = Selective : map Heads limits ++ [Planned]

controls :: IO ()
controls = do
  let big = N (bit 128)
      deep = pairV (pairV big big) (pairV zeroV (pairV (N 1) big))
      sparse i = foldr pairV (pairV deep big) (replicate i zeroV)
      edges = [foldr pairV big (replicate 9 (N 1) ++ [v]) |
               v <- [N 63,N 64,N 65,zeroV,pairV zeroV (pairV (N 1) zeroV)]]
      cases = edges ++ concatMap S.trees [0..8] ++ map sparse [0..9] ++
        [foldr pairV big (take 12 (cycle [a,b,c])) |
          a <- [zeroV,big,deep], b <- [deep,N 1], c <- [big,deep]]
      nested (P (P _ _) _) = True
      nested (P _ t) = nested t
      nested _ = False
  forM_ [(k,build) | k <- limits,build <- [headSurvey,quickSurvey]] $ \(k,build) -> do
    saved <- either fail pure (parseTerm (printTerm "heads" (build k)))
    let (_,f) = P.prepare (compile True saved)
        run = evalWith True saved
    forM_ cases $ \v -> do
      let x = pairV (N (nodeCount v)) (pairV (N (spineLen v)) v)
          want = [S.prefix v,A.storage v,if nested v then 1 else 0] ++
                 map (A.storage . fstV) (take k (iterate sndV v))
          check y = map fstV (take (3+k) (iterate sndV y)) == map N want &&
                    iterate sndV y !! (3+k) == zeroV
      unless (check (run x) && check (B.raw f x)) (fail (show (k,v,want,run x)))
  hPutStrLn stderr (show (2 * length cases * length limits) ++ " head surveys passed")
  T.controls (tail modes)

jobs :: [(String,Term,Val,Val)]
jobs = [(n,t,s,i) | (n,t,s,i) <- T.jobs, n `elem`
        ["depth4","keep4","nested","nestedKeep","wideHeads","cross","pastEnd","number"]] ++
  [("nestedKeep" ++ show k,T.keep k,nested,N 1) | k <- [2,8]] ++
  [("sparse",T.keep 4,foldr pairV big [zeroV,deep,zeroV,big,deep],N 1)
  ,("deep",T.keep 4,listV (replicate 8 deep),N 1)
  ,("late",T.keep 4,listV (replicate 12 (N 1) ++ [deep]),N 1)
  ,("zeros",T.keep 4,listV (replicate 8 zeroV ++ [N 1]),N 1)
  ,("mixedWidth",T.keep 4,listV (replicate 16 (N 64)),N 1)
  ,("bigTail",T.keep 4,foldr pairV big (replicate 8 (N 1)),N 1)
  ,("beyond",T.keep 10,nested,N 1)
  ,("twoPaths",Pair (T.keep 4) (Snd >>> Snd >>> comps (replicate 4 Snd)),nested,nested)]
  where
    big = N (bit 128)
    deep = pairV (listV [N 1,N 2]) (pairV (N 1) (N 3))
    nested = listV (replicate 16 (pairV (N 1) (N 7)))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let report f = forM_ jobs $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      controls
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing or space"

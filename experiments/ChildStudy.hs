module ChildStudy where

import qualified ArenaPrediction as A
import qualified Backend.Arena.Machine as M
import BlockPrediction
import qualified BlockStudy as B
import Control.Monad
import Core.Eval (evalWith)
import Core.Library
import Core.Term
import Core.Text
import Core.Value
import Data.Bits (bit)
import Data.List (intercalate)
import qualified PredictionStudy as P
import SessionChecks (stateT)
import qualified SurveyStudy as S
import System.Environment
import System.IO

modes :: [Mode]
modes = [Exact,Bound,Separate,Joint,Guarded]

controls :: IO ()
controls = do
  term <- either fail pure (parseTerm (printTerm "both" both))
  let (_,flat) = P.prepare (compile True term)
      run = evalWith True term
      wide = [N (bit b + k) | b <- [63,64,127,128], k <- [0,1]]
      cases = concatMap S.trees [0..8] ++
        [pairV (pairV a b) (pairV c d) | a <- wide, b <- wide,
          c <- [N 1,pairV zeroV (pairV a b)], d <- wide]
      info v = pairV (N (S.prefix v)) (N (A.storage v))
  forM_ cases $ \v -> do
    let a = fstV v
        b = sndV v
        x = foldr1 pairV [N (nodeCount a + nodeCount b),N (spineLen a),N (spineLen b),v]
        want = foldr1 pairV [N (nodeCount a),info a,info b]
    unless (run x == want && B.raw flat x == want) (fail (show (v,want)))
  hPutStrLn stderr (show (length cases) ++ " joint child comparisons passed")
  B.controls [Bound,Separate,Joint,Guarded]

jobs :: [(String,Term,Val,Val)]
jobs = [(n,t,s,i) | (n,t,s,i) <- S.jobs,
         n `elem` ["sum","wide","drop","tail1024","late128","siblings","dense","project"]] ++
  [("two",parts,dense,N 1)
  ,("skip",Pair stateT (Snd >>> monusT),dense,N 7)
  ,("zero",Pair stateT (Snd >>> monusT),dense,zeroV)
  ,("divide",Pair stateT (Snd >>> divmodT),dense,N 7)
  ,("repeatUse",Pair parts (Pair (stateT >>> addT) (stateT >>> monusT)),dense,N 1)
  ,("depth4",Pair stateT (stateT >>> comps (replicate 4 Snd)),dense,N 1)
  ,("balanced",parts,pairV dense dense,N 1)
  ,("number",parts,big,N 1)
  ,("hugeProject",parts,pairV big (pairV big big),N 1)
  ,("hugeDrop",Pair stateT (Snd >>> monusT),pairV big (pairV (N 1) big),N 1)]
  where
    dense = listV (replicate 32 (N 1))
    big = N (bit 128)
    parts = Pair (stateT >>> Fst) (stateT >>> Snd)

space :: [Mode] -> String -> Term -> Val -> Val -> IO ()
space modes name t s i = forM_ modes $ \mode -> do
  let (g,_) = P.prepare (compile True t)
      x = P.boundary s i
  term <- B.build mode 65536 32 g
  let (_,f) = P.prepare (compile True term)
      (out,stats) = fst (M.executeFlat M.EveryAllocation 4096 8 (M.fuelSlots f) f x)
  unless (out == Right (B.expected 65536 32 g x)) (fail name)
  putStrLn (intercalate "," [name,show mode,show (A.storage x),show (M.highWater stats)])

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
      report (space modes)
    _ -> fail "expected no argument, timing or space"

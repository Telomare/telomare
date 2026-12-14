module JoinStudy where

import BlockPrediction
import qualified BlockStudy as B
import qualified BranchStudy as S
import qualified ChildStudy as C
import Control.Monad (forM_)
import Core.Term
import Core.Library
import Core.Value
import Data.Bits (bit)
import SessionChecks (stateT,inputT)
import System.Environment
import System.IO
import qualified TailStudy as T

modes :: [Mode]
modes = [Pruned,Common,Carry,Hybrid,Ready]

parts, rebuilt, partial, swapped, different :: Term
parts = Pair Fst Snd
rebuilt = S.choose stateT (stateT >>> parts)
partial = S.choose (Pair stateT inputT) (Pair stateT (T.at 2))
swapped = S.choose (Pair stateT inputT) (Pair inputT stateT)
different = S.choose Zero (Pair stateT inputT)

series :: Int -> Term
series n = comps (replicate n (S.choose Id parts))

probes :: [Term]
probes =
  [S.choose Zero parts >>> Pair Id (Pair Fst Snd),
   S.choose (Pair (T.at 2) inputT) (Pair (T.at 3) stateT) >>> Pair (Snd >>> Snd) Fst,
   swapped >>> cond Snd (Pair Id Fst) (Pair Snd Id),
   S.choose (Pair stateT Zero) (Pair stateT (T.at 1)) >>> Fst >>> Snd,
   rebuilt >>> Pair Id parts,rebuilt >>> Pair Id (Snd >>> Snd),
   partial >>> Pair Fst (Snd >>> Snd),swapped >>> parts,
   different >>> Pair Id parts,different >>> divmodT,
   swapped >>> cond Fst Snd (Pair Id Fst),
   S.choose (Pair inputT stateT) (Pair Zero stateT) >>> Snd,
   S.choose (S.choose Id parts) parts >>> Pair parts Id,
   S.choose (Pair stateT inputT) (Pair inputT stateT) >>> monusT,
   series 3 >>> Pair Id parts]

jobs :: [(String,Term,Val,Val)]
jobs = [(n,t,s,i) | (n,t,s,i) <- S.jobs,
         n `elem` ["keepZero","keepOne","joinZero","joinOne","throughOne","chainZero","chainOne"]] ++
  [(name ++ arm,t,s,i) | (name,t,s) <-
     [("rebuild",rebuilt >>> Pair Id parts,nested)
     ,("zero",rebuilt >>> Pair Id parts,zeroV)
     ,("swap",swapped >>> parts,nested)
     ,("partial",partial >>> Pair Fst (Snd >>> Snd),nested)
     ,("right",swapped >>> Snd,nested)
     ,("unequal",different >>> Pair Id parts,nested)
     ,("wide",swapped >>> parts,N (bit 128))]
    ,(arm,i) <- [("Zero",zeroV),("One",N 1)]] ++
  [("series" ++ show n,series n,N 2,N 1) | n <- [1,2,4,8]]
  where nested = listV (replicate 16 (pairV (N 1) (N 7)))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let report f = forM_ jobs $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      S.compareCases (tail modes) (S.probes ++ probes)
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing or space"

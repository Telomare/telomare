module BranchStudy where

import qualified Backend.Arena.Graph as G
import BlockPrediction
import qualified BlockStudy as B
import qualified ChildStudy as C
import Control.Monad
import Core.Eval (eval,evalWith)
import Core.Library
import Core.Term
import Core.Text
import Core.Value
import Data.Bits (bit)
import Data.Either (isLeft)
import qualified PredictionStudy as P
import SessionChecks (stateT,inputT,loadStep)
import System.Environment
import System.IO
import qualified TailStudy as T

modes :: [Mode]
modes = [Shared,Local,Trim,Direct,Scoped,Pruned]

-- Same predicate and same continuation with both arm orders.
choose :: Term -> Term -> Term
choose = cond inputT

joinUse :: Term -> Term
joinUse x = x >>> Pair (Pair Fst Snd) (Snd >>> Snd)

probes :: [Term]
probes =
  [choose Zero Id, choose inputT stateT, choose stateT (T.keep 3),
   joinUse (choose (Pair stateT inputT) (Pair inputT stateT)),
   Pair (choose (T.at 3) Zero) (Pair stateT inputT),
   Pair (Pair stateT inputT) (choose (T.at 2) (T.keep 3)),
   choose (cond stateT Zero (T.at 2)) (cond (inputT >>> Fst) stateT inputT),
   choose (Pair stateT stateT) (Pair inputT inputT) >>> cond Fst Snd (Pair Snd Fst),
   Pair (choose stateT inputT) (choose inputT (T.at 2)) >>> divmodT,
   choose (Snd >>> monusT) (Snd >>> mulT) >>> Snd,
   choose (T.at 2) stateT >>> Pair Snd (Pair Id Fst),
   Pair (T.at 1) (choose (T.at 2) (Pair (T.at 1) inputT))]

compareCases :: [Mode] -> [Term] -> IO ()
compareCases modes probes = do
  surface <- loadStep "experiments/BranchStep.surface"
  let cases = surface : probes
  let big = N (bit 128)
      vals = [zeroV,N 1,N 4,N (bit 63),big,listV [N 1,N 2,N 1],
              pairV zeroV (pairV big big),pairV (pairV big (N 1)) big]
      inputs = [P.boundary s i | s <- vals,i <- vals]
      configs = [(8,0),(128,1),(65536,32)]
      graph = fst . P.prepare . compile True
  forM_ modes $ \mode -> do
    forM_ [Repeat (go Id),choose Id (Repeat (go Id))] $ \t ->
      unless (isLeft (generate mode 8 0 (graph t))) (fail "accepted loop")
    forM_ (zip [1::Int ..] cases) $ \(j,t) -> do
      let g@(G.Block ops _) = graph t
      unless (any (\(_,ins) -> case ins of
                     G.Choose {} -> True
                     _ -> False) ops) (fail ("missing choice " ++ show j))
      forM_ configs $ \(c,w) -> do
        term <- B.build mode c w g
        saved <- either fail pure (parseTerm (printTerm "choice" term))
        let (_,f) = P.prepare (compile True saved)
            run = evalWith True saved
        forM_ inputs $ \x -> do
          let want = B.expected c w g x
          unless (run x == want && B.raw f x == want && fstV want == evalWith True t x)
            (fail (show (mode,j,c,x,want,run x,B.raw f x)))
        when (c == 8) $ forM_ [zeroV,N 1] $ \i -> do
          let x = P.boundary (N 2) i
          unless (eval saved x == B.expected c w g x) (fail "defining term mismatch")
  hPutStrLn stderr (show (length cases * length inputs * length configs * length modes)
    ++ " serialized choice comparisons passed")

jobs :: [(String,Term,Val,Val)]
jobs = [(name ++ arm,t,s,i) | (name,t,s) <-
    [("empty",choose Zero Id,nested)
    ,("keep",choose Zero (T.keep 8),nested)
    ,("reverse",choose (T.keep 8) Zero,nested)
    ,("dense",choose Zero (T.keep 8),dense)
    ,("join",joinUse (choose stateT (T.at 4)),nested)
    ,("through",Pair (choose Zero (T.keep 4)) stateT,nested)
    ,("both",choose (T.keep 2) (T.keep 8),nested)
    ,("nested",choose Zero (cond stateT inputT (T.keep 4)),nested)
    ,("wide",choose stateT (T.at 4),N (bit 128))
    ,("second",choose Zero (cond (inputT >>> Fst) Zero (T.keep 4)),nested)
    ,("chain",comps (replicate 4 (choose Id (Pair Fst Snd))),nested)]
    ,(arm,i) <- [("Zero",zeroV),("One",N 1)]] ++
    [("chain" ++ show n,comps (replicate n (choose Id (Pair Fst Snd))),N 2,N 1)
       | n <- [1,2,4,8]]
  where
    nested = listV (replicate 16 (pairV (N 1) (N 7)))
    dense = listV (replicate 32 (N 1))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let report f = forM_ jobs $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      compareCases modes probes
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    _ -> fail "expected no argument, timing or space"

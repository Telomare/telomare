module BlockStudy where

import qualified ArenaPrediction as A
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import BlockPrediction
import Control.Exception (evaluate)
import Control.Monad (forM,forM_,unless,when)
import Core.Eval (eval,evalWith)
import Core.Library
import Core.Term
import Core.Text
import Core.Value
import Data.Bits (bit)
import Data.Either (isLeft)
import Data.List (intercalate)
import qualified Main as Bench
import Numeric.Natural
import qualified PredictionStudy as P
import SessionChecks (inputT,stateT)
import qualified SiteWindowRule as Site
import SurvivorPrediction
import System.CPUTime
import System.Environment
import System.IO

expected :: Natural -> Natural -> G.Graph -> Val -> Val
expected c w g x = foldr1 pairV (A.answer e : map N
  [A.instructions e,A.work e,A.bank e,current f,allowance f,live f,attempts f,checks f])
  where
    e = A.predict g x
    f = forecast (SumWindow c w) g x

build :: Mode -> Natural -> Natural -> G.Graph -> IO Term
build mode c w g = either fail pure (generate mode c w g)

raw :: M.Flat -> Val -> Val
raw f x = either (error . show) id (fst (P.raw f 4096 8 x))

modes :: [Mode]
modes = [Frame,Fused,Compact]

-- Both projections of a legal boundary are available to the generated
-- code. Include ordinary prefixes with zero heads and compressed tails.
controls :: [Mode] -> IO ()
controls modes = do
  let small = map N [0,1,2,7] ++ [listV [N 1,N 0,N 2],
        pairV zeroV (pairV (N 1) (N 3)),pairV (pairV (N 2) (N 1)) zeroV]
      wide = [N k | b <- [63,64,127,128], k <- [bit b-1,bit b,bit b+1]]
      scalar = [(s,i) | i <- wide, s <- [zeroV,N 1,N (bit 65)]]
      matrix = [(s,i) | s <- small,i <- small] ++ scalar
      nested = [Pair (inputT >>> Fst) (inputT >>> Snd),
                inputT >>> Snd >>> Snd,Pair (Pair stateT inputT) (Pair inputT stateT),
                Pair (Snd >>> divmodT) (Snd >>> monusT) >>> addT]
      chain = inputT >>> comps (replicate 7 (Pair one Id))
      jobs = [(Snd >>> primTerm p,matrix) | p <- allPrims] ++
             [(t,[(a,b) | a <- small,b <- small]) | t <- nested] ++
             [(chain,matrix),(Pair Zero inputT,matrix),(inputT >>> Snd,matrix)]
      graph = fst . P.prepare . compile True
  forM_ [Repeat (go Id),cond Fst Snd Id] $ \t ->
    unless (isLeft (generate Compact 8 1 (graph t))) (fail "accepted control flow")
  forM_ (small ++ wide) $ \v -> case v of
    N n -> unless (evalWith True limbs v == N (A.storage (N n))) (fail "limb width")
    _ -> pure ()
  counts <- forM jobs $ \(t,cases) -> do
    let g = graph t
    forM_ [(8,0),(65536,32)] $ \(c,w) -> forM_ modes $ \mode -> do
      term <- build mode c w g
      saved <- either fail pure (parseTerm (printTerm "block" term))
      let run = evalWith True saved
          (_,flat) = P.prepare (compile True saved)
      forM_ cases $ \(s,i) -> do
        let x = P.boundary s i
            want = expected c w g x
            y = run x
            z = raw flat x
        unless (y == want && z == want && fstV y == evalWith True t x)
          (fail (show (mode,t,c,s,i,want,y,z)))
      when (c == 8) $ do
        let x = P.boundary (N 2) (N 1)
        unless (eval saved x == expected c w g x) (fail "defining term mismatch")
    pure (length cases * 2 * length modes)
  hPutStrLn stderr (show (sum counts) ++ " serialized block comparisons passed")

jobs :: [(String,Term,Val,Val)]
jobs =
  [("identity",Id,zeroV,N 7)
  ,("swap",Pair inputT stateT,N 3,listV [N 2,N 1])
  ,("sum",Pair stateT (Snd >>> addT),N 3,N 6)
  ,("drop",Pair stateT (Snd >>> monusT),listV [N 1,N 0,N 3],N 2)
  ,("divide",Pair stateT (Snd >>> divmodT),N 47,N 6)
  ,("wide",Pair inputT (Snd >>> mulT),N (bit 80),N (bit 70))
  ,("square",inputT >>> comps (replicate 4 (Pair Id Id >>> mulT)),zeroV,N 17)]
  ++ [("tail" ++ show n,Pair stateT (Snd >>> monusT),pairV (N 1) (N n),N 1)
      | n <- [16,128,1024]]
  ++ [("chain" ++ show n,inputT >>> comps (replicate n (Pair one Id)),zeroV,N 1)
      | n <- [4,12,24]]
  ++ [("tree" ++ show n,inputT >>> comps (replicate n (Pair Id Id)),zeroV,N 1)
      | n <- [4,8]]
  ++ [("fan" ++ show n,foldr (\k -> Pair (Pair (natT k) inputT)) Zero [1..n],N 1,N 4)
      | n <- [4,8,16]]

trial :: [Mode] -> Bool -> String -> Term -> Val -> Val -> IO ()
trial modes timing name t s i = do
  let sample@(g,flat) = P.prepare (compile True t)
      x = P.boundary s i
      want = expected 65536 32 g x
      adapted = scheduledForecast Always Site.Scan 65536 32 g
  unless timing $ do
    _ <- P.check sample x (evalWith True t x)
    unless (adapted x == forecast (SumWindow 65536 32) g x)
      (fail (name ++ " adapter mismatch"))
    pure ()
  adapter <- if timing then Bench.bench x adapted else pure []
  forM_ modes $ \mode -> do
    start <- getCPUTime
    term <- build mode 65536 32 g
    let text = printTerm "block" term
    bytes <- evaluate (length text)
    middle <- getCPUTime
    saved <- either fail pure (parseTerm text)
    let code = compile True saved
        p@(_,f) = P.prepare code
        run = evalWith True saved
    tape <- evaluate (M.instructionCount f)
    end <- getCPUTime
    let actual = run x
        executed = raw f x
        row fields = putStrLn (intercalate "," ([name,show mode] ++ fields))
    unless (actual == want && executed == want) (fail (show (name,mode,x,want,actual,executed)))
    if timing then do
      host <- Bench.bench x run
      arena <- Bench.bench x (raw f)
      row (map (show . (`div` 1000)) [middle-start,end-middle] ++ host ++ arena ++ adapter)
    else do
      cost <- P.check p x want
      let (_,stats) = P.raw f 4096 8 x
          fresh = M.pairCells stats + M.limbCells stats - fromIntegral (A.storage x)
      row (map show [M.instructionCount flat,dagSize saved,bytes,tape] ++
        map show [A.instructions cost,A.fresh cost,A.bank cost] ++ map show [fresh,M.collections stats])

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  let report timing = forM_ jobs $ \(name,t,s,i) -> trial modes timing name t s i
  case args of
    [] -> do
      controls modes
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report False
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report True
    ["core",name] -> case [t | (n,t,_,_) <- jobs,n == name] of
      [t] -> build Compact 65536 32 (fst (P.prepare (compile True t))) >>= putStr . printTerm "block"
      _ -> fail ("unknown block " ++ name)
    _ -> fail "expected no argument, timing, or core NAME"

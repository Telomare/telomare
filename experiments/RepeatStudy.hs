module RepeatStudy where

import qualified Backend.Arena.Graph as G
import qualified ArenaPrediction as A
import qualified SurvivorPrediction as S
import Data.List (intercalate)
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
import qualified PredictionStudy as P
import SessionChecks (stateT,inputT,loadStep)
import System.Environment
import System.IO

modes :: [Mode]
modes = [FullFuel,DeferredFuel,IncrementalFuel,WindowFuel]

-- State supplies fuel and input supplies the initial loop value.
loop :: Term -> Term
loop h = Snd >>> Repeat h

grow,early,branch,nested :: Term
grow = loop (go (Pair one Id))
early = loop (Pair Id Snd)
branch = loop (cond Id (stop one) (go Snd))
nested = loop (go (Repeat (go (Pair one Id))))

-- No mapped roots at the inner Back. The 12 live cells are the
-- pinned state (3), active outer fuel (3), old inner fuel (3),
-- next value (2) and one partial limb of the two-limb decrement.
edgeCheck :: [Mode] -> IO ()
edgeCheck modes = do
  let t = loop (stop (Repeat Id))
      x = P.boundary (listV (replicate 3 (N 1)))
            (pairV (N (bit 128)) (listV [N 1,zeroV,N 1]))
      (g,_) = P.prepare (compile True t)
      f = S.forecast (S.SumWindow 65536 0) g x
  unless ((S.live f,S.attempts f,S.checks f) == (12,2,1)) (fail (show f))
  forM_ modes $ \m -> do
    term <- B.build m 65536 0 g
    let (_,flat) = P.prepare (compile True term)
        want = B.expected 65536 0 g x
    unless (evalWith True term x == want && B.raw flat x == want) (fail "nested roots")

controls :: [Mode] -> IO ()
controls modes = controlsWith modes []

controlsWith :: [Mode] -> [(Term,[(Val,Val)])] -> IO ()
controlsWith modes extra = do
  edgeCheck modes
  let small = [zeroV,N 1,N 2,N 4,listV [N 1,N 2,N 1],
               pairV zeroV (pairV (N 1) (N 2))]
      wide = [N (bit b+k) | b <- [63,64,127,128],k <- [0,1,2]]
      inputs = [(f,z) | f <- small,z <- small ++ [N (bit 64)]]
      exits = [(f,z) | f <- wide ++ [pairV (N 2) (N (bit 128))],z <- [zeroV,N 1,N 2]]
      cases = extra ++ [(t,inputs) | t <-
                  [loop (go Id),grow,loop (go Snd),loop (stop suc),
                   loop (go (Pair Id Id)),loop (go (Pair Fst Snd)),
                   loop (go (Pair Id one >>> monusT)),
                   Pair grow (Pair stateT inputT),grow >>> Pair Fst Snd,
                   cond inputT grow early,branch,
                   Pair stateT (loop (go (Pair Id one)))]] ++
              [(loop (stop (Repeat Id)),[(outer,pairV inner (listV [N 1,zeroV,N 1])) |
                 outer <- small ++ [N (bit 64)],inner <- wide]),
               (early,inputs ++ exits),(branch,exits),
               (nested,[(N f,pairV (N 2) (N i)) | f <- [0..3],i <- [0..2]])]
      configs = [(8,0),(128,1),(65536,32)]
      hasLoop (G.Block ops _) = any (inside . snd) ops
      inside G.Loop {} = True
      inside (G.Choose _ a b) = hasLoop a || hasLoop b
      inside _ = False
  forM_ (zip [1::Int ..] cases) $ \(j,(t,xs)) -> do
    let (g,_) = P.prepare (compile True t)
    unless (hasLoop g) (fail ("missing loop " ++ show j))
    forM_ modes $ \mode -> forM_ configs $ \(c,w) -> do
      term <- B.build mode c w g
      saved <- either fail pure (parseTerm (printTerm "repeat" term))
      let (_,flat) = P.prepare (compile True saved)
          run = evalWith True saved
      forM_ xs $ \(s,i) -> do
        let x = P.boundary s i
            want = B.expected c w g x
            y = run x
            z = B.raw flat x
        unless (want == y && want == z && fstV want == evalWith True t x)
          (fail (show (mode,j,c,x,want,y,z)))
      when (c == 8) $ do
        let x = P.boundary (N 2) (N 1)
        unless (eval saved x == B.expected c w g x) (fail ("defining term " ++ show j))
  hPutStrLn stderr (show (sum (map (length . snd) cases) * length modes * length configs)
    ++ " serialized repeat comparisons passed")

jobs :: [(String,Term,Val,Val)]
jobs = [("grow" ++ show n,grow,N n,N 1) | n <- [0,1,8,32,128]] ++
  [("tree" ++ show n,grow,listV (replicate n (N 1)),N 1) | n <- [4,16,32]] ++
  [("idle",loop (go Id),N 32,N 1)
  ,("stop",loop (stop suc),N 128,N 1)
  ,("early",early,N 128,N 3)
  ,("branch",branch,N 128,N 3)
  ,("last",early,N 3,N 3)
  ,("through",Pair grow (Pair stateT inputT),N 8,N 3)
  ,("nested",nested,N 2,pairV (N 3) (N 1))
  ,("drop",loop (go Snd),N 8,listV (replicate 8 (N 1)))
  ,("wideStop",early,N (bit 128),zeroV)
  ,("wideBack",early,N (bit 128),N 2)
  ,("threshold",early,N (bit 63),N 1)
  ,("nestedFuel",grow,listV (replicate 12 (pairV (N 1) (N 3))),zeroV)
  ,("wideHeads",grow,listV (replicate 4 (N (bit 64))),zeroV)
  ,("mixed",early,pairV (N 2) (N (bit 64)),N 2)]

pressure :: String -> Term -> Val -> Val -> IO ()
pressure name t s i = when (name `elem` ["grow32","tree32","nestedFuel","nested",
      "wideStop","wideBack","threshold","mixed","reverse","sum","gcd","fib"]) $ do
  let (g,_) = P.prepare (compile True t)
      x = P.boundary s i
      step = A.predict g x
  forM_ [0,32] $ \w -> do
    let f = S.forecast (S.SumWindow 65536 w) g x
    forM_ modes $ \mode -> do
      term <- B.build mode 65536 w g
      cost <- P.check (P.prepare (compile True term)) x (B.expected 65536 w g x)
      putStrLn (intercalate "," ([name,show mode] ++ map show
        [w,A.instructions step,A.bank step,S.attempts f,S.checks f,S.live f,A.instructions cost]))

sources :: IO [(String,Term,Val,Val)]
sources = forM [("reverse","test/cases/ok_local_rev.surface",listV (map N [1..8])),
                  ("gcd","examples/gcd.surface",pairV (N 34) (N 21)),
                  ("sum","examples/sumlist.surface",listV (map N [1..6])),
                  ("fib","test/cases/ok_fib.surface",N 5)] $ \(name,file,x) -> do
    t <- loadStep file
    pure (name,t,N 1,x)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  source <- sources
  let report f = forM_ (jobs ++ source) $ \(n,t,s,i) -> f n t s i
  case args of
    [] -> do
      controls modes
      putStrLn "program,mode,step_tape,dag,bytes,predictor_tape,dispatch,fresh_bound,bank,actual_fresh,gc_4096"
      report (B.trial modes False)
    ["timing"] -> do
      putStrLn "program,mode,generate_print_ns,parse_prepare_ns,interpreter_ns,interpreter_bytes,arena_ns,arena_bytes,adapter_ns,adapter_bytes"
      report (B.trial modes True)
    ["space"] -> do
      putStrLn "program,mode,input_cells,every_allocation_high_water"
      report (C.space modes)
    ["pressure"] -> do
      putStrLn "program,mode,allowance,step_dispatch,step_bank,attempts,checks,live_bound,predictor_dispatch"
      report pressure
    _ -> fail "expected no argument, timing, pressure or space"

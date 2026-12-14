module SumWindowStudy where

import ArenaPrediction
import qualified Backend.Arena.Machine as M
import qualified CollectionBound as C
import Control.Monad (forM_,unless,when)
import Core.Eval (eval)
import Core.Library (compile)
import Core.Term (Term)
import Core.Text (parseTerm,printTerm)
import Core.Value
import Data.List (intercalate,nub)
import qualified Main as Bench
import qualified PredictionStudy as P
import SessionChecks (accept)
import SurvivorPrediction
import SurvivorStudy (Observed(..),benchmarks,probe,stressWith)
import qualified SumWindowRule as Core
import System.Environment (getArgs)
import System.IO
import WindowStudy (growthWith)

-- Check the defining terms without intrinsic substitution on small
-- inputs, including compressed zero runs and exhausted credit.
coreChecks :: IO ()
coreChecks = do
  saved <- either fail pure (parseTerm ruleText)
  let run = eval saved
      (_,flat) = P.prepare (compile True saved)
      arena x = fst (P.raw flat 512 4 x)
  forM_ [0,1,5,8] $ \c -> forM_ [0,2,5] $ \w ->
    forM_ [0,1,2,3] $ \a -> forM_ [[],[0,0],[1,0,2]] $ \rs -> do
      let st = Core.State 2 2 3 4 1
          x = Core.encode c w 1 a rs st
          y = run x
      unless (Core.decode y == Core.step c w 1 a rs st && arena x == Right y)
        (fail (show (c,w,a,rs)))
  let huge = 2^(128::Int)
      empty = Core.State 0 0 0 0 0
      actual = Core.step (huge+9) 32 2 3 [huge,0,0] empty
      wide = arena (Core.encode (huge+9) 32 2 3 [huge,0,0] empty)
  unless (actual == Core.State (huge+4) 4 (huge+4) 3 1 && fmap Core.decode wide == Right actual)
    (fail (show (actual,wide)))

ruleText :: String
ruleText = printTerm "window" Core.rule

trial :: Maybe (String,String) -> Term -> Val -> Val -> IO ()
trial label t s i = do
  let (g,flat) = P.prepare (compile True t)
      slots = fromIntegral (M.slots (M.layout (M.prepare g)))
      depth = fromIntegral (M.fuelSlots flat)
      x = P.boundary s i
      env = envelope g x
      e = dispatch env
      full = forecast Sum g x
      tight = required env (forecast Trace g x)
      capacities = case label of
        Nothing -> nub [tight,tight+1,required env full,tight+32]
        Just _ -> [512,1024,2048,4096,8192,16384,65536]
      budget c f = C.predict c (initial env) (attempts f) (live f) slots depth
      fits c f = required env f <= c
      checkSession c = do
        h <- P.session flat (env {cells=c}) s
        _ <- accept h (showVal i) (showVal (sndV (answer e)))
        pure ()
  Observed peak _ _ <- probe M.EveryAllocation flat env (P.int tight) x
  when (label == Nothing || fresh e <= 500) $ do
    let c = tight+32
    forM_ [0,8,32] $ \w -> do
      let native = forecast (SumWindow c w) g x
          portable = forecast (CoreSumWindow c w) g x
      unless (native == portable) (fail (show (x,c,w,native,portable)))
  forM_ capacities $ \c -> do
    checkSession c
    obs@(Observed _ count units) <- probe M.OnFull flat env (P.int c) x
    let slacks | c == 512 || c == 65536 || label == Nothing = [0,8,16,32,64,128]
               | otherwise = [32]
    forM_ slacks $ \slack -> do
      let f = forecast (SumWindow c slack) g x
          b = budget c f
      unless (result f == answer e && attempts f == fresh e && walks f == 0 &&
              peak <= live f && live f <= live full + slack &&
              checks f <= checks full && (not (fits c full) || fits c f) &&
              (slack /= 0 || (live f == live full && checks f == checks full)) &&
              count <= C.passes b && units <= C.total b)
        (fail (show (label,x,c,slack,full,f,peak,obs,b)))
      forM_ label $ \(name,model) -> do
        let traced = forecast (Window c slack) g x
            tb = budget c traced
        unless (fits c traced && peak <= live traced && count <= C.passes tb && units <= C.total tb)
          (fail (show (name,model,c,slack,traced,tb,obs)))
        putStrLn (intercalate "," ([name,model] ++ map show
          [c,slack,cells env,checks f,live f,peak,required env f,C.passes b,count,C.total b,units,
           required env traced,C.passes tb,C.total tb]))
  when (tight > 0) $ do
    let c = tight-1
    forM_ [16,32] $ \slack -> do
      let f = forecast (SumWindow c slack) g x
      when (fits c f) $ do
        checkSession c
        Observed _ count units <- probe M.OnFull flat env (P.int c) x
        unless (peak <= live f && count <= C.passes (budget c f) && units <= C.total (budget c f))
          (fail (show (c,f)))

timing :: String -> String -> Term -> Val -> IO ()
timing name model t i = do
  let (g,_) = P.prepare (compile True t)
      x = P.boundary zeroV i
      measure policy = Bench.bench x (live . forecast policy g)
  rows <- mapM measure [Sum,Window 512 16,SumWindow 512 16,Window 65536 32,
                        SumWindow 65536 16,SumWindow 65536 32,SumWindow 65536 128]
  putStrLn (intercalate "," ([name,model] ++ concat rows))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  case args of
    ["core"] -> putStr ruleText
    ["timing"] -> do
      putStrLn "program,model,sum_ns,sum_bytes,trace512_16_ns,trace512_16_bytes,sum512_16_ns,sum512_16_bytes,trace65536_32_ns,trace65536_32_bytes,sum65536_16_ns,sum65536_16_bytes,sum65536_32_ns,sum65536_32_bytes,sum65536_128_ns,sum65536_128_bytes"
      benchmarks timing
    [] -> do
      coreChecks
      growthWith SumWindow
      growthWith CoreSumWindow
      stressWith (trial Nothing)
      putStrLn "program,model,capacity,slack,cumulative,checks,survivors,observed_peak,cell_bound,passes,actual_passes,work,actual_work,trace_cells,trace_passes,trace_work"
      benchmarks (\name model term -> trial (Just (name,model)) term zeroV)
    _ -> fail "expected no argument, core or timing"

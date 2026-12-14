module WindowStudy where

import ArenaPrediction
import qualified Backend.Arena.Machine as M
import qualified CollectionBound as C
import Control.Monad (forM_,unless,when)
import Core.Library (compile)
import Core.Term (Term(..),one,go,(>>>))
import Core.Value
import Data.List (intercalate,nub)
import Numeric.Natural (Natural)
import qualified Main as Bench
import qualified PredictionStudy as P
import SessionChecks (accept,inputT)
import SurvivorPrediction
import SurvivorStudy (Observed(..),benchmarks,probe,stressWith)
import System.Environment (getArgs)
import System.IO

-- Each admission here tests the same capacity used to set the allowance.
-- A bound can be conservative at a different capacity, so recompute it.
trial :: Maybe (String,String) -> Term -> Val -> Val -> IO ()
trial label t s i = do
  let (g,flat) = P.prepare (compile True t)
      slots = fromIntegral (M.slots (M.layout (M.prepare g)))
      depth = fromIntegral (M.fuelSlots flat)
      x = P.boundary s i
      env = envelope g x
      e = dispatch env
      exact = forecast Trace g x
      tight = required env exact
      widths = case label of
        Nothing -> nub [tight,tight+1,tight+32]
        Just _ -> [512,65536]
      budget c f = C.predict c (initial env) (attempts f) (live f) slots depth
      verify f = result f == answer e && attempts f == fresh e
      checkSession c = do
        h <- P.session flat (env {cells=c}) s
        _ <- accept h (showVal i) (showVal (sndV (answer e)))
        pure ()
  unless (verify exact) (fail (show (label,exact,e)))
  Observed peak _ _ <- probe M.EveryAllocation flat env (P.int tight) x
  forM_ widths $ \c -> do
    unless (tight <= c) (fail "baseline did not fit")
    checkSession c
    obs@(Observed _ count units) <- probe M.OnFull flat env (P.int c) x
    forM_ (nub [0,8,16,32,c]) $ \slack -> do
      let f = if slack == 0 then exact else forecast (Window c slack) g x
          b = budget c f
      unless (verify f && required env f <= c && peak <= live f &&
              live f <= live exact + slack &&
              checks f <= checks exact && walks f <= checks f &&
              count <= C.passes b && units <= C.total b)
        (fail (show (label,x,c,slack,exact,f,peak,obs,b)))
      forM_ label $ \(name,model) -> putStrLn (intercalate "," ([name,model] ++ map show
        [c,slack,cells env,checks f,walks f,live f,peak,C.passes b,count,C.total b,units]))
  -- If skipping changes an admission decision, force the newly accepted
  -- capacity through both the host and a dispatch work check.
  when (tight > 0) $ do
    let c = tight-1
        f = forecast (Window c 32) g x
        b = budget c f
    when (required env f <= c) $ do
      checkSession c
      Observed _ n work <- probe M.OnFull flat env (P.int c) x
      unless (peak <= live f && n <= C.passes b && work <= C.total b)
        (fail (show (x,c,exact,f,b)))

-- A growing result cannot discard its earlier pairs. At n cells the
-- final pair must fail, even if the allowance ends at that very site.
growth :: IO ()
growth = growthWith Window

growthWith :: (Natural -> Natural -> Policy) -> IO ()
growthWith policy = do
  let term = Pair one (inputT >>> Repeat (go (Pair one Id)))
      (g,flat) = P.prepare (compile True term)
  forM_ [7,8,9,15,16,17,31,32,33,511,512,513] $ \n -> do
    let x = P.boundary zeroV (pairV (N n) zeroV)
        env = envelope g x
    forM_ [n,n+1] $ \c -> do
      let (r,_) = P.raw flat (P.int c) (P.int (wordsNeeded env)) x
          expected = if c == n then Left M.Exhausted else Right (answer (dispatch env))
      unless (r == expected) (fail (show (n,c,r)))
      forM_ [0,8,16,32,c] $ \slack -> do
        let f = forecast (policy c slack) g x
        unless ((required env f <= c) == (c > n) && live f == n)
          (fail (show (n,c,slack,f)))

timing :: String -> String -> Term -> Val -> IO ()
timing name model t i = do
  let (g,_) = P.prepare (compile True t)
      x = P.boundary zeroV i
      measure policy = Bench.bench x (live . forecast policy g)
  fields <- mapM measure [Sum,Trace,Window 512 8,Window 512 16,Window 512 32,Window 65536 32]
  putStrLn (intercalate "," ([name,model] ++ concat fields))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  case args of
    ["timing"] -> do
      putStrLn "program,model,sum_ns,sum_bytes,trace_ns,trace_bytes,small8_ns,small8_bytes,small16_ns,small16_bytes,small32_ns,small32_bytes,large32_ns,large32_bytes"
      benchmarks timing
    [] -> do
      growth
      stressWith (trial Nothing)
      putStrLn "program,model,capacity,slack,cumulative,root_checks,walks,survivors,observed_peak,passes,actual_passes,work,actual_work"
      benchmarks (\name model term -> trial (Just (name,model)) term zeroV)
    _ -> fail "expected no argument or timing"

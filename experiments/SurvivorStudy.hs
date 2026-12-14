module SurvivorStudy where

import ArenaPrediction
import SurvivorPrediction
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Session as S
import qualified CollectionBound as C
import BoundaryChecks (sourceFor)
import Control.Monad (forM_,unless,when)
import Control.Monad.ST (stToIO)
import Core.Cost (Model(..),modelName)
import Core.Library
import Core.Report (Schema(..),predictionTerm,predictorFor)
import Core.Term
import Core.Value
import Data.Bits (bit)
import Data.IORef
import Data.List (intercalate)
import GHC.IO (ioToST)
import qualified Main as Bench
import Numeric.Natural
import PauseStudy (checked,charge)
import qualified PredictionStudy as P
import SessionChecks (accept,inputT,stateT)
import System.Environment
import System.IO

data Observed = Observed !Natural !Natural !Natural deriving Show

-- Isolate the dispatcher for per-collection probes. Sessions below also
-- run the real pinning, staging, retry and output paths.
probe :: M.Mode -> M.Flat -> Envelope -> Int -> Val -> IO Observed
probe mode flat env c x = do
  let w = P.int (wordsNeeded env)
  base <- checked (B.vm (M.startBoundary mode c w flat))
  a <- stToIO (M.limitSweeps base)
  source <- sourceFor (showVal x)
  (v,_,_) <- checked (B.parse a (B.Limits c w 65536 4096 65536) source)
  -- With nonzero state both inner pairs are ordinary. With zero
  -- state the default (0,0) pins are already correct.
  unless (isZero (fstV (sndV x))) $ do
    old <- checked (B.vm (M.right a v >>= M.left a))
    count <- checked (B.vm (M.left a v >>= M.left a))
    stToIO (M.pinState a (old,count))
  ref <- newIORef (Observed 0 0 0)
  let record p = ioToST $ modifyIORef' ref $ \(Observed peak n work) ->
        Observed (max peak (fromIntegral (M.liveCells p))) (n+1) (work+charge p)
  stToIO (M.beginStep a)
  (_,stats,_) <- checked (B.vm (M.dispatchWithin (Just (P.int (instructions (dispatch env))))
                  flat (M.instrument (pure 0) record a) v))
  let allocated = fromIntegral (M.pairCells stats + M.limbCells stats)
  obs@(Observed _ n _) <- readIORef ref
  unless (allocated <= fresh (dispatch env) &&
          (mode /= M.EveryAllocation || n == allocated)) (fail (show (stats,obs)))
  pure obs

trial :: Bool -> String -> String -> Term -> Val -> Val -> IO ()
trial timing name model t s i = do
  let (g,flat) = P.prepare (compile True t)
      layout = M.layout (M.prepare g)
      x = P.boundary s i
      env = envelope g x
      e = dispatch env
      simple = forecast Sum g x
      shared = forecast Union g x
      traced = forecast Trace g x
      cap = required env shared
      verify fc = result fc == answer e && attempts fc == fresh e
      budget c = C.predict c (initial env) (fresh e) (live shared)
                   (fromIntegral (M.slots layout)) (fromIntegral (M.fuelSlots flat))
      runSession c = do
        h <- P.session flat (env {cells=c}) s
        info <- accept h (showVal i) (showVal (sndV (answer e)))
        let passes = fromIntegral (M.collections (B.arenaStats (S.report info)))
        unless (passes <= C.passes (budget c)+4) (fail (show (name,c,info)))
      row values = putStrLn (intercalate "," ([name,model] ++ map show values))
  unless (verify simple && verify shared && verify traced &&
          live shared == live traced && live shared <= live simple)
    (fail (show (name,model,e,simple,shared)))
  if timing then do
    baseline <- Bench.bench x (fresh . predict g)
    tree <- Bench.bench x (live . forecast Sum g)
    trace <- Bench.bench x (live . forecast Trace g)
    union <- Bench.bench x (live . forecast Union g)
    putStrLn (intercalate "," ([name,model] ++ baseline ++ tree ++ trace ++ union))
  else do
    runSession cap
    seed <- sourceFor (showVal s)
    let limits = B.Limits (P.int cap) (P.int (wordsNeeded env)) 65536 4096
                   (P.int (outputBytes env))
    forced <- S.initialize S.Deferred M.EveryAllocation limits
                (P.int (instructions e)) flat (Just seed) >>= either (fail . show) pure
    _ <- accept forced (showVal i) (showVal (sndV (answer e)))
    Observed peak _ _ <- probe M.EveryAllocation flat env (P.int cap) x
    unless (peak <= live shared) (fail (show (name,peak,shared)))
    let run c = do
          let b = budget c
          obs@(Observed high n w) <- probe M.OnFull flat env (P.int c) x
          unless (high <= live shared && n <= C.passes b && w <= C.total b)
            (fail (show (name,model,c,b,obs)))
          pure [C.passes b,n,C.total b,w]
    _ <- run cap
    when (model /= "check") $ do
      unless (cap <= 512) (fail ("uncertified at 512: " ++ name))
      small <- run 512
      large <- run 65536
      row ([cells env,live simple,required env simple,live shared,cap,peak] ++ small ++ large)

stress :: IO ()
stress = stressWith (trial False "stress" "check")

stressWith :: (Term -> Val -> Val -> IO ()) -> IO ()
stressWith check = do
  let nums = map N ([0,1,5] ++ [k | b <- [63,64,128,192],
                                   k <- [bit b-1,bit b,bit b+1]])
      mixed = nums ++ [listV [N 1,N 2], pairV (N 7) (N (bit 80))]
      seeds = [zeroV, listV [N 1,N 2,N 3],pairV (N (bit 130)) (N 4)]
      cases = [(Pair stateT (inputT >>> primTerm op),pairV a b)
              | op <- allPrims, a <- mixed, b <- mixed,
                op /= PAdd || asNat a /= Nothing || spineLen b <= 10]
      body = cond Id (stop one) (go Zero)
      loops = [(Pair stateT (inputT >>> Repeat loop),pairV n (N 1))
              | n <- mixed, loop <- [body,Pair Id (Pair Id Id >>> Repeat body)]]
      -- Exercise hostSplit and memoized counts after a long series of
      -- short-lived allocations. A wide result may need a staging retry.
      churn = Pair (natT 32) Zero >>> Repeat (go (Pair one Id >>> mulT))
      stagingCases = [(t,n) | n <- nums,
        t <- [Pair churn inputT, Pair (Pair inputT inputT) churn,
              Pair (Pair stateT inputT) (Pair churn inputT)]]
      jobs = cases ++ loops ++ stagingCases
  forM_ seeds $ \s -> forM_ jobs $ \(t,i) -> check t s i
  hPutStrLn stderr (show (length jobs * length seeds) ++ " survivor stress checks passed")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  timing <- (== ["timing"]) <$> getArgs
  unless timing stress
  putStrLn $ if timing then "program,model,base_ns,base_bytes,sum_ns,sum_bytes,trace_ns,trace_bytes,union_ns,union_bytes"
    else "program,model,cumulative,sum_live,sum_cells,union_live,union_cells,observed_live,passes512,gc512,work512,actual512,passes65536,gc65536,work65536,actual65536"
  benchmarks (\name m t i -> trial timing name m t zeroV i)

benchmarks :: (String -> String -> Term -> Val -> IO ()) -> IO ()
benchmarks report = do
  report "pulse" "step" (Pair Zero (inputT >>> Repeat (go (Pair one Id >>> mulT))))
    (pairV (N 100000) zeroV)
  forM_ (drop 2 Bench.cases) $ \(name,source,input,_) -> do
    t <- source
    let size = case name of
          "reverse" -> 64
          "sum" -> 32
          "gcd" -> 8
          _ -> 7
    report name "step" t (input size)
    forM_ [Reference,Digits] $ \m ->
      report name (modelName m) (predictionTerm (predictorFor m Standard t)) (input size)

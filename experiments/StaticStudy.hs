module StaticStudy where

import Arena
import Boundary (Limits(..),vm,parse)
import BoundaryChecks (sourceFor)
import CollectionBound
import Control.Monad (forM_,unless)
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Except
import Core.Cost
import Core.Library
import Core.Report hiding (layout)
import Core.Term
import Core.Value
import Data.IORef
import Data.List (intercalate)
import GHC.IO (ioToST)
import qualified GraphIR as G
import qualified Main as B
import Numeric.Natural
import PauseStudy (checked,charge,pulse)
import StaticGC
import System.IO

data Trial = Trial !Natural !Natural !Natural !Natural !Natural !Bounds !Estimate !(Either Failure ())
  deriving Show

trial :: Mode -> Int -> Int -> G.Graph -> Val -> IO Trial
trial = trialWith estimate

type Analysis = Natural -> Natural -> Natural -> Natural -> G.Graph -> Estimate

trialWith :: Analysis -> Mode -> Int -> Int -> G.Graph -> Val -> IO Trial
trialWith analyze mode n limit graph x = do
  let plan = prepare graph
      flat = flatten plan
      c = fromIntegral n
  base <- checked (vm (startBoundary mode n 4 flat))
  arena <- stToIO (limitSweeps base)
  src <- sourceFor (showVal x)
  (v,_,_) <- checked (parse arena (Limits n 4 4096 1024 4096) src)
  u <- fromIntegral <$> stToIO (occupancy arena)
  let est = analyze c 4 u (fromIntegral limit) graph
      b = predict c u (attempts est) (survivors est)
            (fromIntegral (slots (layout plan))) (fromIntegral (fuelSlots flat))
  total b `seq` pure ()
  peak <- newIORef 0
  amount <- newIORef 0
  let record p = ioToST $ do
        modifyIORef' peak (max (fromIntegral (liveCells p)))
        modifyIORef' amount (+charge p)
      a = instrument (pure 0) record arena
  stToIO (beginStep a)
  result <- runExceptT (vm (dispatchWithin (Just limit) flat a v))
  st <- stToIO (counters a)
  live <- readIORef peak
  units <- readIORef amount
  let g = fromIntegral (collections st)
      alloc = fromIntegral (pairCells st+limbCells st)
      row = Trial u alloc live g units b est (() <$ result)
  unless (alloc <= attempts est && live <= survivors est &&
          (if mode == EveryAllocation then g <= attempts est
           else g <= passes b && units <= total b))
    (fail (show (n,limit,x,row)))
  pure row

graphFor :: Term -> G.Graph
graphFor = G.lower G.Branch . compile True

tests :: IO ()
tests = checkPrefixes (const estimate) []

checkPrefixes :: (Val -> Analysis) -> [Term] -> IO ()
checkPrefixes choose extra = do
  let big = 2^(96::Int)
      xs = [N 0,N 17,N (2^(254::Int)),pairV (N 47) (N 0),pairV (N big) (N 3),
            pairV (N 3) (N big),pairV (listV [N 1,N 2]) (N 16)]
      ts = extra ++ map primTerm allPrims ++ [pulse,Repeat (go (Pair one Id)),
           Repeat (go Snd),Repeat (go (cond Fst (Pair one Id) Snd)),
           Repeat (go (Pair one Id >>> Repeat (go (Pair one Id >>> mulT)))),
           Pair Id Id >>> mulT, Pair Id Id >>> divmodT, Pair Zero Id, Snd, Pair Id one >>> addT, Pair one Id >>> addT,
           Pair (Pair Id Id >>> mulT) Id >>> addT, Pair (Pair Zero one) Id >>> addT]
      limits = [0..12] ++ [19,37,128]
  forM_ ts $ \t -> forM_ xs $ \x -> forM_ [8,32] $ \n -> forM_ limits $ \k -> do
    let graph = graphFor t
    Trial _ a _ g _ _ _ r <- trialWith (choose x) EveryAllocation n k graph x
    Trial _ a' _ _ _ _ _ r' <- trialWith (choose x) OnFull n k graph x
    unless (a == a' && r == r' && g >= a && g <= a+1) (fail (show (t,x,n,k,r,r')))
  hPutStrLn stderr (show (length ts*length xs*2*length limits) ++ " paired prefix checks passed")

report :: String -> String -> Int -> Term -> Val -> IO ()
report name model limit t x = do
  let graph = graphFor t
  Trial u a _ g units b est r <- trial OnFull 512 limit graph x
  Trial _ a' l k _ _ _ r' <- trial EveryAllocation 512 limit graph x
  let raw = withoutShapes 512 4 u (fromIntegral limit) graph
  unless (a <= attempts raw && a == a' && k == a && r == Right () && r' == r) (fail (show (name,r,r')))
  putStrLn (intercalate "," ([name,model,show limit] ++ map show
    [u,rate256 est,burst256 est,fromIntegral limit*512,attempts raw,attempts est,a,survivors est,l,
     passes b,g,total b,units]))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  tests
  putStrLn "program,model,limit,occupied,rate256,burst256,coarse_attempts,unrefined_attempts,attempt_bound,attempts,live_bound,peak_live,pass_bound,passes,work_bound,work"
  report "pulse" "core" 10000 pulse (pairV (N 1024) zeroV)
  report "grow" "core" 10000 (Repeat (go (Pair one Id))) (pairV (N 400) zeroV)
  forM_ (drop 2 B.cases) $ \(name,source,input,_) -> do
    t <- source
    let size = case name of
          "reverse" -> 64
          "sum" -> 32
          "gcd" -> 8
          _ -> 7
    forM_ [Reference,Digits] $ \m ->
      report name (modelName m) 2000000 (predictionTerm (predictorFor m Standard t))
        (B.boundary (input size))

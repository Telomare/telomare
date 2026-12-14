module PauseStudy where

import Arena
import MachineChecks (build)
import Boundary (Heap,vm)
import qualified Boundary as H
import BoundaryChecks (sourceFor)
import qualified Main as B
import Core.Report (predictorFor,predictionTerm,Schema(Standard))
import Core.Cost (Model(..),modelName)
import System.Environment (getArgs)
import CollectionBound
import Control.Monad (foldM,forM_,replicateM_,unless)
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Except
import Core.Eval
import Core.Library
import Core.Term
import Core.Value
import Data.IORef
import Data.List (intercalate,sort)
import GHC.Clock (getMonotonicTimeNSec)
import GHC.IO (ioToST)
import Numeric.Natural
import System.IO

type Events = IORef [Pause]

checked :: Show e => ExceptT e IO a -> IO a
checked = (>>= either (fail . show) pure) . runExceptT

-- One ordinary (1,state) pair per iteration. Its product is zero for
-- the initial state zero, so the next iteration carries no heap reference.
pulse :: Term
pulse = Repeat (go (Pair one Id >>> mulT))

setup :: String -> Int -> Int -> Term -> IO (Heap,Flat,Layout,Events)
setup policy n live term = do
  let plan = build (compile True term)
      flat = flatten plan
  base <- checked (vm (startBoundary OnFull n 4 flat))
  a <- case policy of
    "Full" -> pure base
    "Deferred" -> stToIO (limitSweeps base)
    "Indexed" -> stToIO (indexCells base)
    _ -> fail policy
  root <- checked (vm (foldM (\v _ -> hostPair a 1 v) 0 [1..live]))
  stToIO (pinState a (root,fromIntegral live))
  retained <- stToIO (reclaim a [])
  unless (retained == live) (fail "retained set mismatch")
  events <- newIORef []
  let record p = ioToST (modifyIORef' events (p:))
      monitored = instrument (ioToST getMonotonicTimeNSec) record a
  pure (monitored,flat,layout plan,events)

-- One unit per invocation, root check, bitmap byte, popped cell, two
-- possible child checks per cell, swept slot and cleared mark.
charge :: Pause -> Natural
charge p = fromIntegral (1 + rootTests p + mapBytes p + 3*liveCells p
                        + sweepSlots p * if boundaryGC p then 2 else 1)

report :: String -> String -> Int -> Int -> Int -> Bounds -> [Pause] -> IO ()
report kind policy n live attempts b samples = do
  let count = length samples
      times = sort (map elapsedNS samples)
      percentile p = if count == 0 then 0 else times !! ((count*p+99) `div` 100-1)
      peak = maximum (0:map charge samples)
      work = sum (map charge samples)
  unless (fromIntegral count <= passes b && peak <= perPass b && work <= total b)
    (fail (show (kind,n,live,b,count,peak,work)))
  putStrLn (intercalate "," ([kind,policy] ++ map show [n,live,attempts,count] ++
    map show [passes b,peak,perPass b,work,total b] ++ map show [percentile 50,percentile 99,maximum (0:times)]))

boundary :: String -> Int -> Int -> IO ()
boundary policy n live = do
  (a,_,_,events) <- setup policy n live Id
  let once = stToIO (reclaim a []) >>= \k -> unless (k == live) (fail "boundary lost state")
  replicateM_ 4 once
  writeIORef events []
  replicateM_ 201 once
  ps <- readIORef events
  unless (length ps == 201 && all (\p -> boundaryGC p && liveCells p == live) ps)
    (fail "unexpected boundary sample")
  let bound = fromIntegral (6+5*n)
  report "boundary" policy n live 0 (Bounds 201 bound (201*bound)) ps

pressure :: Int -> Int -> Int -> IO ()
pressure n live attempts = do
  (a,flat,info,events) <- setup "Deferred" n live pulse
  x <- checked (vm (hostPair a (fromIntegral attempts) 0))
  u <- stToIO (occupancy a)
  let args = map fromIntegral [n,u,attempts,live,slots info,fuelSlots flat]
      b = decode (evalWith True rule (foldr1 pairV (map N args)))
  stToIO (beginStep a)
  (v,s,_) <- checked (vm (dispatchWithin Nothing flat a x))
  ps <- readIORef events
  unless (v == 0 && pairCells s == attempts && limbCells s == 0 &&
          all (\p -> not (boundaryGC p) && liveCells p == live && sweepSlots p == n) ps &&
          fromIntegral (length ps) == passes b)
    (fail (show (n,live,attempts,u,v,s,b,take 1 ps)))
  report "dispatch" "Deferred" n live attempts b ps

-- Fully pinned heap: the failed allocation still causes collection.
failure :: IO ()
failure = do
  (a,flat,info,events) <- setup "Deferred" 32 32 (Pair one Zero)
  result <- runExceptT (vm (dispatchWithin Nothing flat a 0))
  ps <- readIORef events
  unless (result == Left Exhausted && length ps == 1 && all ((==32) . liveCells) ps)
    (fail (show result))
  report "exhausted" "Deferred" 32 32 1 (predict 32 32 1 32 (fromIntegral (slots info)) 0) ps

rules :: IO ()
rules = do
  let f = evalWith True rule
      cases = [(c,u,a,l) | c <- [0,1,2,7,16,64],u <- [0,c `div` 2,c,c+1],
               a <- [0,1,2,7,15,16,17,33,128,2^(96::Int)],l <- [0,1,c `div` 2,c,c+1]]
  forM_ cases $ \(c,u,a,l) -> do
    let b = predict c u a l 17 3
    unless (decode (f (encode c u a l 17 3)) == b) (fail (show (c,u,a,l,b)))
  hPutStrLn stderr (show (length cases) ++ " core rule comparisons passed")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  rules
  args <- getArgs
  case args of
    ["profile"] -> profiles
    [] -> pauses
    _ -> fail "expected optional profile argument"

pauses :: IO ()
pauses = do
  putStrLn "phase,policy,capacity,pinned,attempts,samples,pass_bound,max_work,per_pass_bound,total_work,total_bound,p50_ns,p99_ns,max_ns"
  failure
  forM_ [0,64,1024,8192,32768,65535] $ \k ->
    forM_ ["Full","Deferred","Indexed"] $ \p -> boundary p 65536 k
  forM_ [0,128,224,240,248,252,254,255] $ \k -> pressure 256 k 1024
  forM_ [1,2,3,4,5,6,7,8,9] (pressure 16 12)
  forM_ [4096,16384,65536] $ \n -> pressure n (n-1) 201

-- Profile an identical dispatch under two schedules. The first supplies
-- hindsight inputs, the second is the independent test of the formula.
profile :: Mode -> Flat -> Val -> Val -> IO (Natural,Natural,Natural,Natural,Natural)
profile mode flat x expected = do
  base <- checked (vm (startBoundary mode 512 4 flat))
  arena <- stToIO (limitSweeps base)
  peak <- newIORef 0
  count <- newIORef 0
  workRef <- newIORef 0
  let record p = ioToST $ do
        modifyIORef' peak (max (fromIntegral (liveCells p)))
        modifyIORef' count (+1)
        modifyIORef' workRef (+charge p)
      a = instrument (pure 0) record arena
      limits = H.Limits 512 4 4096 1024 4096
  src <- sourceFor (showVal x)
  (v,_,_) <- checked (H.parse a limits src)
  u <- stToIO (occupancy a)
  stToIO (beginStep a)
  (out,s,_) <- checked (vm (dispatchWithin Nothing flat a v))
  buf <- newIORef []
  _ <- checked (H.writeValue a limits out (\c -> modifyIORef' buf (c:)))
  result <- reverse <$> readIORef buf
  unless (result == showVal expected) (fail (show (result,showVal expected)))
  (,,) <$> readIORef peak <*> readIORef count <*> readIORef workRef >>=
    \(l,g,w) -> pure (fromIntegral u,fromIntegral (pairCells s+limbCells s),l,g,w)

profiles :: IO ()
profiles = do
  putStrLn "program,model,size,occupied,attempts,peak_live,collections,pass_bound,full_live_bound,work,work_bound"
  forM_ (drop 2 B.cases) $ \(name,source,input,_) -> do
    t <- source
    let size = case name of
          "reverse" -> 64
          "sum" -> 32
          "gcd" -> 8
          _ -> 7
        x = B.boundary (input size)
    forM_ [Reference,Digits] $ \m -> do
      let term = predictionTerm (predictorFor m Standard t)
          plan = build (compile True term)
          flat = flatten plan
          expected = evalWith True term x
          f = fromIntegral (slots (layout plan))
          d = fromIntegral (fuelSlots flat)
      (u,a,l,k,_) <- profile EveryAllocation flat x expected
      (u',a',l',g,w) <- profile OnFull flat x expected
      let b = decode (evalWith True rule (encode 512 u a l f d))
          coarse = passes (predict 512 u a 512 f d)
      unless (k == a && u == u' && a == a' && l' <= l && g <= passes b && w <= total b)
        (fail (show (name,u,a,l,k,u',a',l',g,w,b)))
      putStrLn (intercalate "," ([name,modelName m] ++ map show
        [size,u,a,l,g,passes b,coarse,w,total b]))

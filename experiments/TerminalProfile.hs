-- Compare opening the two types of admission session with the source
-- already compiled to a step term. Re-read the input on every call so
-- pure planning cannot float out of the timed action.
module TerminalProfile where

import qualified Admission as A
import AdmissionStudy (large,limits,check)
import Control.Exception (evaluate)
import Control.Monad
import Core.Term (Term,termSize)
import Data.IORef
import Data.List (sort,intercalate)
import DirectStudy (cases)
import GHC.Clock
import GHC.Stats
import Numeric.Natural
import System.Mem (performGC)

sample :: IO Natural -> IO (Integer,Integer)
sample action = do
  performGC
  before <- allocated_bytes <$> getRTSStats
  start <- getMonotonicTimeNSec
  _ <- action >>= evaluate
  end <- getMonotonicTimeNSec
  performGC
  after <- allocated_bytes <$> getRTSStats
  pure (toInteger (end-start),toInteger (after-before))

profile :: String -> Term -> IO ()
profile label term = do
  _ <- evaluate (termSize term)
  ref <- newIORef term
  let old = do
        t <- readIORef ref
        Right e <- A.prepareHybrid (A.Limits limits 2000000 1024 16) large t
        pure (A.predictionBytes e)
      new = do
        t <- readIORef ref
        Right e <- A.prepareNative (A.Limits limits 2000000 1024 16) large t
        pure (A.predictionBytes e)
  a <- old >>= evaluate
  b <- new >>= evaluate
  check label (a >= b)
  rounds <- forM [1..5::Int] $ \i ->
    if odd i then (,) <$> sample old <*> sample new
    else flip (,) <$> sample new <*> sample old
  let median f = show (sort (map f rounds) !! 2)
  putStrLn (intercalate "," [label,show a,show b,median (fst . fst),median (fst . snd),
                             median (snd . fst),median (snd . snd)])

main :: IO ()
main = do
  putStrLn "program,hybridArrays,nativeArrays,hybridNS,nativeNS,hybridAllocated,nativeAllocated"
  cases (\label term _ -> profile label term)

-- Allocation control for the host formula alone. Force input and result
-- before measuring, and vary the operation and argument on each call.
module ArithmeticProfile (profile) where

import qualified Backend.Arena.Cost as C
import qualified OriginalCost as Old
import Control.Exception (evaluate)
import Control.Monad
import Core.Library
import Core.Value
import Data.Bits (bit)
import GHC.Stats
import Numeric.Natural
import System.Mem (performGC)

type Sample = (Prim,Val,Val)

original, candidate :: Sample -> Natural
original (p,x,y) = case Old.primitive p x y of Old.Charge a b c -> a+b+c
candidate (p,x,y) = case C.primitive p x y of C.Charge a b c -> a+b+c

{-# NOINLINE total #-}
total :: (Sample -> Natural) -> [Sample] -> Natural
total f = foldl' (\n s -> n+f s) 0

measure :: String -> String -> (Sample -> Natural) -> [Sample] -> IO Natural
measure label variant f samples = do
  let count = 120000
  performGC
  before <- allocated_bytes <$> getRTSStats
  result <- evaluate (total f (take count (cycle samples)))
  performGC
  after <- allocated_bytes <$> getRTSStats
  putStrLn (label ++ "," ++ variant ++ "," ++ show ((after-before) `div` fromIntegral count))
  pure result

profile :: IO ()
profile = do
  putStrLn "family,variant,bytesPerCall"
  forM_ [("small",N 5),("ordinary",pairV (N 2) (N 1)),("wide",N (bit 128))] $ \(label,l) -> do
    let samples = [(p,x,primVal p x) | p <- allPrims,n <- [0..5],let x = pairV l (N n)]
    _ <- evaluate (total original samples + total candidate samples)
    a <- measure label "original" original samples
    b <- measure label "shared" candidate samples
    unless (a == b) (fail "charge checksum mismatch")

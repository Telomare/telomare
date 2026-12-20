-- Compare entry proofs on identical IR, after parsing and elaboration.
module Assess (assess, bench) where

import Control.Exception (evaluate)
import Control.Monad (forM, forM_, replicateM, unless, when)
import Data.Either (isRight)
import Data.IORef
import qualified Data.IntSet as IS
import Data.List (sort)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import GHC.Stats
import System.CPUTime (getCPUTime)
import System.Mem (performGC)
import Text.Printf (printf)
import Surface.Compile (Loaded(..),fromSources)
import Surface.Elab (elaborate)
import Surface.IR
import Surface.Interp (interp)
import Surface.Parser (parseModule,parseTyped)
import Surface.Prelude (kernelSource)
import qualified Surface.Prove as Seed
import qualified AtomVariant
import qualified Completeness
import qualified Fixtures
import qualified ObligationChecks
import Certificate
import Search

type Case = (String,Maybe Bool,Program)

compareCases :: String -> [Case] -> IO ()
compareCases label cases = do
  outcomes <- forM cases $ \(name,expected,p) -> do
    let (fs,bounds) = Seed.prove p
        seed = null fs
        (af,ab) = AtomVariant.prove p
        atom = null af
        trial = propose p
        safe = all (\(_,_,x) -> isRight (interp p x)) Fixtures.inputs
    case trial of
      Nothing -> pure ()
      Just cert -> unless (check p cert) (fail ("replay failed " ++ name))
    when ((seed || atom || isJust trial) && (expected == Just False || not safe))
      (fail (show (label,name,seed,isJust trial)))
    when (seed && (not atom || bounds /= ab)) (fail ("atom regression " ++ name))
    when (seed /= isJust trial && (length cases < 50 || not seed))
      (putStrLn ("  difference " ++ name ++ " seed=" ++ show seed))
    pure (seed,isJust trial,expected,atom)
  let n a b = length [() | (s,t,_,_) <- outcomes, s == a, t == b]
  printf "%s n=%d both=%d seedOnly=%d trialOnly=%d neither=%d validMissed=%d atomVsTrial=%d\n"
    label (length cases) (n True True) (n True False) (n False True) (n False False)
    (length [() | (_,False,Just True,_) <- outcomes])
    (length [() | (_,t,_,a) <- outcomes, t /= a])

assess :: IO ()
assess = do
  pre <- either fail pure (parseModule "<prelude>" (kernelSource ++
    "not x = x == 0\nmap _ [] = []\nmap f (x:xs) = f x : map f xs\n"))
  let compile (label,expected,src) = do
        m <- either fail pure (parseModule "Probe" src)
        (p,_) <- either fail pure (elaborate pre (M.singleton "Probe" m) "Probe")
        pure (label,expected,p)
      suite label = (>>= compareCases label) . mapM compile
  suite "targeted" [(name,Just valid,src) | (name,valid,src) <- Completeness.cases]
  suite "obligations" [(src,Nothing,src) | src <- ObligationChecks.sources]
  -- Same independent oracles as experiments/Completeness.hs.
  forM_ [("affine",[0,1,2]),("larger",[3,7,19])] $ \(label,values) -> suite label
    [(src,Just valid,src)
    | base <- (values :: [Int]), delta <- values, a <- values, c <- values
    , (op,valid) <- [("==",base == a && delta == c),(">=",base >= a && delta >= c)]
    , let src = "f 0 = " ++ show base ++ "\nf (_ : xs) = f xs + " ++ show delta ++
                "\nstep (_, (s, i)) = (s, (f i :: (\\r -> r " ++ op ++ " " ++ show a ++
                " + " ++ show c ++ " * i)))"]
  suite "integer"
    [(src,Just valid,src)
    | a <- [1..6 :: Int], b <- [a..6], c <- [0..16]
    , let valid = not (or [a*x+b*y == c | x <- [0..c], y <- [0..c]])
          src = "step ((a,b), (s, i)) = (s, (" ++ show a ++ " * a + " ++ show b ++
                " * b :: (\\r -> not (r == " ++ show c ++ "))))"]
  suite "refinement"
    [(src,Just True,src)
    | op <- ["+","-","*","%","/"], v <- ["s","i"], test <- ["Nat (","(\\x -> x == 0) ("]
    , let p = test ++ "i " ++ op ++ " s)"
          a = "(i :: (\\y -> " ++ p ++ "))"
          src = "step (_, (s, i)) = (s, if " ++ p ++ " then (if " ++ v ++
                " then " ++ a ++ " else " ++ a ++ ") else 0)"]
  shapes <- forM Fixtures.cases $ \(name,outcome,g,defs) -> do
    m <- either fail pure (parseTyped "Check.surface" (Fixtures.example name g defs))
    (l,_) <- either fail pure (fromSources (M.singleton "Check" m) "Check")
    (p,_) <- either fail pure (elaborate (ldPrelude l) (ldModules l) (ldMain l))
    pure (name,case outcome of
      Fixtures.Unsafe -> Just False
      Fixtures.Unproved -> Nothing
      _ -> Just True,p)
  compareCases "folded" shapes

-- As in experiments/ProverPerformance.hs, keep immutable IR warm and
-- reread it behind an IORef for every iteration to prevent result sharing.
{-# NOINLINE once #-}
once :: (a -> Int) -> IORef [a] -> IO Int
once work ref = readIORef ref >>= evaluate . sum . map work

time :: String -> (a -> Int) -> [a] -> IO ()
time label work inputs = do
  ref <- newIORef inputs
  expected <- once work ref
  let batch :: Int -> IO (Double,Double)
      batch n = do
        performGC
        a <- allocated_bytes <$> getRTSStats
        t <- getCPUTime
        results <- replicateM n (once work ref)
        u <- getCPUTime
        performGC
        b <- allocated_bytes <$> getRTSStats
        unless (all (==expected) results) (fail "unstable result")
        pure (fromIntegral (u-t) / 1e9,fromIntegral (b-a) / 1048576)
  (pilot,_) <- batch 1
  let n = max 1 (min 1000 (ceiling (25 / max 0.001 pilot)))
  samples <- replicateM 5 (batch n)
  let median f = sort (map f samples) !! 2 / fromIntegral n
  printf "  %s %.3f ms %.3f MiB batch=%d\n" label (median fst) (median snd) n

bench :: [FilePath] -> IO ()
bench paths = do
  ps <- mapM Fixtures.load paths
  pairs <- fmap concat $ forM (zip paths ps) $ \(path,p) -> do
    let seed = null (fst (Seed.prove p))
    case propose p of
      Just cert | seed && check p cert -> pure [(p,cert)]
      _ -> putStrLn ("  excluded " ++ path ++ " seed=" ++ show seed) >> pure []
  let common = map fst pairs
  printf "common=%d total=%d\n" (length common) (length ps)
  unless (null pairs) $ do
    time "seed" (\p -> let (fs,lin) = Seed.prove p in length fs + IS.size lin) common
    time "atom" (\p -> let (fs,lin) = AtomVariant.prove p in length fs + IS.size lin) common
    time "trial+replay" (\p -> maybe (-1) IS.size (propose p >>= verify p)) common
    time "replay" (\(p,c) -> maybe (-1) IS.size (verify p c)) pairs

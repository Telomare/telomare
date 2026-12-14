-- Counterexamples to using a single observed run or successful dispatch
-- as a certificate that a complete record will fit.
module ConformanceChecks (checks) where

import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Session as S
import BoundaryChecks (sourceFor)
import Control.Monad (unless)
import Core.Library (compile, mulT)
import Core.Term
import Core.Value
import SessionChecks (accept, call, inputT, stateT)

plan :: Term -> M.Flat
plan = M.flatten . either (error . show) id . M.prepare . G.lower . compile True

open :: M.Flat -> Int -> Int -> Int -> Maybe Val -> IO S.Session
open flat cells width steps initial = do
  seed <- traverse (sourceFor . showVal) initial
  S.open Nothing M.OnFull (B.Limits cells width 256 32 256)
    steps flat seed >>= either (fail . show) pure

refused :: S.Session -> String -> M.Failure -> IO ()
refused session raw expected = do
  (result,_) <- call session raw
  case result of
    Left err | err == expected -> pure ()
    _ -> fail ("expected " ++ show expected ++ ", got " ++ show result)

checks :: IO ()
checks = do
  -- Reach the same logical state by sharing an input and by parsing
  -- its expanded serialization. Only the first history fits seven cells.
  let duplicate t = Pair t t
      flat = plan (Pair (duplicate inputT) (duplicate stateT))
      xs = listV [N 1,N 2]
      seed = pairV xs xs
      want = showVal (pairV seed seed)
  shared <- open flat 7 1 100 Nothing
  first <- accept shared (showVal xs) "1"
  unless (S.retainedCells first == 3) (fail "expected shared state")
  _ <- accept shared "0" want
  expanded <- open flat 7 1 100 (Just seed)
  refused expanded "0" M.Exhausted
  roomy <- open flat 16 1 100 (Just seed)
  _ <- accept roomy "0" want

  -- Both (0,i) pairs compress to i+1. The original limb is still
  -- occupied when the host allocates the outer boundary pair.
  let large = 2^(63::Int) :: Integer
  tight <- open (plan Id) 3 1 1 Nothing
  refused tight (show large) M.Exhausted
  exact <- open (plan Id) 4 1 1 Nothing
  info <- accept exact (show large) (show (large+1))
  let stats = B.arenaStats (S.report info)
  unless (M.highWater stats == 4 && M.limbCells stats == 3 && M.pairCells stats == 1)
    (fail ("unexpected boundary occupancy " ++ show stats))

  -- C and D can hold a double-width product. Output conversion uses A.
  let square = plan (Pair one (inputT >>> duplicate Id >>> mulT))
      x = N (2^(40::Int))
      y = N (2^(80::Int))
      boundary = pairV (pairV zeroV x) (pairV zeroV x)
      ((answer,_),_) = M.executeFlat M.OnFull 16 1 0 square boundary
      steps = M.instructionCount square
  unless (answer == Right (pairV (N 1) y)) (fail "one-word dispatch failed")
  narrow <- open square 16 1 steps Nothing
  refused narrow (showVal x) M.ScratchExhausted
  short <- open square 16 2 (steps-1) Nothing
  refused short (showVal x) M.InstructionLimit
  wide <- open square 16 2 steps Nothing
  _ <- accept wide (showVal x) (showVal y)
  pure ()

module PredictionMemory where

import qualified Admission as A
import AdmissionStudy (check,source)
import ArenaReport
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Session as S
import Control.Exception (evaluate)
import Control.Monad
import Control.Monad.ST
import Control.Monad.Trans.Except
import Core.Eval (evalWith)
import Core.Library
import Core.Term
import Core.Value
import Data.Bits (bit)
import Data.IORef
import Data.List (intercalate,sort)
import qualified DirectPrediction as D
import DirectStudy (portable,elapsed,cases)
import qualified Reservation as R
import qualified WorkspacePrediction as W
import System.Environment (getArgs)
import System.IO


attempt :: W.Workspace RealWorld -> B.Heap -> B.Heap -> M.V -> Int
        -> IO (Either W.Stop (D.Result,Int,Int))
attempt ws scratch live root budget = do
  high <- stToIO (M.activeRange live)
  if high > M.cap scratch then pure (Left W.Capacity) else do
    A.snapshot live scratch root high
    stToIO (W.predict ws root budget)

study :: String -> Term -> [Val] -> IO ()
study name term inputs = do
  Right (plan,graph) <- pure (M.prepareScheduled (G.lower G.Branch (compile True term)))
  let tape = M.flatten plan
      base = A.fixed plan tape
  Right program <- pure (generateFor Requirements Resources term)
  let predictor = M.flatten (M.prepare (G.lower G.Branch (compile True program)))
  Right scratch <- runExceptT (B.vm (M.startBoundary M.OnFull 1024 16 predictor) >>= B.st . M.limitSweeps)
  ws <- stToIO (W.prepare scratch tape graph base)
  Right session <- S.openWith S.Deferred M.OnFull (B.Limits 512 8 65536 256 65536) 2000000 tape
  let trial old (i,v) = do
        let key = name ++ "-" ++ show i
            boundary = pairV (pairV (N (nodeCount old)) (N (nodeCount v))) (pairV old v)
            y = evalWith True term boundary
            call gate sink finish = do
              src <- source (showVal v)
              S.advanceGuarded gate session src sink finish
            refuse live root = do
              Left err <- attempt ws scratch live root 0
              pure (Left err)
            compareAt live root = do
              let run = attempt ws scratch live root
                  core = portable predictor scratch live root
                  direct = stToIO (D.predict base graph live root 200000)
                  resolve (D.Exact report) = evaluate report
                  resolve D.NeedCore{} = core
                  boxed = do Right (r,_) <- direct
                             resolve r
                  bounded = do Right (r,_,_) <- run 200000
                               resolve r
              want <- core
              Right (before,_) <- direct
              Right (r,ticks,peak) <- run 200000
              check (show (key,before,r)) (r == before)
              let route = case r of
                    D.Exact _ -> "native"
                    D.NeedCore lo _ | lo == want -> "core-child"
                    _ -> "core-whole"
              short <- run (ticks-1)
              exact <- run ticks
              check (key ++ " meter") (short == Left W.OutOfFuel && exact == Right (r,ticks,peak))
              actual <- bounded
              check (key ++ " demand") (actual == want)
              -- Recheck fallback after the workspace has overwritten its
              -- frames, fuel, stack, banks and allocation metadata.
              again <- core
              check (key ++ " fallback damaged") (again == want)
              let reps = max 4 (min 100 (2000 `div` fromIntegral (R.instructions want)))
                  bench f = f >> elapsed reps f
              times <- forM [0..5::Int] $ \j -> case j `mod` 3 of
                0 -> do a <- bench core; b <- bench boxed; c <- bench bounded; pure [a,b,c]
                1 -> do b <- bench boxed; c <- bench bounded; a <- bench core; pure [a,b,c]
                _ -> do c <- bench bounded; a <- bench core; b <- bench boxed; pure [a,b,c]
              let median j = let xs = sort (map (!! j) times) in (xs !! 2 + xs !! 3) `div` 2
              putStrLn $ intercalate "," [key,route,show (R.capacity want),show ticks,show peak,
                  show (W.extraBytes ws),show reps,show (median 0),show (median 1),show (median 2)]
              pure (Right ())
        S.Rejected W.OutOfFuel <- call refuse (const (fail "output")) (fail "ack")
        dest <- newIORef []
        S.Admitted () (Right _) <- call compareAt (\c -> modifyIORef' dest (c:)) (pure ())
        text <- reverse <$> readIORef dest
        check (key ++ " state") (text == showVal (sndV y))
        pure (fstV y)
  void (foldM trial zeroV (zip [1::Int ..] inputs))

-- Force failures, then retry a smaller record on the same two heaps.
control :: Term -> Val -> W.Stop -> IO ()
control term v expected = do
  Right (plan,graph) <- pure (M.prepareScheduled (G.lower G.Branch (compile True term)))
  let tape = M.flatten plan
  Right scratch <- runExceptT (B.vm (M.startBoundary M.OnFull 64 16 tape) >>= B.st . M.limitSweeps)
  ws <- stToIO (W.prepare scratch tape graph (A.fixed plan tape))
  Right session <- S.openWith S.Deferred M.OnFull (B.Limits 512 64 65536 256 65536) 1000 tape
  let refuse live root = do
        Left err <- attempt ws scratch live root 1000
        pure (Left err)
      retry live root = do
        Right _ <- attempt ws scratch live root 1000
        pure (Right ())
  src <- source (showVal v)
  S.Rejected err <- S.advanceGuarded refuse session src (const (fail "output")) (fail "ack")
  check (show (err,expected)) (err == expected)
  small <- source "0"
  S.Admitted () (Right _) <- S.advanceGuarded retry session small (const (pure ())) (pure ())
  pure ()

-- Build the input directly to keep parsing and recursive reference
-- evaluation out of the small-stack test. Use a minimal fallback plan
-- to exercise the separate frame and fuel vector paths as well.
stress :: IO ()
stress = do
  let input = Snd >>> Snd
      simple = M.flatten (M.prepare (G.lower G.Branch (compile True Id)))
      build 0 _ !v = pure v
      build n heap !v = M.hostPair heap v 0 >>= build (n-1) heap
      run label term depth trips cap = do
        Right (plan,graph) <- pure (M.prepareScheduled (G.lower G.Branch (compile True term)))
        let tape = M.flatten plan
        Right (live,scratch,boundary) <- runExceptT $ do
          a <- B.vm (M.startBoundary M.OnFull cap 16 tape) >>= B.st . M.limitSweeps
          dst <- B.vm (M.startBoundary M.OnFull cap 16 simple) >>= B.st . M.limitSweeps
          v <- B.vm (build depth a 1)
          value <- if trips == 0 then pure v else B.vm (M.hostPair a trips v)
          let nodes = 1+fromIntegral depth+trips+min 1 trips
          values <- B.vm (M.hostPair a 0 value)
          root <- B.vm (M.hostPair a (nodes+1) values)
          pure (a,dst,root)
        ws <- stToIO (W.prepare scratch tape graph (A.fixed plan tape))
        Right (D.Exact d,used,peak) <- attempt ws scratch live boundary 10000000
        check (show (label,used,peak,W.extraBytes ws,d)) (R.instructions d >= fromIntegral trips && peak == depth+2+fromIntegral (min trips 1)
          && R.capacity d >= fromIntegral peak && (trips == 0 || W.extraBytes ws > 0))
        print (label,used,peak,W.extraBytes ws)
  run "deep" input (100000::Int) 0 100002
  run "loop" (input >>> Repeat (go Id)) 0 1000000 16

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["stress"] -> stress
    [] -> compareAll
    _ -> fail "expected no argument or stress"

compareAll :: IO ()
compareAll = do
  hSetBuffering stdout LineBuffering
  let input = Snd >>> Snd
      long = N (10^(18::Int))
  control (input >>> Repeat (go Id)) (pairV long zeroV) W.OutOfFuel
  control (input >>> addT) (pairV (listV [N 1]) long) W.OutOfFuel
  control input (N (bit 1024)) W.TooWide
  control (input >>> Repeat (go (Pair Id Id))) (pairV (N 50) (N 1)) W.OutOfFuel
  control (input >>> Repeat (go (Pair one Id))) (pairV (N 100) zeroV) W.Capacity
  control input (listV (replicate 100 (N 1))) W.Capacity
  putStrLn "case,route,capacity,fuel,peak,extraBytes,repetitions,coreNS,boxedNS,workspaceNS"
  cases study

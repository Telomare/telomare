module DirectStudy (main,portable,elapsed,cases) where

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
import GHC.Clock
import qualified Reservation as R
import PredictionCases (cases)
import System.IO


-- Include snapshot, scratch reset, flat prediction and report extraction.
portable :: M.Flat -> B.Heap -> B.Heap -> M.V -> IO R.Demand
portable tape scratch heap root = do
  high <- stToIO (M.activeRange heap)
  check "snapshot overflow" (high <= M.cap scratch)
  A.snapshot heap scratch root high
  Right (v,_,_) <- runExceptT (B.vm (M.dispatchWithin (Just 2000000) tape scratch root))
  Right raw <- A.readResult scratch v
  either fail evaluate (R.readDemand raw)

elapsed :: Int -> IO R.Demand -> IO Integer
elapsed reps action = do
  start <- getMonotonicTimeNSec
  replicateM_ reps (action >>= evaluate)
  end <- getMonotonicTimeNSec
  pure (fromIntegral (end-start) `div` fromIntegral reps)

-- Time the complete choice, including a portable retry when required.
comparePaths :: String -> IO R.Demand -> (Int -> IO (Either D.Stop (D.Result,Int))) -> IO ()
comparePaths label core native = do
  let budget = 200000
      direct = do
        Right (r,_) <- native budget
        case r of
          D.Exact d -> evaluate d
          D.NeedCore _ _ -> core
  wanted <- core
  Right (result,ticks) <- native budget
  let match = case result of
        D.Exact d -> d == wanted
        D.NeedCore lo hi -> lo == wanted || hi == wanted
      route = case result of
        D.Exact _ -> "native"
        D.NeedCore lo _ | lo == wanted -> "core-child"
        _ -> "core-whole"
  check (show (label,wanted,result)) match
  short <- native (ticks-1)
  exact <- native ticks
  check (label ++ " cutoff") (short == Left D.OutOfFuel && exact == Right (result,ticks))
  got <- direct
  check (label ++ " fallback") (got == wanted)
  let reps = max 3 (min 100 (2000 `div` fromIntegral (R.instructions wanted)))
  pairs <- forM [1..5::Int] $ \j -> do
    let a = elapsed reps core
        b = elapsed reps direct
    if odd j then (,) <$> a <*> b else flip (,) <$> b <*> a
  let median f = sort (map f pairs) !! 2
  putStrLn $ intercalate "," [label,route,show (R.instructions wanted),show ticks,
                             show (R.capacity wanted),show (R.width wanted),
                             show reps,show (median fst),show (median snd)]

study :: String -> Term -> [Val] -> IO ()
study label term inputs = do
  Right (plan,graph) <- pure (M.prepareScheduled (G.lower G.Branch (compile True term)))
  let tape = M.flatten plan
      base = A.fixed plan tape
  Right program <- pure (generateFor Requirements Resources term)
  let predictor = M.flatten (M.prepare (G.lower G.Branch (compile True program)))
  Right scratch <- runExceptT (B.vm (M.startBoundary M.OnFull 1024 16 predictor) >>= B.st . M.limitSweeps)
  Right session <- S.openWith S.Deferred M.OnFull (B.Limits 512 8 65536 256 65536) 2000000 tape
  let trial old (i,v) = do
        let key = label ++ "-" ++ show i
            boundary = pairV (pairV (N (nodeCount old)) (N (nodeCount v))) (pairV old v)
            y = evalWith True term boundary
            call gate sink finish = do
              src <- source (showVal v)
              S.advanceGuarded gate session src sink finish
            refuse a root = do
              Left reason <- stToIO (D.predict base graph a root 1)
              pure (Left reason)
            compareAt a root = comparePaths key (portable predictor scratch a root)
              (stToIO . D.predict base graph a root) >> pure (Right ())
        S.Rejected D.OutOfFuel <- call refuse (const (fail "premature output")) (fail "premature ack")
        out <- newIORef []
        S.Admitted () (Right _) <- call compareAt (\c -> modifyIORef' out (c:)) (pure ())
        text <- reverse <$> readIORef out
        check (key ++ " state") (text == showVal (sndV y))
        pure (fstV y)
  void (foldM trial zeroV (zip [1::Int ..] inputs))

-- Stop huge loops and single-instruction allocations before the live
-- machine is invoked. No portable fallback is attempted after a cutoff.
stopCase :: Term -> Val -> D.Stop -> IO ()
stopCase term input reason = do
  Right (plan,graph) <- pure (M.prepareScheduled (G.lower G.Branch (compile True term)))
  let tape = M.flatten plan
      gate a root = do
        Left err <- stToIO (D.predict (A.fixed plan tape) graph a root 1000)
        pure (Left err)
  Right session <- S.openWith S.Deferred M.OnFull (B.Limits 512 64 65536 256 65536) 1000 tape
  src <- source (showVal input)
  S.Rejected err <- S.advanceGuarded gate session src (const (fail "output")) (fail "ack")
  check "unexpected cutoff" (reason == err)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  putStrLn "case,route,stepTicks,nativeFuel,capacity,bankWords,repetitions,coreNS,hybridNS"
  let input = Snd >>> Snd
      long = N (10^(18::Int))
  stopCase (input >>> Repeat (go Id)) (pairV long zeroV) D.OutOfFuel
  stopCase (input >>> addT) (pairV (listV [N 1]) long) D.OutOfFuel
  stopCase input (N (bit 1024)) D.TooWide
  stopCase (input >>> Repeat (go (Pair Id Id))) (pairV (N 50) (N 1)) D.OutOfFuel
  cases study

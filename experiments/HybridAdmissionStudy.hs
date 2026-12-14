module HybridAdmissionStudy where

import Admission
import AdmissionStudy (check,large,limits,generous,record,recordUsing,source)
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Machine as M
import Control.Exception (IOException,try)
import Control.Monad
import Core.Eval (evalWith)
import Core.Library (mulT,addT)
import Core.Term
import Core.Value
import Data.Bits (bit)
import Data.Either (isLeft)
import Data.List (intercalate)
import DirectStudy (cases)
import qualified Reservation as R
import qualified WorkspacePrediction as W
import System.IO
import System.Environment (getArgs)
import Numeric.Natural

data Path = Native | Hybrid

preparePath :: Path -> Limits -> Natural -> Term -> IO (Either String Engine)
preparePath Native = prepareNative
preparePath Hybrid = prepareHybrid

open :: Path -> Limits -> Term -> IO Engine
open path cfg term = preparePath path cfg large term >>= either fail pure

attempt :: Path -> Int -> Engine -> Budget -> String -> Either Reason String -> IO Evidence
attempt Hybrid cap = recordUsing (Just cap)
attempt Native cap = \engine (Budget work space _) -> record engine (Budget work space cap)

normal :: Limits
normal = Limits limits 2000000 1024 16

study :: Path -> String -> Term -> [Val] -> IO ()
study path label term inputs = do
  reference <- prepare normal large term >>= either fail pure
  engine <- open path normal term
  let trial old (index,v) = do
        let key = label ++ "-" ++ show index
            raw = showVal v
            sizes = pairV (N (nodeCount old)) (N (nodeCount v))
            answer = evalWith True term (pairV sizes (pairV old v))
            output = Right (showVal (sndV answer))
            run cap budget = attempt path cap engine budget raw
        baseline <- record reference generous raw output
        Just want <- pure (demand baseline)
        let work = R.work want
            space = R.space want
            refuse cap budget why expected = do
              ev <- run cap budget (Left why)
              check (key ++ " refusal evidence " ++ show ev) (demand ev == expected)
              pure ev
        probe <- refuse 200000 (Budget 0 large 2000000) WorkBound (Just want)
        Just used <- pure (nativeUsed probe)
        let ticks = predictorTicks probe
            atLimit = Budget work space ticks
        check (key ++ " core fuel") (ticks == 0 || ticks == predictorTicks baseline)
        short <- refuse (used-1) atLimit (NativeIncomplete W.OutOfFuel) Nothing
        check (key ++ " interrupted native ran core") (predictorTicks short == 0)
        when (ticks > 0) $ do
          ev <- refuse used (Budget work space (ticks-1)) (Incomplete M.InstructionLimit) Nothing
          check (key ++ " interrupted fallback") (nativeUsed ev == Just used && predictorTicks ev == ticks-1)
          -- Even an obvious budget shortfall requires a complete report.
          _ <- refuse used (Budget 0 0 0) (Incomplete M.InstructionLimit) Nothing
          pure ()
        _ <- refuse used (Budget (work-1) space ticks) WorkBound (Just want)
        _ <- refuse used (Budget work (space-1) ticks) SpaceBound (Just want)
        ok <- run used atLimit output
        check (key ++ " commit") (demand ok == Just want && nativeUsed ok == Just used &&
          predictorTicks ok == ticks)
        putStrLn $ intercalate "," [key,if ticks == 0 then "native" else "fallback",
          show work,show space,show (R.instructions want),show used,show ticks,
          show (predictorTicks baseline),show (nativePeak probe),show (predictionBytes engine)]
        pure (fstV answer)
  void (foldM trial zeroV (zip [1::Int ..] inputs))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  path <- getArgs >>= \args -> case args of
    [] -> pure Hybrid
    ["native"] -> pure Native
    _ -> fail "unexpected admission arguments"
  controls path
  putStrLn "case,route,work,space,stepTicks,nativeFuel,fallbackTicks,coreOnlyTicks,nativePeak,predictionBytes"
  cases (study path)

controls :: Path -> IO ()
controls path = do
  let old = Snd >>> Fst
      input = Snd >>> Snd
      counter = Pair (old >>> suc) old
      call = attempt path 200000
      decline cfg t raw reason = do
        e <- open path cfg t
        void (call e generous raw (Left reason))
      wide = N (bit 100)
      normalWith l = Limits l 2000000 1024 16
  e <- open path normal counter
  let bytes = sessionBytes e + predictionBytes e
  below <- preparePath path normal (bytes-1) counter
  check "array limit" (isLeft below)
  Right _ <- preparePath path normal bytes counter
  _ <- call e generous "0" (Right "0")
  _ <- call e generous "(" (Left (Runtime M.InvalidSyntax))
  _ <- attempt path 0 e generous "0" (Left (NativeIncomplete W.OutOfFuel))
  src <- source "0"
  let commit = case path of
        Native -> advance e
        Hybrid -> advanceHybrid e 200000
  failed <- try (commit generous src (const (pure ())) (fail "flush"))
              :: IO (Either IOException Outcome)
  check "ack failure swallowed" (isLeft failed)
  _ <- call e generous "0" (Right "1")
  decline (Limits limits 0 1024 16) counter "0" StepTicks
  decline (normalWith limits { B.outputBytes=0 }) counter "0" (Runtime M.OutputLimit)
  -- Parsing can fail before the admission hook sees the staged value.
  decline (normalWith limits { B.bankWords=2 }) (Pair Zero input)
    (showVal (N (bit 128))) (Runtime M.ScratchExhausted)
  decline (normalWith limits { B.bankWords=2 }) (Pair Zero (input >>> mulT))
    (showVal (pairV wide wide)) BankAllowance
  decline (normalWith limits { B.cells=16 }) (input >>> Repeat (go (Pair one Id)))
    "(50,0)" CellAllowance
  let retry cfg t v err = do
        engine <- open path cfg (Pair Zero (input >>> t))
        ev <- attempt path 1000 engine generous (showVal v) (Left err)
        check "interrupted prediction gave a report or ran core"
          (demand ev == Nothing && predictorTicks ev == 0)
        void (call engine generous "0" (Right "0"))
      huge = N (10^(18::Int))
      short = Limits limits 2000000 64 16
  retry normal (Repeat (go Id)) (pairV huge zeroV) (NativeIncomplete W.OutOfFuel)
  retry normal addT (pairV (listV [N 1]) huge) (NativeIncomplete W.OutOfFuel)
  retry short (Repeat (go (Pair one Id))) (pairV (N 100) zeroV) (NativeIncomplete W.Capacity)
  retry short Id (listV (replicate 100 (N 1))) SnapshotTooLarge
  retry (normalWith limits { B.bankWords=64 }) Id (N (bit 1024)) (NativeIncomplete W.TooWide)

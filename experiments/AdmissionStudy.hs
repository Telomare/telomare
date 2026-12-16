module AdmissionStudy where

import Admission
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Machine as M
import Control.Exception (try,throwIO,IOException)
import Control.Monad
import Core.Eval (evalWith)
import Core.Library (mulT)
import Core.Term
import Core.Value
import Data.Bits (bit)
import Data.Either (isLeft)
import Data.IORef
import Data.List (intercalate,isPrefixOf,isSuffixOf,sort)
import Numeric.Natural
import qualified Reservation as R
import Surface.Compile (compileFile,cStep)
import System.Directory (listDirectory)
import System.IO

check :: String -> Bool -> IO ()
check why ok = unless ok (fail why)

limits :: B.Limits
limits = B.Limits 512 8 65536 256 65536

generous :: Budget
generous = Budget large large 2000000

large :: Natural
large = 1000000000

open :: Limits -> Term -> IO Engine
open profile t = prepare profile large t >>= either fail pure

source :: String -> IO (IO (Maybe Char))
source raw = do
  ref <- newIORef raw
  pure $ atomicModifyIORef' ref $ \xs -> case xs of
    [] -> ([],Nothing)
    x:rest -> (rest,Just x)

record :: Engine -> Budget -> String -> Either Reason String -> IO Evidence
record = recordUsing Nothing

recordUsing :: Maybe Int -> Engine -> Budget -> String -> Either Reason String -> IO Evidence
recordUsing native e budget raw expected = do
  let run = maybe (advance e) (advanceHybrid e) native
  src <- source raw
  out <- newIORef []
  ack <- newIORef (0::Int)
  Outcome result ev ticks <- run budget src (\c -> modifyIORef' out (c:))
    (modifyIORef' ack (+1))
  text <- reverse <$> readIORef out
  count <- readIORef ack
  let detail = show (take 40 raw,expected,result,ev,ticks,count,take 50 text)
  case (expected,result) of
    (Left wanted,Left got) -> do
      check detail (wanted == got && count == 0 && null text)
      case wanted of
        Runtime M.OutputLimit -> check detail (ticks > 0)
        _ -> check detail (ticks == 0)
    (Right wanted,Right _) -> do
      Just d <- pure (demand ev)
      check detail (text == wanted && count == 1 && fromIntegral ticks == R.instructions d)
    _ -> fail detail
  pure ev

-- Decline the same record at four independent limits before allowing
-- it exactly at all three per-record thresholds.
thresholds :: Engine -> String -> String -> IO (R.Demand,Evidence)
thresholds e raw want = do
  let over b why = record e b raw (Left why)
  first <- over (Budget 0 large 2000000) WorkBound
  Just d <- pure (demand first)
  let t = R.work d
      s = R.space d
      k = predictorTicks first
  forM_ [(Budget (t-1) s k,WorkBound),(Budget t (s-1) k,SpaceBound)] $ \(b,reason) -> do
    ev <- over b reason
    check "changed prediction on retry" (demand ev == Just d)
  short <- over (Budget t s (k-1)) (Incomplete M.InstructionLimit)
  check "incomplete prediction reported a bound" (demand short == Nothing && predictorTicks short == k-1)
  ok <- record e (Budget t s k) raw (Right want)
  check "prediction changed on commit" (demand ok == Just d)
  check "cutoff affected later prediction" (predictorTicks ok == k)
  -- Only the first attempt sees the preceding record's scratch prefix.
  pure (d,first)

history :: String -> Term -> [String] -> IO ()
history name term inputs = forM_ [512,1024,4096] $ \pc -> do
  e <- open (Limits limits 2000000 pc 16) term
  let trial old (j,raw) = do
        v <- either fail pure (parseVal raw)
        let pair = pairV
            sizes = pair (N (nodeCount old)) (N (nodeCount v))
            y = evalWith True term (pair sizes (pair old v))
        (d,ev) <- thresholds e raw (showVal (sndV y))
        putStrLn $ intercalate "," ((name ++ "-" ++ show j):map show
          [fromIntegral pc,R.work d,R.space d,R.instructions d,sessionBytes e,predictionBytes e,
           fromIntegral (copied ev),fromIntegral (predictorTicks ev),
           fromIntegral (predictorPeak ev),fromIntegral (predictorPasses ev),snapshotGC ev,dispatchGC ev])
        pure (fstV y)
  void $ foldM trial zeroV (zip [1::Int ..] inputs)

controls :: IO ()
controls = do
  let old = Snd >>> Fst
      input = Snd >>> Snd
      counter = Pair (old >>> suc) old
      normal = Limits limits 2000000 4096 16
  e <- open normal counter
  let bytes = sessionBytes e + predictionBytes e
  below <- prepare normal (bytes-1) counter
  check "array admission" (isLeft below)
  Right _ <- prepare normal bytes counter
  _ <- thresholds e "0" "0"
  _ <- record e generous "(" (Left (Runtime M.InvalidSyntax))
  src <- source "0"
  done <- try (advance e generous src (const (pure ())) (throwIO (userError "flush")))
            :: IO (Either IOException Outcome)
  check "failed acknowledgement" (isLeft done)
  _ <- thresholds e "0" "1"
  let pulse = Pair (old >>> suc) (Pair old (input >>> Repeat (go (Pair one Id >>> mulT))))
      runWith cfg t raw err = open cfg t >>= \a -> record a generous raw (Left err)
  _ <- runWith (Limits limits 0 4096 16) counter "0" StepTicks
  _ <- runWith (Limits limits 2000000 0 16) counter "0" SnapshotTooLarge
  _ <- runWith (Limits limits 2000000 2 16) counter "0" (Incomplete M.Exhausted)
  _ <- runWith (Limits limits 2000000 4096 1) (Pair Zero input)
          (show (bit 128 :: Natural)) (Incomplete M.ScratchExhausted)
  _ <- runWith (Limits (limits { B.outputBytes=0 }) 2000000 4096 16)
          counter "0" (Runtime M.OutputLimit)
  let multiply = Pair Zero (input >>> mulT)
      big = N (bit 100)
  _ <- runWith (Limits (limits { B.bankWords=2 }) 2000000 4096 16)
          multiply (showVal (pairV big big)) BankAllowance
  tight <- open (Limits (limits { B.cells=16 }) 2000000 4096 16) pulse
  _ <- record tight generous "(50,0)" (Left CellAllowance)
  _ <- record tight (Budget large large 1000) "(1000000000000000000,0)"
         (Left (Incomplete M.InstructionLimit))
  _ <- thresholds tight "(1,0)" (showVal (pairV zeroV zeroV))
  _ <- thresholds tight "(1,0)" (showVal (pairV (N 1) zeroV))
  -- Sharing, high addresses and both numeric and ordinary boundaries.
  history "shared" (Pair (Pair input input) old)
    (map showVal [listV (replicate 50 (N 1)),N 1,N 2,big,zeroV])

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  putStrLn "case,predictorCells,work,space,stepTicks,sessionBytes,predictionBytes,copied,predictionTicks,predictionPeak,predictionGC,snapshotGCWork,dispatchGCWork"
  controls
  names <- sort . filter (\s -> take 1 s >= "a" && ".surface" `isSuffixOf` s) <$> listDirectory "test/cases"
  forM_ names $ \name -> do
    let file = "test/cases/" ++ name
        prefix = "-- input: "
    ls <- lines <$> readFile file
    unless (any ("-- expect-error: " `isPrefixOf`) ls) $ do
      term <- cStep <$> (compileFile file >>= either fail pure)
      history name term [drop (length prefix) l | l <- ls,prefix `isPrefixOf` l]

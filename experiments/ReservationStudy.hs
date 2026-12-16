module ReservationStudy where

import ArenaReport
import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Cost as C
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Session as S
import Control.Monad
import Control.Monad.ST
import Core.Eval (evalWith)
import Core.Library (compile)
import Core.Term
import Core.Value
import Data.Bits (bit)
import Data.Either (isLeft)
import Data.IORef
import Data.List (intercalate,isPrefixOf,isSuffixOf,sort)
import Data.STRef
import ManagementStudy (n,score)
import Numeric.Natural
import Reservation
import Surface.Compile (compileFile,cStep)
import System.Directory (listDirectory)
import System.IO

type Row = (String,String,String,Demand,Natural)

check :: String -> Bool -> IO ()
check label ok = unless ok (fail label)

source :: String -> IO (IO (Maybe Char))
source raw = do
  ref <- newIORef raw
  pure $ atomicModifyIORef' ref $ \xs -> case xs of
    [] -> ([],Nothing)
    x:rest -> (rest,Just x)

-- Predict the entire known history before reserving either session.
predict :: String -> Term -> G.Graph -> [String] -> IO [Row]
predict label term scheduled inputs = do
  let artifact schema = do
        program <- either fail pure (generateFor Requirements schema term)
        let text = saveFor Requirements schema program
        check "model separation" (isLeft (load text) &&
          isLeft (loadFor Requirements (save schema program)))
        (s,t) <- either fail pure (loadFor Requirements text)
        check "wrong schema" (s == schema)
        pure t
  full <- artifact Resources
  standard <- artifact Standard
  let flat = M.flatten (M.prepare (G.lower G.Branch (compile True full)))
      run = evalWith True full
      basic = evalWith True standard
      step (old,acc) (i,raw) = do
        input <- either fail pure (parseVal raw)
        let key = label ++ "-" ++ show i
            boundary = pairV (pairV (N (nodeCount old)) (N (nodeCount input))) (pairV old input)
            result = evalWith True term boundary
            value = run boundary
            f = C.forecast scheduled old input
            ((actual,_),_) = M.executeFlat M.OnFull 262144 512 (M.fuelSlots flat) flat boundary
        d <- either fail pure (readDemand value)
        check (key ++ " predictor disagreement")
          (actual == Right value && basic boundary == pairV (N (work d)) (N (space d))
           && work d == C.dispatchWork f && instructions d == C.dispatchInstructions f
           && fresh d == C.freshCells f && capacity d >= C.capacityCells f
           && width d >= C.scratchWords f)
        pure (fstV result,(key,raw,showVal (sndV result),d,parserAllowance raw):acc)
  reverse . snd <$> foldM step (zeroV,[]) (zip [1::Int ..] inputs)

replay :: M.Plan -> M.Flat -> [Row] -> String -> Profile -> IO ()
replay plan flat rows name profile@(Profile c w p) = do
  let steps = maximum [instructions d | (_,_,_,d,_) <- rows]
      limits = B.Limits (fromIntegral c) (fromIntegral w) 1048576 (fromIntegral p) 1048576
      l = M.layout plan
      fixed = n (M.bitmapBytes l)+n (M.indexBytes l)
            + 8*(17+n (M.instructionCount flat)+n (M.fuelSlots flat)+n (M.slots l))
  Right (S.Session policy lim budget tape a parser lock) <-
    S.openWith S.Deferred M.OnFull limits (fromIntegral steps) flat
  let heap = M.instrument (pure 0) (M.note a . M.GC) a
      session = S.Session policy lim budget tape heap parser lock
      -- No meter is needed for the historical maximum. The probe also
      -- checks what a host with access to the real prefix could save.
      trial history (key,raw,want,d,slots) = do
        high <- n <$> stToIO (M.activeRange heap)
        stToIO (writeSTRef (M.events heap) [])
        let estimate h = either fail pure (price profile h slots d)
        static <- estimate Nothing
        prior <- estimate (Just history)
        measured <- estimate (Just high)
        let reject cfg = isLeft (price cfg Nothing slots d)
        check (key ++ " profile validation")
          (reject (Profile (capacity d-1) w p) && reject (Profile c (width d-1) p)
           && reject (Profile c w (slots-1)) && isLeft (price profile (Just (c+1)) slots d))
        src <- source raw
        out <- newIORef []
        response <- S.advance session src (\x -> modifyIORef' out (x:)) (pure ())
        step <- either (fail . ((key ++ " ") ++) . show) pure response
        output <- reverse <$> readIORef out
        events <- stToIO (readSTRef (M.events heap))
        let report = S.report step
            stats = B.arenaStats report
            pauses = [x | M.GC x <- events]
            tmp = sum [8*n k | M.Memo k <- events]+sum [n k | M.Buffer k <- events]
            gc = sum (map score pauses)+sum [n k | M.Clear k <- events]
        check (key ++ " profile mismatch")
          (output == want && high <= history && all M.boundaryGC pauses
           && length pauses == M.collections stats && length pauses <= 2
           && n (B.parserPeak report) <= slots && n (M.highWater stats) <= capacity d
           && space d == fixed+25*capacity d+32*width d
           && reserved static == fixed+25*c+32*w+9*p
           && total static == fixed+49*c+52*w+9*p
           && total measured <= total prior && total prior <= total static
           && tmp <= temporary measured && gc <= hostGC measured)
        putStrLn $ intercalate "," (key:name:map show
          [capacity d,width d,slots,space d,c,w,p,reserved static,total static,total prior,
           total measured,high,tmp,gc,hostGC measured,hostGC static,n (B.parserPeak report)])
        pure (if S.retainedCells step == 0 then 0 else max history (capacity d))
  void (foldM trial 0 rows)

study :: String -> Term -> [String] -> IO ()
study label term inputs = do
  Right (plan,scheduled) <- pure $ M.prepareScheduled (G.lower G.Branch (compile True term))
  rows <- predict label term scheduled inputs
  let profile = foldl include (Profile 0 1 0) [(d,slots) | (_,_,_,d,slots) <- rows]
      run = replay plan (M.flatten plan) rows
  check label (not (null rows))
  run "compact" profile
  run "default" (Profile 65536 256 65536)
  -- Fixed before reading a stream. A failed check withdraws the
  -- guarantee and leaves the session untouched.
  let small = Profile 512 8 64
      fits (_,_,_,d,slots) = not (isLeft (price small Nothing slots d))
  if all fits rows then run "small" small
    else check (label ++ " unexpected small-profile refusal")
               (label == "history" || label == "independent" || label == "spelling")

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  putStrLn "case,profile,needCells,needWords,parserAllowance,space,cells,words,slots,reserved,staticTotal,historyTotal,meterTotal,high,tempObserved,gcObserved,gcMeterBound,gcStaticBound,parserPeak"
  files <- sort . filter (\s -> take 1 s >= "a" && ".surface" `isSuffixOf` s) <$> listDirectory "test/cases"
  forM_ files $ \name -> do
    let file = "test/cases/" ++ name
        prefix = "-- input: "
    ls <- lines <$> readFile file
    unless (any ("-- expect-error: " `isPrefixOf`) ls) $ do
      term <- cStep <$> (compileFile file >>= either fail pure)
      study name term [drop (length prefix) l | l <- ls, prefix `isPrefixOf` l]
  let input = Snd >>> Snd
      replace = Pair input Zero
      xs k = listV (replicate k (N 1))
      wide = N (bit 255)
  study "history" replace (map showVal [xs 3000,xs 1,xs 1,xs 1,zeroV,xs 1])
  study "independent" replace (map showVal [xs 100,zeroV,wide,wide])
  study "spelling" (Pair Zero input) ["1",replicate 128 '(' ++ "1" ++ replicate 128 ')',"1"]
  study "quoted" (Pair Zero input) [show ("12345" :: String),show ("12\"34" :: String)]
  study "wide" (Pair input input) (map showVal [wide,pairV wide wide,xs 1])

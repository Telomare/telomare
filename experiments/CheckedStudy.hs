module Main (main) where

import qualified Backend.Arena as A
import qualified Backend.Arena.Checked as C
import Control.Monad
import Control.Concurrent
import Control.Exception (IOException,try,throwIO,fromException,AsyncException(ThreadKilled))
import System.Timeout (timeout)
import Data.Bits (bit)
import Core.Eval (evalWith)
import Core.Library (mulT)
import Core.Term
import Core.Value
import Data.IORef
import Data.List (nub,sort)
import DispatchFamilies (families)
import PredictionCases (cases)
import System.IO

check :: String -> Bool -> IO ()
check why ok = unless ok (fail why)

source :: String -> IO (IO (Maybe Char))
source text = do
  ref <- newIORef text
  pure $ atomicModifyIORef' ref $ \xs -> case xs of
    [] -> ([],Nothing)
    c:cs -> (cs,Just c)

limits :: A.Limits
limits = A.Limits 512 16 65536 256 65536 2000000

scratch :: C.Scratch
scratch = C.Scratch 1024 16

budget :: C.Budget
budget = C.Budget 1000000000 1000000000 200000

open :: C.Program -> A.Limits -> Val -> IO C.Session
open program l seed = do
  Right bytes <- pure (C.reservation program l scratch)
  src <- source (showVal seed)
  Right session <- C.openSeeded program l scratch bytes src
  pure session

call :: C.Session -> C.Budget -> Val -> IO (C.Result,String,Int)
call session b input = do
  src <- source (showVal input)
  out <- newIORef []
  ack <- newIORef 0
  result <- C.advance session b src (\c -> modifyIORef' out (c:)) (modifyIORef' ack (+1))
  (result,,) <$> (reverse <$> readIORef out) <*> readIORef ack

admit :: String -> C.Session -> C.Budget -> Val -> Val -> IO C.Demand
admit label session b input expected = do
  result <- call session b input
  case result of
    (C.Admitted d (Right _),text,1) | text == showVal expected -> pure d
    _ -> fail (label ++ " " ++ show result)

trial :: String -> Term -> [Val] -> IO ()
trial name term inputs = do
  Right program <- pure (C.prepare term)
  -- The first run measures demand, including the child bounds saved by
  -- structural walkers. The replay below still gets exactly that demand.
  let initial = limits { A.cells=1024 }
  Right arrayBytes <- pure (C.reservation program initial scratch)
  Right session <- C.open program initial scratch arrayBytes
  let step old v = do
        let boundary = pairV (pairV (N (nodeCount old)) (N (nodeCount v))) (pairV old v)
            answer = evalWith True term boundary
            output = sndV answer
            key = show (name,term,old,v)
        d <- admit key session budget v output
        let l = limits { A.cells=fromIntegral (C.capacity d), A.bankWords=fromIntegral (C.width d),
                         A.instructions=fromIntegral (C.instructions d) }
            b = budget { C.maxWork=C.work d,C.maxSpace=C.space d }
        seeded <- open program l old
        declined <- call seeded (C.Budget 0 0 200000) v
        case declined of
          (C.Declined d' [C.Work,C.Space],"",0) | d == d' -> pure ()
          _ -> fail (show (key,l,d,declined))
        actual <- admit (show (key,l,d)) seeded b v output
        check (key ++ " changed report") (actual == d)
        pure (fstV answer)
  void (foldM step zeroV inputs)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  Just () <- timeout 10000000 controls
  Just () <- timeout 10000000 concurrent
  putStrLn "family,programs,records"
  cases $ \name term inputs -> do
    trial name term inputs
    putStrLn (name ++ ",1," ++ show (length inputs))
  forM_ families $ \(name,terms,inputs) -> do
    let ts = nub terms
    forM_ ts $ \t -> trial name (Snd >>> Snd >>> t) inputs
    putStrLn (name ++ "," ++ show (length ts) ++ "," ++ show (length inputs*length ts))

controls :: IO ()
controls = do
  check "checked model identity" (C.requirementsModel == "arena-requirements-draft1" &&
                                  C.requirementsModel /= A.forecastModel)
  let old = Snd >>> Fst
      input = Snd >>> Snd
      counter = Pair (old >>> suc) old
      unexpected = fail "unexpected callback"
  Right p <- pure (C.prepare counter)
  Right size <- pure (C.reservation p limits scratch)
  Left (C.ArraysRequired required) <- C.openSeeded p limits scratch (size-1) unexpected
  check "wrong opening requirement" (size == required)
  forM_ [C.Scratch (-1) 1,C.Scratch 1 0,C.Scratch maxBound 1,C.Scratch 1 maxBound] $ \bad -> do
    Left C.InvalidProfile <- C.openSeeded p limits bad size unexpected
    pure ()
  forM_ [limits {A.bankWords=0},limits {A.cells=maxBound},limits {A.instructions=(-1)},
         limits {A.parseSlots=maxBound},limits {A.inputBytes=(-1)},limits {A.outputBytes=(-1)}] $ \bad -> do
    Left C.InvalidProfile <- pure (C.reservation p bad scratch)
    Left C.InvalidProfile <- C.openSeeded p bad scratch size unexpected
    pure ()
  bad <- source "("
  Left (C.SeedFailure A.InvalidSyntax) <- C.openSeeded p limits scratch size bad
  e <- open p limits (N 7)
  C.InvalidBudget <- C.advance e (budget {C.fuel=(-1)}) unexpected (const unexpected) unexpected
  badInput <- source "("
  C.StagingFailed A.InvalidSyntax <- C.advance e budget badInput (const unexpected) unexpected
  (C.Incomplete C.OutOfFuel,"",0) <- call e (C.Budget 0 0 0) zeroV
  -- Distinguish the two program budgets from the opening reservation.
  (C.Declined report [C.Work,C.Space],"",0) <- call e (C.Budget 0 0 200000) zeroV
  let exact = budget {C.maxWork=C.work report,C.maxSpace=C.space report}
  (C.Declined lowWork [C.Work],"",0) <- call e (exact {C.maxWork=C.work report-1}) zeroV
  (C.Declined lowSpace [C.Space],"",0) <- call e (exact {C.maxSpace=C.space report-1}) zeroV
  check "budget changed the report" (lowWork == report && lowSpace == report)
  -- A failed acknowledgement can follow bytes delivered to the sink.
  src <- source "0"
  bytes <- newIORef ""
  Left (_ :: IOException) <- try (C.advance e budget src (\c -> modifyIORef' bytes (c:)) (fail "flush"))
  readIORef bytes >>= check "lost sink evidence" . (=="7")
  committed <- admit "ack rollback" e exact zeroV (N 7)
  check "retry changed the report" (committed == report)
  -- Interrupted prediction has no authority to reject a program budget.
  let zero = C.Budget 0 0 200000
      loop = input >>> Repeat (go (Pair one Id))
      retry step config l v reason = do
        Right program <- pure (C.prepare (Pair Zero step))
        Right bytesNeeded <- pure (C.reservation program l config)
        Right session <- C.open program l config bytesNeeded
        (C.Incomplete stopped,"",0) <- call session zero v
        check "wrong interruption" (stopped == reason)
        void (admit "scratch retry" session budget zeroV zeroV)
  retry input (C.Scratch 16 16) limits (listV (replicate 50 (N 1))) C.SnapshotTooLarge
  retry loop (C.Scratch 16 16) limits (pairV (N 50) zeroV) C.StorageFull
  retry input (C.Scratch 1024 64) (limits {A.bankWords=64}) (N (bit 1024)) C.TooWide
  Right grow <- pure (C.prepare loop)
  constrained <- open grow (limits {A.cells=16,A.instructions=0}) zeroV
  (C.Declined _ [C.Work,C.Space,C.Instructions,C.Cells],"",0) <-
    call constrained zero (pairV (N 50) zeroV)
  Right productPlan <- pure (C.prepare (Pair Zero (input >>> mulT)))
  narrow <- open productPlan (limits {A.bankWords=2}) zeroV
  (C.Declined _ [C.BankWords],"",0) <- call narrow budget (pairV (N (bit 100)) (N (bit 100)))
  short <- open p (limits {A.instructions=0}) zeroV
  (C.Declined _ [C.Instructions],"",0) <- call short budget zeroV
  tight <- open p (limits {A.outputBytes=1}) (N 9)
  _ <- admit "output boundary" tight budget zeroV (N 9)
  (C.Admitted first (Left A.OutputLimit),"",0) <- call tight budget zeroV
  (C.Admitted again (Left A.OutputLimit),"",0) <- call tight budget zeroV
  check "output refusal changed report" (first == again)
  -- Interrupt an actual predictor with far more iterations than the
  -- execution limit. Wait until the input has been consumed first.
  Right pulse <- pure (C.prepare (Pair (old >>> suc) (Pair old (input >>> Repeat (go Id)))))
  clock <- open pulse limits (N 41)
  ready <- newEmptyMVar
  done <- newEmptyMVar
  digits <- source "(1000000000000000000,0)"
  let readOne = do
        c <- digits
        when (c == Nothing) (putMVar ready ())
        pure c
  tid <- forkFinally (C.advance clock (budget {C.fuel=maxBound}) readOne (const unexpected) unexpected)
                     (putMVar done)
  takeMVar ready
  threadDelay 20000
  throwTo tid ThreadKilled
  Left err <- takeMVar done
  check "unexpected interruption" (fromException err == Just ThreadKilled)
  _ <- admit "interrupted simulation" clock budget (pairV (N 1) zeroV) (pairV (N 41) zeroV)
  pure ()

-- One prepared plan, two live sessions, many callers. Every output
-- identifies the predecessor, enabling an independent replay of its
-- demand even when lock acquisition order changes.
concurrent :: IO ()
concurrent = do
  let old = Snd >>> Fst
      input = Snd >>> Snd
      term = Pair (old >>> suc) (Pair old (input >>> Repeat (go suc)))
  Right program <- pure (C.prepare term)
  sessions <- forM [1,101] $ \base -> do
    session <- open program limits (N base)
    pure (base,session)
  start <- newEmptyMVar
  results <- forM [(base,session,i) | i <- [1..32], (base,session) <- sessions] $
    \(base,session,i) -> do
      done <- newEmptyMVar
      let v = pairV (N i) (N (bit 64))
          action = do
            readMVar start
            (C.Incomplete C.OutOfFuel,"",0) <- call session (budget {C.fuel=1}) v
            (C.Admitted d (Right _),text,1) <- call session budget v
            out <- either fail pure (parseVal text)
            N previous <- pure (fstV out)
            check "wrong output" (sndV out == N (bit 64+i))
            independent <- open program limits (N previous)
            replay <- admit "concurrent replay" independent budget v out
            check "crossed evidence" (d == replay)
            pure (base,previous)
      _ <- forkFinally action (putMVar done)
      pure done
  putMVar start ()
  completed <- mapM (takeMVar >=> either throwIO pure) results
  forM_ sessions $ \(base,session) -> do
    check "missed or double commit" (sort [v | (k,v) <- completed, k == base] == [base..base+31])
    void (admit "final state" session budget zeroV (pairV (N (base+32)) zeroV))

module GateChecks (checks) where

import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Machine as M
import qualified Backend.Arena.Session as S
import BoundaryChecks (sourceFor)
import Control.Concurrent
import Control.Exception (AsyncException(ThreadKilled),fromException,throwIO)
import Control.Monad (forM,forM_,unless,void,(>=>))
import Control.Monad.Trans.Except (runExceptT)
import Core.Library (compile)
import Core.Term
import Core.Value
import Data.IORef
import Data.List (sort)
import MachineChecks (build)
import SessionChecks (stateT,inputT,accept)
import System.Timeout (timeout)

limits :: B.Limits
limits = B.Limits 64 4 256 32 256

tape :: M.Flat
tape = M.flatten (build (compile True (Pair (stateT >>> suc) (Pair stateT inputT))))

start :: S.Policy -> Int -> Int -> IO S.Session
start policy ticks bytes = do
  seed <- sourceFor "7"
  Right h <- S.initialize policy M.OnFull (limits { B.outputBytes=bytes }) ticks tape (Just seed)
  pure h

unexpected :: IO a
unexpected = fail "unexpected callback"

-- These records have a positive state and small numeric inputs. Both
-- the outer boundary and its values child are ordinary pairs.
inspect :: B.Heap -> M.V -> IO (M.V,M.V)
inspect heap root = do
  Right pair <- runExceptT $ B.vm $ do
    values <- M.right heap root
    (,) <$> M.left heap values <*> M.right heap values
  pure pair

output :: M.V -> M.V -> String
output s i = showVal (pairV (N (fromIntegral s)) (N (fromIntegral i)))

phases :: S.Policy -> IO ()
phases policy = do
  let allocate n = runExceptT (B.vm (M.startBoundary M.OnFull n 4 tape) >>= B.st . M.limitSweeps)
  Right small <- allocate 0
  Right scratch <- allocate 64
  let attempt h gate text = do
        src <- sourceFor text
        S.advanceGuarded gate h src (const unexpected) unexpected
      admit a v = Right <$> inspect a v
      refuse a v = do
        let copy dst = runExceptT (B.vm (M.snapshotBoundary a dst v))
        Left M.InvalidCapacity <- copy a
        Left M.Exhausted <- copy small
        Right _ <- copy scratch
        Left <$> inspect scratch v
  h <- start policy 100 256
  S.StagingFailed M.InvalidSyntax <- attempt h (\_ _ -> unexpected) "("
  S.Rejected (7,3) <- attempt h refuse "3"
  void (accept h "2" (output 7 2))
  blocked <- start policy 0 256
  S.Rejected (7,3) <- attempt blocked refuse "3"
  S.Admitted (7,3) (Left M.InstructionLimit) <- attempt blocked admit "3"
  short <- start policy 100 0
  S.Admitted (7,3) (Left M.OutputLimit) <- attempt short admit "3"
  S.Rejected (7,4) <- attempt short refuse "4"
  pure ()

-- Synchronize at the gate itself. No sleep or estimate of how long a
-- prediction should take is needed to test cancellation and lock release.
cancel :: IO ()
cancel = do
  h <- start S.Deferred 100 256
  ready <- newEmptyMVar
  wait <- newEmptyMVar
  done <- newEmptyMVar
  src <- sourceFor "3"
  let gate a v = inspect a v >>= putMVar ready >> takeMVar wait
  tid <- forkFinally (S.advanceGuarded gate h src (const unexpected) unexpected) (putMVar done)
  (7,3) <- takeMVar ready
  throwTo tid ThreadKilled
  Left err <- takeMVar done
  unless (fromException err == Just ThreadKilled) (throwIO err)
  void (accept h "4" (output 7 4))

concurrent :: IO ()
concurrent = do
  h <- start S.Deferred 100 256
  begin <- newEmptyMVar
  results <- forM [1..32] $ \i -> do
    done <- newEmptyMVar
    let call = do
          readMVar begin
          src <- sourceFor (show i)
          out <- newIORef []
          let gate a v = do
                seen <- inspect a v
                yield
                pure (if even i then Left seen else Right seen)
          ack <- newIORef (0::Int)
          result <- S.advanceGuarded gate h src (\c -> modifyIORef' out (c:)) (modifyIORef' ack (+1))
          text <- reverse <$> readIORef out
          finishes <- readIORef ack
          case result of
            S.Rejected (_,j) | j == i && even i && null text && finishes == 0 -> pure []
            S.Admitted (s,j) (Right _) | j == i && odd i && text == output s i && finishes == 1 -> pure [s]
            _ -> fail ("misattributed gate result " ++ show result)
    _ <- forkFinally call (putMVar done)
    pure done
  putMVar begin ()
  states <- mapM (takeMVar >=> either throwIO pure) results
  unless (sort (concat states) == [7..22]) (fail "wrong number of commits")
  void (accept h "1" (output 23 1))

checks :: IO ()
checks = do
  forM_ [minBound..maxBound] phases
  Just () <- timeout 10000000 (cancel >> concurrent)
  pure ()

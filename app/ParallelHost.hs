module ParallelHost (runOrdered) where

import qualified Backend.Arena as A
import Control.Concurrent
import Control.Concurrent.STM
import Control.Exception
import Control.Monad (forever, void)
import Data.IORef
import qualified Data.Text as T
import System.IO.Error (tryIOError)

-- Each session has exactly one owner. The reader submits a job and its
-- place in output order atomically. Even a stalled first job bounds the
-- number of later results, including those already computed.
runOrdered :: [A.Session]
           -> ((Integer -> T.Text -> IO ()) -> IO ())
           -> (Integer -> Either A.Failure T.Text -> IO ())
           -> IO ()
runOrdered sessions produce emit = do
  jobs <- newTQueueIO
  order <- newTBQueueIO (2 * fromIntegral (length sessions))
  failed <- newEmptyTMVarIO
  let submit line input = atomically $ do
        result <- newEmptyTMVar
        writeTBQueue order (Right (line,result))
        writeTQueue jobs (input,result)
      reader = do
        end <- tryIOError (produce submit)
        atomically (writeTBQueue order (Left end))
      worker session = forever $ do
        (input,slot) <- atomically (readTQueue jobs)
        result <- execute session input
        atomically (putTMVar slot result)
      consume = do
        next <- atomically $ (readTMVar failed >>= throwSTM) `orElse` do
          entry <- readTBQueue order
          case entry of
            Left end -> pure (Left end)
            Right (line,slot) -> Right . (line,) <$> takeTMVar slot
        case next of
          Left end -> either throwIO pure end
          Right (line,result) -> emit line result >> consume
      -- Unwind all children on a fatal record, worker or sink failure.
      withChild action body = bracket start stop (const body)
        where
          start = do
            done <- newEmptyMVar
            tid <- forkIOWithUnmask $ \unmask -> do
              outcome <- try (unmask action)
              case outcome of
                Left e -> atomically (void (tryPutTMVar failed (e :: SomeException)))
                Right () -> pure ()
              putMVar done ()
            pure (tid,done)
          stop (tid,done) = killThread tid >> takeMVar done
  foldr withChild consume (reader : map worker sessions)

-- The program preserves state, so no state transition depends on the
-- buffered output being acknowledged. Only the coordinator writes stdout.
execute :: A.Session -> T.Text -> IO (Either A.Failure T.Text)
execute session input = do
  pending <- newIORef input
  output <- newIORef []
  let source = do
        txt <- readIORef pending
        case T.uncons txt of
          Nothing -> pure Nothing
          Just (c,rest) -> writeIORef pending rest >> pure (Just c)
  result <- A.advance session source (\c -> modifyIORef' output (c:)) (pure ())
  case result of
    Left err -> pure (Left err)
    Right _ -> Right <$> (readIORef output >>= evaluate . T.pack . reverse)

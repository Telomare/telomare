-- Single-owner sessions with deferred reclamation. Callbacks must not re-enter the same session.
module Backend.Arena.Session
  ( Session, Specialization, Step(..), open, advance, advanceVal, advanceGuarded, Attempt(..)
  ) where

import Backend.Arena.Boundary
import Backend.Arena.Machine
import Control.Concurrent.MVar
import Control.Exception (mask, onException)
import Control.Monad (when)
import Control.Monad.ST (stToIO)
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except
import Core.Value (Val)
import Data.Array.IO

-- Called after staging with the tape budget, live heap, state and input.
-- Nothing must leave the staged boundary intact for ordinary dispatch.
type Specialization = Int -> Heap -> V -> V -> Host (Maybe V)

data Session = Session !Limits !Int !Flat !(Maybe Specialization) !Heap !Parser !(MVar (V, V))
data Step = Step { report :: !Report, retainedCells :: !Int,
                   inputPairs :: !Int, statePairs :: !Int } deriving Show

open :: Maybe Specialization -> Mode -> Limits -> Int -> Flat -> Maybe (IO (Maybe Char))
     -> IO (Either Failure Session)
open specialization mode limits steps flat seed = runExceptT $ do
  let d = parseSlots limits
  when (steps < 0 || inputBytes limits < 0 || outputBytes limits < 0 || d < 0 || d > maxBound `div` 8)
    (throwE InvalidCapacity)
  a <- vm (startBoundary mode (cells limits) (bankWords limits) flat)
  parser <- newParser limits
  roots <- case seed of
    Nothing -> pure (0, 0)
    Just source -> do
      (v, _, _) <- parseWith parser a source
      (size, _) <- countNodes a (0, 0) v
      -- Counting can allocate intermediate limbs. Keep just the state
      -- and its exact annotation before accepting any input.
      st (pinState a (v, size))
      _ <- st (reclaim a [])
      pure (v, size)
  Session limits steps flat specialization a parser <$> lift (newMVar roots)

-- The cache contains encoded numerals. A shared child contributes its
-- cached count once per incoming edge. The explicit DFS visits it once.
-- Caller must reclaim before reusing marks for output or collection.
countNodes :: Heap -> (V, V) -> V -> Host (V, Int)
countNodes a (old, oldSize) root
  | root == old = pure (oldSize, 0)
  | not (ordinary root) = pure (root, 0)
  | otherwise = do
      memo <- st (memoTable a)
      -- The pinned old address cannot be recycled during this attempt.
      let readSize v | v == old = pure oldSize
                     | ordinary v = st (readArray memo (address v))
                     | otherwise = pure v
          visit !d !seen v
            | v == old || not (ordinary v) = resume d seen
            | otherwise = do
                status <- st (readArray (marks a) (address v))
                if status == 3 then resume d seen else do
                  st (writeArray (stack a) (d + 1) v)
                  st (writeArray (marks a) (address v) 1)
                  vm (left a v) >>= visit (d + 1) (seen + 1)
          resume 0 seen = do
            result <- readSize root
            pure (result, seen)
          resume !d !seen = do
            v <- st (readArray (stack a) d)
            status <- st (readArray (marks a) (address v))
            b <- vm (right a v)
            if status == 1 then do
              st (writeArray (marks a) (address v) 2)
              visit d seen b
            else do
              l <- vm (left a v) >>= readSize
              r <- readSize b
              total <- vm (addSizes a l r)
              st (writeArray memo (address v) total)
              st (writeArray (marks a) (address v) 3)
              resume (d - 1) seen
      visit 0 0 root

-- Direct in-process value marshalling without ASCII parsing or formatting.
-- Preserves atomic rollback, cell/scratch/instruction limits, and specialization.
advanceVal :: Session -> Val -> IO (Either Failure (Val, Step))
advanceVal (Session _ steps flat specialization a _ lock) inputVal = mask $ \_ ->
  modifyMVarMasked lock $ \old@(s, sz) -> do
    let settle roots = do
          stToIO (pinState a roots)
          stToIO (reclaim a [])
        rollback = settle old >> pure ()
        staging roots action = catchE action $ \err -> case err of
          Exhausted -> st (reclaim a roots) >> action
          _ -> throwE err
        attempt = runExceptT $ do
          st (beginStep a)
          input <- vm (loadVal a inputVal)
          before <- st (counters a)
          (count, ni) <- countNodes a old input
          after <- st (counters a)
          if limbCells before /= limbCells after
            then st (reclaim a [input, count]) >> pure ()
            else when (ni > 0) (st (clearMarks a))
          sizes <- vm (hostPair a sz count)
          values <- vm (hostPair a s input)
          boundary <- vm (hostPair a sizes values)
          hit <- case specialization of
            Nothing -> pure Nothing
            Just executePlan -> executePlan steps a s input
          (result, depth) <- case hit of
            Just v -> pure (v, 0)
            Nothing -> do
              (v, _, d) <- vm (dispatchWithin (Just steps) flat a boundary)
              pure (v, d)
          (candidate, output) <- staging [result] (vm (hostSplit a result))
          (nextSize, ns) <- staging [candidate, output] (countNodes a old candidate)
          when (ns > 0) (st (clearMarks a))
          outVal <- vm (unloadVal a output)
          pure ((candidate, nextSize), outVal, depth, ni, ns)
    outcome <- attempt `onException` rollback
    case outcome of
      Left err -> rollback >> pure (old, Left err)
      Right (next, outVal, depth, ni, ns) -> do
        n <- settle next
        stats <- stToIO (counters a)
        let step = Step (Report 0 0 0 0 stats depth) n ni ns
        pure (next, Right (outVal, step))

-- One source supplies exactly one input. Finish acknowledges the sink
-- (including framing and flush, if required). Exceptions propagate after
-- restoring the previous state. No retry is attempted on a partial write.
advance :: Session -> IO (Maybe Char) -> (Char -> IO ()) -> IO () -> IO (Either Failure Step)
advance session source sink finish = do
  outcome <- advanceGuarded (\_ _ -> pure (Right ())) session source sink finish
  pure $ case outcome of
    StagingFailed err -> Left err
    Rejected err -> Left err
    Admitted () result -> result

-- The decision and evidence stay with the record that held the lock.
-- No live pointer may escape from the internal gate.
data Attempt r a = StagingFailed Failure | Rejected r | Admitted a (Either Failure Step)
  deriving Show

-- Called once after parsing and counting, before any live instruction.
-- The gate may inspect the boundary or snapshot it into separate scratch.
-- It must not mutate the live heap or re-enter this session.
advanceGuarded :: (Heap -> V -> IO (Either r a)) -> Session
               -> IO (Maybe Char) -> (Char -> IO ()) -> IO () -> IO (Attempt r a)
advanceGuarded gate (Session limits steps flat specialization a parser lock) source sink finish = mask $ \restore ->
  modifyMVarMasked lock $ \old@(s, sz) -> do
    let settle roots = do
          stToIO (pinState a roots)
          stToIO (reclaim a [])
        rollback = settle old >> pure ()
        -- These phases have no observable effects. If staging runs out
        -- of space, discard partial allocations and repeat once.
        staging roots action = catchE action $ \err -> case err of
          Exhausted -> st (reclaim a roots) >> action
          _ -> throwE err
        stage = runExceptT $ do
          st (beginStep a)
          (input, bytes, peak) <- parseWith parser a (restore source)
          before <- st (counters a)
          (count, ni) <- countNodes a old input
          after <- st (counters a)
          if limbCells before /= limbCells after
            then st (reclaim a [input, count]) >> pure ()
            else when (ni > 0) (st (clearMarks a))
          sizes <- vm (hostPair a sz count)
          values <- vm (hostPair a s input)
          boundary <- vm (hostPair a sizes values)
          pure (boundary, input, bytes, peak, ni)
        execute boundary input = runExceptT $ do
          hit <- case specialization of
            Nothing -> pure Nothing
            Just executePlan -> executePlan steps a s input
          (result, depth) <- case hit of
            Just v -> pure (v, 0)
            Nothing -> do
              (v, _, d) <- vm (dispatchWithin (Just steps) flat a boundary)
              pure (v, d)
          (candidate, output) <- staging [result] (vm (hostSplit a result))
          (nextSize, ns) <- staging [candidate, output] (countNodes a old candidate)
          when (ns > 0) (st (clearMarks a))
          (total, seen) <- writeValue a limits output (restore . sink)
          lift (restore finish)
          pure ((candidate, nextSize), depth, total, seen, ns)
        attempt = do
          staged <- stage
          case staged of
            Left err -> pure (Left (StagingFailed err))
            Right (boundary, input, bytes, peak, ni) -> do
              decision <- restore (gate a boundary)
              case decision of
                Left reason -> pure (Left (Rejected reason))
                Right evidence -> do
                  result <- execute boundary input
                  pure $ case result of
                    Left err -> Left (Admitted evidence (Left err))
                    Right (next, depth, total, seen, ns) ->
                      Right (next, evidence, bytes, peak, depth, total, seen, ni, ns)
    outcome <- attempt `onException` rollback
    case outcome of
      Left err -> rollback >> pure (old, err)
      Right (next, evidence, bytes, peak, depth, total, seen, ni, ns) -> do
        n <- settle next
        stats <- stToIO (counters a)
        let step = Step (Report bytes peak total seen stats depth) n ni ns
        pure (next, Admitted evidence (Right step))

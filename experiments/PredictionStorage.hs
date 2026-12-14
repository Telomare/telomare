module PredictionStorage (fixed, snapshot) where

import qualified Backend.Arena.Boundary as B
import qualified Backend.Arena.Machine as M
import Control.Monad.Trans.Except (runExceptT)
import Backend.Arena.Prediction (fixed)

-- Comparison studies already know the prefix length. Check that the
-- machine copied that same prefix while the session was held.
snapshot :: B.Heap -> B.Heap -> M.V -> Int -> IO ()
snapshot src dst root high = do
  copied <- runExceptT (B.vm (M.snapshotBoundary src dst root))
  if copied == Right high then pure () else fail ("snapshot mismatch " ++ show (high,copied))

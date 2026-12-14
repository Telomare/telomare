module FuelSessions (main) where

import Backend.Arena.Boundary (Limits(..))
import Backend.Arena.Machine (Mode(..))
import qualified Backend.Arena.Session as S
import BoundaryChecks (prepareTerm, sourceFor)
import Control.Monad (forM_, replicateM_)
import Core.Term
import Data.IORef

-- Keep the prior fuel as state, then emit it on the next successful step.
-- Interleave refusals with successes to observe rollback and free-list reuse.
main :: IO ()
main = do
  let arg = Snd >>> Snd
      loop = arg >>> Repeat (Pair Id Snd)
      tape = prepareTerm (Pair (arg >>> Fst) (Pair (Snd >>> Fst) loop))
      value :: Int -> String
      value n = show ((2::Integer)^n+17)
      input n k = "(" ++ value n ++ "," ++ show (k::Int) ++ ")"
      rows = [input 127 5, input 255 16, input 65 1, input 129 99,
              input 63 2, input 193 10, input 1023 2, "(2,1)"]
  forM_ [minBound..maxBound] $ \policy ->
    forM_ [OnFull,EveryAllocation] $ \mode ->
      forM_ [12,18,25,32,49,96,257] $ \capacity ->
        forM_ [24,80,512] $ \budget -> do
          let limits = Limits capacity 16 4096 128 4096
          s <- S.openWith policy mode limits budget tape >>= either (fail . show) pure
          replicateM_ 3 $ forM_ rows $ \row -> do
            src <- sourceFor row
            buf <- newIORef []
            outcome <- S.advance s src (\c -> modifyIORef' buf (c:)) (pure ())
            text <- reverse <$> readIORef buf
            print (outcome,text)

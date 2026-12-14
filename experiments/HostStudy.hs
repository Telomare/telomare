module HostStudy where

import Arena
import MachineChecks (build)
import Boundary
import Control.Monad (forM_,unless)
import Core.Library
import Data.IORef
import Data.List (intercalate)
import Stateful
import System.Environment
import System.Exit
import System.IO
import Text.Read (readMaybe)

import SessionChecks (loadStep, regression, rollbackWith, stress)

-- A failed input can leave a suffix. Discard only that record, including
-- when the parser rejected the first character over the byte budget.
cli :: FilePath -> Limits -> Int -> IO ()
cli path limits steps = do
  term <- loadStep path
  host <- open OnFull limits steps (flatten (build (compile True term))) >>= either (die . show) pure
  forM_ [stdin,stdout] $ \h -> hSetEncoding h utf8 >> hSetNewlineMode h noNewlineTranslation
  let loop !line = do
        eof <- hIsEOF stdin
        unless eof $ do
          ended <- newIORef False
          let readOne = do
                done <- readIORef ended
                stop <- if done then pure True else hIsEOF stdin
                if stop then pure Nothing else do
                  c <- hGetChar stdin
                  if c == '\n' then writeIORef ended True >> pure Nothing else pure (Just c)
              drain = readOne >>= maybe (pure ()) (const drain)
          result <- advance host readOne putChar (putChar '\n' >> hFlush stdout)
          case result of
            Left e -> drain >> hPutStrLn stderr ("Rejected line " ++ show line ++ " (" ++ show e ++ ")")
            Right _ -> pure ()
          loop (line+1)
  loop (1::Int)

line :: String -> Int -> Step -> IO ()
line name count s = putStrLn (intercalate "," (name:map show
  [count,retainedCells s,statePairs s,highWater (arenaStats (report s)),emitted (report s)]))

main :: IO ()
main = do
  args <- getArgs
  case args of
    [] -> do
      regression
      rollbackWith Full
      putStrLn "case,committed,retained_cells,counted_state_pairs,peak_cells,output_bytes"
      stress Full OnFull line
    ["run",path,a,b,c,d,e,f] -> case mapM readMaybe [a,b,c,d,e,f] of
      Just ns@[n,w,i,p,o,k] | all (\k -> k >= 0 && k <= toInteger (maxBound :: Int)) ns ->
        cli path (Limits (fromInteger n) (fromInteger w) (fromInteger i) (fromInteger p) (fromInteger o)) (fromInteger k)
      _ -> die "Expected six nonnegative limits"
    _ -> die "Usage: run-host-study.sh run FILE CELLS WORDS INPUT_BYTES PARSE_SLOTS OUTPUT_BYTES INSTRUCTIONS"

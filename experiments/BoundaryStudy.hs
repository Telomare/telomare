module BoundaryStudy where

import Arena
import Boundary
import Control.Monad (forM_)
import Core.Text
import Data.List (intercalate)
import System.Environment
import System.Exit
import System.IO
import Text.Read (readMaybe)

import BoundaryChecks (prepareTerm, tests, stress)

line :: String -> Either Failure Report -> IO ()
line label result = putStrLn (intercalate "," (label : case result of
  Left err -> [show err,"","","","0"]
  Right r -> "ok" : map show [consumed r,parserPeak r,visitedPairs r,emitted r]))

main :: IO ()
main = do
  args <- getArgs
  case args of
    [] -> do
      tests
      putStrLn "case,status,input_bytes,parser_peak,unique_pairs,output_bytes"
      stress line
    ["eval",file,rawCells,rawWords,rawInput,rawStack,rawOutput] -> do
      limits <- case mapM readMaybe [rawCells,rawWords,rawInput,rawStack,rawOutput] of
        Just ns@[n,w,i,d,o] | all (\k -> k >= 0 && k <= toInteger (maxBound :: Int)) ns ->
          pure (Limits (fromInteger n) (fromInteger w) (fromInteger i) (fromInteger d) (fromInteger o))
        _ -> die "Expected five nonnegative limits"
      t <- readFile file >>= either die pure . parseTerm
      forM_ [stdin,stdout] $ \h -> hSetEncoding h utf8 >> hSetNewlineMode h noNewlineTranslation
      let source = do
            eof <- hIsEOF stdin
            if eof then pure Nothing else Just <$> hGetChar stdin
      result <- stream OnFull limits (prepareTerm t) source (hPutChar stdout)
      either (die . show) (hPrint stderr) result
    _ -> die "Usage: run-boundary-study.sh [eval FILE.core CELLS WORDS INPUT_BYTES PARSE_SLOTS OUTPUT_BYTES]"

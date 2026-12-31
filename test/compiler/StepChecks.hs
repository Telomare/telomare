-- Run a stage of the compiler, or a test client that calls it directly.
module StepChecks (difference, loadStep, loadClient, sourceFiles, text, request, record, boundary, run, verify) where

import Control.Monad (unless)
import Data.Char (ord)
import Data.List (sort)
import Numeric.Natural (Natural)
import System.Directory (listDirectory)
import System.FilePath ((</>), takeExtension)

import Runtime.Image (evaluate)
import Runtime.Location (Pos(..))
import Runtime.Value
import SourceBundle (readSources)
import Telomare (Compiled, compileFile, compileSources)

loadStep :: FilePath -> IO Compiled
loadStep file = compileFile file >>= either fail pure

-- Call a pass directly with synthetic trees and explicit work limits.
loadClient :: [String] -> IO Compiled
loadClient source = do
  files <- readSources "self-host"
  compileSources "Client" (("Client",unlines source):files) >>= either fail pure

-- Every Telomare source in the project.
sourceFiles :: IO [FilePath]
sourceFiles = concat <$> mapM sources
  ["lib","self-host","examples","examples/surface","test/cases","test/prelude","test/bindgen"]
  where sources dir = map (dir </>) . sort . filter ((== ".tel") . takeExtension) <$> listDirectory dir

text :: String -> Val
text = listV . map (N . fromIntegral . ord)

request :: String -> Val
request = pairV (N 1) . text

record :: Pos -> Natural -> Val -> Val
record (Pos _ l c) k payload =
  pairV (N (fromIntegral l)) (pairV (N (fromIntegral c)) (pairV (N k) payload))

-- A stage ignores its state and resets it.
run :: Compiled -> String -> Val -> IO Val
run compiled label input = do
  let actual = evaluate compiled (boundary (N 3) input)
  unless (not (isZero actual) && isZero (fstV actual)) (fail (label ++ " expected a zero state"))
  pure (sndV actual)

verify :: Compiled -> String -> Val -> Natural -> Val -> IO ()
verify compiled label input status records = do
  actual <- run compiled label input
  let expected = pairV (N status) records
  unless (actual == expected) (fail (label ++ " " ++ difference actual expected))

-- Large replies differ in one record as a rule, so report just that one.
difference :: Val -> Val -> String
difference actual expected = case dropWhile (\(_,a,b) -> a == b) (zip3 [1 :: Int ..] (padded actual) (padded expected)) of
  (n,a,b):_ | fstV actual == fstV expected -> "at record " ++ show n ++ " got " ++ shown a ++ " expected " ++ shown b
  _ -> "got " ++ showVal actual ++ " expected " ++ showVal expected
  where
    size = max (length (records actual)) (length (records expected)) + 1
    records = fromListV . sndV
    padded v = take size (map Just (records v) ++ repeat Nothing)
    shown = maybe "nothing" showVal

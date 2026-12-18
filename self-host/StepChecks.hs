-- Shared single-file protocol for the self-hosted front-end tests.
module StepChecks (exampleSources, loadStep, loadClient, request, text, record, boundary, runBoth, verify) where

import Control.Monad (unless)
import Data.Char (ord)
import qualified Data.Map as M
import Numeric.Natural (Natural)

import Core.Eval (evalWith)
import Core.Value
import Surface.Compile (Compiled(..), compileFile, compileLoaded, fromSources, ldSources, loadTyped)
import Surface.Interp (interp)
import Surface.Parser (parseTyped)
import Surface.Syntax (Pos(..))

-- Run the same files through every pass, including the cost translator.
exampleSources :: IO [(String,String)]
exampleSources = mapM (\(label,path) -> (label,) <$> readFile path)
  [ ("counter","examples/counter.surface")
  , ("helper","examples/surface/HelperCounter.surface")
  , ("reset","examples/surface/ResetCounter.surface")
  , ("local","examples/surface/LetCounter.surface")
  , ("uncons","examples/surface/Uncons.surface")
  , ("sum","examples/surface/SumList.surface")
  , ("lastPair","examples/surface/LastPair.surface")
  , ("history","examples/surface/History.surface")
  ]

loadStep :: FilePath -> IO Compiled
loadStep file = do
  compiled <- compileFile file >>= either fail pure
  unless (null (cWarnings compiled)) (fail (unlines (cWarnings compiled)))
  pure compiled

-- Call a pass directly with synthetic trees and explicit work limits.
loadClient :: FilePath -> [String] -> IO Compiled
loadClient file source = do
  (modules,_) <- loadTyped file >>= either fail pure
  either fail pure $ do
    m <- parseTyped "Client.surface" (unlines source)
    (loaded,_) <- fromSources (M.insert "Client" m (ldSources modules)) "Client"
    compileLoaded loaded

text :: String -> Val
text = listV . map (N . fromIntegral . ord)

request :: String -> Val
request = pairV (N 1) . text

record :: Pos -> Natural -> Val -> Val
record (Pos _ l c) k payload =
  pairV (N (fromIntegral l)) (pairV (N (fromIntegral c)) (pairV (N k) payload))

boundary :: Val -> Val -> Val
boundary state input =
  pairV (pairV (N (nodeCount state)) (N (nodeCount input))) (pairV state input)

runBoth :: Compiled -> String -> Val -> IO Val
runBoth compiled label input = do
  let arg = boundary (N 3) input
      actual = evalWith True (cStep compiled) arg
  ir <- either fail pure (interp (cIR compiled) arg)
  unless (ir == actual) (fail (label ++ " disagrees in the interpreter"))
  unless (not (isZero actual) && isZero (fstV actual)) (fail (label ++ " expected a zero state"))
  pure (sndV actual)

verify :: Compiled -> String -> Val -> Natural -> Val -> IO ()
verify compiled label input status records = do
  actual <- runBoth compiled label input
  let expected = pairV (N status) records
  unless (actual == expected) (fail (label ++ " got " ++ showVal actual ++ " expected " ++ showVal expected))

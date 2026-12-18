-- Shared single-file protocol for the self-hosted front-end tests.
module StepChecks (exampleSources, stagedArithmetic, flippedFold, shadowedProjections, projectedTails, guardedTails, checkedTails,
                   loadStep, loadClient, request, text, record, boundary, runBoth, verify) where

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

-- The seed infers this type but fails during specialization. Exercise the
-- original source in the bootstrap, including its digits translator.
stagedArithmetic :: String
stagedArithmetic = "step (_, (s,i)) = let adjust = (if fewerChildren s i then extendTree else trimTree) s in (s,adjust i)"

-- The callback is fixed before the traversal starts. Every two flips
-- cancel, even at depths the seed once mistook for recursive growth.
flippedFold :: Int -> String
flippedFold n = "step (_, (s,i)) = (s,foldl " ++ concat (replicate n "(flip ") ++
                "trimTree" ++ replicate n ')' ++ " s (forest i))"

-- The local operation must not capture the list projection.
shadowedProjections :: [String]
shadowedProjections =
  [ "step (_, (s,i)) = let fst = trimTree s in (fst i,firstOrLeaf (forest i))"
  , "step (_, (s,i)) = let snd = trimTree s in (snd i,PackFix (tailOrEmpty (forest i)))" ]

-- Exercise descent through the original list in both parameter positions.
projectedTails :: [String]
projectedTails =
  [ "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; rest -> f (tailOrEmpty xs) (extendTree a (firstOrLeaf rest))"
  , "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; _ -> f (tailOrEmpty xs) (extendTree a (firstOrLeaf xs))"
  , "step (_, (s,i)) = (s,f s (forest i))\nf a xs = case xs of x:_ -> f (trimTree a x) (tailOrEmpty xs); [] -> a" ]

-- Vary both the polarity of the test and the position of the list.
guardedTails :: [String]
guardedTails =
  [ prefix ++ guard
  | (prefix,next) <-
      [ ("step (_, (s,i)) = (s,f (forest i) s)\nf xs a = ",
         "f (tailOrEmpty xs) (extendTree a (firstOrLeaf xs))")
      , ("step (_, (s,i)) = (s,f s (forest i))\nf a xs = ",
         "f (trimTree a (firstOrLeaf xs)) (tailOrEmpty xs)") ]
  , guard <- ["if nonempty xs then " ++ next ++ " else a","if null xs then a else " ++ next] ]

-- The seed loses the structural descent through tail's own pattern.
-- Compare with the same loop using total projections under the guard.
checkedTails :: [(String,String)]
checkedTails =
  [ (walk "head" "tail",walk "firstOrLeaf" "tailOrEmpty")
  | walk <- [ \h t -> "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = if nonempty xs then f (" ++ t ++ " xs) (extendTree a (" ++ h ++ " xs)) else a"
            , \h t -> "step (_, (s,i)) = (s,f s (forest i))\nf a xs = if null xs then a else f (trimTree a (" ++ h ++ " xs)) (" ++ t ++ " xs)"
            , \h t -> "step (_, (s,i)) = (s,f (forest i) s)\nf xs a = case xs of [] -> a; _ -> f (" ++ t ++ " xs) (extendTree a (" ++ h ++ " xs))" ] ]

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
  , ("nestedLet","test/cases/ok_nested_let.surface")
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

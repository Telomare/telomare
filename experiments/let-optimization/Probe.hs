-- Measure binding elimination on the actual main body produced by lowering.
module Main (main) where

import Control.Exception (evaluate)
import Control.Monad (forM_, unless)
import qualified Data.Map as M
import GHC.Stats (allocated_bytes, getRTSStats, getRTSStatsEnabled)
import System.CPUTime (getCPUTime)
import System.Environment (getArgs)
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)
import System.Mem (performGC)
import Text.Printf (printf)

import Core.Build (E(..), optE)
import Surface.Compile (Compiled(cBody), compileFile, compileLoaded, fromSources)
import Surface.Parser (parseTyped)
import Surface.Traversal (Body(..))

-- Force only the open expression. An Ap refers to a closed Core term
-- that optE does not inspect. Do not time compilation of the callees.
data Size = Size !Int !Int deriving Show

size :: E -> Size
size expr = case expr of
  V _ -> leaf
  Z -> leaf
  Fs x -> unary x
  Sn x -> unary x
  Ap _ x -> unary x
  a :& b -> binary False a b
  Let _ a b -> binary True a b
  IfZ p a b -> ternary p a b
  Loop n x (_,h) -> ternary n x h
  where
    leaf = Size 1 0
    unary x = case size x of Size n d -> Size (n+1) d
    binary binding x y = case (size x,size y) of
      (Size m d,Size n e) -> Size (1+m+n) (max d (e + fromEnum binding))
    ternary x y z = case (size x,binary False y z) of
      (Size m d,Size n e) -> Size (m+n) (max d e)

chain :: Int -> Either String Compiled
chain n = do
  let src = "step (_, (s,i)) = (s," ++ concat (replicate n "extendTree s (") ++ "i" ++ replicate n ')' ++ ")"
  m <- parseTyped "Chain.surface" src
  (loaded,_) <- fromSources (M.singleton "Chain" m) "Chain"
  compileLoaded loaded

measure :: String -> Compiled -> IO ()
measure label c = do
  let Body _ body = cBody c
  before <- evaluate (size body)
  putStrLn (label ++ " input " ++ show before)
  performGC
  initial <- getRTSStats
  start <- getCPUTime
  after <- evaluate (size (optE body))
  stop <- getCPUTime
  performGC
  final <- getRTSStats
  printf "%s output %s, %.4f CPU seconds, %d bytes allocated\n" label (show after)
    (fromIntegral (stop-start) / 1e12 :: Double) (allocated_bytes final - allocated_bytes initial)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  enabled <- getRTSStatsEnabled
  unless enabled (fail "run with +RTS -T")
  paths <- getArgs
  if null paths
    then forM_ [1000,2000,4000,8000] $ \n -> either fail (measure (show n)) (chain n)
    else forM_ paths $ \path -> compileFile path >>= either fail (measure path)

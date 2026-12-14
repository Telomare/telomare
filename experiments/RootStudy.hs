module RootStudy where

import Control.Monad (forM_,unless)
import Core.Cost
import Core.Eval
import Core.Library
import Core.Report hiding (Branch)
import Core.Value
import Data.List (intercalate)
import GraphIR
import LifetimeChecks (stress, poison, poisonChecks)
import qualified Main as B
import RootMaps hiding (Repeat)
import System.IO

study :: String -> Code -> Val -> Int -> IO ()
study label code x interval = do
  let graph = lower Branch code
      expected = run code x
  unless (valid graph) (fail label)
  forM_ [("reuse",Reuse,Full),("edges",Edges,Full),("clear",Eager,Full),
         ("maps",Reuse,Precise)] $ \(name,layout,policy) -> do
    let p = program (lastUse layout graph)
        (sites,entries,unique) = mapStats p
        width = (frameSize (lastUse layout graph)+7) `div` 8
        (y,Stats a b c d e) = executeGC policy interval p x
    unless (y == expected) (fail (show (label,name)))
    cpu <- if interval == 256 then head <$> B.bench x (fst . executeGC policy interval p) else pure ""
    putStrLn (intercalate "," ([label,name] ++ map show [interval,sites,entries,a,b,c,d,e,unique,width] ++ [cpu]))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  poisonChecks
  putStrLn "case,policy,interval,sites,map_entries,allocated,peak_cells,max_survivors,collections,roots_examined,unique_maps,bitmap_bytes,cpu_ns"
  forM_ ["chain","stale","taken","skipped","early","loop"] $ \name -> do
    let (t,x) = stress 100000 name
    study name (compile True t) x 16384
  forM_ (drop 2 B.cases) $ \(name,build,input,_) -> do
    t <- build
    let n = case name of
          "reverse" -> 64
          "sum" -> 32
          "gcd" -> 8
          _ -> 7
        x = B.boundary (input n)
    poison (compile True t) [x]
    forM_ [Reference,Digits] $ \m -> do
      let cost schema = compile True (predictionTerm (predictorFor m schema t))
      study (name ++ "-" ++ modelName m) (cost Standard) x 256
      let p = program (lastUse Reuse (lower Branch (cost WithAllocation)))
          v = B.boundary (input 3)
      unless (fst (executeGC Poison 1 p v) == run (cost WithAllocation) v) (fail name)

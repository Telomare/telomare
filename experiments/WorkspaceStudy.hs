module WorkspaceStudy where

import Arena
import MachineChecks (build)
import Control.Monad (forM_,unless)
import Core.Cost
import Core.Eval
import Core.Library
import Core.Report hiding (layout)
import Core.Value
import Data.Bits
import Data.List (intercalate)
import qualified Main as B
import System.IO

import ScratchChecks (checks)

-- A zero-width success indicates the direct word path. This searches for
-- the smallest accepted bank width for a particular plan and boundary.
study :: String -> Code -> Val -> Int -> IO ()
study name code x cells = do
  let plan = build code
      evalW k = fst . executeWithScratch OnFull cells k plan
      expected = run code x
      findWidth lo hi
        | lo == hi = pure lo
        | otherwise = do
            let m = lo+(hi-lo) `div` 2
            case evalW m x of
              Left ScratchExhausted -> findWidth (m+1) hi
              Right y | y == expected -> findWidth lo m
              _ -> fail name
  k <- findWidth 0 (defaultWords cells)
  unless (evalW k x == Right expected && evalW (defaultWords cells) x == Right expected &&
          (k == 0 || evalW (k-1) x == Left ScratchExhausted)) (fail name)
  small <- B.bench x (evalW k)
  large <- B.bench x (evalW (defaultWords cells))
  putStrLn (intercalate "," ([name] ++ map show [cells,k,k*32,defaultWords cells*32] ++ small ++ large))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  checks
  putStrLn "case,cells,min_words_per_bank,min_bytes,default_bytes,min_ns,min_host_bytes,default_ns,default_host_bytes"
  forM_ [64,128,512,1024,4096] $ \bits -> do
    let x = bit bits-1
        y = bit (bits `div` 2)+3
        limit = 8+4*(bits `div` 64)
    forM_ allPrims $ \p -> study (show p ++ "-" ++ show bits)
      (compile True (primTerm p)) (pairV (N x) (N y)) limit
  forM_ (drop 2 B.cases) $ \(name,source,input,_) -> do
    t <- source
    let size = case name of
          "reverse" -> 64
          "sum" -> 32
          "gcd" -> 8
          _ -> 7
        v = B.boundary (input size)
    forM_ [Reference,Digits] $ \m -> do
      let c = compile True (predictionTerm (predictorFor m Standard t))
      study (name ++ "-" ++ modelName m) c v 512

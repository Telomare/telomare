module TerminalStudy where

import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Planner as Planner
import qualified OriginalBlock as Original
import AdmissionStudy (check)
import Control.Monad
import Core.Library
import Core.Term
import Core.Value
import Data.Bits (bit)
import Data.List (nub)
import DispatchFamilies (families)
import HybridAdmissionStudy (study,Path(Native))
import qualified BlockPrediction as P
import System.IO

-- The selector is independent of the wide value. Different leaves
-- can return the same value with distinct staging descriptions.
targeted :: [(String,[Term],[Val])]
targeted =
  [ ("terminal", [cond Fst a b | a <- leaves, b <- leaves, a /= b],inputs)
  , ("deep", [cond Fst (cond (Snd >>> Fst) a b) (cond (Snd >>> Fst) b a)
                | a <- leaves,b <- leaves,a /= b],inputs)
  , ("after-join",[cond Fst a b >>> f | a <- leaves, b <- leaves, a /= b,
                    f <- [Fst,Snd,Pair Snd Fst]],inputs)
  , ("loop-exit",[Repeat (Pair flag change) | flag <- [Zero,one],
                  change <- [Id,Pair Fst Snd,Pair one Id,cond Fst Id (Pair one Snd)]],
                  [pairV (N k) v | k <- [0,1,3],v <- wide]) ]
  where
    x = Snd >>> Snd
    leaves = [x,Pair one (x >>> Snd),Pair x x,x >>> divmodT]
    wide = [pairV (N 1) (N (bit k)) | k <- [63,128]]
    inputs = [pairV a (pairV b v) | a <- [zeroV,N 1],b <- [zeroV,N 1],v <- wide]

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  putStrLn "case,route,work,space,stepTicks,nativeFuel,fallbackTicks,coreOnlyTicks,nativePeak,predictionBytes"
  forM_ (targeted ++ families) $ \(label,terms,inputs) ->
    forM_ (zip [1::Int ..] (nub terms)) $ \(j,body) -> do
      let step = Snd >>> Snd >>> body
          graph = G.lower G.Branch (compile True step)
      Right plan <- pure (P.staging graph)
      Right expected <- pure (Original.accounting graph)
      check (label ++ " changed core term") (P.accounting graph == Right expected)
      check (label ++ " extracted core term") (Planner.accounting graph == expected)
      check (label ++ " extracted stages") (Planner.staging graph == plan)
      let tag = case plan of
            P.Child -> "child"
            P.Whole -> "whole"
            P.Fork{} -> "fork"
      study Native (label ++ "/" ++ tag ++ "/" ++ show j) step inputs

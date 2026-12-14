-- Compare syntax and per-path storage choices before running any records.
module PlannerStudy where

import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Planner as P
import qualified BlockPrediction as Original
import Control.Monad (forM_,unless)
import Core.Library (compile)
import Core.Term
import Data.List (nub)
import DispatchFamilies (families)
import PredictionCases (cases)
import System.IO

comparePlan :: String -> Term -> IO ()
comparePlan name term = do
  let graph = G.lower G.Branch (compile True term)
      stage = P.staging graph
      expected = Original.staging graph
  unless (expected == Right stage) $
    fail (show (name,term,expected,stage))
  unless (Original.accounting graph == Right (P.accounting graph)) $
    fail ("changed requirements term " ++ show (name,term))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  putStrLn "family,programs"
  cases $ \name term _ -> do
    comparePlan name term
    putStrLn (name ++ ",1")
  forM_ families $ \(name,terms,_) -> do
    let ts = nub terms
    forM_ ts $ \t -> comparePlan name (Snd >>> Snd >>> t)
    putStrLn (name ++ "," ++ show (length ts))

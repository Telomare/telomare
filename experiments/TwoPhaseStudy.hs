module Main where

import Control.Monad (forM_, unless, foldM)
import Data.List (intercalate, isPrefixOf, isSuffixOf, sort)
import System.Directory (listDirectory)
import System.IO (hPutStrLn, stderr)
import qualified Backend.Arena as A
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Machine as M
import Core.Cost
import Core.Eval
import Core.Library (compile)
import Core.Report
import Core.Term
import Core.Value
import Surface.Compile
import Surface.Prove (prove)
import qualified BaselineLower as Baseline

load :: FilePath -> IO (Term, Term)
load path = do
  c <- compileFile path >>= either fail pure
  let (_,linear) = prove (cIR c)
  (baseline,_) <- either fail pure (Baseline.lower linear (cErased c))
  pure (baseline,cStep c)

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

arena :: Term -> Val -> Val
arena t x = either (error . show) id result
  where
    flat = M.flatten (M.prepare (G.lower G.Branch (compile True t)))
    ((result,_),_) = M.executeFlat M.OnFull 16384 (M.defaultWords 16384) (M.fuelSlots flat) flat x

check :: Term -> Term -> Val -> Val -> IO Val
check a b s i = do
  let x = boundary s i
      y = evalWith True a x
  unless (all (==y) [evalWith True b x,arena a x,arena b x]) (fail (show (s,i,y)))
  pure (fstV y)

sample :: String -> String -> Term -> [Val] -> IO ()
sample name variant t inputs = do
  (_,forecast) <- either (fail . show) pure (A.prepareForecast t)
  let predictorD = predictorFor Digits Standard t
      predict = preparePredictor predictorD
      portable = measureTime Digits (predictionTerm predictorD)
  forM_ inputs $ \i -> do
    let x = boundary zeroV i
        stats = forecast zeroV i
        (out,Cost work space) = measure Digits t x
        report = predict x
        covers k v = maybe False (>=k) (asNat v)
        (portableReport,Cost predictionTime _) = portable x
    unless (report == portableReport && out == eval t x && covers work (fstV report) && covers space (sndV report))
      (fail (show (name,i,work,space,report)))
    putStrLn (intercalate "," ([name,variant] ++ map show
      [spineLen i,A.dispatchInstructions stats,A.dispatchWork stats,A.freshCells stats,
       work,space] ++ [showVal (fstV report),showVal (sndV report),show (termSize t),show predictionTime]))

trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV l r | k <- [0..n-1], l <- trees k, r <- trees (n-k-1)]

small :: [Val]
small = concatMap trees [0..5]

main :: IO ()
main = do
  files <- sort . filter (\f -> "ok_" `isPrefixOf` f && ".surface" `isSuffixOf` f) <$> listDirectory "test/cases"
  forM_ files $ \f -> do
    let path = "test/cases/" ++ f
        prefix = "-- input: "
    (a,b) <- load path
    inputs <- readFile path >>= mapM (either fail pure . parseVal . drop (length prefix))
      . filter (isPrefixOf prefix) . lines
    _ <- foldM (check a b) zeroV inputs
    unless (a == b) $ forM_ [zeroV,pairV (N 2) (N 1)] $ \s ->
      mapM_ (check a b s) small
    hPutStrLn stderr (unwords [f,show (a /= b),show (length inputs)])
  putStrLn "program,variant,length,instructions,dispatchWork,freshCells,digitsTime,digitsSpace,boundTime,boundSpace,termNodes,predictionTime"
  forM_ [("sum","examples/sumlist.surface"),("map","test/cases/ok_induct_map_length.surface"),
         ("hof","test/cases/ok_hof.surface")] $ \(name,path) -> do
    (a,b) <- load path
    unless (a /= b) (fail ("no change in " ++ path))
    forM_ [("mixed",cycle (map N [1,2,3,4])),("zero",repeat zeroV)] $ \(kind,heads) -> do
      let inputs = [listV (take n heads) | n <- [0,1,8,32,128]]
      mapM_ (check a b zeroV) inputs
      sample (name ++ "-" ++ kind) "current" a inputs
      sample (name ++ "-" ++ kind) "split" b inputs

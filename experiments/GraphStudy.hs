module GraphStudy where

import Control.Monad (forM_,unless)
import Core.Cost
import Core.Eval
import Core.Library
import Core.Report hiding (Branch)
import Core.Term
import Core.Value
import Data.List (intercalate)
import GraphIR
import qualified Main as B
import System.IO

stats :: Code -> [Int]
stats c = case c of
  KSeq cs -> foldl' add [0,0,0,0,0] (map stats cs)
  KRepeat h -> add [1,0,0,1,0] (stats h)
  KPair a b -> add [1,1,0,0,0] (add (stats a) (stats b))
  KFst -> [1,0,1,0,0]
  KSnd -> [1,0,1,0,0]
  _ -> [1,0,0,0,0]
  where add = zipWith (+)

study :: String -> String -> Code -> Val -> [Val] -> IO ()
study label kind c x xs = do
  let baseline = run c
      basic = lower Basic c
      branch = lower Branch c
      compact = packed branch
  unless (valid basic && valid branch) (fail ("invalid graph " ++ label))
  forM_ [("core",stats c,0,baseline),("basic",counts basic,frameSize basic,execute basic),
         ("branch",counts branch,frameSize branch,execute branch),
         ("packed",counts compact,frameSize compact,execute compact)] $ \(variant,ns,slots,f) -> do
    forM_ (x:xs) $ \v -> unless (f v == baseline v) (fail (show (label,kind,variant,v)))
    timings <- B.bench x f
    putStrLn (intercalate "," ([label,kind,variant] ++ map show ns ++ [show slots] ++ timings))

tests :: IO ()
tests = do
  let small = map N [0..3]
      values = map N [0..7] ++ [pairV a b | a <- drop 1 small,b <- small]
      atoms = [Zero,Id,Fst,Snd,one,swap,Pair Fst Snd,Repeat Id]
      terms = atoms ++ [op a b | a <- atoms,b <- atoms,
        op <- [Pair,Comp,\p q -> cond p q swap,\p q -> Repeat (Pair p q),
               \p q -> Pair p q >>> Pair Fst Fst]]
        ++ map primTerm allPrims
  forM_ terms $ \t -> forM_ [True,False] $ \fast -> do
    let c = compile fast t
    forM_ [Basic,Branch] $ \m -> do
      let g = lower m c
          f = execute g
      unless (valid g) (fail (show t))
      forM_ values $ \v -> unless (f v == eval t v && execute (packed g) v == f v) (fail (show (t,v)))
  hPutStrLn stderr ("Small comparisons passed: " ++ show (length terms * length values * 8))

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  tests
  putStrLn "case,kind,variant,instructions,pairs,projections,loops,choices,slots,ns,bytes"
  forM_ B.cases $ \(name,build,input,_) -> do
    t <- build
    let size = case name of
          "reverse" -> 64
          "sum" -> 32
          "gcd" -> 8
          "fib" -> 7
          _ -> 32
        x = B.boundary (input size)
        xs = map (B.boundary . input) [0,1,3]
    study name "step" (compile True t) x xs
    forM_ [Reference,Digits] $ \m -> do
      let p = predictorFor m Standard t
      study name (modelName m) (compile True (predictionTerm p)) x xs
      let prepared = preparePredictor p
      timings <- B.bench x prepared
      putStrLn (intercalate "," ([name,modelName m,"prepared"] ++ replicate 6 "" ++ timings))
      let extended = predictorFor m WithAllocation t
          graph = lower Branch (compile True (predictionTerm extended))
          predictGraph = execute (packed graph)
          expected = preparePredictor extended
      unless (valid graph) (fail name)
      forM_ (x:xs) $ \v -> unless (predictGraph v == expected v) (fail (show (name,m,v)))

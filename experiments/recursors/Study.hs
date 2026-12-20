module Main (main) where

import Control.Monad (forM_, replicateM, unless, when)
import qualified Data.IntMap as IM
import Data.List (find)
import qualified Data.Map as M
import System.Environment (getArgs)
import System.IO (BufferMode(..), hSetBuffering, stdout)

import Core.Value
import Surface.Compile (checkFile)
import Surface.Elab (elaborate)
import Surface.IR
import Surface.Linear (lconst, ladd, lscale, lvar, lsubst)
import Surface.Parser (parseModule)
import Surface.Prelude (kernelSource)
import qualified Surface.Transition as T
import qualified Interpreter as I
import qualified Probe as P

import Compare
import Execute
import Lengths
import Recursor

-- The raw kernel lets us study invalid contracts without first asking
-- the seed to accept them as interfaces. Never run the unbounded cases.
example :: [String] -> String -> Either String Program
example defs expr = do
  pre <- parseModule "<prelude>" kernelSource
  m <- parseModule "Cases.surface" (unlines (defs ++ ["step (_, (s,i)) = (s," ++ expr ++ ")"]))
  fst <$> elaborate pre (M.singleton "Cases" m) "Cases"

examples :: IO ()
examples = do
  let good = [True,True,True]
      bad = [False,False,False]
      sample base = ["nonempty [] = 0","nonempty (_:xs) = 1",
                     "f xs ensures \\r -> r || nonempty xs","f [] = " ++ base,"f (x:xs) = x && f xs"]
      cases =
        [ ("sample",sample "1","f i",good)
        , ("bad base",sample "0","f i",bad)
        , ("bad step",["f [] = 0","f (_:xs) = (f xs :: (\\r -> 0))"],"f i",bad)
        , ("repeat",["f [] = 0","f (_:xs) = (f xs :: (\\r -> r == f xs))"],"f i",[True,False,True])
        , ("known base",["f [] = 7","f (_:xs) = if xs then f xs else (f xs :: (\\r -> r == 7))"],
                         "f i",[True,False,False])
        , ("state",["f n [] = n","f n (_:xs) = f (n+2) xs"],"f 1 i",good)
        , ("different states",["f n [] = n","f n (_:xs) = (f n xs :: (\\r -> r == f (n+1) xs))"],
                               "f 1 i",bad)
        , ("capture",["f ys [] = ys","f ys (x:xs) = x:f ys xs"],"f s i",good)
        , ("empty tail",["f [] = 0","f (_:xs) = if xs then f xs else f []"],"f i",good)
        , ("countdown",["f n decreasing n","f 0 = 0","f n = 2 + f (n-1)"],"f i",good)
        , ("bad measure",["f n decreasing 0","f 0 = 0","f n = 2 + f (n-1)"],"f i",bad)
        , ("two tails",["f (_:_:xs) = f xs","f _ = 0"],"f i",[])
        , ("wrong tail",["f [] = 0","f (_:xs) = if xs then f [] else f xs"],"f i",[])
        , ("proof cycle",["f [] = 0","f xs = (1 :: (\\r -> if f xs then 1 else 1))"],"f i",[])
        , ("zero cycle",["f [] = f []","f (_:xs) = f xs"],"f i",[])
        , ("mutual",["f [] = 0","f (_:xs) = g xs","g [] = 0","g (_:xs) = f xs"],"f i",[]) ]
  forM_ cases $ \(label,defs,expr,expected) -> do
    p <- either fail pure (example defs expr)
    let fs = progInsts p
        cx = P.context fs (T.bodyGroups fs) (progInsts (eraseProgram p))
    f <- maybe (fail ("missing f in " ++ label)) pure (find ((=="f") . instName) (IM.elems fs))
    let i = instId f
        b = instBody f
    case IM.lookup i (schemes p) of
      Nothing -> do
        unless (null expected) (fail (label ++ " missed"))
        putStrLn (label ++ " outside fragment")
      Just rec -> do
        let answers = map (direct cx f) [b,baseline i b,abstractCases f rec]
        putStrLn (label ++ " " ++ show answers)
        unless (answers == expected) (fail label)
        when (label == "state") $
          unless (equation f rec == Just (ladd (lvar 0) (lscale 2 (lvar 1)))) (fail "state equation")
        compareRuns label (expected == bad) p f rec

compareRuns :: String -> Bool -> Program -> Inst -> Rec -> IO ()
compareRuns label expectFailure p f rec = do
  let inputs = map listV (concatMap (\n -> replicateM n [N 0,N 1]) [0..4])
      outcome = either (const Nothing) Just
      test args =
        let env = M.fromList (zip (instParams f) args)
        in (args,outcome (I.block p (instId f) env (instBody f)),outcome (execute p f rec args))
      results = map test (replicateM (length (instParams f)) inputs)
  unless (any (\(_,v,_) -> v == Nothing) results == expectFailure) (fail (label ++ " control"))
  forM_ results $ \(args,ref,actual) -> do
    unless (actual == ref) (fail (show (label,args,ref,actual)))
    case (equation f rec,actual) of
      (Just eq,Just v) -> do
        let size j = Just (lconst (toInteger (spineLen (args !! j))))
        unless (lsubst size eq == Just (lconst (toInteger (spineLen v)))) (fail (label ++ " length"))
      _ -> pure ()

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  examples
  files <- getArgs
  forM_ files $ \file -> checkFile file >>= either fail (const (pure ()))

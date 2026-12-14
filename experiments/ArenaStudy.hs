module ArenaStudy where

import Control.Monad (forM_,unless)
import Core.Cost
import Core.Eval
import Core.Library
import Core.Report hiding (layout)
import Core.Text (parseTerm)
import Core.Value
import Data.List (intercalate)
import MachineChecks (build, tests)
import Arena
import LifetimeChecks (stress)
import qualified Main as B
import System.IO
import System.Environment (getArgs)
import System.Exit (die)
import Text.Read (readMaybe)

measurePlan :: String -> Code -> Val -> [Int] -> Bool -> IO ()
measurePlan name c x limits timed = do
  let plan = build c
      Layout slots sites distinct bits ids = layout plan
      expected = run c x
  forM_ limits $ \n -> do
    let f = execute OnFull n plan
        (y,Stats pairs limbs high runs marked swept depth) = f x
    unless (y == Right expected && high <= n && depth <= n && swept == n*runs)
      (fail (show (name,n,y)))
    cpu <- if timed then head <$> B.bench x (fst . f) else pure ""
    putStrLn (intercalate "," ([name] ++ map show [n,slots,sites,distinct,bits,ids,
      pairs,limbs,high,runs,marked,swept,depth] ++ [cpu]))

study :: IO ()
study = do
  hSetBuffering stdout LineBuffering
  tests
  putStrLn "case,capacity,slots,sites,distinct,bitmap_bytes,index_bytes,pairs,limbs,peak_cells,collections,marked,swept,max_pending,cpu_ns"
  forM_ ["chain","stale","taken","skipped","early","loop"] $ \name -> do
    let (t,x) = stress 100000 name
    measurePlan name (compile True t) x [120000] False
  let huge = 2^(4096::Int)
  measurePlan "multiply" (compile True mulT) (pairV (N huge) (N huge)) [260] False
  forM_ (drop 2 B.cases) $ \(name,source,input,_) -> do
    t <- source
    let size = case name of
          "reverse" -> 64
          "sum" -> 32
          "gcd" -> 8
          _ -> 7
        x = B.boundary (input size)
    measurePlan (name ++ "-step") (compile True t) x [512] True
    forM_ [Reference,Digits] $ \m -> do
      let predictor schema = compile True (predictionTerm (predictorFor m schema t))
      measurePlan (name ++ "-" ++ modelName m) (predictor Standard) x [512,2048,8192] True
      let ext = predictor WithAllocation
          v = B.boundary (input 3)
      unless (fst (execute EveryAllocation 512 (build ext) v) == Right (run ext v)) (fail name)

main :: IO ()
main = do
  args <- getArgs
  case args of
    [] -> study
    ["eval",raw,path,value] -> evalFile raw Nothing path value Nothing
    ["eval",raw,path,value,width] -> evalFile raw (Just width) path value Nothing
    ["eval-flat",raw,path,value,width,limit] -> evalFile raw (Just width) path value (Just limit)
    _ -> die "Usage: run-arena-study.sh [eval CELLS FILE.core VALUE [WORDS_PER_BANK] | eval-flat CELLS FILE.core VALUE WORDS_PER_BANK FUEL_SLOTS]"
  where
    count raw divisor = case readMaybe raw :: Maybe Integer of
      Just k | k >= 0 && k <= toInteger (maxBound :: Int) `div` divisor -> pure (fromInteger k)
      _ -> die "Expected an addressable nonnegative capacity"
    evalFile raw width path value control = do
      n <- count raw 8
      wordsPerBank <- maybe (pure (defaultWords n)) (flip count 32) width
      term <- readFile path >>= either die pure . parseTerm
      x <- either die pure (parseVal value)
      let p = build (compile True term)
      (result,s) <- case control of
        Nothing -> pure (executeWithScratch OnFull n wordsPerBank p x)
        Just rawLimit -> do
          limit <- count rawLimit 8
          let flat = flatten p
              (answer,peak) = executeFlat OnFull n wordsPerBank limit flat x
          hPutStrLn stderr ("Fuel slots required " ++ show (fuelSlots flat) ++ ", observed " ++ show peak)
          pure answer
      hPrint stderr (layout p)
      hPutStrLn stderr ("Scratch bytes " ++ show (32*toInteger wordsPerBank))
      hPrint stderr s
      either (die . show) (putStrLn . showVal) result

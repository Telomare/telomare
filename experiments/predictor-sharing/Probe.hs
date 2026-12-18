-- Run each stage in a fresh process so a later consumer cannot retain
-- the entire cost program during an earlier measurement.
module Main (main) where

import Core.Cost (Model(Digits))
import Core.Report
import Core.Term (termSize)
import Core.Text (dagSize, parseTerm)
import System.Environment (getArgs)
import System.Exit (die)
import System.IO (BufferMode(LineBuffering), hSetBuffering, stdout)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  args <- getArgs
  case args of
    [mode,path] -> do
      step <- readFile path >>= either die pure . parseTerm
      putStrLn ("Step nodes " ++ show (termSize step) ++ ", distinct " ++ show (dagSize step))
      let p = predictor Digits Standard step
          result = predictionTerm p
          count t = putStrLn ("Tree nodes " ++ show (termSize t))
      case mode of
        "step" -> count step
        "translate" -> count (reportTerm Digits Standard step)
        "simplify" -> count result
        "print" -> do
          count result
          putStrLn ("Printed characters " ++ show (length (printPredictor p)))
          putStrLn ("Distinct nodes " ++ show (dagSize result))
        _ -> usage
    _ -> usage
  where
    usage = die "usage: Probe (step|translate|simplify|print) FILE.core"

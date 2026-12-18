-- Compare the step without paying for a large, unused predictor.
module Emit (main) where

import Core.Text (printTerm)
import Surface.Compile (cStep, compileFile)
import System.Environment (getArgs)

main :: IO ()
main = do
  [file] <- getArgs
  program <- compileFile file >>= either fail pure
  putStr (printTerm "step" (cStep program))

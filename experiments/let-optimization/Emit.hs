-- Run in separate processes against the baseline and integrated lowerers.
module Main (main) where

import Control.Monad (forM_)
import Core.Text (printTerm)
import Surface.Compile (compileFile, cStep, cWarnings)
import System.Environment (getArgs)
import System.FilePath ((</>), takeBaseName)

main :: IO ()
main = do
  (out:paths) <- getArgs
  forM_ paths $ \path -> do
    result <- compileFile path
    let file = out </> takeBaseName path
    case result of
      Left err -> writeFile (file ++ ".error") err
      Right c -> do
        writeFile (file ++ ".warnings") (unlines (cWarnings c))
        writeFile (file ++ ".core") (printTerm "step" (cStep c))

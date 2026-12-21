-- Print bootstrap Core from stdin or first-order code from a file bundle.
module Main (main) where

import System.Environment (getArgs)
import System.Directory (doesFileExist)
import System.FilePath (takeBaseName, takeDirectory, takeExtension)
import FrontReply (decodeProgram)
import SourceBundle (readSources, bundle, libraryFiles)
import Surface.IR (ppProgram)
import System.Exit (die)
import Core.Eval (evalWith)
import Core.Text (printTerm)
import Core.Value
import CoreReply (decodeDigits, decodeStep)
import StepChecks (boundary, loadStep, request)
import Surface.Compile (cErased, cStep)
import Surface.Interp (interp)

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["--ir",file] -> do
      exists <- doesFileExist file
      if exists && takeExtension file == ".surface" then pure ()
        else die ("expected an existing .surface file, got " ++ file)
      files <- readSources (takeDirectory file)
      compiler <- loadStep "self-host/FrontMain.surface"
      let input = bundle (takeBaseName file) files libraryFiles
      output <- either die pure (interp (cErased compiler) (boundary zeroV input))
      if isZero output || not (isZero (fstV output))
        then die "invalid compiler state"
        else either die (putStr . ppProgram) (decodeProgram (sndV output))
    _ -> single args

single :: [String] -> IO ()
single args = do
  (path,decode,render) <- case args of
    [] -> pure ("self-host/CoreMain.surface",decodeStep,printTerm "step")
    ["--digits"] -> pure ("self-host/ReportMain.surface",decodeDigits,
                          ("-- newlang-cost 1 digits standard\n" ++) . printTerm "cost")
    _ -> die "usage: Bootstrap.hs [--digits | --ir FILE]"
  compiler <- loadStep path
  src <- getContents
  let result = evalWith True (cStep compiler) (boundary zeroV (request src))
  if isZero result || not (isZero (fstV result))
    then die "invalid compiler state"
    else either die (putStr . render) (decode (sndV result))

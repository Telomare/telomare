-- Run a seed-built or previously emitted compiler on a source bundle.
module Main (main) where

import System.Environment (getArgs)
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath (takeBaseName, takeDirectory, takeExtension, (</>))
import FrontReply (decodeProgram)
import SourceBundle (diagnostic, readSources, bundle, libraryFiles)
import Surface.IR (ppProgram)
import System.Exit (die)
import Core.Eval (evalWith)
import Core.Text (parseTermAt, printTerm)
import Core.Content (termId)
import Core.Term (Term)
import Core.Value
import CoreReply (decodeBuild, decodeDigits, decodeStep)
import StepChecks (boundary, loadStep, request)
import Surface.Compile (cErased, cStep)
import Surface.Interp (interp)

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["--build",file,out] -> do
      compiler <- loadStep "self-host/BuildMain.surface"
      build (cStep compiler) file out
    ["--compiler",path,"--build",file,out] -> do
      compiler <- readFile path >>= either die pure . parseTermAt path
      build compiler file out
    ["--ir",file] -> do
      input <- sources file
      compiler <- loadStep "self-host/FrontMain.surface"
      output <- either die pure (interp (cErased compiler) (boundary zeroV input))
      if isZero output || not (isZero (fstV output))
        then die "invalid compiler state"
        else either die (putStr . ppProgram) (decodeProgram (sndV output))
    _ -> single args

sources :: FilePath -> IO Val
sources file = do
  exists <- doesFileExist file
  if exists && takeExtension file == ".surface" then pure ()
    else die ("expected an existing .surface file, got " ++ file)
  files <- readSources (takeDirectory file)
  pure (bundle (takeBaseName file) files libraryFiles)

build :: Term -> FilePath -> FilePath -> IO ()
build compiler file out = do
  input <- sources file
  let result = evalWith True compiler (boundary zeroV input)
      reply = sndV result
      base = out </> takeBaseName file
  if isZero result || not (isZero (fstV result)) then die "invalid compiler state"
    else if not (isZero (fstV reply)) then die (diagnostic reply)
    else do
      (program,clock) <- either die pure (decodeBuild reply)
      createDirectoryIfMissing True out
      writeFile (base ++ ".core") (printTerm "step" program)
      writeFile (base ++ ".cost.core") (digitsFile clock)
      putStrLn ("step " ++ show (termId program))
      putStrLn ("digits standard " ++ show (termId clock))

digitsFile :: Term -> String
digitsFile = ("-- newlang-cost 1 digits standard\n" ++) . printTerm "cost"

single :: [String] -> IO ()
single args = do
  (path,decode,render) <- case args of
    [] -> pure ("self-host/CoreMain.surface",decodeStep,printTerm "step")
    ["--digits"] -> pure ("self-host/ReportMain.surface",decodeDigits,digitsFile)
    _ -> die "usage: Bootstrap.hs [--digits | --ir FILE | [--compiler STEP.core] --build FILE DIR]"
  compiler <- loadStep path
  src <- getContents
  let result = evalWith True (cStep compiler) (boundary zeroV (request src))
  if isZero result || not (isZero (fstV result))
    then die "invalid compiler state"
    else either die (putStr . render) (decode (sndV result))

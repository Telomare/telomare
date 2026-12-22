-- Run a seed-built or previously emitted compiler on a source bundle.
module Main (main) where

import System.Environment (getArgs)
import System.Directory (createDirectoryIfMissing)
import System.FilePath (takeBaseName, (</>))
import FrontReply (decodeProgram)
import SourceBundle (bundle)
import CompilerHost (sources, digitsFile)
import qualified CompilerHost as Host
import Surface.IR (ppProgram)
import System.Exit (die)
import Core.Eval (evalWith)
import Core.Text (printTerm, renderedText)
import Core.Content (termId)
import Core.Value
import CoreReply (decodeDigits, decodeStep)
import StepChecks (boundary, loadStep, request)
import Surface.Compile (cErased, cStep)
import Surface.Interp (interp)

main :: IO ()
main = do
  args <- getArgs
  let run compiler ["--check",file] = compiler >>= \c -> Host.check c file >> putStrLn "ok"
      run compiler ["--build",file,out] = compiler >>= \c -> build c file out
      run _ _ = single args
      seed = Host.fromCore . cStep <$> loadStep "self-host/BuildMain.surface"
  case args of
    "--compiler":path:rest -> run (Host.load (Host.Selection path Nothing)) rest
    ["--ir",file] -> do
      input <- sources bundle file
      compiler <- loadStep "self-host/FrontMain.surface"
      output <- either die pure (interp (cErased compiler) (boundary zeroV input))
      if isZero output || not (isZero (fstV output))
        then die "invalid compiler state"
        else either die (putStr . ppProgram) (decodeProgram (sndV output))
    _ -> run seed args

build :: Host.Compiler -> FilePath -> FilePath -> IO ()
build compiler file out = do
  (program,clock) <- Host.build compiler file
  let base = out </> takeBaseName file
  createDirectoryIfMissing True out
  writeFile (base ++ ".core") (printTerm "step" program)
  writeFile (base ++ ".cost.core") (renderedText (digitsFile clock))
  putStrLn ("step " ++ show (termId program))
  putStrLn ("digits standard " ++ show (termId clock))

single :: [String] -> IO ()
single args = do
  (path,decode,render) <- case args of
    [] -> pure ("self-host/CoreMain.surface",decodeStep,printTerm "step")
    ["--digits"] -> pure ("self-host/ReportMain.surface",decodeDigits,renderedText . digitsFile)
    _ -> die "usage: Bootstrap.hs [--digits | --ir FILE | [--compiler PATH] (--check FILE | --build FILE DIR)]"
  compiler <- loadStep path
  src <- getContents
  let result = evalWith True (cStep compiler) (boundary zeroV (request src))
  if isZero result || not (isZero (fstV result))
    then die "invalid compiler state"
    else either die (putStr . render) (decode (sndV result))

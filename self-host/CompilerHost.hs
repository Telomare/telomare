-- Host adapter for the source-bundle protocol used by BuildMain.
module CompilerHost (load, sources, check, build, digitsFile) where

import System.Directory (doesFileExist)
import System.Exit (die)
import System.FilePath (takeBaseName, takeDirectory, takeExtension)
import Core.Eval (evalWith)
import Core.Selection (boundary)
import Core.Term (Term)
import Core.Text (Rendered(..), parseTermAt, renderTerm)
import Core.Value
import CoreReply (decodeBuild)
import SourceBundle (diagnostic, readSources, bundle, checkBundle, libraryFiles)

load :: FilePath -> IO Term
load path = readFile path >>= either die pure . parseTermAt path

sources :: (String -> [(String,String)] -> [(String,String)] -> Val) -> FilePath -> IO Val
sources requestFiles file = do
  exists <- doesFileExist file
  if exists && takeExtension file == ".surface" then pure ()
    else die ("expected an existing .surface file, got " ++ file)
  files <- readSources (takeDirectory file)
  pure (requestFiles (takeBaseName file) files libraryFiles)

runCompiler :: Term -> Val -> IO Val
runCompiler compiler input = do
  let result = evalWith True compiler (boundary zeroV input)
      reply = sndV result
  if isZero result || not (isZero (fstV result)) then die "invalid compiler state"
    else if not (isZero (fstV reply)) then die (diagnostic reply)
    else pure reply

check :: Term -> FilePath -> IO ()
check compiler file = do
  reply <- sources checkBundle file >>= runCompiler compiler
  if reply == pairV zeroV zeroV then pure () else die "invalid check reply"

build :: Term -> FilePath -> IO (Term,Term)
build compiler file = do
  reply <- sources bundle file >>= runCompiler compiler
  either die pure (decodeBuild reply)

-- Tag 9 carries a standard digits report. Do not treat this externally
-- supplied pair as a host-certified PredictedStep.
digitsFile :: Term -> Rendered
digitsFile clock = result { renderedText = "-- newlang-cost 1 digits standard\n" ++ renderedText result }
  where result = renderTerm "cost" clock

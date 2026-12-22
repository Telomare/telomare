-- Host adapter for the source-bundle protocol used by BuildMain.
module CompilerHost (Compiler, Selection(..), maxCells, load, fromCore, fromStep, sources, check, build, native, forecast, profile, time, digitsFile) where

import Control.Concurrent (forkFinally, killThread, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (bracket, finally, throwIO)
import qualified Data.ByteString.Char8 as B
import System.Directory (doesFileExist, executable, getPermissions, makeAbsolute)
import System.Exit (ExitCode(..), die)
import System.IO (hClose)
import System.IO.Error (catchIOError)
import System.Process (CreateProcess(..), StdStream(CreatePipe), proc, waitForProcess, withCreateProcess)
import System.FilePath (takeBaseName, takeDirectory, takeExtension)
import Core.Eval (evalWith)
import Core.Selection (boundary)
import Core.Term (Term)
import Core.Text (Rendered(..), parseTermAt, renderTerm)
import Core.Value
import Backend.X86.ELF (ElfInput)
import Data.List.NonEmpty (NonEmpty)
import NativeReply (decodeNative)
import CoreReply (decodeBuild)
import SourceBundle (diagnostic, readSources, bundle, checkBundle, nativeBundle, forecastBundle, spanBundle, timeBundle, libraryFiles)

data Selection = Selection FilePath (Maybe Int)
type Compiler = Val -> IO Val

-- The standalone host limits both arena cells and parse slots to INT32_MAX / 8.
maxCells :: Int
maxCells = 268435455

-- A .core file is always data, even if the executable bit is set.
-- Resolve the exact file the user selected, without searching PATH.
load :: Selection -> IO Compiler
load (Selection path cells) = do
  exec <- (executable <$> getPermissions path)
    `catchIOError` (die . ("cannot access compiler: " ++) . show)
  if exec && takeExtension path /= ".core"
    then do
      absolute <- makeAbsolute path
      pure (fromExecutable absolute (maybe 3000000 id cells))
    else case cells of
      Just _ -> die "--compiler-cells requires an executable compiler"
      Nothing -> fromCore <$> (readFile path >>= either die pure . parseTermAt path)

sources :: (String -> [(String,String)] -> [(String,String)] -> Val) -> FilePath -> IO Val
sources requestFiles file = do
  exists <- doesFileExist file
  if exists && takeExtension file == ".tel" then pure ()
    else die ("expected an existing .tel file, got " ++ file)
  files <- readSources (takeDirectory file)
  pure (requestFiles (takeBaseName file) files libraryFiles)

fromCore :: Term -> Compiler
fromCore = fromStep . evalWith True

fromStep :: (Val -> Val) -> Compiler
fromStep evaluate input = do
  let result = evaluate (boundary zeroV input)
  if isZero result || not (isZero (fstV result)) then die "invalid compiler state"
    else pure (sndV result)

fromExecutable :: FilePath -> Int -> Compiler
fromExecutable path cells input = do
  -- The standalone host adds the size header and initial zero state.
  -- showVal uses only ASCII, and each parse slot needs at least one byte.
  -- The caller's stdin is reserved for the application.
  let request = B.pack (showVal input)
      bytes = B.length request
      args = ["--cells",show cells,"--instructions","1000000000000",
              "--input-bytes",show bytes,"--parse-slots",show (min maxCells bytes),
              "--output-bytes","268435456"]
      command = (proc path args) {std_in=CreatePipe, std_out=CreatePipe}
  out <- withCreateProcess command (exchange request)
    `catchIOError` (die . ("cannot run compiler: " ++) . show)
  case B.lines out of
    [line] -> either (die . ("invalid compiler reply: " ++)) pure (parseVal (B.unpack line))
    _ -> die "expected one compiler reply"
  where
    -- Drain stdout while writing the request, even if the child rejects
    -- input early. Keep large replies packed until the parser consumes them.
    exchange request (Just src) (Just dst) _ child = do
      done <- newEmptyMVar
      let send = B.hPutStrLn src request `finally` hClose src
      bracket (forkFinally send (putMVar done)) killThread $ \_ -> do
        out <- B.hGetContents dst
        status <- waitForProcess child
        case status of
          ExitFailure code -> die ("compiler exited with status " ++ show code)
          ExitSuccess -> takeMVar done >>= either throwIO (const (pure out))
    exchange _ _ _ _ _ = die "missing compiler pipe"

runCompiler :: Compiler -> Val -> IO Val
runCompiler compiler input = do
  reply <- compiler input
  case fstV reply of
    N 0 -> pure reply
    N 1 | fstV input == N 7 ->
      die "compiler rejected native time request 7. Rebuild BuildMain.core or its executable."
    N 1 | fstV input == N 6 ->
      die "compiler rejected native span request 6. Rebuild BuildMain.core or its executable."
    N 1 | fstV input == N 5 ->
      die "compiler rejected native forecast request 5. Rebuild BuildMain.core or its executable."
    N 1 | fstV input == N 4 ->
      die "compiler rejected native request 4. Rebuild BuildMain.core or its executable, or use --emit core and compile the saved Core."
    _ -> die (diagnostic reply)

check :: Compiler -> FilePath -> IO ()
check compiler file = do
  reply <- sources checkBundle file >>= runCompiler compiler
  if reply == pairV zeroV zeroV then pure () else die "invalid check reply"

build :: Compiler -> FilePath -> IO (Term,Term)
build compiler file = do
  reply <- sources bundle file >>= runCompiler compiler
  either die pure (decodeBuild reply)

native, forecast, profile, time :: Compiler -> FilePath -> String -> IO (NonEmpty ElfInput)
native = object nativeBundle
forecast = object forecastBundle
profile = object spanBundle
time = object timeBundle

object :: (String -> [(String,String)] -> [(String,String)] -> Val) -> Compiler -> FilePath -> String -> IO (NonEmpty ElfInput)
object request compiler file prefix = do
  reply <- sources request file >>= runCompiler compiler
  either die pure (decodeNative prefix reply)

-- Tag 9 carries a standard digits report. Do not treat this externally
-- supplied pair as a host-certified PredictedStep.
digitsFile :: Term -> Rendered
digitsFile clock = result { renderedText = "-- newlang-cost 1 digits standard\n" ++ renderedText result }
  where result = renderTerm "cost" clock

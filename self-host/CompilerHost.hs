-- Host adapter for the source-bundle protocol used by BuildMain.
module CompilerHost (Compiler, Selection(..), maxCells, load, session, fromStep, compilerReply, sources, check, build, native, forecast, profile, time) where

import Control.Concurrent (forkFinally, killThread, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (bracket, finally, throwIO)
import qualified Data.ByteString.Char8 as B
import System.Directory (doesFileExist, executable, getPermissions, makeAbsolute)
import System.Exit (ExitCode(..), die)
import System.IO (hClose)
import System.IO.Error (catchIOError)
import System.Process (CreateProcess(..), StdStream(CreatePipe), proc, waitForProcess, withCreateProcess)
import System.FilePath (takeBaseName, takeDirectory, takeExtension)
import Runtime.Value
import Backend.X86.ELF (ElfInput)
import Data.List.NonEmpty (NonEmpty)
import NativeReply (decodeNative, decodeBuild)
import SourceBundle (diagnostic, readSources, buildBundle, checkBundle, nativeBundle, forecastBundle, spanBundle, timeBundle, libraryFiles)

-- The embedded compiler runs in an interpreter. A native one is the same
-- compiler built by an earlier one.
data Selection = Embedded | Native FilePath (Maybe Int)
type Compiler = Val -> IO Val

-- The standalone host limits both arena cells and parse slots to INT32_MAX / 8.
-- Its arrays start as untouched zero pages, so a large limit costs nothing.
maxCells :: Int
maxCells = 268435455

-- A .core file is always data, even if the executable bit is set.
-- Resolve the exact file the user selected, without searching PATH.
load :: FilePath -> Maybe Int -> IO Compiler
load path cells = ($ zeroV) <$> session path cells

-- The first argument is the state, which selects the tests to compile.
session :: FilePath -> Maybe Int -> IO (Val -> Compiler)
session path cells = do
  exec <- (executable <$> getPermissions path)
    `catchIOError` (die . ("cannot access compiler: " ++) . show)
  if exec && takeExtension path /= ".core"
    then do
      absolute <- makeAbsolute path
      pure (fromExecutable absolute (maybe maxCells id cells))
    else die "--compiler requires a native executable"

sources :: (String -> [(String,String)] -> [(String,String)] -> Val) -> FilePath -> IO Val
sources requestFiles file = do
  exists <- doesFileExist file
  if exists && takeExtension file == ".tel" then pure ()
    else die ("expected an existing .tel file, got " ++ file)
  files <- readSources (takeDirectory file)
  pure (requestFiles (takeBaseName file) files libraryFiles)

fromStep :: (Val -> Val) -> Compiler
fromStep evaluate input = compilerReply (evaluate (boundary zeroV input))

compilerReply :: Val -> IO Val
compilerReply result =
  if isZero result || not (isZero (fstV result)) then die "invalid compiler state"
    else pure (sndV result)

fromExecutable :: FilePath -> Int -> Val -> Compiler
fromExecutable path cells state input = do
  -- The standalone host adds the size header.
  -- showVal uses only ASCII, and each parse slot needs at least one byte.
  -- The caller's stdin is reserved for the application.
  let request = B.pack (showVal input)
      bytes = B.length request
      args = ["--cells",show cells,"--instructions","1000000000000",
              "--input-bytes",show bytes,"--parse-slots",show (min maxCells bytes),
              "--output-bytes","268435456","--state",showVal state]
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
    N 1 -> die ("compiler rejected request " ++ showVal (fstV input) ++ ". Rebuild the compiler executable.")
    _ -> die (diagnostic reply)

check :: Compiler -> FilePath -> IO ()
check compiler file = do
  reply <- sources checkBundle file >>= runCompiler compiler
  if reply == pairV zeroV zeroV then pure () else die "invalid check reply"

native, forecast, profile, time :: Compiler -> FilePath -> String -> IO (NonEmpty ElfInput)
native = object nativeBundle
forecast = object forecastBundle
profile = object spanBundle
time = object timeBundle

object :: (String -> [(String,String)] -> [(String,String)] -> Val) -> Compiler -> FilePath -> String -> IO (NonEmpty ElfInput)
object request compiler file prefix = do
  reply <- sources request file >>= runCompiler compiler
  either die pure (decodeNative prefix reply)

-- The outer envelope holds two complete native modules. Check the
-- split before narrowing and validate each module independently.
build :: Compiler -> FilePath -> IO (NonEmpty ElfInput,NonEmpty ElfInput)
build compiler file = do
  reply <- sources buildBundle file >>= runCompiler compiler
  either die pure (decodeBuild reply)

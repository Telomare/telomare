-- | Locate and run the C toolchain, both while building the CLI and when
-- linking programs.
module Backend.X86.Toolchain (withTempDir, findCCompiler, compileC) where

import Control.Exception (bracket)
import qualified Data.ByteString as BS
import System.Directory
  ( createDirectory, findExecutable, getTemporaryDirectory, removeDirectoryRecursive, removeFile )
import System.Environment (lookupEnv)
import System.Exit (ExitCode(..))
import System.FilePath ((</>))
import System.IO (hClose, openTempFile)
import System.Process (callProcess, readProcessWithExitCode)

withTempDir :: (FilePath -> IO a) -> IO a
withTempDir = bracket make removeDirectoryRecursive
  where
    make = do
      tmp <- getTemporaryDirectory
      (path, h) <- openTempFile tmp "telomare-x86"
      hClose h
      removeFile path
      createDirectory path
      pure path

-- | Locate a C compiler/linker via $CC, PATH (cc/gcc/clang), or ghc --info.
findCCompiler :: IO (Either String FilePath)
findCCompiler = do
  env <- lookupEnv "CC"
  case env of
    Just p | not (null p) -> pure (Right p)
    _ -> do
      found <- findFirst ["cc", "gcc", "clang"]
      case found of
        Just p -> pure (Right p)
        Nothing -> do
          mGhc <- findExecutable "ghc"
          case mGhc of
            Nothing -> pure (Left "no C compiler/linker found (set CC or install cc/gcc/clang)")
            Just ghc -> do
              (code, out, _) <- readProcessWithExitCode ghc ["--info"] ""
              if code /= ExitSuccess
                then pure (Left "could not query ghc --info for C compiler")
                else case lookup "C compiler command" (read out :: [(String, String)]) of
                  Just p | not (null p) -> pure (Right p)
                  _ -> pure (Left "ghc --info did not report a C compiler command")
  where
    findFirst [] = pure Nothing
    findFirst (x:xs) = do
      r <- findExecutable x
      case r of
        Just p  -> pure (Just p)
        Nothing -> findFirst xs

-- Position-independent code links whether or not the linker defaults to PIE.
compileC :: [String] -> FilePath -> IO BS.ByteString
compileC flags source = do
  cc <- findCCompiler >>= either fail pure
  withTempDir $ \dir -> do
    let object = dir </> "unit.o"
    callProcess cc (["-std=c99","-pthread","-fPIE","-Iruntime/c"] ++ flags ++ ["-c",source,"-o",object])
    BS.readFile object

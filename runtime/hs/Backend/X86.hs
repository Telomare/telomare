-- | Packaging and linking for the self-hosted native emitter.
module Backend.X86 (defaultSymbolPrefix, withTempDir, findCCompiler, linkObject) where

import Backend.X86.Runtime (arenaHeaderSource, arenaRuntimeSource, hostDriverSource)
import Control.Exception (bracket)
import qualified Data.ByteString as BS
import Data.Char (isAlphaNum, isDigit, toLower)
import System.Directory
  ( createDirectory, createDirectoryIfMissing, findExecutable
  , getTemporaryDirectory, removeDirectoryRecursive, removeFile
  )
import System.Environment (lookupEnv)
import System.Exit (ExitCode(..))
import System.FilePath (takeDirectory, (</>))
import System.IO (hClose, openTempFile)
import System.Process (readProcessWithExitCode)

defaultSymbolPrefix :: String -> String
defaultSymbolPrefix s =
  let clean = map (\c -> if isAlphaNum c then toLower c else '_') s
  in case clean of
       "" -> "nl_mod"
       c:_ | isDigit c -> "nl_" ++ clean
           | otherwise -> clean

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

linkObject :: FilePath -> BS.ByteString -> IO (Either String ())
linkObject outPath object = do
  eCC <- findCCompiler
  case eCC of
    Left err -> pure (Left err)
    Right cc -> withTempDir $ \dir -> do
      let objFile  = dir </> "prog.o"
          hdrFile  = dir </> "newlang_arena.h"
          rtFile   = dir </> "newlang_arena.c"
          hostFile = dir </> "newlang_host.c"
      BS.writeFile objFile object
      writeFile hdrFile arenaHeaderSource
      writeFile rtFile arenaRuntimeSource
      writeFile hostFile hostDriverSource
      createDirectoryIfMissing True (takeDirectory outPath)
      let args =
            [ "-std=c99", "-O2", "-pthread", "-I" ++ dir
            , objFile, rtFile, hostFile
            , "-o", outPath
            ]
      (code, _, err) <- readProcessWithExitCode cc args ""
      case code of
        ExitSuccess -> pure (Right ())
        ExitFailure n -> pure (Left ("linking executable failed (exit " ++ show n ++ "):\n" ++ err))

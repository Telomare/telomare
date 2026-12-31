{-# LANGUAGE OverloadedStrings #-}
-- | Decide which build of the compiler answers a request. All of them come
-- from BuildMain. The embedded image runs anywhere in an interpreter and is
-- some fifty times slower than a native build.
module CompilerChoice (Choice(..), choose, interpreted, installPath, buildNative) where

import qualified Data.ByteString as B
import System.Directory (XdgDirectory(XdgCache), createDirectoryIfMissing, doesDirectoryExist, doesFileExist, getXdgDirectory, renameFile)
import System.Environment (getExecutablePath, lookupEnv)
import System.Exit (die)
import System.FilePath ((</>), (<.>), takeDirectory)
import System.Info (arch, os)

import Backend.X86 (findCCompiler, linkObject)
import Backend.X86.ELF (buildElfModule)
import Data.List.NonEmpty (NonEmpty(..))
import BundledCompiler (compilerImage, compilerKey, compilerSources, nativeKey)
import CompilerHost (Compiler, Selection(..), compilerReply, session)
import NativeReply (decodeNative)
import Runtime.Image (prepareInput)
import Runtime.Value
import SourceBundle (diagnostic, libraryFiles, nativeBundle)
import Store.Artifact

data Choice = Choice
  { identity :: IO Digest          -- ^ Covers everything that determines a reply.
  , answer :: Val -> Compiler
    -- ^ The request, then the state. The interpreter shares the work on one
    -- request between several states.
  , missingNative :: Bool          -- ^ Running the interpreter for lack of an installed build.
  }

interpreted :: Choice
interpreted = Choice (pure compilerKey) (\input -> compilerReply . prepared input) False
  where prepared = prepareInput compilerImage

-- An explicit selection wins, then TELOMARE_COMPILER, then the native build
-- installed for this version of the compiler.
choose :: Maybe Selection -> IO Choice
choose (Just Embedded) = pure interpreted
choose (Just (Native path cells)) = Choice (contents path) <$> request path cells <*> pure False
  where
    contents file = (\bytes -> artifactKey ("compiler/1/" <> bytes) []) <$> B.readFile file
choose Nothing = lookupEnv "TELOMARE_COMPILER" >>= \selected -> case selected of
  Just "embedded" -> choose (Just Embedded)
  Just path | not (null path) -> choose (Just (Native path Nothing))
  _ -> installed >>= \found -> case found of
    Just path -> Choice (pure nativeKey) <$> request path Nothing <*> pure False
    Nothing -> pure interpreted {missingNative = supported}

request :: FilePath -> Maybe Int -> IO (Val -> Compiler)
request path cells = flip <$> session path cells

supported :: Bool
supported = arch == "x86_64" && os == "linux"

-- A package can ship the build next to the CLI. Otherwise each user has one.
installed :: IO (Maybe FilePath)
installed | not supported = pure Nothing
          | otherwise = do
  exe <- getExecutablePath
  user <- installPath
  let first (path:rest) = doesFileExist path >>= \ok -> if ok then pure (Just path) else first rest
      first [] = pure Nothing
  first [takeDirectory (takeDirectory exe) </> "libexec" </> "telomare" </> fileName, user]

fileName :: FilePath
fileName = "compiler-" ++ take 16 (show nativeKey)

installPath :: IO FilePath
installPath = (</> fileName) <$> getXdgDirectory XdgCache "telomare"

-- | Compile the sources of the embedded compiler and install the result.
buildNative :: Choice -> FilePath -> IO ()
buildNative choice path
  | not supported = die "a native compiler requires x86-64 Linux"
  | otherwise = do
      -- Find these mistakes now and not after minutes of work.
      directory <- doesDirectoryExist path
      if directory then die (path ++ " is a directory") else pure ()
      _ <- findCCompiler >>= either die pure
      createDirectoryIfMissing True (takeDirectory path)
      reply <- answer choice (nativeBundle "BuildMain" compilerSources libraryFiles) zeroV
      if not (isZero reply) && isZero (fstV reply) then pure () else die (diagnostic reply)
      entry :| bodies <- either die pure (decodeNative "nl_main" reply)
      -- Another process may be looking for this file already.
      linkObject (path <.> "new") (buildElfModule entry bodies) >>= either die pure
      renameFile (path <.> "new") path

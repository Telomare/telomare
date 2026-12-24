{-# LANGUAGE TemplateHaskell #-}
-- BuildMain travels with the CLI. A project's source files, PATH and
-- working directory have no role in choosing the default compiler.
module BundledCompiler (compilerImage, compilerFunctions) where

import Language.Haskell.TH.Syntax (addDependentFile, lift, runIO)
import System.Directory (listDirectory)
import System.FilePath ((</>), takeExtension)

import Data.ByteString (ByteString)
import qualified Seed

compilerImage :: ByteString
compilerFunctions :: [(Int,String)]
(compilerImage,compilerFunctions) = $(do
  -- Include imports and library modules in GHC's recompilation check.
  mapM_ (\dir -> do
    names <- runIO (listDirectory dir)
    mapM_ (addDependentFile . (dir </>)) (filter ((== ".tel") . takeExtension) names))
    ["self-host","lib"]
  compiler <- runIO Seed.compilerImage >>= either fail pure
  lift compiler)

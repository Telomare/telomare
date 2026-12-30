{-# LANGUAGE TemplateHaskell #-}
-- BuildMain travels with the CLI. A project's source files, PATH and
-- working directory have no role in choosing the default compiler.
module BundledCompiler (compilerImage, compilerUnits, UnitKind(..)) where

import Language.Haskell.TH.Syntax (addDependentFile, lift, runIO)
import System.Directory (listDirectory)
import System.FilePath ((</>), takeExtension)

import Data.ByteString (ByteString)
import qualified Data.IntMap.Strict as IM
import Seed (UnitKind(..))
import qualified Seed

compilerImage :: ByteString
unitInstances :: [(Int,UnitKind)]
(compilerImage,unitInstances) = $(do
  -- Include imports and library modules in GHC's recompilation check.
  mapM_ (\dir -> do
    names <- runIO (listDirectory dir)
    mapM_ (addDependentFile . (dir </>)) (filter ((== ".tel") . takeExtension) names))
    ["self-host","lib"]
  compiler <- runIO Seed.compilerImage >>= either fail pure
  lift compiler)

compilerUnits :: IM.IntMap UnitKind
compilerUnits = IM.fromList unitInstances

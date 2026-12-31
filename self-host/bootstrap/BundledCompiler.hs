{-# LANGUAGE TemplateHaskell #-}
-- BuildMain travels with the CLI. A project's source files, PATH and
-- working directory have no role in choosing the default compiler.
module BundledCompiler (compilerImage, compilerSources, compilerKey, nativeKey, compilerUnits, UnitKind(..)) where

import Language.Haskell.TH.Syntax (addDependentFile, lift, runIO)
import System.Directory (listDirectory)
import System.FilePath ((</>), (<.>), takeExtension)

import Data.ByteString (ByteString)
import qualified Data.IntMap.Strict as IM
import Backend.X86.Runtime (arenaObject, hostObject)
import Seed (UnitKind(..))
import qualified Seed
import Store.Artifact (Digest, artifactKey)

-- The key of a native build also covers the runtime linked into it.
compilerImage :: ByteString
unitInstances :: [(Int,UnitKind)]
compilerSources :: [(String,String)]
compilerKey, nativeKey :: Digest
(compilerImage,unitInstances,compilerSources,compilerKey,nativeKey) = $(do
  -- Include imports and library modules in GHC's recompilation check.
  mapM_ (\dir -> do
    names <- runIO (listDirectory dir)
    mapM_ (addDependentFile . (dir </>)) (filter ((== ".tel") . takeExtension) names))
    ["self-host","lib"]
  (image,instances,modules) <- runIO Seed.compilerImage >>= either fail pure
  sources <- runIO (mapM (\name -> (name,) <$> readFile ("self-host" </> name <.> "tel")) modules)
  let key = artifactKey image []
  lift (image,instances,sources,key,artifactKey (arenaObject <> hostObject) [key]))

compilerUnits :: IM.IntMap UnitKind
compilerUnits = IM.fromList unitInstances

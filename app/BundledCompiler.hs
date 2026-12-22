{-# LANGUAGE TemplateHaskell #-}
-- BuildMain travels with the CLI. A project's source files, PATH and
-- working directory have no role in choosing the default compiler.
module BundledCompiler (bundled) where

import Language.Haskell.TH.Syntax (addDependentFile, lift, runIO)
import System.Directory (listDirectory)
import System.FilePath ((</>), takeExtension)

import CompilerHost (Compiler, fromStep)
import CompilerImage (snapshot, runImage)
import Surface.Compile (compileFile)

bundled :: Compiler
bundled = fromStep (runImage $(do
  -- Include imports and library modules in GHC's recompilation check.
  mapM_ (\dir -> do
    names <- runIO (listDirectory dir)
    mapM_ (addDependentFile . (dir </>)) (filter ((== ".surface") . takeExtension) names))
    ["self-host","lib"]
  compiler <- runIO (compileFile "self-host/BuildMain.surface") >>= either fail pure
  lift (snapshot compiler)))

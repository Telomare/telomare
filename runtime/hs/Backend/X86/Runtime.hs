{-# LANGUAGE TemplateHaskell #-}
-- | The arena runtime and standalone host driver, compiled with the CLI.
-- They are the same for every program, so a build only has to link them.
module Backend.X86.Runtime (arenaObject, hostObject) where

import Data.ByteString (ByteString)
import Language.Haskell.TH.Syntax (addDependentFile, lift, runIO)

import Backend.X86.Toolchain (compileC)

arenaObject, hostObject :: ByteString
(arenaObject,hostObject) = $(do
  mapM_ (addDependentFile . ("runtime/c/" ++)) ["newlang_arena.h","newlang_arena.c","newlang_host.c"]
  let object name = compileC ["-O2"] ("runtime/c/" ++ name)
  objects <- runIO ((,) <$> object "newlang_arena.c" <*> object "newlang_host.c")
  lift objects)

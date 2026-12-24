{-# LANGUAGE TemplateHaskell #-}
-- | Embedded C99 arena runtime and standalone host driver for AOT x86-64 linking.
module Backend.X86.Runtime
  ( arenaHeaderSource
  , arenaRuntimeSource
  , hostDriverSource
  ) where

import Language.Haskell.TH (runIO, stringE)
import Language.Haskell.TH.Syntax (addDependentFile)

arenaHeaderSource :: String
arenaHeaderSource =
  $(addDependentFile "runtime/c/newlang_arena.h" >> runIO (readFile "runtime/c/newlang_arena.h") >>= stringE)

arenaRuntimeSource :: String
arenaRuntimeSource =
  $(addDependentFile "runtime/c/newlang_arena.c" >> runIO (readFile "runtime/c/newlang_arena.c") >>= stringE)

hostDriverSource :: String
hostDriverSource =
  $(addDependentFile "runtime/c/newlang_host.c" >> runIO (readFile "runtime/c/newlang_host.c") >>= stringE)

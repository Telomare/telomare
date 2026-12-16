{-# LANGUAGE TemplateHaskell #-}
module Surface.Prelude (kernelSource, preludeSource) where

import Language.Haskell.TH (runIO, stringE)
import Language.Haskell.TH.Syntax (addDependentFile)

-- Representation predicates and intrinsics used by the internal elaborator.
-- The source checker controls which of these operations are visible.
kernelSource :: String
kernelSource = unlines
  [ "Any _ = 1"
  , "Nat 0 = 1"
  , "Nat (0 : n) = Nat n"
  , "Nat _ = 0"
  , "data Bool = False | True"
  , "List p [] = 1"
  , "List p (x : xs) = p x && List p xs"
  , "Char c = Nat c && c <= 1114111 && (c < 55296 || c > 57343)"
  , "Text xs = List Char xs"
  , "Pair p q (a,b) = p a && q b"
  , "Pair p q _ = 0"
  , "id x = x"
  , "same 0 0 = 1"
  , "same (a:b) (c:d) = same a c && same b d"
  , "same _ _ = 0"
  ]

preludeSource :: String
preludeSource = $(addDependentFile "lib/Prelude.surface" >> runIO (readFile "lib/Prelude.surface") >>= stringE)

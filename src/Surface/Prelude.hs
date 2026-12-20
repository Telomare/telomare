{-# LANGUAGE TemplateHaskell #-}
module Surface.Prelude (kernelSource, preludeSource, bundledSources) where

import Language.Haskell.TH (listE, runIO, stringE, tupE)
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

-- Package source only. An explicit import still goes through the usual
-- parser, name resolution, interface checker and proof obligations.
bundledSources :: [(String,String)]
bundledSources = $(listE
  [ do let file = "lib/" ++ name ++ ".surface"
       addDependentFile file
       src <- runIO (readFile file)
       tupE [stringE name, stringE src]
  | name <- ["Semigroup","Monoid","Commutative","Algebra","AlgebraInstances",
             "Functional","FunctionalInstances","FunctionalLaws","Composition","Recursion",
             "Order","OrderInstances","Parsing","Terminal","Boundary",
             "Map","Set","Queue","Array","Bytes","Graph"] ])

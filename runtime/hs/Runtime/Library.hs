{-# LANGUAGE TemplateHaskell #-}
module Runtime.Library (preludeSource, bundledSources) where

import Language.Haskell.TH (listE, runIO, stringE, tupE)
import Language.Haskell.TH.Syntax (addDependentFile)

preludeSource :: String
preludeSource = $(addDependentFile "lib/Prelude.tel" >> runIO (readFile "lib/Prelude.tel") >>= stringE)

-- Package source only. An explicit import still goes through the usual
-- parser, name resolution, interface checker and proof obligations.
bundledSources :: [(String,String)]
bundledSources = $(listE
  [ do let file = "lib/" ++ name ++ ".tel"
       addDependentFile file
       src <- runIO (readFile file)
       tupE [stringE name, stringE src]
  | name <- ["Semigroup","Monoid","Commutative","Algebra","AlgebraInstances",
             "Functional","FunctionalInstances","FunctionalLaws","Composition","Recursion",
             "Order","OrderInstances","Parsing","Terminal","Boundary",
             "Map","Set","Queue","Array","Bytes","Graph"] ])

module Surface.Prelude (kernel, primitiveName, module Runtime.Library) where

import Runtime.Library
import Surface.Parser (parseModule)
import Surface.Syntax

-- Definitions behind the names that every module can use without an import.
kernelSource :: String
kernelSource = unlines
  [ "Nat 0 = 1"
  , "Nat (0 : n) = Nat n"
  , "Nat _ = 0"
  , "False = 0", "True = 1"
  , "id x = x"
  , "same 0 0 = 1"
  , "same (a:b) (c:d) = same a c && same b d"
  , "same _ _ = 0"
  , "Unit = 0", "Nil = 0", "Cons x xs = (x,xs)"
  , "L x = (0,x)", "R x = (1,x)"
  , "spine x = 0 + x", "hasHead xs = if xs then True else False"
  , "withNat fallback accept x = if Nat x then accept x else fallback"
  ]

primitiveName :: String -> String
primitiveName n = case n of
  "PackFix" -> "@packFix"
  "mod" -> "%"
  "div" -> "/"
  "nonempty" -> "@nonempty"
  "shorter" -> "<"
  "dropLength" -> "-"
  "lengthProduct" -> "*"
  -- Resolve the projections in the kernel's scope. A source
  -- binding named fst or snd may be in scope at the call site.
  "firstOrLeaf" -> "@firstOrLeaf"
  "tailOrEmpty" -> "@tailOrEmpty"
  "prependLeaves" -> "+"
  "natTree" -> "@identity"
  "boolTree" -> "@identity"
  _ -> n

kernel :: Either String [Def]
kernel = do
  m <- parseModule "<prelude>" kernelSource
  let alias i (name,old) = Def name (Pos "<static>" i 1)
        [Clause noPos [] (EVar noPos old)] Nothing Nothing
      aliases = zipWith alias [1..] [("@identity","id"),("@nonempty","hasHead"),
                 ("@packFix","id"),("@firstOrLeaf","fst"),("@tailOrEmpty","snd")]
  pure (aliases ++ modDefs m)

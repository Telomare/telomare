module Surface.Prelude (kernel, primitiveName, kernelSource, extraPrelude, module Runtime.Library) where

import Runtime.Library
import Surface.Parser (parseModule)
import Surface.Syntax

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

-- These small definitions are erased/specialized by the normal elaborator.
-- Only type-checked source can refer to the internal descent and derive
-- combinators. Their names are not in the surface environment.
extraPrelude :: String
extraPrelude = unlines
  [ "", "Unit = 0", "Nil = 0", "Cons x xs = (x,xs)"
  , "L x = (0,x)", "R x = (1,x)"
  , "spine x = 0 + x", "isPositive n = n > 0", "hasHead xs = if xs then True else False"
  , "withNat fallback accept x = if Nat x then accept x else fallback"
  , "interpretStructure u b c n shape = shape u b c n"
  , "descendLayer visit tree p = visit id (descendLayer visit) tree p"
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

kernel :: Either String Module
kernel = do
  m <- parseModule "<prelude>" (kernelSource ++ extraPrelude)
  let alias i (name,old) = Def name (Pos "<static>" i 1)
        [Clause noPos [] (EVar noPos old)] Nothing Nothing
      aliases = zipWith alias [1..] [("@char","Char"),("@identity","id"),("@interpretStructure","interpretStructure"),
                 ("@descendLayer","descendLayer"),("@positive","isPositive"),("@nonempty","hasHead"),
                 ("@packFix","id"),("@firstOrLeaf","fst"),("@tailOrEmpty","snd")]
  pure m {modDefs = aliases ++ modDefs m}

-- The library proof has no declaration argument. A use of the proof
-- checks the client binding with the library and the view kept opaque.
module FunctorLaw (Mapping, certify, onData, onView) where

import Control.Monad (foldM, unless)
import Data.Bifunctor (first)
import Data.List (nub)
import Families (Env, Source(..))
import IndexedFamily (inferIndexed)
import PublicView (Interface, checkViewClient)
import Surface.Syntax
import Symbolic
import SyntaxStudy
import Unify

-- Keep the executable definition and signature with the proof.
data Mapping = Mapping Module Export

invoke :: Value -> [Value] -> Either String Value
invoke = foldM applyOne
  where
    applyOne (Function f) x = f x
    applyOne _ _ = Left "expected an operation"

-- Equality of symbolic normal forms. Functions are only compared by
-- applying them to fresh arguments in the relevant domain.
same :: Value -> Value -> Bool
same Literal Literal = True
same (Field x) (Field y) = x == y
same (Pair a b) (Pair c d) = same a c && same b d
same (Tag t x) (Tag u y) = t == u && same x y
same (Stored t xs) (Stored u ys) =
  t == u && length xs == length ys && and (zipWith same xs ys)
same _ _ = False

-- Run the actual derive binding against one abstract layer. The two
-- child actions are arbitrary and independent. Their results cannot
-- be inspected, confused with the inputs or exchanged.
certify :: Source -> Either String Mapping
certify src@(Source body _) = do
  signature@(name,k) <- checkLibraryWith inferIndexed src
  unless (k == (Index 0 ~> Index 1)) (Left "expected an independent result domain")
  let names = map defName (modDefs body)
  unless (nub names == names) (Left "duplicate library binding")
  env <- bindings (Just (name,src)) (Module [] [] [])
  operation <- evaluate env (var name)
  let x = Field "x"
      y = Field "y"
      fx = Field "f x"
      gy = Field "g y"
      action arg result = Function $ \v ->
        if same v arg then Right result else Left "unexpected child argument"
      f = action x fx
      g = action y gy
      layer select = Function $ \u -> Right $ Function $ \b ->
        Right $ Function $ \c -> Right $ Function $ \n -> Right (select u b c n)
      prove label select args want = first ((label ++ "  ") ++) $ do
        got <- invoke operation (layer select : args)
        unless (same got want) (Left "structural equation failed")
      choice _ _ c _ = c
  prove "unit" (\u _ _ _ -> u) [Literal] Literal
  prove "both" (\_ b _ _ -> b) [f,g,Pair x y] (Pair fx gy)
  prove "choice L" choice [f,g,Tag "L" x] (Tag "L" fx)
  prove "choice R" choice [f,g,Tag "R" y] (Tag "R" gy)
  prove "named" (\_ _ _ n -> n) [Opaque,f,x] fx
  pure (Mapping body signature)

-- The five equations above establish identity and composition by induction
-- on the description. Interpret the certified operation using just those
-- laws. A list [g,f] denotes g after f. No handler runs during a client proof.
abstractMap :: Value
abstractMap = Function $ \shape -> case shape of
  Opaque -> Right $ Function $ \function -> case function of
    Stored "function" fs -> Right $ Function $ \x -> Right (normalize fs x)
    _ -> Left "expected a symbolic field function"
  _ -> Left "expected the certified description"
  where
    normalize [] x = x
    normalize fs (Stored "map" [Stored "function" gs,x]) = normalize (fs ++ gs) x
    normalize fs x = Stored "map" [Stored "function" fs,x]

-- Only a checked view supplies these cancellations. They are different
-- equations, used at different points in the two proofs.
inverse :: String -> String -> Value
inverse name undo = Function $ \x -> case x of
  Stored op [v] | op == undo -> Right v
  _ -> Right (Stored name [x])

-- The two public entry points typecheck the same source whose lowered
-- definitions we evaluate here. Return those modules for execution.
inherit :: Mapping -> Ty -> String -> Values -> String -> (Module,Env)
        -> Either String [(String,Module)]
inherit (Mapping library (op,_)) owner shape extra name (client,types) = do
  let initial = (op,abstractMap):(shapeName shape,Opaque):extra
      local = map defName (modDefs client)
      imports = map snd (modImports client)
      names = local ++ map fst initial
  unless (names == nub names) $
    Left "shadowed proof binding"
  unless (elem "Transform" imports && elem "Edits" imports && null (modData client)) $
    Left "expected a mapping client"
  run $ do
    let a = Rigid 2
        b = Rigid 3
        domain = Bin "app" owner
    actual <- maybe (reject ("missing " ++ name)) id (lookup name types)
    unify actual ((a ~> b) ~> domain a ~> domain b)
  scope <- foldM define initial (modDefs client)
  mapper <- evaluate scope (var name)
  let mapped fs x = invoke mapper [Stored "function" (map Field fs),x]
      x = Field "input"
  original <- mapped [] x
  unless (same original x) (Left ("cannot establish identity for " ++ name))
  once <- mapped ["g","f"] x
  twice <- mapped ["f"] x >>= mapped ["g"]
  unless (same once twice) (Left ("cannot establish composition for " ++ name))
  pure [("Transform",library),("Client",client)]

onData :: Mapping -> Decl -> String -> Source -> Either String [(String,Module)]
onData proof@(Mapping _ signature) decl@(Decl d _ constructors) name src@(Source body _) = do
  unless (all (\(_,m) -> elem m ["Edits","Transform"]) (modImports body)) $
    Left "unexpected mapping import"
  checkedClient <- checkClient ("Edits",decl) [("Transform",signature)] src
  modules <- inherit proof (Atom d) d (map stored constructors) name checkedClient
  pure (("Edits",lowerDecl decl):modules)

onView :: Mapping -> Interface -> String -> Source -> Either String [(String,Module)]
onView proof@(Mapping _ signature) api name src = do
  checkedClient <- checkViewClient [("Transform",signature)] api src
  let conversions = [("project",inverse "project" "rebuild"),
                     ("rebuild",inverse "rebuild" "project")]
  inherit proof (Rigid 0) "View" conversions name checkedClient

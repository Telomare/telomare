-- runghc -Wno-x-partial -isrc experiments/surface/CheckDefaults.hs
-- A front-end experiment only. Use the real checker, proofs and two
-- compiler outputs, without giving the installed compiler new syntax.
module Main where

import Control.Monad (forM_, unless, when)
import Core.Eval (evalWith)
import Core.Value
import Data.List (isInfixOf, nub)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import Surface.Compile
import Surface.Parser
import Surface.Prelude (bundledSources)
import Surface.Resolve (patVars)
import Surface.Syntax

-- Stand-in for opt-in declarations. The entries name ordinary functions
-- and an ordered prefix of interface arguments. All are checked below.
type Aliases = M.Map String (String,[String])
aliases :: Aliases
aliases = M.fromList
  [ ("map",    ("fmap",     ["Functor"]))
  , ("reduce", ("foldWith", ["Foldable","Monoid"]))
  , ("sum",    ("sumOf",    ["Semiring"]))
  , ("add",    ("combine",  ["Semiring"]))
  , ("mul",    ("times",    ["Semiring"]))
  , ("unity",  ("one",      ["Semiring"]))
  , ("walk",   ("traverse", ["Traversable","Applicative"]))
  , ("merge",  ("combine",  ["Magma"]))
  , ("unit",   ("empty",    ["UnitalMagma"])) ]

-- Resolve a contextual reference to the same application as its explicit
-- spelling. Preserve the original witness for the equation checker.
type Scope = M.Map String Expr
type Locals = M.Map String String

-- Rename local binders so neither a selected implementation nor a
-- reference to a library function can be captured under a nested binder.
bind :: [(Pos,String)] -> Locals -> Locals
bind xs env = M.union (M.fromList [(x,"@local." ++ show p ++ "." ++ x) | (p,x) <- xs]) env

name :: Locals -> String -> String
name env x = M.findWithDefault x x env

rename :: Locals -> Pat -> Pat
rename env pat = case pat of
  PVar p n -> PVar p (name env n)
  PPair x y -> PPair (rename env x) (rename env y)
  PCon p n xs -> PCon p n (map (rename env) xs)
  _ -> pat

-- The study spells "using I x, J y in e" as "using (I x, J y) (e)".
-- A slot is looked up by exact interface. The ordinary type checker
-- checks inheritance and the carrier on the selected reference.
expand :: Scope -> Locals -> Expr -> Either String Expr
expand scope env expr = case expr of
  EApp (EApp (EVar p "using") bindings) body -> do
    entries <- slots bindings
    let keys = map fst entries
    when (length keys /= length (nub keys)) (Left (show p ++ ": duplicate default slot"))
    expand (M.union (M.fromList entries) scope) env body
  EVar p n | Just x <- M.lookup n env -> Right (EVar p x)
           | Just (target,needs) <- M.lookup n aliases -> do
    let supply k = case M.lookup k scope of
          Nothing -> Left (show p ++ ": " ++ n ++ " needs a default for " ++ k)
          Just x -> Right x
    foldl EApp (EVar p target) <$> mapM supply needs
  EApp f x -> EApp <$> sub f <*> sub x
  EPair x y -> EPair <$> sub x <*> sub y
  EIf p x y z -> EIf p <$> sub x <*> sub y <*> sub z
  EAnn p x ty -> EAnn p <$> sub x <*> pure ty
  ELam p ps body ->
    let inner = bind (concatMap patVars ps) env
    in ELam p (map (rename inner) ps) <$> expand scope inner body
  ECase p x bs -> ECase p <$> sub x <*> mapM branch bs
  ELet p ds e -> do
    let local = bind [(defPos d,defName d) | d <- ds] env
    ELet p <$> mapM (definition scope local) ds <*> expand scope local e
  _ -> Right expr
  where
    sub = expand scope env
    branch (pat,e) =
      let inner = bind (patVars pat) env
      in (,) (rename inner pat) <$> expand scope inner e
    slots (EPair x y) = (++) <$> slots x <*> slots y
    slots (EApp (EVar p k) (EVar q x)) =
      let ty = EApp (EVar p k) (EVar p "a")
      in Right [(k,EAnn q (EVar q (name env x)) ty)]
    slots _ = Left "expected an interface and an implementation name"

definition :: Scope -> Locals -> Def -> Either String Def
definition scope env d = do
  let clause (Clause p ps body) =
        let inner = bind (concatMap patVars ps) env
        in Clause p (map (rename inner) ps) <$> expand scope inner body
  when (isJust (defHeader d)) (Left "contracts outside the study fragment")
  cs <- mapM clause (defClauses d)
  pure d {defName = name env (defName d), defClauses = cs}

trial :: Bool -> String -> Either String Compiled
trial useDefaults src = do
  let key = "Trial"
      imports = unlines ["import Functional","import FunctionalInstances",
                         "import Algebra","import AlgebraInstances"]
  raw <- parseTyped key (imports ++ src)
  let m = typedBody raw
      globals = M.fromList [(defName d,defName d) | d <- modDefs m]
  ds <- if useDefaults then mapM (definition M.empty globals) (modDefs m)
                       else pure (modDefs m)
  let source = raw {typedBody = m {modDefs = ds}}
  libs <- mapM (\(n,s) -> (,) n <$> parseTyped n s) bundledSources
  (loaded,_) <- fromSources (M.fromList ((key,source):libs)) key
  compileLoaded loaded

main :: IO ()
main = do
  let step e = "step (_, (s,i)) = (s, " ++ e ++ ")\n"
      check label expected implicit explicit = do
        a <- either fail pure (trial True implicit)
        b <- either fail pure (trial False explicit)
        unless (cStep a == cStep b && cPredictor a == cPredictor b)
          (fail (label ++ ": different program or predictor"))
        let run n = sndV (evalWith True (cStep a) (pairV zeroV (pairV zeroV (natV n))))
        forM_ [0..4] $ \n -> unless (run n == expected n)
          (fail (label ++ ": unexpected value " ++ showVal (run n)))
        putStrLn (label ++ " passed, identical core and predictor")
      reject label why body = case trial True body of
        Left err | why `isInfixOf` err -> putStrLn (label ++ " rejected")
                 | otherwise -> fail (label ++ ": " ++ err)
        Right _ -> fail (label ++ ": unexpectedly accepted")
      scope e = "using (Foldable listOps, Monoid addition) (" ++ e ++ ")"
      xs = "[readNat 0 i,2,3]"
      right rhs = unlines ["finish :: Monoid a -> a -> a","finish m x = " ++ rhs,
        "law right m x = finish m x === x", step "finish addition 3"]
      polynomial rhs = unlines ["monic :: Semiring a -> a -> List a -> a","monic r x cs = " ++ rhs,
        step "let n = readNat 0 i in (monic naturals n [1,2], monic bits (odd n) [True,False])"]
  check "one algorithm, two semirings"
    (\n -> pairV (natV ((n+1)*(n+1))) (natV (if even n then 1 else 0)))
    (polynomial "using (Semiring r) (foldr (\\c acc -> add c (mul x acc)) unity cs)")
    (polynomial "foldr (\\c acc -> combine r c (times r x acc)) (one r) cs")
  check "generic equation" (const (natV 3))
    (right "using (Magma m, UnitalMagma m) (merge x unit)")
    (right "combine m x (empty m)")
  check "map and sum" (\n -> natV (n*n+13))
    ("square x = x*x\n" ++ step ("using (Functor listOps, Semiring naturals) (sum (map square " ++ xs ++ "))"))
    ("square x = x*x\n" ++ step ("sumOf naturals (fmap listOps square " ++ xs ++ ")"))
  check "ordinary let baseline" (\n -> natV (n*n+13))
    ("square x = x*x\n" ++ step ("let map = fmap listOps; sum = sumOf naturals in sum (map square " ++ xs ++ ")"))
    ("square x = x*x\n" ++ step ("sumOf naturals (fmap listOps square " ++ xs ++ ")"))
  check "nested override" (\n -> pairV (natV (n+5)) (natV (n*6)))
    (step (scope ("(reduce " ++ xs ++ ",using (Monoid multiplication) (reduce " ++ xs ++ "))")))
    (step ("(foldWith listOps addition " ++ xs ++ ",foldWith listOps multiplication " ++ xs ++ ")"))
  check "partial application captures outer default" (\n -> pairV (natV (n+5)) (natV (n*6)))
    (step (scope ("let saved = reduce in using (Monoid multiplication) (saved " ++ xs ++ ",reduce " ++ xs ++ ")")))
    (step ("let saved = foldWith listOps addition in (saved " ++ xs ++ ",foldWith listOps multiplication " ++ xs ++ ")"))
  check "shadowed implementation and target" (\n -> pairV (natV (n+5)) (natV (n*6)))
    (step (scope ("let addition = multiplication; foldWith x = fold addition x in (reduce " ++ xs ++ ",foldWith " ++ xs ++ ")")))
    (step ("(foldWith listOps addition " ++ xs ++ ",fold multiplication " ++ xs ++ ")"))
  check "two roles in traverse" (\n -> natV (n+8))
    (step ("using (Traversable listOps, Applicative maybeOps) (fromMaybe 0 (fmap maybeOps sumNat (walk (compose Just succ) " ++ xs ++ ")))")
       ++ "sumNat = foldr (+) 0\n")
    (step ("fromMaybe 0 (fmap maybeOps sumNat (traverse listOps maybeOps (compose Just succ) " ++ xs ++ "))")
       ++ "sumNat = foldr (+) 0\n")
  check "generic parameter" (\n -> natV (n*6))
    ("go :: Monoid a -> List a -> a\ngo m x = using (Foldable listOps, Monoid m) (reduce x)\n"
       ++ step ("go multiplication " ++ xs))
    ("go :: Monoid a -> List a -> a\ngo m x = foldWith listOps m x\n"
       ++ step ("go multiplication " ++ xs))
  reject "imports grant no defaults" "needs a default for Foldable" (step "reduce [2,3]")
  reject "no accidental parent default" "needs a default for Functor"
    (step "using (Traversable listOps, Applicative maybeOps) (map succ [1])")
  reject "conflicting defaults" "duplicate default slot"
    (step "using (Monoid addition, Monoid multiplication) (unit)")
  reject "incompatible inner default" "cannot unify"
    (step (scope "using (Monoid xorGroup) (reduce [2,3])"))
  reject "missing law" "does not supply Monoid"
    (step "using (Foldable listOps, Monoid smallest) (reduce [2,3])")
  reject "no mixed witnesses in a proof" "one abstract interface parameter" (unlines
    ["finish :: Monoid a -> Monoid a -> a -> a",
     "finish m n x = using (Magma m, UnitalMagma n) (merge x unit)",
     "law wrong m n x = finish m n x === x",step "finish addition multiplication 3"])

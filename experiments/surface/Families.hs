-- A deliberately small experiment on the nonrecursive handlers of TreeLayer.
-- This reuses the existing parser. It does not extend the compiler.
module Families where

import Control.Monad (foldM, forM, forM_, replicateM, unless, when, zipWithM)
import Control.Monad.State.Strict
import Data.Bifunctor (first)
import Data.Functor.Identity (Identity(..))
import Data.List (find, intercalate, isInfixOf, nub)
import Data.Maybe (mapMaybe)
import qualified PredicateLaw
import Scope (domainOf, hide, simple)
import Unify
import Surface.Lexer (Tok(..),Token(..),lexSource)
import Surface.Parser (parseModule)
import Surface.Syntax

-- Rank-one inference for one handler at a time. A supplied operation
-- parameter is monomorphic within that handler.
type Env = [(String, Infer Ty)]
patternEnv :: Pat -> Ty -> Infer Env
patternEnv PWild _ = pure []
patternEnv (PVar _ x) t = pure [(x,pure t)]
patternEnv (PPair p q) t = do
  a <- fresh
  b <- fresh
  unify t (prod a b)
  (++) <$> patternEnv p a <*> patternEnv q b
patternEnv (PCon _ c [p]) t | c == "L" || c == "R" = do
  a <- fresh
  b <- fresh
  unify t (plus a b)
  patternEnv p (if c == "L" then a else b)
patternEnv p _ = reject ("unsupported pattern " ++ show p)

-- The old parser erases "" to 0 and strings to pairs. Recover the distinction
-- from the tokens for these simple clauses. Local value bindings in the
-- selected fragment have no literals of their own.
data Source = Source Module [Token]

literal :: Source -> Clause -> Infer Ty
literal (Source _ tokens) c = do
  let start = clPos c
      inside p = posLine p == posLine start || posCol p > posCol start
      ts = map tok (takeWhile (inside . tokPos) (dropWhile ((< start) . tokPos) tokens))
  case ([s | TStr s <- ts], [i | TNat i <- ts]) of
    (_:_, []) -> pure txt
    ([], _:_) -> pure nat
    ([], []) -> pure (Atom "no literal")
    _ -> reject "mixed literal kinds need a source-preserving AST"

expr :: Ty -> Env -> Expr -> Infer Ty
expr lit env = go
  where
    -- The parser lowers && and || to conditionals with a literal arm.
    branch (ENat n) | n <= 1 = pure bool
    branch e = go e
    go (EIf _ c t e) = do
      go c >>= unify bool
      a <- branch t
      branch e >>= unify a
      resolve a
    go (EVar _ x) = case lookup x env of
      Just m -> m
      Nothing -> reject ("unknown name " ++ x)
    go (EApp f a) = do
      op <- go f
      go a >>= apply op
    go (ELet _ ds e) = foldM bind env ds >>= \scope -> expr lit scope e
    go (ENat _) | lit == txt || lit == nat = pure lit
    go (EPair (ENat _) xs) | lit == txt = go xs >>= unify txt >> pure txt
    go (EPair a b) = prod <$> go a <*> go b
    go e = reject ("unsupported expression " ++ show e)
    -- Ordered monomorphic values only.
    bind scope d = case (defClauses d,defHeader d,defSig d) of
      ([Clause _ [] e],Nothing,Nothing) -> do
        t <- expr lit scope e
        pure ((defName d,pure t):scope)
      _ -> reject "expected a local value"

bool :: Ty
bool = Atom "Bool"

builtins :: Env
builtins = [ ("append", pure (txt ~> txt ~> txt))
           , ("False", pure bool), ("True", pure bool)
           , ("+", pure (nat ~> nat ~> nat))
           , ("Failed", pure work) ]

definition :: Source -> String -> Infer Def
definition (Source m _) x = do
  d <- maybe (reject ("missing " ++ x)) pure (find ((==x) . defName) (modDefs m))
  -- This pass has no contract elaborator. Never drop part of an interface.
  case (defHeader d,defSig d) of
    (Nothing,Nothing) -> pure d
    _ -> reject ("unsupported interface on " ++ x)

handler :: Source -> String -> Infer Ty
handler = handlerIn []

handlerIn :: Env -> Source -> String -> Infer Ty
handlerIn env m x = do
  d <- definition m x
  args <- replicateM (defArity d) fresh
  result <- fresh
  forM_ (defClauses d) $ \c -> do
    vars <- concat <$> zipWithM patternEnv (clPats c) args
    lit <- literal m c
    expr lit (vars ++ env ++ builtins) (clBody c) >>= unify result
  resolve (foldr (~>) result args)

-- The declaration sees a known Algebra interface with abstract family K.
-- Instantiate both, choice and named afresh at every occurrence.
binary :: (Ty -> Ty) -> (Ty -> Ty -> Ty) -> Ty -> Ty -> Ty
binary k combine p q = k p ~> k q ~> k (combine p q)

description :: Source -> String -> Infer Ty
description m name = do
  d <- definition m name
  case defClauses d of
    [c@(Clause _ ps body)] | length ps == 6 -> do
      names <- forM ps $ \p -> case p of
        PVar _ x -> pure x
        _ -> reject "expected a named parameter"
      field <- fresh
      child <- fresh
      let op f = binary K f <$> fresh <*> fresh
          named = do
            p <- fresh
            pure (txt ~> K p ~> K p)
          env = zip names [pure (K one), op prod, op plus, named, pure field, pure child]
      lit <- literal m c
      result <- expr lit env body
      resolve (field ~> child ~> result)
    _ -> reject "expected a single layer definition"

-- A requirement has a label, an expected open signature and an implementation.
-- Two parameters suffice for these examples. A fresh instantiation of the
-- implementation is used for each check.
data Requirement = Req String (Ty -> Ty -> Ty) (Infer Ty)
type Library = [Requirement]

library :: Source -> (String,String,String,String) -> Library
library = algebra . handler

algebra :: (a -> Infer Ty) -> (a,a,a,a) -> Library
algebra impl (u,b,c,n) =
  [ Req "unit"   (\_ _ -> K one) (impl u)
  , Req "both"   (binary K prod) (impl b)
  , Req "choice" (binary K plus) (impl c)
  , Req "named"  (\p _ -> txt ~> K p ~> K p) (impl n) ]

-- Check the association with a particular declaration separately from
-- the library law. The latter has no knowledge of the declaration.
predicateLibrary :: Source -> (String,String) -> String -> Infer Library
predicateLibrary m@(Source scope _) decl@(foldName,layerName) name = do
  let reserved = [foldName,layerName,"id"]
  when (any ((`elem` reserved) . defName) (modDefs scope)) (reject "shadowed import")
  d <- definition m name
  names@(u,b,c,n) <- either reject pure (PredicateLaw.wiring decl d)
  let lib = library m names
  verify lib (index ~> bool)
  checked <- PredicateLaw.checkHandlers <$> definition m u <*> definition m b
                                       <*> definition m c <*> definition m n
  either reject pure checked
  pure lib

rigidHead :: Ty -> Maybe Ty
rigidHead t@(Atom _) = Just t
rigidHead t@(Rigid _) = Just t
rigidHead (Bin f _ _) = Just (Bin f one one)
rigidHead _ = Nothing

varies :: [Ty] -> Bool
varies ts = length (nub (mapMaybe rigidHead ts)) >= 2

-- Compare all observed signatures at the same path. A change of rigid
-- constructor forces an occurrence of the index. An unresolved variable
-- neither forces a change nor establishes a common constructor.
recover :: [Ty] -> Infer Ty
recover ts
  | varies ts = pure index
  | (t@(Atom _):_) <- ts, all (== t) ts = pure t
  | (t@(Rigid _):_) <- ts, all (== t) ts = pure t
  | (Bin f _ _:_) <- ts, all (sameBin f) ts =
      Bin f <$> recover [a | Bin _ a _ <- ts] <*> recover [b | Bin _ _ b <- ts]
  | otherwise = reject ("declare the family: underdetermined or inconsistent at " ++
                        intercalate ", " (map pretty ts))
  where
    sameBin f (Bin g _ _) = f == g
    sameBin _ _ = False

-- Traverse only the indices of a first-order operation. A substitution
-- may itself contain indices, which belong to the caller's scope.
indicesWith :: Applicative f => (Int -> f Ty) -> Ty -> f Ty
indicesWith f (Index i) = f i
indicesWith f (Bin op a b) = Bin op <$> indicesWith f a <*> indicesWith f b
indicesWith _ t = pure t

atIndices :: (Int -> Ty) -> Ty -> Ty
atIndices f = runIdentity . indicesWith (Identity . f)

at :: Ty -> Ty -> Ty
at template t = atIndices (const t) template

-- A residual operation consumes one or more data arguments. Reject any
-- nested code that would have to be stored in a runtime value.
domain :: Ty -> Bool
domain (Atom _) = True
domain (Rigid _) = True
domain (Index _) = True
domain (Bin f a b) = f `elem` ["×","+"] && domain a && domain b
domain _ = False

operation :: Ty -> Bool
operation (Bin "→" a b) = domain a && (domain b || operation b)
operation _ = False

-- Check each definition from scratch. P and Q may differ, even if all
-- existing callers instantiate them identically.
verify :: Library -> Ty -> Infer ()
verify lib template = do
  unless (operation template) (reject "expected a first-order operation")
  forM_ lib $ \(Req label spec impl) ->
    mapStateT (first ((label ++ ": ") ++)) $ do
      -- Captures must stay independent of these arbitrary domains.
      _ <- hide $ \p -> hide $ \q -> do
        impl >>= unify (specialize template (spec (domainOf p) (domainOf q)))
        pure (simple one)
      pure ()

-- First-order approximation: instantiate each requirement at unit. Assign
-- one shared unknown to each syntactically distinct application of K.
-- The solver has no knowledge of particular handlers or index constructors.
inferFamily :: Library -> Infer Ty
inferFamily lib = do
  let requirements = [(label, spec one one, impl) | Req label spec impl <- lib]
      indices (K d) = [d]
      indices (Bin _ a b) = indices a ++ indices b
      indices _ = []
      keys = nub [d | (_,ty,_) <- requirements, d <- indices ty]
  unless (varies keys) (reject "declare the family: insufficient index variation")
  -- Probing is speculative. A shared capture must not retain an equation
  -- imposed by choosing unit. Recovery returns no flexible unknowns.
  before <- get
  vars <- replicateM (length keys) fresh
  let replace (K d) = maybe (reject "missing index") pure (lookup d (zip keys vars))
      replace (Bin f a b) = Bin f <$> replace a <*> replace b
      replace t = pure t
  forM_ requirements $ \(label,ty,impl) -> do
    wanted <- replace ty
    mapStateT (first ((label ++ ": ") ++)) (impl >>= unify wanted)
  candidate <- mapM resolve vars >>= recover
  put before
  verify lib candidate
  pure candidate

-- Binding K is substitution, not unification with a higher-order unknown.
-- This test leaves the two domain arguments to ordinary unification.
specialize :: Ty -> Ty -> Ty
specialize family ty = case ty of
  K t -> at family t
  Bin f p q -> Bin f (specialize family p) (specialize family q)
  List a -> List (specialize family a)
  AtLeast n a -> AtLeast n (specialize family a)
  _ -> ty

source :: String -> String -> IO Source
source file s = either fail pure (Source <$> parseModule file s <*> lexSource file s)

load :: FilePath -> IO Source
load file = readFile file >>= source file

expect :: (Eq a, Show a) => String -> a -> Either String a -> IO ()
expect label wanted actual = unless (actual == Right wanted) $
  fail (label ++ " expected " ++ show wanted ++ ", got " ++ show actual)

refuse :: String -> String -> Either String Ty -> IO ()
refuse label reason actual = case actual of
  Left msg | reason `isInfixOf` msg -> putStrLn (label ++ " rejected: " ++ msg)
  _ -> fail (label ++ " expected failure containing " ++ reason ++ ", got " ++ show actual)

treeIndex :: Ty -> Ty -> Ty
treeIndex a r = plus one (prod r (prod a r))

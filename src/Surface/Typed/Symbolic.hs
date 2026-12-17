-- | Bounded evaluation of checked, resolved definitions for equational
-- proofs. Each proof fragment supplies its own opaque data and operations.
module Surface.Typed.Symbolic
  ( Tree(..), Symbol(..), Witness(..), Defs, Environment, Proof, bad, tick, tree, apply, call, evaluate
  , opaquePattern ) where

import Control.Monad (foldM, unless, when, zipWithM)
import Control.Monad.State.Strict (StateT, get, put, lift)
import Data.List (isPrefixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Surface.Resolve (fvDef)
import Surface.Syntax

data Tree a = Z | Pair (Tree a) (Tree a) | Unknown a deriving (Eq,Show)
-- A checked builder's identity includes the ordered identities of its
-- inputs. A parent view changes the selector, preserving that identity.
data Witness = Witness String [Witness] deriving (Eq,Show)
data Symbol a = Data (Tree a) | Fn (Symbol a -> Proof (Symbol a)) | Bundle Witness (Symbol a)
type Environment a = [(String,Symbol a)]
type Defs = M.Map String Def
type Proof = StateT Int (Either String)

bad :: String -> Proof a
bad = lift . Left

tick :: Proof Int
tick = do
  n <- get
  when (n <= 0) (bad "symbolic expansion limit")
  put (n-1)
  pure n

tree :: Symbol a -> Proof (Tree a)
tree (Data t) = pure t
tree _ = bad "unapplied operation"

apply :: Symbol a -> Symbol a -> Proof (Symbol a)
apply (Fn f) x = tick >> f x
apply (Bundle _ v) x = apply v x
apply _ _ = bad "expected an operation"

call :: Symbol a -> [Symbol a] -> Proof (Symbol a)
call = foldM apply

numeral :: Integral n => n -> Tree a
numeral 0 = Z
numeral n = Pair Z (numeral (n-1))

-- A provider with a visible description can retry this failure after
-- an exhaustive constructor split. Other evaluation failures stand.
opaquePattern :: String
opaquePattern = "pattern inspects an opaque argument"

match :: Pat -> Symbol a -> Proof (Maybe (Environment a))
match PWild _ = pure (Just [])
match (PVar _ n) v = pure (Just [(n,v)])
match _ (Data Unknown{}) = bad opaquePattern
match (PCheckedNat n) x = match (PNat n) x
match (PNat 0) (Data Z) = pure (Just [])
match (PNat _) (Data Z) = pure Nothing
match (PNat 0) (Data Pair{}) = pure Nothing
match (PNat n) x@(Data Pair{}) = match (PPair (PNat 0) (PNat (n-1))) x
match (PPair a b) (Data (Pair x y)) = do
  l <- match a (Data x)
  case l of
    Nothing -> pure Nothing
    Just ps -> fmap (ps ++) <$> match b (Data y)
match (PPair _ _) (Data Z) = pure Nothing
match _ _ = bad "unsupported pattern"

-- Globals have been resolved by Surface.Typed. Evaluate every global
-- with a fresh lexical scope, retaining only the proof's explicit global bindings.
evaluate :: Defs -> Environment a -> Environment a -> Expr -> Proof (Symbol a)
evaluate defs special = expr
  where
    global n | Just v <- lookup n special = pure v
    global "Unit" = pure (Data Z)
    global "fst" = pure (projection const)
    global "snd" = pure (projection (flip const))
    global "Nil" = pure (Data Z)
    global "Cons" = pure (Fn (\a -> pure (Fn (\b -> pair a b))))
    global n = case M.lookup n defs of
      Just d | Nothing <- defHeader d -> do
        tick
        v <- collect [] (defArity d) (defClauses d) []
        pure (if "@@view." `isPrefixOf` n then view v else v)
      _ -> bad ("unsupported global " ++ n)
    view f = Fn $ \x -> case x of
      Bundle w v -> Bundle w <$> apply f v
      _ -> apply f x
    projection f = Fn $ \v -> tree v >>= \t -> case t of
      Pair a b -> pure (Data (f a b))
      _ -> bad "projection of an opaque argument"
    collect env 0 cs args = select env cs (reverse args)
    collect env n cs args = pure (Fn (\a -> collect env (n-1) cs (a:args)))
    select _ [] _ = bad "uncovered patterns"
    select env (Clause _ ps body:cs) args = do
      unless (length ps == length args) (bad "wrong clause arity")
      parts <- zipWithM match ps args
      case sequence parts of
        Nothing -> select env cs args
        Just locals -> expr (concat locals ++ env) body
    pair a b = Data <$> (Pair <$> tree a <*> tree b)
    -- Checked local definitions are in dependency order. Never resolve
    -- a recursive reference to an outer binding of the same name.
    bindings env [] = pure env
    bindings env rest@(d:ds)
      | Nothing <- defHeader d, S.disjoint (fvDef d) (S.fromList (map defName rest)) = do
          v <- collect env (defArity d) (defClauses d) []
          bindings ((defName d,v):env) ds
      | otherwise = bad "unsupported local recursion or contract"
    expr env e = tick >> case e of
      EVar _ n -> maybe (global n) pure (lookup n env)
      EApp f x -> do fn <- expr env f; arg <- expr env x; apply fn arg
      EPair a b -> do x <- expr env a; y <- expr env b; pair x y
      ENat n | n <= 4096 -> pure (Data (numeral n))
      ELam p ps body -> collect env (length ps) [Clause p ps body] []
      ELet _ ds body -> bindings env ds >>= flip expr body
      ECase p x bs -> do
        v <- expr env x
        select env [Clause p [pat] b | (pat,b) <- bs] [v]
      EIf _ cond yes no -> do
        t <- expr env cond >>= tree
        case t of
          Z -> expr env no
          Pair _ _ -> expr env yes
          _ -> bad "branch on an opaque result"
      _ -> bad "unsupported expression"

-- | Experimental elaboration of provider obligations for the shared checker.
module EquationStudy
  ( Rule, Goal, Shape(..), rule, obligation, client, Proof(..), Side(..)
  , search, replay, uses, probes, nodes ) where

import Control.Monad (forM,unless)
import Data.List (nub)
import Surface.Typed.Proof
import Surface.Parser (Equation(..),Relation(..))
import Surface.Syntax (Expr)
import Surface.Typed.Types hiding (instantiate)
import StudyTerms (Methods,Layer(..),Term(..),expand,expandClient)

data Shape = Carrier Int | Layers [Int]

infer :: [(String,Type)] -> Term -> Infer ExprT
infer env (Parameter n) | Just t <- lookup n env = pure (At t (Param n))
infer _ (Parameter n) = reject ("unknown variable " ++ n)
infer _ (Constant key sig) = do
  t <- open sig
  wellFormed t
  pure (At t (Global key))
infer env (Apply f x) = do
  op <- infer env f
  v <- infer env x
  out <- fresh
  unify (ty op) (ty v ~> out)
  pure (At out (App op v))

type ReadTerm = [String] -> Expr -> Infer Term

check :: (Type -> Type) -> ReadTerm -> [(String,Type)] -> Equation -> Infer Goal
check close readTerm env (Equation p name xs [] (Equal l r)) = at p name $ do
  unless (length xs == length (nub xs)) (reject "duplicate binder")
  let side e = readTerm xs e >>= infer env
  a <- side l
  b <- side r
  unify (ty a) (ty b)
  (,) <$> finish close a <*> finish close b
check _ _ _ _ = reject "expected an unconditional equality"

binders :: Equation -> Infer [(String,Type)]
binders (Equation _ _ xs _ _) = forM xs $ \x -> do t <- fresh; pure (x,t)

rule :: Methods -> Layer -> Equation -> Either String Rule
rule ms w@(Input name i) eq@(Equation _ label _ _ _) | i >= 0 = run $ do
  env <- binders eq
  Rule (name ++ "." ++ label) <$> check id (expand ms w) env eq
rule _ _ _ = Left "only input implementations supply rules"

-- Determine the advertised law at an opaque carrier BEFORE looking at
-- the proposed methods. Recheck both the binders and result at that
-- exact generality after replacing the opaque type by its representation.
obligation :: Methods -> Shape -> Layer -> Equation -> Either String Goal
obligation ms shape target eq = run $ do
  let project (T "@app" [Rigid (-1),a]) | Layers ks <- shape =
        foldr (application . Rigid) (project a) ks
      project (Rigid (-1)) | Carrier k <- shape = Rigid k
      project (T n ts) = T n (map project ts)
      project t = t
  env <- binders eq
  (declared,_) <- check freeze (expand ms (Input "result" (-1))) env eq
  fixed <- forM env $ \(n,t) -> do s <- resolve t; pure (n,project (freeze s))
  let side xs e = expand ms target xs e >>= infer fixed
  case eq of
    Equation p name xs [] (Equal l r) -> at p name $ do
      left <- side xs l
      right <- side xs r
      mapM_ (unify (project (ty declared)) . ty) [left,right]
      (,) <$> finish freeze left <*> finish freeze right
    _ -> reject "expected an unconditional equality"

client :: Methods -> [(String,Layer)] -> Equation -> Either String Goal
client ms ws (Equation p name xs guards goal) = run $ do
  let vs = filter (`notElem` map fst ws) xs
      e = Equation p name vs guards goal
  unless (length xs == length (nub xs) && length ws == length (nub (map fst ws)) &&
          all ((`elem` xs) . fst) ws)
    (reject "invalid witness binders")
  env <- binders e
  check freeze (expandClient ms ws) env e

uses :: Proof -> [String]
uses Same = []
uses (Point p) = uses p
uses (Cong p q) = uses p ++ uses q
uses (Use _ key p q) = uses p ++ [key] ++ uses q

probes :: Proof -> Int
probes Same = 0
probes (Point p) = 1 + probes p
probes (Cong p q) = probes p + probes q
probes (Use _ _ p q) = probes p + probes q

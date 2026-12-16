-- Shared front end and original first-order baseline for the composition
-- and equational calculus studies.
module StudyTerms (Layer(..), Term(..), Methods, expand, expandClient, Mode(..), encode, prove) where

import Control.Monad (forM,unless)
import Data.List (isPrefixOf,nub)
import Surface.Parser
import Surface.Syntax
import qualified Surface.Typed.Equation as Q
import Surface.Typed.Types

-- A rigid type (or unary constructor) and a witness identity are separate.
-- Two choices can share a type without sharing any equations.
data Layer = Input String Int | Build [(String,Def)] [Layer]
data Term = Parameter String | Constant String Type | Apply Term Term
type Methods = [(String,Type)]

-- Expand a checked, straight-line method on the payload. In the source
-- equations the receiver is implicit. In resolved definitions it is the
-- first argument of the actual prelude selector, possibly via a view.
expand :: Methods -> Layer -> [String] -> Expr -> Infer Term
expand ms target = translate ms (Just target) []

expandClient :: Methods -> [(String,Layer)] -> [String] -> Expr -> Infer Term
expandClient ms = translate ms Nothing

translate :: Methods -> Maybe Layer -> [(String,Layer)] -> [String] -> Expr -> Infer Term
translate ms target evidence params = law
  where
    law e = case Q.spine e of
      (EVar _ n,xs) -> do
        let (receiverLayer,operands) = case (target,xs) of
              (Nothing,EVar _ w:rest) | Just layer <- lookup w evidence,
                                        n `elem` map fst ms -> (Just layer,rest)
              _ -> (target,xs)
        args <- mapM law operands
        let a = Slot 0; b = Slot 1; c = Slot 2
            call t = pure (foldl Apply t args)
        case n of
          _ | n `elem` params -> call (Parameter n)
          "id" -> call (Constant "id" (a ~> a))
          "compose" -> call (Constant "compose" ((b ~> c) ~> (a ~> b) ~> a ~> c))
          _ | Just layer <- receiverLayer -> method layer n args
            | otherwise -> reject ("expected explicit evidence for " ++ n)
      _ -> reject "expected applicative terms"
    method (Input w i) n args | Just t <- lookup n ms =
      pure (foldl Apply (Constant (w ++ "." ++ n) (Q.methodType (Rigid i) t)) args)
    method (Build ds inputs) n args
      | Just d <- lookup n ds, Nothing <- defHeader d,
        [Clause _ ps body] <- defClauses d,
        let names = [x | PVar _ x <- ps], length names == length ps,
        let (dicts,formals) = splitAt (length inputs) names,
        length dicts == length inputs, length args >= length formals = do
          f <- local (zip dicts inputs) (zip formals args) body
          pure (foldl Apply f (drop (length formals) args))
    method _ n _ = reject ("unsupported method or partial definition " ++ n)
    receiver (EApp (EVar _ v) x) | "@@view." `isPrefixOf` v = receiver x
    receiver (EVar _ x) = pure x
    receiver _ = reject "expected evidence parameter"
    local ds scope e = case Q.spine e of
      (EVar _ x,xs) | Just v <- lookup x scope ->
        foldl Apply v <$> mapM (local ds scope) xs
      (EVar _ f,d:xs)
        | Just n <- lookup f [("@Prelude." ++ m,m) | (m,_) <- ms] -> do
            x <- receiver d
            input <- maybe (reject "unknown witness") pure (lookup x ds)
            mapM (local ds scope) xs >>= method input n
      _ -> reject "unsupported resolved expression"

-- Tag every subterm with its inferred type. A rule's type variables are
-- matchable, a goal's variables are rigid, and witness identities never
-- participate in substitution. Types and term variables have disjoint tags.
data Mode = Schema | Goal

encode :: Mode -> Methods -> Layer -> Equation -> Infer (Relation Q.Term)
encode mode ms target (Equation p name xs [] (Equal l r)) = at p name $ do
  unless (length xs == length (nub xs)) (reject "duplicate variable")
  env <- forM xs $ \x -> do t <- fresh; pure (x,t)
  let variable key = case mode of
        Schema -> Q.V key
        Goal -> Q.Op key []
      sort (Var i) = pure (variable ("type:" ++ show i))
      sort (Rigid i) = pure (Q.Op ("carrier:" ++ show i) [])
      sort (T n ts) = Q.Op ("type constructor:" ++ n) <$> mapM sort ts
      sort Slot{} = reject "unopened template"
      typed t body = (t,Q.Op ":" <$> sequence [resolve t >>= sort,body])
      infer (Parameter x) | Just t <- lookup x env =
        pure (typed t (pure (variable ("term:" ++ x))))
      infer (Parameter _) = reject "unbound variable"
      infer (Constant key template) = do
        t <- open template
        pure (typed t (pure (Q.Op key [])))
      infer (Apply f x) = do
        (op,fn) <- infer f
        (arg,v) <- infer x
        out <- fresh
        unify op (arg ~> out)
        pure (typed out (Q.Op "apply" <$> sequence [fn,v]))
      side e = expand ms target xs e >>= infer
  (a,left) <- side l
  (b,right) <- side r
  unify a b
  Equal <$> left <*> right
encode _ _ _ _ = reject "only unconditional equalities"

prove :: Methods -> [(Layer,[Equation])] -> Layer -> Equation -> Either String Bool
prove ms hypotheses target goal = run $ do
  rs <- sequence [Q.Rule name xs [] <$> encode Schema ms w eq |
                  (w,laws) <- hypotheses,eq@(Equation _ name xs _ _) <- laws]
  g <- encode Goal ms target goal
  unless (all Q.small g) (reject "goal exceeds the solver budget")
  pure (Q.provable rs [] g)

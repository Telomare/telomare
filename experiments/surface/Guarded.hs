-- Use a checked public equation to discharge the callback obligations
-- of a concrete client. Only the proof sees the equation's right side.
module Guarded (checkClient, checkPredicate, typed, matchFields) where

import Control.Monad (guard, unless, zipWithM)
import Data.List (nub, sort)
import qualified Data.Map as Map
import Data.Maybe (mapMaybe)
import Families (bool, expr)
import OrderLaw (Ordered, observations)
import PublicLaw (Law, arity, equation)
import Sealing (enter)
import Surface.Compile (Loaded(..), compileLoaded)
import Surface.Syntax
import SyntaxStudy (binding, studyPrelude)
import Unify (Ty(..), nat, run, unify, (~>))

spine :: Expr -> (Expr,[Expr])
spine = go []
  where
    go xs (EApp f x) = go (x:xs) f
    go xs f = (f,xs)

-- Match a public observer and its builders. Each formal field must
-- occur once, so we can pass the actual expressions as strict arguments
-- in source order, including fields the predicate will never visit.
matchFields :: Expr -> Law -> Maybe (Pos,Expr,[(String,Expr)])
matchFields actual law = do
  let (_,params,lhs,_) = equation law
  p:fields <- pure params
  (EVar _ observer,EVar _ policy:patterns) <- pure (spine lhs)
  (EVar site name,callback:args) <- pure (spine actual)
  guard (name == observer && notElem observer params && policy == p &&
         not (null args) && length patterns == length args)
  let builder pat arg = do
        (EVar _ f,xs) <- pure (spine pat)
        (EVar _ g,ys) <- pure (spine arg)
        guard (f == g && length xs == length ys && notElem f params)
        let field (EVar _ x) = Just x
            field _ = Nothing
        names <- mapM field xs
        pure (zip names ys)
  pairs <- concat <$> zipWithM builder patterns args
  guard (sort (map fst pairs) == sort fields)
  pure (site,callback,pairs)

match :: Expr -> Law -> Maybe (Law,Def,Expr,[Expr])
match actual law = do
  (site,callback,pairs) <- matchFields actual law
  let (pos,params,_,rhs) = equation law
  p:fields <- pure params
  let allowed (EIf _ x y (ENat 0)) = allowed x && allowed y
      allowed (EVar _ x) = elem x ["True","False"]
      allowed e = case spine e of
        (EVar _ f,xs) -> f == p && all isField xs
        _ -> False
      isField (EVar _ x) = elem x fields
      isField _ = False
      (names,values) = unzip pairs
  guard (allowed rhs)
  let helper = (binding "@ordered" (p:names) rhs) {defPos = pos}
      use = foldl EApp (EVar site "@ordered") (callback:values)
  pure (law,helper,use,values)

-- Validate the small Nat/Bool fragment even for unused arguments and
-- callbacks. The ordinary compiler checks contracts, including mod's.
typed :: [String] -> Ty -> Expr -> Either String ()
typed names expected e = do
  let binary result = pure (nat ~> nat ~> result)
      scope = [(x,pure nat) | x <- names] ++ [("True",pure bool),("False",pure bool)]
              ++ [(x,binary bool) | x <- [">","<","=="]]
              ++ [(x,binary nat) | x <- ["+","mod"]]
  run (expr nat scope e >>= unify expected)

checkPredicate :: Int -> Def -> Either String ()
checkPredicate n (Def _ _ [Clause _ ps body] header Nothing) = do
  let names = [x | PVar _ x <- ps]
  unless (length ps == n && length (nub names) == n) (Left "expected a fully applied predicate")
  typed names bool body
  case header of
    Nothing -> pure ()
    Just (Header _ params (Just pre) Nothing Nothing)
      | length params == n && [x | PVar _ x <- params] == names -> typed names bool pre
    _ -> Left "expected a simple predicate precondition"
checkPredicate _ _ = Left "expected one predicate equation"

-- The host fixes the caller's entry conditions. No provider or traversal
-- implementation is supplied. The proof program cannot be used as a plan.
checkClient :: (String,Ordered) -> Module -> Module -> Either String ()
checkClient (owner,ordered) host (Module [(_,imported)] [] [predicate,trial])
  | [clause@(Clause _ [PVar _ x] body)] <- defClauses trial
  , Def "trial" _ _ Nothing Nothing <- trial = do
    let (api,laws) = observations ordered
        public = map fst (enter (Rigid 0) api)
        local = [x,defName predicate,"trial"]
    unless (nub local == local && notElem "mod" public && all (flip notElem ("mod":public)) local)
      (Left "shadowed observer, builder or predicate")
    unless (owner == imported && map snd (modImports host) == ["Client"])
      (Left "unexpected client or host import")
    case spine body of
      (EVar _ _, EVar _ f:_) | f == defName predicate -> pure ()
      _ -> Left "expected the client's named predicate"
    (law,helper,use,values) <- case mapMaybe (match body . fst) laws of
      [proof] -> Right proof
      [] -> Left "no matching ordered equation"
      _ -> Left "ambiguous ordered equation"
    arity api law >>= flip checkPredicate predicate
    mapM_ (typed [x] nat) values
    prelude <- studyPrelude
    let trial' = trial {defClauses = [clause {clBody = use}]}
        client = Module [] [] [predicate,helper,trial']
        modules = Map.fromList [("Client",client),("Host",host)]
    () <$ compileLoaded (Loaded prelude modules "Host")
checkClient _ _ _ = Left "expected a predicate and a unary trial"

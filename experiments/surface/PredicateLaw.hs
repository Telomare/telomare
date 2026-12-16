-- Check the predicate library independently of any particular layer.
module PredicateLaw (Handlers, wiring, checkHandlers) where

import Control.Monad (forM_, unless)
import Data.List (nub)
import Surface.Syntax

type Handlers = (String,String,String,String)

require :: Bool -> String -> Either String ()
require ok msg = unless ok (Left msg)

plain :: Def -> Either String [Clause]
plain d = case (defHeader d,defSig d) of
  (Nothing,Nothing) -> Right (defClauses d)
  _ -> Left "expected an unrestricted definition"

-- The caller supplies the matching fold and description for the declaration.
-- The experiment assumes resolved imports for those names and prelude id.
wiring :: (String,String) -> Def -> Either String Handlers
wiring (foldName,layerName) d = do
  cs <- plain d
  case cs of
    [Clause _ [PVar _ p] (EApp (EVar _ f) step)] -> case spine step [] of
      Just [layer,u,b,c,n,q,child] -> do
        require ((f,layer) == (foldName,layerName)) "wrong declaration"
        require (p == q && child == "id") "expected the field predicate and child result"
        require (p `notElem` [f,layer,u,b,c,n,child]) "shadowed binding"
        pure (u,b,c,n)
      _ -> Left "expected an application of the layer"
    _ -> Left "expected a fold"
  where
    spine (EApp g (EVar _ x)) xs = spine g (x:xs)
    spine (EVar _ g) xs = Just (g:xs)
    spine _ _ = Nothing

-- Abstract input values can only be observed through their own predicates.
-- Both arms must be in the fragment even when a test is constant.
type Test = (String,String)
evaluate :: [(Test,Bool)] -> Expr -> Either String Bool
evaluate env = go
  where
    go (EVar _ "True") = Right True
    go (EVar _ "False") = Right False
    go (ENat 1) = Right True
    go (ENat 0) = Right False
    go (EApp (EVar _ f) (EVar _ x)) =
      maybe (Left "unexpected field observation") Right (lookup (f,x) env)
    go (EIf _ c t e) = do
      cond <- go c
      yes <- go t
      no <- go e
      pure (if cond then yes else no)
    go _ = Left "unsupported predicate expression"

table :: String -> [Test] -> Expr -> Either String ()
table label tests body = do
  let names = concatMap (\(f,x) -> [f,x]) tests
  require (nub names == names) "shadowed binder"
  forM_ (sequence (replicate (length tests) [False,True])) $ \bits -> do
    result <- evaluate (zip tests bits) body
    require (result == and bits) (label ++ " fails on " ++ show bits)

-- The old surface needs fallback clauses for malformed payloads. They
-- cannot match a value of the proposed product or sum domain.
checkHandlers :: Def -> Def -> Def -> Def -> Either String ()
checkHandlers u b c n = do
  us <- plain u
  case us of
    [Clause _ [PWild] body] -> table "unit" [] body
    _ -> Left "unsupported unit"
  bs <- plain b
  case bs of
    [Clause _ [PVar _ a,PVar _ z,PPair (PVar _ x) (PVar _ y)] body, fallback]
      | catchAll fallback -> table "both" [(a,x),(z,y)] body
    _ -> Left "unsupported product"
  cs <- plain c
  case cs of
    [Clause _ [PVar _ a,PWild,PCon _ "L" [PVar _ x]] l,
     Clause _ [PWild,PVar _ z,PCon _ "R" [PVar _ y]] r, fallback]
      | catchAll fallback -> do
          table "left" [(a,x)] l
          table "right" [(z,y)] r
    _ -> Left "unsupported sum"
  ns <- plain n
  case ns of
    [Clause _ [PWild,PVar _ p] (EVar _ q)] | p == q -> pure ()
    _ -> Left "name must preserve its predicate"
  where
    catchAll (Clause _ [PWild,PWild,PWild] (EVar _ "False")) = True
    catchAll _ = False

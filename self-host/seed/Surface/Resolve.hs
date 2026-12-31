-- | Names in erased source: the free ones, what a definition needs, and
-- which definitions are recursive (item 11).
module Surface.Resolve (fvExpr, fvDef, reachableDefs, recursiveDefs, patVars, builtinNames) where

import Data.Graph (SCC (..), stronglyConnComp)
import qualified Data.Map as M
import qualified Data.Set as S

import Surface.Syntax

builtinNames :: [String]
builtinNames = ["+", "-", "*", "/", "%", "==", "/=", "<", "<=", ">", ">=", "fst", "snd"]

patVars :: Pat -> [String]
patVars p = case p of
  PVar _ x -> [x]
  PPair a b -> patVars a ++ patVars b
  PCon _ _ ps -> concatMap patVars ps
  _ -> []

under :: [Pat] -> S.Set String -> S.Set String
under ps body = body `S.difference` S.fromList (concatMap patVars ps)

fvExpr :: Expr -> S.Set String
fvExpr e = case e of
  EVar _ x -> S.singleton x
  ENat _ -> S.empty
  EApp a b -> S.union (fvExpr a) (fvExpr b)
  ELam _ ps b -> under ps (fvExpr b)
  ELet _ ds b -> S.unions (fvExpr b : map fvDef ds) `S.difference` S.fromList (map defName ds)
  EIf _ a b c -> S.unions [fvExpr a, fvExpr b, fvExpr c]
  ECase _ s alts -> S.unions (fvExpr s : [under [p] (fvExpr b) | (p, b) <- alts])
  EPair a b -> S.union (fvExpr a) (fvExpr b)
  EAnn _ a _ -> fvExpr a

-- | Free names of a definition (its own name included if it recurses).
fvDef :: Def -> S.Set String
fvDef d = S.unions [under ps (fvExpr b) | Clause _ ps b <- defClauses d]

-- | Transitive dependencies within one scope, including the roots.
reachableDefs :: M.Map String Def -> [String] -> S.Set String
reachableDefs defs = reach S.empty
  where
    reach seen [] = seen
    reach seen (n:ns)
      | S.notMember n seen, Just d <- M.lookup n defs =
          reach (S.insert n seen) (S.toList (fvDef d) ++ ns)
      | otherwise = reach seen ns

-- | The definitions that can reach themselves. Form the groups at the scope
-- where the names are bound. A local helper calling its enclosing function
-- contributes a free reference to that function and need not become a
-- separate recursive instance.
recursiveDefs :: [Def] -> [Def] -> S.Set Pos
recursiveDefs prelude defs = S.fromList (concatMap cycles (stronglyConnComp edges))
  where
    cycles (CyclicSCC ps) = ps
    cycles _ = []
    edges = concat [store (own defs outer) defs, store outer prelude]
    outer = own prelude M.empty
    own ds scope = M.union (M.fromList [(defName d, Just (defPos d)) | d <- ds]) scope
    bind ps scope = M.union (M.fromList [(x, Nothing) | x <- concatMap patVars ps]) scope
    store scope = concatMap (def scope)
    def scope d =
      (defPos d, defPos d, [p | n <- S.toList (fvDef d), Just (Just p) <- [M.lookup n scope]]) :
      concat [expr (bind ps scope) b | Clause _ ps b <- defClauses d]
    expr scope e = case e of
      EVar{} -> []
      ENat{} -> []
      EApp a b -> expr scope a ++ expr scope b
      ELam _ ps b -> expr (bind ps scope) b
      ELet _ ds b -> let inner = own ds scope in store inner ds ++ expr inner b
      EIf _ a b c -> concatMap (expr scope) [a, b, c]
      ECase _ s alts -> expr scope s ++ concat [expr (bind [p] scope) b | (p, b) <- alts]
      EPair a b -> expr scope a ++ expr scope b
      EAnn _ a _ -> expr scope a

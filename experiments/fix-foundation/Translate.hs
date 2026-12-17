-- Experimental elaboration for one closed group of regular data types.
-- Only the fixture fragment is covered. There is no import or export rewriting.
module Translate (expand) where

import Control.Monad (unless)
import Data.List (elemIndex)
import Surface.Parser
import Surface.Syntax

expand :: TypedModule -> Either String TypedModule
expand src = do
  let m = typedBody src
      group = zip (modData m) (parameters src)
      names = map (ddName . fst) group
      count = length names
      layer i = names !! i ++ "Layer"
      var = EVar noPos
      app = foldl EApp
      later i = [i+1 .. count-1]
      slot i = "child" ++ show i
      -- In layer i, the later types and i itself are parameters.
      -- Eliminate earlier equations by plugging in their fixed points.
      -- At the public boundary (cut = count), close all the equations.
      solve cut args i
        | i >= cut = var (slot i)
        | otherwise = EApp (var "Fix")
            (app (var (layer i)) (args ++ map (solve cut args) (later i)))
      spine args (EApp f x) = spine (x:args) f
      spine args e = (e,args)
      ty cut vs e = case spine [] e of
        (EVar _ n,args) | Just j <- elemIndex n names -> do
          unless (length args == length (snd (parameters src !! j)))
            (Left "partial application of a recursive type")
          unless (cut == count || and (zipWith same args vs))
            (Left "changing parameters on a recursive edge")
          xs <- mapM (ty cut vs) args
          pure (solve cut xs j)
        _ -> case e of
          EApp f x -> EApp <$> ty cut vs f <*> ty cut vs x
          EPair a b -> EPair <$> ty cut vs a <*> ty cut vs b
          _ -> pure e
      same (EVar _ x) y = x == y
      same _ _ = False
      decl i (d,(_,vs)) = do
        fields <- mapM (traverse (mapM (ty i vs))) (ddCons d)
        pure (d {ddName = layer i, ddCons = fields},
              (layer i,vs ++ map slot (later i) ++ [slot i]))
      ctors = [(c,length args) | d <- modData m, (c,args) <- ddCons d]
      wrap p x = EApp (EVar p "PackFix") x
      pat (PCon p n ps) | Just _ <- lookup n ctors = PCon p "PackFix" [PCon p n (map pat ps)]
                        | otherwise = PCon p n (map pat ps)
      pat (PPair a b) = PPair (pat a) (pat b)
      pat p = p
      expr e = case e of
        EVar p n | Just arity <- lookup n ctors ->
          let xs = ["@field" ++ show k | k <- [1..arity]]
              body = wrap p (app e (map (EVar p) xs))
          in if null xs then body else ELam p (map (PVar p) xs) body
        EApp f x -> EApp (expr f) (expr x)
        EPair a b -> EPair (expr a) (expr b)
        EIf p c a b -> EIf p (expr c) (expr a) (expr b)
        ECase p x alts -> ECase p (expr x) [(pat a,expr b) | (a,b) <- alts]
        ELam p ps b -> ELam p (map pat ps) (expr b)
        ELet p ds b -> ELet p (map clauses ds) (expr b)
        _ -> e
      clauses d = d {defClauses = [Clause p (map pat ps) (expr b) | Clause p ps b <- defClauses d]}
      definition d = do
        sig <- traverse (mapM (ty count [])) (defSig d)
        pure ((clauses d) {defSig = sig})
  unless (null (modImports m) && exports src == Nothing && null (wireAliases src)
          && null (interfaces src) && null (implementations src) && null (equations src))
    (Left "expected a closed fixture")
  case parameters src of
    [] -> Left "no data group"
    (_,vs):rest -> unless (all ((== length vs) . length . snd) rest)
      (Left "expected uniform arity")
  (ds,ps) <- unzip <$> sequence (zipWith decl [0..] group)
  defs <- mapM definition (modDefs m)
  pure src {parameters = ps, typedBody = m {modData = ds, modDefs = defs}}

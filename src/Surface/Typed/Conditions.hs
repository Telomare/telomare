-- | Publish explicit source contracts. Inferred requirements stay at uses.
module Surface.Typed.Conditions (published) where

import Control.Monad (unless)
import Data.List (intercalate)
import qualified Data.Set as S
import Surface.Resolve (contractNames)
import Surface.Syntax

spine :: Expr -> (Expr,[Expr])
spine = go []
  where
    go args (EApp f x) = go (x:args) f
    go args f = (f,args)

published :: S.Set String -> Def -> Either String String
published hidden d = case defHeader d of
  Nothing -> Right ""
  Just h -> do
    let facts = [e | Just e <- [hdRequires h,hdEnsures h]]
        visible = S.disjoint hidden . contractNames (hdParams h)
        params = unwords (map pat (hdParams h))
        clause label body = maybe "" (\e -> " " ++ label ++ " " ++ render e) body
    unless (visible facts) $
      Left (show (defPos d) ++ ": private name in public contract of " ++ defName d ++
            ". Give the operation a contract using public inputs.")
    let rank = case hdDecreasing h of
          Just e | visible [e] -> "decreasing " ++ render e
          _ -> ""
        rules = clause "requires" (hdRequires h) ++ clause "ensures" (hdEnsures h)
    pure (case (null facts,rank) of
        (True,"") -> ""
        (True,_) -> defName d ++ " " ++ rank
        _ -> unwords (filter (not . null) [defName d,params ++ rules,rank]))
  where
    render (EVar _ x) = x
    render (ENat n) = show n
    render EUnreachable = "<unreachable>"
    render (EPair a b) = "(" ++ render a ++ ", " ++ render b ++ ")"
    render (EAnn _ e _) = render e
    render (EIf _ c a b) = "(if " ++ render c ++ " then " ++ render a ++ " else " ++ render b ++ ")"
    render (ELam _ ps e) = "\\" ++ unwords (map pat ps) ++ " -> " ++ render e
    render (ECase _ e arms) = "case " ++ render e ++ " of " ++
      intercalate " | " [pat p ++ " -> " ++ render b | (p,b) <- arms, visible b]
    render (ELet _ ds e) = "let " ++ intercalate ", " (map defName ds) ++ " in " ++ render e
    render expr@EApp{} = case spine expr of
      (EVar _ "@literal",[ENat n]) -> show n
      (EVar _ op,[a,b]) | op `elem` ["+","-","*","/","%","<","<=",">",">=","==","/="] ->
        "(" ++ render a ++ " " ++ op ++ " " ++ render b ++ ")"
      (f,args) -> "(" ++ unwords (map render (f:args)) ++ ")"
    visible EUnreachable = False
    visible _ = True

pat :: Pat -> String
pat (PVar _ x) = x
pat PWild = "_"
pat (PNat n) = show n
pat (PCheckedNat n) = show n
pat (PPair a b) = "(" ++ pat a ++ ", " ++ pat b ++ ")"
pat (PCon _ n []) = n
pat (PCon _ n ps) = "(" ++ unwords (n:map pat ps) ++ ")"

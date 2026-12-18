-- | Reconstruct candidate preconditions from proof obligations. These
-- expressions are suggestions to the prover, never assumed without checking
-- the complete provider at arbitrary inputs.
module Surface.Typed.Conditions (suggest, published, matching) where

import Control.Monad (unless)
import Data.List (intercalate, isPrefixOf)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Surface.Resolve (fvExpr)
import Surface.Syntax

spine :: Expr -> (Expr,[Expr])
spine = go []
  where
    go args (EApp f x) = go (x:args) f
    go args f = (f,args)

-- Only substitute through the binder-free fragment. The caller may
-- still contain arbitrary expressions, each checked in its original scope.
replace :: [(String,Expr)] -> Expr -> Maybe Expr
replace env = go
  where
    go e@(EVar _ x) = Just (maybe e id (lookup x env))
    go e@ENat{} = Just e
    go (EPair x y) = EPair <$> go x <*> go y
    go (EApp f x) = EApp <$> go f <*> go x
    go (EIf p c a b) = EIf p <$> go c <*> go a <*> go b
    go (EAnn p e test) = EAnn p <$> go e <*> go test
    go _ = Nothing

suggest :: M.Map String Def -> Def -> Maybe Header
suggest defs d = case (defHeader d,defClauses d) of
  (Nothing,[Clause p ps body]) | not (null ps) && all simple ps -> case needs S.empty body of
    [] -> Nothing
    xs -> Just (Header p ps (Just (conjoin xs)) Nothing Nothing)
  _ -> Nothing
  where
    simple PVar{} = True
    simple PWild = True
    simple _ = False
    conjoin [] = ENat 1
    conjoin xs = foldr1 (\a b -> EIf (defPos d) a b (ENat 0)) xs
    needs seen expr = case expr of
      EAnn _ e pred' -> needs seen e ++ [EApp pred' e]
      EIf p c a b ->
        let left = needs seen a
            right = needs seen b
        in needs seen c ++ [EIf p c (conjoin left) (conjoin right) |
                            not (null left && null right)]
      EPair a b -> needs seen a ++ needs seen b
      EApp{} -> case spine expr of
        (EVar _ n,args) -> concatMap (needs seen) args ++ call seen n args
        _ -> []
      _ -> []
    call seen n args
      | S.member n seen = []
      | Just callee <- M.lookup n defs, length args >= defArity callee =
        let visited = S.insert n seen
            bind ps = zip [x | PVar _ x <- ps] [e | (PVar{},e) <- zip ps args]
        in case defHeader callee of
          Just h | Just req <- hdRequires h ->
            maybe [] pure (replace (bind (hdParams h)) req)
          _ -> case defClauses callee of
            [Clause _ ps e] | all simple ps, Just applied <- replace (bind ps) e ->
              needs visited (foldl EApp applied (drop (length ps) args))
            _ -> []
      | otherwise = []

-- Never publish a condition that would expose a hidden helper. Rendering
-- happens after verification so discharged conditions disappear.
published :: String -> S.Set String -> Def -> Either String String
published owner public d = case defHeader d of
  Nothing -> Right ""
  Just h -> do
    let facts = [e | Just e <- [hdRequires h,hdEnsures h]]
        private n = ("@" ++ owner ++ ".") `isPrefixOf` n && S.notMember n public
        leaked = filter private (S.toList (S.unions (map fvExpr facts)))
        params = unwords (map pat (hdParams h))
        clause label body = maybe "" (\e -> " " ++ label ++ " " ++ render e) body
    unless (null leaked) $
      Left (show (defPos d) ++ ": private name in public contract of " ++ short (defName d) ++
            ". Give the operation a contract using public inputs.")
    let rank = case hdDecreasing h of
          Just (EVar _ n) | "@rank" `isPrefixOf` n -> "decreasing argument " ++ drop 5 n
          Just e | not (any private (S.toList (fvExpr e))) -> "decreasing " ++ render e
          _ -> ""
        rules = clause "requires" (hdRequires h) ++ clause "ensures" (hdEnsures h)
    pure (case (null facts,rank) of
        (True,"") -> ""
        (True,_) -> short (defName d) ++ " " ++ rank
        _ -> unwords (filter (not . null) [short (defName d),params ++ rules,rank]))
  where
    short = reverse . takeWhile (/='.') . reverse
    render (EVar _ x) = short x
    render (ENat n) = show n
    render EUnreachable = "<unreachable>"
    render (EPair a b) = "(" ++ render a ++ ", " ++ render b ++ ")"
    render (EAnn _ e _) = render e
    render (EIf _ c (ENat 1) (ENat 0)) = render c
    render (EIf _ c a (ENat 1)) = "(" ++ render c ++ " implies " ++ render a ++ ")"
    render (EIf _ c a b) = "(if " ++ render c ++ " then " ++ render a ++ " else " ++ render b ++ ")"
    render (ELam _ ps e) = "\\" ++ unwords (map pat ps) ++ " -> " ++ render e
    render (ECase _ e arms) = "case " ++ render e ++ " of " ++
      intercalate " | " [pat p ++ " -> " ++ render b | (p,b) <- arms, visible b]
    render (ELet _ ds e) = "let " ++ intercalate ", " (map defName ds) ++ " in " ++ render e
    render expr@EApp{} = case spine expr of
      (EVar _ n,[v]) | "@@view." `isPrefixOf` n -> render v
      (EVar _ "@positive",[v]) -> render v ++ " > 0"
      (EVar _ "@nonempty",[v]) -> "nonempty " ++ render v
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

-- Preserve the source constructors in the implicit coverage condition.
-- Printing the erased tags here would reveal the provider's layout.
matching :: S.Set String -> Def -> Either String String
matching private d = do
  let patterns = map clPats (defClauses d)
      hidden (PCon _ n ps) = S.member n private || any hidden ps
      hidden (PPair x y) = hidden x || hidden y
      hidden _ = False
  unless (not (any (any hidden) patterns)) $
    Left (show (defPos d) ++ ": private constructor in public pattern requirement of " ++ defName d)
  pure (defName d ++ " requires a match on " ++
        intercalate " | " (map (unwords . map pat) patterns))

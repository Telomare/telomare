{-# LANGUAGE DeriveAnyClass #-}
-- | Compile checked mapping equations into a small, terminating set of
-- source rewrites. Only the caller's step is changed. The compiler checks
-- the resulting source again, including inference and callback obligations.
module Surface.Typed.Optimize (Rule, methods, client, rewrite) where

import Data.Binary (Binary)
import GHC.Generics (Generic)
import Control.Monad (guard)
import Control.Monad.Writer.Strict (WriterT, runWriterT, tell)
import Control.Applicative ((<|>))
import Data.List (isPrefixOf, nub, stripPrefix)
import qualified Data.Map.Strict as M
import Data.Maybe (listToMaybe)
import Surface.Parser (TypedModule(..))
import Surface.Resolve (patVars)
import Surface.Syntax
import qualified Surface.Typed.Equation as Q
import Surface.Typed.Types (Type(..), isFamily, application, (~>))

-- Resolved operation, number of static arguments, direction and provenance.
data Rule = Rule String Int Q.Mapping String deriving (Generic,Binary)

-- A descendant may add a law to an inherited method. That promise
-- cannot justify rewriting every call to the ancestor's selector.
methods :: Q.Algebra -> [Rule]
methods a =
  [ Rule (Q.selector a m) 1 k (name ++ "." ++ label)
  | Just name <- [stripPrefix "@family." (Q.identity a)]
  , Q.MapLaw label m k <- Q.ownMapLaws a
  , any (\(_,n,_) -> n == m) (Q.ownMethods a) ]

-- Only called on unconditional equations accepted by certificate replay.
-- Recognize the whole schema, including the inferred types. In particular
-- a proof with stronger interface arguments must not license weaker calls.
client :: M.Map String Type -> String -> Def -> Type -> [Rule]
client signatures label d ty
  | [Clause _ _ (EApp (EApp (EVar _ "@sides") l) r)] <- defClauses d =
      [rule | (a,b) <- [(l,r),(r,l)], Just rule <- [recognize a b]]
  | otherwise = []
  where
    params = Q.arguments d ty
    distinct xs = length xs == length (nub xs)
    dictionary (T k [v@Var{}]) | isFamily k = Just (k,v)
    dictionary _ = Nothing
    -- Check the helper's complete generic type independently of the
    -- theorem. Inference assigns different variable IDs to the two.
    helper 0 t = Just ([],t)
    helper n (T "->" [d,rest]) = do
      (ds,r) <- helper (n-1) rest
      pure (d:ds,r)
    helper _ _ = Nothing
    var (EVar _ x) = Just x
    var (EApp (EVar _ view) x) | "@@view." `isPrefixOf` view = var x
    var _ = Nothing
    mapped (EApp (EApp op f) x) = do
      (EVar _ name,args) <- pure (Q.spine op)
      ws <- mapM var args
      pure ((name,ws),f,x)
    mapped _ = Nothing
    recognize l r = do
      (op@(name,ws),f,x) <- mapped l
      sig <- M.lookup name signatures
      (ds,T "->" [T "->" [u@Var{},v@Var{}],result]) <- helper (length ws) sig
      (keys,fs) <- unzip <$> mapM dictionary ds
      let shape t = foldr application t fs
      guard (distinct (u:v:fs) && result == (shape u ~> shape v))
      (required,carriers) <- unzip <$> mapM (\w -> lookup w params >>= dictionary) ws
      guard (not (null ws) && keys == required)
      let matches args = length args == length params && distinct args
          nested t = foldr application t carriers
          make k = Rule name (length ws) k label
      case (f,r) of
        (EVar _ "@Prelude.id",EVar _ y) -> do
          EVar _ z <- pure x
          guard (y == z && matches (y:ws))
          a <- lookup y params >>= element
          guard (distinct (a:carriers) && lookup y params == Just (nested a))
          pure (make Q.Identity)
        (EVar _ q,_) -> do
          (inner,EVar _ p,EVar _ z) <- mapped x
          (rhs,EApp (EApp (EVar _ "@Prelude.compose") (EVar _ q')) (EVar _ p'),EVar _ y) <- mapped r
          guard (op == inner && op == rhs && (p,q,z) == (p',q',y) && matches (p:q:z:ws))
          T "->" [a@Var{},b@Var{}] <- lookup p params
          T "->" [b',c@Var{}] <- lookup q params
          guard (b == b' && lookup z params == Just (nested a) && distinct (a:b:c:carriers))
          pure (make Q.Composition)
        _ -> Nothing
    element (T "@app" [_,x]) = element x
    element t@Var{} = Just t
    element _ = Nothing

-- Match static dictionary expressions syntactically in one lexical scope.
-- No aliases, arbitrary computations or binders are opened by this pass.
same :: Expr -> Expr -> Bool
same (EVar _ a) (EVar _ b) = a == b
same (EApp f x) (EApp g y) = same f g && same x y
same _ _ = False

type Scope = M.Map String String
type Change = WriterT [String] []

-- Branch at each opportunity, trying the rewrite first. Each branch
-- re-matches enclosing calls, since an inner rewrite can expose a new
-- redex. The driver takes a bounded prefix of this lazy enumeration.
rewrite :: Scope -> [Rule] -> TypedModule -> [(TypedModule,[String])]
rewrite names rules src = filter (not . null . snd) $ runWriterT $ do
  let m = typedBody src
  ds <- mapM (\d -> if defName d == "step" then definition names d else pure d) (modDefs m)
  pure src {typedBody = m {modDefs = ds}}
  where
    hide env xs = foldr M.delete env xs
    bind env ps = hide env (map snd (concatMap patVars ps))
    definition env d = do
      let clause c = do
            b <- visit (bind env (clPats c)) (clBody c)
            pure c {clBody = b}
      cs <- mapM clause (defClauses d)
      pure d {defClauses = cs}
    visit :: Scope -> Expr -> Change Expr
    visit env e = case e of
      EApp f x -> do
        a <- go f
        b <- go x
        let call = EApp a b
        case reduce env call of
          Just (site,label,result) ->
            (tell [show site ++ " applied " ++ label] >> pure result) <|> pure call
          Nothing -> pure call
      EPair x y -> EPair <$> go x <*> go y
      EIf p c x y -> EIf p <$> go c <*> go x <*> go y
      EAnn p x t -> EAnn p <$> go x <*> pure t
      ELambda p coverage ps x -> ELambda p coverage ps <$> visit (bind env ps) x
      ECase p x alts -> ECase p <$> go x <*> mapM (\(pat,y) -> (pat,) <$> visit (bind env [pat]) y) alts
      ELet p ds x ->
        let inner = hide env (map defName ds)
        in ELet p <$> mapM (definition inner) ds <*> visit inner x
      _ -> pure e
      where go = visit env

    reduce env (EApp (EApp op f) x) = do
      (EVar site name,args) <- pure (Q.spine op)
      sym <- M.lookup name env
      let apply Q.Identity | EVar _ i <- f, M.lookup i env == Just "@Prelude.id" = Just x
          apply Q.Composition
            | EApp (EApp op' g) y <- x, same op op'
            , M.lookup "compose" env == Just "@Prelude.compose" =
                Just (EApp (EApp op (EApp (EApp (EVar site "compose") f) g)) y)
          apply _ = Nothing
      listToMaybe [(site,label,result) | Rule key n kind label <- rules,
                   sym == key, length args == n, Just result <- [apply kind]]
    reduce _ _ = Nothing

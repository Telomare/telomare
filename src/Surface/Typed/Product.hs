-- | Check open carrier implementations and equations about their methods.
-- Reduce the resolved code at arbitrary inputs, then compare products
-- pointwise. Only the input witnesses supply rewrite rules.
module Surface.Typed.Product (checkProvider, checkClient, applicable, byResult) where

import Control.Monad (forM_, guard, unless, when)
import Control.Monad.State.Strict (evalStateT, lift)
import Data.Bifunctor (first)
import Data.List (isPrefixOf)
import Data.Maybe (mapMaybe)
import qualified Data.Map.Strict as M
import Surface.Parser (Relation(..))
import Surface.Syntax
import qualified Surface.Typed.Data as D
import Surface.Typed.Equation
import Surface.Typed.Symbolic
import Surface.Typed.Types (Type(..), Infer, at, reject, unit, isFamily)

type Theories = M.Map String Algebra
type Shapes = M.Map String D.Description
type Params = [(String,Type)]

-- A variable has no owner. Once a method is applied, all operations
-- in that scalar term must belong to the same bound implementation.
type Leaf = (Maybe String,Term)
type Value = Symbol Leaf

-- A witness may itself act on a pair or a record. Keep that entire
-- carrier opaque, even when it is a field of a larger product.
input :: Shapes -> [Type] -> Type -> Proof Value
input shapes carriers = fmap Data . fresh []
  where
    fresh seen t = do
      i <- tick
      let atom = pure (Unknown (Nothing,V (show i)))
      case t of
        _ | t `elem` carriers -> atom
        T "," [a,b] -> Pair <$> fresh seen a <*> fresh seen b
        _ | t == unit -> pure Z
          | Just (d,u) <- D.productLayer shapes t, D.identity d `notElem` seen ->
              fresh (D.identity d:seen) u
          | otherwise -> atom

witness :: String -> Algebra -> Value
witness name alg = Fn $ \select -> do
  when (predicates alg) (bad "unsupported Boolean observation in a product proof")
  call select [method m (arity t) [] | (_,m,t) <- methods alg]
  where
    method m 0 args = Data (Unknown (Just name,Op m (reverse args)))
    method m n args = Fn $ \x -> tree x >>= \v -> case v of
      Unknown (owner,t) | maybe True (== name) owner -> pure (method m (n-1) (t:args))
      Unknown _ -> bad mixed
      _ -> bad "expected an opaque carrier argument"

mixed :: String
mixed = "each scalar equation needs one abstract interface parameter"

witnesses :: Theories -> Params -> [(String,Algebra)]
witnesses theories ps = [(x,a) | (x,T k [_]) <- ps, Just a <- [M.lookup k theories]]

carriersOf :: Theories -> Params -> [Type]
carriersOf theories ps = [t | (_,T k [t]) <- ps,M.member k theories]

compareResults :: [(String,Algebra)] -> Value -> Value -> Proof ()
compareResults ws x y = do
  a <- tree x
  b <- tree y
  same a b
  where
    same l r = tick >> case (l,r) of
      (Pair a b,Pair c d) -> same a c >> same b d
      (Z,Z) -> pure ()
      (Unknown (m,a),Unknown (n,b)) -> do
        unless (small a && small b) (bad "symbolic result limit")
        rs <- case mapMaybe id [m,n] of
          [] -> pure []
          w:rest | all (== w) rest, Just alg <- lookup w ws -> pure (rules alg)
          _ -> bad mixed
        unless (provable rs [] (Equal a b)) failed
      _ -> failed
    failed = bad "cannot prove equation from the interface laws"

checkProvider :: Theories -> Defs -> Shapes -> String -> String -> Params -> Algebra -> Type -> Either String ()
checkProvider theories defs shapes owner impl params alg carrier =
  forM_ (rules alg) $ \(Rule label xs guards goal) ->
    first (("cannot prove law " ++ impl ++ "." ++ label ++ ": ") ++) $
    case (guards,goal) of
      ([],Equal l r) | not (predicates alg) -> flip evalStateT 4096 $ do
        args <- mapM (const (input shapes (carriersOf theories params) carrier)) xs
        let vars = zip xs args
            term (V x) = maybe (bad "unknown law variable") pure (lookup x vars)
            term (Op m ts) = do
              let key = "@" ++ owner ++ ".@impl." ++ impl ++ "." ++ m
              f <- evaluate defs [] [] (EVar noPos key)
              values <- mapM term ts
              call f (inputs ++ values)
        a <- term l
        b <- term r
        compareResults ws a b
      _ -> Left "open implementations require unconditional carrier equalities"
  where
    ws = witnesses theories params
    inputs = [witness x a | (x,a) <- ws]

-- A client can appeal to the public laws of a builder's result without
-- seeing any of its methods. Recognize one saturated application to
-- named witnesses throughout the equation. Preserve argument order and
-- strip only compiler-generated parent views.
byResult :: Theories -> M.Map String Type -> Def -> Type -> Bool
byResult theories signatures d ty
  | [Clause _ _ body] <- defClauses d
  , (EVar _ "@sides",[l,r]) <- spine body =
      any (proves l r) (mapMaybe selected [l,r])
  | otherwise = False
  where
    ps = arguments d ty
    named = map fst (witnesses theories ps)
    strip (EApp (EVar _ f) x) | "@@view." `isPrefixOf` f = strip x
    strip x = x
    binding x = case strip x of
      EVar _ n | n `elem` named -> Just n
      _ -> Nothing
    selected e = case spine e of
      (EVar _ f,dict:args) | (EVar _ g,xs@(_:_)) <- spine (strip dict) -> do
        t <- M.lookup g signatures
        guard (arity t == length xs)
        T k [_] <- pure (result t)
        a <- M.lookup k theories
        guard (not (isFamily k || predicates a))
        ns <- mapM binding xs
        (m,n) <- lookup f [(selector parent name,(name,arity sig)) |
                          parent <- lineage a,(_,name,sig) <- ownMethods parent]
        guard (length args == n)
        pure ((g,ns),a,m,args)
      _ -> Nothing
    proves l r (key,alg,_,_) =
      let term (EVar _ x) | x `elem` map fst ps, x `notElem` named = Just (V x)
          term e = do
            (key',_,m,args) <- selected e
            guard (key == key')
            Op m <$> mapM term args
      in case (term l,term r) of
        (Just a,Just b) | small a && small b -> provable (rules alg) [] (Equal a b)
        _ -> False

applicable :: Theories -> Shapes -> Def -> Type -> Bool
applicable theories shapes d ty = case carriersOf theories (arguments d ty) of
  [] -> False
  [t] -> any (\(_,u) -> t /= u && productType u) (arguments d ty)
         || any (pairResult . clBody) (defClauses d)
  _ -> True
  where
    pairResult body = case spine body of
      (EVar _ "@sides",[EPair{},_]) -> True
      (EVar _ "@sides",[_,EPair{}]) -> True
      _ -> False
    productType (T "," _) = True
    productType t = case D.productLayer shapes t of
      Just _ -> True
      Nothing -> False

checkClient :: Theories -> Defs -> Shapes -> Def -> Type -> Infer ()
checkClient theories defs shapes d ty = at (defPos d) ("in law " ++ label) $ case defClauses d of
  [Clause _ _ body] -> do
    relations <- relationsOf body
    case relations of
      [Equal l r] -> lift $ flip evalStateT 4096 $ do
        env <- mapM parameter ps
        a <- evaluate defs [] env l
        b <- evaluate defs [] env r
        compareResults ws a b
      _ -> reject "expected an unconditional product equality"
  _ -> reject "invalid product equation"
  where
    label = reverse (takeWhile (/='.') (reverse (defName d)))
    ps = arguments d ty
    ws = witnesses theories ps
    parameter (x,t) = case lookup x ws of
      Just alg -> pure (x,witness x alg)
      Nothing -> (,) x <$> input shapes (carriersOf theories ps) t

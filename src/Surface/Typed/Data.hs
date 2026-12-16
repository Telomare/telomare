-- | A declaration has one finite sum-of-products description. Constructor
-- code, patterns, library interpretation and recursive layers share it.
module Surface.Typed.Data where

import Control.Monad (forM, forM_, unless, when)
import Data.Char (isLower, ord)
import Numeric.Natural (Natural)
import Data.List (nub)
import qualified Data.Map.Strict as M
import Surface.Syntax
import Surface.Typed.Types

type Domains = M.Map String (String,Int)

data Description = Description
  { location :: Pos
  , identity :: String
  , parameters :: [String]
  , alternatives :: [(String,[Type])]
  } deriving Show

nameOf :: Description -> Type
nameOf d = T (identity d) (map Slot [0..length (parameters d)-1])

recursive :: Description -> Bool
recursive d = any (elem (nameOf d) . snd) (alternatives d)

-- One field operation per distinct field domain. Bind simple parameters
-- first, in declaration order, then other fields in first occurrence order.
fields :: Description -> [Type]
fields d = nub ([Slot i | i <- [0..length (parameters d)-1], Slot i `elem` seen] ++ seen)
  where seen = [x | (_,xs) <- alternatives d, x <- xs, x /= nameOf d]

parseType :: Domains -> [(String,Type)] -> Expr -> Infer Type
parseType env vars = go []
  where
    go args (EApp (EApp (EVar _ "@arrow") x) y) | null args =
      (~>) <$> go [] x <*> go [] y
    go args (EApp f x) = go (x:args) f
    go [] (EPair a b) = pair <$> go [] a <*> go [] b
    go args (EVar p n) = at p ("in domain " ++ n) $ case lookup n vars of
      Just t | null args -> pure t
      Just t | [x] <- args -> application t <$> go [] x
      Just _ -> reject "a constructor parameter takes exactly one argument"
      _ -> case M.lookup n env of
        Just (key,_) | isFamily key, [x] <- args ->
          T key . (:[]) <$> parseConstructor env vars x
        Just (key,k) | length args == k -> do
          ts <- mapM (go []) args
          pure (if key == "Text" then text else T key ts)
        Just (_,k) -> reject ("expected " ++ show k ++ " type arguments to " ++ n)
        Nothing -> reject ("unknown domain " ++ n)
    go _ _ = reject "expected a domain"

parseConstructor :: Domains -> [(String,Type)] -> Expr -> Infer Type
parseConstructor env vars = go []
  where
    go args (EApp f x) = go (x:args) f
    go args (EVar p n)
      | null args, Just t <- lookup n vars = pure t
      | Just (key,k) <- M.lookup n env, take 1 key /= "@", k == length args + 1 = do
          ts <- mapM (parseType env vars) args
          mapM_ value ts
          pure (unary key ts)
      | otherwise = reject (show p ++ ": expected a unary data constructor, got " ++ n)
    go _ _ = reject "expected a unary data constructor"

-- Constructor slots are disjoint from ordinary type slots. Inferred
-- types preserve this invariant since unification only pairs constructor
-- positions with other constructor positions.
slotKinds :: Type -> [(Int,Bool)]
slotKinds (T "@app" [Slot i,x]) = (i,True) : slotKinds x
slotKinds (T n [Slot i]) | isFamily n = [(i,True)]
slotKinds (T _ ts) = concatMap slotKinds ts
slotKinds (Slot i) = [(i,False)]
slotKinds _ = []

signature :: Domains -> [Expr] -> Infer Type
signature env es = do
  let names (EVar _ n@(c:_)) | isLower c = [n]
      names (EApp a b) = names a ++ names b
      names (EPair a b) = names a ++ names b
      names _ = []
      vars = zip (nub (concatMap names es)) (map Slot [0..])
  ts <- mapM (parseType env vars) es
  let kinds = concatMap slotKinds ts
  forM_ vars $ \(n,t) -> case t of
    Slot i | (i,True) `elem` kinds && (i,False) `elem` kinds ->
      reject (n ++ " used as both a constructor and a type")
    _ -> pure ()
  case ts of
    [] -> reject "empty type signature"
    _ -> pure (foldr1 (~>) ts)

describe :: Domains -> String -> [String] -> DataDecl -> Infer Description
describe env owner params (DataDecl p n cs) = at p ("in data " ++ n) $ do
  unless (length params == length (nub params)) (reject "duplicate type parameter")
  let vars = zip params (map Slot [0..])
  branches <- forM cs $ \(c,fs) -> do
    ts <- mapM (parseType env vars) fs
    when (any (any snd . slotKinds) ts) (reject "data parameters must be ordinary types")
    mapM_ value ts
    pure (c,ts)
  let d = Description p (owner ++ "." ++ n) params branches
      nested (T f ts) = f == identity d || any nested ts
      nested _ = False
  forM_ (concatMap snd branches) $ \field ->
    when (nested field && field /= nameOf d) $
      reject "recursive fields must refer directly to the declaration with the same parameters"
  pure d

-- An ordinary polymorphic library is instantiated separately at each
-- field index. Only a recursive declaration also takes a child operation.
specialize :: Description -> Type -> Infer Type
specialize d k = do
  rows <- forM (indices k) $ \_ -> do
    args <- mapM (const fresh) (parameters d)
    child <- fresh
    let sub = slots (args !!)
    pure (sub,child)
  let field t = slots (\i -> fst (rows !! i) t) k
      child = slots (\i -> snd (rows !! i)) k
      result | recursive d = slots (\i -> let (sub,c) = rows !! i in layer d sub c) k
             | otherwise = field (nameOf d)
  pure (foldr (~>) result (map field (fields d) ++ [child | recursive d]))

layer :: Description -> (Type -> Type) -> Type -> Type
layer d sub child = foldr1 plus (map (productOf . snd) (alternatives d))
  where
    field t | t == nameOf d = child
            | otherwise = sub t
    productOf [] = unit
    productOf ts = foldr1 pair (map field ts)

shapeName :: Description -> String
shapeName d = "@shape:" ++ identity d

-- Compiler names cannot occur in source. Give generated definitions distinct
-- positions since the first-order specializer keys definitions by position.
generated :: Description -> [Def]
generated d = zipWith make [1..] (shape:constructors)
  where
    p = location d
    make i (name,params,body) =
      let site = p {posFile = "<" ++ identity d ++ ">",posLine = i}
      in Def name site [Clause site (map (PVar p) params) body] Nothing Nothing
    var = EVar p
    call name = foldl EApp (var name)
    numbered i = "@field" ++ show i
    inputs = fields d ++ [nameOf d | recursive d]
    args = zip inputs (map numbered [0::Int ..])
    op x = var (maybe "@missing" id (lookup x args))
    payload [] = var "@unit"
    payload ts = foldr1 (\a b -> call "@both" [a,b]) (map op ts)
    branch (n,ts) =
      let label = foldr (EPair . ENat . fromIntegral . ord) (ENat 0) n
      in call "@named" [label,payload ts]
    branches = alternatives d
    shape = (shapeName d,["@unit","@both","@choice","@named"] ++ map snd args,
             foldr1 (\a b -> call "@choice" [a,b]) (map branch branches))
    constructors = [let xs = take (length ts) (map numbered [0::Int ..])
                        base = if null xs then ENat 0 else foldr1 EPair (map var xs)
                    in (constructorName d n,xs,inject (\tag -> EPair (ENat tag)) i (length branches) base)
                   | (i,(n,ts)) <- zip [0..] branches]

constructorName :: Description -> String -> String
constructorName d n = "@" ++ identity d ++ "." ++ n

inject :: (Natural -> a -> a) -> Int -> Int -> a -> a
inject tag i count x
  | count == 1 = x
  | i == 0 = tag 0 x
  | otherwise = tag 1 (inject tag (i-1) (count-1) x)

constructorPat :: Int -> Int -> [Pat] -> Pat
constructorPat i n ps =
  inject (\tag -> PPair (PNat tag)) i n
    (if null ps then PNat 0 else foldr1 PPair ps)

-- | Rank-one inference for open definitions. Variables constrained to be
-- data retain that constraint when a definition is generalized.
module Surface.Typed.Types where

import Control.Monad (forM, when, zipWithM_)
import Control.Monad.State.Strict
import Data.Bifunctor (first)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (intercalate, nub)
import Surface.Syntax (Pos)

-- Slot is bound by a data description or an operation family. Rigid is
-- introduced locally while checking a universal promise.
data Type = Var Int | Rigid Int | Slot Int | T String [Type]
  deriving (Eq,Ord,Show)

data Scheme = Forall [Int] IS.IntSet Type deriving Show

data Store = Store { counter :: !Int, solutions :: IM.IntMap Type, values :: IS.IntSet }
type Infer = StateT Store (Either String)

run :: Infer a -> Either String a
run m = evalStateT m (Store 0 IM.empty IS.empty)

reject :: String -> Infer a
reject = lift . Left

at :: Pos -> String -> Infer a -> Infer a
at p what = mapStateT (first ((show p ++ ": " ++ what ++ "\n  ") ++))

scoped :: Infer a -> Infer a
scoped m = do
  s <- get
  r <- m
  put s
  pure r

freshId :: Infer Int
freshId = do
  i <- gets counter
  modify (\s -> s { counter = i+1 })
  pure i

fresh, rigid :: Infer Type
fresh = Var <$> freshId
rigid = Rigid <$> freshId

resolve :: Type -> Infer Type
resolve ty@(Var i) = do
  t <- gets (IM.lookup i . solutions)
  case t of
    Nothing -> pure ty
    Just x -> do
      y <- resolve x
      modify (\s -> s {solutions = IM.insert i y (solutions s)})
      pure y
resolve (T n ts) = T n <$> mapM resolve ts
resolve t = pure t

infixr 2 ~>
(~>), pair, plus :: Type -> Type -> Type
a ~> b = T "->" [a,b]
pair a b = T "," [a,b]
plus a b = T "+" [a,b]

nat, positive, bool, raw, unit, text :: Type
nat = T "Nat" []
positive = T "Positive" []
bool = T "Bool" []
raw = T "Raw" []
unit = T "Unit" []
text = list nat

list :: Type -> Type
list a = T "List" [a]

slots :: (Int -> Type) -> Type -> Type
slots f (Slot i) = f i
slots f (T n ts) = T n (map (slots f) ts)
slots _ t = t

indices :: Type -> [Int]
indices (Slot i) = [i]
indices (T _ ts) = nub (concatMap indices ts)
indices _ = []

free :: Type -> IS.IntSet
free (Var i) = IS.singleton i
free (T _ ts) = IS.unions (map free ts)
free _ = IS.empty

mentions :: Type -> Type -> Bool
mentions x y = x == y || case y of
  T _ ts -> any (mentions x) ts
  _ -> False

-- Operation parameters are static. Every field of a stored value is data.
value :: Type -> Infer ()
value t = do
  x <- resolve t
  case x of
    Var i -> modify (\s -> s {values = IS.insert i (values s)})
    T n ts | n == "->" || take 1 n == "@" -> reject ("cannot store " ++ display x ++ " as data")
           | otherwise -> mapM_ value ts
    _ -> pure ()

wellFormed :: Type -> Infer ()
wellFormed t@(T n ts)
  | n == "->" = mapM_ wellFormed ts
  | take 1 n == "@" = pure ()
  | otherwise = value t
wellFormed _ = pure ()

unify :: Type -> Type -> Infer ()
unify a b = do
  x <- resolve a
  y <- resolve b
  case (x,y) of
    _ | x == y -> pure ()
    (Var i,t) -> bind i t
    (t,Var i) -> bind i t
    (T f xs,T g ys) | f == g && length xs == length ys -> zipWithM_ unify xs ys
    _ -> reject ("cannot unify " ++ display x ++ " with " ++ display y)
  where
    bind i t = do
      when (IS.member i (free t)) (reject ("infinite type in " ++ display t))
      dataOnly <- gets (IS.member i . values)
      if dataOnly then value t else wellFormed t
      modify (\s -> s {solutions = IM.insert i t (solutions s)})

mono :: Type -> Scheme
mono = Forall [] IS.empty

generalize :: IS.IntSet -> Type -> Infer Scheme
generalize outer t = do
  ty <- resolve t
  wellFormed ty
  let vars = free ty IS.\\ outer
  constraints <- gets (IS.intersection vars . values)
  pure (Forall (IS.toList vars) constraints ty)

outside :: [Scheme] -> Infer IS.IntSet
outside env = do
  vars <- forM env $ \(Forall bound _ t) -> do
    ty <- resolve t
    pure (free ty IS.\\ IS.fromList bound)
  pure (IS.unions vars)

instantiate :: Scheme -> Infer Type
instantiate (Forall vars restricted t) = do
  replacements <- forM vars $ \i -> do
    v <- fresh
    when (IS.member i restricted) (value v)
    pure (i,v)
  let subst x@(Var i) = maybe x id (lookup i replacements)
      subst (T n ts) = T n (map subst ts)
      subst x = x
  pure (subst t)

-- Quantify a closed template using its slots, in first-occurrence order.
open :: Type -> Infer Type
open t = do
  env <- mapM (\i -> do v <- fresh; pure (i,v)) (indices t)
  pure (slots (\i -> maybe (Slot i) id (lookup i env)) t)

display :: Type -> String
display t = render 0 t
  where
    vars (Var i) = [i]
    vars (T _ ts) = concatMap vars ts
    vars _ = []
    names = zip (nub (vars t)) (map (:[]) ['a'..'z'] ++ ["a" ++ show i | i <- [1::Int ..]])
    wrap True s = "(" ++ s ++ ")"
    wrap False s = s
    render :: Int -> Type -> String
    render _ (Var i) = maybe "?" id (lookup i names)
    render _ (Rigid i) = "abstract#" ++ show i
    render _ (Slot i) = "d" ++ show i
    render p (T "->" [a,b]) = wrap (p > 0) (render 1 a ++ " -> " ++ render 0 b)
    render _ (T "," ts) = "(" ++ intercalate ", " (map (render 0) ts) ++ ")"
    render _ (T "+" [a,b]) = "(" ++ render 0 a ++ " + " ++ render 0 b ++ ")"
    render _ (T "@derive" [k]) = "derive (" ++ render 0 k ++ ")"
    render _ (T "@shape" [T n _]) = "structure " ++ short n
    render p (T n ts) = wrap (p > 1 && not (null ts)) (unwords (short n : map (render 2) ts))
    short = reverse . takeWhile (/= '.') . reverse

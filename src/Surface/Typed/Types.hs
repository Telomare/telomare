{-# LANGUAGE DeriveAnyClass #-}
-- | Rank-one inference for open definitions. Variables constrained to be
-- data retain that constraint when a definition is generalized.
module Surface.Typed.Types where

import Data.Binary (Binary)
import GHC.Generics (Generic)
import Control.Monad (forM, unless, when, zipWithM_)
import Control.Monad.Except (MonadError, liftEither)
import Control.Monad.State.Strict
import Data.Bifunctor (first)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import qualified Data.Set as S
import Data.List (intercalate, isPrefixOf, nub)
import Surface.Syntax (Pos)

-- Slot is bound by a data description or an operation family. Rigid is
-- introduced locally while checking a universal promise.
data Type = Var Int | Rigid Int | Slot Int | T String [Type]
  deriving (Eq,Ord,Show,Generic,Binary)

data Scheme = Forall [Int] IS.IntSet Type deriving (Show,Generic,Binary)

-- Delay interface uses until the enclosing group has seen every
-- requirement on an inferred parameter, regardless of source order.
data View = View Pos String Type Type deriving (Generic,Binary)
data Store = Store { counter :: !Int, solutions :: IM.IntMap Type, values :: IS.IntSet
                   , pendingViews :: [View]
                   , visibleLayers :: S.Set String
                   , layerInterfaces :: S.Set String
                   , pendingLayers :: Maybe [(Type,Type)] } deriving (Generic,Binary)
type Infer = StateT Store (Either String)

emptyStore :: Store
emptyStore = Store 0 IM.empty IS.empty [] S.empty S.empty Nothing

run :: Monad m => StateT Store m a -> m a
run m = evalStateT m emptyStore

infer :: MonadError String m => Infer a -> StateT Store m a
infer = mapStateT liftEither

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
resolve (T "@layer" [t]) = resolve t >>= layerOf
resolve (T "@app" [f,x]) = application <$> resolve f <*> resolve x
resolve (T n ts) = T n <$> mapM resolve ts
resolve t = pure t

-- Only the last argument of a data constructor is abstracted. This
-- gives a unique decomposition even for partially applied Either e.
isFamily :: String -> Bool
isFamily = isPrefixOf "@family."

unary :: String -> [Type] -> Type
unary n xs = T "@constructor" [T n xs]

associated :: Type -> Type
associated t = T "@layer" [t]

-- Reduction is directed. Only a visible owner can supply a named
-- association. Fix already carries its layer, even when f is abstract.
layerOf :: Type -> Infer Type
layerOf (T "Fix" [T "@index" [f]]) = pure f
layerOf t@(T "@app" _) = pure (associated t)
layerOf t@(T k args) = do
  known <- gets visibleLayers
  unless (S.member k known) (reject ("no visible derived layer for " ++ display t))
  pure (unary (layerKey k) args)
layerOf t = pure (associated t)

application :: Type -> Type -> Type
application (T "@constructor" [T n xs]) x = T n (xs ++ [x])
application f x = T "@app" [f,x]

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
slots f (T "@app" [g,x]) = application (slots f g) (slots f x)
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
    T "@app" [T "@layer" [carrier],a] -> value carrier >> value a
    T "@app" [_,a] -> value a
    T n ts | n == "->" || take 1 n == "@" -> reject ("cannot store " ++ display x ++ " as data")
           | otherwise -> mapM_ component ts
    _ -> pure ()
  where
    component (T "@index" [f]) = wellFormed f
    component x = value x

wellFormed :: Type -> Infer ()
wellFormed t@(T n ts)
  | n == "->" = mapM_ wellFormed ts
  | n == "@app" = value t
  | n == "@layer" = mapM_ value ts
  | n == "@constructor" || isFamily n = mapM_ wellFormed ts
  | "@interface." `isPrefixOf` n = do
      mapM_ value ts
      needsLayer <- gets (S.member n . layerInterfaces)
      when needsLayer (mapM_ (resolve . associated) ts)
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
    -- Layer t and Layer u may be equal for distinct carriers. In
    -- particular, never decompose that equality into t ~ u.
    (T "@layer" _,_) -> deferLayer x y
    (_,T "@layer" _) -> deferLayer x y
    (T f xs,T g ys) | f == g && length xs == length ys -> zipWithM_ unify xs ys
    (T "@app" [f,t],T n ts) | applied n ts -> split f t n ts
    (T n ts,T "@app" [f,t]) | applied n ts -> split f t n ts
    _ -> reject ("cannot unify " ++ display x ++ " with " ++ display y)
  where
    applied n ts = n `notElem` ["->",","] && take 1 n /= "@" && not (null ts)
    split f t n ts = case last ts of
      T "@index" _ -> reject "expected a trailing ordinary type argument"
      x -> unify f (unary n (init ts)) >> unify t x
    bind i t = do
      when (IS.member i (free t)) (reject ("infinite type in " ++ display t))
      dataOnly <- gets (IS.member i . values)
      if dataOnly then value t else wellFormed t
      modify (\s -> s {solutions = IM.insert i t (solutions s)})

-- Only a binding group can defer constraints. Other uses of unify,
-- including independent proof checks, must decide them immediately.
deferLayer :: Type -> Type -> Infer ()
deferLayer x y = do
  pending <- gets pendingLayers
  case pending of
    Nothing -> ambiguousLayer x y
    Just xs -> modify (\s -> s {pendingLayers = Just ((x,y):xs)})

ambiguousLayer :: Type -> Type -> Infer a
ambiguousLayer x y = reject ("cannot determine carrier for " ++ display (pair x y) ++
                            ". Supply a carrier signature or a reader")

withLayers :: Pos -> String -> Infer a -> Infer a
withLayers p group check = do
  outer <- gets pendingLayers
  modify (\s -> s {pendingLayers = Just []})
  result <- check
  at p ("while resolving layers in " ++ group) solveLayers
  modify (\s -> s {pendingLayers = outer})
  pure result

solveLayers :: Infer ()
solveLayers = do
  todo <- gets pendingLayers
  case todo of
    Just xs@(_:_) -> do
      before <- gets (IM.size . solutions)
      modify (\s -> s {pendingLayers = Just []})
      mapM_ (uncurry unify) (reverse xs)
      after <- gets (IM.size . solutions)
      rest <- gets pendingLayers
      case rest of
        Just ((x,y):_) | before == after -> ambiguousLayer x y
                       | otherwise -> solveLayers
        _ -> pure ()
    _ -> pure ()

mono :: Type -> Scheme
mono = Forall [] IS.empty

generalize :: IS.IntSet -> Type -> Infer Scheme
generalize outer t = do
  ty <- resolve t
  wellFormed ty
  let vars = free ty IS.\\ outer
      anchored (T "@layer" _) = IS.empty
      anchored (T _ ts) = IS.unions (map anchored ts)
      anchored x = free x
  unless (IS.isSubsetOf vars (anchored ty))
    (reject ("ambiguous carrier occurring only under Layer in " ++ display ty ++
             ". Supply a carrier signature or a reader"))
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

-- A filename may itself contain dots. Separate generated members from
-- the owner with a character that cannot occur in a source identifier.
layerKey :: String -> String
layerKey key = key ++ ":Layer"

domainName :: String -> String
domainName = map member . reverse . takeWhile (/= '.') . reverse
  where
    member ':' = '.'
    member c = c

display :: Type -> String
display t = render 0 t
  where
    vars (Var i) = [i]
    vars (T _ ts) = concatMap vars ts
    vars _ = []
    constructors (T "@app" [T "@layer" [t],a]) = constructors t ++ constructors a
    constructors (T "@app" [f,a]) = vars f ++ constructors a
    constructors (T n [Var i]) | isFamily n || n == "@index" = [i]
    constructors (T _ ts) = concatMap constructors ts
    constructors _ = []
    fs = nub (constructors t)
    letters = map (:[]) ['a'..'z'] ++ ["a" ++ show i | i <- [1::Int ..]]
    named = zip fs (map (:[]) ['f'..'z'] ++ ["f" ++ show i | i <- [1::Int ..]])
    names = named ++ zip (filter (`notElem` fs) (nub (vars t))) (filter (`notElem` map snd named) letters)
    wrap True s = "(" ++ s ++ ")"
    wrap False s = s
    render :: Int -> Type -> String
    render _ (Var i) = maybe "?" id (lookup i names)
    render _ (Rigid i) = "abstract#" ++ show i
    render _ (Slot i) = "d" ++ show i
    render p (T "->" [a,b]) = wrap (p > 0) (render 1 a ++ " -> " ++ render 0 b)
    render _ (T "," ts) = "(" ++ intercalate ", " (map (render 0) ts) ++ ")"
    render _ (T "+" [a,b]) = "(" ++ render 0 a ++ " + " ++ render 0 b ++ ")"
    render p (T "+" [a]) = wrap (p > 1) ("Sum " ++ render 2 a)
    render _ (T "@derive" [k]) = "derive (" ++ render 0 k ++ ")"
    render _ (T "@shape" [T n _]) = "structure " ++ short n
    render p (T "@constructor" [a]) = render p a
    render p (T "@layer" [a]) = wrap (p > 1) ("Layer " ++ render 2 a)
    render p (T "@index" [a]) = render p a
    render p (T "@app" [f,a]) = wrap (p > 1) (render 1 f ++ " " ++ render 2 a)
    render p (T n ts) = wrap (p > 1 && not (null ts)) (unwords (short n : map (render 2) ts))
    short = domainName

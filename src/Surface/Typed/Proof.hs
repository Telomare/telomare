-- | Typed equational certificates. Only the application of a named rule
-- can introduce an interface assumption. Search has no authority to add one.
module Surface.Typed.Proof
  ( ExprT(..), Body(..), Goal, Rule(..), ty, nodes, finish, freeze
  , Proof(..), Side(..), search, replay ) where

import Control.Monad (foldM,guard)
import Control.Monad.State.Strict (State,evalState,get,put)
import qualified Data.Map.Strict as M
import Surface.Typed.Types hiding (instantiate)

-- Parameters in a rule are matchable. In a goal they are rigid. A probe
-- belongs to a proof binder and cannot be named in either source.
data ExprT = At Type Body deriving (Eq,Show)
data Body = Param String | Global String | Probe Int | App ExprT ExprT deriving (Eq,Show)
type Goal = (ExprT,ExprT)
data Rule = Rule String Goal

ty :: ExprT -> Type
ty (At t _) = t

nodes :: ExprT -> Int
nodes = length . take 513 . visit
  where
    visit (At _ (App f x)) = () : (visit f ++ visit x)
    visit _ = [()]

finish :: (Type -> Type) -> ExprT -> Infer ExprT
finish close (At t b) = do
  s <- close <$> resolve t
  case b of
    App f x -> At s <$> (App <$> finish close f <*> finish close x)
    _ -> pure (At s b)

-- Reserve nonnegative rigid IDs for the input carriers and -1 for
-- the abstract result. Independently skolemize the law's type variables.
freeze :: Type -> Type
freeze (Var i) = Rigid (-2-i)
freeze (T n ts) = T n (map freeze ts)
freeze t = t

-- Definitional reduction for exactly the prelude id and compose bodies.
-- Partial applications stay as terms until supplied with an argument.
app :: ExprT -> ExprT -> Maybe ExprT
app f@(At (T "->" [a,b]) body) x | a == ty x = case body of
  Global "id" -> pure x
  App (At _ (App (At _ (Global "compose")) g)) h -> app h x >>= app g
  _ -> pure (At b (App f x))
app _ _ = Nothing

normal :: ExprT -> Maybe ExprT
normal (At _ (App f x)) = do a <- normal f; b <- normal x; app a b
normal t = pure t

-- A single consistent substitution, with separate namespaces for types
-- and values. No substitutions into the goal, including its probe names.
bind :: (Ord k,Eq v) => k -> v -> M.Map k v -> Maybe (M.Map k v)
bind k x m = case M.lookup k m of
  Nothing -> pure (M.insert k x m)
  Just y -> m <$ guard (x == y)

type Types = M.Map Int Type
type Sub = (Types,M.Map String ExprT)

matchType :: Types -> (Type,Type) -> Maybe Types
matchType m (Var i,t) = do
  either (const Nothing) Just (run (value t))
  bind i t m
matchType m (T f xs,T g ys) | f == g && length xs == length ys = foldM matchType m (zip xs ys)
matchType m (s,t) = m <$ guard (s == t)

match :: Sub -> ExprT -> ExprT -> Maybe Sub
match (ts,vs) (At t a) actual@(At u b) = do
  ts' <- matchType ts (t,u)
  case (a,b) of
    (Param n,_) -> (,) ts' <$> bind n actual vs
    (App f x,App g y) -> match (ts',vs) f g >>= \s -> match s x y
    (Global f,Global g) | f == g -> pure (ts',vs)
    -- Search may propose replacing a function by a constant of
    -- matching type. Replay still demands a proof of that equality.
    (Global _,_) | T "->" _ <- u -> pure (ts',vs)
    _ -> Nothing

instantiate :: Sub -> ExprT -> Maybe ExprT
instantiate (ts,vs) = go
  where
    subst (Var i) = M.lookup i ts
    subst (T n xs) = T n <$> mapM subst xs
    subst t = pure t
    go (At t b) = do
      s <- subst t
      v <- case b of
        Param n -> M.lookup n vs
        App f x -> do op <- go f; arg <- go x; app op arg
        Global n -> pure (At s (Global n))
        Probe _ -> Nothing
      v <$ guard (ty v == s)

instanceAt :: Rule -> ExprT -> Maybe Goal
instanceAt (Rule _ (l,r)) x = do
  guard (valid (l,r))
  env <- match (M.empty,M.empty) l x
  (,) <$> instantiate env l <*> instantiate env r

-- Certificates contain no user-selected probe, arbitrary intermediate
-- expression or unverified substitution. Use contributes two obligations:
-- reach the instantiated side, then continue from the other side.
data Side = L | R deriving (Eq,Show)
data Proof = Same | Cong Proof Proof | Point Proof | Use Side String Proof Proof
  deriving (Eq,Show)

valid :: Goal -> Bool
valid (l,r) = all small [l,r] && ty l == ty r
  where
    small t = nodes t <= 512 && null (drop 8192 (types t))
    types (At t b) = size t ++ case b of
      App f x -> types f ++ types x
      _ -> []
    size (T _ ts) = () : concatMap size ts
    size _ = [()]

point :: Int -> Goal -> Maybe Goal
point i (l,r) = do
  T "->" [a,_] <- pure (ty l)
  let z = At a (Probe i)
  (,) <$> app l z <*> app r z

orient :: Side -> Goal -> Goal
orient L g = g
orient R (l,r) = (r,l)

start :: Goal -> Maybe Goal
start g@(l,r) = guard (valid g) >> ((,) <$> normal l <*> normal r)

replay :: [Rule] -> Goal -> Proof -> Bool
replay rules goal proof = null (drop 512 (steps proof)) && maybe False (\g -> verify 0 g proof) (start goal)
  where
    steps p = () : case p of
      Same -> []
      Point x -> steps x
      Cong x y -> steps x ++ steps y
      Use _ _ x y -> steps x ++ steps y
    verify i g p = valid g && case (g,p) of
      ((a,b),Same) -> a == b
      ((At _ (App f x),At _ (App h y)),Cong s t) ->
        verify i (f,h) s && verify i (x,y) t
      (_,Point s) -> maybe False (\g' -> verify (i+1) g' s) (point i g)
      (_,Use side label before after) ->
        let (a,b) = orient side g in
        case [r | r@(Rule n _) <- rules, n == label] of
          [r] | Just (l,u) <- instanceAt r a ->
            verify i (a,l) before && verify i (u,b) after
          _ -> False
      _ -> False

-- A disposable, bounded proof finder. Search only rewrites in the
-- declared direction, but can work from either end of the goal.
type Search = State Int (Maybe Proof)

choose :: [Search] -> Search
choose [] = pure Nothing
choose (s:ss) = do
  result <- s
  case result of
    Just _ -> pure result
    _ -> choose ss

both :: (Proof -> Proof -> Proof) -> Search -> Search -> Search
both make a b = do
  x <- a
  case x of
    Nothing -> pure Nothing
    Just p -> fmap (make p) <$> b

headOf :: ExprT -> Body
headOf (At _ (App f _)) = headOf f
headOf (At _ x) = x

search :: Int -> [Rule] -> Goal -> Maybe Proof
search budget rules goal = do
  g <- start goal
  evalState (go 0 [] g) budget
  where
    go i seen g@(a,b) = do
      n <- get
      if n <= 0 || not (valid g) || g `elem` seen then pure Nothing else do
        put (n-1)
        let sub = go i (g:seen)
            steps =
              [both (Use side name) (sub (x,l)) (sub (r,y))
              | side <- [L,R],let (x,y) = orient side g
              ,rule'@(Rule name (pat,_)) <- rules,headOf pat == headOf x
              ,Just (l,r) <- [instanceAt rule' x], x /= r]
            descend = case (a,b) of
              (At _ (App f x),At _ (App h y)) | headOf f == headOf h ->
                [both Cong (sub (f,h)) (sub (x,y))]
              _ -> []
            -- Even equal heads can need a pointwise proof, for example
            -- when the two sides associate composition differently.
            ext = [fmap Point <$> go (i+1) (g:seen) g' | Just g' <- [point i g]]
        if a == b then pure (Just Same) else choose (steps ++ descend ++ ext)

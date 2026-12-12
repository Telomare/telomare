-- | A small expression language with variables, compiled to point-free core
-- terms. The environment is an ordinary value (spec 3.1): each variable is
-- a projection out of the current input.
module Core.Build
  ( E (..)
  , G, runG, share, reset, ifz, fresh
  , lam, compileE, optE
  , oneE, sucE, ap2, natE
  ) where

import Control.Monad.Cont
import Control.Monad.State.Strict
import Numeric.Natural (Natural)

import Core.Term

infixr 5 :&

data E
  = V String
  | Z
  | E :& E                      -- ^ pair
  | Fs E
  | Sn E
  | Ap Term E                   -- ^ apply a closed core term
  | Let String E E
  | IfZ E E E                   -- ^ if the first is zero then .. else ..
  | Loop E E (String, E) (String, String, E)
    -- ^ @Loop fuel init (s, z) (n, s, h)@ is @iter(z, h) (fuel, init)@; the
    -- body h returns @(flag, s')@ and stops when the flag is zero.
  deriving Show

oneE :: E
oneE = Z :& Z

sucE :: E -> E
sucE e = Z :& e

natE :: Natural -> E
natE 0 = Z
natE n = Z :& natE (n - 1)

ap2 :: Term -> E -> E -> E
ap2 t a b = Ap t (a :& b)

-- | Builder monad: fresh names plus let-insertion.
type G = ContT E (State Int)

fresh :: String -> G String
fresh base = lift (state (\n -> (base ++ "%" ++ show n, n + 1)))

-- | Bind an expression to a variable so that it is evaluated once.
share :: E -> G E
share e = case e of
  V _ -> pure e
  Z   -> pure e
  _   -> do
    x <- fresh "t"
    ContT (\k -> Let x e <$> k (V x))

-- | Delimit let-insertion: bindings made inside stay inside.
reset :: G E -> G E
reset m = lift (runContT m pure)

ifz :: E -> G E -> G E -> G E
ifz c a b = IfZ c <$> reset a <*> reset b

runG :: G E -> E
runG m = evalState (runContT m pure) 0

-- | A closed term from a function body.
lam :: (E -> G E) -> Term
lam f = compileE [("x%in", Id)] (runG (f (V "x%in")))

-- | Compile under an environment giving each variable's projection.
compileE :: [(String, Term)] -> E -> Term
compileE env e = case e of
  V x -> case lookup x env of
    Just t  -> t
    Nothing -> error ("Core.Build: unbound variable " ++ x)
  Z        -> Zero
  a :& b   -> Pair (compileE env a) (compileE env b)
  Fs a     -> compileE env a >>> Fst
  Sn a     -> compileE env a >>> Snd
  Ap t a   -> compileE env a >>> t
  Let x a b ->
    Pair (compileE env a) Id >>> compileE ((x, Fst) : under Snd) b
  IfZ c a b ->
    Pair (compileE env c) Id
      >>> Iter (compileE env a) (Pair Zero (Snd >>> compileE env b))
  Loop fuel ini (zs, zb) (hn, hs, hb) ->
    -- the loop state is (s, input), so bodies can see the environment
    let zEnv = (zs, Fst) : under Snd
        hEnv = (hn, Fst) : (hs, Snd >>> Fst) : under (Snd >>> Snd)
        z' = Pair (compileE zEnv zb) Zero
        h' = Pair (compileE hEnv hb) (Snd >>> Snd)
               >>> Pair (Fst >>> Fst) (Pair (Fst >>> Snd) Snd)
    in Pair (compileE env fuel) (Pair (compileE env ini) Id)
         >>> Iter z' h' >>> Fst
  where
    under p = [ (y, p >>> t) | (y, t) <- env ]

-- | Remove unused bindings and inline those used once or trivially.
-- Names are assumed unique, so substitution cannot capture.
optE :: E -> E
optE e = case e of
  Let x a b ->
    let a' = optE a
        b' = optE b
        n = count x b'
    in if n == 0 then b'
       else if n == 1 || trivialE a' then subst x a' b'
       else Let x a' b'
  a :& b -> optE a :& optE b
  Fs a -> Fs (optE a)
  Sn a -> Sn (optE a)
  Ap t a -> Ap t (optE a)
  IfZ c a b -> IfZ (optE c) (optE a) (optE b)
  Loop f i (s, z) (n, s2, h) -> Loop (optE f) (optE i) (s, optE z) (n, s2, optE h)
  _ -> e
  where
    trivialE x = case x of
      V _ -> True
      Z -> True
      Fs (V _) -> True
      Sn (V _) -> True
      _ -> False

count :: String -> E -> Int
count x e = case e of
  V y -> if x == y then 1 else 0
  Z -> 0
  a :& b -> count x a + count x b
  Fs a -> count x a
  Sn a -> count x a
  Ap _ a -> count x a
  Let _ a b -> count x a + count x b
  IfZ c a b -> count x c + count x a + count x b
  -- a use inside a loop body runs many times: never inline into it
  Loop f i (_, z) (_, _, h) -> count x f + count x i + 2 * (count x z + count x h)

subst :: String -> E -> E -> E
subst x r e = case e of
  V y -> if x == y then r else e
  Z -> Z
  a :& b -> subst x r a :& subst x r b
  Fs a -> Fs (subst x r a)
  Sn a -> Sn (subst x r a)
  Ap t a -> Ap t (subst x r a)
  Let y a b -> Let y (subst x r a) (subst x r b)
  IfZ c a b -> IfZ (subst x r c) (subst x r a) (subst x r b)
  Loop f i (s, z) (n, s2, h) ->
    Loop (subst x r f) (subst x r i) (s, subst x r z) (n, s2, subst x r h)

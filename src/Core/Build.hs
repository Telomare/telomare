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
import qualified Data.Map.Strict as M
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
  | Loop E E (String, E)
    -- ^ @Loop fuel init (s, h)@ is @repeat(h) (fuel, init)@; the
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

-- | Each binder pairs a new value with the previous environment.
-- Remember its depth so unrelated bindings need no work on scope entry.
compileE :: [(String, Term)] -> E -> Term
compileE initial = go 0 M.empty
  where
    projections = iterate (Snd >>>) Fst
    go depth env expr =
      let emit = go depth env
          bind x = go (depth+1) (M.insert x depth env)
      in case expr of
        V x -> case M.lookup x env of
          Just level -> projections !! (depth-level-1)
          Nothing -> case lookup x initial of
            Just t -> iterate (Snd >>>) t !! depth
            Nothing -> error ("Core.Build: unbound variable " ++ x)
        Z -> Zero
        a :& b -> Pair (emit a) (emit b)
        Fs a -> emit a >>> Fst
        Sn a -> emit a >>> Snd
        Ap t a -> emit a >>> t
        Let x a b -> Pair (emit a) Id >>> bind x b
        IfZ c a b -> cond (emit c) (emit a) (emit b)
        Loop fuel ini (hs, hb) ->
          -- The state is (s, input), so bodies can see the environment.
          let h = Pair (bind hs hb) Snd
                    >>> Pair (Fst >>> Fst) (Pair (Fst >>> Snd) Snd)
          in Pair (emit fuel) (Pair (emit ini) Id) >>> Repeat h >>> Fst

-- Absence means unused. Saturate at Many so nested loop bodies never
-- overflow a counter and make a live binding look dead.
data Use = Once | Many
type Uses = M.Map String Use
type Substitutions = M.Map String E

-- Variables, zero and projections of variables may be duplicated.
-- Distinguish a variable from the other cheap forms because only a
-- projection of a variable is itself cheap.
data Form = Variable | Cheap | Other deriving Eq
data Plan = Plan !Uses !Form (Substitutions -> E)

merge :: Uses -> Uses -> Uses
merge = M.unionWith (\_ _ -> Many)

-- | Remove unused bindings and inline those used once or trivially.
-- Summarize each optimized subtree bottom up, then rebuild with all
-- pending substitutions in one pass. Binder names must be unique.
optE :: E -> E
optE expr = case plan expr of
  Plan _ _ build -> build M.empty

plan :: E -> Plan
plan expr = case expr of
  V x -> Plan (M.singleton x Once) Variable (M.findWithDefault expr x)
  Z -> Plan M.empty Cheap (const Z)
  Fs a -> project Fs (plan a)
  Sn a -> project Sn (plan a)
  Ap t a -> case plan a of
    Plan uses _ build -> Plan uses Other (Ap t . build)
  a :& b -> case (plan a, plan b) of
    (Plan u _ left, Plan v _ right) ->
      Plan (merge u v) Other (\env -> left env :& right env)
  IfZ c a b -> case (plan c, plan a, plan b) of
    (Plan u _ test, Plan v _ yes, Plan w _ no) ->
      Plan (merge u (merge v w)) Other (\env -> IfZ (test env) (yes env) (no env))
  Loop n a (s, b) -> case (plan n, plan a, plan b) of
    (Plan u _ fuel, Plan v _ initial, Plan w _ body) ->
      -- Only the body may run repeatedly. Its state is bound locally.
      let repeated = M.map (const Many) (M.delete s w)
      in Plan (merge u (merge v repeated)) Other
           (\env -> Loop (fuel env) (initial env) (s, body env))
  Let x a b -> case plan b of
    result@(Plan uses form body) -> case M.lookup x uses of
      Nothing -> result
      Just use -> case plan a of
        Plan deps rhs value ->
          let rest = M.delete x uses
              inline inputs = Plan (merge inputs rest) (replace form rhs)
                (\env -> body (M.insert x (value env) env))
          in case use of
            Once -> inline deps
            -- Duplicating an alias duplicates its dependencies too.
            Many | rhs /= Other -> inline (M.map (const Many) deps)
                 | otherwise -> Plan (merge deps rest) Other
                     (\env -> Let x (value env) (body env))
  where
    project op (Plan uses form build) = Plan uses (projection form) (op . build)
    projection Variable = Cheap
    projection _ = Other
    -- x occurs in the body. A variable body must be x, and the only
    -- cheap body containing x is a projection of x.
    replace Variable rhs = rhs
    replace Cheap rhs = projection rhs
    replace Other _ = Other

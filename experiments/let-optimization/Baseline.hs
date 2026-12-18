-- Core.Build.optE from 7ec1c98, for differential tests and timings only.
module Baseline (optE) where

import Core.Build (E(..))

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
  Loop f i (s, h) -> Loop (optE f) (optE i) (s, optE h)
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
  Loop f i (_, h) -> count x f + count x i + 2 * count x h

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
  Loop f i (s, h) ->
    Loop (subst x r f) (subst x r i) (s, subst x r h)

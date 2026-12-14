{-# LANGUAGE PatternSynonyms #-}
-- runghc -XGHC2021 -Wall -isrc experiments/IterControl.hs
module Main where

import Control.Monad (forM_, unless)
import Core.Cost (Model(Reference), costTime, measure)
import Core.Eval (eval)
import qualified Core.Term as T
import Core.Value

-- Seven forms. Pattern synonyms below are ordinary trees, including
-- everywhere the compiler matches on them.
data Form = Same | Drop | Both Form Form | L | R | Then Form Form | Iter Form
  deriving Show

pattern One :: Form
pattern One = Both Drop Drop

pattern IsZero :: Form -> Form
pattern IsZero t = Then (Both t One) (Iter Drop)

-- Pair selects yes. Only one of the last two iterators has fuel.
pattern If :: Form -> Form -> Form -> Form
pattern If t yes no =
  Then (Both (IsZero t) (Both One Same))
       (Then (Iter (Both Drop (Then R no))) (Iter yes))

pattern Early :: Form -> Form
pattern Early h =
  Then (Both L (Both One R))
       (Then (Iter (If L (Then R h) Same)) R)

-- Each level includes the preceding rules. Match before reassociation.
data Plan = Plain | Tests | Guards | Fused deriving (Eq, Ord, Show, Enum, Bounded)

lower :: Plan -> Form -> T.Term
lower plan = go
  where
    go (Early h) | plan >= Fused = T.Repeat (go h)
    -- The state itself may be an atom. Return it unchanged if inactive.
    -- Otherwise test the new state before taking another tail of the fuel.
    go (Iter (If L f Same)) | plan >= Guards =
      T.cond (T.Comp T.Snd T.Fst) T.Snd
        (T.Repeat (T.Comp (go f) (T.Pair T.Fst T.Id)))
    go (If t yes no) | plan >= Tests = T.cond (go t) (go no) (go yes)
    go (Iter Drop) | plan >= Tests = T.Repeat (T.stop T.Zero)
    go (Iter f) = T.Repeat (T.go (go f))
    go (Then f g) = T.Comp (go f) (go g)
    go (Both f g) = T.Pair (go f) (go g)
    go Same = T.Id
    go Drop = T.Zero
    go L = T.Fst
    go R = T.Snd

trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV a b | i <- [0..n-1], a <- trees i, b <- trees (n-1-i)]

main :: IO ()
main = do
  let plans = [minBound..maxBound]
      inputs = concatMap trees [0..6]
      fs = [Same, Drop, L, R, One, Both R L, Both Drop R, Both L (Both Drop R),
            If R Same L, Iter R, Early R]
      compiled = [(t,run t) | t <- fs]
      cases = [(Iter Drop, \x -> if isZero (fstV x) then sndV x else zeroV)]
           ++ [(If t f g, \x -> if isZero (test x) then no x else yes x)
              | (t,test) <- compiled, (f,yes) <- compiled, (g,no) <- compiled]
           ++ [(Iter (If L f Same), run (Iter (If L f Same))) | f <- fs]
           ++ [(Early h, eval (T.Repeat (lower Plain h))) | h <- fs]
      run = eval . lower Plain
  forM_ plans $ \plan -> forM_ cases $ \(term,expected) -> do
    let actual = eval (lower plan term)
    forM_ inputs $ \x ->
      unless (actual x == expected x) (error (show (plan,term,x)))
  print (length cases, length inputs, plans)
  -- Stop immediately with a new state. Hold the state constant across trials.
  let example = Early (Both Drop (Both Drop Same))
      time plan n = costTime (snd (measure Reference (lower plan example) (pairV (N n) (N 1))))
  forM_ [0,1,8,64,1024] $ \n -> print (n, [time plan n | plan <- plans])
  -- An eager walk of this fuel would be infeasible. Also exercise an
  -- enormous nonzero predicate independently of the early-exit pattern.
  let huge = N (2^(256 :: Int))
  forM_ [Guards,Fused] $ \plan -> do
    unless (eval (lower plan example) (pairV huge (N 1)) == N 2) (error "early")
    -- Continue while the state is at least two. Stop with zero.
    let countdown = Early (Both R R)
    unless (eval (lower plan countdown) (pairV huge (N 7)) == zeroV) (error "countdown")
    unless (eval (lower plan (IsZero Same)) huge == zeroV) (error "test")
    print (plan, time plan (2^(256 :: Int)))

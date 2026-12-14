-- Run from the repository root with runghc -XGHC2021 -isrc experiments/TelomareForm.hs
module Main where

import Control.Monad (forM_, unless)
import Numeric.Natural (Natural)
import Core.Cost (Model(Reference), measure)
import Core.Eval (eval)
import Core.Term
import Core.Value

data Form = Same | Drop | Both Form Form | L | R | Then Form Form
          | If Form Form Form | Twice Form | Call Natural
          deriving Show

-- Newest first. In a definition only its older siblings are visible.
data Program = Program [Form] Form deriving Show

-- Independent reference semantics, with lookup relative to the caller.
meaning :: Program -> Val -> Val
meaning (Program ds body) x = case body of
  Same -> x
  Drop -> zeroV
  Both p q -> pairV (at p) (at q)
  L -> fstV x
  R -> sndV x
  Then p q -> meaning (Program ds q) (at p)
  If t p q -> if isZero (at t) then at q else at p
  Twice p -> meaning (Program ds p) (at p)
  Call i -> case ds of
    [] -> zeroV
    g:rest -> meaning (Program rest (if i == 0 then g else Call (i-1))) x
  where at p = meaning (Program ds p) x

-- Two equivalent translations for comparing term size and reference cost.
lower :: (Term -> Term) -> Program -> Term
lower twice (Program ds body) = build (foldr define [] ds) body
  where
    define g older = build older g : older
    lookupDef [] _ = Zero
    lookupDef (g:_) 0 = g
    lookupDef (_:gs) i = lookupDef gs (i-1)
    build env f = case f of
      Same -> Id
      Drop -> Zero
      Both p q -> Pair (sub p) (sub q)
      L -> Fst
      R -> Snd
      Then p q -> Comp (sub p) (sub q)
      If t p q -> cond (sub t) (sub q) (sub p)
      Twice p -> twice (sub p)
      Call i -> lookupDef env i
      where sub = build env

inline, counted :: Term -> Term
inline p = Comp p p
counted p = Pair (natT 2) Id >>> Repeat (go p)

-- Simulate Repeat on (fuel,state) for at most 2^k trips. Keep an
-- exhausted state unchanged for the rest of the scheduled trips.
bounded :: Natural -> Form -> Form
bounded k h = Then (double k step) R
  where
    double 0 p = p
    double n p = Twice (double (n-1) p)
    step = If L (Then (Both (Then L R) (Then R h)) update) Same
    update = Both (If (Then R L) L Drop) (Then R R)

trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV a b | i <- [0..n-1], a <- trees i, b <- trees (n-1-i)]

main :: IO ()
main = do
  let inputs = concatMap trees [0..5]
      atoms = [Same, Drop, L, R, Call 0, Call 1, Call 2]
      forms = atoms ++ map Twice atoms
           ++ [op a b | op <- [Both, Then], a <- atoms, b <- atoms]
           ++ [If a b c | a <- atoms, b <- atoms, c <- atoms]
      programs = [Program ds f | ds <- [[], [Twice (Call 0), Both R L],
                                      [Both (Call 0) (Call 1), Then R L]], f <- forms]
  forM_ programs $ \p -> do
    let a = eval (lower inline p)
        b = eval (lower counted p)
    forM_ inputs $ \x -> do
      let expected = meaning p x
      unless (a x == expected && b x == expected) (error (show (p,x)))
  print (length programs, length inputs)
  let bodies = [Same, Drop, Both Drop L, Both (Both Drop Drop) R,
                Both L (Both Drop R)]
      loops = [(k,h) | k <- [0..3], h <- bodies]
      cases k = [pairV n s | n <- inputs, spineLen n <= 2^k, s <- inputs]
  forM_ loops $ \(k,h) -> do
    let expected = eval (Repeat (lower inline (Program [] h)))
        actual = meaning (Program [] (bounded k h))
    forM_ (cases k) $ \x ->
      unless (actual x == expected x) (error (show (k,h,x)))
  print (sum [length (cases k) | (k,_) <- loops])
  -- Swap keeps state size stable across repeated applications.
  forM_ [0,4,8,12 :: Int] $ \n -> do
    let p = Program [] (iterate Twice (Both R L) !! n)
        stats f = let t = lower f p
                  in (termSize t, snd (measure Reference t (N 1)))
    print (n, stats inline, stats counted)

-- Generate one portable accounting term per distinct scheduled root map
-- and number of temporary roots. Frame positions are physical slot IDs.
module SiteWindowRule (Style(..),Key,sites,term,input,prepare) where

import Backend.Arena.Graph (Op(..))
import Backend.Arena.Roots (CodeBlock(..),Action(..))
import Core.Build
import Core.Eval (evalWith)
import Core.Library (addT)
import Core.Term (Term(Fst,Snd,Pair),(>>>))
import Core.Value
import qualified Data.IntSet as I
import qualified Data.Map.Lazy as M
import Numeric.Natural
import qualified SumWindowRule as W

data Style = Eager | Guarded | Direct | Cursor | Scan deriving (Eq,Show,Enum,Bounded)
type Key = (Int,I.IntSet)

-- Match the order and allocation sites of Machine.encode. Back keeps
-- the current fuel and next state in addition to the enclosing fuels.
sites :: CodeBlock a -> [Key]
sites = go 0
  where
    go :: Int -> CodeBlock b -> [Key]
    go d (CodeBlock ops _) = concatMap (visit . snd) ops
      where
        visit (Do Const _) = []
        visit (Do (LeftOf _) _) = []
        visit (Do _ roots) = [(d,roots)]
        visit (If _ l h) = go d l ++ go d h
        visit (Repeat _ _ _ roots body) = (d+2,roots) : go (d+1) body

-- Context is (frame sizes, temporary sizes). Both vectors are lists.
-- A zero run at the end is a numeral, still addressable by fst/snd.
select :: Key -> E -> [E]
select (d,roots) context = pick (Sn context) [0..d-1] ++ pick (Fs context) (I.toList roots)
  where pick v = map (Fs . (iterate Sn v !!))

term :: Style -> Key -> Term
term Eager key = lam $ \x -> do
  let params = take 4 (map Fs (iterate Sn x))
      tail4 = iterate Sn x !! 4
      roots = foldr (:&) Z (select key (Fs tail4))
  pure (Ap W.rule (foldr (:&) (roots :& Sn tail4) params))
term Guarded key = W.withRoots $ \context base -> do
  roots <- share (foldr (:&) Z (select key context))
  W.foldRoots roots base
term Direct key = W.withRoots $ \context base ->
  pure (foldl' (ap2 addT) base (select key context))
term Cursor (d,roots) = W.withRoots $ \context base -> do
  acc <- walk base (Sn context) 0 [0..d-1]
  walk acc (Fs context) 0 (I.toList roots)
  where
    -- Bind both the running total and the suffix so projections do
    -- not repeatedly traverse the prefix in the reference evaluator.
    walk acc _ _ [] = pure acc
    walk acc xs start (i:is) = do
      rest <- share (iterate Sn xs !! (i-start))
      total <- share (ap2 addT acc (Fs rest))
      walk total (Sn rest) (i+1) is
term Scan (d,roots) = W.withRoots $ \context base ->
  pure (scan (Fs context) (I.toList roots) (scan (Sn context) [0..d-1] base))
  where
    -- Thread just (remaining vector,total) through a static sequence.
    -- Skip gaps without rebuilding the accumulator for each dead slot.
    scan _ [] acc = acc
    scan xs indices acc = Ap (walk 0 indices) (xs :& acc)
    walk _ [] = Snd
    walk start (i:is) =
      let suffix = iterate (>>> Snd) Fst !! (i-start)
          addHead = Pair (suffix >>> Fst) Snd >>> addT
      in Pair (suffix >>> Snd) addHead >>> walk (i+1) is

input :: Natural -> Natural -> Natural -> Natural -> [Natural] -> [Natural] -> W.State -> Val
input c w p a frame extra =
  W.encodeWith c w p a (pairV (listV (map N frame)) (listV (map N extra)))

prepare :: Style -> CodeBlock a -> Key -> Val -> Val
prepare style code = (table M.!)
  where table = M.fromList [(key,evalWith True (term style key)) | key <- sites code]

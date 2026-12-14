-- Conditional accounting rule, independent of the particular program that
-- supplies safe allocation and survivor bounds.
module CollectionBound (Bounds(..),predict,rule,encode,decode,hostBound) where

import Core.Build
import Core.Library
import Core.Term
import Core.Value
import Numeric.Natural

data Bounds = Bounds { passes :: !Natural, perPass :: !Natural, total :: !Natural }
  deriving (Eq,Show)

-- OnFull only. Occupied, attempts and survivors must be upper bounds.
predict :: Natural -> Natural -> Natural -> Natural -> Natural -> Natural -> Bounds
predict capacity occupied attempts survivors slots depth = Bounds g p (g*p)
  where
    free = capacity - min occupied capacity
    live = min capacity survivors
    gap = max 1 (capacity-live)
    g | attempts <= free = 0
      | otherwise = 1+(attempts-free-1) `div` gap
    p = 1+4+slots+depth+(slots+7) `div` 8+3*live+capacity

-- Deferred/Indexed host work outside dispatch. At most four collections,
-- each including its clear, and at most two standalone mark clears.
hostBound :: Natural -> Natural
hostBound n = 4*(6+5*n)+2*n

-- Core inputs (capacity,occupied,attempts,survivors,slots,depth)
-- and output (passes,perPass,total).
rule :: Term
rule = lam $ \x -> do
  let c = Fs x
      u = Fs (Sn x)
      a = Fs (Sn (Sn x))
      l = Fs (Sn (Sn (Sn x)))
      f = Fs (Sn (Sn (Sn (Sn x))))
      d = Sn (Sn (Sn (Sn (Sn x))))
      add = ap2 addT
      sub = ap2 monusT
      mul = ap2 mulT
      divide n m = Fs (ap2 divmodT n m)
  gap0 <- share (sub c l)
  gap <- share (IfZ gap0 oneE gap0)
  extra <- share (sub a (sub c u))
  g <- share (IfZ extra Z (sucE (divide (Sn extra) gap)))
  let bytes = divide (add f (natE 7)) (natE 8)
  p <- share (foldr1 add [natE 5,f,d,bytes,mul (natE 3) (sub c gap0),c])
  pure (g :& (p :& mul g p))

encode :: Natural -> Natural -> Natural -> Natural -> Natural -> Natural -> Val
encode n u a l f d = foldr1 pairV (map N [n,u,a,l,f,d])

decode :: Val -> Bounds
decode v = Bounds (num (fstV v)) (num (fstV (sndV v))) (num (sndV (sndV v)))
  where
    num (N n) = n
    num _ = error "malformed collection report"

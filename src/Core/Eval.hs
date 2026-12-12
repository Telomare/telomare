-- | Value semantics of core terms (spec item 3).
module Core.Eval (eval, evalWith, run) where


import Core.Library
import Core.Term
import Core.Value

-- | The meaning of a term, straight from the grammar: no intrinsics.
eval :: Term -> Val -> Val
eval = evalWith False

-- | @evalWith intrinsics@. With intrinsics the library terms run natively.
evalWith :: Bool -> Term -> Val -> Val
evalWith intr t = run (compile intr t)

run :: Code -> Val -> Val
run c !x = case c of
  KZero     -> zeroV
  KFst      -> fstV x
  KSnd      -> sndV x
  KPair f g -> pairV (run f x) (run g x)
  KSeq cs   -> foldl' (flip run) x cs
  KPrim p   -> primVal p x
  KIter z h -> loop x
    where
      loop !v = case v of
        P n _ | not (isZero n) ->
          let r = run h v
          in if isZero (fstV r) then sndV r else loop (pairV (sndV n) (sndV r))
        _ -> run z (sndV v)

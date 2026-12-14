-- | Value semantics of core terms (spec item 3).
module Core.Eval (eval, evalWith, run, preparePredictor) where

import Data.List (stripPrefix)
import Core.CostProgram (initialSpace, spineInfo)
import Core.Opt (simplify)
import Core.Report (Predictor, predictionTerm)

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
  KRepeat h -> runRepeat (run h) x

runRepeat :: (Val -> Val) -> Val -> Val
runRepeat body = loop
  where
    loop !v = case v of
      P n s | not (isZero n) ->
        let r = body s
        in if isZero (fstV r) then sndV r else loop (pairV (sndV n) (sndV r))
      _ -> sndV v

-- | Prepare once per predictor and reuse across step boundaries. Only
-- prediction gets this shortcut. Execution and measurement of a step
-- containing the same code still follow the published model.
preparePredictor :: Predictor -> Val -> Val
preparePredictor = execute . plan . compile True . predictionTerm

-- Keep unchanged subtrees on the ordinary evaluator. A separate plan
-- ensures pattern matching happens outside the input and repeat loops.
data Plan = Plain Code | Specialized (Val -> Val)

execute :: Plan -> Val -> Val
execute (Plain c) = run c
execute (Specialized f) = f

plan :: Code -> Plan
plan c@(KRepeat h) = case plan h of
  Plain _ -> Plain c
  Specialized f -> Specialized (runRepeat f)
plan c@(KPair a b) = case (plan a, plan b) of
  (Plain _, Plain _) -> Plain c
  (!l,!r) -> Specialized (\x -> pairV (execute l x) (execute r x))
plan c@(KSeq cs) = pipeline c cs
plan c = Plain c

-- A call can be embedded in a composition. Require the complete compiled
-- definition, before or after simplification, at the current position.
patterns :: [([Code], Val -> Val)]
patterns = [(cs,f) | (helper,f) <- [(initialSpace,nativeSpace),(spineInfo,nativeSpine)],
                     t <- [helper,simplify helper], KSeq cs@(_:_) <- [compile True t]]

pipeline :: Code -> [Code] -> Plan
pipeline original [] = Plain original
pipeline original cs@(c:rest) =
  case [(f,r) | (pat,f) <- patterns, Just r <- [stripPrefix pat cs]] of
    (f,r):_ -> combine (Specialized f) (pipeline (KSeq r) r)
    [] -> combine (plan c) (pipeline (KSeq rest) rest)
  where
    combine (Plain _) (Plain _) = Plain original
    combine !f !g = Specialized (\x -> let !y = execute f x in execute g y)

-- In a canonical value the last ordinary pair must have a nonzero
-- head, or pairV would have compressed it with the terminal numeral.
-- Thus the position of the last nonzero head is the ordinary pair count.
nativeSpine :: Val -> Val
nativeSpine = walk 0
  where
    walk !p (P _ r) = walk (p+1) r
    walk !p (N n) = pairV (N (p+n)) (pairV (N p) (N (p+digits n)))

-- Same traversal and fuel as initialSpace, including on undersized inputs.
-- Count occurrences independently, since the value exposes no identities.
nativeSpace :: Val -> Val
nativeSpace x = walk (spineLen (fstV x)) 0 [sndV x]
  where
    walk 0 !total _ = N total
    walk _ !total [] = N total
    walk k !total (N 0:vs) = walk k total vs
    walk k !total (N n:vs) = walk (k-1) (total + digits n) vs
    walk k !total (P a b:vs) = walk (k-1) (total+1) (a:b:vs)

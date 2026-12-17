{-# LANGUAGE TemplateHaskell #-}
-- | Value semantics of core terms (spec item 3).
module Core.Eval (eval, evalWith, run, preparePredictor, inheritedSpace) where

import Data.List (stripPrefix)
import Numeric.Natural (Natural)
import Core.CostProgram (initialSpace, spineInfo, initialWidth, make, firstD, splitD, pairReport, sequenceReport,
                         sndReport, repeatBlocks)
import Core.PredictorHelper (helper, helpersFor)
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
-- These definitions compile to a single pair.
plan c@KPair{} | c == sequenceCode = Specialized $(helper sequenceReport)
              | c == widthCode = Specialized nativeWidth
plan c@(KPair a b) = case (plan a, plan b) of
  (Plain _, Plain _) -> Plain c
  (!l,!r) -> Specialized (\x -> pairV (execute l x) (execute r x))
plan c@(KSeq cs) = pipeline c cs
plan c = Plain c

sequenceCode, widthCode :: Code
sequenceCode = compile True sequenceReport
widthCode = compile True initialWidth

-- Each active trip doubles the threshold until it exceeds the spine
-- length. Preserve the original argument even on a non-numeral tree.
nativeWidth :: Val -> Val
nativeWidth x =
  let d = digits (spineLen x)
  in pairV x (pairV (N d) (N (2^d)))

-- A call can be embedded in a composition. Require the complete compiled
-- definition at the current position. Only the scans have distinct
-- simplified forms, so avoid re-simplifying the accounting blocks.
patterns :: [([Code], Val -> Val)]
patterns = [(cs,f) | (term,f) <- helpers, KSeq cs@(_:_) <- [compile True term]]
  where
    helpers = zip repeatBlocks $(helpersFor repeatBlocks) ++
              [(initialSpace,nativeSpace),(simplify initialSpace,nativeSpace),
               (spineInfo,nativeSpine),(simplify spineInfo,nativeSpine),
               (sndReport,$(helper sndReport)),
               (pairReport,$(helper pairReport)),(make,$(helper make)),
               (splitD,$(helper splitD)),(firstD,$(helper firstD))]

pipeline :: Code -> [Code] -> Plan
pipeline original [] = Plain original
pipeline original cs@(c:rest)
  | KPair{} <- c, (f,r):_ <- [(f,r) | (pat,f) <- patterns, Just r <- [stripPrefix pat cs]] =
      combine (Specialized f) (pipeline (KSeq r) r)
  | Just (p,l,r,more) <- matchBranch cs =
      let !test = execute (plan p)
          !yes = execute (plan l)
          !no = execute (plan r)
          choose x = if isZero (test x) then yes x else no x
      in combine (Specialized choose) (pipeline (KSeq more) more)
  | otherwise = combine (plan c) (pipeline (KSeq rest) rest)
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
nativeSpace x = N (storage (spineLen (fstV x)) (sndV x))

-- | The predictor's H0 for a complete, exactly annotated boundary.
inheritedSpace :: Val -> Natural
inheritedSpace x =
  let sizes = fstV x
  in storage (2 * (spineLen (fstV sizes) + spineLen (sndV sizes)) + 3) x

storage :: Natural -> Val -> Natural
storage fuel value = walk fuel 0 [value]
  where
    walk 0 !total _ = total
    walk _ !total [] = total
    walk k !total (N 0:vs) = walk k total vs
    walk k !total (N n:vs) = walk (k-1) (total + digits n) vs
    walk k !total (P a b:vs) = walk (k-1) (total+1) (a:b:vs)

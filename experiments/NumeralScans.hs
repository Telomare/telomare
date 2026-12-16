-- Compare the production predictor with ordinary evaluation and trace
-- matched calls separately for work attribution.
module Main (main) where

import Control.Exception (evaluate)
import Control.Monad (forM_, unless, foldM)
import System.CPUTime (getCPUTime)
import Text.Printf (printf)
import Data.List (stripPrefix)
import Numeric.Natural (Natural)
import Core.Cost
import Core.CostProgram (spineInfo, initialSpace)
import Core.Eval (evalWith, run, preparePredictor)
import Core.Library
import Core.Opt (simplify)
import Core.Report
import Core.Term
import Core.Text (printTerm)
import Core.Value
import Surface.Compile

-- Each P has a nonzero head somewhere at or below it on the right
-- spine. The terminal numeral consists entirely of zero heads.
native :: Val -> Val
native = walk 0
  where
    walk !p (P _ r) = walk (p+1) r
    walk !p (N n) = pairV (N (p+n)) (pairV (N p) (N (p+digits n)))

-- Compile a predictor into functions, retaining a trace of the substituted
-- calls. Matching a chain also handles calls preceded by a projection.
type Trace = [(Term,Val)]
type Runner = Val -> (Val,Trace)

-- Materialize the plan once. Keep the stock evaluator for every subtree
-- that contains no recognized calls, including primitive arithmetic.
data Plan = Plain Code | Fused Runner

execute :: Plan -> Runner
execute (Plain c) x = (run c x,[])
execute (Fused f) x = f x

fast :: Code -> Runner
fast code = execute (plan code)

plan :: Code -> Plan
plan c@(KSeq cs) = pipeline c cs
plan c@(KPair a b) = case (plan a, plan b) of
  (Plain _, Plain _) -> Plain c
  (!f,!g) -> Fused (\x -> let (l,u) = execute f x; (r,v) = execute g x in (pairV l r,u ++ v))
plan c@(KRepeat h) = case plan h of
  Plain _ -> Plain c
  Fused f -> Fused (loop f)
  where
    loop f (P n s) | not (isZero n) =
      let (r,us) = f s
          next = sndV r
      in if isZero (fstV r) then (next,us)
         else let (y,vs) = loop f (pairV (sndV n) next) in (y,us ++ vs)
    loop _ v = (sndV v,[])
plan c = Plain c

patterns :: [([Code],Term,Val -> Val)]
patterns = [(cs,t,f) | (helper,f) <- [(spineInfo,native),(initialSpace,reserve)],
            t <- [helper,simplify helper], KSeq cs <- [compile True t]]
  where
    -- Generated predictors always supply sufficient traversal fuel.
    reserve = N . costSpace . snd . measure Reference Id . sndV

pipeline :: Code -> [Code] -> Plan
pipeline orig [] = Plain orig
pipeline orig cs@(c:rest) =
  case [(t,r,f) | (pat,t,f) <- patterns, Just r <- [stripPrefix pat cs]] of
    (t,r,f):_ -> joinPlans (Fused (\x -> (f x,[(t,x)]))) (pipeline (KSeq r) r)
    [] -> joinPlans (plan c) (pipeline (KSeq rest) rest)
  where
    joinPlans (Plain _) (Plain _) = Plain orig
    joinPlans !f !g = Fused (\x -> let (y,u) = execute f x; (z,v) = execute g y in (z,u ++ v))

boundary :: Val -> Val -> Val
boundary a b = pairV (pairV (N (nodeCount a)) (N (nodeCount b))) (pairV a b)

-- A portable sufficient test if the exact node count is available.
-- add(0,v) computes logical right-spine length on arbitrary trees.
certified :: Term
certified = Pair Fst (Snd >>> Pair Zero Id >>> addT) >>> eqT

work :: Term -> Val -> Natural
work t = costTime . snd . measureTime Digits t

-- The original predictor's charge attributable to recognized calls.
-- No price for a hypothetical new machine operation is assumed.
bench :: String -> Term -> [Val] -> IO ()
bench label t xs = do
  let p = predictorFor Digits WithAllocation t
  loaded <- either fail pure (parsePredictor (printPredictor p))
  let term = predictionTerm loaded
      code = compile True term
      f = fast code
      prepared = preparePredictor loaded
  forM_ xs $ \x -> do
    let (out,calls) = f x
        total = work term x
        removed = sum [work helper v | (helper,v) <- calls]
    unless (prepared x == out && out == run code x && removed <= total && not (null calls))
      (fail ("recognition or result mismatch " ++ label))
    putStrLn (label ++ "," ++ show (nodeCount x) ++ "," ++ show (length calls)
             ++ "," ++ show total ++ "," ++ show removed ++ "," ++ show (total-removed))

-- CPU time is descriptive. Exclude compilation and warm up both paths.
-- Force all three report fields through their logical node count.
timing :: String -> Term -> [Val] -> IO ()
timing label step xs = do
  let p = predictorFor Digits WithAllocation step
      code = compile True (predictionTerm p)
      stock = run code
      fused = preparePredictor p
      trial f = do
        start <- getCPUTime
        checksum <- foldM (\z x -> evaluate (z + nodeCount (f x))) 0 xs
        end <- getCPUTime
        pure (checksum, fromIntegral (end - start) / 1e9 :: Double)
  _ <- evaluate (sum (map nodeCount xs))
  _ <- evaluate (nodeCount (stock (head xs)) + nodeCount (fused (head xs)))
  (u,a) <- trial stock
  (v,b) <- trial fused
  unless (u == v) (fail label)
  printf "%s,%d,%.3f,%.3f\n" label (length xs) a b

main :: IO ()
main = do
  let small = map N [0,1,2,3,7,8,15,16,31,32,63,64,255,256]
      trees = small ++ [pairV x (pairV y z) | x <- take 4 small,
                        y <- small, z <- small] ++
              [foldr pairV (pairV (N 1) (N 32)) (replicate k zeroV) | k <- [0..64]]
  forM_ trees $ \x -> do
    let proof = evalWith True certified (pairV (N (nodeCount x)) x)
    unless (native x == evalWith True spineInfo x &&
            native x == evalWith True (simplify spineInfo) x &&
            (proof == N 1) == (asNat x /= Nothing)) (fail (show x))
  putStrLn ("spine cases " ++ show (length trees))
  forM_ allPrims $ \p -> forM_ [Standard,WithAllocation] $ \s -> do
    let raw = reportTermFor Digits s (Snd >>> primTerm p)
    forM_ [raw,simplify raw] $ \term -> do
      let code = compile True term; f = fast code
      loaded <- either fail pure (parsePredictor ("-- newlang-cost 1 digits " ++ schemaName s ++ "\n" ++ printTerm "cost" term))
      let prepared = preparePredictor loaded
      forM_ trees $ \v -> do
        let x = boundary v (N 3)
            (out,calls) = f x
        unless (prepared x == out && out == run code x && length calls == 3)
          (fail (show (p,s,v,length calls)))
  putStrLn "workload,boundaryNodes,calls,originalWork,helperWork,otherWork"
  let sizes = [8,128,2048,16384]
  bench "add" (Snd >>> addT) [boundary (N n) (N 3) | n <- sizes]
  bench "mixed" (Snd >>> monusT) [boundary (pairV (N 1) (N n)) (N 3) | n <- sizes]
  bench "list" (Snd >>> ltT) [boundary (listV (replicate n (N 1))) (N 3) | n <- [8,128,2048]]
  gcdStep <- compileFile "examples/gcd.surface" >>= either fail (pure . cStep)
  bench "gcd" gcdStep [boundary zeroV (pairV (N n) (N b)) | (n,b) <- [(12,18),(1000,35),(16384,35)]]
  putStrLn "cpu,batch,stockMs,preparedMs"
  let gcdInputs start count = [boundary zeroV (pairV (N n) (N 35)) | n <- [start..start+count-1]]
  timing "smallGcd" gcdStep (gcdInputs 8 50)
  timing "largeGcd" gcdStep (gcdInputs 16384 12)
  timing "largeAdd" (Snd >>> addT) [boundary (N n) (N 3) | n <- [16384..16395]]
  timing "ordinaryList" (Snd >>> ltT) [boundary (listV (replicate n (N 1))) (N 3) | n <- [2048..2059]]
  let huge = 2^(128::Int)
      x = boundary (N huge) (N 3)
  forM_ allPrims $ \p -> do
    let step = Snd >>> primTerm p
        predictorCode = predictorFor Digits WithAllocation step
        term = predictionTerm predictorCode
        (out,calls) = fast (compile True term) x
        (_,Cost t sp) = measure Digits step x
    r <- either fail pure (decodeReport WithAllocation out)
    unless (preparePredictor predictorCode x == out && length calls == 3 && lookupBound "time" r == Just t &&
            lookupBound "allocation" r == Just (measureAllocationFor Digits step x) &&
            maybe False (>= sp) (lookupBound "space" r)) (fail (show p))
  putStrLn "large numeral checks passed"

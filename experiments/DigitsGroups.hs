module Main (main) where

import Control.Monad (forM,forM_,unless)
import Data.Maybe (isJust)
import Numeric.Natural (Natural)
import System.IO (BufferMode(LineBuffering),hSetBuffering,stdout)
import Core.Cost
import Core.CostProgram (Mode(Intrinsics),GroupPolicy(..),wrapper,wrapperWith)
import qualified Core.Demand as D
import Core.Eval (run)
import Core.Library
import Core.Opt (simplify)
import Core.Term
import Core.Value
import Surface.Compile (compileFile, cStep)

trial :: GroupPolicy -> Term -> Term
trial policy = wrapperWith policy Intrinsics

inferDigits :: GroupPolicy -> Term -> Maybe D.Plan
inferDigits policy = D.inferWith policy . compile True

boundary :: Val -> Val -> Val
boundary a b = pairV (pairV (N (nodeCount a)) (N (nodeCount b))) (pairV a b)

-- The source is built inside the step. Projection reuses a single fresh
-- item. Reconstructing it allocates distinct cells with equal values.
workload :: Term -> Term -> Term
workload item update = Snd >>> Pair Fst makeList >>> visit >>> scratch
  where
    stage ini step = Pair Fst ini >>> Repeat (go step)
    makeList = stage (Pair (Pair one one) Zero) (Pair Fst (Pair item Snd)) >>> Snd
    visit = Pair Fst (stage (Pair Snd Zero) update >>> Snd)
    scratch = Pair Snd (stage Zero (Pair one Id))

hd, tl, move :: Term
hd = Fst >>> Fst
tl = Fst >>> Snd
move = Pair hd Snd

-- Check the whole predictor including the fresh counters. The exact
-- machine tracks identities. Comparing total space alone can hide errors.
check :: Bool -> Term -> [Val] -> IO [[Natural]]
check opt t xs = do
  let build = if opt then simplify else id
      models = [run (compile True (build (trial policy t))) | policy <- [Off,Opaque,Transfer,Recurrent]]
  unless (trial Recurrent t == wrapper Intrinsics t) (fail "unexpected default")
  forM xs $ \x -> do
    let (expected,Cost work sp) = measure Digits t x
        fresh = costSpace (snd (measureFreshFor Digits t x))
        total = measureAllocationFor Digits t x
        initial = costSpace (snd (measure Digits Id x))
        number (N n) = n
        number _ = error "non-numeric"
        observe f =
          let out = f x
              report = fstV (sndV out)
              stats = sndV (sndV out)
              bt = number (fstV report)
              bs = number (sndV report)
              p = number (fstV stats)
              a = number (sndV stats)
          in if fstV out == expected && bt >= work && bs >= sp && a >= total &&
                bs == initial + min p a && min p a >= fresh
             then (bt,a,min p a)
             else error (show (t,x,expected,work,sp,fresh,total,out))
        rows = map observe models
        (w0,a0,_) = head rows
    unless (all (\(w,a,_) -> w == w0 && a == a0) rows) (fail "changed time or allocation")
    pure (fresh : [p | (_,_,p) <- rows])

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  let unary p = Pair Fst one >>> primTerm p
      push x = Pair (Pair x Fst) Snd
      keep x = Pair x move
      fresh = Pair one one
      route = cond (Pair hd one >>> ltT) Snd move
      cases =
        [ ("reverse",keep tl)
        , ("filter-lt",Pair tl route)
        , ("monus",keep (unary PMonus))
        , ("add",keep (unary PAdd))
        , ("divmod-tail",keep (unary PDivmod >>> Snd))
        , ("zero-add",Pair tl (Pair (Pair hd Zero >>> addT) Snd))
        , ("compare-flag",Pair tl (cond (Pair hd hd >>> eqT) Snd move))
        , ("distinct",keep tl)
        , ("new-product",Pair tl (Pair (Pair hd one >>> mulT) Snd))
        , ("new-remainder",Pair tl (Pair (Pair hd one >>> divmodT >>> Snd) Snd))
        , ("nested",keep (Pair one Fst >>> Repeat (go (Pair Id one >>> monusT))))
        ]
      input n = boundary (listV (replicate n (N 1))) (N 1)
      plans h = map (isJust . flip inferDigits (go h)) [Opaque,Transfer]
  forM_ allPrims $ \p -> do
    unless (inferDigits Transfer (go (push (unary p))) == Nothing) (fail ("fresh insertion " ++ show p))
    unless (isJust (inferDigits Transfer (go (keep (unary p)))) == (p /= PDivmod))
      (fail ("whole field " ++ show p))
  -- The remainder can be newly allocated. A fresh branch must spoil a
  -- proof even if the other branch only moves an existing head.
  forM_ [unary PDivmod >>> Fst, unary PDivmod >>> Snd,
         cond hd hd (unary PMul), Pair one (unary PAdd) >>> Repeat (go Id)] $ \bad ->
    unless (inferDigits Recurrent (go (push bad)) == Nothing) (fail (show bad))
  unless (inferDigits Recurrent (stop (keep tl)) == Nothing) (fail "one-shot loop")
  putStrLn "body,opaquePlan,transferPlan,actualFresh,off,opaque,transfer,recurrent"
  forM_ cases $ \(name,h) -> do
    let t = workload (if name == "distinct" then fresh else Fst) h
    rows <- check True t (map input [0,1,8,32,128])
    let final = last rows
    unless (final !! 4 == final !! 3) (fail ("lost one-shot gain: " ++ name))
    unless (name `notElem` ["monus","zero-add","nested"] || final !! 4 < final !! 2)
      (fail ("lost transfer gain: " ++ name))
    putStrLn (name ++ concatMap ((',' :) . show) (plans h) ++ concatMap ((',' :) . show) (last rows))
  let values = map N [0,1,2,3,7,8,15,16] ++
               [pairV (N 1) (N 8),pairV zeroV (pairV (N 1) (N 8)),listV [N 1,N 0,N 2]]
      inputs = [boundary fuel v | fuel <- [N 0,N 1,N 3,listV [N 1,N 2]],v <- values]
      seeds = [Id,Pair Id Id,Pair Zero Id,Pair (Pair fresh Id) Zero,Pair fresh (Pair Id fresh)]
      updates = map snd cases ++
        [update (Pair Fst rhs >>> primTerm p) | p <- allPrims, rhs <- [Zero,one,Snd],
          update <- [keep,push,\z -> Pair tl (Pair (z >>> Fst) Snd),
                     \z -> Pair tl (Pair (z >>> Snd) Snd),\z -> Pair tl (cond z move Snd)]]
      bodies = map go updates ++ [Pair (Pair hd one >>> eqT) u | u <- map snd cases]
      trials = [Snd >>> Pair Fst (Snd >>> seed) >>> Repeat h | h <- bodies,seed <- seeds]
  let list = listV (map N [1..12])
      exampleCases =
        [("counter",boundary (N 5) (N 3)),("gcd",boundary zeroV (pairV (N 1000) (N 35))),
         ("sumlist",boundary zeroV list),("tree",boundary zeroV (N 7)),
         ("shapes",boundary zeroV (listV [zeroV,zeroV]))]
  putStrLn "workload,policy,actualFresh,bound,predictorWork,termNodes"
  let bench name t x = do
        let measured = costSpace (snd (measureFreshFor Digits t x))
            actual = measureAllocationFor Digits t x
            (value,Cost tw sw) = measure Digits t x
            initial = costSpace (snd (measure Digits Id x))
        forM_ [Off,Transfer,Recurrent] $ \policy -> do
          let term = simplify (trial policy t)
              out = run (compile True term) x
              stats = sndV (sndV out)
              report = fstV (sndV out)
              work = costTime (snd (measureTime Digits term x))
              number (N n) = n
              number _ = error "non-numeric"
              n = min (number (fstV stats)) (number (sndV stats))
          unless (fstV out == value && measured <= n && number (sndV stats) >= actual
                  && number (fstV report) >= tw && number (sndV report) == initial + n
                  && initial + n >= sw) (fail (show (name,policy,out)))
          putStrLn (name ++ "," ++ show policy ++ "," ++ show measured ++ "," ++ show n
                    ++ "," ++ show work ++ "," ++ show (termSize term))
  forM_ exampleCases $ \(name,x) -> do
    t <- compileFile ("examples/" ++ name ++ ".surface") >>= either fail (pure . cStep)
    bench name t x
  forM_ (take 3 cases) $ \(name,h) -> bench name (workload Fst h) (input 128)
  blocks <- forM trials $ \t -> check False t inputs
  let results = concat blocks
      compareWith i = [compare (r !! i) (r !! 1) | r <- results]
      stats i = [length (filter (== c) (compareWith i)) | c <- [LT,EQ,GT]]
  putStrLn (show (length results) ++ " differential cases passed")
  putStrLn ("tighter,equal,looser relative to Off " ++ show (stats 2,stats 3,stats 4))

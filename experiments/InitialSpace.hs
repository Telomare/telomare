-- Option A. Test initial reserves in ordinary core on the existing boundary.
module Main (main) where

import Control.Exception (evaluate)
import Control.Monad (foldM, forM_, unless)
import Numeric.Natural (Natural)
import System.CPUTime (getCPUTime)
import System.IO (stdout, hSetBuffering, BufferMode(LineBuffering))
import Text.Printf (printf)
import Core.Build
import Core.Cost
import Core.CostProgram (spineInfo, initialSpace)
import Core.Eval
import Core.Library
import Core.Opt (simplify)
import Core.Report
import Core.Term
import Core.Text (printTerm)
import Core.Value
import Surface.Compile

plus, minus :: E -> E -> E
plus = ap2 addT
minus = ap2 monusT

logical :: E -> E
logical x = let n = plus (Fs (Fs x)) (Sn (Fs x))
            in plus (natE 3) (plus n n)

-- Discount only the two known size numerals. No examination of the data.
sizes :: Term
sizes = lam $ \x -> do
  let a = Fs (Fs x); b = Sn (Fs x)
      bits v = Fs (Loop v (Z :& oneE) ("d",advanceBit v))
      advanceBit v = let d = V "d" in IfZ (ap2 ltT v (Sn d))
                        (oneE :& (sucE (Fs d) :& plus (Sn d) (Sn d))) (Z :& d)
  pure (plus (natE 3) (plus (plus a b) (plus (bits a) (bits b))))

-- Each pending entry is (v,p). p=0 marks an unexamined nonempty value.
-- Positive p records ordinary pairs still to visit on a spine whose
-- terminal numeral has already been discounted. Never enqueue that suffix.
advance :: Term
advance = lam $ \s -> do
  let reserve = Fs s; stack = Sn s
      v = Fs (Fs stack); p = Sn (Fs stack); rest = Sn stack
      push val n todo = IfZ val todo ((val :& n) :& todo)
      finish r todo = do
        q <- share todo
        pure (q :& (r :& q))
      split right = finish reserve (push (Fs v) Z right)
      continuation n = IfZ (Sn n) rest ((Sn v :& Sn n) :& rest)
  ifz p
    (ifz (Fs v)
      (do info <- share (Ap spineInfo v)
          let saving = minus (Fs info) (Sn (Sn info))
          -- The head is zero, so only the ordinary tail can remain.
          finish (minus reserve saving) (continuation (Fs (Sn info))))
      (split (push (Sn v) Z rest)))
    (split (continuation p))

-- One transition consumes at least one logical node. Exhausting a
-- smaller budget leaves every unvisited occurrence charged in full.
reserveTerm :: Maybe Natural -> Term
reserveTerm budget = lam $ \x -> do
  h <- share (logical x)
  let fuel = maybe h natE budget
      start = h :& ((x :& Z) :& Z)
  pure (Fs (Loop fuel start ("s",Ap advance (V "s"))))

-- Test with the same simplification, text round trip and prepared evaluator
-- as a digits report. The dummy time field keeps the result schema valid.
prepare :: Term -> IO (Val -> Natural)
prepare term = do
  p <- either fail pure (parsePredictor ("-- newlang-cost 1 digits standard\n"
                       ++ printTerm "cost" (simplify (Pair Zero term))))
  let f = preparePredictor p
  pure (\x -> case sndV (f x) of N n -> n; _ -> error "expected a numeral")

boundary :: Val -> Val -> Val
boundary s i = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)

-- Independent unshared oracle. The reference machine loads each occurrence
-- separately. Identity retains precisely the initial graph.
initial :: Val -> Natural
initial = costSpace . snd . measure Reference Id

trees :: Int -> [Val]
trees 0 = [zeroV]
trees n = [pairV a b | i <- [0..n-1], a <- trees i, b <- trees (n-1-i)]

-- Optional native implementation of the same logical function. No identity
-- checks. Traverse shared subtrees once per occurrence, just like nodeCount.
native :: Val -> Natural
native x = walk 0 [x]
  where
    walk !acc [] = acc
    walk !acc (N n:vs) = walk (acc + digits n) vs
    walk !acc (P a b:vs) = walk (acc+1) (a:b:vs)

timeBatch :: [Val] -> (Val -> Natural) -> IO Double
timeBatch xs f = do
  _ <- evaluate (f (head xs))
  a <- getCPUTime
  _ <- foldM (\z x -> evaluate (z + f x)) 0 xs
  b <- getCPUTime
  pure (fromIntegral (b-a) / 1e9)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  cheap <- prepare sizes
  bounded <- prepare (reserveTerm (Just 16))
  exact <- prepare (reserveTerm Nothing)
  production <- prepare (lam (\x -> pure (Ap initialSpace (logical x :& x))))
  limits <- mapM (prepare . reserveTerm . Just) [0,1,2,4,8,16,32]
  let small = concatMap trees [0..5]
      cases = [boundary a b | a <- small,b <- small]
      huge = 2^(128::Int)
      specials = [N huge, pairV zeroV (pairV (N 3) (N huge)),
                  foldr pairV (pairV (N 1) (N huge)) (replicate 100 zeroV),
                  listV (replicate 100 (N huge)), iterate (\v -> pairV v v) (N 31) !! 8]
      check x = do
        let h = initial x
        unless (production x == h && native x == h && exact x == h && h <= bounded x && bounded x <= nodeCount x
                && h <= cheap x && cheap x <= nodeCount x)
          (fail (show (x,h,production x,exact x,bounded x,cheap x)))
  mapM_ check cases
  putStrLn "small inputs passed"
  mapM_ check [boundary a b | a <- specials, b <- specials]
  -- Check the unspecialized defining terms on a small exhaustive subset.
  let ordinary = evalWith False (lam (\x -> pure (Ap initialSpace (logical x :& x))))
      tiny = [boundary a b | a <- concatMap trees [0..3], b <- concatMap trees [0..3]]
  forM_ tiny $ \x -> unless (ordinary x == N (initial x)) (fail "bare core")
  forM_ (take 100 cases ++ map (boundary zeroV) specials) $ \x -> do
    let hs = [f x | f <- limits]
    unless (and (zipWith (>=) hs (tail hs)) && last hs >= initial x) (fail "budget")
  putStrLn ("boundary checks " ++ show (length cases + length specials ^ (2::Int))
           ++ ", bare core " ++ show (length tiny))
  -- Build a boundary inside the machine, preserving aliases. The old
  -- input pair dies after fst. Each duplication keeps the previous root.
  -- The final graph has two outer pairs, a 14-unit compressed size pair,
  -- eight doubling pairs and one 5-unit numeral. This is also peak space.
  let makeShared = Pair Fst (Snd >>> comps (replicate 8 (Pair Id Id)) >>> Pair Zero Id)
      (shared,Cost _ live) = measure Reference makeShared (pairV (N 8192) (N 31))
  unless (shared == boundary zeroV (last specials) && live == 29 &&
          initial shared == 1551 && exact shared == 1551) (fail "sharing")
  putStrLn ("shared and unshared " ++ show (live,initial shared))
  c <- compileFile "examples/gcd.surface" >>= either fail pure
  let step = cStep c
      p = predictorFor Digits Standard step
  new <- either fail pure (parsePredictor (printPredictor p))
  let runNew = preparePredictor new
  putStrLn "gcd,oldH,sizesH,limitedH,fullH,fresh,oldBound,newBound,measured"
  forM_ [(12,18),(1000,35),(huge,35)] $ \(a,b) -> do
    let x = boundary zeroV (pairV (N a) (N b))
        space = case sndV (runNew x) of N n -> n; _ -> error "bad report"
        fresh = space - exact x
        old = nodeCount x + fresh
        actual = costSpace (snd (measure Digits step x))
    check x
    unless (actual <= space && space == (if a == 12 then 48 else if a == 1000 then 72 else 660)) (fail "peak")
    putStrLn (show a ++ concatMap ((',' :) . show)
              [nodeCount x,cheap x,bounded x,exact x,fresh,old,exact x+fresh,actual])
  putStrLn "shape,oldH,sizesH,limitedH,fullH"
  forM_ (zip ["number","mixed","zeros","list","duplicated"] specials) $ \(label,v) -> do
    let x = boundary zeroV v
    putStrLn (label ++ concatMap ((',' :) . show) [nodeCount x,cheap x,bounded x,exact x])
  putStrLn "shape,batch,sizesMs,limitedMs,fullMs,nativeMs,productionMs"
  forM_ [("gcd",[pairV (N (huge+i)) (N 35) | i <- [1..100]]),
         ("small",[pairV (N i) (N 35) | i <- [1..100]]),
         ("list",[listV (replicate n (N 1)) | n <- [1024..1035]]),
         ("zeros",[foldr pairV (pairV (N 1) (N huge)) (replicate n zeroV) | n <- [1024..1035]]),
         ("duplicated",[iterate (\v -> pairV v v) (N i) !! 10 | i <- [1..12]])] $ \(label,vs) -> do
    let xs = map (boundary zeroV) vs
    _ <- evaluate (sum (map nodeCount xs))
    [a,b,d,e,f] <- mapM (timeBatch xs) [cheap,bounded,exact,native,production]
    printf "%s,%d,%.3f,%.3f,%.3f,%.3f,%.3f\n" label (length xs) a b d e f

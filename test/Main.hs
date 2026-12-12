module Main (main) where

import Control.Monad (forM_, unless, when)
import Data.List (isInfixOf, isPrefixOf, isSuffixOf, sort)
import System.Directory (listDirectory)
import Data.IORef
import Numeric.Natural (Natural)
import System.Exit (exitFailure)

import Core.Cost
import Core.CostProgram
import Core.Eval
import Core.Library
import Core.Opt
import Core.Term
import Core.Text
import Core.Value
import Surface.Compile
import Surface.Interp

-- A tiny deterministic generator (no dependencies).
newtype Gen = Gen Integer

next :: Gen -> (Integer, Gen)
next (Gen s) =
  let s' = (s * 6364136223846793005 + 1442695040888963407) `mod` (2 ^ (64 :: Int))
  in (s' `div` (2 ^ (33 :: Int)), Gen s')

pick :: Int -> Gen -> (Int, Gen)
pick n g = let (x, g') = next g in (fromIntegral (x `mod` fromIntegral n), g')

genVal :: Int -> Gen -> (Val, Gen)
genVal depth g
  | depth <= 0 = let (k, g') = pick 3 g in (natV (fromIntegral k), g')
  | otherwise =
      let (c, g1) = pick 6 g
      in case c of
           0 -> (zeroV, g1)
           1 -> let (k, g2) = pick 9 g1 in (natV (fromIntegral k), g2)
           _ -> let (a, g2) = genVal (depth - 1) g1
                    (b, g3) = genVal (depth - 1) g2
                in (pairV a b, g3)

genTerm :: Int -> Gen -> (Term, Gen)
genTerm depth g
  | depth <= 0 =
      let (c, g1) = pick 5 g
      in ([Id, Zero, Fst, Snd, suc] !! c, g1)
  | otherwise =
      let (c, g1) = pick 14 g
          sub = genTerm (depth - 1)
      in case c of
           0 -> (Zero, g1)
           1 -> (Fst, g1)
           2 -> (Snd, g1)
           3 -> (Id, g1)
           n | n <= 6 -> let (a, g2) = sub g1; (b, g3) = sub g2 in (a >>> b, g3)
             | n <= 9 -> let (a, g2) = sub g1; (b, g3) = sub g2 in (Pair a b, g3)
             | n <= 11 -> let (a, g2) = sub g1; (b, g3) = sub g2 in (Iter a b, g3)
             | n == 12 -> let (p, g2) = pick 6 g1 in (primTerm (allPrims !! p), g2)
             | otherwise ->
                 let (p, g2) = sub g1; (a, g3) = sub g2; (b, g4) = sub g3
                 in (cond p a b, g4)

-- | Inputs for surface programs: numbers, lists, pairs and arbitrary trees.
genInput :: Gen -> (Val, Gen)
genInput g =
  let (c, g1) = pick 7 g
      small gg = let (k, gg') = pick 12 gg in (natV (fromIntegral k), gg')
      listOf gen gg = let (n, gg') = pick 6 gg in go n gg' []
        where go 0 q acc = (listV acc, q)
              go k q acc = let (v, q') = gen q in go (k - 1 :: Int) q' (v : acc)
      pairOf ga gb gg = let (a, g') = ga gg; (b, g'') = gb g' in (pairV a b, g'')
  in case c of
       0 -> small g1
       1 -> listOf small g1
       2 -> pairOf small small g1
       3 -> pairOf small (listOf small) g1
       4 -> listOf (pairOf small (listOf small)) g1
       5 -> pairOf (genVal 2) (genVal 2) g1
       _ -> genVal 3 g1

sumT, revT :: Term
sumT = Iter Id (Pair one (Pair (Fst >>> Fst) Snd >>> addT))
revT = Iter Id (Pair one (Pair (Fst >>> Fst) Snd))

main :: IO ()
main = do
  failures <- newIORef (0 :: Int)
  let check name ok detail = unless ok $ do
        modifyIORef failures (+ 1)
        n <- readIORef failures
        when (n <= 20) $ putStrLn ("FAIL " ++ name ++ ": " ++ detail)
      section s = putStrLn ("== " ++ s)

  section "library agrees with arithmetic (B.5a)"
  forM_ [0 .. 8] $ \a -> forM_ [0 .. 8 :: Natural] $ \b -> do
    let x = pairV (natV a) (natV b)
        expect p = case p of
          PAdd -> natV (a + b)
          PMonus -> natV (if a > b then a - b else 0)
          PMul -> natV (a * b)
          PLt -> natV (if a < b then 1 else 0)
          PEq -> natV (if a == b then 1 else 0)
          PDivmod | b == 0 -> pairV zeroV (natV a)
                  | otherwise -> pairV (natV (a `div` b)) (natV (a `mod` b))
    forM_ allPrims $ \p -> do
      let got = eval (primTerm p) x
      check (primName p) (got == expect p) (show (a, b, got))
      check (primName p ++ " intrinsic") (evalWith True (primTerm p) x == got) (show (a, b))

  section "intrinsics equal defining terms on arbitrary trees (7.4a)"
  let loopV :: Int -> Gen -> IO Gen
      loopV 0 g = pure g
      loopV n g = do
        let (v, g') = genVal 4 g
        forM_ allPrims $ \p ->
          check (primName p ++ " on trees")
                (evalWith True (primTerm p) v == eval (primTerm p) v) (showVal v)
        loopV (n - 1) g'
  g1 <- loopV 3000 (Gen 1)

  section "named terms"
  check "sum" (eval sumT (pairV (listV (map natV [1, 2, 3, 4])) zeroV) == natV 10) ""
  check "rev" (eval revT (pairV (listV (map natV [1, 2, 3])) zeroV) == listV (map natV [3, 2, 1])) ""

  section "random terms: intrinsics, simplifier, cost models, cost program (B.5b)"
  ratioT <- newIORef []
  ratioS <- newIORef []
  let named = [suc, swap, bool, sumT, revT] ++ map primTerm allPrims
      one1 name t v = do
        let (r, Cost rt rs) = measure Reference t v
            (rd, Cost dt ds) = measure Digits t v
        check (name ++ ": machine value") (r == eval t v) (show t)
        check (name ++ ": digits value") (rd == r) (show t)
        check (name ++ ": intrinsic eval") (evalWith True t v == r) (show t)
        check (name ++ ": digits time <= reference") (dt <= rt) (show (t, showVal v, dt, rt))
        check (name ++ ": digits space <= reference") (ds <= rs) (show (t, showVal v, ds, rs))
        let t' = simplify t
            (r', Cost st _) = measure Reference t' v
        check (name ++ ": simplify value") (r' == r) (show (t, t'))
        check (name ++ ": simplify time") (st <= rt) (show (t, t', st, rt))
        check (name ++ ": text round trip") (parseTerm (printTerm "t" t) == Right (canon t)) (show t)
        -- the cost program, run on a sized version of the input
        let inp = pairV (sizedLeaf v) (initialCtx (nodeCount v))
            out = evalWith True (translate t) inp
            bt = fstV (sndV (sndV out))
            bp = sndV (sndV (sndV out))
        case (asNat bt, asNat bp) of
          (Just t2, Just p2) -> do
            check (name ++ ": time bound sound") (t2 >= rt) (show (t, showVal v, t2, rt))
            check (name ++ ": space bound sound") (p2 >= rs) (show (t, showVal v, p2, rs))
            when (rt > 0) $ modifyIORef ratioT ((fromIntegral t2 / fromIntegral rt :: Double) :)
            when (rs > 0) $ modifyIORef ratioS ((fromIntegral p2 / fromIntegral rs :: Double) :)
          _ -> check (name ++ ": bounds are numerals") False (showVal out)
      loopT :: Int -> Gen -> IO Gen
      loopT 0 g = pure g
      loopT n g = do
        let (t, g') = genTerm 4 g
            (v, g'') = genVal 4 g'
        one1 "random" t v
        loopT (n - 1) g''
      loopN :: Int -> Gen -> IO Gen
      loopN 0 g = pure g
      loopN n g = do
        let (v, g') = genVal 4 g
        forM_ named $ \t -> one1 "named" t v
        loopN (n - 1) g'
  g2 <- loopN 150 g1
  _ <- loopT 4000 g2
  let report nm ref = do
        xs <- readIORef ref
        let sorted = qsort xs
        unless (null xs) $
          putStrLn ("   " ++ nm ++ " bound / measured: median "
                    ++ show (sorted !! (length sorted `div` 2)) ++ ", max " ++ show (last sorted))
  report "time" ratioT
  report "space" ratioS

  section "cost program wrapper (B.4)"
  let step = Snd >>> Pair (Pair Fst Snd >>> addT) Fst   -- (s + i, s)
      cp = costProgram step
  forM_ [(0, 0), (3, 4), (20, 7 :: Natural)] $ \(s, i) -> do
    let x = pairV (pairV (natV s) (natV i)) (pairV (natV s) (natV i))
        (_, Cost rt rs) = measure Reference step x
        out = evalWith True cp x
    case (asNat (fstV out), asNat (sndV out)) of
      (Just t2, Just p2) -> do
        check "wrapper time" (t2 >= rt) (show (s, i, t2, rt))
        check "wrapper space" (p2 >= rs) (show (s, i, p2, rs))
      _ -> check "wrapper result" False (showVal out)
  putStrLn ("   cost program for sum: " ++ show (termSize (translate sumT))
            ++ " term nodes; sum itself: " ++ show (termSize sumT))
  putStrLn ("   as a DAG: " ++ show (dagSize (translate sumT)) ++ " distinct subterms; simplified: "
            ++ show (termSize (simplify (translate sumT))) ++ " nodes")
  check "cost program text round trip" (parseTerm (printTerm "cost" cp) == Right (canon cp)) ""

  section "surface programs (test/cases, examples)"
  -- capitalized files are modules that the cases import
  cases <- sort . filter (\f -> ".nl" `isSuffixOf` f && take 1 f >= "a")
             <$> listDirectory "test/cases"
  forM_ cases $ \file -> do
    src <- readFile ("test/cases/" ++ file)
    let directive d = [ drop (length d) l | l <- lines src, d `isPrefixOf` l ]
        inputs = directive "-- input: "
        outputs = directive "-- output: "
        errors = directive "-- expect-error: "
    r <- compileFile ("test/cases/" ++ file)
    case (r, errors) of
      (Left e, [want]) -> check file (want `isInfixOf` e) ("wrong error: " ++ e)
      (Left e, _) -> check file False ("does not compile: " ++ e)
      (Right _, _ : _) -> check file False "compiled, but an error was expected"
      (Right c, []) -> do
        check file (length inputs == length outputs && not (null inputs)) "bad test directives"
        check (file ++ ": core text round trip")
              (parseTerm (printTerm "step" (cStep c)) == Right (canon (cStep c))) ""
        let loop _ [] = pure ()
            loop s ((inp, want) : more) = case parseVal inp of
              Left e -> check file False e
              Right i -> do
                let x = pairV (pairV (natV (nodeCount s)) (natV (nodeCount i))) (pairV s i)
                    r0 = eval (cStep c) x
                    (r1, Cost rt rs) = measure Reference (cStep c) x
                    (r2, Cost dt ds) = measure Digits (cStep c) x
                    bound = evalWith True (cCost c) x
                    here = file ++ " on " ++ inp
                check here (showVal (sndV r0) == want) ("got " ++ showVal (sndV r0) ++ ", want " ++ want)
                check (here ++ ": reference machine") (r1 == r0) ""
                check (here ++ ": intrinsics") (r2 == r0 && evalWith True (cStep c) x == r0) ""
                case (asNat (fstV bound), asNat (sndV bound)) of
                  (Just bt, Just bs) -> do
                    check (here ++ ": time bound") (bt >= rt && bt >= dt) (show (bt, rt, dt))
                    check (here ++ ": space bound") (bs >= rs && bs >= ds) (show (bs, rs, ds))
                  _ -> check (here ++ ": cost program result") False (showVal bound)
                loop (fstV r0) more
        loop zeroV (zip inputs outputs)
        -- differential test on random inputs: the compiled term against a
        -- direct interpreter that also checks every obligation as it runs
        let rounds :: Int -> Val -> Gen -> IO ()
            rounds 0 _ _ = pure ()
            rounds k s g = do
              let (i, g') = genInput g
                  x = pairV (pairV (natV (nodeCount s)) (natV (nodeCount i))) (pairV s i)
                  got = evalWith True (cStep c) x
              case interp (cIR c) x of
                Left e -> check (file ++ " on " ++ showVal i) False e
                Right want -> check (file ++ " on " ++ showVal i ++ " in state " ++ showVal s)
                                    (got == want) ("compiled " ++ showVal got ++ ", interpreted " ++ showVal want)
              -- now and then start again from the initial state
              let (z, g'') = pick 5 g'
              rounds (k - 1) (if z == 0 then zeroV else fstV got) g''
        rounds 60 zeroV (Gen (fromIntegral (length src)))
  examples <- sort . filter (".nl" `isSuffixOf`) <$> listDirectory "examples"
  forM_ examples $ \file -> do
    r <- compileFile ("examples/" ++ file)
    check ("examples/" ++ file) (either (const False) (const True) r) (either id (const "") r)
  putStrLn ("   " ++ show (length cases) ++ " cases, " ++ show (length examples) ++ " examples")

  n <- readIORef failures
  if n == 0 then putStrLn "all tests passed" else do
    putStrLn (show n ++ " failures")
    exitFailure

qsort :: Ord a => [a] -> [a]
qsort [] = []
qsort (p : xs) = qsort [x | x <- xs, x < p] ++ [p] ++ qsort [x | x <- xs, x >= p]

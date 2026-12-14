module Main (main) where

import Control.Exception (evaluate)
import System.Timeout (timeout)
import Control.Monad (forM_, unless, when)
import Data.List (intercalate, isInfixOf, isPrefixOf, isSuffixOf, sort)
import qualified Data.Map as M
import System.Directory (listDirectory)
import Data.IORef
import Numeric.Natural (Natural)
import System.Exit (exitFailure)

import Core.Cost
import Literal (plain)
import Core.CostProgram
import Core.Eval
import qualified Core.Growth as G
import Core.Library
import Core.Opt
import qualified Core.Report as R
import Core.Term
import Core.Text
import Core.Value
import Surface.Compile
import Surface.Interp
import Surface.Parser (parseModule)
import Surface.Prelude (preludeSource)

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
             | n <= 11 -> let (h, g2) = sub g1 in (Repeat h, g2)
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
sumT = walkList (Pair (Fst >>> Fst) Snd >>> addT)
revT = walkList (Pair (Fst >>> Fst) Snd)

walkList :: Term -> Term
walkList update = Pair Fst Id >>> Repeat (go (Pair (Fst >>> Snd) update)) >>> Snd

main :: IO ()
main = do
  failures <- newIORef (0 :: Int)
  let check name ok detail = unless ok $ do
        modifyIORef failures (+ 1)
        n <- readIORef failures
        when (n <= 20) $ putStrLn ("FAIL " ++ name ++ ": " ++ detail)
      section s = putStrLn ("== " ++ s)

  section "weighted input paths"
  let summary t = (\b -> (G.maxWeight (G.weights b), G.gain b)) <$> G.analyze t
      duplicate = Pair Id Id
      descendant = Fst >>> Snd
  forM_ [(swap,(1,1)), (duplicate,(2,1)), (Pair Fst descendant,(2,1)),
         (cond Id Fst descendant,(1,0)), (duplicate >>> Fst,(1,0)),
         (Iter swap,(1,0)), (Iter (suc >>> suc),(2,0)),
         (Repeat (Pair duplicate suc),(1,0))] $ \(t,want) ->
    check "growth certificate" (summary t == Just want) (show (t,summary t))
  let left = G.subtree [False]
      child = G.subtree [False,True]
      branches = G.alternative left child
  check "overlap after a branch" (G.maxWeight branches == 1
    && G.maxWeight (G.together branches child) == 2) ""
  check "unbounded duplication" (G.analyze (Iter duplicate) == Nothing
    && G.analyze (Repeat (go duplicate)) == Nothing) ""
  check "projected multiplicity" (fmap (\b -> G.nodeBound b (pairV (N 7) (N 23)))
    (G.analyze (Pair Fst Fst)) == Just 15) ""

  section "unary repeat and derived control flow"
  section "counted iteration and fixed points"
  let guarded = Iter (cond Fst Id (Pair Zero Snd))
      early = Repeat (Pair Snd Snd)
      controls = [Iter Zero, Iter Id, Iter suc, guarded, early, cond Fst Snd Id,
                  Pair Id Id >>> early >>> suc, Repeat Zero, Repeat Id]
      huge = N (2^(256 :: Int))
  check "unary iter syntax" (parseTerm "t = iter(snd)" == Right (Iter Snd)) ""
  check "legacy repeat" (parseTerm "t = repeat(id)" == Right (Repeat Id)) ""
  forM_ controls $ \t -> do
    let text = printTerm "t" t
    check "seven-form serialization" (not ("repeat(" `isInfixOf` text)
      && parseTerm text == Right (canon t)) text
    forM_ [zeroV, N 3, listV [N 2,N 3]] $ \n ->
      forM_ [zeroV, N 4, pairV (N 5) (N 3)] $ \s -> do
        let x = pairV n s
        check "literal iteration agrees with plan" (plain t x == eval t x) (show (t,x))
  forM_ [(Iter Id, N 5, N 5), (Iter Zero, N 5, zeroV),
         (guarded, pairV (N 1) (N 3), N 4),
         (early, N 7, zeroV)] $ \(t,s,want) -> do
    let x = pairV huge s
        (out,cost) = measure Reference (simplify t) x
    ok <- timeout 2000000 (evaluate (out == want && costTime cost < 5000))
    check "fixed point skips unused fuel" (ok == Just True) (show t)

  let runLoop h n s = eval (Repeat h) (pairV n (natV s))
  check "empty fuel" (runLoop Zero zeroV 7 == natV 7) ""
  check "exhaustion" (runLoop (go suc) (natV 3) 5 == natV 8) ""
  check "early exit" (runLoop (stop suc) (natV 3) 5 == natV 6) ""
  check "opaque fuel" (runLoop (go suc) (listV [natV 9, natV 6]) 3 == natV 5) ""
  check "zero body result" (runLoop Zero (natV 2) 5 == zeroV) ""
  check "legacy syntax" (parseTerm "t = iter(id, snd)" == Right (canon (iter Id Snd))) ""
  forM_ [zeroV, natV 1, natV 3, listV [natV 2, natV 4]] $ \n -> do
    let x = pairV n (natV 5)
        expected = if isZero n then natV 6 else n
    check "legacy early exit or base" (eval (iter suc (stop Fst)) x == expected) (show x)
    check "legacy exhaustion" (eval (iter suc (go (Snd >>> suc))) x == natV (6 + spineLen n)) (show x)
    let expensive = Pair (natT 100) Id >>> Repeat (go suc)
        branch = if isZero n then cond Fst Id expensive else cond Fst expensive Id
        (y, cost) = measure Reference branch x
    check "only selected branch runs" (y == x && costTime cost < 100) (show x)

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
  let named = controls ++ [suc, swap, bool, sumT, revT] ++ map primTerm allPrims
      prepare optimize t =
        let step = Snd >>> Snd >>> t
            extended = optimize (R.reportTerm R.WithAllocation step)
        in (t, step, compile True (costProgram step), compile True extended,
            compile True (optimize (R.reportTermFor Digits R.WithAllocation step)))
      namedPrograms = map (prepare simplify) named
      one1 name (t, step, standard, extended, digitsCode) v = do
        let (r, Cost rt rs) = measure Reference t v
            (rd, Cost dt ds) = measure Digits t v
        forM_ (G.analyze t) $ \certificate ->
          check (name ++ ": logical size") (nodeCount r <= G.nodeBound certificate v)
            (show (t,v,r,certificate))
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
        -- Embed arbitrary inputs at the actual step boundary.
        let x = pairV (pairV zeroV (natV (nodeCount v))) (pairV zeroV v)
            (_, Cost stepTime stepSpace) = measure Reference step x
            (_, Cost _ fresh) = measureFresh step x
            out = run standard x
            bt = fstV out
            bp = sndV out
            decoded = R.decodeReport R.WithAllocation (run extended x)
        let (_, Cost tw sw) = measure Digits step x
            digitsPeak = costSpace (snd (measureFreshFor Digits step x))
            reserve = costSpace (snd (measure Digits Id x))
            actual = [("time",tw),("space",sw),("allocation",measureAllocationFor Digits step x)]
        case R.decodeReport R.WithAllocation (run digitsCode x) of
          Left e -> check name False e
          Right report -> do
            check (name ++ ": digits fresh storage covered")
              (maybe False (>= reserve + digitsPeak) (R.lookupBound "space" report)) (show report)
            forM_ actual $ \(field,n) ->
              check (name ++ ": digits " ++ field) (maybe False (>= n) (R.lookupBound field report))
                (show (t,v,actual,report))
        case decoded of
          Left e -> check name False e
          Right report -> do
            check (name ++ ": same time and space")
              (R.lookupBound "time" report == asNat bt && R.lookupBound "space" report == asNat bp) ""
            check (name ++ ": allocation bound")
              (maybe False (>= measureAllocation step x) (R.lookupBound "allocation" report)) (show report)
        case (asNat bt, asNat bp) of
          (Just t2, Just p2) -> do
            check (name ++ ": time bound sound") (t2 >= stepTime) (show (t, showVal v, t2, stepTime))
            check (name ++ ": space bound sound") (p2 >= stepSpace) (show (t, showVal v, p2, stepSpace))
            check (name ++ ": fresh storage covered") (p2 >= costSpace (snd (measure Reference Id x)) + fresh) (show (t, p2, fresh))
            when (stepTime > 0) $ modifyIORef ratioT ((fromIntegral t2 / fromIntegral stepTime :: Double) :)
            when (stepSpace > 0) $ modifyIORef ratioS ((fromIntegral p2 / fromIntegral stepSpace :: Double) :)
          _ -> check (name ++ ": bounds are numerals") False (showVal out)
      loopT :: Int -> Gen -> IO Gen
      loopT 0 g = pure g
      loopT n g = do
        let (t, g') = genTerm 4 g
            (v, g'') = genVal 4 g'
        one1 "random" (prepare id t) v
        loopT (n - 1) g''
      loopN :: Int -> Gen -> IO Gen
      loopN 0 g = pure g
      loopN n g = do
        let (v, g') = genVal 4 g
        forM_ namedPrograms $ \t -> one1 "named" t v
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


  section "digits intrinsic rules"
  let mixed = pairV zeroV (pairV (natV 2) (natV 8))
      operands = mixed : pairV (natV 3) mixed : map natV [0,1,2,3,7,8,9,15,16,31,32]
  forM_ allPrims $ \prim -> do
    let t = Snd >>> primTerm prim
        code = compile True (simplify (wrapper Intrinsics t))
    forM_ operands $ \a -> forM_ operands $ \b -> do
      let x = pairV (pairV (natV (nodeCount a)) (natV (nodeCount b))) (pairV a b)
          out = run code x
          (v, Cost work space) = measure Digits t x
          stats = fstV (sndV out)
          allocated = measureAllocationFor Digits t x
      check ("digits " ++ primName prim)
        (fstV out == v && asNat (fstV stats) == Just work
         && maybe False (>= space) (asNat (sndV stats))
         && asNat (sndV (sndV (sndV out))) == Just allocated)
        (show (a,b,work,space,allocated,out))
  section "predictor-only spine specialization"
  let loadDigits term = either fail pure (R.parsePredictor
        ("-- newlang-cost 1 digits standard\n" ++ printTerm "cost" term))
      longPrefix = foldr pairV mixed (replicate 33 zeroV)
      spineCases = zeroV : longPrefix : operands
      -- Same first instruction as the helper, different continuation.
      nearMatch = comps (init (chain (canon spineInfo))) >>> Fst
  forM_ [spineInfo,simplify spineInfo,nearMatch,
         Fst >>> spineInfo >>> Snd, Pair spineInfo Id, Repeat (stop spineInfo)] $ \t -> do
    p <- loadDigits t
    let prepared = preparePredictor p
        ordinary = evalWith True t
    forM_ spineCases $ \x ->
      check "prepared and ordinary code agree" (prepared x == ordinary x) (show (t,x))
  let huge = 2^(128::Int)
      boundaryOf a b = pairV (pairV (N (nodeCount a)) (N (nodeCount b))) (pairV a b)
      largeInputs = [boundaryOf (N huge) (N 3), boundaryOf (N 2) (N huge),
                     boundaryOf (pairV (N 1) (N huge)) (N 3)]
  forM_ allPrims $ \prim -> forM_ [R.Standard,R.WithAllocation] $ \s -> do
    let t = Snd >>> primTerm prim
        p = R.predictorFor Digits s t
    loaded <- either fail pure (R.parsePredictor (R.printPredictor p))
    let prepared = preparePredictor loaded
    forM_ largeInputs $ \x -> do
      let (_,Cost tw sw) = measure Digits t x
          expected = case s of
            R.Standard -> Nothing
            R.WithAllocation -> Just (measureAllocationFor Digits t x)
          correct = case R.decodeReport s (prepared x) of
            Left _ -> False
            Right r -> R.lookupBound "time" r == Just tw
                    && maybe False (>= sw) (R.lookupBound "space" r)
                    && R.lookupBound "allocation" r == expected
      -- A regression to the logical scan would require 2^128 iterations.
      result <- timeout 5000000 (evaluate correct)
      check ("large spine " ++ primName prim) (result == Just True) (show (s,x,result))
  section "compressed boundary storage (8.9)"
  let initial x = costSpace (snd (measure Reference Id x))
      samples = [boundaryOf a b | a <- spineCases, b <- spineCases]
      bare = evalWith False initialSpace
      portable = evalWith True initialSpace
  forM_ samples $ \x ->
    check "core reserve equals unshared peak"
      (portable (pairV (N (nodeCount x)) x) == N (initial x)) (show x)
  forM_ [boundaryOf a b | a <- map N [0..3], b <- map N [0..3]] $ \x ->
    check "bare core reserve" (bare (pairV (N (nodeCount x)) x) == N (initial x)) (show x)
  -- The shortcut must match the defining term even with insufficient fuel.
  forM_ [initialSpace,simplify initialSpace] $ \helper -> do
    p <- loadDigits helper
    let prepared = preparePredictor p
    forM_ [pairV k v | k <- map N [0..5] ++ [mixed], v <- spineCases] $ \x ->
      check "reserve traversal order" (prepared x == portable x) (show x)
  forM_ [Reference,Digits] $ \model -> forM_ [R.Standard,R.WithAllocation] $ \schema -> do
    let p = R.predictorFor model schema Id
    loaded <- either fail pure (R.parsePredictor (R.printPredictor p))
    let predict = preparePredictor loaded
        expected x = pairV zeroV (case schema of
          R.Standard -> N (initial x)
          R.WithAllocation -> pairV (N (initial x)) zeroV)
    forM_ samples $ \x ->
      check "prepared reserve" (predict x == expected x) (show (model,schema,x))
    let hugeInputs = boundaryOf zeroV (N huge) : largeInputs
    ok <- timeout 5000000 (evaluate (all (\x -> predict x == expected x) hugeInputs))
    check "serialized large boundary" (ok == Just True) (show (model,schema,ok))
    -- The much smaller reserve cannot substitute for the logical width.
    let t = Snd >>> Snd >>> Snd
        x = boundaryOf zeroV (N huge)
        out = preparePredictor (R.predictorFor model schema t) x
    wide <- timeout 5000000 (evaluate (case R.decodeReport schema out of
      Left _ -> False
      Right report -> maybe False (>= digits (huge-1)) (R.lookupBound "time" report)))
    check "logical width retained" (wide == Just True) (show (model,schema,wide))
  section "collective storage in digits loops (B.7)"
  let headOfSource = Fst >>> Fst
      moveHead = Pair headOfSource Snd
      dropOne = Pair Fst one >>> monusT
      move = Pair dropOne moveHead
      -- Build a list inside the step, move its elements, then retain the
      -- reversed list while building another list as scratch storage.
      stage start body = Pair Fst start >>> Repeat (go body)
      workload item update =
        let build = stage (Pair (Pair one one) Zero) (Pair Fst (Pair item Snd)) >>> Snd
            visit = Pair Fst (stage (Pair Snd Zero) update >>> Snd)
        in Snd >>> Pair Fst build >>> visit >>> Pair Snd (stage Zero (Pair one Id))
      oneShot = Repeat (stop move)
      noGroups = wrapperWith Off Intrinsics
      groupInput = boundaryOf (listV (replicate 128 (N 1))) (N 1)
  check "one-shot skips group setup"
    (wrapper Intrinsics oneShot == noGroups oneShot &&
     wrapperWith Transfer Intrinsics oneShot /= noGroups oneShot) ""
  forM_ allPrims $ \op -> do
    let newHead = Pair Fst one >>> primTerm op
        insert = Repeat (go (Pair (Pair newHead Fst) Snd))
    check ("fresh head blocks grouping: " ++ primName op)
      (wrapper Intrinsics insert == noGroups insert) ""
  forM_ [("shared",Fst),("distinct",Pair one one)] $ \(name,item) -> do
    let t = workload item move
        live = costSpace (snd (measureFreshFor Digits t groupInput))
        h = initial groupInput
        control = evalWith True (noGroups t) groupInput
        before = fstV (sndV control)
        stats = sndV (sndV control)
        p = R.predictorFor Digits R.WithAllocation t
    loaded <- either fail pure (R.parsePredictor (R.printPredictor p))
    report <- either fail pure (R.decodeReport R.WithAllocation (preparePredictor loaded groupInput))
    let space = R.lookupBound "space" report
    check (name ++ " covers fresh peak") (maybe False (>= h + live) space) (show report)
    check (name ++ " preserves time and allocation")
      (R.lookupBound "time" report == asNat (fstV before) &&
       R.lookupBound "allocation" report == asNat (sndV stats)) (show report)
    when (name == "shared") $
      check "monus preserves the element union"
        (live == 389 && space <= Just (h + 392) && space < asNat (sndV before)) (show report)
  section "cost model and report schemas (14.1)"
  let fails = either (const True) (const False)
  forM_ [Reference,Digits] $ \model -> forM_ [R.Standard, R.WithAllocation] $ \schema -> do
    let p = R.predictorFor model schema (Pair Id Id)
        src = R.printPredictor p
    check "predictor metadata round trip" (R.parsePredictor src == Right p) ""
    check "plain core reader" (parseTerm src == Right (canon (R.predictionTerm p))) ""
    check "duplicate header" (fails (R.parsePredictor (head (lines src) ++ "\n" ++ src))) ""
  forM_ ["", "-- newlang-cost 1 other standard", "-- newlang-cost 1 reference other",
         "-- newlang-cost 2 reference standard"] $ \header ->
    check "unsupported metadata" (fails (R.parsePredictor (header ++ "\ncost = id"))) header
  check "compressed pairs" (fmap R.fields (R.decodeReport R.WithAllocation (natV 5))
    == Right [("time",0),("space",0),("allocation",3)]) ""
  check "absent allocation" (fmap (R.lookupBound "allocation") (R.decodeReport R.Standard (natV 2))
    == Right Nothing) ""
  check "missing subtree" (fails (R.decodeReport R.WithAllocation (natV 1))) ""
  check "non-numeral" (fails (R.decodeReport R.Standard (pairV (pairV (natV 1) zeroV) zeroV))) ""
  check "allocation excludes input and counts discarded cells"
    (measureAllocation (Snd >>> Snd >>> Zero) (natV 9) == 7) ""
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
  -- Sharing doubles the logical tree at each iteration, but each new
  -- pair keeps just one additional cell live. Never unfold the result.
  let duplicate = Snd >>> Repeat (go (Pair Id Id))
      fuel = listV (replicate 128 (natV 1))
      boundary = pairV (pairV (natV (nodeCount fuel)) (natV 1)) (pairV fuel (natV 1))
      predicted = evalWith True (simplify (costProgram duplicate)) boundary
      actualFresh = costSpace (snd (measureFresh duplicate boundary))
  check "duplication fresh peak" (actualFresh == 130) (show actualFresh)
  check "duplication preserves sharing"
    (asNat (sndV predicted) == Just (costSpace (snd (measure Reference Id boundary)) + actualFresh)) (showVal predicted)
  putStrLn ("   cost program for sum: " ++ show (termSize (costProgram sumT))
            ++ " term nodes; sum itself: " ++ show (termSize sumT))
  putStrLn ("   as a DAG: " ++ show (dagSize (costProgram sumT)) ++ " distinct subterms; simplified: "
            ++ show (termSize (simplify (costProgram sumT))) ++ " nodes")
  check "cost program text round trip" (parseTerm (printTerm "cost" cp) == Right (canon cp)) ""

  section "main proof demand, intervals and exact retry"
  pre <- either fail pure (parseModule "<prelude>" preludeSource)
  let compileStep expr = do
        m <- parseModule "Branch.nl" ("step ((a,b), (s,i)) = (s, " ++ expr ++ ")")
        compileLoaded (Loaded pre (M.singleton "Branch" m) "Branch")
      verifyErasure name expr predicate =
        case (compileStep ("(" ++ expr ++ " :: (" ++ predicate ++ "))"), compileStep expr) of
          (Right c, Right plain) -> check name (cStep c == cStep plain) "proof changed core step"
          (Left msg, _) -> check name False msg
          (_, Left msg) -> check name False msg
      flags arms = "[" ++ intercalate ","
        ["if (a + " ++ show j ++ ") * b > 2 then " ++ arms | j <- [1..32 :: Int]] ++ "]"
  -- Nonliteral arms need slicing. Inspecting every flag needs intervals.
  verifyErasure "spine-only proof" (flags "a else b") "\\xs -> xs == 32"
  verifyErasure "element intervals" (flags "1 else 0") "List (\\h -> h < 2)"
  verifyErasure "guard correlation" "if a then 1 else 0"
    "\\v -> if a then v == 1 else v == 0"
  forM_ ["(1 :: (\\v -> 0)) else 0", "1 else (0 :: (\\v -> 0))"] $ \arms ->
    case compileStep ("([if a then " ++ arms ++ "] :: (\\xs -> xs == 1))") of
      Left msg -> check "nested obligation" ("must satisfy its annotation" `isInfixOf` msg) msg
      Right _ -> check "nested obligation" False "dropped a failing check in a list head"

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
        when (file == "ok_weighted_paths.nl" || file == "ok_dup.nl") $
          check (file ++ ": structural fuel")
            (any ("exponential" `isInfixOf`) (cWarnings c) == (file == "ok_dup.nl"))
            (show (cWarnings c))
        -- Both variants must actually select the two-phase lowering.
        when ("ok_two_phase" `isPrefixOf` file) $ do
          let ascent = case cStep c of
                Pair _ result -> case reverse (chain result) of
                  Snd : Iter (Pair (Comp Fst Snd) _) : Pair Fst Id : _ -> True
                  _ -> False
                _ -> False
          check (file ++ ": counted ascent") ascent "missing frame-driven Iter"
        let digitsBound = preparePredictor (R.predictorFor Digits R.Standard (cStep c))
            loop _ [] = pure ()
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
                let digitsReport = digitsBound x
                check (here ++ ": digits predictor")
                  (maybe False (>= dt) (asNat (fstV digitsReport)) && maybe False (>= ds) (asNat (sndV digitsReport)))
                  (show (digitsReport,dt,ds))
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

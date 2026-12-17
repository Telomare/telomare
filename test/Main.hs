module Main (main) where

import Control.Exception (evaluate)
import System.Timeout (timeout)
import Control.Monad (forM_, unless, when)
import qualified Data.ByteString.Char8 as Bytes
import Data.List (intercalate, isInfixOf, isPrefixOf, isSuffixOf, sort)
import qualified Data.Map as M
import System.Directory (listDirectory)
import Data.IORef
import Numeric.Natural (Natural)
import Numeric (showHex)
import System.Exit (exitFailure)

import Core.Cost
import Core.Content
import Core.SHA256 (sha256)
import Literal (plain)
import Core.CostProgram
import qualified Core.Demand as D
import Core.Eval
import qualified Core.Growth as G
import Core.Library
import Core.Opt
import qualified Core.Potential as Pot
import qualified Core.Recurrence as Rec
import qualified Core.Report as R
import qualified Core.Selection as Select
import qualified Core.Symbolic as Symbolic
import Core.Term
import Core.Text
import Core.Value
import Surface.Compile
import qualified Surface.EGraph as EG
import qualified Surface.Traversal as Traversal
import Surface.Interp
import Surface.Parser (parseTyped)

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

  section "Core content IDs and derivation keys"
  let sha = concatMap (\c -> let n = fromEnum c in [ '0' | n < 16 ] ++ showHex n "")
            . Bytes.unpack . sha256 . Bytes.pack
  forM_ [("","e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
         ("abc","ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
         (replicate 56 'a',"b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a")]
    $ \(s,expected) -> check "SHA-256 vector" (sha s == expected) (sha s)
  let a = termId (Comp (Comp Fst Id) (Comp Snd Zero))
      b = termId (Fst >>> Snd >>> Zero)
      key tag = artifactKey (Bytes.pack tag)
  check "canonical composition" (a == b && parseDigest (show a) == Just a) (show a)
  check "stable node format" (show (termId Zero) ==
    "b037a6f1df7fe9a1b778e632bcde944a41b6d41b285378d118f5f9e17d4b30ac") ""
  check "constructor tags and child order"
    (termId (Pair Fst Snd) /= termId (Pair Snd Fst) && termId (Pair Fst Snd) /= termId (Fst >>> Snd)) ""
  check "version and dependency separation"
    (key "test/1" [a] /= key "test/2" [a] &&
     key "test/1" [a,termId Fst] /= key "test/1" [termId Fst,a]) ""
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
  check "legacy repeat rejected" (either (const True) (const False) (parseTerm "t = repeat(id)")) ""
  check "legacy 2-arg iter rejected" (either (const True) (const False) (parseTerm "t = iter(id, snd)")) ""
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
  forM_ [zeroV, natV 1, natV 3, listV [natV 2, natV 4]] $ \n -> do
    let x = pairV n (natV 5)
        expensive = Pair (natT 100) Id >>> Repeat (go suc)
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
            extended = optimize (R.reportTerm Reference R.WithAllocation step)
        in (t, step, compile True (costTerm Reference step), compile True extended,
            compile True (optimize (R.reportTerm Digits R.WithAllocation step)))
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
            (_, Cost _ fresh) = measureFresh Reference step x
            out = run standard x
            bt = fstV out
            bp = sndV out
            decoded = R.decodeReport R.WithAllocation (run extended x)
        let (_, Cost tw sw) = measure Digits step x
            digitsPeak = costSpace (snd (measureFresh Digits step x))
            reserve = costSpace (snd (measure Digits Id x))
            actual = [("time",tw),("space",sw),("allocation",measureAllocation Digits step x)]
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
              (maybe False (>= measureAllocation Reference step x) (R.lookupBound "allocation" report)) (show report)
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
        code = compile True (simplify (wrapper Digits t))
    forM_ operands $ \a -> forM_ operands $ \b -> do
      let x = pairV (pairV (natV (nodeCount a)) (natV (nodeCount b))) (pairV a b)
          out = run code x
          (v, Cost work space) = measure Digits t x
          stats = fstV (sndV out)
          allocated = measureAllocation Digits t x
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
        p = R.predictor Digits s t
    loaded <- either fail pure (R.parsePredictor (R.printPredictor p))
    let prepared = preparePredictor loaded
    forM_ largeInputs $ \x -> do
      let (_,Cost tw sw) = measure Digits t x
          expected = case s of
            R.Standard -> Nothing
            R.WithAllocation -> Just (measureAllocation Digits t x)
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
  section "symbolic ceilings for every boundary"
  let relay = Pair (Snd >>> Fst) (Snd >>> Snd)
      affine = Symbolic.Affine
      universal = [(R.Time,affine 4 2),(R.Space,affine 1 2),(R.Allocation,affine 1 2)]
      terms = [Id,Pair Zero Zero,relay,Pair Zero (natT 4),
               cond Fst Snd Fst,Pair Snd (Snd >>> Fst),
               Pair (natT 2) Snd >>> Repeat (go (Pair Zero Id))]
  check "crossing affine limits" (Symbolic.within (affine 4 2) (affine 2 3)
    && not (Symbolic.within (affine 4 2) (affine 1 3))
    && not (Symbolic.within (affine 4 2) (affine 1000 1))) ""
  forM_ [Reference,Digits] $ \model -> do
    check "relay universal costs" (Symbolic.bounds model relay == Right universal) ""
    forM_ terms $ \term -> do
      bounds <- either (fail . ((show term ++ ": ") ++)) pure (Symbolic.bounds model term)
      let predict = Select.forecast model R.WithAllocation term
      forM_ (largeInputs ++ [boundaryOf zeroV (N huge)] ++ samples) $ \x -> do
        actual <- either fail pure (predict x)
        forM_ bounds $ \(field,formula) -> do
          let reserve = if field == R.Space then initial x else 0
              limit = reserve + Symbolic.atWidth (digits (nodeCount x)) formula
          check "symbolic bound covers published report"
            (maybe False (<= limit) (R.lookupBound (R.fieldName field) actual))
            (show (model,term,x,field,formula,limit,actual))
  section "recurrence bounds for input-sized loops"
  (source,rewrites,_) <- compilePlans 7 "examples/surface/Projections.surface" >>= either fail pure
  let plans = cStep source : map (cStep . fst) rewrites
      traversal f = Pair (Snd >>> Snd) (Snd >>> Fst) >>> Repeat (go f)
      cases = [boundaryOf mixed v | v <- spineCases ++ [N 80,foldr pairV zeroV (replicate 70 mixed)]]
              ++ [boundaryOf (N 256) longPrefix, boundaryOf zeroV zeroV,
                  boundaryOf zeroV (pairV (N 128) zeroV)]
      testBound model term = either fail (covers model term) (Rec.bounds model term)
      covers model term bs = do
        let predict = Select.forecast model R.WithAllocation term
        forM_ cases $ \x -> do
          report <- either fail pure (predict x)
          forM_ bs $ \(field,formula) -> do
            let reserve = if field == R.Space then initial x else 0
                limit = reserve + Rec.atSize (nodeCount x) formula
            check "recurrence covers published report"
              (maybe False (<= limit) (R.lookupBound (R.fieldName field) report))
              (show (model,x,field,formula,limit,report))
      formula = Rec.Formula
  check "mixed ceiling comparison"
    (Rec.within (formula 6 0 0 0) (formula 0 0 0 1)
      && Rec.within (formula 1 1 0 0) (formula 0 0 1 0)
      && not (Rec.within (formula 0 0 1 0) (formula 100 1 0 0))
      && not (Rec.within (formula 7 0 0 0) (formula 0 0 0 1))
      && not (Rec.within (formula 0 0 0 1) (formula 1000 1000 1000 0))) ""
  forM_ [Reference,Digits] $ \model -> do
    let results = map (Rec.bounds model) plans
    check "fusion improves traversal bounds"
      (length plans == 2 && Rec.select [] results == Just 1) (show results)
    mapM_ (testBound model) (traversal suc : plans)
    case Rec.bounds model (traversal (traversal suc)) of
      Left _ -> pure ()
      Right bs -> fail ("certified nested traversal " ++ show bs)
  forM_ [PAdd,PMonus,PLt,PEq] $ \p ->
    testBound Digits (traversal (Pair Id (natT 3) >>> primTerm p))
  count <- compileFile "examples/surface/Length.surface" >>= either fail pure
  testBound Digits (cStep count)
  section "Pareto ordering of extraction estimates"
  let fixed n = formula n 0 0 0
      profile t s a = Right [(R.Time,t),(R.Space,fixed s),(R.Allocation,fixed a)]
      estimates = [(profile (fixed 10) 20 30,'t'),(profile (fixed 10) 20 30,'='),
                   (profile (fixed 11) 21 31,'d'),(profile (fixed 12) 14 24,'m'),
                   (profile (fixed 13) 10 28,'s'),(profile (fixed 14) 16 18,'a'),
                   (Left "unknown",'?')]
      order caps = Rec.paretoOrder caps estimates
  check "resource leaders before compromises, ties and dominated backups"
    (order [] == "tsam=d?") (order [])
  check "inconclusive estimates precede misses and follow feasible plans"
    (order [(R.Space,fixed 14)] == "ms?ta=d")
    (order [(R.Space,fixed 14)])
  let crossing = [(profile (fixed 5) 8 9,'c'),(profile (fixed 6) 8 9,'d'),
                  (profile (formula 0 1 0 0) 8 9,'w')]
  check "crossing time bounds both survive before dominated estimates"
    (Rec.paretoOrder [] crossing == "cwd") ""
  section "compositional traversal equivalence"
  [(fused,_)] <- pure rewrites
  [(before,after)] <- pure (Traversal.equalities (cBody source) (cBody fused))
  caller <- compileFile "examples/surface/ProjectPair.surface" >>= either fail pure
  let body = cBody caller
      fusion t | t == before = pure [(after,["fusion"])]
               | t == after = pure [(before,["reverse"])]
               | otherwise = pure []
  candidates@(best:_) <- EG.search 7 fusion body
  let substitute = Traversal.replaceMany body . EG.bindings
      substituted = substitute best
  check "fusion reused at both sites"
    (map (M.size . EG.bindings) candidates == [2,1,1] && termSize substituted < termSize (cStep caller)) ""
  check "nested result cannot establish unary equality"
    (null (Traversal.equalities body (cBody fused))) ""
  forM_ [False,True] $ \intr -> do
    let original = evalWith intr (cStep caller)
        optimized = map (evalWith intr . substitute) candidates
        randomPair seed = let (s,g) = genVal 5 (Gen seed)
                              (i,_) = genVal 5 g
                          in boundaryOf s i
    forM_ (cases ++ map randomPair [1..200]) $ \x ->
      check "substitution preserves state and output" (all (\f -> original x == f x) optimized) (show x)
  testBound Digits substituted
  section "compositional resource contracts"
  dual <- compileFile "examples/surface/DualCount.surface" >>= either fail pure
  [(name,tally)] <- pure (cFunctions dual)
  contract <- either fail pure (Rec.inferContract Digits tally)
  let imported = [(name,contract)]
  check "standalone tally contract" (Right (Rec.contractBounds contract) == Rec.bounds Digits tally) ""
  (combined,applied) <- either fail pure (Rec.boundsWith Digits imported (cStep dual))
  check "the imported contract covers two distinct arguments"
    (applied == [name,name] && Right combined == Rec.bounds Digits (cStep dual)) (show (combined,applied))
  covers Digits (cStep dual) combined
  -- The same contract is usable in another caller even across renaming.
  check "structural reuse across callers"
    (Rec.boundsWith Digits imported (cStep count) ==
      ((,[name]) <$> Rec.bounds Digits (cStep count))) ""
  [(_,mapA),(_,mapB)] <- pure (cFunctions source)
  forM_ [Digits,Reference] $ \model -> do
    a <- either fail pure (Rec.inferContract model mapA)
    b <- either fail pure (Rec.inferContract model mapB)
    let checkUses label env target expected = do
          (bs,used) <- either fail pure (Rec.boundsWith model env target)
          check label (used == expected && Right bs == Rec.bounds model target) (show (bs,used))
    checkUses "compose two map specializations" [("a",a),("b",b)] (cStep source) ["a","b"]
    checkUses "different unwind code invalidates a contract" [("b",a)] mapB []
    let other = if model == Digits then Reference else Digits
    check "model-specific contracts"
      (Rec.boundsWith other [("a",a)] mapA == ((,[]) <$> Rec.bounds other mapA)) ""
  let unary = Pair suc Id >>> Repeat (go suc)
      mismatched = Pair (Pair Zero (Snd >>> Fst)) (Snd >>> Snd) >>> Repeat (go suc)
  direct <- either fail pure (Rec.inferContract Digits unary)
  check "different fuel and payload arguments prevent reuse"
    (Rec.boundsWith Digits [("test",direct)] mismatched == ((,[]) <$> Rec.bounds Digits mismatched)) ""
  let bump = Pair one Snd >>> addT
      counter update =
        Pair (Snd >>> Snd) (Pair (Snd >>> Fst) Zero)
        >>> Repeat (go (Pair (Fst >>> Snd) update)) >>> Snd
  -- Both paths preserve a numeral. A nonzero head in the second
  -- alternative below destroys that fact on the next iteration.
  testBound Digits (counter (cond Fst bump (Snd >>> suc)))
  forM_ [counter (cond Fst bump (Pair one Snd)),
         traversal (Pair one Id >>> addT)] $ \term ->
    case Rec.bounds Digits term of
      Left _ -> pure ()
      Right bs -> fail ("assumed an arbitrary spine was numeric " ++ show bs)
  section "amortized spine transfers"
  backwards <- compileFile "examples/surface/ReverseProject.surface" >>= either fail pure
  let src = Snd >>> Snd
      dst = Snd >>> Fst
      entry = Pair (Pair Zero src) (Pair src dst)
      counted = Pair Fst Id
      push = Pair (Fst >>> Fst) Snd
      move = go (Pair (Fst >>> Snd) push)
      guarded = cond Fst (stop Snd) move
      proof start body = Pot.transfer (compile False start) (compile False body)
  check "transfer depends on both the entry and the body"
    (proof entry guarded == Just (Pot.Guarded Pot.OnLeft Pot.Whole)
     && proof counted move == Just (Pot.Counted Pot.OnLeft)) ""
  forM_ [(entry,move), (Pair Snd Id,move),
         (Pair (Pair Zero dst) (Pair src dst),guarded),
         (entry,cond Fst (stop (Pair Snd Snd)) move),
         (counted,go (Pair Fst push)),
         (counted,go (Pair (Fst >>> Snd) (Pair Zero push)))] $ \(start,step) ->
    check "reject an invalid potential proof" (proof start step == Nothing) (show (start,step))
  -- The destination may be nonempty at entry. Its first element can
  -- contain a longer spine than the entire returned list.
  let drain = Repeat (go suc)
      moved = entry >>> Repeat guarded
      movedBack = Pair src dst >>> counted >>> Repeat move >>> Snd
  forM_ [Reference,Digits] $ \model -> do
    testBound model (cStep backwards)
    forM_ [moved,movedBack] $ \result -> do
      testBound model (result >>> Pair Id Zero >>> drain)
      testBound model (result >>> Pair Fst Zero >>> drain)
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
    let p = R.predictor model schema Id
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
        out = preparePredictor (R.predictor model schema t) x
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
      oneShot = compile True (stop move)
      groupInput = boundaryOf (listV (replicate 128 (N 1))) (N 1)
  check "one-shot skips group setup"
    (D.inferGroup True oneShot == Nothing && D.inferGroup False oneShot /= Nothing) ""
  forM_ allPrims $ \op -> do
    let newHead = Pair Fst one >>> primTerm op
        insert = compile True (go (Pair (Pair newHead Fst) Snd))
    check ("fresh head blocks grouping: " ++ primName op)
      (D.inferGroup True insert == Nothing) ""
  forM_ [("shared",Fst),("distinct",Pair one one)] $ \(name,item) -> do
    let t = workload item move
        live = costSpace (snd (measureFresh Digits t groupInput))
        h = initial groupInput
        p = R.predictor Digits R.WithAllocation t
    loaded <- either fail pure (R.parsePredictor (R.printPredictor p))
    report <- either fail pure (R.decodeReport R.WithAllocation (preparePredictor loaded groupInput))
    let space = R.lookupBound "space" report
    check (name ++ " covers fresh peak") (maybe False (>= h + live) space) (show report)
    when (name == "shared") $
      check "monus preserves the element union"
        (live == 389 && space <= Just (h + 392)) (show report)
  section "cost model and report schemas (14.1)"
  let price t s a = either error id (R.decodeReport R.WithAllocation
                        (pairV (natV t) (pairV (natV s) (natV a))))
      better = R.improves (price 10 20 30)
  check "strict improvement" (better (price 9 20 30) && better (price 10 19 30)
                               && better (price 10 20 29)) ""
  check "preserve every published field" (not (any better
    [price 10 20 30,price 9 21 30,price 9 19 31,price 11 19 29])) ""
  let fails = either (const True) (const False)
      rows = [[price 10 10 5,price 9 12 6],
              [price 8 11 5,price 7 10 6],
              [price 9 10 5,price 9 12 6]]
      pickPlan caps rs = Select.selected <$> Select.decide caps rs
  check "preserve each boundary even when maxima improve"
    (pickPlan [] rows == Right (Just 2)) ""
  check "choose fastest under explicit ceilings"
    (pickPlan [(R.Space,11)] rows == Right (Just 1)) ""
  check "no combining different implementations"
    (pickPlan [(R.Space,10)] rows == Right Nothing) ""
  check "keep source on tie" (pickPlan [] [head rows,head rows] == Right (Just 0)) ""
  check "missing field is not zero" (case R.decodeReport R.Standard (natV 1) of
    Right r -> fails (Select.decide [(R.Allocation,1)] [[r]])
    _ -> False) ""
  check "incompatible profiles" (fails (Select.decide [] [head rows,[]])) ""
  forM_ ["","input 1","state 0","state 0\nunknown 2","state 0\ninput 1 trailing"] $ \src ->
    check "invalid caller domain" (fails (Select.parseDomain src)) src
  domain <- either fail pure (Select.parseDomain "state 0\nstate []\ninput 0\ninput 1")
  let closed = Select.certify Digits R.Standard [] domain
  check "duplicate states collapse" (fmap fst (closed [Zero]) == Right 2) ""
  check "different output rejected" (fails (closed [Zero,Pair Zero Id])) ""
  check "different successor rejected" (fails (closed [Zero,Pair Id Zero])) ""
  forM_ [Reference,Digits] $ \model -> forM_ [R.Standard, R.WithAllocation] $ \schema -> do
    let p = R.predictor model schema (Pair Id Id)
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
    (measureAllocation Reference (Snd >>> Snd >>> Zero) (natV 9) == 7) ""
  section "cost program wrapper (B.4)"
  let step = Snd >>> Pair (Pair Fst Snd >>> addT) Fst   -- (s + i, s)
      cp = costTerm Reference step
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
      predicted = evalWith True (simplify (costTerm Reference duplicate)) boundary
      actualFresh = costSpace (snd (measureFresh Reference duplicate boundary))
  check "duplication fresh peak" (actualFresh == 130) (show actualFresh)
  check "duplication preserves sharing"
    (asNat (sndV predicted) == Just (costSpace (snd (measure Reference Id boundary)) + actualFresh)) (showVal predicted)
  putStrLn ("   cost program for sum: " ++ show (termSize (costTerm Reference sumT))
            ++ " term nodes; sum itself: " ++ show (termSize sumT))
  putStrLn ("   as a DAG: " ++ show (dagSize (costTerm Reference sumT)) ++ " distinct subterms; simplified: "
            ++ show (termSize (simplify (costTerm Reference sumT))) ++ " nodes")
  check "cost program text round trip" (parseTerm (printTerm "cost" cp) == Right (canon cp)) ""

  section "main proof demand, intervals and exact retry"
  let compileStep expr = do
        m <- parseTyped "Branch.surface" ("step ((a,b), (s,i)) = (s, " ++ expr ++ ")")
        (loaded,_) <- fromSources (M.singleton "Branch" m) "Branch"
        compileLoaded loaded
      verifyErasure name expr predicate =
        case (compileStep ("assert (" ++ predicate ++ ") (" ++ expr ++ ")"), compileStep expr) of
          (Right c, Right plain) -> check name (cStep c == cStep plain) "proof changed core step"
          (Left msg, _) -> check name False msg
          (_, Left msg) -> check name False msg
      flags arms = "[" ++ intercalate ","
        ["if (a + " ++ show j ++ ") * b > 2 then " ++ arms | j <- [1..32 :: Int]] ++ "]"
  -- Nonliteral arms need slicing. Inspecting every flag needs intervals.
  verifyErasure "spine-only proof" (flags "rawNat a else rawNat b") "\\xs -> spine (listRaw xs) == 32"
  verifyErasure "element intervals" (flags "1 else 0") "all (\\h -> h < 2)"
  verifyErasure "guard correlation" "if a > 0 then 1 else 0"
    "\\v -> if a > 0 then v == 1 else v == 0"
  forM_ ["assert (\\v -> False) 1 else 0", "1 else assert (\\v -> False) 0"] $ \arms ->
    case compileStep ("assert (\\xs -> length xs == 1) [if a > 0 then " ++ arms ++ "]") of
      Left msg -> check "nested obligation" ("must satisfy its annotation" `isInfixOf` msg) msg
      Right _ -> check "nested obligation" False "dropped a failing check in a list head"

  section "surface programs (test/cases, examples)"
  -- capitalized files are modules that the cases import
  cases <- sort . filter (\f -> ".surface" `isSuffixOf` f && take 1 f >= "a")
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
        when (file == "ok_weighted_paths.surface" || file == "ok_dup.surface") $
          check (file ++ ": structural fuel")
            (any ("exponential" `isInfixOf`) (cWarnings c) == (file == "ok_dup.surface"))
            (show (cWarnings c))
        -- Both variants must actually select the two-phase lowering.
        when ("ok_two_phase" `isPrefixOf` file) $ do
          let ascent = case cStep c of
                Pair _ result -> case reverse (chain result) of
                  Snd : Iter (Pair (Comp Fst Snd) _) : Pair Fst Id : _ -> True
                  _ -> False
                _ -> False
          check (file ++ ": counted ascent") ascent "missing frame-driven Iter"
        let digitsBound = preparePredictor (R.predictor Digits R.Standard (cStep c))
            loop _ [] = pure ()
            loop s ((inp, want) : more) = case parseVal inp of
              Left e -> check file False e
              Right i -> do
                let x = pairV (pairV (natV (nodeCount s)) (natV (nodeCount i))) (pairV s i)
                    r0 = eval (cStep c) x
                    (r1, Cost rt rs) = measure Reference (cStep c) x
                    (r2, Cost dt ds) = measure Digits (cStep c) x
                    bound = evalWith True (R.predictionTerm (cPredictor c)) x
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
  examples <- sort . filter (".surface" `isSuffixOf`) <$> listDirectory "examples"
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

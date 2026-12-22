module Main (main) where

import Control.Exception (evaluate)
import System.Timeout (timeout)
import Control.Monad (forM_, replicateM, unless, when)
import Control.Monad.State.Strict (liftIO)
import Data.Either (isLeft)
import Data.Bits (finiteBitSize)
import qualified Data.ByteString.Char8 as Bytes
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (intercalate, isInfixOf, isPrefixOf, isSuffixOf, sort)
import qualified Data.List.NonEmpty as NE
import qualified Data.Map as M
import System.Directory (listDirectory)
import Data.IORef
import Numeric.Natural (Natural)
import Numeric (showHex)
import System.Exit (exitFailure)

import qualified Core.Build as B
import Core.Cost
import Core.Content
import Core.SHA256 (sha256)
import Literal (plain)
import ParserDescent (parserChecks)
import ShapeChecks (shapeChecks)
import Core.CostProgram
import qualified Core.Dag as Dag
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
import Surface.Descent (Descent(Descent), analyzeDescent)
import Surface.Elab (elaborate)
import qualified Surface.EGraph as EG
import qualified Surface.Traversal as Traversal
import Surface.Interp
import qualified Surface.IR as IR
import qualified Surface.Lower as Lower
import Surface.Parser (parseModule, parseTyped)
import Surface.Prelude (kernelSource)
import qualified Surface.ProofCache as Proof
import Surface.Prove (prove)
import Surface.Resolve (fvDef)
import Surface.Syntax (modDefs, noPos)
import Surface.Termination (Group(..), Kind(..), groupCalls, runtimeGroups)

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

-- Tree reference for small bodies well below the split limit. Recompute
-- every occurrence and stop on structural equality.
treeMask :: Code -> D.Mask
treeMask body = D.Fork D.Leaf (grow direct)
  where
    step m = pull body (D.Fork D.Leaf m)
    direct = step D.Leaf
    grow m
      | next == m || size next > 2 * size direct = m
      | otherwise = grow next
      where next = merge m (step m)
    size D.Leaf = 0 :: Int
    size (D.Fork a b) = 1 + size a + size b
    merge D.Leaf m = m
    merge m D.Leaf = m
    merge (D.Fork a b) (D.Fork c d) = D.Fork (merge a c) (merge b d)
    pull KZero _ = D.Leaf
    pull KFst m = D.Fork m D.Leaf
    pull KSnd m = D.Fork D.Leaf m
    pull (KSeq cs) m = foldr pull m cs
    pull (KPrim p) m = pull (compile False (primTerm p)) m
    pull (KRepeat h) m = D.Fork D.Leaf (merge m (pull h (D.Fork D.Leaf m)))
    pull (KPair a b) m = case m of
      D.Leaf -> merge (pull a D.Leaf) (pull b D.Leaf)
      D.Fork l r -> merge (pull a l) (pull b r)

analysisChecks :: (String -> Bool -> String -> IO ()) -> IO ()
analysisChecks check = do
  -- A left-associated prefix sends the same path through the general
  -- graph traversal. Compare all short paths including explicit Ids.
  forM_ [0..5] $ \n -> forM_ (replicateM n [Id,Zero,Fst,Snd]) $ \steps -> do
    let path = foldr Comp Id steps
        general = Comp (Comp Id path) Id
    check "path weights agree with the graph"
      (G.analyze path == G.analyze general &&
       G.successorBound 7 3 path == G.successorBound 7 3 general) (show steps)
    forM_ [False,True] $ \intr -> do
      let plan = compilePlan intr path
      check "path preserves instruction order and packing"
        (planCode plan == compile intr path && plan == compilePlan intr general) (show steps)
  -- The primitive table is seeded before importing the term. Importing
  -- it afterwards into an existing graph must give the same instructions.
  let children op = pure (fmap fst op)
  forM_ allPrims $ \p -> forM_ [False,True] $ \intr -> do
    let t = Pair (primTerm p) (Fst >>> primTerm p >>> Snd)
    fresh <- foldTermPlans intr children t
    existing <- foldPlans intr children (Dag.canonical t)
    check "primitive matching agrees in fresh and existing graphs"
      (fresh == existing && planCode (compilePlan intr t) == compile intr t) (show (p,intr))
  -- One composite per context, including failures. Leaves can be
  -- evaluated directly and still contribute at every occurrence.
  visits <- newIORef (0 :: Int)
  let plan = compilePlan True (Pair Fst Fst)
      visit go op flag = case op of
        Both a b -> do
          liftIO (modifyIORef' visits (+1))
          x <- go a flag
          y <- go b flag
          pure ((+) <$> x <*> y)
        First -> pure (if flag then Just (1 :: Int) else Nothing)
        _ -> fail "unexpected plan"
      run = memoPlan visit (\go -> mapM (go plan) [False,True,True,False])
  results <- run
  _ <- run
  count <- readIORef visits
  check "plan caches distinguish inputs, cache failures and expire per run"
    (results == [Nothing,Just 2,Just 2,Nothing] && count == 4) (show (count,results))

demandChecks :: (String -> Bool -> String -> IO ()) -> IO ()
demandChecks check = do
  let small = [KZero, KFst, KSnd, KSeq [], KRepeat KSnd] ++ map KPrim allPrims
  forM_ small $ \a -> forM_ small $ \b -> do
    let body = KSeq [KPair a a, KPair b (KRepeat a)]
    check "shared demand agrees with tree traversal"
      (D.codeMask body == treeMask body) (show body)
  -- Both uses of identity receive two splits, on opposite sides.
  let select k = KSeq [k,k,k,KZero]
      ident = KSeq []
      asymmetric = KSeq [KPair ident ident, KPair (select KFst) (select KSnd)]
      split = D.Fork D.Leaf D.Leaf
  check "demand keys distinguish equally sized shapes"
    (D.codeMask asymmetric == D.Fork D.Leaf (D.Fork split split)) ""
  let sharedBody = KPair KZero (iterate (\c -> KPair c c) KSnd !! 70)
      sharedLoop = Repeat (stop (iterate (\t -> Pair t t) Snd !! 70))
  shared <- timeout 5000000 $ evaluate $
    D.codeMask sharedBody == D.Fork D.Leaf split &&
    dagSize (R.predictionTerm (R.predictor Digits R.Standard sharedLoop)) == 1409
  check "shared loop demand and prediction avoid expanding 2^70 occurrences"
    (shared == Just True) ""
  let fstMask n = D.codeMask (KSeq (replicate n KFst))
      lastComplete = iterate (\m -> D.Fork m D.Leaf) split !! 4095
  check "retain last complete refinement at the split limit"
    (fstMask 4095 == D.Fork D.Leaf lastComplete && fstMask 4096 == split) ""

recurrenceChecks :: (String -> Bool -> String -> IO ()) -> IO ()
recurrenceChecks check = do
  let estimate = Rec.extractionEstimate Digits []
      prices time cells = Right [(R.Time,time),(R.Space,cells),(R.Allocation,cells)]
  -- The projection restores the same logical value each time, but the
  -- inherited descriptor grows by one on every pass.
  check "recurrence distinguishes inherited magnitudes"
    (estimate (comps (replicate 4 (suc >>> Snd))) ==
      prices (Rec.Formula 20 8 0 0) (Rec.Formula 16 8 0 0)) ""
  -- With the same descriptor, Snd can be free of allocation on one
  -- side of the pair and require a numeral split on the other.
  let shaped = Pair (Pair one Zero) Zero >>> Pair (Fst >>> Snd) (Snd >>> Snd)
  check "recurrence distinguishes logical shapes"
    (estimate shaped == prices (Rec.Formula 12 3 0 0) (Rec.Formula 5 3 0 0)) ""
  let shared = iterate (\t -> Pair t t) Snd !! 70
      leaves = 2 ^ (70 :: Int)
      -- Each leaf and its parent pay a wide charge. Higher pairs cost
      -- one tick each. The extra width at depth 70 is five digits.
      wide = leaves + leaves `div` 2
      total = Rec.Formula (leaves `div` 2 - 1 + 5*wide) wide 0 0
      usage = R.Usage (2*leaves-1) (leaves-1) (leaves-1)
  fast <- timeout 5000000 $ evaluate $
    estimate shared == prices total total &&
    fmap (\price -> price 10 5) (Rec.upperUsage Digits shared) == Just usage
  check "shared recurrence charges every occurrence under both pricing rules"
    (fast == Just True) ""
  -- Match across different ID tables, then count both uses of the same
  -- call. Both its argument and the contract suffix have deep sharing.
  let caller arg = Pair (Pair Zero arg) arg >>> Repeat (go Id) >>> shared
      call = caller shared
  contract <- either fail pure (Rec.inferContract Digits (caller Id))
  matched <- timeout 5000000 $ evaluate $
    case Rec.boundsWith Digits [("deep",contract)] (Pair call call) of
      Right (_,names) -> names == ["deep","deep"]
      Left _ -> False
  check "structural contract matching retains repeated uses" (matched == Just True) ""

bindingChecks :: (String -> Bool -> String -> IO ()) -> IO ()
bindingChecks check = do
  let binding label expr expected = do
        let compile = B.compileE [("input",Id)]
            actual = B.optE expr
        check label (compile actual == compile expected) (show actual)
      input = B.V "input"
      x = B.V "x"
      y = B.V "y"
      copy e = e B.:& e
      value = B.Ap Snd input
  binding "dead uses disappear before counting"
    (B.Let "x" value (B.Let "unused" x x)) value
  binding "duplicating an alias retains the original binding"
    (B.Let "x" value (B.Let "y" x (copy y))) (B.Let "x" value (copy x))
  binding "a projection of a variable can be duplicated"
    (B.Let "y" (B.Let "x" input (B.Fs x)) (copy y)) (copy (B.Fs input))
  binding "a second projection needs sharing"
    (B.Let "y" (B.Let "x" (B.Fs input) (B.Sn x)) (copy y))
    (B.Let "y" (B.Sn (B.Fs input)) (copy y))
  binding "loop fuel runs once"
    (B.Let "x" value (B.Loop x B.Z ("s",B.Z))) (B.Loop value B.Z ("s",B.Z))
  -- Doubling a use count per loop used to wrap to zero and drop x.
  let wrap k body = B.Loop B.oneE B.Z ("s" ++ show k,B.Z B.:& body)
      loops = B.Let "x" B.oneE (foldr wrap x [1..finiteBitSize (0 :: Int)])
  binding "keep work outside nested loops" loops loops
  check "a deeply captured value stays bound"
    (eval (B.compileE [] (B.optE loops)) zeroV == N 1) ""
  -- ReportMain has about 40,000 enclosing bindings. Force the entire
  -- result without charging subsequent point-free compilation.
  let chain 0 v = v
      chain n v = let name = "p" ++ show n
                  in B.Let name (B.Ap Snd v) (chain (n-1) (B.V name))
      intact 0 (B.V "input") = True
      intact n (B.Ap Snd rest) = intact (n-1) rest
      intact _ _ = False
      depth = 40000 :: Int
  fast <- timeout 5000000 (evaluate (intact depth (B.optE (chain depth input))))
  check "eliminate a long chain of single-use bindings" (fast == Just True) (show fast)
  -- Without rewriting the expression, reach the outer binding across
  -- thousands of intervening lets. Only the final read needs a path.
  let nested = B.Let "x" input
        (foldr (\i -> B.Let (show i) B.Z) x [1..depth])
      expected = foldr (\_ body -> Comp (Pair Zero Id) body)
                   (iterate (Comp Snd) Fst !! depth) [1..depth]
  captured <- timeout 5000000 (evaluate
    (B.compileE [("input",Id)] nested == Comp (Pair Id Id) expected))
  check "compile a deep environment projection" (captured == Just True) (show captured)

-- Check every Boolean function of the parameter and an independent
-- flag, with the recursive call on either edge. The edge is safe iff
-- neither row for an empty parameter can take it.
descentChecks :: (String -> Bool -> String -> IO ()) -> IO ()
descentChecks check = do
  let bit b = IR.ANat (if b then 1 else 0)
      result b = IR.Block [] (bit b)
      row x a b = IR.Block [IR.SLet x (IR.RIf (IR.AVar "flag") (result a) (result b))] (IR.AVar x)
      recur = IR.Block
        [ IR.SLet "ys" (IR.RSnd (IR.AVar "xs"))
        , IR.SLet "n" (IR.RCall 0 [IR.AVar "ys",IR.AVar "flag"] [Nothing,Nothing] Nothing)
        , IR.SLet "next" (IR.RPair (bit False) (IR.AVar "n")) ] (IR.AVar "next")
      start = IR.Block [IR.SLet "out" (IR.RCall 0 [IR.AVar "i",IR.AVar "s"] [Nothing,Nothing] Nothing)]
                (IR.AVar "out")
      bits = [False,True]
  forM_ [(a,b,c,d,k) | a <- bits, b <- bits, c <- bits, d <- bits, k <- bits] $ \table@(a,b,c,d,k) -> do
    let (t,f) = if k then (recur,result False) else (result False,recur)
        body = IR.Block
          [ IR.SLet "g" (IR.RIf (IR.AVar "xs") (row "full" a b) (row "empty" c d))
          , IR.SLet "r" (IR.RIf (IR.AVar "g") t f) ] (IR.AVar "r")
        inst = IR.Inst 0 "count" noPos ["xs","flag"] body Nothing False False False
        raw = IR.Program (IM.singleton 0 inst) start ("ns","ni","s","i") noPos
        -- Move the same guard into a separate instance. Its parameter
        -- is a constructed pair with both actuals in reverse order.
        guardBody = IR.Block
          [ IR.SLet "flag" (IR.RFst (IR.AVar "arg"))
          , IR.SLet "xs" (IR.RSnd (IR.AVar "arg"))
          , IR.SLet "g" (IR.RIf (IR.AVar "xs") (row "full" a b) (row "empty" c d)) ] (IR.AVar "g")
        helper = IR.Inst 1 "guard" noPos ["arg"] guardBody Nothing False False False
        caller = inst { IR.instBody = IR.Block
          [ IR.SLet "arg" (IR.RPair (IR.AVar "flag") (IR.AVar "xs"))
          , IR.SLet "g" (IR.RCall 1 [IR.AVar "arg"] [Nothing] Nothing)
          , IR.SLet "r" (IR.RIf (IR.AVar "g") t f) ] (IR.AVar "r") }
        remote = raw { IR.progInsts = IM.fromList [(0,caller),(1,helper)] }
        safe = c /= k && d /= k
    forM_ [("local",raw),("summarized",remote)] $ \(label,p) -> do
      let Descent prog _ failed = analyzeDescent IS.empty p
      check (label ++ " guard truth table") (IS.null failed == safe) (show table)
      when (safe && IS.null failed) $ forM_ bits $ \flag -> do
        let input = pairV zeroV (pairV (if flag then N 1 else zeroV) (N 3))
            expected = if (if flag then a else b) == k then N 3 else zeroV
        check (label ++ " guard preserves the flag") (interp prog input == Right expected) (show (table,flag))

  -- A helper returning a constant could hide a non-decreasing call.
  -- Its own recursion must have a bound before we can use that constant.
  let call x i = IR.SLet x (IR.RCall i [IR.AVar "xs",IR.AVar "flag"] [Nothing,Nothing] Nothing)
      instanceOf i ss r = IR.Inst i "test" noPos ["xs","flag"] (IR.Block ss r) Nothing False False False
      loop = IR.Block [call "again" 0] (IR.AVar "again")
      caller = instanceOf 0 [call "g" 1, IR.SLet "r" (IR.RIf (IR.AVar "g") loop (result False))] (IR.AVar "r")
      failures helper =
        let p = IR.Program (IM.fromList [(0,caller),(1,helper)]) start ("ns","ni","s","i") noPos
            Descent _ _ failed = analyzeDescent IS.empty p
        in IS.toList failed
  check "bounded helper rules out an impossible branch" (null (failures (instanceOf 1 [] (bit False)))) ""
  forM_ [0,1] $ \target -> do
    let helper = instanceOf 1 [call "ignored" target] (bit False)
    check "no circular or unbounded summaries" (failures helper == [0,1]) (show target)
  let proof = IR.Block [call "ignored" 0] (bit True)
      proofHelper = instanceOf 1 [IR.SAssume proof] (bit False)
      measured = (instanceOf 1 [] (bit False)) { IR.instMeasure = Just proof }
  check "proof calls participate in summary cycles" (failures proofHelper == [0,1]) ""
  check "measure calls participate in summary cycles" (failures measured == [0]) ""

  -- Each level tests both children with the next helper. Expansion
  -- would require over a billion paths. The root fact must survive.
  let level i =
        let child x arg = IR.SLet x (IR.RCall (i+1) [IR.AVar arg,IR.AVar "flag"] [Nothing,Nothing] Nothing)
            right = IR.Block [IR.SLet "r" (IR.RSnd (IR.AVar "xs")), child "b" "r"] (IR.AVar "b")
        in instanceOf i [IR.SLet "l" (IR.RFst (IR.AVar "xs")), child "a" "l",
                         IR.SLet "test" (IR.RIf (IR.AVar "a") right (result False))] (IR.AVar "test")
      root = instanceOf 0 [call "g" 1, IR.SLet "r" (IR.RIf (IR.AVar "g") recur (result False))] (IR.AVar "r")
      chain = IM.fromList ([(0,root),(31,instanceOf 31 [] (IR.AVar "xs"))] ++ [(i,level i) | i <- [1..30]])
      Descent _ _ failed = analyzeDescent IS.empty (IR.Program chain start ("ns","ni","s","i") noPos)
  check "large summaries preserve root evidence" (IS.null failed) (show failed)

  -- A chain of opaque choices produces one more alternative per step.
  -- The last alternative must survive even when it exceeds the budget.
  let alternatives n lastField =
        let ref i = "view" ++ show (i :: Int)
            use x = IR.Block [] (IR.AVar x)
            branch i = IR.SLet (ref i) (IR.RIf (IR.AVar "opaque") (use "good") (use (ref (i-1))))
            full = IR.Block
              ([ IR.SLet "ys" (IR.RSnd (IR.AVar "xs"))
               , IR.SLet "opaque" (IR.RPrim PEq (IR.AVar "flag") (bit True))
               , IR.SLet "good" (IR.RPair (bit True) (IR.AVar "ys"))
               , IR.SLet (ref 0) (IR.RPair (bit True) (IR.AVar lastField)) ] ++
               map branch [1..n-1] ++
               [ IR.SLet "arg" (IR.RSnd (IR.AVar (ref (n-1))))
               , IR.SLet "r" (IR.RCall 0 [IR.AVar "arg",IR.AVar "flag"] [Nothing,Nothing] Nothing) ])
              (IR.AVar "r")
            body = IR.Block [IR.SLet "v" (IR.RIf (IR.AVar "xs") full (result False))] (IR.AVar "v")
            inst = IR.Inst 0 "views" noPos ["xs","flag"] body Nothing False False False
            raw = IR.Program (IM.singleton 0 inst) start ("ns","ni","s","i") noPos
            Descent _ _ failed = analyzeDescent IS.empty raw
        in IS.null failed
  check "all 32 alternatives agree on a child" (alternatives 32 "ys") ""
  check "overflow cannot hide a parent" (not (alternatives 33 "xs")) ""

stageChecks :: (String -> Bool -> String -> IO ()) -> IO ()
stageChecks check = do
  -- A proof host is meaningful to the verifier only. Its symbolic input
  -- would be left unbound if it were erased and lowered as a step.
  let entry body = IR.Program IM.empty body ("ns","ni","s","i") noPos
      host = entry (IR.Block [IR.SUniversal "x"] (IR.AVar "x"))
      rejected reason prog = case Lower.verifyProgram prog of
        Left err -> check reason (reason `isInfixOf` err) err
        Right _ -> check reason False "unexpected executable verification"
  either fail pure (Proof.checkPromise Proof.verify "synthetic" host)
  rejected "cannot execute an interface proof" host
  let failing = IR.SFail (IR.Oblig noPos "must check before erasure")
  rejected "must check before erasure" (entry (IR.Block [failing] (IR.ANat 0)))

  -- Re-enter the public pipeline with the obligations intact. These cases
  -- use measured linear, measured exponential and structural size bounds.
  forM_ ["ok_split", "ok_fib", "ok_tree"] $ \name -> do
    c <- compileFile ("test/cases/" ++ name ++ ".surface") >>= either fail pure
    verified <- either fail pure (Lower.verifyProgram (cIR c))
    let erased = Lower.eraseVerified verified
    check (name ++ " erasure") (IR.ppProgram (Lower.erasedIR erased) == IR.ppProgram (cErased c)) ""
    result <- either fail pure (Lower.planFuel erased >>= Lower.lower)
    check (name ++ " lowering") (Lower.loweredStep result == cStep c) ""
    check (name ++ " fuel evidence")
      (any ("exponential" `isInfixOf`) (Lower.loweredWarnings result) == (name == "ok_fib"))
      (show (Lower.loweredWarnings result))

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
  section "shared Core and predictor serialization"
  analysisChecks check
  let twice t = Pair t t
      deep = iterate twice Zero !! 70
      tree = iterate twice (Snd >>> Snd) !! 12
      treeCost = R.predictor Reference R.Standard (Pair (Snd >>> Snd) tree)
      treeReport = R.predictionTerm treeCost
  restored <- either fail pure (parseTerm (printTerm "step" deep))
  check "shared children count twice even beyond machine integers"
    (termSize restored == 2 ^ (71 :: Int) - 1 && dagSize restored == 71 &&
     termId restored == termId deep) ""
  -- Both passes would have to visit more than 2^70 occurrences if they
  -- recursed down both edges before consulting the node table.
  let input = Snd >>> Snd
      bigStep = Pair input (iterate twice input !! 70)
      bigCost = R.predictor Digits R.Standard bigStep
      repeatedUse = Pair (Iter Fst) Id >>> iterate twice Fst !! 70
  fast <- timeout 5000000 $ evaluate $
    dagSize (R.predictionTerm bigCost) == 1167 &&
    termSize (R.predictionTerm bigCost) == 8144901591329420582327304 &&
    termId (simplify repeatedUse) == termId repeatedUse
  check "translate shared steps and reject overflowing projection counts" (fast == Just True) ""
  let redundant = Comp (Comp Id (Comp Fst Id)) (Comp Snd Id)
      printed = renderTerm "step" redundant
  check "raw size and canonical size are separate"
    (termSize redundant == 9 && renderedSize printed == 3 && renderedDistinct printed == 3 &&
     renderedText printed == printTerm "step" (Fst >>> Snd)) ""
  let prefix = Comp (Comp Snd Fst) Snd
      ids = iterate (\t -> Comp t t) Id !! 70
  check "normalize a shared prefix in both contexts"
    (canonShared (Pair (Comp prefix ids) (Comp prefix Zero)) ==
      Pair (Snd >>> Fst >>> Snd) (Snd >>> Fst >>> Snd >>> Zero)) ""
  check "normalize a left-associated chain" (dagSize (foldl' Comp Id (replicate 3000 Fst)) == 3000) ""
  -- The original printer expanded this predictor to more than 3 GiB.
  check "Tree12 predictor retains its tree size and exact serialization"
    (termSize treeReport == 28263432 && dagSize treeReport == 877 &&
     sha (R.printPredictor treeCost) ==
       "9cd1ff68abfdbebcdf9b449b76408129580a115e3a627da629d0d672196bde75") ""
  section "Core binding elimination"
  bindingChecks check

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
  -- Demand opposite fields of the same node in one analysis. Compare
  -- with two independent analyses, each with a fresh cache.
  let pairGrowth (G.Growth a g) (G.Growth b h) = G.Growth (G.together a b) (1+g+h)
      selectBoth = Pair (Fst >>> Fst) (Snd >>> Snd)
  forM_ [1..250] $ \seed -> do
    let t = fst (genTerm 3 (Gen seed))
        separate = pairGrowth <$> G.analyze (t >>> Fst) <*> G.analyze (t >>> Snd)
    check "shared growth distinguishes output weights"
      (G.analyze (Pair t t >>> selectBoth) == separate) (show t)
  check "discarded control factors need no growth certificate"
    (G.analyze (Repeat (go duplicate) >>> Zero) == G.analyze Zero &&
     G.analyze (cond Id (Iter duplicate) Id >>> Zero) == G.analyze Zero) ""
  -- Every use of the same projection has a different output mask.
  longPath <- timeout 5000000 $ evaluate $
    summary (comps (replicate 16000 Snd)) == Just (1,0)
  check "long projection chains avoid repeated mask scans" (longPath == Just True) ""

  section "inductive stream contracts"
  let state = Snd >>> Fst
      input = Snd >>> Snd
      window = Pair input (Pair state input)
      choose = cond input (Pair state Zero) window
      sized = Pair (Pair (Fst >>> Snd) input) state
      history = Pair (Pair input state) Zero
      trees 0 = [zeroV]
      trees n = [pairV l r | k <- [0..n-1], l <- trees k, r <- trees (n-1-k)]
      small n = concatMap trees [0..n :: Int]
  check "successor counts logical occurrences, sizes and enclosing pairs"
    (G.successorBound 7 3 sized == Just 7 && G.successorBound 7 3 Id == Just 11
     && G.successorBound 7 3 history == Just 11 && G.successorBound 7 3 choose == Just 7
     && G.successorBound 7 3 (Pair state (Iter duplicate)) == Just 7
     && G.successorBound 7 3 (Pair (Iter duplicate) state) == Nothing) ""
  let copies = iterate twice state !! 70
      choices = iterate (\t -> cond Id t t) (cond Id state input) !! 70
      count = 2 ^ (70 :: Int)
  fastGrowth <- timeout 5000000 $ evaluate $
    summary copies == Just (count,count-1) &&
    G.successorBound 7 3 (Pair copies Zero) == Just (8*count-1) &&
    G.analyze choices == G.analyze (cond Id state input) &&
    G.successorBound 7 3 (Pair choices Zero) == Just 7
  check "deep shared pairs add both uses and branches take the maximum"
    (fastGrowth == Just True) ""
  forM_ [Reference,Digits] $ \model -> do
    let certify = Select.certifyStream model R.WithAllocation 7 3 []
    check "reject an unclosed stream" (case certify history of Left _ -> True; _ -> False) ""
    forM_ [window,choose,sized,Pair state (Pair state state),Pair Zero Id] $ \term -> do
      (next,limits) <- either fail pure (certify term)
      let predict = Select.forecast model R.WithAllocation term
      check "inductive closure" (next <= 7) (show term)
      forM_ (small 4 ++ [N 7,pairV (N 3) (N 3)]) $ \s -> forM_ (small 3) $ \i -> do
        let x = Select.boundary s i
        actual <- either fail pure (predict x)
        check "stream bounds cover smaller trees and all three costs"
          (nodeCount (fstV (eval term x)) <= next &&
           all (\(f,v) -> maybe False (<= v) (R.lookupBound (R.fieldName f) actual)) limits)
          (show (model,term,x,actual,limits))

  section "syntax error locations"
  let checkError expected result = case result of
        Left msg -> check expected (msg == expected) msg
        Right _ -> check expected False "unexpected success"
  forM_ [ ("-- ignored |\n\nt = id | zero", "3:8: unexpected character '|'")
        , ("t = <id,\n  )", "2:3: unexpected ')'")
        , ("t = <id\n  snd>", "2:3: expected ',', found snd")
        , ("t = iter(\n  id", "2:5: expected ')', found end of file")
        , ("t = id;\n", "2:1: unexpected end of file")
        , ("t = id\n  >", "2:3: unexpected '>'")
        , ("t = id;\n  missing\n", "2:3: undefined name missing")
        , ("-- empty\n", "2:1: no definitions")
        ] $ \(src,msg) -> checkError ("bad.core:" ++ msg) (parseTermAt "bad.core" src)
  checkError "core:2:8: unexpected character '|'"
    (R.parsePredictor "-- newlang-cost 1 reference standard\ncost = |")
  forM_ [ ("x = 1\n  {- open\n", "2:3: unterminated comment")
        , ("export ()\n\nexport ()", "3:1: duplicate export list")
        , ("\nf :: Nat", "2:1: f: contract without a definition")
        , ("\nf x = implementation\n  g y = y", "2:1: f: implementation construction needs a signature followed by one definition")
        , ("x = 1\ny = then", "2:5: expected an expression, found 'then'")
        , ("x = -- comment", "1:15: expected an expression, found end of block")
        , ("x = \"a\\\nb\" then", "2:4: expected end of item, found 'then'")
        ] $ \(src,msg) -> checkError ("bad.surface:" ++ msg) (parseTyped "bad.surface" src)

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
            nested = Pair (Comp Id t) (Comp t Id)
            reassociated = Comp (Comp nested Fst) (Comp Id Snd)
            result = simplify reassociated
        check (name ++ ": canonical simplifier passes")
          (result == canon result && result == simplify (Pair t t >>> Fst >>> Snd))
          (show (reassociated,result))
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
  section "compiled predictor helpers"
  -- Cost files are ordinary Core. A helper may receive an arbitrary
  -- tree, including one that was never a valid storage description.
  let arbitrary = spineCases ++ [fst (genVal 6 (Gen seed)) | seed <- [1..200]]
      changed (Pair f _) = Pair f Zero
      changed t = comps (init (chain t)) >>> Zero
  let helpers = [make,firstD,splitD,pairReport,sequenceReport,sndReport,initialWidth] ++ repeatBlocks
  check "saved predictors use the same accounting patterns"
    (all (\t -> compile True t == compile True (simplify t)) helpers) ""
  check "loop accounting blocks remain recognizable"
    (length repeatBlocks == 5 && all (\t -> case compile True t of
       KSeq (KPair{}:_) -> True
       _ -> False) repeatBlocks) ""
  forM_ helpers $ \helper ->
    forM_ [helper,changed helper,Snd >>> helper >>> Fst,Repeat (stop helper)] $ \t -> do
      p <- loadDigits t
      let prepared = preparePredictor p
          ordinary = evalWith True t
      forM_ arbitrary $ \x ->
        check "complete helper match preserves Core semantics"
          (prepared x == ordinary x) (show (t,x))
  let branch = cond Fst (Pair Snd Fst) Id
      -- The first arm here reads the tag rather than the saved argument.
      malformed = Pair Fst (Pair one Id) >>> Repeat (stop (Pair Zero Fst)) >>> Repeat (stop Snd)
  forM_ [branch,branch >>> Snd,cond Snd Id (Fst >>> Snd),malformed] $ \t -> do
    p <- loadDigits t
    let prepared = preparePredictor p
        ordinary = evalWith True t
    forM_ arbitrary $ \x ->
      check "conditional recognition preserves the selected arm and suffix"
        (prepared x == ordinary x) (show (t,x))
  let huge = 2^(128::Int)
      boundaryOf a b = pairV (pairV (N (nodeCount a)) (N (nodeCount b))) (pairV a b)
      largeInputs = [boundaryOf (N huge) (N 3), boundaryOf (N 2) (N huge),
                     boundaryOf (pairV (N 1) (N huge)) (N 3)]
  widthProgram <- loadDigits initialWidth
  let width = preparePredictor widthProgram
  forM_ ([N n | d <- [0..128::Int], n <- [2^d-1,2^d,2^d+1]] ++
         [pairV (N 7) (N huge),mixed,longPrefix]) $ \x -> do
    let d = digits (spineLen x)
    check "width preserves the original tree and exact threshold"
      (width x == pairV x (pairV (N d) (N (2^d)))) (show x)
  forM_ allPrims $ \prim -> forM_ [R.Standard,R.WithAllocation] $ \s -> do
    let t = Snd >>> primTerm prim
        p = R.predictor Digits s t
    loaded <- either fail pure (R.parsePredictor (R.printPredictor p))
    let prepared = preparePredictor loaded
        direct = Select.forecast Digits s t
    forM_ largeInputs $ \x -> do
      let (_,Cost tw sw) = measure Digits t x
          expected = case s of
            R.Standard -> Nothing
            R.WithAllocation -> Just (measureAllocation Digits t x)
          correct = case R.decodeReport s (prepared x) of
            Left _ -> False
            Right r -> direct x == Right r && R.lookupBound "time" r == Just tw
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
  let checkUsage model term = case Rec.upperUsage model term of
        Nothing -> \_ _ _ -> fail ("missing admission bound: " ++ show (model,term))
        Just price -> \x report limit -> do
          let sizes = fstV x
              R.Usage t s a = price (spineLen (fstV sizes)) (spineLen (sndV sizes))
          check "admission bounds cover space and allocation"
            (maybe False (<= inheritedSpace x + s) (R.lookupBound "space" report)
             && maybe False (<= a) (R.lookupBound "allocation" report))
            (show (model,term,x,report,s,a))
          check "report <= admission bound <= universal time"
            (maybe False (<= t) (R.lookupBound "time" report) && t <= limit)
            (show (model,term,x,report,t,limit))
      relay = Pair (Snd >>> Fst) (Snd >>> Snd)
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
          admission = checkUsage model term
      forM_ (largeInputs ++ [boundaryOf zeroV (N huge)] ++ samples) $ \x -> do
        actual <- either fail pure (predict x)
        forM_ bounds $ \(field,formula) -> do
          let reserve = if field == R.Space then initial x else 0
              limit = reserve + Symbolic.atWidth (digits (nodeCount x)) formula
          when (field == R.Time) (admission x actual limit)
          check "symbolic bound covers published report"
            (maybe False (<= limit) (R.lookupBound (R.fieldName field) actual))
            (show (model,term,x,field,formula,limit,actual))
  section "recurrence bounds for input-sized loops"
  recurrenceChecks check
  (source,rewrites,_) <- compilePlans 7 "examples/surface/Projections.surface" >>= either fail pure
  let plans = cStep source : map (cStep . fst) rewrites
      traversal f = Pair (Snd >>> Snd) (Snd >>> Fst) >>> Repeat (go f)
      cases = [boundaryOf mixed v | v <- spineCases ++ [N 80,foldr pairV zeroV (replicate 70 mixed)]]
              ++ [boundaryOf (N 256) longPrefix, boundaryOf zeroV zeroV,
                  boundaryOf zeroV (pairV (N 128) zeroV)]
      testBound model term = either fail (covers model term) (Rec.bounds model term)
      covers model term bs = do
        let predict = Select.forecast model R.WithAllocation term
            admission = checkUsage model term
        forM_ cases $ \x -> do
          report <- either fail pure (predict x)
          forM_ bs $ \(field,formula) -> do
            let reserve = if field == R.Space then initial x else 0
                limit = reserve + Rec.atSize (nodeCount x) formula
            when (field == R.Time) (admission x report limit)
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
  Just price <- pure (Rec.timeBound Digits (cStep count))
  check "state width matters but state size does not count as input trips"
    (price 0 64 <= 10000 && price huge 1 < price 0 64 && price huge 1 > price 0 1) ""
  -- The exact annotation is a numeral even for a nonnumeric input. This
  -- addition needs that fact and cannot use the generic recurrence.
  let bumpSize = Pair one (Fst >>> Snd) >>> addT
      estimate = Select.forecast Digits R.Standard bumpSize
  Just priceSize <- pure (Rec.timeBound Digits bumpSize)
  forM_ (largeInputs ++ cases) $ \x -> do
    report <- either fail pure (estimate x)
    let t = priceSize (nodeCount (fstV (sndV x))) (nodeCount (sndV (sndV x)))
    check "size annotation charges" (maybe False (<= t) (R.lookupBound "time" report))
      (show (x,report,t))
  section "admission bounds on arbitrary boundaries"
  forM_ [1..100] $ \seed -> do
    let (term,g) = genTerm 4 (Gen seed)
        (s,g') = genVal 4 g
        (i,_) = genVal 4 g'
    forM_ [Reference,Digits] $ \model -> forM_ (Rec.upperUsage model term) $ \bound -> do
      let predict = Select.forecast model R.WithAllocation term
          lower = Rec.lowerUsage model term
      forM_ [(s,i),(i,s),(zeroV,i),(s,zeroV)] $ \(a,b) -> do
        let x = boundaryOf a b
            reserve = inheritedSpace x
            lo = lower x
            hi = bound (nodeCount a) (nodeCount b)
        report <- either fail pure (predict x)
        let covers name offset field = maybe False
              (\n -> offset + field lo <= n && n <= offset + field hi) (R.lookupBound name report)
        check "admission covers full prediction"
          (covers "time" 0 R.timeUnits && covers "space" reserve R.extraSpace
           && covers "allocation" 0 R.allocationUnits)
          (show (model,term,a,b,lo,hi,report))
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
  section "mandatory traversal work"
  let stack = Pair (Pair Zero src) (Pair src Zero)
      descend f = stack >>> Repeat (cond Fst (stop (Pair Snd Zero)) (go (Pair (Fst >>> Snd) f)))
      pushZero = Pair Zero Snd
      down = descend pushZero
      up = counted >>> Repeat (go (Pair (Fst >>> Snd) bump))
      carried arg step done =
        Pair (Pair Zero src) (Pair (Pair Zero arg) Zero) >>>
        Repeat (cond (Fst >>> Snd) (stop done)
          (go (Pair (Pair (Fst >>> Fst) step) pushZero)))
      advance = Fst >>> Snd >>> Snd
      finish = Pair Snd Zero
      withEnv = carried src advance finish
      literal = Pair Zero (Pair Zero (Pair Id (Pair one Zero))) >>> down
      lowerCases = map N [0,1,2,3,4,7,8,15,16,31,32,63,64] ++
                   [mixed,longPrefix,pairV oneV (N 32),listV [N 128],listV (replicate 40 oneV)]
      oneV = N 1
  forM_ [Reference,Digits] $ \model ->
    forM_ ([down,down >>> up,withEnv >>> up,literal,cStep count,cStep dual,descend (Pair one Snd)] ++ plans) $ \term -> do
      Just lower <- pure (Rec.timeLowerBound model term)
      let predict = Select.forecast model R.WithAllocation term
          minimumUsage = Rec.lowerUsage model term
      forM_ (zip lowerCases (reverse lowerCases)) $ \(a,b) -> do
        let x = boundaryOf a b
            Cost work fresh = snd (measureFresh model term x)
            allocated = measureAllocation model term x
            R.Usage t s k = minimumUsage x
        report <- either fail pure (predict x)
        check "mandatory storage <= measured <= report"
          (t == lower x && s <= fresh && k <= allocated
           && maybe False (>= inheritedSpace x + fresh) (R.lookupBound "space" report)
           && maybe False (>= allocated) (R.lookupBound "allocation" report))
          (show (model,term,a,b,s,k,fresh,allocated,report))
        check "mandatory work <= measured <= report"
          (lower x <= work && maybe False (>= work) (R.lookupBound "time" report))
          (show (model,term,a,b,lower x,work,report))
  Just lengthFloor <- pure (Rec.timeLowerBound Digits (cStep count))
  check "closed sum on compressed fuel"
    (lengthFloor (boundaryOf zeroV (N huge)) > 128*huge) ""
  -- A push can preserve length without preserving numeral compression.
  -- These variants break the transfer proof itself.
  forM_ [descend Snd,stack >>> Repeat (stop Id),carried dst advance finish,
         carried src (advance >>> Snd) finish,carried src advance (Pair Snd Snd)] $ \term ->
    case Rec.timeLowerBound Digits term of
      Nothing -> pure ()
      Just _ -> fail ("unexpected traversal proof: " ++ show term)
  Just firstOnly <- pure (Rec.timeLowerBound Digits (down >>> counted))
  Just earlyStop <- pure (Rec.timeLowerBound Digits (down >>> counted >>> Repeat (stop Id)))
  check "no unwinding charge without continued transfer"
    (all (\x -> firstOnly x == earlyStop x) cases) ""
  (trade,alternatives,_) <- compilePlans 7 "examples/surface/Tradeoffs.surface" >>= either fail pure
  let candidates = cStep trade : map (cStep . fst) alternatives
  check "both independent maps have rewrite alternatives" (length candidates == 4) ""
  forM_ [Reference,Digits] $ \model -> forM_ candidates $ \term -> do
    Just lower <- pure (Rec.timeLowerBound model term)
    let usage = Rec.lowerUsage model term
        records = [N 0,N 2,N 8,listV [N 1,N 2],mixed,pairV (pairV oneV oneV) (N 3)]
    forM_ [R.Standard,R.WithAllocation] $ \schema -> do
      let direct = Select.forecast model schema term
          published = Select.forecastWith (R.predictor model schema term)
          ordinary = evalWith True (R.reportTerm model schema term)
      forM_ records $ \i -> do
        let x = boundaryOf oneV i
        expected <- either fail pure (R.decodeReport schema (ordinary x))
        check "direct and published forecasts match ordinary Core on every field"
          (direct x == Right expected && published x == Right expected)
          (show (model,schema,i,expected,direct x,published x))
    forM_ records $ \i -> do
      let x = boundaryOf oneV i
          Cost actual fresh = snd (measureFresh model term x)
          R.Usage t s k = usage x
      check "literal and input maps charge only mandatory instructions"
        (lower x == t && t <= actual && s <= fresh && k <= measureAllocation model term x)
        (show (model,i,usage x,actual,fresh))
  forM_ samples $ \x ->
    check "core reserve equals unshared peak"
      (portable (pairV (N (nodeCount x)) x) == N (initial x) && inheritedSpace x == initial x) (show x)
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
  section "finite loop demand (B.6)"
  demandChecks check
  let wideBody = go (comps (replicate 16 (Iter Fst)))
      wideLoop = Repeat wideBody
      x = boundaryOf (N 2) (N 3)
  check "excessive direct demand keeps fuel and state caps"
    (D.codeMask (compile True wideBody) == D.Fork D.Leaf D.Leaf) ""
  forM_ [Reference,Digits] $ \model -> do
    let Cost work fresh = snd (measureFresh model wideLoop x)
        forecast = preparePredictor (R.predictor model R.WithAllocation wideLoop)
    result <- either fail pure (R.decodeReport R.WithAllocation (forecast x))
    check "aggregate caps cover multiple loop trips"
      (R.lookupBound "time" result >= Just work &&
       R.lookupBound "space" result >= Just (initial x + fresh) &&
       R.lookupBound "allocation" result >= Just (measureAllocation model wideLoop x))
      (show (model,result))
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
  let padded n = KPair KZero (KSeq (replicate n (KSeq []) ++ [compile True move]))
  check "reference skips group proof for a large one-shot body"
    (D.inferGroup False (padded 1) == D.inferGroup False oneShot &&
     D.inferGroup False (padded 4096) == Nothing) ""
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
  section "time bounds preserve the selected plan"
  let timedWinner (Select.Certified i _) = Just i
      timedWinner (Select.OverLimit _) = Nothing
      timedWinner (Select.Excluded _) = Nothing
      timedWinner (Select.Compared ids d) = (ids !!) <$> Select.selected d
      samples = [(0,Nothing,price 10 10 10),(10,Just 10,price 10 9 11),
                 (9,Just 11,price 10 10 9),(5,Just 8,price 7 12 8),
                 (7,Nothing,price 7 7 7),(11,Just 18,price 13 5 4)]
  forM_ [Nothing,Just 6,Just 7,Just 10,Just 20] $ \limit ->
    forM_ [Nothing,Just 6,Just 10] $ \budget ->
      forM_ (sequence (replicate 3 samples)) $ \choices -> do
        let full = pickPlan [(R.Time,t) | Just t <- [limit]] [[r] | (_,_,r) <- choices]
            pruned = Select.decideTime limit budget [(lo,hi,Right r) | (lo,hi,r) <- choices]
        check "time pruning preserves ties, eligibility and plan indices"
          ((timedWinner <$> pruned) == full) (show (limit,budget,choices,full,pruned))
  let unused = Left "discarded predictor was demanded"
      values t s a = [(R.Time,t),(R.Space,s),(R.Allocation,a)]
      limits = [(R.Space,7),(R.Allocation,8)]
      alternatives =
        [(values 2 5 4,values 6 9 7,price 4 8 6),
         (values 5 6 8,values 7 7 8,price 7 7 8),
         ([(R.Time,7)],[],price 7 6 9),
         (values 7 6 4,[(R.Time,8)],price 7 7 7),
         ([],values 7 6 8,price 7 6 8)]
  forM_ [limits, (R.Time,6):limits, [(R.Space,6)], [(R.Allocation,7)]] $ \caps ->
    forM_ (sequence (replicate 3 alternatives)) $ \choices -> do
      let full = pickPlan caps [[r] | (_,_,r) <- choices]
          pruned = Select.decideBounded caps Nothing [(lo,hi,Right r) | (lo,hi,r) <- choices]
      check "pruning under storage limits preserves the winner"
        ((timedWinner <$> pruned) == full) (show (caps,choices,full,pruned))
  check "each plan violates a different ceiling"
    (Select.decideBounded limits Nothing [(values 2 8 5,[],unused),(values 6 7 9,[],unused)]
      == Right (Select.Excluded [(R.Space,8),(R.Allocation,9)])) ""
  check "one complete proof fits both ceilings inclusively"
    (Select.decideBounded limits Nothing [(values 2 8 5,[],unused),([],values 6 7 8,unused)]
      == Right (Select.Certified 1 6)) ""
  check "separated time ranges need no prediction"
    (Select.decideTime (Just 20) Nothing [(11,Nothing,unused),(4,Just 10,unused)]
      == Right (Select.Certified 1 10)) ""
  check "predict the promising plan before pruning the source"
    (case Select.decideTime (Just 20) Nothing [(11,Nothing,unused),(0,Just 15,Right (price 10 3 1))] of
       Right (Select.Compared [1] d) -> Select.selected d == Just 0
       _ -> False) ""
  check "without upper bounds try the smallest lower bound first"
    (case Select.decideTime (Just 20) Nothing [(11,Nothing,unused),(5,Nothing,Right (price 10 3 1))] of
       Right (Select.Compared [1] d) -> Select.selected d == Just 0
       _ -> False) ""
  check "an ineligible faster report cannot eliminate a valid rewrite"
    (fmap timedWinner (Select.decideTime Nothing Nothing
      [(0,Nothing,Right (price 10 3 2)),(0,Nothing,Right (price 1 4 1)),(7,Nothing,Right (price 7 2 2))])
       == Right (Just 2)) ""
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

  section "typed compilation stages"
  stageChecks check
  section "Boolean shape summaries"
  shapeChecks check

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
  verifyErasure "spine-only proof" (flags "natTree a else natTree b") "\\xs -> spine (PackFix xs) == 32"
  verifyErasure "element intervals" (flags "1 else 0") "all (\\h -> h < 2)"
  -- The first conjunct needs intervals and the second needs an inferred
  -- length. Retrying just the unsliced program loses the first proof.
  verifyErasure "intervals and an inferred length" (flags "1 else 0")
    "\\xs -> all (\\h -> h < 2) xs && length (map (\\_ -> i) (forest s)) == spine s"
  verifyErasure "guard correlation" "if a > 0 then 1 else 0"
    "\\v -> if a > 0 then v == 1 else v == 0"
  forM_ ["assert (\\v -> False) 1 else 0", "1 else assert (\\v -> False) 0"] $ \arms ->
    case compileStep ("assert (\\xs -> length xs == 1) [if a > 0 then " ++ arms ++ "]") of
      Left msg -> check "nested obligation" ("must satisfy its annotation" `isInfixOf` msg) msg
      Right _ -> check "nested obligation" False "dropped a failing check in a list head"

  -- Even an unused assumption can contain checks, directly or through a
  -- helper that depends on caller facts.
  let bad = IR.SOblig (IR.Oblig noPos "nested check") (IR.Block [] (IR.ANat 0))
      helper = IR.Inst 0 "helper" noPos ["x"] (IR.Block [bad] (IR.ANat 1)) Nothing False False False
      call = IR.SLet "y" (IR.RCall 0 [IR.AVar "i"] [Nothing] Nothing)
      entry stmt = IR.Block [IR.SAssume (IR.Block [stmt] (IR.ANat 1))] (IR.ANat 0)
      -- The direct pass can exhaust its budget before seeing a failure.
      prefix = replicate 4096 (IR.SAssume (IR.Block [] (IR.ANat 1)))
      late = IR.Program IM.empty (IR.Block (prefix ++ [bad]) (IR.ANat 0)) ("ns","ni","s","i") noPos
  check "retry after exhausting the direct proof budget"
    ("nested check" `isInfixOf` show (fst (prove late))) "lost the final obligation"
  forM_ [(IM.empty,bad),(IM.singleton 0 helper,call)] $ \(insts,stmt) -> do
    let (errors,_) = prove (IR.Program insts (entry stmt) ("ns","ni","s","i") noPos)
    check "checks inside an assumption" ("nested check" `isInfixOf` show errors) (show errors)
    let wrapper = IR.Inst 1 "wrapper" noPos ["i"] (entry stmt) Nothing False False True
        host = IR.Program (IM.insert 1 wrapper insts) (IR.Block [] (IR.ANat 0)) ("ns","ni","s","i") noPos
        (nested,_) = prove host
    check "checks inside an instance assumption" ("nested check" `isInfixOf` show nested) (show nested)

  -- Each assumption holds on both arms. Exploring all combinations
  -- would exceed the case budget, but there is no verification goal.
  let params = ["p" ++ show j | j <- [1..20 :: Int]]
      premise x = IR.SAssume (IR.Block [IR.SLet ("v" ++ x) (IR.RIf (IR.AVar x)
        (IR.Block [] (IR.AVar x)) (IR.Block [] (IR.ANat 1)))] (IR.AVar ("v" ++ x)))
      body = IR.Block (map premise params) (IR.ANat 1)
      idle = IR.Inst 0 "idle" noPos params body Nothing False False True
      (errors,_) = prove (IR.Program (IM.singleton 0 idle) (IR.Block [] (IR.ANat 0)) ("ns","ni","s","i") noPos)
  check "assumptions alone need no instance proof" (null errors) (show errors)

  section "recursive instance proof demand and retry"
  let compileInstance src = do
        m <- parseTyped "Recursive.surface" (unlines src)
        (loaded,_) <- fromSources (M.singleton "Recursive" m) "Recursive"
        compileLoaded loaded
      checkResult c i result = do
        let x = pairV (pairV zeroV (N (nodeCount i))) (pairV zeroV i)
            expected = pairV zeroV (N result)
        check "recursive proof preserved execution"
          (interp (cIR c) x == Right expected && evalWith True (cStep c) x == expected) (show i)
      -- Four independent matches on the last constructor used to exhaust
      -- the proof budget. Only the first contributes to the assertion.
      counter first = compileInstance
        [ "data Flag = A | B | C | D | E | Hit", "value Hit = 1", "value _ = 0"
        , "count (a:b:c:d:xs) = " ++ first ++ " + value b + value c + value d + count xs"
        , "count _ = 0"
        , "step (_, (s,i)) = (s,count (map (\\x -> if isPair x then Hit else A) (forest i)))" ]
  plainCount <- either fail pure (counter "value a")
  checkedCount <- either fail pure (counter "assert (\\n -> n <= 1) (value a)")
  check "local assertion preserves Core" (cStep plainCount == cStep checkedCount) ""
  checkResult checkedCount (listV (map N [1,0,1,1,1])) 3

  -- Both children decrease using just the guard. Their sum also fits
  -- when the length of map establishes k = length xs.
  let splitFuel offset = compileInstance
        [ "step ((a,_),(s,i)) ="
        , "  let f n xs decreasing n"
        , "      f n xs = let k = " ++ offset ++ "length (map (\\_ -> 1) xs)"
        , "               in if k < n && length xs > 0 then f k xs + f (n - length xs) xs else 0"
        , "  in (s,f a (forest i))" ]
  forM_ [("",False),("1 + ",True)] $ \(offset,overlap) -> do
    c <- either fail pure (splitFuel offset)
    check "retry a missing linear sum bound"
      (any (isInfixOf "exponential") (cWarnings c) == overlap) (show (offset,cWarnings c))

  section "lexical scope of list projections"
  forM_ [("fst","firstOrLeaf (forest i)",N 3),
         ("snd","PackFix (tailOrEmpty (forest i))",listV [N 4])] $ \(name,expr,want) -> do
    let local f = "step (_, (s,i)) = let " ++ f ++ " = trimTree s in (" ++ f ++ " i," ++ expr ++ ")"
        parameter x = "step (_, (" ++ x ++ ",i)) = (" ++ x ++ "," ++ expr ++ ")"
        input = listV [N 3,N 4]
        x = pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)
    forM_ [local,parameter] $ \program -> do
      original <- either fail pure (compileInstance [program name])
      renamed <- either fail pure (compileInstance [program "keep"])
      check "renaming preserves projection Core" (cStep original == cStep renamed) (program name)
      check "project the input list" (evalWith True (cStep original) x == pairV zeroV want) (program name)

  section "structural descent through guarded projections"
  descentChecks check
  let walk body = compileInstance ["step (_, (s,i)) = (s,f (forest i))", "f xs = " ++ body]
      countBy arg = walk ("case xs of [] -> 0; rest -> 1 + f (tailOrEmpty " ++ arg ++ ")")
  original <- either fail pure (countBy "xs")
  alias <- either fail pure (countBy "rest")
  check "projecting the matched parameter reuses the same child" (cStep original == cStep alias) ""
  checkResult original (listV [N 4,N 0,N 1]) 3
  forM_ [ "if nonempty xs then 1 + f (tailOrEmpty xs) else 0"
        , "if null xs then 0 else 1 + f (tailOrEmpty xs)"
        , "let b = not (null xs) in if b then 1 + f (tailOrEmpty xs) else 0"
        , "if nonempty xs then 1 + f (tail xs) else 0"
        , "if null xs then 0 else 1 + f (tail xs)"
        , "case xs of [] -> 0; _ -> 1 + f (tail xs)"
        , "if nonempty xs then 1 + f (dropOne xs) else 0; dropOne (_:rest) = rest"
        ] $ \body -> do
    guarded <- either fail pure (walk body)
    check "guarded recursion agrees with list match" (cStep guarded == cStep original) body
    checkResult guarded zeroV 0
    checkResult guarded (listV [N 4,N 0,N 1]) 3
  nested <- either fail pure $ walk
    "case xs of [] -> 0; _ -> case tailOrEmpty xs of [] -> 0; _ -> 1 + f (tailOrEmpty (tailOrEmpty xs))"
  checkResult nested (N 7) 3
  guardedNested <- either fail pure $ walk
    "if nonempty xs then (if null (tailOrEmpty xs) then 0 else 1 + f (tailOrEmpty (tailOrEmpty xs))) else 0"
  check "nested tests preserve both paths" (cStep guardedNested == cStep nested) ""
  partialNested <- either fail pure $ walk
    "if nonempty xs then (if null (tail xs) then 0 else 1 + f (tail (tail xs))) else 0"
  check "each tail uses its own guard" (cStep partialNested == cStep nested) ""
  -- The first tail proves progress. The length test must still protect
  -- the second partial call, and must still stop on a singleton.
  forM_ [ "if length xs > 1 then 1 + f (tail (tail xs)) else 0"
        , "case length xs of 0 -> 0; 1 -> 0; _ -> 1 + f (tail (tail xs))"
        ] $ \body -> do
    c <- either fail pure (walk body)
    forM_ [0..7] $ \n -> checkResult c (N n) (n `div` 2)
  case walk "if nonempty xs then 1 + f (tail (tail xs)) else 0" of
    Left msg -> check "second tail still needs a proof" ("cannot prove" `isInfixOf` msg) msg
    Right _ -> check "second tail still needs a proof" False "accepted a singleton"
  -- Total tails can overshoot the end. An alias, a join or a search
  -- can establish just the first strict step.
  forM_ [ "let ys = tailOrEmpty xs in if nonempty xs then 1 + f (tailOrEmpty ys) else 0"
        , "let ys = tailOrEmpty xs in if (if nonempty ys then True else nonempty xs) then 1 + f (tailOrEmpty ys) else 0"
        , "if any isPair xs then 1 + f (tailOrEmpty (tailOrEmpty xs)) else 0"
        ] $ \body -> do
    c <- either fail pure (walk body)
    forM_ [0..7] $ \n -> checkResult c (listV (replicate n (N 1))) (fromIntegral ((n+1) `div` 2))
  -- A zero arm can share the other arm's strict child. It cannot
  -- make an unchanged argument strict.
  stop <- either fail pure $ walk
    "if nonempty xs then 1 + f (if isPair (firstOrLeaf xs) then tailOrEmpty xs else []) else 0"
  checkResult stop (listV [N 1,N 0,N 1]) 2
  left <- either fail pure $ walk "case xs of [] -> 0; _ -> 1 + f (forest (firstOrLeaf xs))"
  checkResult left (listV [listV [N 1],N 4]) 3
  partialLeft <- either fail pure $ walk "if nonempty xs then 1 + f (forest (head xs)) else 0"
  check "head preserves the first child" (cStep partialLeft == cStep left) ""
  -- The projection can precede its guard, or arrive through different
  -- variables on the two arms of a join. Check the path at the call.
  forM_ [ "let ys = tailOrEmpty xs in if nonempty xs then 1 + f ys else 0"
        , "let ys = tailOrEmpty xs in if null xs then 0 else 1 + f ys"
        , "let ys = tailOrEmpty xs in case xs of [] -> 0; _ -> 1 + f ys"
        , "if nonempty xs then (case xs of [] -> f xs; _:ys -> 1 + f ys) else 0"
        , "if nonempty xs then 1 + f (if nonempty (tailOrEmpty xs) then tailOrEmpty xs else tailOrEmpty xs) else 0"
        ] $ \body -> do
    early <- either fail pure (walk body)
    checkResult early zeroV 0
    checkResult early (listV [N 4,N 0,N 1]) 3
  -- A nonempty tail proves both the tail and its parent are pairs.
  earlyNested <- either fail pure $ walk
    "let ys = tailOrEmpty xs in let zs = tailOrEmpty ys in if nonempty ys then 1 + f zs else 0"
  checkResult earlyNested (N 1) 0
  checkResult earlyNested (N 7) 3
  earlyMutual <- either fail pure $ walk
    "let ys = tailOrEmpty xs in if nonempty xs then g ys else 0; g xs = let zs = tailOrEmpty xs in if null xs then 0 else 1 + f zs"
  checkResult earlyMutual (N 7) 3
  directTail <- either fail pure $ walk "case xs of [] -> 0; _:ys -> f ys"
  repeatedTail <- either fail pure $ walk
    "if nonempty xs then (case xs of [] -> f xs; _:ys -> f ys) else 0"
  check "a repeated match preserves tail calls" (cStep repeatedTail == cStep directTail) ""
  proofOnly <- either fail pure $ walk
    "let ys = tailOrEmpty xs in if nonempty xs then assert (\\_ -> if f ys == 0 then True else True) 1 else 0"
  checkResult proofOnly (N 3) 1
  -- The true edge implies a pair. Replacing the test by nonempty xs
  -- would incorrectly count lists of length two or more.
  singletonOnly <- either fail pure $ walk
    "let b = if nonempty xs then null (tailOrEmpty xs) else False in if b then 1 + f (tailOrEmpty xs) else 0"
  checkResult singletonOnly zeroV 0
  checkResult singletonOnly (N 1) 1
  checkResult singletonOnly (N 3) 0
  -- On the false edge both xs and its tail are pairs, even through a
  -- stored guard, negation and a projection made before the test.
  skipTwo <- either fail pure $ walk
    "let ys = tailOrEmpty xs in let b = if null xs then True else null ys in if not b then 1 + f (tailOrEmpty ys) else 0"
  checkResult skipTwo (N 1) 0
  checkResult skipTwo (N 7) 3
  -- Either true predecessor establishes a nonempty xs, but only one
  -- establishes a nonempty tail.
  merged <- either fail pure $ walk
    "let ys = tailOrEmpty xs in if (if nonempty ys then True else nonempty xs) then 1 + f ys else 0"
  checkResult merged (N 1) 1
  checkResult merged (N 3) 3
  -- A successful search proves the input nonempty. The converse fails
  -- on lists of leaves, including the suffix after the last pair.
  forM_ [ "if any isPair xs then 1 + f (tailOrEmpty xs) else 0"
        , "if nonempty (filter isPair xs) then 1 + f (tailOrEmpty xs) else 0"
        , "if has xs then 1 + f (tailOrEmpty xs) else 0; has [] = False; has (x:ys) = if isPair x then True else has ys"
        , "if g xs > 0 then 1 + f (tailOrEmpty xs) else 0; g xs = if any isPair xs then 1 + g (tailOrEmpty xs) else 0"
        ] $ \body -> do
    c <- either fail pure (walk body)
    checkResult c zeroV 0
    checkResult c (N 4) 0
    checkResult c (listV [N 0,N 1,N 0]) 2
  counter <- either fail pure $ walk "if all isPair xs then 0 else 1 + f (tailOrEmpty xs)"
  checkResult counter zeroV 0
  checkResult counter (listV [N 1,N 0,N 1]) 2
  skip <- either fail pure $ walk
    "if any isPair (tailOrEmpty xs) then 1 + f (tailOrEmpty (tailOrEmpty xs)) else 0"
  checkResult skip (listV [N 1]) 0
  checkResult skip (listV [N 0,N 1,N 0,N 1]) 2
  forM_ [ "if length xs > 0 then 1 + f (tailOrEmpty xs) else 0"
        , "if length xs == 0 then 0 else 1 + f (tailOrEmpty xs)"
        , "if length xs >= 1 then 1 + f (tail xs) else 0"
        , "if length xs < 1 then 0 else 1 + f (tailOrEmpty xs)"
        ] $ \body -> do
    c <- either fail pure (walk body)
    check "length guard normalizes to a list match" (cStep c == cStep original) body
    checkResult c zeroV 0
    checkResult c (N 4) 4
  -- A one-way implication proves descent without replacing the comparison.
  forM_ [ ("length xs > 1", [0,0,1,2])
        , ("length xs >= 2", [0,0,1,2])
        , ("length xs == 1", [0,1,0,0])
        , ("2 == length xs", [0,0,1,0])
        ] $ \(guard,expected) -> do
    c <- either fail pure $ walk ("if " ++ guard ++ " then 1 + f (tail xs) else 0")
    forM_ (zip [0..] expected) $ \(n,result) -> checkResult c (N n) result
  let keep body = compileInstance
        [ "step ((n,_),(_,i)) = ((),keep n (forest i))", "keep n xs = " ++ body ]
  forM_ [ "if n < length xs then keep n (tail xs) else xs"
        , "if length xs >= n + 1 then keep n (tail xs) else xs"
        , "if length xs < 1 + n then xs else keep n (tailOrEmpty xs)"
        , "if length xs > n then keep n (tailOrEmpty xs) else xs"
        , "if length xs <= n then xs else keep n (tail xs)"
        ] $ \body -> do
    c <- either fail pure (keep body)
    forM_ [[],[N 4,N 0,N 7]] $ \xs -> forM_ [0..4] $ \n -> do
      let i = listV xs
          input = pairV (pairV (N (fromIntegral n)) (N (nodeCount i))) (pairV (N (fromIntegral n)) i)
          expected = pairV zeroV (listV (drop (length xs - n) xs))
      check "variable length guard keeps the requested suffix"
        (interp (cIR c) input == Right expected && evalWith True (cStep c) input == expected)
        (show (body,n,xs))
  forM_ [ "if n < length xs then keep n xs else xs"
        , "if length xs >= n + 1 then keep n xs else xs"
        , "if length xs >= n + n then keep n (tailOrEmpty xs) else xs"
        , "if n <= length xs then keep n (tailOrEmpty xs) else xs"
        , "if length xs < n then keep n (tailOrEmpty xs) else xs"
        , "if n < length xs + 1 then keep n (tailOrEmpty xs) else xs"
        ] $ \body -> case keep body of
    Left msg -> check "reject nondecreasing variable guard" ("cannot bound the recursion" `isInfixOf` msg) msg
    Right _ -> check "reject nondecreasing variable guard" False body
  case walk "if length xs > 0 then assert (\\_ -> False) 1 + f (tailOrEmpty xs) else 0" of
    Left msg -> check "summarized guard keeps obligations" ("cannot prove" `isInfixOf` msg) msg
    Right _ -> check "summarized guard keeps obligations" False "discarded a failing assertion"
  -- A projection is total even on zero. No evidence from another
  -- branch, a finished match or a caller can justify that step.
  forM_ [ "f (tailOrEmpty xs)"
        , "f (tailOrEmpty (tailOrEmpty xs))"
        , "if null xs then f (tailOrEmpty (tailOrEmpty xs)) else 0"
        , "if nonempty xs then f (if isPair (firstOrLeaf xs) then xs else []) else 0"
        , "if any isPair xs then 0 else f (tailOrEmpty xs)"
        , "if all isPair xs then f (tailOrEmpty xs) else 0"
        , "if length xs == 0 then f (tailOrEmpty xs) else 0"
        , "if length xs >= 1 then f xs else 0"
        , "if length xs < 2 then f (tailOrEmpty xs) else 0"
        , "if length xs > 1 then 0 else f (tailOrEmpty xs)"
        , "if length xs /= 1 then f (tailOrEmpty xs) else 0"
        , "if null (filter isPair xs) then f (tailOrEmpty xs) else 0"
        , "if any isPair xs then f (filter isPair xs) else 0"
        , "let ys = tailOrEmpty xs in assert (\\_ -> if f ys == 0 then True else True) 1"
        , "let ys = tailOrEmpty xs in if nonempty xs then 0 else f ys"
        , "let ys = tailOrEmpty xs in if nonempty xs then f (if nonempty ys then ys else xs) else 0"
        , "let b = if nonempty xs then null (tailOrEmpty xs) else False in if b then 0 else f (tailOrEmpty xs)"
        , "if (if nonempty xs then True else null (tailOrEmpty xs)) then f (tailOrEmpty xs) else 0"
        , "if nonempty xs then 0 else f (tailOrEmpty xs)"
        , "if null xs then f (tailOrEmpty xs) else 0"
        , "if nonempty xs then f xs else 0"
        , "if nonempty xs then f (tail xs) else 0; tail ys = ys"
        , "if nonempty xs then f (tailOrEmpty xs) else 0; nonempty x = True"
        , "if nonempty xs then let g ys = g (tailOrEmpty xs) in g xs else 0"
        , "case xs of [] -> f (tailOrEmpty xs); _ -> 0"
        , "let n = case xs of [] -> 0; _ -> 1 in n + f (tailOrEmpty xs)"
        , "case xs of [] -> 0; _ -> let g ys = g (tailOrEmpty xs) in g xs"
        ] $ \body -> case walk body of
    Left msg -> check "reject unguarded descent" (isInfixOf "cannot bound the recursion" msg) msg
    Right _ -> check "reject unguarded descent" False body
  -- A nonempty list can still be a singleton. Reusing its cons must
  -- preserve deeper pattern checks and obligations in the helper.
  forM_ [ ("dropOne (_:_:ys) = ys", "no clause of")
        , ("dropOne (_:ys) = assert (\\_ -> False) ys", "must satisfy its annotation")
        ] $ \(helper,reason) ->
    case walk ("if nonempty xs then 1 + f (dropOne xs) else 0; " ++ helper) of
      Left msg -> check "guarded helper obligation" (isInfixOf reason msg) msg
      Right _ -> check "guarded helper obligation" False helper
  -- Recovering an origin must preserve checks on the projection and guard.
  case walk "let ys = assert (\\_ -> False) (tailOrEmpty xs) in if nonempty xs then f ys else 0" of
    Left msg -> check "projection assertion" (isInfixOf "must satisfy its annotation" msg) msg
    Right _ -> check "projection assertion" False "discarded a failing check"
  case compileInstance
    [ "step (_, (s,i)) = (s,f (forest i))"
    , "f :: List (Fix List) -> Nat"
    , "f xs = if assert (\\_ -> False) (nonempty xs) then 1 + f (tailOrEmpty xs) else 0" ] of
    Left msg -> check "guard assertion" (isInfixOf "must satisfy its annotation" msg) msg
    Right _ -> check "guard assertion" False "discarded a failing check"

  section "structural descent through returned suffixes"
  let stride body = compileInstance
        [ "step (_, (s,i)) = (s,f (spine s) (forest i))", "f n xs = " ++ body ]
      rejectSuffix label program = case program of
        Left msg -> check label ("cannot bound the recursion" `isInfixOf` msg) msg
        Right _ -> check label False "unexpected descent evidence"
      -- Compare the machine (including its inferred fuel) with the IR
      -- and a closed form, including zero and a stride past the end.
      strides body count = do
        c <- either fail pure (stride body)
        (groups,_) <- either fail pure (runtimeGroups IS.empty (cErased c))
        let kinds = [(spine,disjoint) | Group _ (KStruct _ spine disjoint) <- IM.elems groups]
        check "suffix uses spine fuel" (kinds == replicate 2 (True,True)) (show kinds)
        forM_ [0,1,2,7] $ \n -> forM_ [0,1,2,5,8] $ \len -> do
          let input = pairV (pairV (N n) (N len)) (pairV (N n) (N len))
              expected = pairV (N n) (N (count n len))
          check "suffix stride execution"
            (interp (cIR c) input == Right expected && evalWith True (cStep c) input == expected)
            (show (body,n,len))
  forM_ ["drop n (tailOrEmpty xs)", "drop n (drop 1 xs)", "tailOrEmpty (drop n xs)"] $ \arg ->
    strides ("if nonempty xs then 1 + f n (" ++ arg ++ ") else 0")
      (\n len -> (len+n) `div` (n+1))
  strides "let ys = drop n xs in if nonempty xs then (if n > 0 then 1 + f n ys else 0) else 0"
    (\n len -> if n == 0 then 0 else (len+n-1) `div` n)
  rejectSuffix "stride may be zero" (stride "if nonempty xs then 1 + f n (drop n xs) else 0")
  forM_ [ "if nonempty xs then f (drop 0 xs) else 0"
        , "f (drop 1 xs)"
        , "if nonempty xs then f (dropWhile isPair xs) else 0"
        , "if nonempty xs then f (drop 1 (firstOrLeaf xs : xs)) else 0"
        , "if nonempty xs then f (drop 1 xs) else 0; drop n ys = ys"
        , "if nonempty xs then f (filter isPair (tailOrEmpty xs)) else 0"
        ] $ \body -> rejectSuffix body (walk body)
  let skipping helper = walk ("if nonempty xs then 1 + f (skip (tailOrEmpty xs)) else 0; " ++ helper)
      mutual end = skipping ("skip [] = []; skip (x:ys) = hop ys; hop [] = []; " ++
        "hop (x:ys) = if isPair x then skip ys else " ++ end)
  forM_ [ walk "if nonempty xs then 1 + f (dropWhile isPair (tailOrEmpty xs)) else 0"
        , skipping "skip [] = []; skip (x:ys) = if isPair x then skip ys else x:ys"
        ] $ \program -> do
    c <- either fail pure program
    checkResult c (listV [N 0,N 1,N 2,N 0,N 1]) 2
    checkResult c (N 5) 5
  both <- either fail pure (mutual "x:ys")
  -- On leaves the outer walk consumes one cell and skip consumes
  -- another if present. An odd length requires one final iteration.
  checkResult both (N 6) 3
  checkResult both (N 7) 4
  rejectSuffix "invalid mutual hypothesis" (mutual "x:x:ys")
  rejectSuffix "rebuilt fields differ" $
    skipping "skip [] = []; skip (x:ys) = if isPair x then skip ys else firstOrLeaf ys:ys"
  rejectSuffix "rebuilding an unguarded zero creates a pair" $
    skipping "skip [] = []; skip (x:ys) = if isPair x then skip ys else firstOrLeaf ys:tailOrEmpty ys"
  prefix <- either fail pure $ walk "if isPair (firstOrLeaf xs) then 1 + f (dropWhile isPair xs) else 0"
  checkResult prefix (listV [N 1,N 2,N 0,N 1]) 1
  checkResult prefix (N 3) 0
  -- A suffix can be anywhere inside the child. Preserve left turns
  -- for tree fuel and reserve the entire child for overlap checks.
  separateSuffix <- either fail pure $ walk
    "if nonempty xs then f (drop 0 (forest (firstOrLeaf xs))) + f (drop 0 (tailOrEmpty xs)) else 1"
  checkResult separateSuffix (pairV (N 7) zeroV) 9
  check "separate suffixes are disjoint" (not (any (isInfixOf "exponential") (cWarnings separateSuffix))) ""
  overlapping <- either fail pure $ walk
    "if nonempty xs then f (drop 1 xs) + f (tailOrEmpty xs) else 1"
  checkResult overlapping (N 4) 16
  check "suffix can overlap a tail" (any (isInfixOf "exponential") (cWarnings overlapping)) ""

  section "recursive descent parsers"
  parserChecks check

  section "recursive callback specialization"
  let chooseWith clauses = compileInstance
        ("step (_, (s,i)) = (s,map (choose (forest i)) (forest s))" : clauses)
  byClauses <- either fail pure (chooseWith ["choose [] = trimTree emptyTree", "choose (x:_) = extendTree x"])
  byCase <- either fail pure (chooseWith ["choose xs = case xs of [] -> trimTree emptyTree; x:_ -> extendTree x"])
  byArgument <- either fail pure (chooseWith ["choose [] y = trimTree emptyTree y", "choose (x:_) y = extendTree x y"])
  check "all three callback choices specialize to the same Core"
    (cStep byClauses == cStep byCase && cStep byCase == cStep byArgument) ""

  -- Each fold passes its callback unchanged. Increasing depths across
  -- sibling calls must not count as growth along a recursive path.
  let flipped n = concat (replicate n "(flip ") ++ "trimTree" ++ replicate n ')'
      folds ns = compileStep ("[" ++ intercalate ","
        ["foldl " ++ flipped n ++ " s (forest i)" | n <- ns] ++ "]")
      depths = [0..16]
  deep <- either fail pure (folds depths)
  shallow <- either fail pure (folds (map (`mod` 2) depths))
  check "fixed fold callbacks cancel in pairs" (cStep deep == cStep shallow) ""
  -- The first recursive call adds one wrapper, then reuses that shape.
  stable <- either fail pure $ compileInstance
    [ "walk f g z [] = z"
    , "walk f g z (x:xs) = walk (flip g) g (f z x) xs"
    , "step (_, (s,i)) = let g = " ++ flipped 12 ++ " in (s,walk g g s (forest i))" ]
  checkResult stable (listV [N 1,N 2]) 2
  -- A small source can expand into a huge key without any recursion.
  let duplicate f = "(compose " ++ f ++ " " ++ f ++ ")"
      name k = "f" ++ show k
      bindings = ["      " ++ name (k+1) ++ " = " ++ duplicate (name k) | k <- [0..16 :: Int]]
  case compileInstance (["step (_, (s,i)) =", "  let f0 = id"] ++ bindings ++
                        ["  in (s,map f17 (forest i))"]) of
    Left msg -> check "bound callback expansion" ("callback too large" `isInfixOf` msg) msg
    Right _ -> check "bound callback expansion" False "unbounded work building a key"

  section "termination inference at demanded instances"
  let caller = ["call :: Nat -> Nat", "call n = bridge n", "bridge n = count n",
                "step ((_,n),_) = (0,call n)"]
      counting = ["count 0 = 0", "count n = 1 + count (n - 1)"]
      imported name body = do
        provider <- parseTyped "Grow.surface" (unlines body)
        client <- parseTyped (name ++ ".surface") (unlines ("import Grow" : caller))
        (loaded,_) <- fromSources (M.fromList [("Grow",provider),(name,client)]) name
        compileLoaded loaded
  forM_ ["Client","ZClient"] $ \name -> do
    c <- either fail pure (imported name counting)
    checkResult c (N 4) 4
    case imported name ["count 0 = 0", "count n = count n"] of
      Left msg -> check "reject non-decreasing provider"
        ("cannot bound the recursion of @Grow.count" `isInfixOf` msg) msg
      Right _ -> check "reject non-decreasing provider" False name
  forM_ [caller ++ counting,counting ++ caller] $ \src -> do
    c <- either fail pure (compileInstance src)
    checkResult c (N 4) 4
  -- The third source argument has a different runtime position in
  -- each specialization because the second callback captures i.
  projected <- either fail pure $ compileInstance
    [ "run f a 0 = f a"
    , "run f a b = run f b (a % b)"
    , "step (_, (s,i)) = let a = spine i in (s,run id a 6 + run (\\x -> x + spine i) a 6)" ]
  checkResult projected (N 21) 27
  checkResult projected (N 14) 18
  -- The fold needs unfolding in the very same program that needs
  -- a numeric measure for gcd. Neither retry alone suffices.
  mixed <- either fail pure $ compileInstance
    [ "gcd a 0 = a", "gcd a b = gcd b (a % b)"
    , "walk [] n = n + 1", "walk (y:ys) n = foldl (\\r _ -> walk ys r) n [()]"
    , "step (_, (s,i)) = (s,walk (forest i) 0 + gcd (spine i) 6)" ]
  checkResult mixed (N 21) 4
  -- A projection that works on the executable path still has to
  -- decrease at a recursive call used only in an assertion.
  case compileInstance
    [ "run a 0 = a"
    , "run a b = assert (\\_ -> const True (run a b)) (run b (a % b))"
    , "step (_, (s,i)) = (s,run (spine i) 6)" ] of
    Left msg -> check "proof-only calls constrain inferred ranks"
      ("cannot bound the recursion" `isInfixOf` msg) msg
    Right _ -> check "proof-only calls constrain inferred ranks" False "accepted nondecrease"

  section "arbitrary inputs in signature proofs"
  -- The recursive call to length keeps each match in the ordinary main
  -- proof. With no remaining checks the synthetic entry can skip them all.
  -- The postcondition on append supplies a fact but adds no new goal.
  let flags xs = ["data Flag = A | B | C | D | E | Hit",
                  "value Hit = length " ++ xs, "value _ = 0"]
  forM_ ["[()]","(append [()] [])"] $ \xs -> do
    signed <- either fail pure $ compileInstance $ flags xs ++
      [ "count :: Flag -> Flag -> Flag -> Flag -> Flag -> Flag -> Flag -> Nat"
      , "count a b c d e f g = value a + value b + value c + value d + value e + value f + value g"
      , "step (_, (s,_)) = (s,count Hit B C D E A Hit)" ]
    checkResult signed zeroV 2
  -- The actual caller is safe, but the signature must cover Hit Hit too.
  case compileInstance (flags "[()]" ++
    [ "count :: Flag -> Flag -> Nat"
    , "count a b = assert (\\n -> n < 2) (value a + value b)"
    , "step (_, (s,_)) = (s,count A Hit)" ]) of
      Left msg -> check "live signature inputs"
        ("checking @Recursive.count" `isInfixOf` msg && "must satisfy its annotation" `isInfixOf` msg) msg
      Right _ -> check "live signature inputs" False "checked only the actual call"

  -- The second pass must check unsafe even though outer discards its result.
  case compileInstance
    [ "step (_, (s,i)) ="
    , "  let unsafe [] = 0"
    , "      unsafe (x:xs) = assert (\\n -> n < 4) x + unsafe xs"
    , "      outer [] = 0"
    , "      outer (x:xs) = let v = unsafe x in outer xs"
    , "  in (s,outer [map (readNat 0) (forest i)])" ] of
    Left msg -> check "unused caller-dependent call" (isInfixOf "must satisfy its annotation" msg) msg
    Right _ -> check "unused caller-dependent call" False "dropped a required call"

  section "caller facts through nested recursive helpers"
  let rejectedFor reason label result = case result of
        Left msg -> check label (isInfixOf reason msg) msg
        Right _ -> check label False "accepted without proving the obligation"
      rejected = rejectedFor "must satisfy its annotation"
      nestedLists contract bound lists = compileInstance $
        [ "step (_, (s,i)) ="
        , "  let bounded [] = 0"
        , "      bounded (x:xs) = assert (\\n -> n < 4) x + bounded xs" ] ++
        [ "      outer xs requires True" | contract ] ++
        [ "      outer [] = 0"
        , "      outer (x:xs) = bounded x + outer xs"
        , "      ns = map (readNat 0) (forest i)"
        , "  in (s,if all (\\x -> x < " ++ bound ++ ") ns then outer " ++ lists ++ " else 0)" ]
  rejected "discarded assertion in step" $ compileInstance
    [ "step (_, (s,i)) = let dead = assert (\\n -> n < 4) (spine i) in (s,0)" ]
  rejected "discarded recursive call in step" $ compileInstance
    [ "step (_, (s,i)) ="
    , "  let bounded [] = 0"
    , "      bounded (x:xs) = assert (\\n -> n < 4) x + bounded xs"
    , "      dead = bounded (map spine (forest i))"
    , "  in (s,0)" ]
  guarded <- either fail pure (nestedLists False "4" "[ns,ns]")
  checkResult guarded (listV [N 1,N 3]) 8
  checkResult guarded (listV [N 1,N 4]) 0
  rejected "weaker guard" (nestedLists False "5" "[ns]")
  rejected "invalid later list" (nestedLists False "4" "[ns,[4]]")
  rejected "contract must hold independently" (nestedLists True "4" "[ns]")

  section "fixed environments and loop state"
  let loop guard body = compileInstance
        ["step ((a,b),(s,i)) = if " ++ guard ++ " then (s," ++ body ++ ") else (s,[])"]
      compareSizes = "map (\\_ -> assert (\\x -> x < b) a) (forest s)"
      mixed update = compileInstance
        [ "step ((a,b),(s,i)) = if a < b"
        , "  then (s,foldl (\\x _ -> " ++ update ++ " (assert (\\y -> y > 0 && a < b) x)) 1 (forest s))"
        , "  else (s,0)" ]
      checkLoop c s i result = do
        let x = pairV (pairV (N (nodeCount s)) (N (nodeCount i))) (pairV s i)
            expected = pairV s result
        check "loop agrees with checked IR"
          (interp (cIR c) x == Right expected && evalWith True (cStep c) x == expected) (show x)
  sizes <- either fail pure (loop "a < b" compareSizes)
  checkLoop sizes (N 2) (N 3) (listV [N 2,N 2])
  rejected "equality is possible" (loop "a <= b" compareSizes)
  child <- either fail pure (loop "isPair (firstOrLeaf (forest i))"
    "map (\\_ -> assert isPair (firstOrLeaf (forest i))) (forest s)")
  checkLoop child (N 2) (listV [N 1]) (listV [N 1,N 1])
  growing <- either fail pure (mixed "1 +")
  checkLoop growing (N 2) (N 3) (N 3)
  rejected "a later iteration sees zero" (mixed "0 *")
  -- The guard protects the first visit. A later visit has a new list
  -- whose head must be justified independently of the original test.
  let initial list = compileInstance
        [ "step (_, (s,i)) = let xs = forest i"
        , "  in if equalBy fewerChildren xs [] then (s,[])"
        , "     else (s,foldl (\\ys v -> let h = head ys in " ++ list ++ ") xs (forest s))" ]
  initialGuard <- either fail pure (initial "[h,v]")
  checkLoop initialGuard (N 2) (listV [N 3]) (listV [N 3,N 0])
  rejectedFor "expected NonEmpty" "entry guard cannot protect a reset" (initial "[]")
  -- The second caller cannot use the proof established under the first guard.
  rejected "capture facts must stay local" $ compileInstance
    [ "step ((a,b),(s,i)) ="
    , "  let f x y [] = []"
    , "      f x y (_:xs) = assert (\\z -> z < y) x : f x y xs"
    , "  in if a < b then (s,f a b (forest s)) else (s,f a b (forest i))" ]
  -- The same slots occupy different positions in the two functions.
  let mutualLoop update = compileInstance
        [ "step ((a,b),(s,i)) ="
        , "  let f x y [] = []"
        , "      f x y (_:xs) = assert (\\z -> z < y) x : g xs y x"
        , "      g [] y x = []"
        , "      g (_:xs) y x = f " ++ update ++ " xs"
        , "  in if a < b then (s,f a b (forest s)) else (s,[])" ]
  permuted <- either fail pure (mutualLoop "x y")
  checkLoop permuted (N 3) (N 4) (listV [N 3,N 3])
  rejected "mutual update changes the capture" (mutualLoop "y y")
  -- The self-call in g can repeat without returning to f.
  let innerCycle update = compileInstance
        [ "step ((a,b),(s,i)) ="
        , "  let f x y [] = []"
        , "      f x y (_:xs) = g x y xs"
        , "      g x y [] = []"
        , "      g x y (v:xs) = assert (\\z -> z < y) x : if isPair v then g " ++ update ++ " xs else f x y xs"
        , "  in if a < b then (s,f a b (forest s)) else (s,[])" ]
  nestedCycle <- either fail pure (innerCycle "x y")
  checkLoop nestedCycle (N 3) (N 4) (listV [N 3])
  rejectedFor "must satisfy its annotation" "update within inner cycle" (innerCycle "y y")
  -- Only the assertion calls f. Erasing it before identifying the
  -- environment would hide the change to x on the second visit.
  let proofEdge update = compileInstance
        [ "step ((a,b),(s,i)) ="
        , "  let f x y [] = True"
        , "      f x y (_:xs) = assert (\\_ -> if f " ++ update ++ " xs then True else True)"
        , "                       (assert (\\_ -> x < y) True)"
        , "  in (s,if a < b then f a b (forest s) else False)" ]
  proofLoop <- either fail pure (proofEdge "x y")
  checkLoop proofLoop (N 2) (N 3) (N 1)
  rejectedFor "must satisfy its annotation" "proof-only update" (proofEdge "y y")
  -- After the call, the proof needs both the fixed list and an
  -- independently proved length bound on the recursive result.
  let afterCall cmp = compileInstance
        [ "step (_, (s,i)) ="
        , "  let f x [] = []"
        , "      f x (_:xs) = let ys = f x xs"
        , "                   in assert (\\_ -> length ys " ++ cmp ++ " length xs) (head x) : ys"
        , "      items = forest i"
        , "  in if nonempty items then (s,f items (forest s)) else (s,[])" ]
  childBound <- either fail pure (afterCall "<=")
  checkLoop childBound (N 2) (listV [N 3]) (listV [N 3,N 3])
  rejectedFor "must satisfy its annotation" "child need not be shorter" (afterCall "<")

  section "affine lengths of folded results"
  let lengthClaim expr goal = compileInstance
        [ "step (_, (s,i)) ="
        , "  let xs = forest s"
        , "  in (s,assert (\\n -> n == " ++ goal ++ ") (length (" ++ expr ++ ")))" ]
      items = listV [N 4,zeroV,N 1]
  mapped <- either fail pure (lengthClaim "map (\\_ -> i) xs" "length xs")
  checkLoop mapped items (N 6) (N 3)
  doubled <- either fail pure (lengthClaim "concatMap (\\x -> [x,i]) xs" "2 * length xs")
  checkLoop doubled items (N 6) (N 6)
  offset <- either fail pure $ compileInstance
    [ "step (_, (s,i)) ="
    , "  let f [] = [i]"
    , "      f (x:xs) = x:x:f xs"
    , "  in (s,assert (\\n -> n == 1 + 2 * spine s) (length (f (forest s))))" ]
  checkLoop offset items (N 6) (N 7)
  checkLoop offset zeroV (N 6) (N 1)
  -- The probes see only [] and [0]. A different head or a second cell
  -- can change the result. The induction must catch both.
  rejected "element-dependent length" (lengthClaim "filter (\\x -> not (isPair x)) xs" "length xs")
  rejected "later update changes length" (lengthClaim "foldl (\\_ x -> [x]) [] xs" "length xs")
  rejected "a captured tree is not part of the length"
    (lengthClaim "map (\\_ -> i) xs" "length xs + spine i")
  rejected "length proof still checks callback"
    (lengthClaim "map (\\x -> assert (\\_ -> not (isPair x)) x) xs" "length xs")

  section "result lengths across a recursive group"
  let alternatingLength first repeatStep back cmp = compileInstance
        [ "step (_, (s,i)) ="
        , "  let f [] = []"
        , "      f (x:xs) = " ++ first
        , "      g [] = []"
        , "      g (x:xs) = if isPair x then " ++ repeatStep ++ " else " ++ back
        , "  in (s,assert (\\n -> n " ++ cmp ++ " spine s) (length (f (forest s))))" ]
      visits = listV [N 0,N 1,N 0]
  -- The first visit consumes one cell without emitting any. The inner
  -- loop preserves a one-cell allowance until it emits two and returns.
  atMost <- either fail pure (alternatingLength "g xs" "x:g xs" "x:x:f xs" "<=")
  checkLoop atMost visits zeroV (N 3)
  checkLoop atMost (N 1) zeroV zeroV
  rejected "inner loop can overspend"
    (alternatingLength "g xs" "x:x:g xs" "x:x:f xs" "<=")
  atLeast <- either fail pure (alternatingLength "x:x:g xs" "x:g xs" "f xs" ">=")
  checkLoop atLeast visits zeroV (N 3)
  checkLoop atLeast (N 1) zeroV (N 2)
  rejected "inner loop can skip too many cells"
    (alternatingLength "x:x:g xs" "g xs" "f xs" ">=")
  -- Both probes predict identity. Only g initially fails that proof.
  -- Rechecking f without g's equation must invalidate it too.
  rejected "lost peer equation"
    (alternatingLength "x:g xs" "f xs" "x:f xs" "==")
  rejected "summary cannot discharge an unsafe peer"
    (alternatingLength "x:g xs" "assert (\\_ -> False) x:f xs" "x:f xs" "==")
  differentPositions <- either fail pure $ compileInstance
    [ "step (_, (s,i)) ="
    , "  let ping ys [] = ys"
    , "      ping ys (x:xs) = pong xs (x:x:ys)"
    , "      pong [] ys = ys"
    , "      pong (x:xs) ys = ping (x:x:ys) xs"
    , "  in (s,assert (\\n -> n == 2 * spine s + spine i) (length (ping (forest i) (forest s))))" ]
  checkLoop differentPositions visits (N 6) (N 12)
  -- For f to stay within its input length, g needs one extra cell
  -- and h needs two. An unsupported bound can take several rounds
  -- to propagate back to f.
  let triples emits = compileInstance
        [ "step (_, (s,i)) ="
        , "  let f [] = []"
        , "      f (_:xs) = g xs"
        , "      g [] = []"
        , "      g (_:xs) = h xs"
        , "      h [] = []"
        , "      h (x:xs) = " ++ emits
        , "  in (s,assert (\\n -> n <= spine s) (length (f (forest s))))" ]
  chunks <- either fail pure (triples "x:x:x:f xs")
  checkLoop chunks (N 5) zeroV (N 3)
  rejected "four cells for three inputs" (triples "x:x:x:x:f xs")

  section "resuming folded calls"
  let sample name next base =
        [ name ++ " xs ensures \\result -> result || nonempty xs"
        , name ++ " [] = " ++ base
        , name ++ " (x:xs) = x && " ++ next ++ " xs" ]
      withinBudget src = do
        answer <- timeout 5000000 (evaluate (compileInstance (src ++ ["step _ = (0,0)"])))
        maybe (fail ("repeated unfolding in " ++ unlines src)) pure answer
  direct <- withinBudget (sample "sample" "sample" "True")
  either fail (const (pure ())) direct
  mutual <- withinBudget (sample "sample" "other" "True" ++ sample "other" "sample" "True")
  either fail (const (pure ())) mutual
  rejectedFor "postcondition" "false on the empty list" =<<
    withinBudget (sample "sample" "sample" "False")
  -- Trying the empty case of nonempty must wake the earlier call to f.
  let refine base = compileInstance
        [ "step (_, (s,i)) ="
        , "  let f [] = " ++ base
        , "      f (x:xs) = if isPair x then 2 else f xs"
        , "      ys = forest i"
        , "  in if f ys == 7 then (s,[]) else (s,assert nonempty ys)" ]
  resumed <- either fail pure (refine "7")
  checkLoop resumed zeroV zeroV zeroV
  checkLoop resumed zeroV (listV [N 1]) (listV [N 1])
  rejected "empty input reaches the assertion" (refine "8")

  section "linear invariants of changing arguments"
  let counters guard goal start next = compileInstance
        [ "step ((a,b),(s,i)) ="
        , "  let f x y [] = []"
        , "      f x y (z:zs) = assert (\\_ -> " ++ goal ++ ") x : " ++ next
        , "  in if " ++ guard ++ " then (s,f " ++ start ++ " (forest s)) else (s,[])" ]
      increment = "f (x+1) (y+1) zs"
      ordered = counters "a < b" "x < y" "a b"
  both <- either fail pure (ordered increment)
  checkLoop both (N 3) (N 4) (listV [N 3,N 4,N 5])
  checkLoop both (N 4) (N 4) zeroV
  literal <- either fail pure (counters "True" "x < y" "0 1" increment)
  checkLoop literal (N 3) zeroV (listV [N 0,N 1,N 2])
  rejected "entry must establish the inequality" (counters "a <= b" "x < y" "a b" increment)
  rejected "one edge closes the gap" (ordered ("if isPair z then " ++ increment ++ " else f (x+1) y zs"))
  rejected "failure after several visits" (counters "a+2 < b" "x < y" "a b" "f (x+2) (y+1) zs")
  -- The comparison alone is not inductive under a swap. Its two
  -- directions together establish equality, when justified at entry.
  swapped <- either fail pure (counters "a == b" "x <= y" "a b" "f y x zs")
  checkLoop swapped (N 3) (N 3) (listV [N 3,N 3,N 3])
  rejected "swap requires equality" (counters "a <= b" "x <= y" "a b" "f y x zs")
  rejected "equal actuals can diverge" (counters "True" "x == y" "a a" "f (x+1) (y+2) zs")
  let scaled = counters "2*a < b" "2*x < y" "a b"
  twice <- either fail pure (scaled "f (x+1) (y+2) zs")
  checkLoop twice (N 3) (N 7) (listV [N 3,N 4,N 5])
  rejected "different rates" (scaled increment)
  -- x starts at the state's node count. Only a nonempty state visits f.
  visited <- either fail pure (counters "a <= b" "x > 0" "a b" increment)
  checkLoop visited zeroV zeroV zeroV
  checkLoop visited (listV [N 2,N 0]) (N 4) (listV [N 4,N 5])
  rejected "input size can be zero on a visit" (counters "True" "y > 0" "a b" increment)

  -- xs and the accumulator ys start equal. Dropping the hypothesis
  -- about ys must preserve the one about xs, even on a later iteration.
  let captured source = compileInstance
        [ "step (_, (s,i)) ="
        , "  let xs = forest i"
        , "  in if nonempty xs then"
        , "       (s,foldl (\\ys _ -> if isPair (head " ++ source ++ ") then [] else ys) xs (tail xs))"
        , "     else (s,xs)" ]
  stable <- either fail pure (captured "xs")
  checkResult stable (listV [N 4,N 2,N 1]) 0
  rejectedFor "expected NonEmpty" "empty accumulator on the second iteration" (captured "ys")

  -- Both positions start empty. Only the capture stays empty after
  -- the callback returns a singleton, even when both started as zero.
  let emptyCapture xs guardList callback pat = compileInstance
        [ "step (_, (s,i)) ="
        , "  let xs = " ++ xs
        , "  in if null " ++ guardList ++ " then (s,foldl " ++ callback ++ " xs (forest i)) else (s,xs)"
        , "pick " ++ pat ++ " _ = [emptyTree]" ]
  forM_ [("forest s","xs"), ("forest (natTree (spine s))","xs"),
         ("forest s","(map forest xs)"), ("forest s","(reverse xs)")] $ \(xs,guardList) -> do
    let pick = emptyCapture xs guardList "(pick xs)"
    fixed <- either fail pure (pick "[] _")
    checkResult fixed (listV [N 4,N 2]) 1
    rejectedFor "no clause of @Recursive.pick matches" "nonempty accumulator on the second iteration"
      (pick "_ []")
  -- With no capture the folded fact applies to the accumulator alone.
  -- It must be dropped when the next iteration receives a singleton.
  rejectedFor "no clause of @Recursive.pick matches" "mapped accumulator changes shape"
    (emptyCapture "forest s" "(map forest xs)" "pick" "[]")

  section "boundary node counts"
  let sized expr = compileInstance ["step ((a,b),(s,i)) = (s," ++ expr ++ ")"]
      branched = pairV (N 3) (N 2)
  forM_ [ ("if isPair s then assert (\\x -> x > 0) a else 0",6)
        , ("assert (\\x -> x <= a) (spine s)",3)
        , ("if isPair s then assert (\\x -> x < a) (spine (firstTree s)) else 0",3)
        , ("if isPair s then assert (\\x -> x <= a) (1 + spine (firstTree s) + spine (restTree s)) else 0",6)
        , ("if isNumeral s then assert (\\x -> x == a) (spine s) else 0",0)
        , ("if spine s == 0 then assert (\\x -> x == 0) a else 0",0)
        , ("if a > 0 then assert (\\x -> x > 0) (spine s) else 0",3)
        ] $ \(expr,n) -> do
    c <- either fail pure (sized expr)
    checkLoop c branched zeroV (N n)
    checkLoop c zeroV branched zeroV
  guardedNat <- either fail pure (sized "if isNumeral s then assert (\\x -> x == a) (spine s) else 0")
  checkLoop guardedNat (N 4) branched (N 4)
  first <- either fail pure (sized "if b > 0 then head (forest i) else emptyTree")
  checkLoop first zeroV branched (N 3)
  rejected "independent counts" (sized "if isPair s then assert (\\x -> x > 0) b else 0")
  rejected "left children need not be empty" (sized "assert (\\x -> x == a) (spine s)")
  rejectedFor "expected NonEmpty" "two nodes can have a one-cell spine"
    (sized "if a >= 2 then head (tail (forest s)) else emptyTree")
  -- Neither tree alone is known to be empty before the second test.
  -- Together their empty spines contradict a positive total count.
  emptySum <- either fail pure
    (sized "if a+b > 0 && spine s + spine i == 0 then assert (\\_ -> False) a else 0")
  checkLoop emptySum branched zeroV zeroV
  -- There is no finite minimum spine length on an impossible path.
  impossible <- timeout 5000000 $ evaluate $ compileInstance
    [ "step ((a,b),(s,i)) ="
    , "  let f x [] = 0"
    , "      f x (_:zs) = assert (\\_ -> x > 0) x + f (x+1) zs"
    , "  in if a+b > 0 && spine s + spine i == 0 then (s,f (a+b) (forest s)) else (s,0)" ]
  case impossible of
    Just (Right c) -> checkLoop c zeroV zeroV zeroV
    Just (Left e) -> fail e
    Nothing -> fail "search for a lower bound on an impossible path did not terminate"
  -- The same subtree is counted once for each occurrence in the successor.
  shared <- either fail pure $ compileInstance
    [ "valid :: Fix List -> Bool", "valid _ = True", "step (_,(_,i)) = (treeCons i i,i)" ]
  either fail pure (checkStateInvariant "valid" 7 3 shared)
  rejectedFor "successor nodes <= 6" "shared child counted only once"
    (checkStateInvariant "valid" 6 3 shared)

  section "empty arguments of folded calls"
  let fromEmpty guardList defs = compileInstance $
        [ "step (_, (s,i)) ="
        , "  let xs = forest s"
        , "  in if null (" ++ guardList ++ ") then (s,foldl (pick xs) xs (forest i)) else (s,xs)"
        , "pick [] _ _ = [emptyTree]" ] ++ defs
      mutual base = fromEmpty "ping [] xs"
        [ "ping a [] = a", "ping a (x:xs) = pong (x:a) xs"
        , "pong a [] = " ++ base, "pong a (x:xs) = ping (x:a) xs" ]
  -- Each update produces a pair, even if it discards the old accumulator.
  forM_ [ fromEmpty "foldl (\\_ x -> [x]) [] xs" []
        , fromEmpty "foldl (\\ys x -> x:x:ys) [] xs" []
        , fromEmpty "foldl (\\ys x -> if isPair x then x:ys else [x]) [] xs" []
        , mutual "a" ] $ \example -> do
    c <- either fail pure example
    checkResult c (N 2) 1
    let input = pairV (pairV (N 2) (N 1)) (pairV (N 2) (N 1))
        expected = pairV (N 2) (N 2)
    check "nonempty input skips the guarded callback"
      (interp (cIR c) input == Right expected && evalWith True (cStep c) input == expected) ""
  -- One bad base invalidates the implication through the entire cycle.
  rejectedFor "no clause of @Recursive.pick matches" "mutual reset" (mutual "[]")
  rejectedFor "no clause of @Recursive.pick matches" "zero projection"
    (fromEmpty "reverse (skip xs)" ["skip [] = []", "skip (_:xs) = xs"])
  rejectedFor "must satisfy its annotation" "fold obligations survive shape inference"
    (fromEmpty "foldl (\\_ x -> [assert (\\_ -> False) x]) [] xs" [])

  let alternating expr = compileInstance
        [ "step (_, (s,i)) ="
        , "  let odd [] = 0"
        , "      odd (x:xs) = assert (\\n -> n < 4) x + even xs"
        , "      even [] = 0"
        , "      even (_:xs) = odd xs"
        , "      ns = map (readNat 0) (forest i)"
        , "  in (s," ++ expr ++ ")" ]
  concrete <- either fail pure (alternating "even [9,3,8,2]")
  checkResult concrete zeroV 5
  rejected "mutual call with invalid tail" (alternating "even [9,3,8,4]")
  mutual <- either fail pure (alternating "if all (\\x -> x < 4) ns then even ns else 0")
  checkResult mutual (listV (map N [1,3,2,2])) 5
  rejected "weaker mutual hypothesis" (alternating "if all (\\x -> x < 5) ns then even ns else 0")

  -- Unfolding helper in f can put 100 in the symbolic caller measure.
  -- At 5 the children sum to 8. Only the independent proof may award fuel.
  measured <- either fail pure $ compileInstance
    [ "step ((_,n), (s,i)) ="
    , "  let helper k decreasing k"
    , "      helper k = if k == 0 then 0 else assert (\\m -> m < 101) k + helper 0"
    , "      f k decreasing k"
    , "      f k = if k < 2 then 0 else if k < 6 then helper 100 + f (k - 1) + f (k - 1) else 0"
    , "  in (s,f n)" ]
  check "separate caller and child measures" (prove (cIR measured) == ([],IS.empty)) ""
  checkResult measured (N 5) 1500
  rejectedFor "the measure must decrease" "nondecreasing nested helper" $ compileInstance
    [ "step ((_,n), (s,i)) ="
    , "  let helper k decreasing k"
    , "      helper k = if k == 0 then 0 else helper k"
    , "      outer [] = 0"
    , "      outer (x:xs) = helper x + outer xs"
    , "  in (s,outer [n])" ]

  pre <- either fail pure (parseModule "<prelude>" kernelSource)
  let proveSource src = either fail pure $ do
        m <- parseModule "Coverage.surface" src
        (ir,_) <- elaborate pre (M.singleton "Coverage" m) "Coverage"
        pure (prove ir)
      proveFunction defs = proveSource (unlines (defs ++ ["step (_, (s,i)) = (s, f i)"]))

  -- Reconstructing a fixed-size tree from one field used to double the
  -- size bound at every iteration. Its digit cost then grew quadratically.
  let boundedRebuild name answer src = do
        c <- either fail pure (compileInstance src)
        let input n = Select.boundary (N n) zeroV
            cost n = measureAllocation Digits (cStep c) (input n)
        check name (evalWith True (cStep c) (input 512) == pairV (N answer) zeroV &&
                    cost 512 < 6 * cost 128) (show (cost 128, cost 512))
  boundedRebuild "rebuilding a product preserves child size bounds" 3
    [ "data Tree = Leaf | Fork Tree Tree"
    , "count Leaf = 0"
    , "count (Fork l r) = 1 + count l + count r"
    , "repeatLeft 0 t = t"
    , "repeatLeft n Leaf = Leaf"
    , "repeatLeft n (Fork x _) = repeatLeft (n-1) (Fork x x)"
    , "step ((n,_),_) = (count (repeatLeft n (Fork (Fork Leaf Leaf) Leaf)),0)" ]
  -- Monus can keep a loose bound. Only the right spine of the second
  -- operand gets added, even when both operands are the same variable.
  boundedRebuild "addition uses the actual length of the second operand" 2
    [ "data Tree = Leaf Nat | Fork Tree Tree"
    , "count (Leaf n) = n"
    , "count (Fork l r) = 1 + count l + count r"
    , "go 0 x = x"
    , "go n x = let y = x-1 in go (n-1) (y+y)"
    , "step ((n,_),_) = (count (Leaf (go n 2)),0)" ]

  -- A failed earlier row refines x to a shape outside Atom in a
  -- synthetic proof. The two recursive calls still cover every list.
  _ <- either fail pure $ compileInstance
    [ "data Atom = Reg Nat | Lit Nat"
    , "data Meaning = Box (List Nat)"
    , "value (Reg i) = Box [i]"
    , "value (Lit x) = Box [x]"
    , "word x = case value x of Box ys -> ys"
    , "f :: List Nat -> List Atom -> List Nat"
    , "f [0,3] [] = []"
    , "f (0:2:_) [Reg i,b,c] = [i]"
    , "f (0:0:_) [x,y] = append (word x) (word y)"
    , "f _ _ = []"
    , "step (_,(_,input)) = (0,f [0,0] (map (compose Reg spine) (forest input)))" ]

  -- The lexical helper is acyclic. The call through it still needs
  -- to decrease the enclosing function's measure.
  let throughLocal count = compileInstance
        [ "f n _ decreasing n"
        , "f _ [] = 0"
        , "f 0 _ = 1"
        , "f n xs = let again ys = f " ++ count ++ " ys in again xs"
        , "step ((n,_),_) = (f n [n],0)" ]
  _ <- either fail pure (throughLocal "(n-1)")
  check "a local helper cannot hide a nondecrease" (isLeft (throughLocal "n")) ""

  -- Independent computations before a call cannot affect its counter.
  -- Enumerating their joint truth table exhausts the proof budget.
  let flags = ["x" ++ show k | k <- [1..17 :: Int]]
      independent change = proveSource $ unlines
        [ "f n " ++ unwords flags ++ " decreasing n"
        , "f 0 " ++ unwords flags ++ " = 0"
        , "f n " ++ unwords flags ++ " = if " ++
          concat ["(if " ++ x ++ " == 0 then 0 else 1) + " | x <- flags] ++
          "0 == 0 then 1 else f " ++ change ++ " " ++ unwords flags
        , "step ((n,_),(s,i)) = (s,f n " ++ unwords (replicate 17 "i") ++ ")" ]
  (counterErrors,_) <- independent "(n-1)"
  check "independent choices before decrease" (null counterErrors) (show counterErrors)
  (badCounter,_) <- independent "n"
  check "independent choices cannot justify a nondecrease" (not (null badCounter)) ""

  -- A positive right-spine length suffices even for an opaque tree.
  forM_ [ ("i < s", "s", True), ("i < s", "i + s", True)
        , ("s > 0", "s", True), ("s > 0", "i + s", True), ("i", "i + s", True)
        , ("i < s", "i", False), ("i == s", "i + s", False) ] $ \(guard,expr,expected) -> do
    (errors,_) <- proveSource ("step (_, (s,i)) = if " ++ guard ++ " then (s, ((" ++
      expr ++ ") :: (\\x -> x))) else (s,0)")
    check "nonzero tree from length facts" (null errors == expected) (show (guard,expr,errors))

  -- The full Nat coverage check splits the unknown difference and
  -- discovers that its zero spine length forces it to be the empty tree.
  -- A declared precondition requires f to pass standalone verification.
  (retryErrors,_) <- proveFunction
    [ "f xs requires 1", "f [] = 0"
    , "f (x:xs) = if x == xs then ((x - xs) :: Nat) else f xs" ]
  check "recover facts from an exhaustive match" (null retryErrors) (show retryErrors)

  -- Both leaves return 1, but one hides a failing annotation.
  (nested,_) <- proveFunction
    [ "f xs requires 1", "f [] = 0"
    , "f (x:xs) = (f xs :: (\\r -> if x then (1 :: (\\v -> 0)) else 1))" ]
  check "positive leaves with nested obligations"
    (isInfixOf "must satisfy its annotation" (show nested)) (show nested)

  -- Both calls decrease separately. Together they can exceed the caller's
  -- measure even when the verifier has no demand for either return value.
  forM_ [("f (n - 1)",1), ("f (n - 1) + f (n - 1)",0)] $ \(calls,expected) -> do
    (errors,linear) <- proveFunction ["f n decreasing n", "f n = if n < 2 then 0 else " ++ calls]
    check "preserve recursive measure sums" (null errors && IS.size linear == expected)
      (show (calls,errors,linear))

  -- Inspecting the original child used to wake recursive calls while
  -- computing a result the verifier never inspected.
  inlinePara <- either fail pure $ compileInstance
    [ "data Bin r = Leaf Nat | Node r r"
    , "implementation binOps :: Functor Bin where"
    , "  fmap = mapBin"
    , "mapBin h (Leaf n) = Leaf n"
    , "mapBin h (Node x y) = Node (h x) (h y)"
    , "project (PackFix x) = x"
    , "para ops alg t = alg (fmap ops (\\child -> (child, para ops alg child)) (project t))"
    , "tip (PackFix (Leaf n)) = n"
    , "tip _ = 0"
    , "score (Leaf n) = n"
    , "score (Node (l,x) (_,y)) = tip l + x + y"
    , "sample n = PackFix (Node (PackFix (Leaf n)) (PackFix (Leaf 2)))"
    , "step (_, (s,i)) = (s,para binOps score (sample (readNat 0 i)))" ]
  checkResult inlinePara (N 9) 20

  section "structural descent through named views"
  let view variants producer cases = compileInstance
        [ "data View = Done | " ++ variants
        , "view (PackFix []) = Done"
        , "view (PackFix (l:r)) = " ++ producer
        , "size t = let v = view t in case v of " ++ cases
        , "step (_, (s,i)) = (s,size i)" ]
      more producer = view "More (Fix List)" producer "Done -> 0; More x -> 1 + size x"
      rejectView = rejectedFor "cannot bound the recursion"
      paths (IR.CallOrigin i ps) = (i,map NE.toList (NE.toList ps))
      origins c = sort [fmap paths o | f <- IM.elems (IR.progInsts (cIR c))
                                     , (_, [o]) <- groupCalls (IS.singleton (IR.instId f)) (IR.instBody f)]
  named <- either fail pure (more "More (PackFix r)")
  checkResult named zeroV 0
  checkResult named (N 5) 5
  check "named payload keeps its path" (origins named == [Just (0,[[True]])]) ""
  immediate <- either fail pure $ compileInstance
    [ "data View = Done | More (Fix List)"
    , "view (PackFix []) = Done", "view (PackFix (_:r)) = More (PackFix r)"
    , "size t = case view t of Done -> 0; More x -> 1 + size x"
    , "step (_, (s,i)) = (s,size i)" ]
  directSize <- either fail pure $ compileInstance
    [ "size (PackFix []) = 0", "size (PackFix (_:r)) = 1 + size (PackFix r)"
    , "step (_, (s,i)) = (s,size i)" ]
  check "immediate match still eliminates the view" (cStep immediate == cStep directSize) ""
  -- The arithmetic test has no projection facts. Its two results give
  -- the same payload slot different origins, identified only by the tag.
  tagged <- either fail pure $ view "GoLeft (Fix List) | GoRight (Fix List)"
    "if spine l == 2 then GoLeft l else GoRight (PackFix r)"
    "Done -> 0; GoLeft x -> 1 + size x; GoRight x -> 1 + size x"
  check "tag selects the corresponding child"
    (origins tagged == [Just (0,[[False]]),Just (0,[[True]])]) (show (origins tagged))
  checkResult tagged (pairV (N 2) (N 4)) 3
  checkResult tagged (pairV (N 1) (N 4)) 5
  forM_ [ view "Both (Fix List) (Fix List)" "Both (PackFix r) (PackFix r)"
            "Done -> 1; Both x y -> size x + size y"
        , view "More (Fix List)" "More (PackFix r)"
            "Done -> 1; More x -> size x + (case v of Done -> size t; More y -> size y)"
        ] $ \program -> do
    twice <- either fail pure program
    check "duplicate visits still overlap" (any (isInfixOf "exponential") (cWarnings twice)) ""
    checkResult twice (N 4) 16
  rejectView "constructed parent" (more "More (treeCons l (PackFix r))")
  rejectView "unknown payload" (more "if isPair l then More (natTree 5) else More (PackFix r)")
  rejected "assertion inside a named view" (more "More (assert (\\_ -> False) (PackFix r))")

  section "structural descent along alternative paths"
  let left = (0,[False])
      right = (0,[True])
  check "call paths are a canonical set"
    (fmap paths (IR.callOrigin [right,left,right]) == Just (0,[[False],[True]])) ""
  forM_ [[],[left,(0,[])],[left,(1,[True])]] $ \invalid ->
    check "invalid call paths have no evidence" (IR.callOrigin invalid == Nothing) (show invalid)
  let size base body = compileInstance
        [ "size (PackFix []) = " ++ base
        , "size (PackFix (l:r)) = " ++ body
        , "step (_, (s,i)) = (s,size i)" ]
      choose = "size (if isPair l then l else PackFix r)"
      skip = "size (if nonempty r then restTree (PackFix r) else PackFix r)"
      fuel c spine disjoint = do
        (groups,_) <- either fail pure (runtimeGroups IS.empty (cErased c))
        let kinds = [(s,d) | Group _ (KStruct _ s d) <- IM.elems groups]
        check "path choice selects the right fuel" (kinds == [(spine,disjoint)]) (show kinds)
        check "overlap warning" (any (isInfixOf "exponential") (cWarnings c) == not disjoint)
          (show (cWarnings c))
  -- One call, two paths. A spine bound would run out on the deep left child.
  forM_ [size "0" ("1 + " ++ choose), more "if isPair l then More l else More (PackFix r)"] $ \program -> do
    c <- either fail pure program
    check "one tag can carry either child" (origins c == [Just (0,[[False],[True]])]) (show (origins c))
    fuel c False True
    checkResult c (pairV (N 7) zeroV) 8
    checkResult c (N 5) 5
  -- Only the arm taking two steps establishes the second pair.
  shorter <- either fail pure (size "0" ("1 + " ++ skip))
  fuel shorter True True
  checkResult shorter (N 5) 3
  -- Comparable paths within one call are exclusive. Adding a separate
  -- visit to the left child still gives disjoint subtrees.
  separate <- either fail pure (size "1" ("size l + " ++ skip))
  fuel separate False True
  checkResult separate (pairV (N 5) (N 2)) 6
  -- A second call can overlap either candidate. Exercise both directions.
  let leftChain = iterate (\v -> pairV v zeroV) zeroV !! 4
  forM_ [("size l",leftChain),("size (PackFix r)",N 4)] $ \(other,input) -> do
    overlap <- either fail pure (size "1" (choose ++ " + " ++ other))
    fuel overlap False False
    checkResult overlap input 16
  mutualChoice <- either fail pure $ compileInstance
    [ "left n (PackFix []) = n"
    , "left n (PackFix (l:r)) = right (if isPair l then l else PackFix r) (n+1)"
    , "right (PackFix []) n = n"
    , "right (PackFix (l:r)) n = left (n+1) (if isPair l then l else PackFix r)"
    , "step (_, (s,i)) = (s,left 0 i)" ]
  checkResult mutualChoice (pairV (N 7) zeroV) 8
  -- On an empty r, restTree r is still a suffix of the strict child r.
  total <- either fail pure $
    size "0" "1 + size (if nonempty r then PackFix r else restTree (PackFix r))"
  check "both arms stay under the first tail" (origins total == [Just (0,[[True]])]) (show (origins total))
  fuel total True True
  checkResult total (N 1) 1
  checkResult total (N 5) 5
  rejectView "different caller parameters" $ compileInstance
    [ "size (PackFix (l:r)) (PackFix (x:y)) = size (if isPair l then l else x) (PackFix (x:y))"
    , "size _ _ = 0"
    , "step (_, (s,i)) = (s,size i s)" ]

  section "bounded unfolding of recursive callbacks"
  let walkWith helpers body = compileInstance (helpers ++
        [ "walk [] n = n + 1", "walk (y:ys) n = " ++ body
        , "step (_, (s,i)) = (s,walk (forest i) 0)" ])
      walk = walkWith []
      foldOn xs = "foldl (\\r _ -> walk ys r) n " ++ xs
      units k = "[" ++ intercalate "," (replicate k "()") ++ "]"
      unbounded = rejectedFor "cannot bound the recursion"
  directWalk <- either fail pure (walk "walk ys n")
  forM_ [foldOn "[()]", "foldr (\\_ r -> walk ys r) n [()]"] $ \body -> do
    folded <- either fail pure (walk body)
    check "singleton fold recovers direct Core" (cStep folded == cStep directWalk) body
    checkResult folded (N 3) 1
  emptyFold <- either fail pure (walk (foldOn "[]"))
  checkResult emptyFold (N 3) 0
  twoCalls <- either fail pure (walk (foldOn (units 2)))
  checkResult twoCalls (N 4) 16
  check "overlapping callbacks retain fuel warning" (any (isInfixOf "exponential") (cWarnings twoCalls)) ""
  let each header = walkWith (header ++
        ["each f a [] = a", "each f a (x:xs) = each f (f a x) xs"])
        "each (\\r x -> walk ys (r + spine x)) n [y]"
  dynamicHead <- either fail pure (each [])
  checkResult dynamicHead (listV [N 2,N 0,N 4]) 7
  unbounded "helper with independent contract" (each ["each f a xs requires True"])
  unbounded "helper with its own measure" (each ["each f a xs decreasing length xs"])
  unbounded "unknown fold length" (walk (foldOn "ys"))
  unbounded "unchanged argument in discarded callback result"
    (walk "foldl (\\r _ -> let v = walk (y:ys) r in 0) n [()]")
  rejected "assertion in callback" (walk "foldl (\\r _ -> assert (\\_ -> False) (walk ys r)) n [()]")
  rejected "ignored fold element" (walk (foldOn "[assert (\\_ -> False) ()]"))
  rejected "initial value of empty fold" (walk "foldl (\\r _ -> walk ys r) (assert (\\_ -> False) n) []")
  -- Each singleton costs two expansions, including the empty case.
  let manyFolds k = walk (intercalate " + " (replicate k (foldOn "[()]")))
  _ <- either fail pure (walk (foldOn (units 8)))
  unbounded "spine limit" (walk (foldOn (units 9)))
  _ <- either fail pure (manyFolds 16)
  unbounded "shared expansion limit" (manyFolds 17)
  -- Five copies of 256 additions exceed the statement limit alone.
  let bump k = "b" ++ show (k :: Int)
      double k = bump (k+1) ++ " x = " ++ bump k ++ " (" ++ bump k ++ " x)"
      largeBody k = walkWith ("b0 x = x + 1" : map double [0..7])
        ("foldl (\\r _ -> walk ys (" ++ bump k ++ " r)) n " ++ units 5)
  _ <- either fail pure (largeBody 3)
  unbounded "callback statement limit" (largeBody 8)

  section "numeric pattern matching"
  -- Use Core identity instead of a machine-dependent compilation timeout.
  let expectComparison name patternTest directTest = do
        matched <- either fail pure (compileStep patternTest)
        compared <- either fail pure (compileStep directTest)
        check name (cStep matched == cStep compared) "literal expanded structurally"
  expectComparison "large dynamic literal"
    "(case b of 1114111 -> 1; _ -> 0)" "(if b == 1114111 then 1 else 0)"
  expectComparison "large static literal"
    "(case 1114111 of 1114111 -> 1; _ -> 0)" "1"
  let rows = unlines
        [ "choose 0 _ = 1", "choose 45 125 = 2", "choose x 0 = x"
        , "choose 45 _ = 3", "choose _ _ = 4"
        , "step ((a,b), (s,i)) = (s,choose a b)" ]
  choices <- either fail pure $ do
    m <- parseTyped "Rows.surface" rows
    (loaded,_) <- fromSources (M.singleton "Rows" m) "Rows"
    compileLoaded loaded
  forM_ [(0,0,1),(45,125,2),(45,0,45),(45,1,3),(6,0,6),(6,125,4)] $ \(a,b,r) -> do
    let x = pairV (pairV (N a) (N b)) (pairV (N a) (N b))
    check "literal row order and variable bindings"
      (evalWith True (cStep choices) x == pairV (N a) (N r)) (show (a,b))
  -- Kernel modules have no Nat type evidence. Equal spines need not be
  -- equal trees, even if a column contains only literals and wildcards.
  rawMatch <- either fail pure $ do
    pre <- parseModule "<prelude>" ""
    m <- parseModule "Raw.surface" "step (_, (s,i)) = (s,case i of 2 -> 1; _ -> 0)"
    fst <$> elaborate pre (M.singleton "Raw" m) "Raw"
  forM_ [(N 2,1),(pairV (N 1) (N 1),0)] $ \(input,result) -> do
    let x = pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)
    check "structural numeral on raw trees"
      (interp rawMatch x == Right (pairV zeroV (N result))) (show input)

  section "sharing failed pattern matches"
  -- A miss anywhere in the first pattern should reach just one copy of
  -- the second recursive call. The catch-all still needs the original tree.
  shared <- either fail pure $ do
    m <- parseModule "Shared.surface" (unlines
      [ "go ((2,0),(x,_)) = (0,go x)"
      , "go (x,((2,0),_)) = (1,go x)"
      , "go x = x"
      , "step (_, (s,i)) = (s,go i)" ])
    fst <$> elaborate pre (M.singleton "Shared" m) "Shared"
  let bodies = map IR.instBody (IM.elems (IR.progInsts shared))
      calls = concatMap (groupCalls (IM.keysSet (IR.progInsts shared))) bodies
      noChecks (IR.Block ss _) = all ordinary ss
      ordinary (IR.SAssume _) = False
      ordinary (IR.SOblig _ _) = False
      ordinary (IR.SLet _ (IR.RIf _ t f)) = noChecks t && noChecks f
      ordinary _ = True
      tag = pairV (N 2) zeroV
      badTag = pairV (pairV (N 1) (N 1)) zeroV
      branch l r = pairV l (pairV r zeroV)
  check "one call per row with direct descent"
    (sort [fmap paths o | (_, [o]) <- calls] ==
      [Just (0,[[False]]),Just (0,[[True,False]])]) (show calls)
  check "no implicit coverage proof for a catch-all"
    (all noChecks (IR.progMain shared : bodies)) "repeated coverage test"
  forM_ [ (branch tag tag, pairV zeroV tag)
        , (branch badTag tag, pairV (N 1) badTag)
        , (branch tag (N 3), pairV zeroV (N 3))
        , (branch badTag (N 3), branch badTag (N 3)) ] $ \(input,result) -> do
    let x = pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)
    check "ordered structural matches and fall-through"
      (interp shared x == Right (pairV zeroV result)) (show input)

  -- Separating these rows would expose a nondecreasing call in a dead clause.
  shadowed <- either fail pure $ compileInstance
    [ "data Tree = Branch Tree Tree | A | B | C"
    , "go (Branch A x) = go x"
    , "go (Branch A x) = go (Branch A x)"
    , "go _ = 0"
    , "step (_, (s,i)) = (s,go (Branch A B))" ]
  checkResult shadowed zeroV 0

  -- Repeating the projections for a simple prefix more than doubled its cost.
  second <- either fail pure $ compileInstance
    [ "second (_:y:_) = y", "second _ = natTree 0"
    , "step (_, (s,i)) = (s,second (forest i))" ]
  let input = listV [N 1,pairV (N 1) zeroV]
      boundary = pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)
      (answer,price) = measure Digits (cStep second) boundary
  check "plain list prefix keeps its direct tests"
    (answer == pairV zeroV (pairV (N 1) zeroV) && costTime price <= 36) (show (answer,price))

  section "typed entry points"
  counter <- compileFile "examples/surface/CheckedCounter.surface" >>= either fail pure
  manual <- either fail pure $ do
    m <- parseTyped "Manual.surface"
      "step (_, (s,i)) = let n = readNat 0 s + readNat 0 i in (n,n)"
    (loaded,_) <- fromSources (M.singleton "Manual" m) "Manual"
    compileLoaded loaded
  check "numeric adapter erasure" (cStep counter == cStep manual) "adapter changed Core"
  stats <- compileFile "examples/surface/Stats.surface" >>= either fail pure
  let saved count total = listV [N count, N total]
      malformed = pairV (N 1) zeroV
      resume state input next output = do
        let arg = pairV (pairV (N (nodeCount state)) (N (nodeCount input))) (pairV state input)
            expected = pairV next (N output)
        check "typed resume" (evalWith True (cStep stats) arg == expected &&
                              interp (cIR stats) arg == Right expected) (showVal arg)
  resume zeroV (N 3) (saved 1 3) 1
  resume (saved 1 3) (N 4) (saved 2 7) 2
  resume (saved 2 7) malformed (saved 2 7) 2
  forM_ [listV [N 9,malformed],listV [malformed,N 9],N 3,N 1] $ \state ->
    resume state (N 4) (saved 1 4) 1

  section "fixed point representation"
  -- A signature checks the constructor against an expected result.
  -- The inferred helper exercises ordinary application independently.
  let treeStep decl tip join leaf fork = do
        m <- parseTyped "Tree.surface" (unlines
          [decl, tip, join, leaf, fork,
           "step (_, (s,i)) = (s, total (join (tip (readNat 0 i)) (tip 1)))"])
        (loaded,_) <- fromSources (M.singleton "Tree" m) "Tree"
        let defs = modDefs (ldModules loaded M.! "Tree")
        when (any (elem "@packFix" . fvDef) defs) (Left "saturated PackFix survived type checking")
        cStep <$> compileLoaded loaded
      direct = treeStep "data Tree = Leaf Nat | Node Tree Tree"
        "tip n = Leaf n" "join x y = Node x y"
        "total (Leaf n) = n" "total (Node l r) = total l + total r"
      fixed = treeStep "data Bin r = Leaf Nat | Node r r"
        "tip :: Nat -> Fix Bin\ntip n = PackFix (Leaf n)" "join x y = PackFix (Node x y)"
        "total (PackFix (Leaf n)) = n" "total (PackFix (Node l r)) = total l + total r"
  case (direct,fixed) of
    (Right a,Right b) -> check "PackFix erasure" (a == b) "fixed point changed Core"
    (Left e,_) -> check "direct tree" False e
    (_,Left e) -> check "fixed tree" False e

  section "derived tree layers"
  (folds,_) <- loadTyped "examples/surface/TreeFolds.surface" >>= either fail pure
  let foldStep f xs = do
        client <- parseTyped "Client.surface" (unlines
          ["import Recursion", "import LayeredTree", "import TreeFolds",
           "step (_, (s,i)) = (s, " ++ f ++ " (" ++ xs ++ " (forest i)))"])
        (loaded,_) <- fromSources (M.insert "Client" client (ldSources folds)) "Client"
        cStep <$> compileLoaded loaded
  namedStep <- either fail pure (foldStep "total" "tree")
  fixedStep <- either fail pure (foldStep "explicit" "fixedTree")
  check "one algebra on two carriers" (namedStep == fixedStep) "derived layer changed Core"
  plainStep <- either fail pure (foldStep "cataWith Tree.Layer.functor Tree.project add" "tree")
  check "static reader" (namedStep == plainStep) "reader changed Core"
  pairedStep <- either fail pure (foldStep "cata Tree.iso add" "tree")
  check "static pair" (namedStep == pairedStep) "parent projection changed Core"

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
        when (file == "ok_match_retry.surface") $ do
          -- Compiling a second callback for walk must not split the match
          -- in the first specialization, which already has a bound.
          let alone = unlines (init (lines src) ++ ["step (_, (s,i)) = (s, (walk direct i, 0))"])
              walks program = [IR.instBody i | i <- IM.elems (IR.progInsts (cErased program)),
                                 ".walk" `isSuffixOf` IR.instName i]
          m <- either fail pure (parseTyped file alone)
          (l,_) <- either fail pure (fromSources (M.singleton "ok_match_retry" m) "ok_match_retry")
          single <- either fail pure (compileLoaded l)
          check "retry only the unbounded specialization"
            (length (walks c) == 2 && length (walks single) == 1 && all (`elem` walks c) (walks single))
            "the independently bounded callback changed"
        when (file `elem` ["ok_weighted_paths.surface", "ok_dup.surface", "ok_fuel_positions.surface"]) $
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

module Main (main) where

import Control.Exception (evaluate)
import System.Timeout (timeout)
import Control.Monad (forM_, unless, when)
import Data.Either (isLeft)
import qualified Data.ByteString.Char8 as Bytes
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (intercalate, isInfixOf, isPrefixOf, isSuffixOf, sort)
import qualified Data.List.NonEmpty as NE
import qualified Data.Map as M
import System.Directory (listDirectory)
import Data.IORef
import Numeric (showHex)
import System.Exit (exitFailure)

import Store.SHA256 (sha256)
import ParserDescent (parserChecks)
import ShapeChecks (shapeChecks)
import Runtime.Primitive
import Runtime.Value
import Surface.Image (prepare, snapshot)
import Surface.Transition (groupCalls)
import Surface.Compile
import Surface.Descent (Descent(Descent), analyzeDescent)
import Surface.Elab (elaborate)
import Surface.Interp
import qualified Surface.IR as IR
import Surface.Parser (parseModule, parseTyped)
import Surface.Prelude (kernelSource)
import qualified Surface.ProofCache as Proof
import Surface.Prove (prove)
import Surface.Resolve (fvDef)
import Surface.Syntax (modDefs, noPos)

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
        , IR.SLet "n" (IR.RCall 0 [IR.AVar "ys",IR.AVar "flag"] [Nothing,Nothing])
        , IR.SLet "next" (IR.RPair (bit False) (IR.AVar "n")) ] (IR.AVar "next")
      start = IR.Block [IR.SLet "out" (IR.RCall 0 [IR.AVar "i",IR.AVar "s"] [Nothing,Nothing])]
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
          , IR.SLet "g" (IR.RCall 1 [IR.AVar "arg"] [Nothing])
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
  let call x i = IR.SLet x (IR.RCall i [IR.AVar "xs",IR.AVar "flag"] [Nothing,Nothing])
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
        let child x arg = IR.SLet x (IR.RCall (i+1) [IR.AVar arg,IR.AVar "flag"] [Nothing,Nothing])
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
               , IR.SLet "r" (IR.RCall 0 [IR.AVar "arg",IR.AVar "flag"] [Nothing,Nothing]) ])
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
      rejected reason prog = case Proof.checkProgram Proof.verify "step" prog of
        Left err -> check reason (reason `isInfixOf` err) err
        Right _ -> check reason False "unexpected executable verification"
  either fail pure (Proof.checkPromise Proof.verify "synthetic" host)
  rejected "cannot execute an interface proof" host
  let failing = IR.SFail (IR.Oblig noPos "must check before erasure")
  rejected "must check before erasure" (entry (IR.Block [failing] (IR.ANat 0)))

-- Erasure retains control flow and helper boundaries. Compare entire
-- transitions over empty, numeric, branching and nested inputs.
agree :: Compiled -> Compiled -> Bool
agree a b = all (\arg -> prepare a arg == prepare b arg)
  [boundary state input | state <- samples, input <- samples]
  where
    samples = [zeroV,N 1,N 5,listV [N 3,N 0,N 4],pairV (pairV (N 3) (N 1)) (N 2)]

main :: IO ()
main = do
  failures <- newIORef (0 :: Int)
  let check name ok detail = unless ok $ do
        modifyIORef failures (+ 1)
        n <- readIORef failures
        when (n <= 20) $ putStrLn ("FAIL " ++ name ++ ": " ++ detail)
      section s = putStrLn ("== " ++ s)

  section "cache hash vectors"
  let sha = concatMap (\c -> let n = fromEnum c in [ '0' | n < 16 ] ++ showHex n "")
            . Bytes.unpack . sha256 . Bytes.pack
  forM_ [("","e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
         ("abc","ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
         (replicate 56 'a',"b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a")]
    $ \(s,expected) -> check "SHA-256 vector" (sha s == expected) (sha s)
  section "syntax error locations"
  let checkError expected result = case result of
        Left msg -> check expected (msg == expected) msg
        Right _ -> check expected False "unexpected success"
  forM_ [ ("x = 1\n  {- open\n", "2:3: unterminated comment")
        , ("export ()\n\nexport ()", "3:1: duplicate export list")
        , ("\nf :: Nat", "2:1: f: contract without a definition")
        , ("\nf x = implementation\n  g y = y", "2:1: f: implementation construction needs a signature followed by one definition")
        , ("x = 1\ny = then", "2:5: expected an expression, found 'then'")
        , ("x = -- comment", "1:15: expected an expression, found end of block")
        , ("x = \"a\\\nb\" then", "2:4: expected end of item, found 'then'")
        ] $ \(src,msg) -> checkError ("bad.tel:" ++ msg) (parseTyped "bad.tel" src)

  section "typed compilation stages"
  stageChecks check
  section "Boolean shape summaries"
  shapeChecks check

  section "main proof demand, intervals and exact retry"
  let compileStep expr = do
        m <- parseTyped "Branch.tel" ("step ((a,b), (s,i)) = (s, " ++ expr ++ ")")
        (loaded,_) <- fromSources (M.singleton "Branch" m) "Branch"
        compileLoaded loaded
      verifyErasure name expr predicate =
        case (compileStep ("assert (" ++ predicate ++ ") (" ++ expr ++ ")"), compileStep expr) of
          (Right c, Right plain) -> check name (snapshot c == snapshot plain) "proof changed erased step"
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
      call = IR.SLet "y" (IR.RCall 0 [IR.AVar "i"] [Nothing])
      entry stmt = IR.Block [IR.SAssume (IR.Block [stmt] (IR.ANat 1))] (IR.ANat 0)
      -- The direct pass can exhaust its budget before seeing a failure.
      prefix = replicate 4096 (IR.SAssume (IR.Block [] (IR.ANat 1)))
      late = IR.Program IM.empty (IR.Block (prefix ++ [bad]) (IR.ANat 0)) ("ns","ni","s","i") noPos
  check "retry after exhausting the direct proof budget"
    ("nested check" `isInfixOf` show (prove late)) "lost the final obligation"
  forM_ [(IM.empty,bad),(IM.singleton 0 helper,call)] $ \(insts,stmt) -> do
    let errors = prove (IR.Program insts (entry stmt) ("ns","ni","s","i") noPos)
    check "checks inside an assumption" ("nested check" `isInfixOf` show errors) (show errors)
    let wrapper = IR.Inst 1 "wrapper" noPos ["i"] (entry stmt) Nothing False False True
        host = IR.Program (IM.insert 1 wrapper insts) (IR.Block [] (IR.ANat 0)) ("ns","ni","s","i") noPos
        nested = prove host
    check "checks inside an instance assumption" ("nested check" `isInfixOf` show nested) (show nested)

  -- Each assumption holds on both arms. Exploring all combinations
  -- would exceed the case budget, but there is no verification goal.
  let params = ["p" ++ show j | j <- [1..20 :: Int]]
      premise x = IR.SAssume (IR.Block [IR.SLet ("v" ++ x) (IR.RIf (IR.AVar x)
        (IR.Block [] (IR.AVar x)) (IR.Block [] (IR.ANat 1)))] (IR.AVar ("v" ++ x)))
      body = IR.Block (map premise params) (IR.ANat 1)
      idle = IR.Inst 0 "idle" noPos params body Nothing False False True
      errors = prove (IR.Program (IM.singleton 0 idle) (IR.Block [] (IR.ANat 0)) ("ns","ni","s","i") noPos)
  check "assumptions alone need no instance proof" (null errors) (show errors)

  section "recursive instance proof demand and retry"
  let compileInstance src = do
        m <- parseTyped "Recursive.tel" (unlines src)
        (loaded,_) <- fromSources (M.singleton "Recursive" m) "Recursive"
        compileLoaded loaded
      checkResult c i result = do
        let x = pairV (pairV zeroV (N (nodeCount i))) (pairV zeroV i)
            expected = pairV zeroV (N result)
        check "recursive proof preserved execution"
          (interp (cIR c) x == Right expected && prepare c x == expected) (show i)
      -- Four independent matches on the last constructor used to exhaust
      -- the proof budget. Only the first contributes to the assertion.
      counter first = compileInstance
        [ "data Flag = A | B | C | D | E | Hit", "value Hit = 1", "value _ = 0"
        , "count (a:b:c:d:xs) = " ++ first ++ " + value b + value c + value d + count xs"
        , "count _ = 0"
        , "step (_, (s,i)) = (s,count (map (\\x -> if isPair x then Hit else A) (forest i)))" ]
  plainCount <- either fail pure (counter "value a")
  checkedCount <- either fail pure (counter "assert (\\n -> n <= 1) (value a)")
  check "local assertion preserves image" (snapshot plainCount == snapshot checkedCount) ""
  checkResult checkedCount (listV (map N [1,0,1,1,1])) 3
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
      check "renaming preserves projection image" (snapshot original == snapshot renamed) (program name)
      check "project the input list" (prepare original x == pairV zeroV want) (program name)

  section "structural descent through guarded projections"
  descentChecks check
  let walk body = compileInstance ["step (_, (s,i)) = (s,f (forest i))", "f xs = " ++ body]
      countBy arg = walk ("case xs of [] -> 0; rest -> 1 + f (tailOrEmpty " ++ arg ++ ")")
  original <- either fail pure (countBy "xs")
  alias <- either fail pure (countBy "rest")
  check "projecting the matched parameter reuses the same child" (snapshot original == snapshot alias) ""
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
    check "guarded recursion agrees with list match" (agree guarded original) body
    checkResult guarded zeroV 0
    checkResult guarded (listV [N 4,N 0,N 1]) 3
  nested <- either fail pure $ walk
    "case xs of [] -> 0; _ -> case tailOrEmpty xs of [] -> 0; _ -> 1 + f (tailOrEmpty (tailOrEmpty xs))"
  checkResult nested (N 7) 3
  guardedNested <- either fail pure $ walk
    "if nonempty xs then (if null (tailOrEmpty xs) then 0 else 1 + f (tailOrEmpty (tailOrEmpty xs))) else 0"
  check "nested tests preserve both paths" (agree guardedNested nested) ""
  partialNested <- either fail pure $ walk
    "if nonempty xs then (if null (tail xs) then 0 else 1 + f (tail (tail xs))) else 0"
  check "each tail uses its own guard" (agree partialNested nested) ""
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
  check "head preserves the first child" (agree partialLeft left) ""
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
  check "a repeated match preserves tail calls" (snapshot repeatedTail == snapshot directTail) ""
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
    check "length guard agrees with a list match" (agree c original) body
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
        (interp (cIR c) input == Right expected && prepare c input == expected)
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
        forM_ [0,1,2,7] $ \n -> forM_ [0,1,2,5,8] $ \len -> do
          let input = pairV (pairV (N n) (N len)) (pairV (N n) (N len))
              expected = pairV (N n) (N (count n len))
          check "suffix stride execution"
            (interp (cIR c) input == Right expected && prepare c input == expected)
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
  overlapping <- either fail pure $ walk
    "if nonempty xs then f (drop 1 xs) + f (tailOrEmpty xs) else 1"
  checkResult overlapping (N 4) 16

  section "recursive descent parsers"
  parserChecks check

  section "recursive callback specialization"
  let chooseWith clauses = compileInstance
        ("step (_, (s,i)) = (s,map (choose (forest i)) (forest s))" : clauses)
  byClauses <- either fail pure (chooseWith ["choose [] = trimTree emptyTree", "choose (x:_) = extendTree x"])
  byCase <- either fail pure (chooseWith ["choose xs = case xs of [] -> trimTree emptyTree; x:_ -> extendTree x"])
  byArgument <- either fail pure (chooseWith ["choose [] y = trimTree emptyTree y", "choose (x:_) y = extendTree x y"])
  check "all three callback choices agree"
    (agree byClauses byCase && agree byCase byArgument) ""

  -- Each fold passes its callback unchanged. Increasing depths across
  -- sibling calls must not count as growth along a recursive path.
  let flipped n = concat (replicate n "(flip ") ++ "trimTree" ++ replicate n ')'
      folds ns = compileStep ("[" ++ intercalate ","
        ["foldl " ++ flipped n ++ " s (forest i)" | n <- ns] ++ "]")
      depths = [0..16]
  deep <- either fail pure (folds depths)
  shallow <- either fail pure (folds (map (`mod` 2) depths))
  check "fixed fold callbacks cancel in pairs" (agree deep shallow) ""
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
        provider <- parseTyped "Grow.tel" (unlines body)
        client <- parseTyped (name ++ ".tel") (unlines ("import Grow" : caller))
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
          (interp (cIR c) x == Right expected && prepare c x == expected) (show x)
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
  check "shared child counted twice" (nodeCount (fstV (prepare shared (boundary zeroV (N 3)))) == 7) ""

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
      (interp (cIR c) input == Right expected && prepare c input == expected) ""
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
  measured <- either fail pure $ compileInstance
    [ "step ((_,n), (s,i)) ="
    , "  let helper k decreasing k"
    , "      helper k = if k == 0 then 0 else assert (\\m -> m < 101) k + helper 0"
    , "      f k decreasing k"
    , "      f k = if k < 2 then 0 else if k < 6 then helper 100 + f (k - 1) + f (k - 1) else 0"
    , "  in (s,f n)" ]
  check "separate caller and child measures" (prove (cIR measured) == []) ""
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
        m <- parseModule "Coverage.tel" src
        (ir,_) <- elaborate pre (M.singleton "Coverage" m) "Coverage"
        pure (prove ir)
      proveFunction defs = proveSource (unlines (defs ++ ["step (_, (s,i)) = (s, f i)"]))

  -- Reconstructing a fixed-size tree from one field used to double the
  -- size bound at every iteration. Its digit cost then grew quadratically.
  let boundedRebuild name answer src = do
        c <- either fail pure (compileInstance src)
        let input n = boundary (N n) zeroV
        check name (prepare c (input 512) == pairV (N answer) zeroV) ""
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
  counterErrors <- independent "(n-1)"
  check "independent choices before decrease" (null counterErrors) (show counterErrors)
  badCounter <- independent "n"
  check "independent choices cannot justify a nondecrease" (not (null badCounter)) ""

  -- A positive right-spine length suffices even for an opaque tree.
  forM_ [ ("i < s", "s", True), ("i < s", "i + s", True)
        , ("s > 0", "s", True), ("s > 0", "i + s", True), ("i", "i + s", True)
        , ("i < s", "i", False), ("i == s", "i + s", False) ] $ \(guard,expr,expected) -> do
    errors <- proveSource ("step (_, (s,i)) = if " ++ guard ++ " then (s, ((" ++
      expr ++ ") :: (\\x -> x))) else (s,0)")
    check "nonzero tree from length facts" (null errors == expected) (show (guard,expr,errors))

  -- The full Nat coverage check splits the unknown difference and
  -- discovers that its zero spine length forces it to be the empty tree.
  -- A declared precondition requires f to pass standalone verification.
  retryErrors <- proveFunction
    [ "f xs requires 1", "f [] = 0"
    , "f (x:xs) = if x == xs then ((x - xs) :: Nat) else f xs" ]
  check "recover facts from an exhaustive match" (null retryErrors) (show retryErrors)

  -- Both leaves return 1, but one hides a failing annotation.
  nested <- proveFunction
    [ "f xs requires 1", "f [] = 0"
    , "f (x:xs) = (f xs :: (\\r -> if x then (1 :: (\\v -> 0)) else 1))" ]
  check "positive leaves with nested obligations"
    (isInfixOf "must satisfy its annotation" (show nested)) (show nested)

  -- Both calls decrease separately. Together they can exceed the caller's
  -- measure even when the verifier has no demand for either return value.
  forM_ ["f (n - 1)", "f (n - 1) + f (n - 1)"] $ \calls -> do
    errors <- proveFunction ["f n decreasing n", "f n = if n < 2 then 0 else " ++ calls]
    check "each branch decreases" (null errors) (show (calls,errors))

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
  check "immediate match agrees with direct recursion" (agree immediate directSize) ""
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
  -- One call, two paths. A spine bound would run out on the deep left child.
  forM_ [size "0" ("1 + " ++ choose), more "if isPair l then More l else More (PackFix r)"] $ \program -> do
    c <- either fail pure program
    check "one tag can carry either child" (origins c == [Just (0,[[False],[True]])]) (show (origins c))
    checkResult c (pairV (N 7) zeroV) 8
    checkResult c (N 5) 5
  -- Only the arm taking two steps establishes the second pair.
  shorter <- either fail pure (size "0" ("1 + " ++ skip))
  checkResult shorter (N 5) 3
  -- Comparable paths within one call are exclusive. Adding a separate
  -- visit to the left child still gives disjoint subtrees.
  separate <- either fail pure (size "1" ("size l + " ++ skip))
  checkResult separate (pairV (N 5) (N 2)) 6
  -- A second call can overlap either candidate. Exercise both directions.
  let leftChain = iterate (\v -> pairV v zeroV) zeroV !! 4
  forM_ [("size l",leftChain),("size (PackFix r)",N 4)] $ \(other,input) -> do
    overlap <- either fail pure (size "1" (choose ++ " + " ++ other))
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
    check "singleton fold recovers direct image" (snapshot folded == snapshot directWalk) body
    checkResult folded (N 3) 1
  emptyFold <- either fail pure (walk (foldOn "[]"))
  checkResult emptyFold (N 3) 0
  twoCalls <- either fail pure (walk (foldOn (units 2)))
  checkResult twoCalls (N 4) 16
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
  -- Use image identity instead of a machine-dependent compilation timeout.
  let expectComparison name patternTest directTest = do
        matched <- either fail pure (compileStep patternTest)
        compared <- either fail pure (compileStep directTest)
        check name (snapshot matched == snapshot compared) "literal expanded structurally"
  expectComparison "large dynamic literal"
    "(case b of 1114111 -> 1; _ -> 0)" "(if b == 1114111 then 1 else 0)"
  expectComparison "large static literal"
    "(case 1114111 of 1114111 -> 1; _ -> 0)" "1"
  let rows = unlines
        [ "choose 0 _ = 1", "choose 45 125 = 2", "choose x 0 = x"
        , "choose 45 _ = 3", "choose _ _ = 4"
        , "step ((a,b), (s,i)) = (s,choose a b)" ]
  choices <- either fail pure $ do
    m <- parseTyped "Rows.tel" rows
    (loaded,_) <- fromSources (M.singleton "Rows" m) "Rows"
    compileLoaded loaded
  forM_ [(0,0,1),(45,125,2),(45,0,45),(45,1,3),(6,0,6),(6,125,4)] $ \(a,b,r) -> do
    let x = pairV (pairV (N a) (N b)) (pairV (N a) (N b))
    check "literal row order and variable bindings"
      (prepare choices x == pairV (N a) (N r)) (show (a,b))
  -- Kernel modules have no Nat type evidence. Equal spines need not be
  -- equal trees, even if a column contains only literals and wildcards.
  rawMatch <- either fail pure $ do
    pre <- parseModule "<prelude>" ""
    m <- parseModule "Raw.tel" "step (_, (s,i)) = (s,case i of 2 -> 1; _ -> 0)"
    fst <$> elaborate pre (M.singleton "Raw" m) "Raw"
  forM_ [(N 2,1),(pairV (N 1) (N 1),0)] $ \(input,result) -> do
    let x = pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)
    check "structural numeral on raw trees"
      (interp rawMatch x == Right (pairV zeroV (N result))) (show input)

  section "sharing failed pattern matches"
  -- A miss anywhere in the first pattern should reach just one copy of
  -- the second recursive call. The catch-all still needs the original tree.
  shared <- either fail pure $ do
    m <- parseModule "Shared.tel" (unlines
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
      argument = pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)
      answer = prepare second argument
  check "plain list prefix keeps its direct tests"
    (answer == pairV zeroV (pairV (N 1) zeroV)) (show answer)

  section "typed entry points"
  counter <- compileFile "examples/surface/CheckedCounter.tel" >>= either fail pure
  manual <- either fail pure $ do
    m <- parseTyped "Manual.tel"
      "step (_, (s,i)) = let n = readNat 0 s + readNat 0 i in (n,n)"
    (loaded,_) <- fromSources (M.singleton "Manual" m) "Manual"
    compileLoaded loaded
  check "numeric adapter behavior" (agree counter manual) "adapter changed result"
  stats <- compileFile "examples/surface/Stats.tel" >>= either fail pure
  let saved count total = listV [N count, N total]
      malformed = pairV (N 1) zeroV
      resume state input next output = do
        let arg = pairV (pairV (N (nodeCount state)) (N (nodeCount input))) (pairV state input)
            expected = pairV next (N output)
        check "typed resume" (prepare stats arg == expected &&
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
        m <- parseTyped "Tree.tel" (unlines
          [decl, tip, join, leaf, fork,
           "step (_, (s,i)) = (s, total (join (tip (readNat 0 i)) (tip 1)))"])
        (loaded,_) <- fromSources (M.singleton "Tree" m) "Tree"
        let defs = modDefs (ldModules loaded M.! "Tree")
        when (any (elem "@packFix" . fvDef) defs) (Left "saturated PackFix survived type checking")
        snapshot <$> compileLoaded loaded
      direct = treeStep "data Tree = Leaf Nat | Node Tree Tree"
        "tip n = Leaf n" "join x y = Node x y"
        "total (Leaf n) = n" "total (Node l r) = total l + total r"
      fixed = treeStep "data Bin r = Leaf Nat | Node r r"
        "tip :: Nat -> Fix Bin\ntip n = PackFix (Leaf n)" "join x y = PackFix (Node x y)"
        "total (PackFix (Leaf n)) = n" "total (PackFix (Node l r)) = total l + total r"
  case (direct,fixed) of
    (Right a,Right b) -> check "PackFix erasure" (a == b) "fixed point changed image"
    (Left e,_) -> check "direct tree" False e
    (_,Left e) -> check "fixed tree" False e

  section "derived tree layers"
  (folds,_) <- loadTyped "examples/surface/TreeFolds.tel" >>= either fail pure
  let foldStep f xs = do
        client <- parseTyped "Client.tel" (unlines
          ["import Recursion", "import LayeredTree", "import TreeFolds",
           "step (_, (s,i)) = (s, " ++ f ++ " (" ++ xs ++ " (forest i)))"])
        (loaded,_) <- fromSources (M.insert "Client" client (ldSources folds)) "Client"
        compileLoaded loaded
  namedStep <- either fail pure (foldStep "total" "tree")
  fixedStep <- either fail pure (foldStep "explicit" "fixedTree")
  check "one algebra on two carriers" (snapshot namedStep == snapshot fixedStep) "derived layer changed image"
  plainStep <- either fail pure (foldStep "cataWith Tree.Layer.functor Tree.project add" "tree")
  check "static reader" (snapshot namedStep == snapshot plainStep) "reader changed image"
  pairedStep <- either fail pure (foldStep "cata Tree.iso add" "tree")
  check "static pair" (agree namedStep pairedStep) "parent projection changed result"

  section "surface programs (test/cases, examples)"
  -- capitalized files are modules that the cases import
  cases <- sort . filter (\f -> ".tel" `isSuffixOf` f && take 1 f >= "a")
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
        let execute = prepare c
            loop _ [] = pure ()
            loop state ((raw,want):more) = do
              i <- either fail pure (parseVal raw)
              let x = boundary state i
                  result = execute x
              check (file ++ " on " ++ raw) (showVal (sndV result) == want && interp (cIR c) x == Right result)
                ("got " ++ showVal result ++ ", expected output " ++ want)
              loop (fstV result) more
        loop zeroV (zip inputs outputs)
        when (file == "ok_match_retry.tel") $ do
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
        -- differential test on random inputs: the compiled term against a
        -- direct interpreter that also checks every obligation as it runs
        let rounds :: Int -> Val -> Gen -> IO ()
            rounds 0 _ _ = pure ()
            rounds k s g = do
              let (i, g') = genInput g
                  x = pairV (pairV (natV (nodeCount s)) (natV (nodeCount i))) (pairV s i)
                  got = prepare c x
              case interp (cIR c) x of
                Left e -> check (file ++ " on " ++ showVal i) False e
                Right want -> check (file ++ " on " ++ showVal i ++ " in state " ++ showVal s)
                                    (got == want) ("compiled " ++ showVal got ++ ", interpreted " ++ showVal want)
              -- now and then start again from the initial state
              let (z, g'') = pick 5 g'
              rounds (k - 1) (if z == 0 then zeroV else fstV got) g''
        rounds 60 zeroV (Gen (fromIntegral (length src)))
  examples <- sort . filter (".tel" `isSuffixOf`) <$> listDirectory "examples"
  forM_ examples $ \file -> do
    r <- compileFile ("examples/" ++ file)
    check ("examples/" ++ file) (either (const False) (const True) r) (either id (const "") r)
  putStrLn ("   " ++ show (length cases) ++ " cases, " ++ show (length examples) ++ " examples")

  n <- readIORef failures
  if n == 0 then putStrLn "all tests passed" else do
    putStrLn (show n ++ " failures")
    exitFailure

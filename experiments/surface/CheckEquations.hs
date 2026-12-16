-- runghc -Wno-x-partial -isrc -iexperiments/surface experiments/surface/CheckEquations.hs
module Main where

import Control.Monad (forM_,unless,void,when)
import Data.List (intercalate,isInfixOf)
import qualified Data.Map.Strict as M
import Data.Maybe (isNothing)
import EquationStudy
import StudyTerms
import Surface.Compile
import Surface.Parser
import Surface.Prelude (preludeSource)
import Surface.Syntax
import qualified Surface.Typed.Environment as Env
import qualified Surface.Typed.Equation as Q
import Surface.Typed.Types (run)

checked :: Either String a -> IO a
checked = either fail pure

verify :: String -> [Rule] -> Goal -> IO Proof
verify label rs goal = do
  p <- maybe (fail ("no proof for " ++ label)) pure (search 512 rs goal)
  unless (replay rs goal p) (fail ("invalid certificate for " ++ label))
  putStrLn (label ++ " via " ++ intercalate ", " (uses p) ++ " (" ++ show (probes p) ++ " probes)")
  pure p

miss :: String -> [Rule] -> Goal -> IO ()
miss label rs g = unless (isNothing (search 512 rs g)) (fail ("unexpected proof of " ++ label))

refuse :: String -> Either String a -> IO ()
refuse reason r = case r of
  Left e | reason `isInfixOf` e -> putStrLn ("refused: " ++ reason)
         | otherwise -> fail e
  Right _ -> fail ("expected rejection with " ++ reason)

unique :: String -> [a] -> IO a
unique _ [x] = pure x
unique label _ = fail ("missing or ambiguous " ++ label)

-- The two reductions in the checker depend on these exact definitions.
checkPrelude :: [Def] -> IO ()
checkPrelude defs = do
  let clauses n = concat [defClauses d | d <- defs,defName d == n,Nothing <- [defHeader d]]
  case (clauses "id",clauses "compose") of
    ([Clause _ [PVar _ x] (EVar _ y)],
     [Clause _ [PVar _ f,PVar _ g,PVar _ a] (EApp (EVar _ h) (EApp (EVar _ k) (EVar _ b)))])
      | x == y, [f,g,a] == [h,k,b] -> pure ()
    _ -> fail "the definitional reduction rules need updating"

main :: IO ()
main = do
  let readSource path = readFile ("experiments/surface/" ++ path) >>= checked . parseTyped path
      program path = loadProgram ("experiments/surface/" ++ path) >>= checked
      named n = filter (\(Equation _ l _ _ _) -> n == l)
      label (Equation _ n _ _ _) = n
  pre <- checked (parseTyped "Prelude" preludeSource)
  checkPrelude (modDefs (typedBody pre))
  algs <- checked $ run $ do
    env <- Env.standard
    Q.declareAll "Prelude" (Env.domains env) M.empty (interfaces pre)
  let selected names = [(i,a) | (i@(InterfaceDecl _ n _ _ _ _),a) <- zip (interfaces pre) algs,
                                n `elem` names]
      axioms names = concat [ls | (InterfaceDecl _ _ _ _ _ ls,_) <- selected names]
      methodsOf name = [(m,t) | (_,alg) <- selected [name],(_,m,t) <- Q.methods alg]
      ms = methodsOf "Applicative"
      scalar = methodsOf "Monoid"
      maps = axioms ["Functor"]
      monoids = axioms ["Semigroup","UnitalMagma"]
      inputs = [Input ("w" ++ show i) i | i <- [0..]]
      rulesFor available ws eqs = checked (sequence [rule available w eq | w <- ws,eq <- eqs])
      compile src = parseTyped "Probe" src >>= \m -> fromSources (M.singleton "Probe" m) "Probe"
  unless (map length [maps,monoids] == [2,3]) (fail "unexpected prelude laws")
  ops <- program "composition/Operations.surface"
  narrow <- program "equations/Narrow.surface"
  let fields program owner pairs = [(m,d) | (m,n) <- pairs,d <- modDefs (ldModules program M.! owner),
                                    defName d == "@" ++ owner ++ "." ++ n]
      methods = fields ops "Operations"
      nested a b = Build (methods [("fmap","nestedMap"),("pure","nestedPure"),("liftA2","nestedLift")]) [a,b]
      opposite = Build (methods [("empty","oppositeEmpty"),("combine","oppositeCombine")]) [head inputs]
      bad = Build (fields narrow "Narrow" [("fmap","unchanged")]) [head inputs]
      shape n = Layers [0..n-1]
  -- Only the two extra hypotheses are experimental. Neither point-free
  -- equation from the earlier study is supplied to this checker.
  study <- equations <$> readSource "composition/Constructor.laws"
  let extra = filter (\e -> label e `elem` ["naturality","homomorphism"]) study
  unless (length extra == 2) (fail "unexpected additional hypotheses")
  forM_ [2,3,6,12] $ \depth -> do
    let ws = take depth inputs
        target = foldr1 nested ws
        names = [name | Input name _ <- ws]
        nest = foldr (\w x -> "fmap " ++ w ++ " (" ++ x ++ ")")
        fusion xs ys = "law fused " ++ unwords xs ++ " p q = compose (" ++ nest "q" names ++
          ") (" ++ nest "p" ys ++ ") === " ++ nest "compose q p" names
    -- Exercise the compiler's actual elaboration at the same depths,
    -- changing only the innermost implementation in the negative case.
    void $ checked $ compile $ unlines
      ["law unchanged " ++ unwords names ++ " = " ++ nest "id" names ++ " === id",fusion names names]
    refuse "cannot prove mapping equation" (compile (fusion ("other":names) (init names ++ ["other"])))
    forM_ (maps ++ extra) $ \eq -> do
      goal <- checked (obligation ms (shape depth) target eq)
      rs <- rulesFor ms ws [eq]
      let title = show depth ++ " layers " ++ label eq
      p <- verify title rs goal
      unless (length (uses p) == depth) (fail ("unexpected law use in " ++ title))
      when (label eq == "identity" && replay rs goal (Use L "w0.identity" Same Same))
        (fail "skipped the proof that the inner callback is identity")
      forM_ [0..depth-1] $ \i -> do
        let missing = take i rs ++ drop (i+1) rs
        when (replay missing goal p) (fail "certificate survived missing evidence")
        miss title missing goal
      when (depth == 2 && label eq `elem` map label maps) $ do
        baseline <- checked (prove ms [(w,maps) | w <- ws] target eq)
        putStrLn ("  direct first-order baseline: " ++ show baseline)
      when (depth == 2 && label eq `elem` map label extra) $ do
        supplied <- rulesFor ms ws maps
        miss "invented applicative law" supplied goal
      when (label eq == "composition") $ do
        Equal l r <- checked (run (encode Goal ms target eq))
        let size (Q.V _) = 1 :: Int
            size (Q.Op _ ts) = 1 + sum (map size ts)
        putStrLn ("  largest side: " ++ show (max (nodes (fst goal)) (nodes (snd goal))) ++
                  " syntax nodes, " ++ show (max (size l) (size r)) ++ " with explicit type trees")
  rs <- rulesFor scalar [head inputs] monoids
  forM_ monoids $ \eq -> do
    goal <- checked (obligation scalar (Carrier 0) opposite eq)
    void (verify ("opposite " ++ label eq) rs goal)
  composition <- unique "composition" (named "composition" maps)
  -- A well-typed function can have the wrong signature for the method.
  -- Expansion before fixing the law erases the distinction between a and c.
  shortcut <- checked (prove ms [] bad composition)
  unless shortcut (fail "expected the expansion-first control to collapse")
  refuse "cannot unify" (obligation ms (Layers [0]) bad composition)
  invalid <- checked (parseTyped "NarrowBuilder" (unlines
    ["data Example f a = Example (f a)",
     "build :: Functor f -> Functor (Example f)",
     "build m = implementation","  fmap h xs = xs"]))
  refuse "cannot unify" (fromSources (M.singleton "NarrowBuilder" invalid) "NarrowBuilder")

  cases <- readSource "equations/Examples.laws"
  let examples = equations cases
      m = Input "m" 0
      n = Input "n" 0
      one = [("m",m)]
      both = one ++ [("n",n)]
      example title = unique title (named title examples)
      get available ws title = example title >>= checked . client available ws
      production name = do
        eq <- example name
        pure (fromSources (M.singleton "Probe" cases {equations = [eq]}) "Probe")
  forM_ ["twoUnits","twoSteps","callback","mapIdentity","mapComposition","guarded"] $ \name ->
    production name >>= void . checked
  forM_ ["wrongUnit","wrongOwner","captured","crossMaps"] $ \name ->
    production name >>= refuse "cannot prove"
  refuse "cannot prove equation" (compile (unlines
    ["interface Choice a where","  pick :: a -> a -> a",
     "  law diag x y requires x === y = pick x y === y",
     "law wrong m x = pick m x === id"]))
  mono <- rulesFor scalar [m,n] monoids
  forM_ ["twoUnits","twoSteps"] $ \name -> get scalar both name >>= void . verify name mono
  forM_ ["wrongUnit","wrongOwner"] $ \name -> get scalar both name >>= miss name mono
  get scalar one "callback" >>= void . verify "partial combine" mono
  leftOnly <- rulesFor scalar [m] (named "left" monoids)
  get scalar both "twoUnits" >>= void . verify "only m.left is needed" leftOnly
  get scalar both "twoSteps" >>= miss "missing n.right" leftOnly
  fun <- rulesFor ms [m,n] maps
  forM_ ["mapIdentity","mapComposition"] $ \name -> do
    goal <- get ms one name
    p <- verify name fun goal
    when (replay fun goal Same || replay fun goal (Point Same)) (fail "forged certificate")
    miss name (drop (length maps) fun) goal
    unless (isNothing (search 0 fun goal)) (fail "exhausted search succeeded")
    unless (probes p > 0) (fail "missing pointwise proof")
  get ms both "crossMaps" >>= miss "interchanged evidence" fun
  idem <- readFile "lib/Algebra.surface" >>= checked . parseTyped "Algebra"
  law <- unique "idempotent" [e | InterfaceDecl _ "IdempotentMagma" _ _ _ ls <- interfaces idem,e <- ls]
  band <- rulesFor scalar [m] [law]
  diagonal <- get scalar one "diagonal" >>= verify "diagonal" band
  captured <- get scalar one "captured"
  miss "a single point is insufficient" band captured
  when (replay band captured (Point diagonal)) (fail "captured the fresh argument")
  example "twoUnits" >>= refuse "cannot unify" . client scalar (one ++ [("n",Input "n" 1)])
  example "guarded" >>= refuse "unconditional" . client scalar one
  putStrLn "Every certificate replayed. Missing evidence, mixed witnesses, capture and forgery checks passed."

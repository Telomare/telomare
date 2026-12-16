-- Isolate one exact comparison per host step. Generate only well-formed
-- inputs here. CheckEquality.hs also tests the boundary validators.
module Main where

import Control.Monad (forM, forM_, unless)
import Core.Cost
import Core.Value
import qualified Data.IntMap.Strict as IM
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import Numeric.Natural (Natural)
import Surface.Compile
import Surface.IR
import Surface.Interp (interp)
import Surface.Parser (parseTyped,TypedModule(..))
import Surface.Syntax

compileWith :: String -> [String] -> IO (Either String Compiled)
compileWith name definitions = do
  loaded <- loadProgram ("experiments/surface/" ++ name ++ ".surface") >>= either fail pure
  pure $ do
    trial <- parseTyped "Trial.surface" (unlines definitions)
    let replace src =
          let m = typedBody src
              defs = filter ((/= "step") . defName) (modDefs m) ++ modDefs (typedBody trial)
          in src {typedBody = m {modDefs = defs}}
    (program,_) <- fromSources (M.adjust replace name (ldSources loaded)) name
    compileLoaded program

compileTrial :: String -> String -> IO Compiled
compileTrial name comparison = do
  loaded <- loadProgram ("experiments/surface/" ++ name ++ ".surface") >>= either fail pure
  trialDef <- either fail pure (parseTyped "Trial.surface" ("trialComparison x y = " ++ comparison ++ " x y"))
  let addTrial src =
        let m = typedBody src
        in src {typedBody = m {modDefs = modDefs (typedBody trialDef) ++ modDefs m}}
  (program,_) <- either fail pure (fromSources (M.adjust addTrial name (ldSources loaded)) name)
  -- Measure just the comparison on known well-formed layers. The CLI
  -- study separately exercises the decoders on the host wire format.
  let p = noPos
      pat = PPair PWild (PPair (PVar p "s") (PPair (PVar p "x") (PVar p "y")))
      call = foldl EApp (EVar p ("@" ++ name ++ ".trialComparison")) [EVar p "x",EVar p "y"]
      body = EPair (EVar p "s") call
      entry = Def "step" p [Clause p [pat] body,Clause p [PWild] (EPair (ENat 0) (ENat 0))] Nothing Nothing
      replace m = m {modDefs = entry : filter ((/= "step") . defName) (modDefs m)}
  compiled <- either fail pure (compileLoaded program {ldModules = M.adjust replace name (ldModules program)})
  let warnings = filter (not . isInfixOf "defined but never used") (cWarnings compiled)
  unless (null warnings) (fail (show warnings))
  pure compiled

-- Reusing a real child changes the fuel class. Passing the unchanged
-- parameter as both arguments loses structural descent altogether.
checkFuel :: IO ()
checkFuel = do
  let probe body = compileWith "Descent"
        [ "visit _ call (R (l,(x,r))) p = " ++ body
        , "visit _ _ _ p = p"
        , "step (_, (s,i)) = (s, descend (structure Tree) visit (fromMaybe Leaf (decodeTree i)) 0)" ]
  twice <- probe "call l p + call l p" >>= either fail pure
  unless (any (isInfixOf "exponential") (cWarnings twice))
    (fail "expected a warning for repeated descent")
  bad <- probe "call p p"
  case bad of
    Left msg | "abstract" `isInfixOf` msg -> pure ()
    _ -> fail "expected to reject an unchanged partner"
  putStrLn "Repeated child required exponential fuel. Unchanged partner rejected."

-- Inspect the residual calls, including calls inside the right arm of &&.
instructions :: Block -> [Rhs]
instructions (Block ss _) = concatMap visit ss
  where
    visit (SLet _ (RIf _ a b)) = instructions a ++ instructions b
    visit (SLet _ rhs) = [rhs]
    visit _ = []

checkOrigins :: Compiled -> IO ()
checkOrigins c = case filter ((== "descendLayer") . instName) (IM.elems (progInsts (cErased c))) of
  [f] -> do
    let code = instructions (instBody f)
        calls = [os | RCall i _ os _ <- code, i == instId f]
        pairs = [() | RPair _ _ <- code]
    case calls of
      [[Just (0,l),_],[Just (0,r),_]]
        | disjoint l r -> do
            putStrLn ("Two disjoint recursive calls, residual pairs: " ++ show (length pairs))
            checkExit (cErased c) f r
      _ -> fail ("lost first-argument descent: " ++ show calls)
  _ -> fail "expected one specialized descent driver"
  where
    disjoint l r = or (zipWith (/=) l r)

-- Insert failures into a separate copy of the erased IR. A root mismatch
-- must skip both calls. A failed left comparison must skip the right call.
-- Equal trees must actually hit the instrumented sites.
checkExit :: Program -> Inst -> Path -> IO ()
checkExit prog f right = do
  let x = perfect 3 Nothing
      check trap path = do
        let rewrite (Block ss a) = Block (map visit ss) a
            visit (SLet v (RIf c l r)) = SLet v (RIf c (rewrite l) (rewrite r))
            visit (SLet _ (RCall i _ (Just (0,p):_) _))
              | i == instId f && trap p = SFail (Oblig noPos "entered child")
            visit s = s
            marked = f { instBody = rewrite (instBody f) }
            runOn y = interp prog { progInsts = IM.insert (instId f) marked (progInsts prog) }
                        (boundary x y)
        unless (runOn (perfect 3 (Just path)) == Right (pairV zeroV zeroV))
          (fail "unexpected child visit after mismatch")
        case runOn x of
          Left msg | "entered child" `isInfixOf` msg -> pure ()
          _ -> fail "missed positive control"
  check (const True) []
  check (== right) [False]
  putStrLn "Root and left-child mismatches skipped the remaining calls."

-- A perfect tree with one optional differing label at the given path.
perfect :: Int -> Maybe [Bool] -> Val
perfect 0 _ = N 1
perfect n path =
  let sub side = perfect (n-1) (case path of
        Just (b:bs) | b == side -> Just bs
        _ -> Nothing)
      label = if path == Just [] then N 0 else N 1
  in pairV (N 1) (pairV (sub False) (pairV label (sub True)))

boundary :: Val -> Val -> Val
boundary x y =
  let input = pairV x y
  in pairV (pairV zeroV (N (nodeCount input))) (pairV zeroV input)

trial :: Compiled -> Val -> Val -> IO Natural
trial c x y = do
  let (answer,cost) = measureFresh Reference (cStep c) (boundary x y)
  unless (answer == pairV zeroV (if x == y then N 1 else N 0)) (fail "wrong result")
  pure (costTime cost)

main :: IO ()
main = do
  checkFuel
  folds <- compileTrial "Equality" "compareBy count (matchAt equalNat)"
  direct <- compileTrial "Equality" "direct equalNat"
  derived <- compileTrial "Descent" "derived equalNat"
  checkOrigins derived
  putStrLn "depth,case,folds,direct,derived"
  forM_ [1,3,5] $ \d -> do
    let x = perfect d Nothing
        path b = Just (replicate (d-1) b)
    forM_ [("root",Just []),("leftmost",path False),("rightmost",path True),("same",Nothing)] $
      \(label,p) -> do
        times <- forM [folds,direct,derived] $ \c -> trial c x (perfect d p)
        putStrLn (show d ++ "," ++ label ++ concatMap ((',':) . show) times)

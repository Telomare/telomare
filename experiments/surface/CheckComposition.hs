-- A study of typed application as input to the existing equation solver.
-- No new evidence is installed in the compiler.
module Main where

import Control.Monad (forM_,unless,when)
import Core.Eval (evalWith)
import Core.Report (predictionModel,schema)
import Core.Value
import Data.List (isInfixOf)
import qualified Data.Map.Strict as M
import Surface.Compile
import Surface.Parser
import Surface.Prelude (preludeSource)
import Surface.Syntax
import StudyTerms
import qualified Surface.Typed.Environment as Env
import qualified Surface.Typed.Equation as Q
import Surface.Typed.Types

study :: String -> FilePath
study = ("experiments/surface/composition/" ++)

-- The runnable client and counterexample go through the ordinary compiler.
execute :: String -> (Integer -> Val) -> IO ()
execute file expected = do
  c <- compileFile (study (file ++ ".surface")) >>= either fail pure
  when (file == "Client") $ do
    direct <- compileFile (study "Direct.surface") >>= either fail pure
    -- The predictor is determined by these three inputs. Compare them
    -- before expanding either cost program in the interpreted driver.
    let inputs x = (cStep x,predictionModel (cPredictor x),schema (cPredictor x))
    unless (inputs c == inputs direct) (fail "packaging changed the core or predictor inputs")
    putStrLn "direct and packaged maps have identical core and predictor inputs"
  forM_ [0..7] $ \n -> do
    let x = natV (fromInteger n)
        request = pairV (pairV zeroV (natV (nodeCount x))) (pairV zeroV x)
    unless (sndV (evalWith True (cStep c) request) == expected n)
      (fail (file ++ " failed at " ++ show n))
  putStrLn (file ++ " passed eight inputs")

main :: IO ()
main = do
  let checked :: Either String a -> IO a
      checked = either fail pure
      readModule path = readFile (study path) >>= checked . parseTyped path
      refuse reason source = case fromSources (M.singleton "Probe" source) "Probe" of
        Left e | reason `isInfixOf` e -> putStrLn ("compiler boundary: " ++ reason)
               | otherwise -> fail e
        Right _ -> fail ("update the study, compiler now accepts " ++ reason)
  wrapper <- readModule "Compose.surface"
  _ <- checked (fromSources (M.singleton "Probe" wrapper) "Probe")
  let reverseLayers (Implementation p n [(l,t),(r,u)] i c methods) =
        Implementation p n [(r,t),(l,u)] i c methods
      reverseLayers impl = impl
  refuse "cannot unify" wrapper {implementations = map reverseLayers (implementations wrapper)}
  forward <- checked (parseTyped "Probe" (unlines
    ["forward :: Functor f -> Functor f","forward m = implementation","  fmap = fmap m"]))
  _ <- checked (fromSources (M.singleton "Probe" forward) "Probe")
  loaded <- loadProgram (study "Operations.surface") >>= checked
  putStrLn "constructor builders and independent payload proofs passed"
  swapped <- checked (parseTyped "Probe" (unlines
    ["swapMap :: Functor f -> (a -> b) -> (f a,f a) -> (f b,f b)",
     "swapMap m h (x,y) = (fmap m h y,fmap m h x)",
     "law unchanged m x y = swapMap m id (x,y) === (x,y)"]))
  refuse "different symbolic results" swapped
  prelude <- checked (parseTyped "Prelude" preludeSource)
  algs <- checked $ run $ do
    env <- Env.standard
    Q.declareAll "Prelude" (Env.domains env) M.empty (interfaces prelude)
  let declared = zip (interfaces prelude) algs
      ms = [(m,t) | (InterfaceDecl _ n _ _ _ _,alg) <- declared,
                     n `elem` ["Applicative","Monoid"],(_,m,t) <- Q.methods alg]
      monoidLaws = concat [ls | InterfaceDecl _ n _ _ _ ls <- interfaces prelude,
                               n `elem` ["Semigroup","UnitalMagma","Monoid"]]
      ops = modDefs (ldModules loaded M.! "Operations")
      fields pairs = [(m,d) | (m,n) <- pairs,d <- ops,defName d == "@Operations." ++ n]
      nested = Build (fields [("fmap","nestedMap"),("pure","nestedPure"),("liftA2","nestedLift")])
      opposite = Build (fields [("empty","oppositeEmpty"),("combine","oppositeCombine")])
      outer = Input "outer" 0
      inner = Input "inner" 1
      third = Input "third" 2
      other = Input "other" 0
      test label expected assumptions target eq@(Equation _ name _ _ _) = do
        ok <- checked (prove ms assumptions target eq)
        unless (ok == expected) (fail (label ++ ": unexpected result for " ++ name))
        putStrLn (label ++ " " ++ name ++ if ok then " proved" else " unavailable")
      keeps labels = filter (\(Equation _ n _ _ _) -> n `elem` labels)
  ls <- equations <$> readModule "Constructor.laws"
  let mapping = keeps ["identity","composition"] ls
      extra = keeps ["naturality","homomorphism"] ls
      both = nested [outer,inner]
      assume ws = [(w,ls) | w <- ws]
  unless (map length [mapping,extra,monoidLaws] == [2,2,3]) (fail "unexpected law set")
  forM_ mapping $ \eq@(Equation _ name _ _ _) -> do
    test "two layers" True [(outer,mapping),(inner,mapping)] both eq
    let without = filter (\(Equation _ n _ _ _) -> n /= name) mapping
    test "missing inner law" False [(outer,mapping),(inner,without)] both eq
    test "missing outer law" False [(outer,without),(inner,mapping)] both eq
    test "wrong witness at same type" False [(other,mapping),(inner,mapping)] both eq
  forM_ extra $ \eq@(Equation _ name _ _ _) -> do
    test "installed mapping laws" False [(outer,mapping),(inner,mapping)] both eq
    test "only outer strengthened" False [(outer,ls),(inner,mapping)] both eq
    test "only inner strengthened" False [(outer,mapping),(inner,ls)] both eq
    test "both strengthened" True (assume [outer,inner]) both eq
    test "only this law" True [(outer,[eq]),(inner,[eq])] both eq
    let rest = filter (\(Equation _ n _ _ _) -> n /= name) ls
    test "all other laws" False [(outer,rest),(inner,rest)] both eq
  invalid <- checked (parseTyped "Probe" "law invalid = fmap id === pure")
  case run (mapM (encode Schema ms outer) (equations invalid)) of
    Left e | "infinite type" `isInfixOf` e -> putStrLn "ill-typed schema rejected"
           | otherwise -> fail e
    Right _ -> fail "ill-typed schema passed"
  forM_ (mapping ++ extra) $ test "three layers" True (assume [outer,inner,third])
    (nested [outer,nested [inner,third]])
  forM_ monoidLaws $ test "opposite monoid" True [(outer,monoidLaws)] (opposite [outer])

  execute "Client" $ \n -> let result = listV [natV (fromInteger n+1),natV 4]
                           in pairV result result
  execute "Counterexample" $ \n -> pairV zeroV (natV (fromInteger n+1))
  let rows = listV . map (listV . map natV)
  execute "Interchange" $ \_ ->
    pairV (rows [[1,2],[4,2],[1,3],[4,3]]) (rows [[1,2],[1,3],[4,2],[4,3]])

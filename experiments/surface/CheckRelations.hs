-- The selector test from section 7 of surface-calculus.md. A finite
-- check after lowering, independent of any equality on the opaque field.
import Control.Monad (forM_, unless)
import Core.Eval (evalWith)
import Core.Value
import qualified Data.Map as Map
import Families (Source(..), handler, source)
import Surface.Compile
import SyntaxStudy (checked, failure, studyPrelude)
import Unify (Ty(..), run, unify, (~>))

abstract :: Source -> Either String ()
abstract src = run $ do
  let a = Rigid 0
  handler src "pick" >>= unify (a ~> a ~> a)

lower :: Source -> IO (Val -> Val -> Val)
lower (Source body _) = do
  prelude <- checked studyPrelude
  let program = Loaded prelude (Map.singleton "Selector" body) "Selector"
  compiled <- checked (compileLoaded program)
  let step = evalWith True (cStep compiled)
  pure $ \x y -> sndV (step (pairV (pairV (N (nodeCount x)) (N (nodeCount y))) (pairV x y)))

main :: IO ()
main = do
  let selector def = source "Selector" (unlines
        [def,"step (_, (x,y)) = (0,pick x y)","step _ = (0,0)"])
      layer xs = zeroV : [pairV x y | x <- xs, y <- xs]
      values = layer (layer (layer [zeroV]))
      test op =
        -- For each x,y use exactly the relation {(False,x),(True,y)}.
        let answer = op zeroV (N 1)
            related x y = elem (answer,op x y) [(zeroV,x),(N 1,y)]
        in and [related x y | x <- values,y <- values]
  forM_ ["x","y","if False then x else y","let saved = x in if True then saved else y"] $ \body -> do
    src <- selector ("pick x y = " ++ body)
    checked (abstract src)
    op <- lower src
    let ok = test op
    unless ok (fail ("representation-dependent selection in " ++ body))
  -- This compiles in the original untyped language. The proposed
  -- signature rejects it, and the relational test finds a witness.
  inspect <- selector "pick x y = if x then x else y"
  failure ["cannot unify"] (abstract inspect)
  op <- lower inspect
  let ok = test op
  unless (not ok) (fail "representation test failed to distinguish a raw branch")
  selector "pick (x,y) z = x" >>= failure ["cannot unify"] . abstract
  putStrLn ("Four abstract selectors preserved all " ++ show (length values ^ (2 :: Int)) ++ " test relations.")

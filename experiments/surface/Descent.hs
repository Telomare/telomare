-- Check a structural step before choosing its implementation of recursion.
module Descent (checkDescent) where

import Control.Monad (unless)
import Families
import Scope
import Unify

-- A, P and B belong to the outer context. C is local to the step.
descend :: Ty -> Ty -> Ty -> Ty -> Infer Ty -> Infer Ty
descend tree field p b step = signature <$> hide (\scope -> do
  let c = domainOf scope
      call = c ~> p ~> b
  step >>= unify ((c ~> tree) ~> call ~> treeIndex field c ~> p ~> b)
  pure (simple (tree ~> p ~> b)))

-- The declaration supplies mapLayer and withLayer. Each use of the
-- operation on a layer instantiates the field and child domains afresh.
comparison :: Source -> Source -> Ty -> Ty -> Infer Ty
comparison tree m t a = do
  k <- inferFamily (library m ("agree","both","choice","ignoreName"))
  unless (k == (index ~> index ~> bool)) (reject "unexpected comparison family")
  let layer = specialize k <$> description tree "treeLayer"
      inject pick = do
        x <- fresh
        y <- fresh
        pure (pick x y ~> plus x y)
      mapping = do
        x <- fresh
        y <- fresh
        pure ((x ~> y) ~> treeIndex a x ~> treeIndex a y)
      withLayer = (treeIndex a t ~> bool) ~> t ~> bool
      env = [ ("compareLayer",layer), ("mapLayer",mapping)
            , ("L",inject const), ("R",inject (flip const))
            , ("children",handler m "children"), ("agree",handler m "agree") ]
      client = [ ("withLayer",pure withLayer)
               , ("compareLayers",handlerIn env m "compareLayers") ]
  atNode <- handlerIn client m "compareAt"
  apply atNode (a ~> a ~> bool)

checkDescent :: Source -> IO ()
checkDescent tree = do
  src <- readFile "experiments/surface/Descent.surface"
  m <- source "<heterogeneous comparison>" $ unlines
    (["children call (L child) (R partner) = call child partner","children _ _ _ = False"] ++
     takeWhile (/= "compareLayers eq call left right =") (lines src) ++
     ["compareLayers eq call left right ="
     ,"  let a = mapLayer L left"
     ,"      b = mapLayer R right"
     ,"  in compareLayer eq agree a b && compareLayer agree (children call) a b"])
  let a = Atom "A"
      t = Atom "Tree A"
      trial p b step = run (descend t a p b step)
  expect "derived descent" (t ~> t ~> bool) $
    trial t bool (comparison tree m t a)
  putStrLn "Derived comparison : Tree A → Tree A → Bool given A → A → Bool"
  insertion <- load "experiments/surface/Insertion.surface"
  let treeNat = Atom "Tree Nat"
      constructors = [ ("Leaf",pure treeNat)
                     , ("Node",pure (treeNat ~> nat ~> treeNat ~> treeNat))
                     , ("<",pure (nat ~> nat ~> bool)) ]
  expect "insertion" (treeNat ~> nat ~> treeNat) $ run $
    descend treeNat nat nat treeNat (handlerIn constructors insertion "place")
  putStrLn "Insertion step : Tree Nat → Nat → Tree Nat"
  let visit body = source "Step.surface" ("visit keep call (R (l,(x,r))) p = " ++ body ++
                                      "\nvisit _ _ (L _) p = p\n")
  reuse <- visit "keep r"
  expect "reuse a sibling" (t ~> t ~> t) $ trial t t (handler reuse "visit")
  lost <- visit "call (keep l) p"
  refuse "forgotten child" "cannot unify" $ trial t t (handler lost "visit")
  rebuild <- visit "call (node (keep l) x (keep r)) p"
  refuse "rebuilt parent" "cannot unify" $ trial t t $
    handlerIn [("node",pure (t ~> a ~> t ~> t))] rebuild "visit"
  depth <- visit "call l (p + 1)"
  expect "growing parameter" (t ~> nat ~> nat) $ trial nat nat (handler depth "visit")
  twice <- visit "call l p + call l p"
  expect "repeated descent" (t ~> nat ~> nat) $ trial nat nat (handler twice "visit")
  forPartner <- visit "call p p"
  refuse "partner as child" "cannot unify" $ trial t t (handler forPartner "visit")
  field <- visit "call x p"
  -- Even if the field happens to contain a tree, it is outside this descent.
  refuse "field as child" "cannot unify" $ run $
    descend (Atom "Tree (Tree A)") t nat nat (handler field "visit")
  root <- visit "call original p"
  refuse "captured root" "cannot unify" $ trial t t $
    handlerIn [("original",pure t)] root "visit"
  forged <- visit "call invented p"
  refuse "captured unknown" "through outer" $ run $ do
    v <- fresh
    descend t a nat nat (handlerIn [("invented",pure v)] forged "visit")

-- runghc -isrc -iexperiments/surface -Wno-x-partial experiments/surface/Infer.hs
module Main where

import Control.Monad (forM_)
import Capture (checkCaptures)
import Descent (checkDescent)
import Families
import Unify

main :: IO ()
main = do
  tree <- source "<description>" $ unlines
    [ "treeLayer unit both choice named field child ="
    , "  choice (named \"Leaf\" unit) (named \"Node\" (both child (both field child)))" ]
  render <- load "experiments/surface/RenderTree.surface"
  eq <- load "experiments/surface/Equality.surface"
  predicates <- source "<predicate>" $ unlines
    [ "always _ = True", "conjoin a b (x,y) = a x && b y"
    , "conjoin _ _ _ = False"
    , "branch a _ (L x) = a x", "branch _ b (R y) = b y"
    , "branch _ _ _ = False"
    , "ignoreName _ p = p", "allTree p = foldTree (treeLayer always conjoin branch ignoreName p id)" ]

  -- The expected shape is an oracle, never an input to description.
  let layer = description tree "treeLayer"
  case run layer of
    Right (Bin "→" (K a@(U _)) (Bin "→" (K r@(U _)) (K body)))
      | a /= r && body == treeIndex a r ->
          putStrLn "treeLayer: K A → K R → K (1 + (R × (A × R)))"
    other -> fail ("unexpected layer " ++ show other)

  list <- source "list.surface" $ unlines
    [ "listLayer u b c n item rest ="
    , "  c (n \"Nil\" u) (n \"Cons\" (b item rest))" ]
  case run (description list "listLayer") of
    Right (Bin "→" (K a@(U _)) (Bin "→" (K r@(U _)) (K body)))
      | a /= r && body == plus one (prod a r) -> pure ()
    other -> fail ("unexpected list layer " ++ show other)

  checkCaptures tree
  checkDescent tree

  let renderer = library render ("emptyText","beside","eitherText","nameText")
      counter = library eq ("zeroCount","addCounts","pickCount","ignoreName")
      matcher = library eq ("unit","both","choice","ignoreName")
      match d = d ~> d ~> work ~> work
      checkClient name lib wanted field child result = do
        k <- either fail pure (run (inferFamily lib))
        expect name wanted (Right k)
        putStrLn (name ++ " D = " ++ pretty k)
        expect (name ++ " client") result $ run $ do
          scheme <- specialize k <$> layer
          withField <- apply scheme field
          apply withField child >>= resolve
  checkClient "Render" renderer (index ~> txt) (nat ~> txt) (txt ~> txt)
    (treeIndex nat txt ~> txt)
  checkClient "Count" counter (index ~> nat) (nat ~> nat) (nat ~> nat)
    (treeIndex nat nat ~> nat)
  let t = Atom "Tree"
  checkClient "Match" matcher (match index) (match nat) (match t)
    (match (treeIndex nat t))
  let checkAll m = predicateLibrary m ("foldTree","treeLayer") "allTree"
  predicate <- either fail pure (run (checkAll predicates))
  checkClient "Predicate" predicate (index ~> bool) (nat ~> bool) (bool ~> bool)
    (treeIndex nat bool ~> bool)

  -- The same family admits variants that violate either direction of
  -- the equivalence. Check the law separately.
  let variant productBody base right child = source "variant.surface" $ unlines
        [ "u _ = " ++ base
        , "b f g (x,y) = " ++ productBody
        , "b _ _ _ = False"
        , "c f _ (L x) = f x"
        , "c _ g (R y) = " ++ right
        , "c _ _ _ = False"
        , "n _ op = op"
        , "allTree test = foldTree (treeLayer u b c n test " ++ child ++ ")" ]
      prove m = run (checkAll m >> pure bool)
  swapped <- variant "if g y then f x else False" "True" "g y" "id"
  expect "reversed conjunction" bool (prove swapped)
  shadow <- source "shadow.surface" $ unlines
    [ "id _ = True"
    , "allTree p = foldTree (treeLayer u b c n p id)" ]
  refuse "shadowed identity" "shadowed import" (prove shadow)
  forM_ [ ("disjunction","f x || g y","True","g y","id","both fails")
        , ("skip right","f x","True","g y","id","both fails")
        , ("skip left","g y","True","g y","id","both fails")
        , ("reject empty","f x && g y","False","g y","id","unit fails")
        , ("skip arm","f x && g y","True","True","id","right fails")
        , ("skip children","f x && g y","True","g y","u","child result")
        ] $ \(label,body,base,right,child,reason) -> do
    m <- variant body base right child
    expect label () (run (verify (library m ("u","b","c","n")) (index ~> bool)))
    refuse label reason (prove m)

  -- The two probes alone accept this restricted implementation. The
  -- fresh, rigid P and Q in verify stop it from masquerading as generic.
  let replace name op = map (\r@(Req label spec _) ->
        if label == name then Req label spec op else r)
      restricted = pure (binary (~> txt) prod one one)
  refuse "unit-only product" "both:" (run (inferFamily (replace "both" restricted renderer)))
  refuse "text labels in counter" "named:" $
    run (inferFamily (replace "named" (handler render "nameText") counter))

  -- A separate interface, with neither products nor sums in its indices.
  endos <- source "edits.surface" "bump x = x + 1\nsuffix x = append x \"!\"\n"
  let edits = [Req "bump" (\_ _ -> K nat) (handler endos "bump"),
               Req "suffix" (\_ _ -> K txt) (handler endos "suffix")]
  expect "edits" (index ~> index) (run (inferFamily edits))
  expect "order independence" (index ~> index) (run (inferFamily (reverse edits)))
  refuse "single index" "insufficient index variation" (run (inferFamily (take 1 edits)))
  putStrLn "Edit D = (D → D)"

  ignored <- source "constant.surface" $ unlines
    ["zero _ = 0", "discard _ _ _ = 0", "keep _ p = p"]
  let ambiguous = library ignored ("zero","discard","discard","keep")
  refuse "ambiguous family" "declare the family" (run (inferFamily ambiguous))
  forM_ [index ~> nat, nat ~> nat] $ \family ->
    expect "explicit family" () (run (verify ambiguous family))

  -- Do not infer A from a non-injective, constant operation family.
  -- A caller with no other constraints must leave it abstract.
  let constant = nat ~> nat
  expect "constant family" constant $ run $ do
    scheme <- specialize constant <$> layer
    withField <- apply scheme constant
    apply withField constant >>= resolve
  refuse "wrong result domain" "cannot unify" $ run $ do
    scheme <- specialize (index ~> txt) <$> layer
    apply scheme (nat ~> nat)
  refuse "occurs check" "cannot unify" $ run $ do
    v <- fresh
    unify v (prod one v)
    pure v
  refuse "stored code" "first-order" $ run $ do
    verify ambiguous (prod index (nat ~> nat) ~> nat)
    pure nat

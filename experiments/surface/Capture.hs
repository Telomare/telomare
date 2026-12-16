-- Exercise a static opening with the provider's representation withheld.
module Capture (checkCaptures) where

import Control.Monad (foldM, unless)
import Families
import Scope
import Surface.Syntax
import Unify

-- The context supplies z : S and merge : S -> S -> S. Infer the four
-- partially applied handlers using the same S in every fresh instantiation.
summaryFamily :: Source -> Ty -> Infer Ty
summaryFamily m s = do
  d <- definition m "summaryLayer"
  case defClauses d of
    [c@(Clause _ [PVar _ z,PVar _ merge]
       (EApp (EApp (EApp (EApp (EVar _ "treeLayer") u) b) l) n))] -> do
      lit <- literal m c
      let helpers = ["base","combine","selectArm","ignoreName"]
          env = (z,pure s) : (merge,pure (s ~> s ~> s)) :
                [(name,handler m name) | name <- helpers]
      inferFamily (algebra (expr lit env) (u,b,l,n))
    _ -> reject "expected four handlers for the tree description"

treeNat :: Ty
treeNat = Atom "Tree Nat"

identity :: Infer Ty
identity = do
  a <- fresh
  pure (a ~> a)

-- The fold's result and the identity's argument are fresh at each use.
-- Apply the parsed client to the derived layer and two abstract operations.
client :: Source -> Source -> Ty -> Ty -> Ty -> Infer Ty
client tree m family inject finish = do
  let foldType = do
        r <- fresh
        pure ((treeIndex nat r ~> r) ~> treeNat ~> r)
  f <- handlerIn [("foldTree",foldType),("id",identity)] m "total"
  layer <- specialize family <$> description tree "treeLayer"
  foldM apply f [layer,inject,finish] >>= resolve

-- Check supplies separately against the shared requirements. Only this
-- side solves for the concrete accumulator domain.
provider :: Source -> Source -> String -> Infer Ty
provider helpers site name = do
  s <- fresh
  let merge = s ~> s ~> s
      layer = (nat ~> s) ~> (s ~> s) ~> treeIndex nat s ~> s
      total = layer ~> (nat ~> s) ~> (s ~> nat) ~> treeNat ~> nat
      env = [("total",pure total),("summaryLayer",pure (s ~> merge ~> layer)),("id",identity)]
            ++ [(f,handler helpers f) | f <- ["addNat","mergePair","oneLabel","getSum"]]
  handlerIn env site name >>= unify (treeNat ~> nat)
  resolve s

checkCaptures :: Source -> IO ()
checkCaptures tree = do
  -- Supply the abstract shape operation to this inference experiment.
  src <- readFile "experiments/surface/Summary.surface"
  let before = takeWhile (/= "summaryLayer z merge field child =") (lines src)
      after = dropWhile (not . (== "total") . take 5) (lines src)
  m <- source "<captured handlers>" $ unlines (before ++
    ["summaryLayer z merge = treeLayer (base z) (combine z merge) (selectArm z) ignoreName"] ++ after)
  let inside body = signature <$> hide body
      test body = run (inside body)
      use scope = do
        let s = domainOf scope
        k <- summaryFamily m s
        unless (k == (index ~> s)) (reject ("unexpected family " ++ pretty k))
        -- Only the index changes. This covers even a public domain named D.
        unify (at k (Atom "D")) (Atom "D" ~> s)
        unify (at k txt) (txt ~> s)
        pure k
      total k scope = client tree m k (nat ~> domainOf scope) (domainOf scope ~> nat)
      public = treeNat ~> nat
  expect "hidden summary" public $ test $ \scope -> do
    k <- use scope
    simple <$> total k scope
  putStrLn "Summary D = D → S (private), total : Tree Nat → Nat"
  expect "plain accumulator" nat (run (provider m m "plain"))
  expect "counted accumulator" (prod nat nat) (run (provider m m "counted"))
  mixed <- source "mixed.surface" "mixed = total (summaryLayer 0 addNat) oneLabel getSum"
  refuse "mixed supplies" "cannot unify" (run (provider m mixed "mixed"))
  expect "public D is distinct from the index" (txt ~> Atom "D") $ run $ do
    k <- summaryFamily m (Atom "D")
    pure (at k txt)
  expect "outer scope still available" public $ test $ \outer -> do
    k <- use outer
    alias <- inside $ \_ -> pure (simple k)
    simple <$> total alias outer
  refuse "different openings" "cannot unify" $ test $ \outer -> do
    k <- use outer
    hide $ \inner -> simple <$> total k inner
  refuse "representation guess" "cannot unify" $ test $ \scope -> do
    k <- use scope
    simple <$> client tree m k (nat ~> nat) (nat ~> nat)
  refuse "exported family" "through result:" $ test $ \scope ->
    simple <$> use scope
  refuse "unfinished client" "through result:" $ test $ \scope -> do
    k <- use scope
    let s = domainOf scope
    simple <$> client tree m k (nat ~> s) (s ~> s)
  refuse "residual requirement" "result.requires.alias" $ test $ \scope -> do
    k <- use scope
    let alias = specialize k (K nat)
        needs = (simple bool) { parts = [("alias",simple alias)] }
    pure (simple public) { parts = [("requires",needs)] }
  refuse "refined result" "through result:" $ test $ \scope -> do
    u <- fresh
    unify u (List (domainOf scope))
    pure (simple (treeNat ~> AtLeast 1 u))
  refuse "private observation" "result.ensures" $ test $ \scope -> do
    let fact = Interface bool [(scope,"finish")] []
    pure (simple public) { parts = [("ensures",fact)] }
  annotated <- source "annotated.surface" "f x ensures \\y -> privateFlag\nf x = x"
  refuse "unprocessed contract" "unsupported interface" (run (handler annotated "f"))
  leak <- source "leak.surface" "result = finish x"
  refuse "captured input" "through outer" $ run $ do
    x <- fresh
    inside $ \scope -> do
      let env = [("finish",pure (domainOf scope ~> nat)),("x",pure x)]
      simple <$> handlerIn env leak "result"
  refuse "outer unknown" "through outer" $ run $ do
    x <- fresh
    inside $ \scope -> do
      y <- fresh
      unify x (List y)
      unify y (domainOf scope)
      pure (simple nat)
  expect "public solution" (List nat) $ run $ do
    x <- fresh
    _ <- inside $ \_ -> unify x (List nat) >> pure (simple bool)
    resolve x
  -- An operation captured outside the universal check cannot be made
  -- polymorphic by solving its input to the checker's arbitrary P.
  refuse "captured handler" "through outer" $ run $ do
    x <- fresh
    verify [Req "captured" (\p _ -> K p) (pure (x ~> nat))] (index ~> nat)
    pure nat

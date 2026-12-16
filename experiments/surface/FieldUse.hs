-- Local obligations for the structural interface. Count completed calls
-- on a path, preserving both the position and the role of every argument.
module FieldUse (Usage(..), usage, predicateTable, forwarding, comparisonFusion) where

import CallTrace
import Control.Monad (forM, replicateM, unless)
import Control.Monad.State.Strict (lift)
import Data.Bifunctor (first)
import Data.List (nub, sort, (\\))
import Families (Source(..), bool)
import IndexedFamily (inferIndexed)
import Induction (Proof, prove)
import PublicLaw (Law, equation)
import Surface.Syntax (Expr(..), modDefs, modData, modImports, defName)
import SyntaxStudy (Export, checkLibraryWith, checkDefinitions, call, var)
import Unify (Ty(..), (~>), run, unify)

data Usage = AtMostOnce | ExactlyOnce deriving (Eq, Show)

-- An opaque field action. Partial applications do no field work.
action :: String -> [Value] -> Value -> Value
action name (x:xs) result = Function $ \v -> do
  unless (same v x) (lift (Left ("unexpected argument to " ++ name)))
  if null xs then record name >> pure result else pure (action name xs result)
action _ [] result = result

type Select = Value -> Value -> Value -> Value -> Value

layer :: Select -> Value
layer pick = Function $ \u -> pure $ Function $ \b ->
  pure $ Function $ \c -> pure $ Function $ \n -> pure (pick u b c n)

usage :: Source -> Either String Usage
usage src = checkLibraryWith inferIndexed src >>= checkUsage src

checkUsage :: Source -> Export -> Either String Usage
checkUsage src signature@(_,k) = do
  cases <- inspect src signature
  exact <- forM cases $ \(Trial path available calls _) -> do
    case calls \\ nub calls of
      s:_ -> Left (path ++ "  calls " ++ s ++ " twice")
      [] -> pure ()
    pure (sort calls == sort available)
  unless (k /= (Index 0 ~> Index 1) || and exact) (Left "map skipped a child")
  pure (if and exact then ExactlyOnce else AtMostOnce)

-- The same observations can establish equality of two traversals,
-- independently of whether they satisfy a use bound.
data Trial = Trial String [String] [String] (Maybe Bool)

predicateArity :: Ty -> Either String Int
predicateArity k
  | k == (Index 0 ~> bool) = Right 1
  | k == (Index 0 ~> Index 1 ~> bool) = Right 2
  | otherwise = Left "expected a unary or binary predicate"

predicateTable :: Source -> Either String (String,Int,[(String,[String],Bool)])
predicateTable src = do
  signature@(name,k) <- checkLibraryWith inferIndexed src
  n <- predicateArity k
  cases <- inspect src signature
  rows <- forM cases $ \(Trial path _ calls result) -> case result of
    Just b -> Right (path,calls,b)
    Nothing -> Left "missing predicate observation"
  pure (name,n,rows)

inspect :: Source -> Export -> Either String [Trial]
inspect src (name,k) = do
  let mapping = k == (Index 0 ~> Index 1)
  arity <- if mapping then pure 1 else predicateArity k
  (env,_) <- runTrace (library src name)
  let slot s i = Mark (s ++ show i)
      args s = map (slot s) [1..arity]
      output s = Mark ("out " ++ s)
      check label pick children available inputs expected = do
        -- Repeated calls receive the same answer on the same arguments.
        let answers = if mapping then [map output children]
                      else replicateM (length children) [Bit False,Bit True]
        forM answers $ \results -> do
          let ops = zipWith (\s -> action s (args s)) children results
              path = label ++ concat [" " ++ s ++ "=" ++ show b | (s,Bit b) <- zip children results]
          first ((path ++ "  ") ++) $ do
            (got,calls) <- runTrace (invoke env name (layer pick : ops ++ inputs))
            unless (all (flip elem available) calls) (Left "called an absent child")
            result <- case got of
              _ | mapping && same got expected -> pure Nothing
                | mapping -> Left "changed field origin"
              Bit b -> pure (Just b)
              _ -> Left "expected a Boolean result"
            pure (Trial path available calls result)
      sides = ["L","R"]
      unit = Mark "unit"
      choice tags =
        let active = case nub tags of
              [s] -> [s]
              _ -> []
            inputs = zipWith (\t i -> Tag t (slot t i)) tags [1..arity]
            expected = case active of
              [s] -> Tag s (output s)
              _ -> unit
        in check ("choice " ++ concat tags) (\_ _ c _ -> c) sides active inputs expected
  -- A field in the generated description is the supplied action itself.
  -- The four remaining forms each contribute one local obligation.
  concat <$> sequence
    ([check "unit" (\u _ _ _ -> u) [] [] (replicate arity unit) unit,
      check "both" (\_ b _ _ -> b) sides sides (zipWith Pair (args "L") (args "R"))
        (Pair (output "L") (output "R")),
      check "named" (\_ _ _ n -> Function $ \f -> apply n [Mark "label",f])
        ["N"] ["N"] (args "N") (output "N")] ++ map choice (replicateM arity sides))

-- Check all three calls, including computations whose results are discarded.
forwarding :: Source -> String -> Either String ()
forwarding src@(Source m _) name = do
  let names = map defName (modDefs m)
  unless (null (modImports m) && null (modData m) && names == nub names)
    (Left "expected distinct helper equations")
  (body,types) <- checkDefinitions Nothing [] [] src
  scheme <- maybe (Left "missing adapter") Right (lookup name types)
  let a = Rigid 0
      b = Rigid 1
      c = Rigid 2
      d = Rigid 3
      signature = (c ~> d ~> bool) ~> (a ~> c) ~> (b ~> d) ~> a ~> b ~> bool
  run (scheme >>= unify signature)
  let test answer = do
        let x = Mark "x"
            y = Mark "y"
            u = Mark "f x"
            v = Mark "g y"
            args = [action "p" [u,v] answer,action "f" [x] u,action "g" [y] v,x,y]
        (result,calls) <- runTrace $ do
          env <- definitions base (modDefs body)
          invoke env name args
        unless (same answer result && sort calls == ["f","g","p"])
          (Left (name ++ " failed forwarding with calls " ++ show calls))
  mapM_ test [Bit False,Bit True]

-- A sufficient rule for just this orientation of the comparison law.
-- Check the same sources and equation as the ordinary induction proof.
comparisonFusion :: Source -> Source -> Source -> String -> Law -> Either String Proof
comparisonFusion mapper relation helpers adapter law = do
  mapExport@(transform,m) <- checkLibraryWith inferIndexed mapper
  relationExport@(compareFields,r) <- checkLibraryWith inferIndexed relation
  unless (m == (Index 0 ~> Index 1) && r == (Index 0 ~> Index 1 ~> bool))
    (Left "expected a map and a binary comparison")
  let matches (EVar _ x) (EVar _ y) = x == y
      matches (EApp f x) (EApp g y) = matches f g && matches x y
      matches _ _ = False
      wrong = Left "expected the eager-to-fused comparison equation"
  case equation law of
    (_,[p,f,g,x,y],lhs,rhs) -> do
      let mapped op arg = call transform [var op,var arg]
          eager = call compareFields [var p,mapped f x,mapped g y]
          fused = call compareFields [call adapter [var p,var f,var g],var x,var y]
      unless (matches lhs eager && matches rhs fused) wrong
    _ -> wrong
  proof <- prove [("Transform",mapper),("Equality",relation)] helpers [law]
  _ <- checkUsage mapper mapExport
  _ <- checkUsage relation relationExport
  forwarding helpers adapter
  pure proof

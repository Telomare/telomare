-- Induction on a shared description. The only built-in cases are the
-- grammar of descriptions and the first-order data and Boolean fragment.
module Induction (Proof, prove, counts, Target(..), instantiate) where

import Control.Monad (foldM, forM, unless, when)
import Data.Bifunctor (first)
import Data.List (nub)
import qualified Data.Set as Set
import Families (Source(..), Env, atIndices, bool, expr)
import IndexedFamily (inferIndexed)
import PublicLaw (Law, equation)
import PublicView (Interface, checkViewClient)
import Surface.Syntax
import Symbolic
import SyntaxStudy
import Unify

-- A derived operation has one field action, then one or more data
-- arguments. Its result is either another data value or a Boolean.
data Action = Action Int Bool
data Operation = Op String Ty Action Value
data Proof = Proof [(String,Export,Action,Module)] Module [(Law,Int)]

counts :: Proof -> [Int]
counts (Proof _ _ laws) = map snd laws

action :: (Ty -> Bool) -> Ty -> Either String Action
action input = go 0
  where
    go n (Bin "→" a b) | input a = go (n+1) b
    go n t | n > 0 && (input t || t == bool) = Right (Action n (t == bool))
    go _ _ = Left "expected a first-order action on abstract fields"

operation :: Source -> Either String Operation
operation src@(Source m _) = do
  (name,k) <- checkLibraryWith inferIndexed src
  let indexType (Index _) = True
      indexType _ = False
  signature <- action indexType k
  scope <- bindings (Just (name,src)) (Module [] [] [])
  op <- evaluate scope (var name)
  unless (distinct (map defName (modDefs m))) (Left "duplicate library binding")
  pure (Op name k signature op)

distinct :: [String] -> Bool
distinct names = names == nub names

-- Check ordinary helpers in isolation. In the proof fragment helpers
-- use application and variables, so they cannot branch on symbolic data.
applications :: Expr -> Either String ()
applications (EVar _ _) = pure ()
applications (EApp f x) = applications f >> applications x
applications _ = Left "expected variables and applications"

helpers :: Source -> Either String (Env,Values)
helpers src@(Source m _) = do
  unless (null (modImports m) && null (modData m)) (Left "expected only helper equations")
  (checkedModule,env) <- checkDefinitions Nothing [] [] src
  let defs = modDefs checkedModule
  mapM_ (applications . clBody) (concatMap defClauses defs)
  vs <- foldM define constants defs
  pure (env,vs)

-- Give each operation its own independently instantiated field types,
-- but use the same rigid description in every operation on either side.
arguments :: [Operation] -> Env -> Law -> Either String ([String],Values)
arguments ops env law = do
  let (_,names,l,r) = equation law
      owner = Rigid 0
      derived = [(name,instanceOf (atIndices U k ~> atIndices (Bin "app" owner . U) k))
                | Op name k _ _ <- ops]
      dataArg (Bin "app" d (U _)) = d == owner
      dataArg _ = False
      field (U _) = True
      field _ = False
  unless (distinct (names ++ map fst (derived ++ env ++ builtins))) (Left "shadowed law binding")
  applications l >> applications r
  ts <- run $ do
    params <- mapM (const fresh) names
    let scope = zip names (map pure params) ++ derived ++ env ++ builtins
    result <- expr nat scope l
    expr nat scope r >>= unify result
    t <- resolve result
    unless (dataArg t || t == bool) (reject "expected a structured value or Boolean")
    mapM resolve params
  let inputs = [x | (x,t) <- zip names ts, dataArg t]
  when (null inputs) (Left "expected a structured input")
  callbacks <- forM [(x,t) | (x,t) <- zip names ts, not (dataArg t)] $ \(x,t) -> do
    a <- action field t
    pure (x,symbol a ["parameter",x])
  -- Field policies must be independent of the structured inputs. This
  -- also lets the same equation transfer across a public isomorphism.
  let policy (EVar _ x) | elem x (map fst callbacks ++ map fst env) = Right ()
      policy (EApp f x) = policy f >> policy x
      policy _ = Left "field action depends on structure"
      term (EApp f x) xs = term f (x:xs)
      term (EVar _ x) [] | elem x inputs || elem x (map fst constants) = Right ()
      term (EVar _ x) (f:xs) | Just n <- lookup x arities, length xs == n =
        policy f >> mapM_ (\e -> term e []) xs
      term _ _ = Left "expected a saturated structural operation"
      arities = [(x,n) | Op x _ (Action n _) _ <- ops]
  term l [] >> term r []
  pure (inputs,callbacks)
  where
    builtins = [(x,pure bool) | (x,_) <- constants]

invoke :: Value -> [Value] -> Either String Value
invoke = foldM step
  where
    step (Function f) x = f x
    step _ _ = Left "expected an operation"

-- An uninterpreted call retains its ordered arguments. Use separate
-- namespaces for variables, formal parameters and operation results.
symbol :: Action -> [String] -> Value
symbol (Action arity predicate) key = collect arity []
  where
    collect 0 xs
      | predicate = Boolean (All (Set.singleton (key ++ reverse xs)))
      | otherwise = Field (show (key ++ reverse xs))
    collect n xs = Function $ \v -> case v of
      Field x -> Right (collect (n-1) (x:xs))
      _ -> Left "expected an opaque argument"

-- A child can depend on its supplied action. Give extensionally identical
-- actions the same key by applying them to fresh formal arguments.
child :: String -> Operation -> Value -> Either String Value
child side (Op name _ a@(Action n predicate) _) f = do
  result <- invoke f [Field ("@" ++ show i) | i <- [1..n]]
  key <- case result of
    Boolean b | predicate -> pure (show b)
    Field x | not predicate -> pure x
    _ -> Left "unsupported field action result"
  pure (symbol a ["child",side,name,key])

data Layer = FieldCase | UnitCase | Product | Choice [String] | Named | Child String

-- Supply one layer to the real derive binding. Calls on a strictly
-- smaller description stay opaque throughout this step.
interpret :: Layer -> Operation -> Either String Value
interpret (Child side) op = pure (Function (child side op))
interpret layer op@(Op _ _ _ derived) = invoke derived [description]
  where
    description = Function $ \u -> Right $ Function $ \b ->
      Right $ Function $ \c -> Right $ Function $ \n -> Right $ Function $ \f ->
        let binary h = do
              x <- child "L" op f
              y <- child "R" op f
              invoke h [x,y]
        in case layer of
          FieldCase -> pure f
          UnitCase -> pure u
          Product -> binary b
          Choice _ -> binary c
          Named -> child "N" op f >>= \x -> invoke n [Opaque,x]

inputsAt :: Layer -> [String] -> Values
inputsAt layer names = zip names $ case layer of
  FieldCase -> fields "field"
  UnitCase -> repeat Literal
  Product -> zipWith Pair (fields "L") (fields "R")
  Choice tags -> zipWith (\t x -> Tag t (value t x)) tags names
  Named -> fields "N"
  Child t -> fields t
  where
    value t x = Field (t ++ "." ++ x)
    fields t = map (value t) names

-- Only equations instantiated at these child inputs are available.
-- A mixed sum has no child containing all arguments of the law.
obligations :: Int -> [(String,Layer,[String])]
obligations n =
  [("field",FieldCase,[]),("unit",UnitCase,[]),("both",Product,["L","R"])] ++
  [(unwords ("choice":tags),Choice tags,[t | [t] <- [nub tags]])
    | tags <- sequence (replicate n ["L","R"])] ++ [("named",Named,["N"])]

type Equation = (Value,Value)

-- Compare products and tags structurally. A Boolean child equation
-- may identify atoms inside a conjunction. The whole equation must
-- have a single atom on each side to justify that substitution.
agrees :: [Equation] -> Value -> Value -> Bool
agrees ih = go
  where
    go Literal Literal = True
    go (Field x) (Field y) = related [(a,b) | (Field a,Field b) <- ih] x y
    go (Tag t x) (Tag u y) = t == u && go x y
    go (Pair x y) (Pair a b) = go x a && go y b
    go (Boolean (All xs)) (Boolean (All ys)) = subset xs ys && subset ys xs
    go (Boolean x) (Boolean y) = x == y
    go _ _ = False
    related pairs x y = x == y || elem (x,y) pairs || elem (y,x) pairs
    subset xs ys = all (\x -> any (related atoms x) ys) xs
    atoms = [(a,b) | (Boolean (All xs),Boolean (All ys)) <- ih,
                     [a] <- [Set.toList xs], [b] <- [Set.toList ys]]

establish :: [Operation] -> (Env,Values) -> Law -> Either String (Law,Int)
establish ops (env,vs) law = first ((show p ++ "  ") ++) $ do
  (inputs,callbacks) <- arguments ops env law
  let evaluateAt layer = do
        methods <- forM ops $ \op@(Op name _ _ _) -> (,) name <$> interpret layer op
        let scope = inputsAt layer inputs ++ callbacks ++ methods ++ vs
        (,) <$> evaluate scope l <*> evaluate scope r
      step (label,layer,children) = first ((label ++ "  ") ++) $ do
        hypotheses <- mapM (evaluateAt . Child) children
        (x,y) <- evaluateAt layer
        unless (agrees hypotheses x y) (Left "equation not established")
      cases = obligations (length inputs)
  mapM_ step cases
  pure (law,length cases)
  where
    (p,_,l,r) = equation law

prove :: [(String,Source)] -> Source -> [Law] -> Either String Proof
prove sources support laws = do
  unless (distinct (map fst sources) && not (null laws)) (Left "expected distinct libraries and laws")
  ops <- mapM (operation . snd) sources
  hs <- helpers support
  let libs = [(owner,(name,k),a,m) | ((owner,Source m _),Op name k a _) <- zip sources ops]
      Source definitions _ = support
  Proof libs definitions <$> mapM (establish ops hs) laws

-- A public view is an isomorphism checked by PublicView. Transport
-- each structured argument and result, leaving field policies alone.
data Target = Ordinary Decl | Via Interface

instantiate :: Proof -> Target -> Either String [(String,Module)]
instantiate (Proof libs support laws) target = do
  let imports = [(name,signature) | (name,signature,_,_) <- libs]
      modules = [(name,m) | (name,_,_,m) <- libs]
      names = map (fst . snd) imports
      (d,owners,conversions) = case target of
        Ordinary (Decl name _ _) -> (name,["Edits"],[])
        Via _ -> ("View",["Edits","Views"],["project","rebuild"])
      convert name x = case target of
        Ordinary _ -> x
        Via _ -> call name [x]
      lifted x = "@lift." ++ x
      wrapper i (_, (name,_), Action n predicate, _) =
        let xs = ["@arg" ++ show j | j <- [1..n]]
            args = map (convert "project" . var) xs
            result = call name (call "structure" [var d] : var "@policy" : args)
            body = if predicate then result else convert "rebuild" result
        in (binding (lifted name) ("@policy":xs) body) {defPos = Pos "<lift>" i 1}
      specialize (EVar p x) | elem x names = EVar p (lifted x)
      specialize (EApp f x) = EApp (specialize f) (specialize x)
      specialize x = x
      sides i (law,_) =
        let (_,args,l,r) = equation law
            side suffix e = (binding ("law" ++ show i ++ suffix) args (specialize e))
              {defPos = Pos ("<law" ++ suffix ++ ">") i 1}
        in [side "Left" l,side "Right" r]
      ds = modDefs support ++ zipWith wrapper [1..] libs ++ concat (zipWith sides [1..] laws)
      uses = owners ++ map fst imports
      src = Source (Module [(noPos,x) | x <- uses] [] ds) []
  unless (distinct ("Laws":uses) && distinct (conversions ++ names ++ map defName ds)) $
    Left "conflicting law bindings"
  let package client = ("Laws",client):modules
  case target of
    Ordinary decl -> do
      (client,_) <- checkClient ("Edits",decl) imports src
      pure (("Edits",lowerDecl decl):package client)
    Via api -> package . fst <$> checkViewClient imports api src

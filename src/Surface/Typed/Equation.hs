{-# LANGUAGE DeriveAnyClass #-}
-- | Interface declarations, inheritance and equational proofs. Keep
-- homogeneous rewriting separate from reasoning about observations.
module Surface.Typed.Equation
  ( Algebra(..), Rule(..), Term(..), declareAll, checkEquation, methodType, methodTypeAt, arity, selector, renderRule
  , lineage, methods, rules, entails, Mapping(..), MapLaw(..), mapLaws, renderMapLaw
  , LayerLaw(..), layerLaws, renderLayerLaw
  , booleanTerm, predicates, layerInterface, arguments, result, relationsOf, spine, provable, small
  ) where

import Data.Binary (Binary)
import GHC.Generics (Generic)
import Control.Monad (foldM, forM, replicateM, unless, when)
import Control.Monad.State.Strict (StateT, evalStateT, get, put, lift)
import qualified Data.Graph as G
import Data.List (nub, nubBy, intercalate, isPrefixOf)
import Data.Maybe (mapMaybe)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Surface.Parser
import Surface.Syntax
import qualified Surface.Typed.Data as D
import Surface.Typed.Types

data Term = V String | Op String [Term] deriving (Eq,Ord,Show,Generic,Binary)
data Rule = Rule String [String] [Relation Term] (Relation Term) deriving (Generic,Binary)
data Mapping = Identity | Composition deriving (Eq,Ord,Show,Generic,Binary)
data MapLaw = MapLaw String String Mapping deriving (Generic,Binary)
-- Label, inner method, outer method. The inner method determines
-- whether the arbitrary input is a carrier or one layer of it.
data LayerLaw = LayerLaw String String String deriving (Generic,Binary)
data Algebra = Algebra
  { identity :: String
  , provider :: String
  , heading :: String
  , ancestors :: [Algebra]
  , ownMethods :: [(Pos,String,Type)]
  , ownRules :: [Rule]
  , ownMapLaws :: [MapLaw]
  , ownLayerLaws :: [LayerLaw]
  } deriving (Generic,Binary)

-- Linearize by declaration identity, not by spelling or structural
-- similarity. A common ancestor contributes exactly one set of fields.
lineage :: Algebra -> [Algebra]
lineage a = ancestors a ++ [a]

entails :: Algebra -> String -> Bool
entails alg k = any ((== k) . identity) (lineage alg)

methods :: Algebra -> [(Pos,String,Type)]
methods = concatMap ownMethods . lineage

-- Layer methods have heterogeneous input and output types. They
-- cannot participate in the homogeneous carrier equation calculus.
layerMethod :: Type -> Bool
layerMethod t = t `elem` [reader, writer, T "@family.Prelude.Functor" [associated (Slot 0)]]

reader, writer :: Type
reader = Slot 0 ~> application (associated (Slot 0)) (Slot 0)
writer = application (associated (Slot 0)) (Slot 0) ~> Slot 0

layerInterface :: Algebra -> Bool
layerInterface alg = all (\(_,_,t) -> layerMethod t) (methods alg)

rules :: Algebra -> [Rule]
rules = concatMap ownRules . lineage

mapLaws :: Algebra -> [MapLaw]
mapLaws = concatMap ownMapLaws . lineage

layerLaws :: Algebra -> [LayerLaw]
layerLaws = concatMap ownLayerLaws . lineage

renderLayerLaw :: LayerLaw -> String
renderLayerLaw (LayerLaw l inner outer) =
  "law " ++ l ++ " x = " ++ outer ++ " (" ++ inner ++ " x) === x"

layerLaw :: [(Pos,String,Type)] -> Equation -> Infer LayerLaw
layerLaw ms (Equation p l xs guards goal) = at p ("in law " ++ l) $ do
  let types = [(m,t) | (_,m,t) <- ms]
      recognize (EApp (EVar _ outer) (EApp (EVar _ inner) (EVar _ x))) (EVar _ y)
        | xs == [x], x == y, x `notElem` map fst types
        , Just a <- lookup inner types, Just b <- lookup outer types
        , (a,b) `elem` [(reader,writer),(writer,reader)] = [LayerLaw l inner outer]
      recognize _ _ = []
  case goal of
    Equal a b | null guards, r:_ <- recognize a b ++ recognize b a -> pure r
    _ -> reject "expected an unconditional round trip between the carrier and its layer"

result :: Type -> Type
result (T "->" [_,r]) = result r
result r = r

predicates :: Algebra -> Bool
predicates a = not (isFamily (identity a)) && all (\(_,_,t) -> result t == bool) (methods a)

booleanTerm :: Term -> Bool
booleanTerm (V _) = False
booleanTerm (Op _ _) = True

selector :: Algebra -> String -> String
selector alg n = "@" ++ provider alg ++ "." ++ n

-- Slot zero belongs to the interface. Each method independently
-- quantifies its remaining slots, even inside a concrete bundle.
methodType :: Type -> Type -> Type
methodType t = methodTypeAt (length (indices t)) t

-- An open builder may take more parameters than occur in its result.
-- Reserve all of their slots before quantifying each method.
methodTypeAt :: Int -> Type -> Type -> Type
methodTypeAt fixed t = slots (\i -> if i == 0 then t else Slot (fixed+i-1))

arity :: Type -> Int
arity (T "->" [_,r]) = 1 + arity r
arity _ = 0

renderRule :: Rule -> String
renderRule (Rule n xs guards goal) = unwords ("law":n:xs) ++ condition ++ " = " ++ renderRel goal
  where
    condition = if null guards then "" else " requires " ++ intercalate ", " (map renderRel guards)
    renderRel (Equal a b) = render a ++ " === " ++ render b
    renderRel (Distinct a b) = render a ++ " !== " ++ render b
    render (V x) = x
    render (Op "@if" [x,Op "True" [],y]) = atom x ++ " || " ++ atom y
    render (Op "@if" [x,y,Op "False" []]) = atom x ++ " && " ++ atom y
    render (Op "@if" [c,x,y]) = "if " ++ render c ++ " then " ++ render x ++ " else " ++ render y
    render (Op f ts) = unwords (f:map atom ts)
    atom t@(Op _ (_:_)) = "(" ++ render t ++ ")"
    atom t = render t

renderMapLaw :: MapLaw -> String
renderMapLaw (MapLaw l m k) = "law " ++ l ++ case k of
  Identity -> " xs = " ++ m ++ " id xs === xs"
  Composition -> " p q xs = " ++ m ++ " q (" ++ m ++ " p xs) === " ++ m ++ " (compose q p) xs"

-- These schemas bind independent types a,b,c. Recognize the typed
-- equations, not the name of a law, interface or method. Either
-- orientation and any ordering/renaming of the binders are equivalent.
mapping :: [(Pos,String,Type)] -> Equation -> Infer MapLaw
mapping ms (Equation p l xs guards goal) = at p ("in law " ++ l) $ do
  let f = application (Slot 0)
      signature = (Slot 1 ~> Slot 2) ~> f (Slot 1) ~> f (Slot 2)
      matches m = any (\(_,n,t) -> n == m && t == signature) ms
      fits vs = length xs == length vs && all (`elem` xs) vs && length (nub vs) == length vs
      recognize a b = case (spine a,spine b) of
        ((EVar _ m,[EVar _ "id",EVar _ x]),(EVar _ y,[]))
          | matches m, x == y, fits [x] -> [MapLaw l m Identity]
        ((EVar _ m,[EVar _ h,inner]),(EVar _ n,[comp,EVar _ y]))
          | matches m, m == n, (EVar _ k,[EVar _ g,EVar _ x]) <- spine inner,
            k == m, x == y, (EVar _ "compose",[EVar _ h',EVar _ g']) <- spine comp,
            (h,g) == (h',g'), fits [h,g,x] -> [MapLaw l m Composition]
        _ -> []
  unless (null guards && all (`notElem` ("compose":"id":[n | (_,n,_) <- ms])) xs)
    (reject "invalid mapping law binders or premises")
  case goal of
    Equal a b | r:_ <- recognize a b ++ recognize b a -> pure r
    _ -> reject "expected identity or composition for a method of type (a -> b) -> f a -> f b"

spine :: Expr -> (Expr,[Expr])
spine = go []
  where
    go xs (EApp f x) = go (x:xs) f
    go xs f = (f,xs)

declareAll :: String -> D.Domains -> M.Map String Algebra -> [InterfaceDecl] -> Infer [Algebra]
declareAll owner outer imported ds = do
  let graph = [(d,n,ps) | d@(InterfaceDecl _ n _ ps _ _) <- ds]
      order (G.CyclicSCC cycleDs) =
        reject ("cyclic interface inheritance: " ++ intercalate ", " [n | InterfaceDecl _ n _ _ _ _ <- cycleDs])
      order (G.AcyclicSCC d) = pure d
      -- Resolve kinds before method signatures so e.g. Traversable can
      -- mention Applicative even though neither inherits from the other.
      register env (InterfaceDecl _ n a ps sigs _) =
        let applied t = a `elem` D.constructorUses env t
            higher k = maybe False (isFamily . fst) (M.lookup k env)
            family = any higher ps || any (\(_,_,ts) -> any applied ts) sigs
            prefix = if family then "@family." else "@interface."
        in M.insert n (prefix ++ owner ++ "." ++ n,[if family then D.Unary else D.Ordinary]) env
  ordered <- mapM order (G.stronglyConnComp graph)
  let domains = foldl register outer ordered
      add env d@(InterfaceDecl _ n _ _ _ _) = do
        alg <- declare owner domains env d
        pure (M.insert n alg env)
  env <- foldM add imported ordered
  pure [env M.! n | (_,n,_) <- graph]

declare :: String -> D.Domains -> M.Map String Algebra -> InterfaceDecl -> Infer Algebra
declare owner domains available (InterfaceDecl p n a parents sigs laws) = at p ("in interface " ++ n) $ do
  direct <- forM parents $ \k -> case M.lookup k available of
    Just alg -> pure alg
    Nothing -> reject ("unknown parent interface " ++ k)
  let key = fst (domains M.! n)
      family = isFamily key
      inherited = nubBy (\x y -> identity x == identity y) (concatMap lineage direct)
      inheritedMethods = concatMap ownMethods inherited
      inheritedRules = concatMap ownRules inherited
      names = [m | (_,m,_) <- inheritedMethods] ++ [m | (_,m,_) <- sigs]
      unique xs = length xs == length (nub xs)
      carrier (EVar _ v) = v == a
      carrier _ = False
  when (null names) (reject "expected at least one method")
  unless (all ((== family) . isFamily . identity) direct) (reject "parent has a different parameter kind")
  unless (unique parents) (reject "duplicate parent interface")
  unless (unique names) (reject "duplicate method in interface or its parents")
  unless (unique ([l | Rule l _ _ _ <- inheritedRules] ++
                  [l | alg <- inherited, LayerLaw l _ _ <- ownLayerLaws alg] ++
                  [l | alg <- inherited, MapLaw l _ _ <- ownMapLaws alg] ++ [l | Equation _ l _ _ _ <- laws]))
    (reject "duplicate interface law")
  ms <- forM sigs $ \(q,m,ts) -> at q ("in method " ++ m) $ do
    let predicate = case reverse ts of
          EVar _ "Bool":args -> not (null args) && all carrier args
          _ -> False
    sig <- D.signature domains (EApp (EVar q n) (EVar q a) : ts)
    case sig of
      T "->" [_,t] -> do
        unless (family || all carrier ts || predicate || layerMethod t)
          (reject ("expected only the carrier " ++ a ++ " in method signature, or a Boolean result"))
        unless (mentions (Slot 0) t) (reject ("method must mention " ++ a))
        unless (layerMethod t) (value (result t))
        pure (q,m,t)
      _ -> reject "missing method signature"
  let allMethods = inheritedMethods ++ ms
      access = [layerMethod t | (_,_,t) <- allMethods]
      observations = [result t == bool | (_,_,t) <- allMethods]
      observational = and observations
  when (or access && (family || not (and access)))
    (reject "layer interfaces require only layer methods")
  when (not family && or observations && not observational)
    (reject "cannot mix Boolean observations and carrier operations in one interface")
  maps <- if family then mapM (mapping allMethods) laws else pure []
  trips <- if or access then mapM (layerLaw allMethods) laws else pure []
  rs <- forM [e | e <- laws, not family, not (or access)] $ \(Equation q l xs guards goal) -> at q ("in law " ++ l) $ do
    unless (unique xs && all (`notElem` names) xs) (reject "duplicate variable or method shadowed")
    let term e = case spine e of
          (EVar _ x,[]) | x `elem` xs -> pure (V x)
          (EVar _ x,[]) | observational, x `elem` ["True","False"] -> pure (Op x [])
          (EIf _ c x y,[]) | observational -> do
            args <- mapM term [c,x,y]
            unless (all booleanTerm args) (reject "expected Boolean operands")
            pure (Op "@if" args)
          (EVar _ m,args) | Just ar <- lookup m [(k,arity r) | (_,k,r) <- inheritedMethods ++ ms] -> do
            unless (ar == length args) (reject ("wrong arity for " ++ m))
            ts <- mapM term args
            when (observational && any booleanTerm ts) (reject "expected a carrier argument")
            pure (Op m ts)
          _ -> reject "expected a fully applied interface method or a law variable"
        relation r = do
          t <- traverse term r
          when (observational && any booleanTerm t && not (all booleanTerm t))
            (reject "cannot compare a Boolean observation with a carrier value")
          pure t
    Rule l xs <$> mapM relation guards <*> relation goal
  let extends = case parents of
        [] -> ""
        _ -> " extends " ++ intercalate ", " [parent ++ " " ++ a | parent <- parents]
  pure (Algebra key owner ("interface " ++ n ++ " " ++ a ++ extends) inherited ms rs maps trips)

-- Match one side, keeping repeated occurrences of a variable consistent.
-- No variables from the goal are ever instantiated.
type Substitution = M.Map String Term

match :: Substitution -> (Term,Term) -> Maybe Substitution
match env (V x,t) = case M.lookup x env of
  Nothing -> Just (M.insert x t env)
  Just u | u == t -> Just env
  _ -> Nothing
match env (Op f xs,Op g ys) | f == g && length xs == length ys =
  foldM match env (zip xs ys)
match _ _ = Nothing

instantiateTerm :: Substitution -> Term -> Maybe Term
instantiateTerm env (V x) = M.lookup x env
instantiateTerm env (Op n ts) = Op n <$> mapM (instantiateTerm env) ts

rewrite :: [Relation Term] -> [Relation Term] -> Term -> Term -> Term -> Maybe Term
rewrite facts guards lhs rhs subject = do
  env <- match M.empty (lhs,subject)
  conditions <- mapM (traverse (instantiateTerm env)) guards
  unless (all (known facts) conditions) Nothing
  instantiateTerm env rhs

-- Guards are ground facts in the client's vocabulary. In particular a
-- client variable in a premise is never a substitution variable.
known :: [Relation Term] -> Relation Term -> Bool
known facts r = r `elem` facts || case r of
  Equal a b -> a == b || Equal b a `elem` facts
  Distinct a b -> Distinct b a `elem` facts

-- A cancellation law can mention a factor only in its premise. Match
-- the conclusion first, then complete the same substitution using the
-- given facts. Inequalities are evidence, never rewrite rules.
direct :: [Relation Term] -> Relation Term -> Rule -> Bool
direct facts goal (Rule _ _ guards conclusion) =
  not (null (foldl extend (matches M.empty conclusion goal) guards))
  where
    matches env patternTerm target = case (patternTerm,target) of
      (Equal a b,Equal c d) -> eitherOrder env a b c d
      (Distinct a b,Distinct c d) -> eitherOrder env a b c d
      _ -> []
    eitherOrder env a b c d = mapMaybe (foldM match env) [[(a,c),(b,d)],[(a,d),(b,c)]]
    extend envs condition = take 64 (concatMap check envs)
      where
        check env = case traverse (instantiateTerm env) condition of
          Just c -> [env | known facts c]
          Nothing -> concatMap (matches env condition) facts

provable :: [Rule] -> [Relation Term] -> Relation Term -> Bool
provable rs assumptions goal =
  known facts goal || any (direct facts goal) rs || case goal of
    Distinct _ _ -> False
    Equal x y -> equivalent rs facts x y
  where facts = assumptions ++ [r | Rule _ [] [] r <- rs]

-- Search from both sides. Orient equations towards smaller patterns,
-- trying both directions on ties. Every edge is an instance of a
-- declared equation in a context. Running out of fuel fails closed.
equivalent :: [Rule] -> [Relation Term] -> Term -> Term -> Bool
equivalent rs facts x y = search 128 (S.singleton x) (S.singleton y) [x] [y]
  where
    edges = [(gs,a,b) | Rule _ _ gs (Equal l r) <- rs, (a,b) <- [(l,r),(r,l)], size a >= size b]
    size :: Term -> Int
    size (V _) = 1
    size (Op _ ts) = 1 + sum (map size ts)
    search :: Int -> S.Set Term -> S.Set Term -> [Term] -> [Term] -> Bool
    search fuel left right xs ys
      | not (S.disjoint left right) = True
      | fuel <= 0 || null xs && null ys = False
      | otherwise =
          let advance seen ts = S.fromList (take fuel [t | u <- ts,t <- steps u,
                              small t, S.notMember t seen])
              l = advance left xs
              r = advance right ys
          in search (fuel - S.size l - S.size r) (S.union left l) (S.union right r)
                    (S.toList l) (S.toList r)
    steps t = [v | Equal l r <- facts, (u,v) <- [(l,r),(r,l)], t == u] ++ inside t
    inside (V _) = []
    inside t@(Op f args) =
      [u | (gs,a,b) <- edges, Just u <- [rewrite facts gs a b t]] ++
      [Op f (take i args ++ v:drop (i+1) args) |
        (i,arg) <- zip [0..] args, v <- steps arg]

small :: Term -> Bool
small t = length (take 513 (nodes t)) <= 512
  where
    nodes (V _) = [()]
    nodes (Op _ args) = () : concatMap nodes args

-- For a purely relational interface, a counterexample restricts to
-- the values of the client variables. Universal premises still hold on
-- this substructure. Enumerate partitions (including equal arguments)
-- and Boolean tables on those classes. Never truncate to a sample.
relational :: Algebra -> [String] -> [Relation Term] -> Relation Term -> Infer Bool
relational alg xs guards goal = do
  let n = length xs
      ms = methods alg
      rs = rules alg
      cells k = [(m,args) | (_,m,t) <- ms, args <- replicateM (arity t) [0..k-1]]
      -- Budget the actual table and its universal instantiations.
      size = length (take 13 (cells n))
      cost = (2::Integer)^size * sum [toInteger n ^ length vs | Rule _ vs _ _ <- rs]
  when (n > 4 || size > 12 || cost > 1000000)
    (reject "relational proof limit exceeded")
  let partitions :: Int -> Int -> [([Int],Int)]
      partitions 0 k = [([],k)]
      partitions i k = [(v:vs,j) | v <- [0..k], (vs,j) <- partitions (i-1) (max k (v+1))]
      models = [(k,M.fromList (zip entries bits)) | k <- nub (map snd (partitions n 0)),
                let entries = cells k, bits <- replicateM (length entries) [False,True]]
      term _ env (V x) = Left <$> lookup x env
      term _ _ (Op "True" []) = Just (Right True)
      term _ _ (Op "False" []) = Just (Right False)
      term table env (Op "@if" [c,a,b]) = do
        Right v <- term table env c
        term table env (if v then a else b)
      term table env (Op m ts) = do
        args <- mapM (\t -> do Left i <- term table env t; pure i) ts
        Right <$> M.lookup (m,args) table
      holds table env rel = do
        r <- traverse (term table env) rel
        -- Even if a client fixes the carrier to Bool, its abstract
        -- elements have no known correspondence with truth values.
        let compareAt (Left a) (Left b) = Just (a == b)
            compareAt (Right a) (Right b) = Just (a == b)
            compareAt _ _ = Nothing
        case r of
          Equal x y -> compareAt x y
          Distinct x y -> not <$> compareAt x y
      implies table env gs g = do
        ps <- mapM (holds table env) gs
        q <- holds table env g
        pure (not (and ps) || q)
      valid k table = and [implies table (zip vs args) gs g == Just True |
        Rule _ vs gs g <- rs, args <- replicateM (length vs) [0..k-1]]
  pure (and [implies table (zip xs vs) guards goal == Just True |
        (k,table) <- models,valid k table,(vs,j) <- partitions n 0,j == k])

arguments :: Def -> Type -> [(String,Type)]
arguments d ty = [(x,t) | Clause _ ps _ <- defClauses d,(PVar _ x,t) <- zip ps (inputs ty)]
  where
    inputs (T "->" [a,b]) = a:inputs b
    inputs _ = []

relationsOf :: Expr -> Infer [Relation Expr]
relationsOf (EApp (EApp (EVar _ "@given") a) b) = (:) <$> decode a <*> relationsOf b
relationsOf e = (:[]) <$> decode e

decode :: Expr -> Infer (Relation Expr)
decode (EApp (EApp (EVar _ f) a) b)
  | f == "@sides" = pure (Equal a b)
  | f == "@apart" = pure (Distinct a b)
decode _ = reject "invalid law relation"

-- Work on resolved, typed bodies. A method is identified by its
-- defining module, and every projection must use the SAME abstract
-- parameter. Unfold only total straight-line local definitions.
checkEquation :: M.Map String Algebra -> M.Map String Def -> Def -> Type -> Infer ()
checkEquation available defs d ty = at (defPos d) ("in law " ++ label) $ case defClauses d of
  [Clause _ _ body] -> do
    let params = arguments d ty
    (dict,alg,carrier) <- case [(x,a,t) | (x,T k [t]) <- params, Just a <- [M.lookup k available]] of
      [one] -> pure one
      _ -> reject "an equation needs one abstract interface parameter"
    when (isFamily (identity alg)) (reject "interface equations require an ordinary carrier")
    unless (all (\(x,t) -> x == dict || t == carrier) params)
      (reject "equation variables must have the interface carrier type")
    let selectors = M.fromList [(selector origin m,(m,arity r)) | origin <- lineage alg,(_,m,r) <- ownMethods origin]
        variables = M.fromList [(x,V x) | (x,_) <- params]
    expressions <- relationsOf body
    relations <- evalStateT (mapM (traverse (expand (predicates alg) selectors dict variables)) expressions) 512
    let ordinary (V x) = x /= dict
        ordinary (Op _ args) = all ordinary args
    unless (all (all (\t -> small t && ordinary t)) relations) (reject "invalid equation term")
    ok <- if predicates alg
      then relational alg [x | (x,_) <- params,x /= dict] (init relations) (last relations)
      else pure (provable (rules alg) (init relations) (last relations))
    unless ok
      (reject "cannot prove equation from the interface laws")
  _ -> reject "invalid equation"
  where
    label = reverse (takeWhile (/='.') (reverse (defName d)))
    expand :: Bool -> M.Map String (String,Int) -> String -> M.Map String Term -> Expr -> StateT Int Infer Term
    expand observations selectors dict scope e = do
      fuel <- get
      when (fuel <= 0) (lift (reject "equation expansion limit exceeded"))
      put (fuel-1)
      let sub = expand observations selectors dict scope
      case spine e of
        (EVar _ x,[]) | Just t <- M.lookup x scope -> pure t
        (EVar _ x,[]) | observations, x `elem` ["True","False"] -> pure (Op x [])
        (EIf _ c a b,[]) | observations -> Op "@if" <$> mapM sub [c,a,b]
        -- A checked restriction preserves the original witness.
        (EVar _ f,[arg]) | "@@view." `isPrefixOf` f -> sub arg
        (EVar _ f,args) | Just (m,ar) <- M.lookup f selectors -> case args of
          a:as | length as == ar -> do
            witness <- sub a
            unless (witness == V dict) (lift (reject "expected the abstract interface argument"))
            Op m <$> mapM sub as
          _ -> lift (reject ("wrong arity for " ++ m))
        (EVar _ f,args) | M.notMember f scope, Just body <- M.lookup f defs, Nothing <- defHeader body,
                           [Clause _ ps rhs] <- defClauses body,
                           let names = [x | PVar _ x <- ps],
                           length names == length ps, length args == length ps -> do
          vs <- mapM sub args
          expand observations selectors dict (M.fromList (zip names vs)) rhs
        _ -> lift (reject "expected a variable, method or simple local definition in equation")

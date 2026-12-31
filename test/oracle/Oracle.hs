-- | An evaluator for source programs. It shares the parser with the
-- bootstrap and nothing with the compiler under test. It ignores types and
-- reports any partial operation, missed match, assertion or contract that
-- fails at run time. The compiler must have ruled all of them out.
module Oracle (Program, load, source, run) where

import Control.Monad (foldM, forM_, unless)
import Data.Char (ord)
import Data.List (nub, (\\))
import qualified Data.Map as M
import System.FilePath (takeBaseName)

import Runtime.Primitive (Prim(..), primVal)
import Runtime.Value
import Surface.Parser
import Surface.Prelude (bundledSources, preludeSource)
import Surface.Sources (loadSources)
import Surface.Syntax

type E = Either String

-- Pairs of data are stored as data, so generic operations can inspect them.
data V = Data Val | Both V V | Function (V -> E V) | Methods (M.Map String V)

-- A constructor's index, the number of alternatives and its arity.
type Constructor = (Int,Int,Int)

data Scope = Scope
  { terms :: M.Map String (E V)
  , constructors :: M.Map String Constructor
  , methodsOf :: M.Map String [String]   -- ^ each interface with its parents
  , shapes :: M.Map String Shape
  }

-- A declaration as the generic operations see it.
data Shape = Shape { alternatives :: [(String,[Field])], operations :: [Field] }
data Field = Self | Param String | Other String deriving Eq

instance Semigroup Scope where
  Scope a b c d <> Scope a' b' c' d' = Scope (a <> a') (b <> b') (c <> c') (d <> d')
instance Monoid Scope where
  mempty = Scope M.empty M.empty M.empty M.empty

newtype Program = Program (E V)

load :: FilePath -> IO (E Program)
load path = (>>= program (takeBaseName path)) <$> loadSources path

-- | A program that imports only the shipped library.
source :: String -> String -> E Program
source name src = go M.empty [(name,src)] >>= program name
  where
    go mods [] = Right mods
    go mods ((n,text):rest)
      | M.member n mods = go mods rest
      | otherwise = do
          m <- parseTyped n text
          imports <- mapM (\(_,i) -> maybe (Left ("cannot find " ++ i)) (Right . (i,)) (lookup i bundledSources))
                       (modImports (typedBody m))
          go (M.insert n m mods) (rest ++ imports)

-- | Link parsed modules. The entry's step runs the program.
program :: String -> M.Map String TypedModule -> E Program
program entry sources = do
  prelude <- parseTyped "<lib/Prelude.tel>" preludeSource
  let modules = M.insert "Prelude" prelude sources
      scopes = M.mapWithKey scope modules
      public = M.mapWithKey (\name m -> visible m (scopes M.! name)) modules
      scope name m = let outer = mconcat ([public M.! i | (_,i) <- modImports (typedBody m)] ++
                                          [public M.! "Prelude" | name /= "Prelude"]) <> primitives
                         inner = declarations inner m outer <> outer
                     in inner
      missing = [i | m <- M.elems modules, (_,i) <- modImports (typedBody m), M.notMember i modules]
  unless (null missing) (Left ("missing modules " ++ unwords missing))
  main <- maybe (Left ("missing module " ++ entry)) Right (M.lookup entry scopes)
  pure (Program (maybe (Left "missing step") id (M.lookup "step" (terms main))))

run :: Program -> Val -> E Val
run (Program step) x = do
  f <- step
  apply f (Data x) >>= tree

-- Imported names only. A selector depends on nothing but its name, so
-- publish the methods of an interface wherever it is visible.
visible :: TypedModule -> Scope -> Scope
visible m s = Scope (M.filterWithKey (\n _ -> shown n) (terms s)) (M.filterWithKey (\n _ -> shown n) (constructors s))
                    (M.filterWithKey (\n _ -> named n) (methodsOf s)) (shapes s)
  where
    own = map defName (modDefs body) ++ [n | Implementation _ n _ _ _ _ <- implementations m] ++
          [c | d <- modData body, (c,_) <- ddCons d]
    body = typedBody m
    named n = maybe (n `elem` [i | InterfaceDecl _ i _ _ _ _ <- interfaces m]) (elem n . map snd) (exports m)
    inherited = concat [ms | (n,ms) <- M.toList (methodsOf s), named n]
    shown n = n `elem` inherited || '.' `elem` n && n /= "." ||
              maybe (n `elem` own) (\xs -> n `elem` map snd xs || ("constructor " ++ n) `elem` map snd xs) (exports m)

declarations :: Scope -> TypedModule -> Scope -> Scope
declarations inner m outer = Scope (M.unions [bindings,layered,selectors]) cons methods described
  where
    body = typedBody m
    bindings = M.fromList ([(defName d,define inner d) | d <- modDefs body] ++
                           [(n,implementation inner i) | i@(Implementation _ n _ _ _ _) <- implementations m] ++
                           [(n,Right (construct c)) | (n,c) <- M.toList cons])
    cons = M.fromList (concat [branches "" d | d <- modData body] ++
                       concat [branches (n ++ ".Layer.") d | (_,n) <- layerRequests m, Just (_,d) <- [M.lookup n declared]])
    branches prefix d = [(prefix ++ n,(i,length (ddCons d),length fs)) | (i,(n,fs)) <- zip [0..] (ddCons d)]
    -- The parents of an interface may come later in the file.
    methods = M.fromList [(n,nub (own fs ++ concatMap (\p -> M.findWithDefault [] p (M.union methods (methodsOf outer))) ps))
                         | InterfaceDecl _ n _ ps fs _ <- interfaces m]
    own fs = [n | (_,n,_) <- fs]
    selectors = M.fromList [(n,Right (select n)) | n <- concat (M.elems methods)]
    declared = M.fromList [(ddName d,(M.findWithDefault [] (ddName d) (M.fromList (parameters m)),d)) | d <- modData body]
    described = M.fromList ([(n,shape Self vs d) | (n,(vs,d)) <- M.toList declared] ++
                            [(n ++ ".Layer",shape (Param "@child") vs d) | (_,n) <- layerRequests m,
                                                                           Just (vs,d) <- [M.lookup n declared]])
    layered = M.fromList (concat [layerBindings n (described M.! n) | (_,n) <- layerRequests m, M.member n described])

select :: String -> V
select n = Function $ \v -> case v of
  Methods ms | Just x <- M.lookup n ms -> Right x
  _ -> Left ("no method " ++ n)

implementation :: Scope -> Implementation -> E V
implementation s (Implementation _ _ args _ _ fields) = case args of
  [] -> build s
  _ -> Right (curried (length args) (\vs -> build (bind (zip (map fst args) vs) s)))
  where build s' = Methods . M.fromList <$> mapM (\(n,c) -> (n,) <$> clauses s' n Nothing [c]) fields

-- One operation per distinct field, bare parameters first in the order of
-- declaration. The type itself takes the last one.
shape :: Field -> [String] -> DataDecl -> Shape
shape self vs (DataDecl _ name cs) = Shape alts (nub ([Param v | v <- vs, Param v `elem` seen] ++ (seen \\ [Self]) ++ [Self | Self `elem` seen]))
  where
    alts = [(c,map field fs) | (c,fs) <- cs]
    seen = concatMap snd alts
    field (EVar _ v) | v `elem` vs = Param v
    field e | spell e == unwords (name:vs) = self
            | otherwise = Other (spell e)
    spell (EVar _ n) = n
    spell (EApp f x@EApp{}) = spell f ++ " (" ++ spell x ++ ")"
    spell (EApp f x) = spell f ++ " " ++ spell x
    spell (EPair a b) = "(" ++ spell a ++ "," ++ spell b ++ ")"
    spell e = show e

layerBindings :: String -> Shape -> [(String,E V)]
layerBindings n d =
  [(n ++ ".project",Right same),(n ++ ".embed",Right same),(n ++ ".Layer.functor",Right functor)] ++
  [(n ++ suffix,Right iso) | suffix <- [".iso",".recursive",".corecursive"]]
  where
    same = Function Right
    functor = Methods (M.singleton "fmap" (Function (\h -> Right (Function (mapSelf h)))))
    iso = Methods (M.fromList [("observe",same),("build",same),("layerOps",functor)])
    mapSelf h v = head ([payload fs p >>= inject i count | (i,(_,fs)) <- zip [0..] alts, Just p <- [project i count v]] ++
                        [Left "invalid layer"])
      where
        alts = alternatives d
        count = length alts
        payload [] p = Right p
        payload [f] p = field f p
        payload (f:fs) p = pair <$> field f (left p) <*> payload fs (right p)
        field f x = if f == Self then apply h x else Right x

-- The generic interpretation of a declaration, for derive and structure.
interpret :: Shape -> V
interpret d = curried 4 $ \handlers -> case handlers of
  [unitCase,product',choice,label] ->
    let result ops = do
          let field f = maybe (Left "missing field operation") Right (lookup f (zip (operations d) ops))
              payload [] = Right unitCase
              payload fs = mapM field fs >>= foldrE (\a b -> applyAll product' [a,b])
              text = Data . listV . map (natV . fromIntegral . ord)
          branches <- mapM (\(n,fs) -> payload fs >>= \p -> applyAll label [text n,p]) (alternatives d)
          foldrE (\a b -> applyAll choice [a,b]) branches
    in case length (operations d) of
         0 -> result []
         n -> Right (curried n result)
  _ -> Left "derive needs four handlers"

foldrE :: (a -> a -> E a) -> [a] -> E a
foldrE f xs = foldM (flip f) (last xs) (reverse (init xs))

-- Data -----------------------------------------------------------------------

pair :: V -> V -> V
pair (Data a) (Data b) = Data (pairV a b)
pair a b = Both a b

left, right :: V -> V
left v = case v of Data x -> Data (fstV x); Both a _ -> a; _ -> v
right v = case v of Data x -> Data (sndV x); Both _ b -> b; _ -> v

number :: Integral a => a -> V
number = Data . natV . fromIntegral

tree :: V -> E Val
tree v = case v of
  Data x -> Right x
  Both a b -> pairV <$> tree a <*> tree b
  _ -> Left "a function where data is needed"

truth :: V -> E Bool
truth v = not . isZero <$> tree v

inject :: Int -> Int -> V -> E V
inject i count v
  | count == 1 = Right v
  | i == 0 = Right (pair (number (0 :: Int)) v)
  | otherwise = pair (number (1 :: Int)) <$> inject (i-1) (count-1) v

project :: Int -> Int -> V -> Maybe V
project i count v
  | count == 1 = Just v
  | tagged (if i == 0 then 0 else 1) = if i == 0 then Just (right v) else project (i-1) (count-1) (right v)
  | otherwise = Nothing
  where tagged k = case left v of Data x -> x == N k; _ -> False

construct :: Constructor -> V
construct (i,count,arity)
  | arity == 0 = either error id (build [])
  | otherwise = curried arity build
  where build xs = inject i count (if null xs then number (0 :: Int) else foldr1 pair xs)

-- Expressions ----------------------------------------------------------------

apply :: V -> V -> E V
apply (Function f) x = f x
apply _ _ = Left "applied data to an argument"

applyAll :: V -> [V] -> E V
applyAll = foldM apply

curried :: Int -> ([V] -> E V) -> V
curried n f = go n []
  where go 1 xs = Function (\x -> f (reverse (x:xs)))
        go k xs = Function (\x -> Right (go (k-1 :: Int) (x:xs)))

bind :: [(String,V)] -> Scope -> Scope
bind xs s = s {terms = M.union (M.fromList [(n,Right v) | (n,v) <- xs]) (terms s)}

define :: Scope -> Def -> E V
define s d = clauses s (show (defPos d) ++ " " ++ defName d) (defHeader d) (defClauses d)

clauses :: Scope -> String -> Maybe Header -> [Clause] -> E V
clauses s name header cs = case cs of
  Clause _ [] body : _ -> eval s body >>= checked []
  Clause _ ps _ : _ -> Right (curried (length ps) body)
  [] -> Left (name ++ " has no clauses")
  where
    body vs = do
      claim vs "precondition" hdRequires (truthOf vs)
      result <- firstMatch s name [(clPats c,clBody c) | c <- cs] vs
      checked vs result
    -- A function result has no postcondition of its own to run.
    checked vs v = do
      claim vs "postcondition" hdEnsures (\env e -> eval env e >>= (`apply` v) >>= truth)
      pure v
    truthOf _ env e = eval env e >>= truth
    claim vs what field test = forM_ (header >>= \h -> (h,) <$> field h) $ \(h,e) ->
      case matchAll s (hdParams h) vs of
        Just xs | length vs == length (hdParams h) -> do
          ok <- test (bind xs s) e
          unless ok (Left (name ++ " violates its " ++ what))
        _ -> pure ()

firstMatch :: Scope -> String -> [([Pat],Expr)] -> [V] -> E V
firstMatch s name rows vs = case [(xs,e) | (ps,e) <- rows, Just xs <- [matchAll s ps vs]] of
  (xs,e):_ -> eval (bind xs s) e
  [] -> Left (name ++ " has no matching case")

matchAll :: Scope -> [Pat] -> [V] -> Maybe [(String,V)]
matchAll s ps vs = concat <$> sequence (zipWith (match s) ps vs)

match :: Scope -> Pat -> V -> Maybe [(String,V)]
match s pat v = case pat of
  PWild -> Just []
  PVar _ n -> Just [(n,v)]
  PNat n -> literal n
  PCheckedNat n -> literal n
  PPair a b -> matchAll s [a,b] [left v,right v]
  PCon _ c ps | Just (i,count,arity) <- M.lookup c (constructors s), arity == length ps ->
    project i count v >>= fields ps
  PCon _ "PackFix" [p] -> match s p v
  PCon _ "Cons" ps | not empty -> fields ps v
  PCon _ "L" [p] -> project 0 2 v >>= match s p
  PCon _ "R" [p] -> project 1 2 v >>= match s p
  PCon _ "True" [] -> literal 1
  PCon _ c [] | c `elem` ["False","Nil","Unit"] -> literal 0
  _ -> Nothing
  where
    literal n = case v of Data x | x == N n -> Just []; _ -> Nothing
    empty = case v of Data x -> isZero x; _ -> False
    fields [] _ = Just []
    fields [p] x = match s p x
    fields (p:ps) x = (++) <$> match s p (left x) <*> fields ps (right x)

eval :: Scope -> Expr -> E V
eval s e = case e of
  EVar p n -> maybe (Left (show p ++ " unbound " ++ n)) id (M.lookup n (terms s))
  ENat n -> Right (number n)
  EApp (EVar p "structure") (EVar _ n) ->
    maybe (Left (show p ++ " no structure " ++ n)) (Right . interpret) (M.lookup n (shapes s))
  EApp (EApp (EVar p "assert") test) x -> do
    v <- eval s x
    f <- eval s test
    ok <- apply f v >>= truth
    unless ok (Left (show p ++ " assertion failed"))
    pure v
  EApp f x -> do
    f' <- eval s f
    x' <- eval s x
    apply f' x'
  ELam p ps body -> Right (curried (length ps) (firstMatch s (show p) [(ps,body)]))
  ELet _ ds body -> do
    let inner = s {terms = M.union (M.fromList [(defName d,define inner d) | d <- ds]) (terms s)}
    -- Compute unused values too. Their obligations hold as well.
    forM_ ds (\d -> terms inner M.! defName d)
    eval inner body
  EIf _ c a b -> do
    ok <- eval s c >>= truth
    eval s (if ok then a else b)
  ECase p x arms -> eval s x >>= \v -> firstMatch s (show p) [([q],b) | (q,b) <- arms] [v]
  EPair a b -> pair <$> eval s a <*> eval s b
  EAnn _ x _ -> eval s x

primitives :: Scope
primitives = mempty {terms = M.fromList (map (fmap Right) table)}
  where
    table =
      [ ("@literal",same), ("PackFix",same), ("Cons",curried 2 make), ("Nil",zero), ("Unit",zero)
      , ("False",zero), ("True",number (1 :: Int)), ("L",Function (inject 0 2)), ("R",Function (inject 1 2))
      , ("fst",Function (Right . left)), ("snd",Function (Right . right))
      , ("firstOrLeaf",Function (Right . left)), ("tailOrEmpty",Function (Right . right))
      , ("natTree",same), ("boolTree",same)
      , ("spine",data1 (natV . spineLen)), ("nonempty",data1 (flag . not . isZero))
      , ("same",data2 (\a b -> Right (flag (a == b))))
      , ("withNat",curried 3 withNat)
      , ("layer",Function (const (Right same))), ("roll",Function (const (Right same)))
      , ("derive",curried 5 (\vs -> applyAll (last vs) (init vs)))
      , ("descend",curried 2 (\vs -> Right (descend (vs !! 1)))) ] ++
      [(n,arithmetic PAdd id) | n <- ["+","prependLeaves"]] ++
      [(n,arithmetic PMonus id) | n <- ["-","dropLength"]] ++
      [(n,arithmetic PMul id) | n <- ["*","lengthProduct"]] ++
      [(n,arithmetic PLt id) | n <- ["<","shorter"]] ++
      [ ("==",arithmetic PEq id), ("/=",arithmetic PEq negated), (">=",arithmetic PLt negated)
      , (">",data2 (\a b -> Right (primVal PLt (pairV b a))))
      , ("<=",data2 (\a b -> Right (negated (primVal PLt (pairV b a))))) ] ++
      [(n,divide fstV) | n <- ["/","div"]] ++ [(n,divide sndV) | n <- ["%","mod"]]
    same = Function Right
    zero = number (0 :: Int)
    flag b = N (if b then 1 else 0)
    negated = flag . isZero
    make vs = Right (foldr1 pair vs)
    data1 f = Function (fmap (Data . f) . tree)
    data2 f = curried 2 (\vs -> mapM tree vs >>= \xs -> Data <$> f (head xs) (xs !! 1))
    arithmetic op f = data2 (\a b -> Right (f (primVal op (pairV a b))))
    divide f = data2 (\a b -> if isZero b then Left "division by zero" else Right (f (primVal PDivmod (pairV a b))))
    withNat vs = case vs of
      [fallback,accept,x] -> tree x >>= \v -> case v of
        N _ -> apply accept x
        _ -> Right fallback
      _ -> Left "withNat needs three arguments"
    descend visit = curried 2 (\vs -> applyAll visit ([same,descend visit] ++ vs))

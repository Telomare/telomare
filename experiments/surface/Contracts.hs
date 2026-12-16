-- runghc -isrc -iexperiments/surface -Wno-x-partial experiments/surface/Contracts.hs
-- Small surface experiment. The compiler does not use this checker.
module Main where

import Control.Monad (foldM, forM_, replicateM, unless, when, zipWithM)
import Control.Monad.State.Strict (get, put)
import Data.Char (isLower)
import qualified Data.IntMap.Strict as IM
import Data.List (intercalate, isInfixOf, nub, (\\))
import qualified ElementLaw
import Surface.Linear (Lin, ladd, lconst, lscale, lsub, lvar, unsat)
import Surface.Parser (parseModule)
import Surface.Syntax
import Unify

-- Type schemes. Instantiation must not copy an unknown captured from the
-- environment, even if that unknown has since been solved to a larger type.
data Scheme = Forall [Int] Ty

free :: Ty -> [Int]
free (U i) = [i]
free (List a) = free a
free (AtLeast _ a) = free a
free (K a) = free a
free (Bin _ a b) = free a ++ free b
free (Atom _) = []
free (Rigid _) = []
free (Index _) = []

instantiate :: Scheme -> Infer Ty
instantiate (Forall ids t) = do
  vs <- replicateM (length ids) fresh
  let subst x@(U i) = maybe x id (lookup i (zip ids vs))
      subst (List a) = List (subst a)
      subst (AtLeast n a) = AtLeast n (subst a)
      subst (Bin f a b) = Bin f (subst a) (subst b)
      subst (K a) = K (subst a)
      subst x = x
  pure (subst t)

generalize :: Env -> Ty -> Infer Scheme
generalize env t = do
  let outer (_, Entry (Forall qs a) _ _ _) = do
        b <- resolve a
        pure (nub (free b) \\ qs)
  captured <- concat <$> mapM outer env
  body <- resolve t
  pure (Forall (nub (free body) \\ captured) body)

-- A measure is the sum of the listed observations plus a constant. It
-- describes a natural, list length or a test (positive means true). Only
-- the corresponding typed operation may observe it. Negative identifiers
-- stand for local unknowns without a public name.
data Measure = M [Int] Integer deriving (Eq, Show)
data Test = Positive Measure | Nonpositive Measure deriving (Eq, Show)
data Need = Need [Test] Measure deriving (Eq, Show)

slot :: Int -> Measure
slot i = M [i] 0

newSlot :: Bool -> Infer Measure
newSlot visible = do
  (i,s) <- get
  put (i+1,s)
  pure (slot (if visible then i else -1-i))

add :: Measure -> Measure -> Measure
add (M xs a) (M ys b) = M (xs ++ ys) (a+b)

linear :: Measure -> Lin
linear (M xs k) = foldr (ladd . lvar) (lconst k) xs

constraint :: Test -> Lin
constraint (Positive x) = lsub (linear x) (lconst 1)
constraint (Nonpositive x) = lscale (-1) (linear x)

proves :: [Test] -> Need -> Bool
proves facts (Need path goal) =
  unsat (map constraint (Nonpositive goal : facts ++ path))

observations :: Need -> [Int]
observations (Need path (M xs _)) = xs ++ concatMap vars path
  where
    vars (Positive (M ys _)) = ys
    vars (Nonpositive (M ys _)) = ys

-- Unconditional requirements can discharge weaker requirements, but a
-- candidate must never be its own justification.
simplify :: [Need] -> [Need]
simplify = go [] . nub
  where
    go kept [] = reverse kept
    go kept (g:gs)
      | proves [Positive x | Need [] x <- kept ++ gs] g = go kept gs
      | otherwise = go (g:kept) gs

-- A summary uses formal slot identifiers. Instantiating it substitutes
-- arguments into both the guard and its obligation, without opening a body.
data Post = Scalar (Maybe Measure) | Every ElementLaw.Checked
data Entry = Entry Scheme [Measure] [Need] Post
type Env = [(String, Entry)]
data Result = Result Ty Measure [Need]

rewrite :: [(Measure,Measure)] -> Measure -> Measure
rewrite sub (M xs k) = foldr add (M [] k)
  [maybe (slot i) id (lookup (slot i) sub) | i <- xs]

invoke :: Entry -> [Measure] -> Infer (Measure,[Need])
invoke (Entry _ formals needs post) args
  | length args /= length formals = do
      unless (null needs) (reject "unsupported arity for a partial operation")
      x <- newSlot False
      pure (x,[])
  | otherwise = do
      let sub = rewrite (zip formals args)
          test (Positive x) = Positive (sub x)
          test (Nonpositive x) = Nonpositive (sub x)
      y <- case post of
        Scalar (Just m) -> pure (sub m)
        _ -> newSlot False
      pure (y,[Need (map test path) (sub goal) | Need path goal <- needs])

-- A value flows from actual to expected. Solve a flexible variable with
-- the whole type, including any bound. Once fixed, allow only weakening
-- of guarantees. A consumer supplies the input of a callback.
fits :: Ty -> Ty -> Infer ()
fits actual expected = do
  a <- resolve actual
  b <- resolve expected
  case (a,b) of
    (U _,_) -> unify a b
    (_,U _) -> unify a b
    (AtLeast m x,AtLeast n y) | m >= n -> fits x y
    (_,AtLeast _ _) -> reject ("cannot establish " ++ pretty b ++ " from " ++ pretty a)
    (AtLeast _ x,_) -> fits x b
    (List x,List y) -> fits x y
    (Bin "×" x y,Bin "×" p q) -> fits x p >> fits y q
    (Bin "→" x y,Bin "→" p q) -> fits p x >> fits y q
    _ -> unify a b

-- In one application, several callbacks can require different bounds on
-- the same flexible input. Collect before committing to any one of them.
-- The subsequent fits checks still have to establish every argument and
-- result constraint, including agreement on the underlying data domain.
chooseInputs :: Ty -> [Result] -> Infer ()
chooseInputs f args = do
  signature <- resolve f
  actuals <- mapM (\(Result t _ _) -> resolve t) args
  let inputs (Bin "→" p q) = p : inputs q
      inputs _ = []
      bounds = [(i,(n,t)) |
        (Bin "→" (U i) _, Bin "→" (AtLeast n t) _) <- zip (inputs signature) actuals]
      stronger a b = if fst a >= fst b then a else b
  forM_ (IM.toList (IM.fromListWith stronger bounds)) $ \(i,(n,t)) ->
    unify (U i) (AtLeast n t)

-- For an actual value at a call site, we can also prove its outer bound
-- from the current path. No such fact about a whole list is evidence
-- about each element, or about an arbitrary callback's future inputs.
bound :: Integer -> Measure -> Measure
bound n m = add m (M [] (1-n))

evidence :: Ty -> Measure -> [Test]
evidence (AtLeast n _) m = [Positive (bound n m)]
evidence _ _ = []

supply :: (Ty,[Need]) -> Result -> Infer (Ty,[Need])
supply (f,prior) (Result x m gs) = do
  t <- resolve f
  a <- resolve x
  let done r ns = pure (r, prior ++ gs ++ ns)
  case t of
    Bin "→" (AtLeast n base) result -> do
      fits a base
      let goal = Need [] (bound n m)
      done result [goal | not (proves (evidence a m) goal)]
    Bin "→" arg result -> fits a arg >> done result []
    _ -> apply t a >>= \r -> done r []

-- When just one parameter remains, move a bound on that parameter
-- into its domain. No operation may drop a guard or a captured premise.
asCallback :: Ty -> Measure -> [Need] -> Infer Ty
asCallback op formal needs = do
  bounds <- mapM lowerBound needs
  ty <- resolve op
  case ty of
    Bin "→" x y -> do
      let (old,base) = case x of
            AtLeast n t -> (n,t)
            _ -> (0,x)
      case base of
        List _ -> pure ()
        _ | base == nat -> pure ()
        _ -> reject "no public measure on callback input"
      pure (AtLeast (maximum (old:bounds)) base ~> y)
    _ -> reject "expected an operation"
  where
    lowerBound (Need [] (M [i] k)) | slot i == formal = pure (1-k)
    lowerBound _ = reject "cannot isolate callback precondition"

-- Trusted imports for this experiment. The length postcondition of map
-- can be removed while keeping exactly the same structural signature.
bool, secret :: Ty
bool = Atom "Bool"
secret = Rigid (-1) -- Fixed import, outside the supply of fresh identities.

imports :: Bool -> Env
imports exposeLength =
  [ ("nonempty", poly [a] (List a ~> bool) 1 [] (Just x))
  , ("positive", poly [] (nat ~> bool) 1 [] (Just x))
  , ("divide", poly [] (nat ~> nat ~> nat) 2 [Need [] y] Nothing)
  , ("rest", poly [a] (List a ~> List a) 1 [Need [] x] (Just (add x (M [] (-1)))))
  , ("append", poly [a] (List a ~> List a ~> List a) 2 [] (Just (add x y)))
  , ("map", poly [a,b] ((a ~> b) ~> List a ~> List b) 2 []
                  (if exposeLength then Just y else Nothing))
  , ("selectBy", poly [a] ((a ~> bool) ~> List a ~> List a) 2 [] Nothing)
  , ("nil", poly [a] (List a) 0 [] (Just (M [] 0)))
  , ("singleton", poly [a] (a ~> AtLeast 1 (List a)) 1 [] (Just (M [] 1)))
  , ("start", poly [] secret 0 [] Nothing)
  , ("readState", poly [] (secret ~> nat) 1 [] Nothing)
  , ("privateFlag", poly [] bool 0 [] Nothing)
  ]
  where
    a = U (-1)
    b = U (-2)
    x = slot 0
    y = slot 1
    poly vs t n needs = Entry (Forall (concatMap free vs) t) (take n [x,y]) needs . Scalar

-- This is the interface certified by the list induction fragment.
-- It mentions neither a particular producer nor a concrete predicate.
importLaw :: ElementLaw.Checked -> (String,Entry)
importLaw proof = (ElementLaw.producer proof, Entry scheme [slot 0,slot 1] [] (Every proof))
  where
    a = U (-1)
    scheme = Forall [-1] ((a ~> bool) ~> List a ~> List a)

-- The predicate's public truth condition describes which values can
-- occur in the output. If the predicate is opaque, retain the base type.
-- A partially applied producer refines only its eventual result.
refineResult :: Env -> Post -> [Expr] -> Ty -> Infer Ty
refineResult env (Every _) (EVar _ p : _) ty =
  case lookup p env of
    Just (Entry _ [formal] [] (Scalar (Just (M [i] k)))) | formal == slot i ->
      refine (1-k) <$> resolve ty
    _ -> pure ty
  where
    refine n (Bin "→" a r) = a ~> refine n r
    refine n (List a) | n > 0 = List (AtLeast n a)
    refine _ t = t
refineResult _ _ _ ty = pure ty

-- Cons-only matches introduce a coverage requirement. A head has no
-- numeric relation to the length of its containing list.
bindPat :: Pat -> Ty -> Measure -> Infer (Env,[Need])
bindPat PWild _ _ = pure ([],[])
bindPat (PVar _ x) t v = pure ([(x,Entry (Forall [] t) [] [] (Scalar (Just v)))],[])
bindPat (PCon _ "Cons" [h,t]) ty v = do
  a <- fresh
  unify ty (List a)
  z <- newSlot False
  (heads,hs) <- bindPat h a z
  (tails,ts) <- bindPat t ty (add v (M [] (-1)))
  pure (heads ++ tails,Need [] v : hs ++ ts)
bindPat p _ _ = reject ("unsupported pattern " ++ show p)

infer :: Env -> Expr -> Infer Result
infer env (EIf _ c t f) = do
  Result ct v cs <- infer env c
  unify ct bool
  Result tt _ ts <- infer env t
  Result ft _ fs <- infer env f
  unify tt ft
  z <- newSlot False
  let guardBy g ns = [Need (g:path) q | Need path q <- ns]
  pure (Result tt z (cs ++ guardBy (Positive v) ts ++ guardBy (Nonpositive v) fs))
infer _ (ENat n) = pure (Result nat (M [] (toInteger n)) [])
infer env (EPair a b) = do
  Result ta _ ga <- infer env a
  Result tb _ gb <- infer env b
  z <- newSlot False
  pure (Result (prod ta tb) z (ga ++ gb))
infer env (ELet _ ds body) = do
  -- Only nonrecursive dependency-ordered local definitions here.
  let local (scope,gs) d = do
        case (defHeader d,defSig d) of
          (Nothing,Nothing) -> pure ()
          _ -> reject "local signatures outside this experiment"
        Entry s formals needs post <- inferDef scope d
        let (now,later) = if null formals then (needs,[]) else ([],needs)
        pure ((defName d,Entry s formals later post):scope,gs ++ now)
  (env',required) <- foldM local (env,[]) ds
  Result t v ns <- infer env' body
  pure (Result t v (required ++ ns))
infer env e = collect e []
  where
    collect (EApp f x) xs = collect f (x:xs)
    collect (EVar _ x) xs = do
      entry@(Entry scheme params required post) <- maybe (reject ("unknown " ++ x)) pure (lookup x env)
      ft <- instantiate scheme
      args <- mapM (infer env) xs
      chooseInputs ft args
      (t,evaluated) <- foldM supply (ft,[]) args
      case drop (length args) params of
        [lastParam] | not (null required) -> do
          refined <- asCallback t lastParam required
          v <- newSlot False
          pure (Result refined v evaluated)
        _ -> do
          (v,ns) <- invoke entry [arg | Result _ arg _ <- args]
          let facts = concat [evidence a m | Result a m _ <- args]
          refined <- refineResult env post xs t
          pure (Result refined v (evaluated ++ filter (not . proves facts) ns))
    collect other _ = reject ("unsupported expression " ++ show other)

inferDef :: Env -> Def -> Infer Entry
inferDef env d = case defClauses d of
  [Clause _ ps body] -> do
    args <- replicateM (length ps) fresh
    formals <- replicateM (length ps) (newSlot True)
    bindings <- zipWithM (uncurry . bindPat) ps (zip args formals)
    Result result v gs <- infer (concatMap fst bindings ++ env) body
    scheme <- generalize env (foldr (~>) result args)
    let needs = simplify (concatMap snd bindings ++ gs)
    -- Share a local value. Operation summaries expose no inferred postconditions.
    pure (Entry scheme formals needs (Scalar (if null ps then Just v else Nothing)))
  _ -> reject "expected one clause"

-- Top-level annotations use fresh rigid names while checking. Restore
-- polymorphism for consumers only after that check.
advertise :: Env -> Ty -> [Expr] -> Infer Scheme
advertise env inferred es = do
  let readTy mk (EVar _ x@(c:_)) | isLower c = mk x
      readTy _ (EVar _ "Nat") = pure nat
      readTy _ (EVar _ "Bool") = pure bool
      readTy _ (EVar _ "Positive") = pure (AtLeast 1 nat)
      readTy mk (EApp (EVar _ "List") t) = List <$> readTy mk t
      readTy mk (EApp (EVar _ "NonEmpty") t) = AtLeast 1 . List <$> readTy mk t
      readTy _ e = reject ("unsupported annotation " ++ show e)
      signature mk = foldr1 (~>) <$> mapM (readTy mk) es
  declared <- signature (pure . Atom . ("rigid " ++))
  fits inferred declared
  let names (EVar _ x@(c:_)) | isLower c = [x]
      names (EApp _ t) = names t
      names _ = []
      vs = nub (concatMap names es)
  ts <- replicateM (length vs) fresh
  signature (\x -> maybe (reject "unbound annotation") pure (lookup x (zip vs ts)))
    >>= generalize env

-- Freeze the public precondition before any clients are checked.
publish :: Env -> Def -> Infer Env
publish env d = do
  Entry (Forall _ ty) params residual _ <- inferDef env d
  declared <- case (defHeader d,defSig d) of
    (Nothing,Nothing) -> pure Nothing
    (Nothing,Just _) -> pure (Just [])
    (Just h,_) -> do
      -- Use the body's unknowns. A predicate can constrain an argument
      -- even if the body itself ignores that argument.
      args <- splitArgs (length params) ty
      vars <- zipWithM (uncurry . bindPat) (hdParams h) (zip args params)
      pre <- case (hdRequires h,hdEnsures h,hdDecreasing h) of
        (Just p,Nothing,Nothing) -> pure p
        _ -> reject "only requires is supported"
      Result t fact goals <- infer (concatMap fst vars ++ env) pre
      unify t bool
      -- Check that the precondition is defined for every argument.
      unless (null (simplify (concatMap snd vars ++ goals))) (reject "partial precondition")
      pure (Just (simplify [Need [] fact]))
  outward <- resolve ty
  when (contains secret outward) (reject "private domain escapes")
  scheme <- maybe (generalize env outward) (advertise env outward) (defSig d)
  inputs <- instantiate scheme >>= splitArgs (length params)
  let bounds = concat (zipWith evidence inputs params)
  public <- case declared of
    Nothing -> pure residual
    Just conditions -> do
      let assumptions = bounds ++ [Positive q | Need [] q <- conditions]
      unless (all (proves assumptions) residual) (reject "stronger precondition needed")
      pure conditions
  let visible = [i | M [i] 0 <- params]
  unless (all (`elem` visible) (concatMap observations public))
    (reject "unexportable obligation")
  let facts = map constraint bounds ++ [constraint (Positive q) | Need [] q <- public]
  when (unsat facts) (reject "impossible input requirement")
  pure ((defName d,Entry scheme params public (Scalar Nothing)):env)
  where
    splitArgs 0 _ = pure []
    splitArgs n (Bin "→" t ts) = (t:) <$> splitArgs (n-1) ts
    splitArgs _ _ = reject "wrong arity"

-- Use the original parser on the subset below. Variables, applications,
-- pairs, natural literals, Cons, if, and ordered nonrecursive lets suffice.
check :: Bool -> String -> Either String Entry
check len = checkWith (imports len)

checkWith :: Env -> String -> Either String Entry
checkWith scope source = do
  m <- parseModule "test" source
  run $ do
    env <- foldM publish scope (modDefs m)
    case (modDefs m, env) of
      (_:_,(_,e):_) -> pure e
      _ -> reject "no definition"

-- Compare inferred public contracts modulo renaming of formal parameters.
canonical :: Entry -> (String,[Need])
canonical (Entry (Forall qs t) args gs _) = (pretty (rename t), map replace gs)
  where
    rename (U i) = maybe (U i) Atom (lookup i (zip qs (map (:[]) ['a'..'z'])))
    rename (List a) = List (rename a)
    rename (AtLeast n a) = AtLeast n (rename a)
    rename (Bin f a b) = Bin f (rename a) (rename b)
    rename a = a
    sub = rewrite (zip args (map slot [0..]))
    test (Positive x) = Positive (sub x)
    test (Nonpositive x) = Nonpositive (sub x)
    replace (Need path x) = Need (map test path) (sub x)

-- Observations are numbered from one in the printed report.
report :: [Need] -> String
report [] = ""
report gs = " requires " ++ intercalate " and " (map clause gs)
  where
    condition op (M is k) =
      intercalate " + " ["arg" ++ show (i+1) | i <- is] ++ op ++ show (-k)
    test (Positive m) = condition " > " m
    test (Nonpositive m) = condition " <= " m
    clause (Need [] q) = condition " > " q
    clause (Need ps q) = "(" ++ intercalate " and " (map test ps)
                        ++ " implies " ++ condition " > " q ++ ")"

main :: IO ()
main = do
  let first = "first (Cons x _) = x\n"
      safe = "safe xs d = if nonempty xs then first xs else d\n"
      ok label src signature goals = do
        let actual = canonical <$> check True src
        unless (actual == Right (signature,goals)) $
          fail (label ++ " inferred " ++ show actual)
        putStrLn (label ++ " " ++ signature ++ report goals)
      bad label reason outcome = case outcome of
        Left msg | reason `isInfixOf` msg -> putStrLn (label ++ " rejected: " ++ msg)
        other -> fail (label ++ " expected " ++ reason ++ ", got " ++ show other)
      no label src reason = bad label reason (canonical <$> check True src)
      need i = Need [] (slot i)
      headTy = "(List a → a)"
  ok "first" first headTy [need 0]
  no "advertised total" ("first :: List a -> a\n" ++ first) "stronger precondition"
  ok "rigid identity" "ident :: a -> a\nident x = x" "(a → a)" []
  no "inspect abstract input"
     "choose :: a -> a -> a\nchoose x y = if x then x else y" "cannot unify"
  ok "predicate fixes domain" "ignore xs requires nonempty xs\nignore xs = 0"
     "(List a → Nat)" [need 0]
  no "narrow by predicate" "ignore :: a -> Nat\nignore xs requires nonempty xs\nignore xs = 0"
     "cannot unify"
  ok "second" (first ++ "second xs = first (rest xs)") headTy [Need [] (M [0] (-1))]
  ok "combined" (first ++ "pick xs ys = first (append xs ys)")
     "(List a → (List a → a))" [Need [] (M [0,1] 0)]
  ok "default" (first ++ safe) "(List a → (a → a))" []
  ok "conditional" (first ++ "pick b xs d = if b then first xs else d")
     "(Bool → (List a → (a → a)))" [Need [Positive (slot 0)] (slot 1)]
  ok "guard through call"
     (first ++ "pick b xs d = if b then first xs else d\ntry xs d = pick (nonempty xs) xs d")
     "(List a → (a → a))" []
  ok "local closure"
     (first ++ "try xs d = let choose b = if b then first xs else d in choose (nonempty xs)")
     "(List a → (a → a))" []
  ok "guarded divisor" "ratio a b = if positive b then divide a b else 0"
     "(Nat → (Nat → Nat))" []
  ok "map" (first ++ "pick f xs = first (map f xs)")
     "((a → b) → (List a → b))" [need 1]
  bad "without length summary" "unexportable"
    (canonical <$> check False (first ++ "pick f xs = first (map f xs)"))
  ok "fresh local instances" "two n = let ident x = x in (ident n, ident 1)"
     "(a → (a × Nat))" []
  ok "captured input" "pair y = let f x = y in (f 0, f 1)" "(a → (a × a))" []
  no "conflicting capture"
     "clash y = let f x = y in (positive (f 0), nonempty (f 1))" "cannot unify"
  no "monomorphic parameter" "clash f = (f 0, f privateFlag)" "cannot unify"
  no "opaque state used as Bool" "bad x = if start then x else x" "cannot unify"
  no "private domain" "leak n = (n,start)" "private domain"
  ok "private use" "readIt x = (x,readState start)" "(a → (a × Nat))" []
  no "private guard" (first ++ "pick xs d = if privateFlag then first xs else d")
     "unexportable"
  let contract = "pick :: List a -> a -> a\npick xs d requires nonempty xs\n"
      direct = "pick xs d = first xs\n"
      fallback = "pick xs d = if privateFlag then first xs else d\n"
      client = "client xs d = pick xs d"
  ok "private guard discharged" (first ++ contract ++ fallback ++ client)
     "(List a → (a → a))" [need 0]
  ok "unused guarantee kept" (contract ++ "pick xs d = d\n" ++ client)
     "(List a → (a → a))" [need 0]
  no "stronger implementation" (first ++ contract ++ "pick xs d = first (rest xs)")
     "stronger precondition"
  no "precondition checks itself" (first ++ "f xs requires positive (first xs)\nf xs = 1")
     "partial precondition"
  ok "heads" (first ++ "heads xs = map first xs")
     "(List (NonEmpty a) → List a)" []
  ok "point-free heads" (first ++ "heads = map first")
     "(List (NonEmpty a) → List a)" []
  unless (fmap canonical (check False (first ++ "heads xs = map first xs"))
          == Right ("(List (NonEmpty a) → List a)",[])) $
    fail "callback domain inference depended on length preservation"
  let signed = "first :: NonEmpty a -> a\n" ++ first
  ok "declared callback" (signed ++ "heads xs = map first xs")
     "(List (NonEmpty a) → List a)" []
  ok "declared callback under guard" (signed ++ safe) "(List a → (a → a))" []
  no "declared callback on empty" (signed ++ "bad = first nil") "impossible"
  no "wrong declared element bound"
     (first ++ "second :: NonEmpty a -> a\nsecond xs = first (rest xs)") "stronger"
  ok "two explicit calls" "dropTwo xs = rest (rest xs)"
     "(List a → List a)" [Need [] (M [0] (-1))]
  ok "nested callback" (first ++ "nested xs = map (map first) xs")
     "(List List (NonEmpty a) → List List a)" []
  ok "two independent bounds" (first ++ "corner xs = first (map first xs)")
     "(List (NonEmpty a) → a)" [need 0]
  ok "stronger callback" (first ++ "second xs = first (rest xs)\nseconds xs = map second xs")
     "(List (AtLeast 2 List a) → List a)" []
  ok "partial application" "quotients n ds = map (divide n) ds"
     "(Nat → (List Positive → List Nat))" []
  ok "preserve selected elements" (first ++ "selected xs = selectBy first xs")
     "(List (NonEmpty Bool) → List (NonEmpty Bool))" []
  let via = first ++ "via xs f = map f xs\nheads xs = via xs first"
  ok "user combinator" via "(List (NonEmpty a) → List a)" []
  ok "known producer" (first ++ "example x = map first (singleton (singleton x))")
     "(a → List a)" []
  ok "vacuous outer list" (first ++ "example = map first nil") "List a" []
  no "empty element" (first ++ "bad = map first (singleton nil)") "cannot establish"
  ok "user application" (first ++ "apply f x = f x\nheadVia xs = apply first xs")
     headTy [need 0]
  let shared = first ++ "second xs = first (rest xs)\nboth f g x = (f x, g x)\n"
  ok "shared domain, weaker first" (shared ++ "two xs = both first second xs")
     "(List a → (a × a))" [Need [] (M [0] (-1))]
  ok "shared domain, stronger first" (shared ++ "two xs = both second first xs")
     "(List a → (a × a))" [Need [] (M [0] (-1))]
  ok "independent domains"
     (shared ++ "each f g x y = (f x, g y)\ntwo xs ys = each first second xs ys")
     "(List a → (List b → (a × b)))" [need 0,Need [] (M [1] (-1))]
  no "selector without a predicate law"
     (first ++ "bad xs = map first (selectBy nonempty xs)") "cannot establish"
  no "manufactured callback argument" (first ++ "feed f = f nil\nbad = feed first")
     "cannot establish"
  let twice = "twice f x = f (f x)\n"
  no "callback result must be reusable" (twice ++ "bad xs = twice rest xs")
     "cannot establish"
  ok "callback preserves its domain"
     (twice ++ "same :: NonEmpty a -> NonEmpty a\nsame x = x\nrun xs = twice same xs")
     "(List a → (NonEmpty a))" [need 0]
  no "unrefined signature"
     (first ++ "bad :: List (List a) -> List a\nbad xs = map first xs") "cannot establish"
  no "outer bound alone"
     (first ++ "bad :: NonEmpty (List a) -> List a\nbad xs = map first xs") "cannot establish"
  ok "explicit refinement"
     (first ++ "heads :: List (NonEmpty a) -> List a\nheads xs = map first xs")
     "(List (NonEmpty a) → List a)" []
  no "captured guard"
     (first ++ "bad b xs = let f x = if b then first x else 0 in map f xs")
     "cannot isolate"
  no "constant divisor zero" "bad n = divide n 0" "impossible"
  ok "repeated requirement" (first ++ contract ++ direct ++ "twice xs = pick xs (first xs)")
     headTy [need 0]

  checkSelection first

checkSelection :: String -> IO ()
checkSelection first = do
  -- The provider and client are parsed and checked separately. Only the
  -- checked law and the public operation signatures cross that boundary.
  let source = unlines
        [ "every p [] = 1", "every p (x:xs) = p x && every p xs"
        , "keep p xs ensures \\ys -> every p ys"
        , "keep p [] = []", "keep p (x:xs) = if p x then x : keep p xs else keep p xs" ]
  let certify name src = do
        defs <- modDefs <$> parseModule "provider" src
        case filter ((== name) . defName) defs of
          [d] -> ElementLaw.prove defs d
          _ -> Left "expected a unique provider"
      checked name src = either fail pure (certify name src)
      client proof expr = canonical <$> checkWith (importLaw proof : imports False)
                            (first ++ "compose f g x = f (g x)\n" ++ expr)
      requireTy proof expr ty = case client proof expr of
        Right (got,[]) | got == ty -> putStrLn (expr ++ " :: " ++ got)
        other -> fail (expr ++ " expected " ++ ty ++ ", got " ++ show other)
      rejectCase label reason outcome = case outcome of
        Left msg | reason `isInfixOf` msg -> putStrLn (label ++ " rejected: " ++ msg)
        Left msg -> fail (label ++ " unexpected error " ++ msg)
        Right _ -> fail (label ++ " unexpectedly accepted")
      headsTy = "(List List a → List a)"
      every = "each q [] = 1\neach q (h : t) = q h && each q t\n"
      contract = "select pred rows ensures \\out -> each pred out\n"
      structural step = every ++ contract ++ "select q [] = []\nselect q (h : t) = " ++ step
  keep <- checked "keep" source
  requireTy keep "heads = compose (map first) (keep nonempty)" headsTy
  requireTy keep "heads xs = map first (keep nonempty xs)" headsTy
  requireTy keep "eligible = keep nonempty" "(List List a → List (NonEmpty a))"
  requireTy keep "quotients n ds = map (divide n) (keep positive ds)" "(Nat → (List Nat → List Nat))"
  requireTy keep "picked p xs = keep p xs" "((a → Bool) → (List a → List a))"
  let narrow = "(((NonEmpty a) → Bool) → (List (NonEmpty a) → List a))"
  requireTy keep "restricted p xs = map first (keep p xs)" narrow
  requireTy keep "shadow nonempty xs = map first (keep nonempty xs)" narrow
  rejectCase "unrelated predicate" "cannot establish" $
    client keep "bad p = map first (keep p (singleton nil))"
  rejectCase "shadowed predicate" "cannot establish" $
    client keep "bad nonempty = map first (keep nonempty (singleton nil))"
  rejectCase "insufficient bound" "cannot establish" $
    client keep "second xs = first (rest xs)\nbad xs = map second (keep nonempty xs)"
  rejectCase "result itself may be empty" "unexportable" $
    client keep "bad xs = first (keep nonempty xs)"
  renamed <- checked "select" (structural "if q h then h : select q t else select q t")
  requireTy renamed "heads xs = map first (select nonempty xs)" headsTy
  empty <- checked "select" (every ++ contract ++ "select q rows = []")
  requireTy empty "heads xs = map first (select nonempty xs)" headsTy
  rejectCase "unchanged list" "original list" $
    certify "select" (every ++ contract ++ "select q rows = rows")
  rejectCase "wrong branch" "without establishing" $
    certify "select" (structural "if q h then select q t else h : select q t")
  rejectCase "unchecked tail" "original tail" $
    certify "select" (structural "if q h then h : t else select q t")
  rejectCase "circular proof" "proper tail" $
    certify "select" (structural "select q (h : t)")
  rejectCase "vacuous predicate" "unrecognized list predicate" $
    certify "select" ("each q rows = 1\n" ++ contract ++ "select q rows = rows")

-- | Check open definitions before emitting any first-order instances.
module Surface.Typed.Check (definitions, definitionsUsing, boundary) where

import Control.Monad (forM, forM_, foldM, unless, when, zipWithM)
import Control.Monad.Except (MonadError, liftEither, catchError, throwError)
import Control.Monad.State.Strict (StateT(..), gets, runState)
import Data.ByteString (ByteString)
import qualified Data.Graph as G
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import Data.List (intercalate, isPrefixOf, partition, stripPrefix)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import qualified Surface.ProofCache as Proof
import Surface.Resolve (fvTypedDef)
import Surface.Syntax
import qualified Surface.Semantic as Sem
import Text.Read (readMaybe)
import Surface.Typed.Data
import Surface.Typed.Environment
import qualified Surface.Typed.Equation as EQ
import Surface.Typed.Family (derive)
import Surface.Typed.Interface (requireView, solveViews, withViews)
import Surface.Typed.Types

type Checked = (Type,Expr)

boundary :: Type
boundary = pair (pair nat nat) (pair hostTree hostTree)

-- Opening a domain must not fix a pre-existing unknown to the private
-- type. Inspect the solutions of surrounding variables as well as the result.
noEscape :: [Type] -> IS.IntSet -> [Type] -> Infer ()
noEscape hidden outer outputs = do
  observed <- mapM resolve (outputs ++ map Var (IS.toList outer))
  when (any (\h -> any (mentions h) observed) hidden)
    (reject "an abstract domain escapes its scope")

variables :: Env -> Infer IS.IntSet
variables env = do
  views <- gets pendingViews
  outside (map scheme (M.elems (terms env)) ++ [mono t | View _ _ _ t <- views])

shape :: Env -> Type -> Infer Description
shape env t = do
  name <- resolve t
  case name of
    T "@shape" [T key _] | Just d <- M.lookup key (descriptions env) -> pure d
    _ -> reject ("expected a visible structure, got " ++ display name)

-- The type of a structural step is checked at a fresh child domain.
-- Only the recursive positions supply values of this domain. The two
-- operations allow keeping a subtree intact or descending with new data.
descent :: Env -> Expr -> Expr -> Infer Checked
descent env s visit = do
  d <- expression env s >>= shape env . fst
  unless (recursive d) (reject "descend needs a recursive structure")
  outer <- variables env
  child <- rigid
  args <- mapM (const fresh) (parameters d)
  let sub = slots (args !!)
      tree = sub (nameOf d)
      here = layer d sub child
  param <- fresh
  result <- fresh
  mapM_ value [tree,param,result]
  let goal = (child ~> tree) ~> (child ~> param ~> result) ~> here ~> param ~> result
  (actual,body) <- expression env visit
  unify goal actual
  noEscape [child] outer [tree,param,result]
  pure (tree ~> param ~> result,EApp (EVar (location d) "@descendLayer") body)

expression :: Env -> Expr -> Infer Checked
expression env expr = case expr of
  EUnreachable -> reject "unexpected coverage fallback before type checking"
  ENat _ -> pure (nat,expr)
  EApp (EVar _ "@literal") e@(ENat _) -> pure (nat,e)
  EVar p n -> do
    entry <- find env p n
    ty <- instantiate (scheme entry)
    pure (ty,EVar p (symbol entry))
  EApp (EApp (EVar p "assert") predicate) x -> at p "in assertion" $ do
    (t,x') <- expression env x
    value t
    test <- argument env p (t ~> bool) predicate
    pure (t,EAnn p x' test)
  EApp (EVar p "structure") (EVar _ name) -> do
    let key = "structure " ++ name
    unless (M.member key (terms env)) (reject (show p ++ ": no visible structure for " ++ name))
    expression env (EVar p key)
  EApp (EApp (EVar p "descend") s) visit -> at p "in descend" (descent env s visit)
  EApp (EVar p op) s | op `elem` ["layer","roll"] -> at p ("in " ++ op) $ do
    d <- expression env s >>= shape env . fst
    args <- mapM (const fresh) (parameters d)
    let sub = slots (args !!)
        tree = sub (nameOf d)
        body = layer d sub tree
    pure (if op == "layer" then tree ~> body else body ~> tree,EVar p "@identity")
  EApp f x -> do
    (function,f') <- expression env f
    let (site,what) = case spine f of
          (EVar p n,args) -> (p,n ++ " argument " ++ show (length args+1))
          _ -> (noPos,"application")
    ft <- resolve function
    (ty,x') <- case ft of
      T "@derive" [k] -> do
        (arg,arg') <- expression env x
        result <- at site what (shape env arg >>= \d -> specialize d k)
        pure (result,arg')
      _ -> do
        want <- fresh
        result <- fresh
        at site what (unify ft (want ~> result))
        required <- resolve want
        arg' <- at site (what ++ " expects " ++ display required) (argument env site required x)
        pure (result,arg')
    pure (ty,apply f' x')
  EPair a b -> do
    (ta,a') <- expression env a
    (tb,b') <- expression env b
    let ty = pair ta tb
    value ty
    pure (ty,EPair a' b')
  ELam p ps body -> at p "in lambda" $ do
    args <- mapM (const fresh) ps
    (env',ps') <- patternEnv env (zip ps args)
    (out,body') <- expression env' body
    -- Check the source patterns. Cons and a product both erase to
    -- PPair, but Cons alone does not cover a List.
    let coverage = if covers env [ps] then Exhaustive else NeedsProof
    pure (foldr (~>) out args,ELambda p coverage ps' body')
  ELet p ds body -> do
    -- SCC traversal visits independent roots in reverse order. Seed
    -- it with the ready bindings in reverse declaration order so that
    -- eager values start in source order, then follow dependency edges.
    let names = S.fromList (map defName ds)
        (ready,dependent) = partition (S.disjoint names . fvTypedDef) ds
    (env',ds') <- definitions Nothing M.empty env (dependent ++ reverse ready)
    (t,body') <- expression env' body
    pure (t,ELet p ds' body')
  EIf p cond yes no -> do
    (c,cond') <- expression env cond
    at p "if condition" (unify bool c)
    (a,yes') <- expression env {guarded = True} yes
    (b,no') <- expression env {guarded = True} no
    at p "if branches" (unify a b)
    pure (a,EIf p cond' yes' no')
  ECase p scrut branches -> at p "in case expression" $ do
    (t,s') <- expression env scrut
    value t
    out <- fresh
    when (null branches) (reject "case has no alternatives")
    alts <- forM branches $ \(pat,body) -> do
      (inner,ps) <- patternEnv env [(pat,t)]
      (ty,e) <- expression inner {guarded = True} body
      unify ty out
      pure (head ps,e)
    let complete = covers env [[pat] | (pat,_) <- branches]
    pure (out,ECase p s' (alts ++ [(PWild,EUnreachable) | complete]))
  EAnn p e ty -> at p "in annotation" $ do
    want <- signature (domains env) [ty] >>= open
    e' <- argument env p want e
    pure (want,e')

-- Erase saturated constructors before scheduling their fields. An
-- unapplied PackFix still denotes the kernel's identity function.
apply :: Expr -> Expr -> Expr
apply (EVar _ "@packFix") x = x
apply (EApp (EVar _ "Cons") x) y = EPair x y
apply f x = EApp f x

-- Use the caller's expected result first when constructing data. This
-- pushes field requirements such as Edit Positive down to their literal
-- source positions before the first field can commit the parameter to Nat.
argument :: Env -> Pos -> Type -> Expr -> Infer Expr
argument env site wanted source = case (wanted,spine source) of
  (T n _,(EVar p name,args))
    | n /= "->", n /= "NonEmpty"
    , Just entry <- M.lookup name (terms env)
    , Just form <- constructor entry
    , arities form !! branch form == length args -> do
        op <- instantiate (scheme entry)
        inputs <- mapM (const fresh) args
        unify op (foldr (~>) wanted inputs)
        let check (i,slot) e = do
              expected <- resolve slot
              at p (name ++ " argument " ++ show i ++ " expects " ++ display expected) $
                argument env p expected e
        fields <- zipWithM check (zip [1::Int ..] inputs) args
        pure (foldl apply (EVar p (symbol entry)) fields)
  (T "," [a,b],(EPair x y,[])) -> EPair <$> argument env site a x <*> argument env site b y
  _ -> do
    (ty,e) <- expression env source
    actual <- resolve ty
    need <- resolve wanted
    let p = case spine source of (EVar pos _,_) -> pos; _ -> site
        obligation label test = EAnn (p {posFile = posFile p ++ " [" ++ label ++ "]"}) e (EVar p test)
    case (actual,need) of
      (Var _,T k [_]) | M.member k (algebras env) ->
        requireView p actual need e
      (T child [_],T parent [_]) | child /= parent, M.member child (algebras env),
                                   M.member parent (algebras env) ->
        requireView p actual need e
      (Var _,y) | guarded env && y == positive ->
        unify actual nat >> pure (obligation "expected Positive" "@positive")
      (Var _,T "NonEmpty" [x]) | guarded env ->
        unify actual (list x) >> pure (obligation "expected NonEmpty" "@nonempty")
      (x,T "Char" []) | x == nat -> pure (obligation "expected Char" "@char")
      (x,y) | x == nat && y == positive -> pure (obligation "expected Positive" "@positive")
      (T "List" [x],T "NonEmpty" [y]) ->
        unify x y >> pure (obligation "expected NonEmpty" "@nonempty")
      _ -> supplies actual need >> pure e

-- At a callback boundary reverse the direction for inputs. A callback's
-- unknown future argument cannot be checked at the point of binding.
supplies :: Type -> Type -> Infer ()
supplies a b = do
  actual <- resolve a
  wanted <- resolve b
  case (actual,wanted) of
    (x,y) | x `elem` [positive,T "Char" []] && y == nat -> pure ()
    (T "NonEmpty" [x],T "List" [y]) -> supplies x y
    (T "->" [x,r],T "->" [y,s]) -> supplies y x >> supplies r s
    _ -> unify actual wanted

spine :: Expr -> (Expr,[Expr])
spine = go []
  where
    go args (EApp f x) = go (x:args) f
    go args f = (f,args)

-- Derivation is a binding form. A family signature uses its type
-- variables to name the independent indices of the operation.
derivingBody :: Env -> Maybe Type -> [Expr] -> Infer Checked
derivingBody env sig handlers = do
  unless (length handlers == 4) (reject "derive needs unit, product, sum and naming handlers")
  when (maybe False (any snd . slotKinds) sig)
    (reject "structural operation indices must be ordinary types")
  outer <- variables env
  unless (IS.null outer) (reject "derive requires a closed set of operation bindings")
  family <- derive sig [fst <$> expression env h | h <- handlers]
  bodies <- mapM (fmap snd . expression env) handlers
  pure (family,foldl EApp (EVar noPos "@interpretStructure") bodies)

-- A complete signature is a universal promise. First test it with
-- rigid parameters, then expose only its advertised instantiations.
promise :: IS.IntSet -> Type -> Type -> Infer Type
promise outer ty declared = do
  scoped $ do
    sk <- mapM (const rigid) (indices declared)
    unify ty (slots (sk !!) declared)
    solveLayers
    noEscape sk outer []
  advertised <- open declared
  unify ty advertised
  pure advertised

checkDef :: Maybe Type -> Bool -> Env -> IS.IntSet -> Type -> Def -> Infer (Type,Def)
checkDef method recursiveGroup env outer ty d = at (defPos d) ("in definition " ++ defName d) $ do
  sig <- case method of
    Just t -> pure (Just t)
    Nothing -> mapM (signature (domains env)) (defSig d)
  let erased = d {defSig = Nothing}
  case defClauses d of
    [Clause p [] body] | (EVar _ "derive",handlers) <- spine body -> do
      when (hasHeader d) (reject "derive cannot have a runtime contract")
      (family,e) <- derivingBody env sig handlers
      unify ty family
      pure (family,erased {defClauses = [Clause p [] e]})
    clauses -> do
      let n = defArity d
      when (n == 0 && length clauses /= 1) (reject "duplicate value definition")
      args <- mapM (const fresh) [1..n]
      out <- fresh
      unify ty (foldr (~>) out args)
      -- Known input domains determine where a partial operation must
      -- generate a proof obligation instead of narrowing a parameter.
      -- Recheck with rigid names after inference to enforce universality.
      forM_ sig $ \declared -> open declared >>= unify ty
      header <- mapM (contract env args out) (defHeader d)
      rows <- forM clauses $ \(Clause p ps body) -> at p "in clause" $ do
        (local,ps') <- patternEnv env (zip ps args)
        let scope = local {guarded = guarded local || length clauses > 1}
        expected <- resolve out
        e <- case sig of
          Just _ -> argument scope p expected body
          Nothing -> do
            (t,body') <- expression scope body
            unify t out
            pure body'
        pure (Clause p ps' e)
      resolved <- mapM resolve args
      let onlyCons i = all (\c -> case clPats c !! i of
                              PCon _ "Cons" _ -> True
                              _ -> False) clauses
          refine (T "NonEmpty" _) = True
          refine _ = not (recursiveGroup || hasPromise sig || hasPre header)
          nonempty = [i | (i,t) <- zip [0..] resolved,onlyCons i,refine t]
          eliminate i pat = case pat of
            PCon _ "Cons" [x,xs] | i `elem` nonempty -> PPair x xs
            _ -> pat
          complete = covers env [zipWith eliminate [0..] ps | Clause _ ps _ <- clauses]
          fallback = [Clause (defPos d) (replicate n PWild) EUnreachable |
                      n > 0,complete,any (any refutable . clPats) clauses]
      when (not complete && hasPromise sig && not (hasPre header))
        (reject "non-exhaustive patterns would narrow the declared signature")
      -- Refine the domain of a partial list match when used as a callback.
      -- The tail in the body remains an ordinary (possibly empty) list.
      -- A signature must remain universal after imposing method uses.
      when (hasPromise sig) (solveViews env)
      plain <- resolve ty
      let narrow i (T "->" [T "List" [x],b]) | i `elem` nonempty =
            T "NonEmpty" [x] ~> narrow (i+1) b
          narrow i (T "->" [a,b]) = a ~> narrow (i+1) b
          narrow _ t = t
          inferred = narrow 0 plain
      t <- maybe (pure inferred) (promise outer inferred) sig
      pure (t,erased {defClauses = rows ++ fallback,defHeader = header})
  where
    hasHeader def = case defHeader def of Just _ -> True; _ -> False
    hasPre h = case h >>= hdRequires of Just _ -> True; _ -> False
    hasPromise (Just _) = True
    hasPromise _ = False
    refutable PWild = False
    refutable PVar{} = False
    refutable _ = True

contract :: Env -> [Type] -> Type -> Header -> Infer Header
contract env args out h = at (hdPos h) "in contract" $ do
  (scope,ps) <- patternEnv env (zip (hdParams h) args)
  let check want e = do
        (t,e') <- expression scope e
        unify want t
        pure e'
  pre <- mapM (check bool) (hdRequires h)
  post <- mapM (check (out ~> bool)) (hdEnsures h)
  measure <- mapM (check nat) (hdDecreasing h)
  pure h {hdParams = ps,hdRequires = pre,hdEnsures = post,hdDecreasing = measure}

-- Order definitions by dependency. Within a recursive group use
-- monomorphic placeholders, generalizing only after checking every body.
definitions :: Maybe (String,Bool) -> M.Map String Type -> Env -> [Def] -> Infer (Env,[Def])
definitions = definitionsUsing Proof.verify

definitionsUsing :: MonadError String m => Proof.Checker m -> Maybe (String,Bool)
                 -> M.Map String Type -> Env -> [Def] -> StateT Store m (Env,[Def])
definitionsUsing checker owner promises initial defs = foldM group (initial,[]) groups
  where
    -- The SCC order is also the order in which independent eager lets
    -- reach the specializer. It must survive renaming their binders.
    indicesByName = M.fromList (zip (map defName defs) [0::Int ..])
    edges d = IS.toAscList (IS.fromList [i | n <- S.toList (fvTypedDef d),
                                           Just i <- [M.lookup n indicesByName]])
    groups = G.stronglyConnComp [(d,i,edges d) | (i,d) <- zip [0..] defs]
    -- Domains and interfaces are fixed while we extend the term scope.
    -- Share this digest across groups. Inference needs the linearized
    -- ancestry and field order, not the recursively nested proof trees.
    interface a = [(EQ.identity b,[(n,t) | (_,n,t) <- EQ.ownMethods b]) | b <- EQ.lineage a]
    context = Proof.fingerprint (guarded initial,domains initial,M.map (\d -> d {location = noPos}) (descriptions initial),
                                 M.map interface (algebras initial))
    name n = case owner of
      Nothing -> n
      Just (_,True) | n == "step" -> n
      Just (prefix,_) -> "@" ++ prefix ++ "." ++ n
    group (env,done) scc = do
      let ds = G.flattenSCC scc
          check = attempt name promises env ds
          -- A use can rule out the refinement that another one asks for.
          -- Then infer plain types and check each use instead.
          attempt rename types scope defs' = case owner of
            Just _ | not (guarded scope) ->
              inferGroup scc rename types scope defs' `catchError` \e ->
                inferGroup scc rename types scope {guarded = True} defs' `catchError` const (throwError e)
            _ -> inferGroup scc rename types scope defs'
      (bindings,bodies) <- case owner of
        Just scope | Proof.enabled checker -> cachedGroup checker context scope promises env ds (attempt id) check
        _ -> infer check
      pure (extend env [(n,Entry (name n) sig Nothing) | (n,sig) <- bindings],done ++ bodies)
    inferGroup scc name promises env ds = do
      outer <- variables env
      entries <- forM ds $ \d -> do
        let n = defName d
        when (Sem.special n)
          (reject (show (defPos d) ++ ": reserved binding " ++ n))
        ty <- fresh
        when (name n == "step" && isMain) $ do
          state <- fresh
          result <- fresh
          unify ty (boundary ~> pair state result)
        pure (n,binding (name n) ty)
      let recEnv = extend env entries
          check d = do
            let n = defName d
            v <- find recEnv (defPos d) n >>= instantiate . scheme
            let (recursiveGroup,scope) = case scc of
                  G.AcyclicSCC _ -> (False,env)
                  _ -> (True,recEnv)
            (t,body) <- checkDef (M.lookup n promises) recursiveGroup scope outer v d
            pure (n,t,body {defName = name n})
      (checked,views) <- withLayers (defPos (head ds)) (intercalate ", " (map defName ds))
                           (withViews env outer (mapM check ds))
      inherited <- variables env
      bindings <- forM checked $ \(n,t,d) -> do
        sig <- at (defPos d) ("in definition " ++ n) (generalize inherited t)
        pure (n,sig)
      -- Erasure makes lists and natural numbers look alike. Preserve
      -- just the argument positions licensed by the inferred scheme.
      let inputs (T "->" [a,b]) = a : inputs b
          inputs _ = []
          ranks d (Forall _ _ t) =
            [i | (i,a) <- zip [0..] (take (defArity d) (inputs t)), a == nat || a == positive]
          annotate (_,_,d) (_,sig) = case scc of
            G.CyclicSCC _ -> d {defRankArgs = ranks d sig}
            _ -> d
      pure (bindings,views ++ zipWith annotate checked bindings)
    isMain = maybe False snd owner

-- A top-level group generalizes its own variables. Never replay a group
-- that could refine an enclosing variable or defer a view to its caller.
type GroupResult = ([(String,Scheme)],[Def])

mapScheme :: (Int -> Int) -> Scheme -> Scheme
mapScheme f (Forall vs constrained ty) = Forall (map f vs) (IS.map f constrained) (go ty)
  where
    go (Var i) = Var (f i)
    go (T n xs) = T n (map go xs)
    go t = t

-- Closed imports can share the same negative binder numbers. Instantiation
-- replaces them before unification, and the group's own supply starts at 0.
canonicalEntry :: Entry -> Entry
canonicalEntry e = e {scheme = mapScheme (numbers IM.!) (scheme e)}
  where
    Forall bound _ _ = scheme e
    numbers = IM.fromList (zip bound [-1,-2..])

cachedGroup :: MonadError String m => Proof.Checker m -> ByteString -> (String,Bool)
            -> M.Map String Type -> Env -> [Def]
            -> (M.Map String Type -> Env -> [Def] -> Infer GroupResult)
            -> Infer GroupResult -> StateT Store m GroupResult
cachedGroup checker context (owner,main) promises env ds check raw = StateT $ \s ->
  let closed e = case scheme e of
        Forall bound _ ty -> IS.isSubsetOf (free ty) (IS.fromList bound)
      fresh = liftEither (runStateT raw s)
      start = counter s
      names = map defName ds
      label = "infer " ++ owner ++ "." ++ intercalate "," names
      -- Leave intrinsic operators and constructor tags nominal. Other
      -- dependencies are identified by first use and their closed type.
      global n = not (Sem.special n || (main && n == "step")) &&
        (elem n names || case M.lookup n (terms env) of
          Just e -> elem '.' (symbol e) && not (isJust (constructor e))
          _ -> False)
      (group,origins) = runState (mapM (Sem.canonical True global) ds) Sem.empty
      key = Sem.referenceKey origins
      expected = M.fromList [(key n,t) | n <- names, Just t <- [M.lookup n promises]]
      used = S.unions (map fvTypedDef group)
      relevant n e = S.member n used || isJust (constructor e) || isPrefixOf "structure " n
      implicit = M.filterWithKey relevant (terms env)
      imports = [(key n,e) | n <- Sem.references origins, notElem n names,
                             Just e <- [M.lookup n (terms env)]]
      inputs = M.map canonicalEntry (M.union
        (M.fromList [(k,e {symbol = k}) | (k,e) <- imports]) implicit)
      shapes = M.elems (descriptions env)
      shapeSites = IM.fromList (zip [0..] (map location shapes))
      desc = M.fromAscList [(k,d {location = Pos "shape" i 0}) |
                             (i,(k,d)) <- zip [0..] (M.toAscList (descriptions env))]
      scope = env {terms = inputs, descriptions = desc}
      input = (group,expected,context,inputs)
      compute = do
        let isolated = emptyStore {visibleLayers = visibleLayers s, layerInterfaces = layerInterfaces s}
        (result,next) <- liftEither (runStateT (check expected scope group) isolated)
        pure (result,counter next)
      -- Only the closed schemes and generated definitions escape. Private
      -- unification solutions cannot be reached by subsequent groups.
      replay = do
        ((bindings,bodies),size) <- Proof.memo checker label "infer/10/" input compute
        let symbols = M.fromList ([(key n,"@" ++ owner ++ "." ++ n) | n <- names,global n] ++
                                  [(k,symbol e) | (k,e) <- imports])
            name n | Just suffix <- stripPrefix "@@view." n, Just i <- readMaybe suffix =
                       "@@view." ++ show (start+i)
                   | otherwise = M.findWithDefault (Sem.originalName origins n) n symbols
            pos p | p == noPos = p
                  | isPrefixOf "<builtin>" (posFile p) = p
                  | posFile p == "shape" = shapeSites IM.! posLine p
                  | Just v <- stripPrefix "<@@view." (posFile p) =
                      original {posFile = "<" ++ name ("@@view." ++ init v) ++ ">"}
                  | otherwise = original {posFile = posFile original ++ posFile p}
              where original = Sem.originalPos origins p
            result = ([(Sem.originalName origins n,mapScheme (+start) ty) | (n,ty) <- bindings],
                      map (Sem.mapDef pos name) bodies)
        pure (result,s {counter = start + size})
  in if null (pendingViews s) && all closed (terms env)
       then catchError replay (const fresh) -- report failures in the original vocabulary
       else fresh

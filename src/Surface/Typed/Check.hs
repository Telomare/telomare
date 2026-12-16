-- | Check open definitions before emitting any first-order instances.
module Surface.Typed.Check (definitions, boundary) where

import Control.Monad (forM, forM_, foldM, unless, when, zipWithM)
import Control.Monad.State.Strict (gets)
import qualified Data.Graph as G
import qualified Data.IntSet as IS
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Surface.Resolve (fvDef)
import Surface.Syntax
import Surface.Typed.Data
import Surface.Typed.Environment
import Surface.Typed.Family (derive)
import Surface.Typed.Interface (requireView, solveViews, withViews)
import Surface.Typed.Types

type Checked = (Type,Expr)

boundary :: Type
boundary = pair (pair nat nat) (pair raw raw)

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
    pure (foldr (~>) out args,ELam p ps' body')
  ELet p ds body -> do
    (env',ds') <- definitions Nothing M.empty env ds
    (t,body') <- expression env' body
    pure (t,ELet p ds' body')
  EIf p cond yes no -> do
    (c,cond') <- expression env cond
    at p "if condition" (unify bool c)
    -- Nat checks a raw host tree. Only the successful branch can use
    -- this particular variable as a numeral.
    let refined = case cond of
          EApp (EVar _ "Nat") (EVar _ n)
            | Just e <- M.lookup n (terms env) -> extend env [(n,e {scheme = mono nat})]
          _ -> env
    (a,yes') <- expression refined {guarded = True} yes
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
    pure (out,ECase p s' (alts ++ [(PWild,ENat 0) | complete]))
  EAnn p e ty -> at p "in annotation" $ do
    want <- signature (domains env) [ty] >>= open
    e' <- argument env p want e
    pure (want,e')

-- Saturated list and raw constructors have exactly the pair layout.
-- Emit a pair directly to preserve the evaluation order of its fields.
apply :: Expr -> Expr -> Expr
apply (EApp (EVar _ n) x) y | n == "Cons" || n == "RawPair" = EPair x y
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
          fallback = [Clause (defPos d) (replicate n PWild) (ENat 0) |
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
definitions owner promises initial defs = foldM group (initial,[]) groups
  where
    groups = G.stronglyConnComp [(d,defName d,S.toList (fvDef d)) | d <- defs]
    name n = case owner of
      Nothing -> n
      Just (_,True) | n == "step" -> n
      Just (prefix,_) -> "@" ++ prefix ++ "." ++ n
    group (env,done) scc = do
      let ds = G.flattenSCC scc
      outer <- variables env
      entries <- forM ds $ \d -> do
        let n = defName d
        when (n `elem` ["assert","derive","structure","layer","roll","descend","Nat","False","True","L","R",
                        "Unit","Cons","Nil","RawPair","RawZero"])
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
      (checked,views) <- withViews env outer (mapM check ds)
      inherited <- variables env
      bindings <- forM checked $ \(n,t,_) -> do
        sig <- generalize inherited t
        pure (n,Entry (name n) sig Nothing)
      pure (extend env bindings,done ++ views ++ [d | (_,_,d) <- checked])
    isMain = maybe False snd owner

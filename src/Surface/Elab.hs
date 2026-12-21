-- | Elaboration of the surface language to first-order IR.
--
-- This is specialization (spec item 10) done as partial evaluation: function
-- values exist only here, at compile time. Non-recursive definitions are
-- unfolded; each recursive definition becomes one instance per distinct
-- shape of its function-valued arguments (10.5). Pattern matching becomes
-- zero or equality tests, and contracts become proof obligations in the IR (item 9).
module Surface.Elab (elaborate, elaborateProof, elaborateTest, elaboratePredicate, specialize) where

import Control.Monad
import Control.Monad.Except (MonadError, liftEither, catchError)
import Control.Monad.State.Strict
import Data.List (findIndex, sortOn)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import qualified Data.Map as M
import Data.Maybe (catMaybes, fromMaybe, isJust, mapMaybe)
import qualified Data.Set as S
import Numeric.Natural (Natural)

import Core.Library (Prim (..), primVal)
import Core.Value
import qualified Surface.Descent as Descent
import Surface.IR
import qualified Surface.ProofCache as Proof
import Surface.Resolve
import qualified Surface.Semantic as Sem
import Surface.Syntax

-- Compile-time values --------------------------------------------------------

data V
  = VAtom Atom
  | VEmpty Name  -- known zero, with its scrutinee still available for calls
  | VJoin Name Int V V  -- emitted conditional, number of leaves and arm results
  | VPair V V (Maybe Name)
    -- ^ a pair whose parts are known; perhaps already built in a variable
  | VFun Code [V]                 -- ^ a function with some arguments applied
  | VPending                      -- ^ function choice awaiting its enclosing match or if
  | VUnreachable                  -- ^ no result on an impossible match
  | VUnset String                 -- ^ a definition not evaluated yet

data Code
  = CDef DefRef
  | CLam Pos LambdaMatch Env [Pat] Expr
  | COp String
  | CProj Bool
  | CCon String Natural Int Bool
  | CSusp Pos Env Expr            -- ^ a conditional whose branches are functions

data DefRef = DefRef { drDef :: Def, drEnv :: Env, drRec :: Bool, drIsNat :: Bool }

data Binding
  = BVal Int V
  | BDef DefRef
  | BCon String Natural Int Bool  -- ^ name, tag, arity, bare numeral (9.3b)

type Env = M.Map String Binding

data Shape = SDyn | SConst Natural | SSeen Int | SFun CodeKey [Shape] [Shape]
  deriving (Eq, Ord)

data CodeKey = KDef Pos | KLam Pos | KOp String | KProj Bool | KCon String | KSusp Pos
  deriving (Eq, Ord)

-- Deepest callback and number of increases along the active chain of
-- specializations of one recursive definition.
data Growth = Growth !Int !Int

-- Monad ----------------------------------------------------------------------

-- Shared by every helper and branch of the final retry. Only statements
-- emitted while expanding a helper count against the size limit.
data Unfold = Unfold
  { unfoldTargets :: S.Set Shape
  , callsLeft :: !Int
  , stmtsLeft :: !Int
  , expanding :: Bool
  }

data ES = ES
  { esProof :: Bool
  , esNext :: !Int
  , esBlock :: [Stmt]                    -- ^ current block, reversed
  , esRetry :: S.Set Shape              -- ^ specializations selected for a retry
  , esMatches :: IS.IntSet              -- ^ instances with an immediate match to split
  , esUnfold :: Maybe Unfold
  , esCanSplit :: Bool                  -- ^ in a retried body, outside another split
  , esInsts :: IM.IntMap Inst
  , esRanks :: IM.IntMap [Name]          -- ^ eligible projections after flattening callbacks
  , esKeys :: M.Map Shape Int
  , esGrowth :: M.Map Pos Growth
  , esOverride :: IM.IntMap V
  , esMatched :: M.Map Name (V,V)       -- ^ children in the current nonzero match arms
  , esCur :: Maybe (Int, Maybe Atom)     -- ^ instance being built, its measure
  , esDepth :: !Int
  , esPos :: Pos
  , esFv :: M.Map Pos (S.Set String)
  , esRec :: S.Set Pos
  , esModules :: M.Map String Module
  , esModEnvs :: M.Map String (Maybe Env)
  , esPrelude :: Env
  }

type M = StateT ES (Either String)

err :: String -> M a
err msg = gets esPos >>= \p -> errAt p msg

errAt :: Pos -> String -> M a
errAt p msg = lift (Left (show p ++ ": " ++ msg))

freshInt :: M Int
freshInt = state (\s -> (esNext s, s { esNext = esNext s + 1 }))

freshName :: String -> M Name
freshName base = do
  n <- freshInt
  pure (base ++ "_" ++ show n)

emit :: Stmt -> M ()
emit s = do
  st <- get
  let push = st { esBlock = s : esBlock st }
  case esUnfold st of
    Just u | expanding u -> do
      when (stmtsLeft u == 0) (err "callback expansion too large")
      put push { esUnfold = Just u { stmtsLeft = stmtsLeft u - 1 } }
    _ -> put push

emitLet :: Rhs -> M Atom
emitLet rhs = do
  x <- freshName "v"
  emit (SLet x rhs)
  pure (AVar x)

-- Propagate a dynamic choice through nested pattern tests until the
-- enclosing expression can suspend it. Only a complete closure may be
-- bound or passed on as an argument.
suspendChoice :: M V -> M V -> M V
suspendChoice choice suspend = do
  result <- choice
  case result of
    VPending -> suspend
    _ -> pure result

-- The arms have already checked this application. Save the tested value
-- and the evaluated arguments so the next application can continue it.
-- Keep the arguments on VFun so recursive specialization sees them too.
saveChoice :: Pos -> Env -> V -> (Expr -> Expr) -> [V] -> M V
saveChoice p env test rebuild args = do
  i <- freshInt
  let env' = M.insert "%choice" (BVal i (plain test)) env
      code = CSusp p env' (rebuild (EVar p "%choice"))
  pure (VFun code (map plain args))

unresolvedChoice :: M a
unresolvedChoice = err "a conditional chooses between functions where a runtime value is needed"

natV' :: Natural -> V
natV' n = VAtom (ANat n)

isFun :: V -> Bool
isFun (VFun _ _) = True
isFun VPending = True
isFun _ = False

toAtom :: V -> M Atom
toAtom v = case v of
  VAtom a -> pure a
  VEmpty{} -> pure (ANat 0)
  VUnreachable -> pure (ANat 0)
  VJoin n _ _ _ -> pure (AVar n)
  VPair _ _ (Just n) -> pure (AVar n)
  VPair a b Nothing -> do
    a' <- toAtom a
    b' <- toAtom b
    case (a', b') of
      (ANat 0, ANat k) -> pure (ANat (k + 1))
      _ -> emitLet (RPair a' b')
  VFun _ _ -> err "a function is used where a runtime value is needed (spec 10.4: \
                  \functions cannot be stored in data, state or output)"
  VPending -> unresolvedChoice
  VUnset n -> err ("definition " ++ n ++ " depends on itself")

containsFun :: V -> Bool
containsFun v = case v of
  VPair a b _ -> containsFun a || containsFun b
  _ -> isFun v

-- | Prepare a value for binding to a variable: build known pairs once, so
-- that every use shares the cell (13.8). Unused ones are removed later.
bindVal :: V -> M V
bindVal v = case v of
  VPending -> unresolvedChoice
  VJoin{} -> pure (plain v)
  VPair a b Nothing | not (containsFun v) -> do
    at <- toAtom v
    pure (case at of
      AVar n -> VPair a b (Just n)
      _ -> VAtom at)
  _ -> pure v

freshBinding :: V -> M Binding
freshBinding v = do
  i <- freshInt
  v' <- bindVal v
  pure (BVal i v')

-- | Run a computation in a block of its own.
inBlock :: M V -> M ([Stmt], Either () Atom)
inBlock m = do
  (stmts,r,_) <- arm m
  pure (stmts,r)

arm :: M V -> M ([Stmt], Either () Atom, V)
arm m = do
  saved <- gets esBlock
  modify (\s -> s { esBlock = [] })
  v <- m
  r <- if isFun v then pure (Left ()) else Right <$> toAtom v
  stmts <- gets (reverse . esBlock)
  modify (\s -> s { esBlock = saved })
  pure (stmts, r, v)

-- Only direct consumption may move a binding. Lose that permission at
-- stores, captures and data fields. Ordinary atom uses are unchanged.
plain :: V -> V
plain (VJoin n _ _ _) = VAtom (AVar n)
plain v = v

-- Bound copies of the consumer per match. Opaque leaves cannot expose
-- a constructor, so leave the conditional intact in that case.
maxMatchLeaves :: Int
maxMatchLeaves = 16

matchLeaves :: V -> Int
matchLeaves (VJoin _ w _ _) = w
matchLeaves VPair{} = 1
matchLeaves VEmpty{} = 1
matchLeaves (VAtom (ANat _)) = 1
matchLeaves _ = maxMatchLeaves + 1

-- | Branch on a runtime value: first computation if it is nonzero.
branchIf :: Atom -> M V -> M V -> M V
branchIf c mt me = do
  (st, vt, t) <- arm mt
  (se, ve, e) <- arm me
  case (vt, ve) of
    -- A failed match produces no competing function. Check the failure
    -- path first, then keep the successful arm's captures in scope.
    (Left (), _) | VUnreachable <- e -> checks [] se >> retain st t
    (_, Left ()) | VUnreachable <- t -> checks st [] >> retain se e
    (Right at, Right ae)
      | null st && null se && at == ae -> pure (VAtom at)
      | otherwise -> do
          a <- emitLet (RIf c (Block st at) (Block se ae))
          -- Discover immediate matches on the first attempt. Retaining a
          -- join until its first use does not move the consumer yet.
          enabled <- gets (\s -> esCanSplit s || (S.null (esRetry s) && isJust (esCur s)))
          let yes = runtime t
              no = runtime e
              w = matchLeaves yes + matchLeaves no
          pure $ case a of
            AVar n | enabled && w <= maxMatchLeaves -> VJoin n w yes no
            _ -> VAtom a
    _ -> do
      -- Building a function is eager even when it is never applied.
      -- Keep failures, assertions and calls under their original guards.
      -- The unused result disappears after verification (spec 5.2).
      checks st se
      pure VPending
  where
    checks yes no = unless (null yes && null no) $
      void (emitLet (RIf c (Block yes (ANat 0)) (Block no (ANat 0))))
    -- The arm already charged these statements to the unfolding budget.
    retain stmts v = do
      modify (\s -> s { esBlock = reverse stmts ++ esBlock s })
      pure v
    -- A data join must describe the actual atoms emitted into the IR.
    runtime VUnreachable = natV' 0
    runtime v = v

-- Evaluation -----------------------------------------------------------------

lookupVar :: Env -> Pos -> String -> M V
lookupVar env p x = case M.lookup x env of
  Just (BVal i v) -> do
    ov <- gets (IM.lookup i . esOverride)
    case fromMaybe v ov of
      VUnset n -> errAt p ("definition " ++ n ++ " is used before it has a value (cyclic definitions)")
      v' -> pure v'
  Just (BDef r) -> pure (VFun (CDef r) [])
  Just (BCon n tag ar bare)
    | ar == 0 -> pure (conValue tag bare [])
    | otherwise -> pure (VFun (CCon n tag ar bare) [])
  Nothing
    | x `elem` ["fst", "snd"] -> pure (VFun (CProj (x == "snd")) [])
    | x `elem` builtinNames -> pure (VFun (COp x) [])
    | otherwise -> errAt p ("unbound name " ++ x)

conValue :: Natural -> Bool -> [V] -> V
conValue tag bare args
  | bare = natV' tag
  | otherwise = VPair (natV' tag) (foldr (\a b -> VPair (plain a) b Nothing) (natV' 0) args) Nothing

arity :: Code -> Int
arity c = case c of
  CDef r -> defArity (drDef r)
  CLam _ _ _ ps _ -> length ps
  COp _ -> 2
  CProj _ -> 1
  CCon _ _ n _ -> n
  CSusp {} -> 1  -- resume on any new argument, forwarding the full list

eval :: Env -> Expr -> [V] -> M V
eval env e args = case e of
  EVar p "@universal" -> do
    proof <- gets esProof
    unless proof (errAt p "symbolic input outside an interface proof")
    x <- freshName "arbitrary"
    emit (SUniversal x)
    apply (VAtom (AVar x)) args
  EVar p x -> do
    modify (\s -> s { esPos = p })
    v <- lookupVar env p x
    apply v args
  ENat n -> apply (natV' n) args
  -- Only real branches can receive outstanding arguments.
  EUnreachable -> pure VUnreachable
  EApp f a -> do
    av <- suspendChoice (eval env a []) unresolvedChoice
    eval env f (av : args)
  ELambda p coverage ps b -> apply (VFun (CLam p coverage env ps b) []) args
  ELet _ ds b -> do
    env' <- bindStore env [] ds
    eval env' b args
  EPair a b -> do
    av <- eval env a []
    bv <- eval env b []
    apply (VPair (plain av) (plain bv) Nothing) args
  EAnn p x pr -> do
    v <- eval env x [] >>= bindVal
    condition True p "the value must satisfy its annotation" (eval env pr [v])
    apply v args
  EIf p c t el -> do
    cv <- eval env c []
    case cv of
      VFun _ _ -> errAt p "the condition is a function"
      VUnset _ -> errAt p "cyclic definition"
      VPair {} -> eval env t args
      VEmpty{} -> eval env el args
      VAtom (ANat n) -> eval env (if n > 0 then t else el) args
      _ -> do
        a <- toAtom cv
        let normal = branchIf a (eval env t args) (eval env el args)
        suspendChoice normal (saveChoice p env cv (\x -> EIf p x t el) args)
  ECase p s alts -> do
    v <- eval env s []
    sv <- case v of VJoin{} -> pure v; _ -> bindVal v
    let rows = [ Row [pt] env (\env' as -> eval env' b as) | (pt, b) <- alts ]
        failK = do
          emit (SFail (Oblig p "no alternative of this case matches"))
          pure (natV' 0)
        normal = matchRows p [sv] rows failK args
    suspendChoice normal (saveChoice p env sv (\x -> ECase p x alts) args)

apply :: V -> [V] -> M V
apply v [] = pure v
apply v args = case v of
  VUnreachable -> pure VUnreachable
  VFun code have ->
    let allArgs = have ++ args
        n = arity code
    in if length allArgs < n then pure (VFun code (map plain allArgs))
       else let (now, later) = splitAt n allArgs in reduce code now later
  _ -> err "a value that is not a function is applied to an argument"

deeper :: M a -> M a
deeper m = do
  d <- gets esDepth
  when (d > 300) $
    err "specialization does not terminate here: a function keeps unfolding into itself \
        \without going through a named recursive definition"
  modify (\s -> s { esDepth = d + 1 })
  r <- m
  modify (\s -> s { esDepth = d })
  pure r

reduce :: Code -> [V] -> [V] -> M V
reduce code now later = case code of
  CLam p coverage env ps body -> deeper $
    -- An impossible encoding has no result to apply to later arguments.
    -- Keep the normal matcher for binding fields.
    let failed = case coverage of
          Exhaustive -> pure VUnreachable
          NeedsProof -> do
            emit (SFail (Oblig p "the argument does not match the lambda's pattern"))
            pure VUnreachable
    in matchRows p now [Row ps env (\env' as -> eval env' body as)] failed later
  CDef r -> callDef r now later
  COp op -> do
    r <- case now of
      [a, b] -> binop op a b
      _ -> err "operator arity"
    apply r later
  CProj second -> do
    r <- case now of
      [VPair a b _] -> pure (if second then b else a)
      [VEmpty{}] -> pure (natV' 0)
      [VAtom (ANat n)] -> pure (natV' (if second && n > 0 then n - 1 else 0))
      [VAtom a@(AVar n)] -> do
        matched <- gets (M.lookup n . esMatched)
        case matched of
          Just (l,r) -> pure (if second then r else l)
          Nothing -> project a
      [x] -> toAtom x >>= project
      _ -> err "projection arity"
    apply r later
    where
      project a = VAtom <$> emitLet (if second then RSnd a else RFst a)
  CCon _ tag _ bare -> apply (conValue tag bare now) later
  CSusp _ env e -> eval env e (now ++ later)

binop :: String -> V -> V -> M V
binop op a b = do
  x <- toAtom a
  y <- toAtom b
  let prim p u w = case (u, w) of
        (ANat m, ANat n) -> pure (fromVal (primVal p (pairV (natV m) (natV n))))
        _ -> VAtom <$> emitLet (RPrim p u w)
      fromVal val = case val of
        N n -> natV' n
        P l r -> VPair (fromVal l) (fromVal r) Nothing
      notV v = do
        u <- toAtom v
        prim PEq u (ANat 0)
      proj second v = case v of
        VPair l r _ -> pure (if second then r else l)
        _ -> do
          u <- toAtom v
          VAtom <$> emitLet (if second then RSnd u else RFst u)
  case op of
    "+" -> prim PAdd x y
    "-" -> prim PMonus x y
    "*" -> prim PMul x y
    "<" -> prim PLt x y
    ">" -> prim PLt y x
    "<=" -> prim PLt y x >>= notV
    ">=" -> prim PLt x y >>= notV
    "==" -> prim PEq x y
    "/=" -> prim PEq x y >>= notV
    "/" -> prim PDivmod x y >>= proj False
    "%" -> prim PDivmod x y >>= proj True
    _ -> err ("unknown operator " ++ op)

-- | Emit a condition as an obligation (True) or an assumption (False).
-- The code that computes it stays in a block of its own: it exists only
-- for the proof.
condition :: Bool -> Pos -> String -> M V -> M ()
condition prove p what m = do
  (stmts, r) <- inBlock m
  case r of
    Left () -> errAt p "a contract evaluates to a function; it should be a condition"
    -- A constant result can still have obligations in its computation.
    Right (ANat n) | n > 0, null stmts -> pure ()
    Right a -> emit (if prove then SOblig (Oblig p what) (Block stmts a) else SAssume (Block stmts a))

-- Pattern matching -----------------------------------------------------------

data Row = Row [Pat] Env (Env -> [V] -> M V)

-- | Head-normal form of a pattern: variable, wildcard, zero or pair.
headPat :: Env -> Pat -> M Pat
headPat env p = case p of
  PCheckedNat n -> headPat env (PNat n)
  PNat n | n > 0 -> pure (PPair (PNat 0) (PNat (n - 1)))
  PCon q c ps -> case M.lookup c env of
    Just (BCon _ tag ar bare)
      | length ps /= ar ->
          errAt q ("constructor " ++ c ++ " takes " ++ show ar ++ " arguments")
      | bare -> headPat env (PNat tag)
      | otherwise -> pure (PPair (PNat tag) (foldr PPair (PNat 0) ps))
    _ -> errAt q (c ++ " is not a constructor")
  _ -> pure p

refutable :: Pat -> Bool
refutable p = case p of
  PVar _ _ -> False
  PWild -> False
  _ -> True

setAt :: Int -> a -> [a] -> [a]
setAt i x xs = take i xs ++ [x] ++ drop (i + 1) xs

-- Aliases of the scrutinee can reuse the fields in the nonzero arm.
withChildren :: Name -> (V -> V -> M a) -> M a
withChildren n action = do
  l <- VAtom <$> emitLet (RFst (AVar n))
  r <- VAtom <$> emitLet (RSnd (AVar n))
  outer <- gets esMatched
  modify (\s -> s { esMatched = M.insert n (l,r) outer })
  result <- action l r
  modify (\s -> s { esMatched = outer })
  pure result

-- After a successful row test only the paths to the binders matter.
-- Keep their pair tests so direct descent can see each parent of a
-- recursive argument, without having to reconstruct it from the Boolean.
bindingPath :: Env -> Pat -> M Pat
bindingPath env pat = case pat of
  PVar{} -> pure pat
  PPair a b -> do
    l <- bindingPath env a
    r <- bindingPath env b
    pure $ case (l,r) of
      (PWild,PWild) -> PWild
      _ -> PPair l r
  PCon{} -> headPat env pat >>= bindingPath env
  _ -> pure PWild

matchRows :: Pos -> [V] -> [Row] -> M V -> [V] -> M V
matchRows p vs rows failK args = case rows of
  [] -> failK
  Row pats env body : later -> do
    pats' <- mapM (headPat env) pats
    case findIndex refutable pats' of
      Nothing -> do
        env' <- foldM bindPat env (zip pats' vs)
        body env' args
      Just c -> case vs !! c of
        VUnreachable -> pure VUnreachable
        VPending -> unresolvedChoice
        VFun _ _ -> errAt p "a function cannot be matched against a pattern"
        VUnset _ -> errAt p "cyclic definition"
        v | PCheckedNat n <- pats !! c, all (numeric c) rows -> literal c n v
        -- Each failed test can compile a later wildcard row again.
        -- Test this row in isolation so all failures share one continuation.
        VAtom AVar{} | compound (pats !! c)
                     , let column = [ps !! c | Row ps _ _ <- later]
                     , any (not . refutable) column
                     , all (canMiss (pats !! c)) column
                     , and (zipWith dynamic pats vs) -> do
          let test = Row pats env (\_ _ -> pure (natV' 1))
              yes = do
                paths <- mapM (bindingPath env) pats
                matchRows p vs [Row paths env body] (pure VUnreachable) args
              no = matchRows p vs later failK args
          flag <- matchRows p vs [test] (pure (natV' 0)) [] >>= toAtom
          case flag of
            ANat 0 -> no
            ANat _ -> yes
            _ -> branchIf flag yes no
        VAtom (ANat 0) -> emptyCase c
        VEmpty{} -> emptyCase c
        VAtom (ANat n) -> pairCase c (natV' 0) (natV' (n - 1))
        VPair a b _ -> pairCase c a b
        v@(VJoin n _ _ _) -> do
          st <- get
          let resume x = matchRows p (setAt c x vs) rows failK args
          if not (esCanSplit st) then do
            case (esCur st,esBlock st) of
              (Just (i,_),SLet x RIf{} : _) | x == n ->
                put st { esMatches = IS.insert i (esMatches st) }
              _ -> pure ()
            resume (plain v)
          else do
            modify (\s -> s { esCanSplit = False })
            result <- splitMatch resume v
            case result of
              -- A split consumes the scrutinee's binding. A suspended
              -- case will need it again when the function is applied.
              VPending -> put st >> resume (plain v)
              _ -> do
                modify (\s -> s { esCanSplit = True })
                pure result
        VAtom a@(AVar n) -> do
          -- A helper such as tail may match a parameter already known
          -- to be a pair. Joining its result with the impossible zero
          -- arm would lose the child's origin. Still match both fields.
          let resume v = matchRows p (setAt c v vs) rows failK args
              pair l r = resume (VPair l r (Just n))
          matched <- gets (M.lookup n . esMatched)
          case matched of
            Just (l,r) -> pair l r
            Nothing -> branchIf a (withChildren n pair) (resume (VEmpty n))
  where
    -- Reserve the extra branch for tests on both fields with further
    -- tests inside one of them. A plain list prefix has just one path.
    compound (PPair l r) = refutable l && refutable r && (nested l || nested r)
    compound _ = False
    nested (PPair l r) = refutable l || refutable r
    nested _ = False
    -- A later pattern needs some way to miss the first. Otherwise keep
    -- specializing the rows together so a shadowed clause cannot introduce
    -- an unreachable recursive call or proof obligation.
    canMiss (PPair l r) (PPair a b) = canMiss l a || canMiss r b
    canMiss (PNat n) (PNat m) = n /= m
    canMiss a b = refutable a && not (refutable b)
    -- Leave known shapes, function values and pending joins to specialization.
    dynamic _ (VAtom AVar{}) = True
    dynamic pat _ = not (refutable pat)
    -- PEq compares spine lengths. Only checked Nat literals establish
    -- that this is exact. Constructor encodings and raw patterns still
    -- require the structural matcher.
    numeric c (Row ps _ _) = case ps !! c of
      PCheckedNat{} -> True
      pat -> not (refutable pat)
    literal c n v = do
      a <- toAtom v
      let hit m (Row ps e k) = case ps !! c of
            PCheckedNat j | m == j -> Just (Row (setAt c PWild ps) e k)
                          | otherwise -> Nothing
            _ -> Just (Row ps e k)
          miss (Row ps _ _) = case ps !! c of
            PCheckedNat j -> j /= n
            _ -> True
          yes m = matchRows p vs (mapMaybe (hit m) rows) failK args
          no = matchRows p vs (filter miss rows) failK args
      case a of
        ANat m -> yes m
        _ | n == 0 -> branchIf a no (yes 0)
          | otherwise -> do
              eq <- emitLet (RPrim PEq a (ANat n))
              branchIf eq (yes n) no
    emptyCase c = do
      rows' <- catMaybes <$> mapM (specZero c) rows
      matchRows p vs rows' failK args
    pairCase c a b = do
      rows' <- catMaybes <$> mapM (specPair c) rows
      matchRows p (vs ++ [a, b]) rows' failK args
    specZero c (Row pats env body) = do
      pt <- headPat env (pats !! c)
      pure (case pt of
        PVar _ _ -> Just (Row pats env body)
        PWild -> Just (Row pats env body)
        PNat 0 -> Just (Row (setAt c PWild pats) env body)
        _ -> Nothing)
    specPair c (Row pats env body) = do
      pt <- headPat env (pats !! c)
      pure (case pt of
        PVar _ _ -> Just (Row (pats ++ [PWild, PWild]) env body)
        PWild -> Just (Row (pats ++ [PWild, PWild]) env body)
        PPair l r -> Just (Row (setAt c PWild pats ++ [l, r]) env body)
        PNat _ -> Nothing
        PCheckedNat _ -> Nothing
        PCon {} -> Nothing)

-- A final conditional can be opened without moving any intervening
-- checks. Reuse each arm's statements once, then continue its match.
splitMatch :: (V -> M V) -> V -> M V
splitMatch resume v@(VJoin n _ t e) = do
  ss <- gets esBlock
  case ss of
    SLet x (RIf c (Block ts _) (Block es _)) : rest | n == x -> do
      modify (\s -> s { esBlock = rest })
      let extend stmts value = mapM_ emit stmts >> splitMatch resume value
      branchIf c (extend ts t) (extend es e)
    _ -> resume (plain v)
splitMatch resume v = resume v

bindPat :: Env -> (Pat, V) -> M Env
bindPat env (pt, v) = case pt of
  PVar _ x -> do
    b <- freshBinding v
    pure (M.insert x b env)
  _ -> pure env

-- Stores (item 13) -----------------------------------------------------------

-- | Bind the definitions of a store. Functions see each other (13.7);
-- definitions without parameters are evaluated once, here (13.8).
bindStore :: Env -> [DataDecl] -> [Def] -> M Env
bindStore outer datas defs0 = do
  recs <- gets esRec
  let defs = defs0 ++ map dataDefs datas
      cons = [ (c, BCon c tag (length fields) bare)
             | d <- datas
             , let bare = all (null . snd) (ddCons d)
             , (tag, (c, fields)) <- zip [0 ..] (ddCons d) ]
      funs = [ d | d <- defs, defArity d > 0 ]
      nulls = [ d | d <- defs, defArity d == 0 ]
  ids <- mapM (const freshInt) nulls
  let isNat d = defName d == "Nat" && posFile (defPos d) == "<prelude>"
      env' = M.union
               (M.fromList (cons
                  ++ [ (defName d, BDef (DefRef d env' (defPos d `S.member` recs) (isNat d))) | d <- funs ]
                  ++ [ (defName d, BVal i (VUnset (defName d))) | (d, i) <- zip nulls ids ]))
               outer
      -- order the nullary definitions by what they need
      byName = M.fromList [ (defName d, d) | d <- defs ]
      needs d = S.delete (defName d) (reachableDefs byName (S.toList (fvDef d)))
                  `S.intersection` S.fromList (map defName nulls)
      order done pending
        | null pending = pure []
        | otherwise = case [ x | x@(d, _) <- pending, needs d `S.isSubsetOf` done ] of
            x@(d, _) : _ -> (x :) <$> order (S.insert (defName d) done)
                                        [ y | y@(d', _) <- pending, defName d' /= defName d ]
            [] -> errAt (defPos (fst (head pending)))
                    ("definitions without parameters depend on each other: "
                     ++ unwords (map (defName . fst) pending))
  ordered <- order S.empty (zip nulls ids)
  forM_ ordered $ \(d, i) -> do
    modify (\s -> s { esPos = defPos d })
    v <- eval env' (clBody (head (defClauses d))) []
    forM_ (defSig d) $ \sig -> case sig of
      [pr] -> condition True (defPos d) (defName d ++ " must satisfy its signature") (eval env' pr [v])
      _ -> pure ()
    v' <- bindVal v
    modify (\s -> s { esOverride = IM.insert i v' (esOverride s) })
  pure env'

-- Calls ----------------------------------------------------------------------

fvOf :: Pos -> S.Set String -> M (S.Set String)
fvOf p compute = do
  cache <- gets esFv
  case M.lookup p cache of
    Just s -> pure s
    Nothing -> do
      modify (\st -> st { esFv = M.insert p compute (esFv st) })
      pure compute

-- | Capture the most recent binding first. The shape and parameter order
-- must agree even if lexical renaming changes the traversal of the set.
capturedOf :: Code -> M [(Int, V)]
capturedOf code = do
  r <- case code of
    CDef r -> evalStateT (capDef r) S.empty
    CLam p _ env ps b -> do
      fv <- fvOf p (fvExpr (ELam p ps b))
      evalStateT (capNames env fv) S.empty
    CSusp p env e -> evalStateT (capNames env (fvExpr e)) (S.singleton p)
    _ -> pure []
  pure (sortOn (negate . fst) (dedup IS.empty r))
  where
    dedup _ [] = []
    dedup seen ((i, v) : rest)
      | IS.member i seen = dedup seen rest
      | otherwise = (i, v) : dedup (IS.insert i seen) rest
    capDef r = do
      let p = defPos (drDef r)
      seen <- get
      if p `S.member` seen then pure [] else do
        put (S.insert p seen)
        fv <- lift (fvOf p (fvDef (drDef r)))
        capNames (drEnv r) fv
    capNames env names = fmap concat $ forM (S.toList names) $ \n ->
      case M.lookup n env of
        Just (BVal i v) -> do
          ov <- lift (gets (IM.lookup i . esOverride))
          pure (case fromMaybe v ov of
            VUnset _ -> []
            v' -> [(i, v')])
        Just (BDef r) -> capDef r
        _ -> pure []

codeKey :: Code -> CodeKey
codeKey c = case c of
  CDef r -> KDef (defPos (drDef r))
  CLam p _ _ _ _ -> KLam p
  COp o -> KOp o
  CProj b -> KProj b
  CCon n _ _ _ -> KCon n
  CSusp p _ _ -> KSusp p

data FS = FS
  { fsSeen :: IM.IntMap Int
  , fsLeaves :: [Atom]
  , fsDepth :: !Int
  , fsFunctions :: !Int
  }

-- | The static shape of a value and its runtime leaves.
flatV :: Bool -> Int -> V -> StateT FS M Shape
flatV captured depth v = case v of
  VFun code args -> do
    -- Partial applications can duplicate a shared callback exponentially
    -- even before the first recursive call. Bound the work of making one
    -- key independently of whether specialization is growing.
    count <- gets fsFunctions
    when (count >= 65536) $ lift $ err "callback too large to specialize"
    modify (\s -> s { fsDepth = max depth (fsDepth s), fsFunctions = count + 1 })
    as <- mapM (flatV False (depth + 1)) args
    caps <- lift (capturedOf code)
    cs <- forM caps $ \(i, cv) -> do
      seen <- gets fsSeen
      case IM.lookup i seen of
        Just k -> pure (SSeen k)
        Nothing -> do
          modify (\s -> s { fsSeen = IM.insert i (IM.size seen) seen })
          flatV True (depth + 1) cv
    pure (SFun (codeKey code) as cs)
  VAtom (ANat n) | captured -> pure (SConst n)
  VEmpty _ | captured -> pure (SConst 0)
  _ -> do
    -- A later row can pass a child found to be empty. Pass the actual
    -- variable so the IR still identifies which child that zero was.
    a <- case v of
      VEmpty n -> pure (AVar n)
      _ -> lift (toAtom v)
    modify (\s -> s { fsLeaves = a : fsLeaves s })
    pure SDyn

data RB = RB { rbSeen :: IS.IntSet, rbParams :: [Name], rbOver :: IM.IntMap V }

-- | Mirror of 'flatV': rebuild a value over fresh parameters.
rebV :: Bool -> V -> StateT RB M V
rebV captured v = case v of
  VFun code args -> do
    args' <- mapM (rebV False) args
    caps <- lift (capturedOf code)
    forM_ caps $ \(i, cv) -> do
      seen <- gets rbSeen
      unless (IS.member i seen) $ do
        modify (\s -> s { rbSeen = IS.insert i seen })
        cv' <- rebV True cv
        modify (\s -> s { rbOver = IM.insert i cv' (rbOver s) })
    pure (VFun code args')
  -- Constants captured by value have no parameter in this instance.
  VAtom (ANat n) | captured -> pure (natV' n)
  VEmpty _ | captured -> pure (natV' 0)
  _ -> do
    p <- lift (freshName "p")
    modify (\s -> s { rbParams = rbParams s ++ [p] })
    pure (VAtom (AVar p))

headerEnv :: DefRef -> [V] -> M Env
headerEnv r args = case defHeader (drDef r) of
  Nothing -> pure (drEnv r)
  Just h -> foldM bind (drEnv r) (zip (hdParams h) args)
  where
    bind env (pt, v) = case pt of
      PVar _ _ -> bindPat env (pt, v)
      PWild -> pure env
      _ -> errAt (defPos (drDef r)) "the parameters of a contract must be variables"

contractPre :: Bool -> Pos -> DefRef -> [V] -> M ()
contractPre prove p r args = do
  let d = drDef r
      name = defName d
  forM_ (defSig d) $ \sig ->
    forM_ (zip3 [1 :: Int ..] (init sig) args) $ \(k, pr, a) ->
      condition prove p ("argument " ++ show k ++ " of " ++ name ++ " must satisfy its signature")
        (eval (drEnv r) pr [a])
  forM_ (defHeader d >>= hdRequires) $ \req -> do
    env <- headerEnv r args
    condition prove p ("the precondition of " ++ name ++ " must hold") (eval env req [])

contractPost :: Bool -> Pos -> DefRef -> [V] -> V -> M ()
contractPost prove p r args res = do
  let d = drDef r
      name = defName d
  forM_ (defSig d) $ \sig ->
    condition prove p ("the result of " ++ name ++ " must satisfy its signature")
      (eval (drEnv r) (last sig) [res])
  forM_ (defHeader d >>= hdEnsures) $ \ens -> do
    env <- headerEnv r args
    condition prove p ("the postcondition of " ++ name ++ " must hold") (eval env ens [res])

hasExplicitPre :: Def -> Bool
hasExplicitPre d = isJust (defSig d) || isJust (defHeader d >>= hdRequires)

-- Coverage only tests patterns. Replaying binder paths here would add
-- unreachable zero leaves to otherwise obviously positive proof trees.
coverageRows :: DefRef -> [Row]
coverageRows r =
  [ Row (map unbind (clPats c)) (drEnv r) (\_ _ -> pure (natV' 1))
  | c <- defClauses (drDef r) ]
  where
    unbind PVar{} = PWild
    unbind (PPair a b) = PPair (unbind a) (unbind b)
    unbind (PCon p n ps) = PCon p n (map unbind ps)
    unbind pat = pat

clauseRows :: DefRef -> [Row]
clauseRows r = [ Row (clPats c) (drEnv r) (\env as -> eval env (clBody c) as) | c <- defClauses (drDef r) ]

-- Keep the obligation at the call even if its result is unused. As for
-- a partial lambda, failure supplies no alternative to a returned function.
failedClause :: Pos -> Def -> M V
failedClause p d = do
  emit (SFail (Oblig p ("no clause of " ++ defName d ++ " matches its arguments")))
  pure VUnreachable

-- | 9.5: for a definition with no stated precondition, "the arguments match
-- one of the clauses" is an implicit precondition.
coverCond :: Bool -> Pos -> DefRef -> [V] -> M ()
coverCond prove p r args = unless (hasExplicitPre d || any catchAll (defClauses d)) $
  condition prove p ("the arguments must match a clause of " ++ defName d)
    (matchRows (defPos d) args (coverageRows r) (pure (natV' 0)) [])
  where
    d = drDef r
    -- The type checker appends an impossible arm to exhaustive matches.
    -- Keep their structural splits: the prover can need the resulting
    -- shape facts, for example to establish NonEmpty after map and tail.
    catchAll (Clause _ _ EUnreachable) = False
    catchAll (Clause _ ps _) = all (not . refutable) ps

measureOf :: DefRef -> [V] -> M (Maybe Atom)
measureOf r args = case defHeader (drDef r) >>= hdDecreasing of
  Nothing -> pure Nothing
  Just m -> deeper $ do
    env <- headerEnv r args
    v <- eval env m []
    Just <$> toAtom v

-- Inspect only the column scrutinized first. Elements may be dynamic.
-- A literal numeral represents a whole right spine of zero heads.
shortInput :: Def -> [V] -> Bool
shortInput d args = case defClauses d of
  c:_ | Just j <- findIndex refutable (clPats c), v:_ <- drop j args -> known 8 v
  _ -> False
  where
    known _ VEmpty{} = True
    known k (VAtom (ANat n)) = n <= k
    known k (VPair _ t _) = k > 0 && known (k - 1) t
    known _ _ = False

callDef :: DefRef -> [V] -> [V] -> M V
callDef r args later
  | not (drRec r) = inline
  | otherwise = do
      p <- gets esPos
      unless (null later) $
        errAt p ("the recursive function " ++ defName d ++ " is applied to too many arguments \
                 \(recursive functions cannot return functions)")
      saved <- get
      (shape, fs) <- runStateT (flatV False 0 (VFun (CDef r) args)) (FS IM.empty [] 0 0)
      case esUnfold saved of
        Just u | esCanSplit saved, S.member shape (unfoldTargets u), shortInput d args -> do
          when (callsLeft u == 0) (err "callback expansion limit reached")
          -- Arguments have already run. Discard only flatV's temporary
          -- packing so the callback retains the caller's child origins.
          put saved { esUnfold = Just u { callsLeft = callsLeft u - 1, expanding = True } }
          res <- inline
          modify (\s -> s { esUnfold = fmap (\v -> v { expanding = expanding u }) (esUnfold s) })
          pure res
        _ -> emitInstance p shape fs
  where
    d = drDef r
    inline = deeper $ do
      p <- gets esPos
      contractPre True p r args
      -- A clause match can choose a function just like an explicit case.
      -- Keep the eager checks above and in the arms. A later application
      -- resumes the definition with its already evaluated arguments.
      res <- suspendChoice
        (matchRows (defPos d) args (clauseRows r) (failedClause p d) later)
        (pure (VFun (CDef r) (map plain (args ++ later))))
      unless (isFun res) $
        contractPost True (defPos d) r (take (defArity d) args) res
      pure res
    -- flatV serializes an impossible runtime field as zero (toAtom).
    -- Check exactly that argument at this call boundary. Matching the
    -- sentinel directly would propagate it through even exhaustive
    -- coverage tests, turning their result into a false obligation.
    actual VUnreachable = natV' 0
    actual (VPair a b v) = VPair (actual a) (actual b) v
    actual v = v
    emitInstance p shape fs = do
      let leaves = reverse (fsLeaves fs)
          inputs = map actual args
      keys <- gets esKeys
      iid <- case M.lookup shape keys of
        Just i -> pure i
        Nothing -> createInst r inputs shape (fsDepth fs)
      contractPre True p r inputs
      coverCond True p r inputs
      -- Establish descent before unfolding the call or assuming its
      -- postcondition. Both rely on the induction hypothesis.
      cur <- gets esCur
      case cur of
        Just (caller, callerM) -> do
          m <- measureOf r inputs
          case (m, callerM) of
            (Just m', Just m0) -> emit (SDecr p caller iid m' m0)
            _ -> pure ()
        Nothing -> pure ()
      res <- emitLet (RCall iid leaves (map (const Nothing) leaves) Nothing)
      let resV = VAtom res
      contractPost False p r inputs resV
      pure resV

-- Count only new peaks on re-entry. A fixed callback (10.3) hits esKeys,
-- and a finite change of callback can settle on an existing instance.
-- Keep the history across mutual calls, but never across sibling calls.
createInst :: DefRef -> [V] -> Shape -> Int -> M Int
createInst r args shape depth = do
  let d = drDef r
  active <- gets esGrowth
  let growth@(Growth _ increases) = case M.lookup (defPos d) active of
        Nothing -> Growth depth 0
        Just old@(Growth peak n)
          | depth > peak -> Growth depth (n + 1)
          | otherwise -> old
  when (increases >= 12) $ err
    "callback keeps growing during recursive specialization (spec 10.4c); \
    \write the function in direct style"
  iid <- freshInt
  n <- gets (M.size . esKeys)
  when (n > 2000) $ errAt (defPos d) "too many specialized copies of recursive functions"
  modify (\s -> s { esKeys = M.insert shape iid (esKeys s) })
  (fn', rb) <- runStateT (rebV False (VFun (CDef r) args)) (RB IS.empty [] IM.empty)
  args' <- case fn' of
    VFun _ as -> pure as
    _ -> err "internal: rebuild"
  saved <- get
  put saved { esBlock = [], esCanSplit = False, esMatched = M.empty
            , esOverride = IM.union (rbOver rb) (esOverride saved)
            , esCur = Nothing, esPos = defPos d, esGrowth = M.insert (defPos d) growth active }
  -- the measure on its own, for fuel at calls from outside (11.3)
  (mstmts, mres) <- inBlock (maybe (natV' 0) VAtom <$> measureOf r args')
  let measureBlock = case (defHeader d >>= hdDecreasing, mres) of
        (Just _, Right a) -> Just (Block mstmts a)
        _ -> Nothing
  -- the body
  contractPre False (defPos d) r args'
  coverCond False (defPos d) r args'
  m0 <- measureOf r args'
  modify (\s -> s { esCur = Just (iid, m0), esCanSplit = shape `S.member` esRetry s })
  res <- matchRows (defPos d) args' (clauseRows r) (failedClause (defPos d) d) []
  when (isFun res) $
    errAt (defPos d) ("the recursive function " ++ defName d ++ " returns a function")
  ra <- toAtom res
  modify (\s -> s { esPos = defPos d, esCanSplit = False })
  contractPost True (defPos d) r args' res
  body <- gets (reverse . esBlock)
  let inst = Inst iid (defName d) (defPos d) (rbParams rb) (Block body ra) measureBlock (drIsNat r)
               (defName d == "same" && posFile (defPos d) == "<prelude>")
               (isJust (defSig d) || isJust (defHeader d >>= hdRequires) || isJust (defHeader d >>= hdEnsures))
  let ranks = [x | (k,VAtom (AVar x)) <- zip [0..] args', k `elem` defRankArgs d]
  modify (\s -> s { esBlock = esBlock saved, esCanSplit = esCanSplit saved, esOverride = esOverride saved
                  , esMatched = esMatched saved
                  , esCur = esCur saved, esPos = esPos saved, esGrowth = esGrowth saved
                  , esInsts = IM.insert iid inst (esInsts s)
                  , esRanks = IM.insert iid ranks (esRanks s) })
  pure iid

-- Modules --------------------------------------------------------------------

moduleEnv :: Pos -> String -> M Env
moduleEnv p name = do
  envs <- gets esModEnvs
  case M.lookup name envs of
    Just (Just env) -> pure env
    Just Nothing -> errAt p ("modules import each other in a cycle through " ++ name)
    Nothing -> do
      mods <- gets esModules
      m <- maybe (errAt p ("unknown module " ++ name)) pure (M.lookup name mods)
      modify (\s -> s { esModEnvs = M.insert name Nothing (esModEnvs s) })
      pre <- gets esPrelude
      imported <- forM (modImports m) $ \(ip, i) -> do
        ienv <- moduleEnv ip i
        im <- maybe (errAt ip ("unknown module " ++ i)) pure (M.lookup i mods)
        let own = S.fromList (map defName (modDefs im) ++ map ddName (modData im)
                              ++ [ c | dd <- modData im, (c, _) <- ddCons dd ])
        pure (M.restrictKeys ienv own)
      env <- bindStore (M.unions (imported ++ [pre])) (modData m) (modDefs m)
      modify (\s -> s { esModEnvs = M.insert name (Just env) (esModEnvs s) })
      pure env

-- | Elaborate a program: the prelude, all modules by name, and the name of
-- the main module, whose @step@ is the entry point (13.10).
elaborate :: Module -> M.Map String Module -> String -> Either String (Program, [String])
elaborate = elaborateWith False Nothing

-- A checked nullary Bool needs no host boundary. Retain the normal
-- store semantics within its dependency closure, including a local step.
elaborateTest :: String -> Module -> M.Map String Module -> String -> Either String (Program,[String])
elaborateTest name prelude mods =
  let (pre,linked) = testSources name prelude mods
  in elaborateWith False (Just name) pre linked

testSources :: String -> Module -> M.Map String Module -> (Module,M.Map String Module)
testSources name prelude mods =
  let index = M.fromList [(defName d,d) | m <- prelude : M.elems mods, d <- modDefs m]
      used = reachableDefs index [name]
      keep m = m {modDefs = filter ((`S.member` used) . defName) (modDefs m)}
  in (keep prelude,M.map keep mods)

-- Resolve against the current source even on a hit. Warnings can change
-- under alpha renaming and never belong to a stored specialization.
specialize :: MonadError String m => Proof.Checker m -> Proof.Goal -> Maybe String
           -> Module -> M.Map String Module -> String -> m (Program,[String])
specialize checker goal test prelude mods owner =
  let (proof,label) = case goal of
        Proof.Promise name -> (True,name)
        Proof.Entry name -> (False,name)
      (pre,linked) = maybe (prelude,mods) (\name -> testSources name prelude mods) test
      raw = liftEither (elaborateWith proof test pre linked owner)
      resolved = resolveProgram pre linked owner
      entry = fromMaybe "step" test
  in if not (Proof.enabled checker) || not (null (resErrors resolved)) then raw else
       case Sem.linked Proof.fingerprint entry pre linked owner of
         Nothing -> raw
         Just (graph,kernel,modules,key,restore) -> do
           let compute = fst <$> liftEither (elaborateWith proof (key <$ test) kernel modules owner)
               reuse = do
                 ir <- Proof.memo checker ("specialize " ++ label) "specialize/34/"
                         (proof,isJust test,graph) compute
                 pure (restore ir,resWarnings resolved)
           catchError reuse (const raw)

-- Each application of an unknown callback can have a different result.
-- The synthetic host containing these inputs is discarded after proving.
elaborateProof :: Module -> M.Map String Module -> String -> Either String Program
elaborateProof prelude mods mainName = fst <$> elaborateWith True Nothing prelude mods mainName

elaborateWith :: Bool -> Maybe String -> Module -> M.Map String Module -> String -> Either String (Program,[String])
elaborateWith = elaborateEntry Nothing

-- Specialize the predicate on the raw state alone. Keep the real step
-- in scope so that no references in the source change meaning.
elaboratePredicate :: String -> Module -> M.Map String Module -> String -> Either String Program
elaboratePredicate name prelude mods owner =
  fst <$> elaborateEntry (Just name) False Nothing prelude mods owner

elaborateEntry :: Maybe String -> Bool -> Maybe String -> Module -> M.Map String Module -> String
               -> Either String (Program,[String])
elaborateEntry predicate proof test prelude mods mainName = do
  let res = resolveProgram prelude mods mainName
  unless (null (resErrors res)) $ Left (unlines (resErrors res))
  let entry = fromMaybe (fromMaybe "step" test) predicate
      stepPos = case [ defPos d | Just m <- [M.lookup mainName mods], d <- modDefs m, defName d == entry ] of
        p : _ -> p
        [] -> noPos
      st0 targets budget = ES proof 0 [] targets IS.empty budget False IM.empty IM.empty M.empty M.empty IM.empty
               M.empty Nothing 0 noPos M.empty (resRecursive res) mods M.empty M.empty
      run = do
        penv <- bindStore M.empty (modData prelude) (modDefs prelude)
        modify (\s -> s { esPrelude = penv })
        env <- moduleEnv noPos mainName
        case test of
          Just name -> lookupVar env stepPos name >>= toAtom
          Nothing -> host env
      host env | Just name <- predicate = do
        f <- lookupVar env stepPos name
        modify (\s -> s { esPos = stepPos })
        apply f [VAtom (AVar "in_s")] >>= toAtom
      host env = do
        stepV <- case M.lookup "step" env of
          Just _ -> lookupVar env noPos "step"
          Nothing -> lift (Left (mainName ++ ": the program does not define step (spec 13.10)"))
        let inp n = VAtom (AVar n)
            pr a b = VPair a b Nothing
            boundary = pr (pr (inp "in_ns") (inp "in_ni")) (pr (inp "in_s") (inp "in_i"))
        unless (isFun stepV) $ lift (Left "step must be a function of the boundary value (spec 8.2)")
        modify (\s -> s { esPos = stepPos })
        r <- apply stepV [boundary]
        toAtom r
      attempt targets budget = do
        (a, st) <- runStateT run (st0 targets budget)
        let raw = Program (esInsts st) (Block (reverse (esBlock st)) a)
                    ("in_ns", "in_ni", "in_s", "in_i") stepPos
            -- Fresh IDs can change between specialization attempts.
            keys = esKeys st
            retried = IS.fromList (M.elems (M.restrictKeys keys targets))
        pure (Descent.analyzeDescent retried raw,keys,esMatches st,esRanks st)
  (first,keys,matches,ranks) <- attempt S.empty Nothing
  let original = Descent.analyzed first
      failed = Descent.unbounded first
      affected = M.filter (`IS.member` failed) keys
      -- Splitting an immediate match can eliminate the intermediate
      -- layer even when its fields already prove descent. Keep the
      -- analyzed program as a fallback. Only failures justify unfolding.
      selected = IS.union failed (IS.intersection matches (Descent.guarded first))
      targets = M.keysSet (M.filter (`IS.member` selected) keys)
      -- Keep independent contract proofs and measure checks on the
      -- ordinary path, even when the actual arguments look convenient.
      eligible (SFun _ args _) i =
        let inst = progInsts original IM.! i
        in any callback args && not (instContract inst) && not (isJust (instMeasure inst))
      eligible _ _ = False
      callback SFun{} = True
      callback _ = False
      helpers = M.keysSet (M.filterWithKey eligible affected)
      budgets = Nothing : [Just (Unfold helpers 32 1024 False) | not (S.null helpers)]
      retries = [(rs,c) | b <- budgets, Right (c,_,_,rs) <- [attempt targets b]]
      -- Prefer structural bounds. One group may need unfolding while
      -- another needs a natural measure in the same specialization.
      chosen | S.null targets = original
             | c:_ <- [c | (_,c) <- retries, IS.null (Descent.unbounded c)] = Descent.analyzed c
             | IS.null failed = original
             | p:_ <- mapMaybe (uncurry Descent.inferMeasures) ((ranks,first):retries) = p
             | otherwise = original
  pure (chosen, resWarnings res)

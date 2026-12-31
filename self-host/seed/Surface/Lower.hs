-- | Elaboration of the erased compiler sources to first-order IR.
--
-- This is specialization (spec item 10) done as partial evaluation: function
-- values exist only here, at compile time. Recursive definitions and
-- the explicit unit boundaries get one instance per shape of their
-- function-valued arguments (10.5). Pattern matching becomes zero or
-- equality tests. The self-hosted compiler checks its own sources, so a
-- failed match has no code here.
module Surface.Lower (lower) where

import Control.Monad
import Control.Monad.State.Strict
import Data.List (findIndex, sortOn)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import qualified Data.Map as M
import Data.Maybe (fromMaybe, mapMaybe)
import qualified Data.Set as S
import Numeric.Natural (Natural)

import Runtime.Primitive (Prim (..), primVal)
import Runtime.Value
import Surface.IR
import Surface.Resolve
import Surface.Syntax

-- Compile-time values --------------------------------------------------------

data V
  = VAtom Atom
  | VEmpty Name  -- known zero, with its scrutinee still available for calls
  | VPair V V (Maybe Name)
    -- ^ a pair whose parts are known; perhaps already built in a variable
  | VFun Code [V]                 -- ^ a function with some arguments applied
  | VPending                      -- ^ function choice awaiting its enclosing match or if
  | VUnreachable                  -- ^ no result on an impossible match
  | VUnset String                 -- ^ a definition not evaluated yet

data Code
  = CDef DefRef
  | CLam Pos Env [Pat] Expr
  | COp String
  | CProj Bool
  | CSusp Pos Env Expr            -- ^ a conditional whose branches are functions

data DefRef = DefRef { drDef :: Def, drEnv :: Env, drSeparate :: Bool }

data Binding
  = BVal Int V
  | BDef DefRef

type Env = M.Map String Binding

data Shape = SDyn | SConst Natural | SSeen Int | SFun CodeKey [Shape] [Shape]
  deriving (Eq, Ord)

data CodeKey = KDef Pos | KLam Pos | KOp String | KProj Bool | KSusp Pos
  deriving (Eq, Ord)

-- Deepest callback and number of increases along the active chain of
-- specializations of one recursive definition.
data Growth = Growth !Int !Int

-- Monad ----------------------------------------------------------------------

data ES = ES
  { esNext :: !Int
  , esBlock :: [Stmt]                    -- ^ current block, reversed
  , esInsts :: IM.IntMap Inst
  , esKeys :: M.Map Shape Int
  , esGrowth :: M.Map Pos Growth
  , esOverride :: IM.IntMap V
  , esMatched :: M.Map Name (V,V)       -- ^ children in the current nonzero match arms
  , esDepth :: !Int
  , esPos :: Pos
  , esFv :: M.Map Pos (S.Set String)
  , esSeparate :: S.Set Pos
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

emitLet :: Rhs -> M Atom
emitLet rhs = do
  x <- freshName "v"
  modify (\s -> s { esBlock = SLet x rhs : esBlock s })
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
  let env' = M.insert "%choice" (BVal i (test)) env
      code = CSusp p env' (rebuild (EVar p "%choice"))
  pure (VFun code (args))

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
arm :: M V -> M ([Stmt], Either () Atom, V)
arm m = do
  saved <- gets esBlock
  modify (\s -> s { esBlock = [] })
  v <- m
  r <- if isFun v then pure (Left ()) else Right <$> toAtom v
  stmts <- gets (reverse . esBlock)
  modify (\s -> s { esBlock = saved })
  pure (stmts, r, v)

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
      | otherwise -> VAtom <$> emitLet (RIf c (Block st at) (Block se ae))
    _ -> do
      -- Building a function is eager even when it is never applied.
      -- Keep failures, assertions and calls under their original guards.
      -- The unused result disappears after verification (spec 5.2).
      checks st se
      pure VPending
  where
    checks yes no = unless (null yes && null no) $
      void (emitLet (RIf c (Block yes (ANat 0)) (Block no (ANat 0))))
    retain stmts v = do
      modify (\s -> s { esBlock = reverse stmts ++ esBlock s })
      pure v
-- Evaluation -----------------------------------------------------------------

lookupVar :: Env -> Pos -> String -> M V
lookupVar env p x = case M.lookup x env of
  Just (BVal i v) -> do
    ov <- gets (IM.lookup i . esOverride)
    case fromMaybe v ov of
      VUnset n -> errAt p ("definition " ++ n ++ " is used before it has a value (cyclic definitions)")
      v' -> pure v'
  Just (BDef r) -> pure (VFun (CDef r) [])
  Nothing
    | x `elem` ["fst", "snd"] -> pure (VFun (CProj (x == "snd")) [])
    | x `elem` builtinNames -> pure (VFun (COp x) [])
    | otherwise -> errAt p ("unbound name " ++ x)

arity :: Code -> Int
arity c = case c of
  CDef r -> defArity (drDef r)
  CLam _ _ ps _ -> length ps
  COp _ -> 2
  CProj _ -> 1
  CSusp {} -> 1  -- resume on any new argument, forwarding the full list

eval :: Env -> Expr -> [V] -> M V
eval env e args = case e of
  EVar p x -> do
    modify (\s -> s { esPos = p })
    v <- lookupVar env p x
    apply v args
  ENat n -> apply (natV' n) args
  EApp f a -> do
    av <- suspendChoice (eval env a []) unresolvedChoice
    eval env f (av : args)
  ELam p ps b -> apply (VFun (CLam p env ps b) []) args
  ELet _ ds b -> do
    env' <- bindStore env ds
    eval env' b args
  EAnn _ x _ -> eval env x args
  EPair a b -> do
    av <- eval env a []
    bv <- eval env b []
    apply (VPair av bv Nothing) args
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
    sv <- bindVal v
    let rows = [ Row [pt] env (\env' as -> eval env' b as) | (pt, b) <- alts ]
        failK = pure (natV' 0)
        normal = matchRows p [sv] rows failK args
    suspendChoice normal (saveChoice p env sv (\x -> ECase p x alts) args)

apply :: V -> [V] -> M V
apply v [] = pure v
apply v args = case v of
  VUnreachable -> pure VUnreachable
  VFun code have ->
    let allArgs = have ++ args
        n = arity code
    in if length allArgs < n then pure (VFun code allArgs)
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
  CLam p env ps body -> deeper $
    -- An impossible encoding has no result to apply to later arguments.
    matchRows p now [Row ps env (\env' as -> eval env' body as)] (pure VUnreachable) later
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

-- Pattern matching -----------------------------------------------------------

data Row = Row [Pat] Env (Env -> [V] -> M V)

-- | Head-normal form of a pattern: variable, wildcard, zero or pair.
headPat :: Pat -> Pat
headPat p = case p of
  PCheckedNat n -> headPat (PNat n)
  PNat n | n > 0 -> PPair (PNat 0) (PNat (n - 1))
  _ -> p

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
bindingPath :: Pat -> Pat
bindingPath pat = case pat of
  PVar{} -> pat
  PPair a b -> case (bindingPath a,bindingPath b) of
    (PWild,PWild) -> PWild
    (l,r) -> PPair l r
  _ -> PWild

matchRows :: Pos -> [V] -> [Row] -> M V -> [V] -> M V
matchRows p vs rows failK args = case rows of
  [] -> failK
  Row pats env body : later -> do
    let pats' = map headPat pats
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
              yes = matchRows p vs [Row (map bindingPath pats) env body] (pure VUnreachable) args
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
      let rows' = mapMaybe (specZero c) rows
      matchRows p vs rows' failK args
    pairCase c a b = do
      let rows' = mapMaybe (specPair c) rows
      matchRows p (vs ++ [a, b]) rows' failK args
    specZero c (Row pats env body) = case headPat (pats !! c) of
      PVar _ _ -> Just (Row pats env body)
      PWild -> Just (Row pats env body)
      PNat 0 -> Just (Row (setAt c PWild pats) env body)
      _ -> Nothing
    specPair c (Row pats env body) = case headPat (pats !! c) of
      PVar _ _ -> Just (Row (pats ++ [PWild, PWild]) env body)
      PWild -> Just (Row (pats ++ [PWild, PWild]) env body)
      PPair l r -> Just (Row (setAt c PWild pats ++ [l, r]) env body)
      _ -> Nothing

bindPat :: Env -> (Pat, V) -> M Env
bindPat env (pt, v) = case pt of
  PVar _ x -> do
    b <- freshBinding v
    pure (M.insert x b env)
  _ -> pure env

-- Stores (item 13) -----------------------------------------------------------

-- | Bind the definitions of a store. Functions see each other (13.7);
-- definitions without parameters are evaluated once, here (13.8).
bindStore :: Env -> [Def] -> M Env
bindStore outer defs = do
  separate <- gets esSeparate
  let funs = [ d | d <- defs, defArity d > 0 ]
      nulls = [ d | d <- defs, defArity d == 0 ]
  ids <- mapM (const freshInt) nulls
  let env' = M.union
               (M.fromList ([ (defName d, BDef (DefRef d env' (defPos d `S.member` separate))) | d <- funs ]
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
    CLam p env ps b -> do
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
  CLam p _ _ _ -> KLam p
  COp o -> KOp o
  CProj b -> KProj b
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

clauseRows :: DefRef -> [Row]
clauseRows r = [ Row (clPats c) (drEnv r) (\env as -> eval env (clBody c) as) | c <- defClauses (drDef r) ]

callDef :: DefRef -> [V] -> [V] -> M V
callDef r args later
  | not (drSeparate r) = inline
  | otherwise = do
      p <- gets esPos
      unless (null later) $
        errAt p ("the recursive function " ++ defName d ++ " is applied to too many arguments \
                 \(recursive functions cannot return functions)")
      (shape, fs) <- runStateT (flatV False 0 (VFun (CDef r) args)) (FS IM.empty [] 0 0)
      keys <- gets esKeys
      iid <- maybe (createInst r (map actual args) shape (fsDepth fs)) pure (M.lookup shape keys)
      VAtom <$> emitLet (RCall iid (reverse (fsLeaves fs)))
  where
    d = drDef r
    -- A clause match can choose a function just like an explicit case.
    -- A later application resumes the definition with its already
    -- evaluated arguments.
    inline = deeper $ suspendChoice
      (matchRows (defPos d) args (clauseRows r) (pure VUnreachable) later)
      (pure (VFun (CDef r) (args ++ later)))
    -- flatV serializes an impossible runtime field as zero (toAtom).
    actual VUnreachable = natV' 0
    actual (VPair a b v) = VPair (actual a) (actual b) v
    actual v = v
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
  put saved { esBlock = [], esMatched = M.empty
            , esOverride = IM.union (rbOver rb) (esOverride saved)
            , esPos = defPos d, esGrowth = M.insert (defPos d) growth active }
  res <- matchRows (defPos d) args' (clauseRows r) (pure VUnreachable) []
  when (isFun res) $
    errAt (defPos d) ("the recursive function " ++ defName d ++ " returns a function")
  ra <- toAtom res
  body <- gets (reverse . esBlock)
  let inst = Inst iid (defName d) (defPos d) (rbParams rb) (Block body ra)
  modify (\s -> s { esBlock = esBlock saved, esOverride = esOverride saved
                  , esMatched = esMatched saved
                  , esPos = esPos saved, esGrowth = esGrowth saved
                  , esInsts = IM.insert iid inst (esInsts s) })
  pure iid

-- | Lower the step of a closed set of definitions. The embedded compiler
-- needs calls at explicit unit boundaries even when the defining function
-- would normally be inlined.
lower :: S.Set Pos -> [Def] -> [Def] -> Either String Program
lower keep prelude defs = do
  (r, st) <- runStateT run (ES 0 [] IM.empty M.empty M.empty IM.empty M.empty 0 noPos M.empty
                               (S.union keep (recursiveDefs prelude defs)))
  pure (Program (esInsts st) (Block (reverse (esBlock st)) r) ("in_ns", "in_ni", "in_s", "in_i") noPos)
  where
    inp = VAtom . AVar
    pr a b = VPair a b Nothing
    boundary = pr (pr (inp "in_ns") (inp "in_ni")) (pr (inp "in_s") (inp "in_i"))
    run = do
      env <- bindStore M.empty prelude >>= (`bindStore` defs)
      step <- lookupVar env noPos "step"
      apply step [boundary] >>= toAtom

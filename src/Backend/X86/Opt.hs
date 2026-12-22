-- | SSA optimization pipeline for the x86-64 AOT backend.
--
-- Passes:
--   1. Constant numeral folding, copy propagation, algebraic & projection simplification,
--      local CSE, branch/loop folding, and Cons+Apply -> Prim2 fusion
--   2. Divmod single-projection fusion (Quot / Rem without allocating a pair)
--   3. Loop tail-branch deforestation (XTailChoose / XTailStop / XTailContinue)
--   4. Multi-result Choose deforestation (eliminates pair allocs across branches)
--   5. Loop state scalarization (unpacks loop-carried pairs into scalars)
--   6. Dead code elimination
module Backend.X86.Opt (optimize, optimizeBody) where

import qualified Backend.Arena.Graph as G
import Backend.X86.IR
import Control.Monad.State.Strict
import Data.Bits (bit)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import qualified Data.Map.Strict as M
import Data.Void (absurd)
import Data.Word (Word64)

pairTag :: Word64
pairTag = bit 63

-- | Lower an Arena SSA Graph to an optimized x86-64 SSA XGraph.
optimize :: G.Graph -> XGraph
optimize = optimizeBody . fmap absurd

optimizeBody :: G.BlockF Int Int -> XGraph
optimizeBody g =
  let g0 = fromGraph g
      next0 = maxRef g0 + 1
      runPass gIn =
        let g1 = dce (simplify gIn)
            g2 = dce (fuseDivmod g1)
            g3 = dce (evalState (deforestLoopTails g2) (maxRef g2 + 1))
            g4 = dce (evalState (deforestChoose g3) (maxRef g3 + 1))
            g5 = dce (evalState (scalarizeLoops g4) (maxRef g4 + 1))
        in dce (simplify g5)
      -- Run three rounds to reach fixpoint for nested tuples / chained loops.
      gOpt = runPass (runPass (runPass g0))
  in next0 `seq` gOpt

-- | Direct translation from Backend.Arena.Graph to XGraph.
fromGraph :: G.BlockF Int Int -> XGraph
fromGraph = goBlock
  where
    goBlock (G.Block ops out) = XBlock (map goInstr ops) out
    goInstr (r, G.Call t a) = ([r], XSimple (XCall t a))
    goInstr (r, G.Simple op) = ([r], XSimple (goOp op))
    goInstr (r, G.Choose c l r') =
      let XBlock lops lo = goBlock l
          XBlock rops ro = goBlock r'
      in ([r], XChoose c (XBlock lops [lo]) (XBlock rops [ro]))
    goInstr (r, G.Loop n s arg (G.Block bops (fl, st))) =
      ([r], XLoop n [s] (PLeaf s) [arg] (XBlock (map goInstr bops) (XTailDynamic fl st)))
    goOp op = case op of
      G.Const       -> XImm 0
      G.LeftOf a    -> XLeft a
      G.RightOf a   -> XRight a
      G.Cons a b    -> XCons a b
      G.Apply p a   -> XPrim1 p a

--------------------------------------------------------------------------------
-- Pass 1: Constant folding, copy propagation, algebraic rules, Prim2 fusion, CSE
--------------------------------------------------------------------------------

data Shape
  = SImm !Word64
  | SPair !Ref !Ref
  | SSucc !Ref
  | SNonZero
  deriving (Eq, Show)

data SimpEnv = SimpEnv
  { seSubst  :: !(IM.IntMap Ref)
  , seShape  :: !(IM.IntMap Shape)
  , seAvail  :: !(M.Map XOp Ref)
  }

emptyEnv :: SimpEnv
emptyEnv = SimpEnv IM.empty IM.empty M.empty

subst :: SimpEnv -> Ref -> Ref
subst env r = IM.findWithDefault r r (seSubst env)

substPack :: SimpEnv -> PackTree -> PackTree
substPack env (PLeaf r)   = PLeaf (subst env r)
substPack env (PCons a b) = PCons (substPack env a) (substPack env b)

shapeOf :: SimpEnv -> Ref -> Maybe Shape
shapeOf env r = IM.lookup (subst env r) (seShape env)

isKnownNonZero :: SimpEnv -> Ref -> Bool
isKnownNonZero env r = case shapeOf env r of
  Just (SImm k)    -> k /= 0
  Just (SPair _ _) -> True
  Just (SSucc _)   -> True
  Just SNonZero    -> True
  Nothing          -> False

isKnownZero :: SimpEnv -> Ref -> Bool
isKnownZero env r = case shapeOf env r of
  Just (SImm 0) -> True
  _             -> False

simplify :: XGraph -> XGraph
simplify g = evalState (simpBlock emptyEnv g) (maxRef g + 1)

freshRef :: State Int Ref
freshRef = do
  n <- get
  put (n + 1)
  pure n

simpBlock :: SimpEnv -> XBlock Ref -> State Int (XBlock Ref)
simpBlock env0 (XBlock ops out) = do
  (ops', env1) <- simpOps env0 ops
  pure (XBlock ops' (subst env1 out))

simpMultiBlock :: SimpEnv -> XBlock [Ref] -> State Int (XBlock [Ref])
simpMultiBlock env0 (XBlock ops outs) = do
  (ops', env1) <- simpOps env0 ops
  pure (XBlock ops' (map (subst env1) outs))

simpTailBlock :: SimpEnv -> XBlock XLoopTail -> State Int (XBlock XLoopTail)
simpTailBlock env0 (XBlock ops tl) = do
  (ops', env1) <- simpOps env0 ops
  (extra, tl') <- simpTail env1 tl
  pure (XBlock (ops' ++ extra) tl')

simpTail :: SimpEnv -> XLoopTail -> State Int ([([Ref], XInstr)], XLoopTail)
simpTail env tl = case tl of
  XTailDynamic fl st ->
    let fl' = subst env fl
        st' = subst env st
    in if isKnownZero env fl' then pure ([], XTailStop st')
       else if isKnownNonZero env fl' then pure ([], XTailContinue [st'] (PLeaf st'))
       else pure ([], XTailDynamic fl' st')
  XTailStop r -> pure ([], XTailStop (subst env r))
  XTailContinue vs pk -> pure ([], XTailContinue (map (subst env) vs) (substPack env pk))
  XTailChoose c l r ->
    let c' = subst env c
    in if isKnownZero env c' then do
         XBlock lops ltl <- simpTailBlock env l
         pure (lops, ltl)
       else if isKnownNonZero env c' then do
         XBlock rops rtl <- simpTailBlock env r
         pure (rops, rtl)
       else do
         l' <- simpTailBlock env l
         r' <- simpTailBlock env r
         pure ([], XTailChoose c' l' r')

simpOps :: SimpEnv -> [([Ref], XInstr)] -> State Int ([([Ref], XInstr)], SimpEnv)
simpOps env [] = pure ([], env)
simpOps env ((ds, ins) : rest) = case ins of
  XSimple op -> do
    let r = head ds
    (emitted, env') <- simpSimple env r op
    (more, envFinal) <- simpOps env' rest
    pure (emitted ++ more, envFinal)
  XChoose c l r ->
    let c' = subst env c
    in if isKnownZero env c' then do
         XBlock lops louts <- simpMultiBlock env l
         let env' = foldl' (\e (d, v) -> e { seSubst = IM.insert d v (seSubst e) }) env (zip ds louts)
         (more, envFinal) <- simpOps env' rest
         pure (lops ++ more, envFinal)
       else if isKnownNonZero env c' then do
         XBlock rops routs <- simpMultiBlock env r
         let env' = foldl' (\e (d, v) -> e { seSubst = IM.insert d v (seSubst e) }) env (zip ds routs)
         (more, envFinal) <- simpOps env' rest
         pure (rops ++ more, envFinal)
       else do
         l' <- simpMultiBlock env l
         r' <- simpMultiBlock env r
         (more, envFinal) <- simpOps env rest
         pure ((ds, XChoose c' l' r') : more, envFinal)
  XLoop fuel inits initPk ps body ->
    let fuel' = subst env fuel
        inits' = map (subst env) inits
        initPk' = substPack env initPk
    in if isKnownZero env fuel' then do
         (matOps, matRef) <- materializePack env initPk'
         let r = head ds
             env' = env { seSubst = IM.insert r matRef (seSubst env) }
         (more, envFinal) <- simpOps env' rest
         pure (matOps ++ more, envFinal)
       else do
         body' <- simpTailBlock env body
         (more, envFinal) <- simpOps env rest
         pure ((ds, XLoop fuel' inits' initPk' ps body') : more, envFinal)

materializePack :: SimpEnv -> PackTree -> State Int ([([Ref], XInstr)], Ref)
materializePack env (PLeaf r) = pure ([], subst env r)
materializePack env (PCons a b) = do
  (opsA, ra) <- materializePack env a
  (opsB, rb) <- materializePack env b
  r <- freshRef
  pure (opsA ++ opsB ++ [([r], XSimple (XCons ra rb))], r)

simpSimple :: SimpEnv -> Ref -> XOp -> State Int ([([Ref], XInstr)], SimpEnv)
simpSimple env dst rawOp =
  let s = subst env
      aliasTo target = pure ([], env { seSubst = IM.insert dst target (seSubst env) })
      emitOp op mShape = case M.lookup op (seAvail env) of
        Just existing -> aliasTo existing
        Nothing ->
          let env1 = env { seAvail = M.insert op dst (seAvail env)
                         , seShape = maybe (seShape env) (\sh -> IM.insert dst sh (seShape env)) mShape }
          in pure ([([dst], XSimple op)], env1)
      emitImm k = emitOp (XImm k) (Just (SImm k))
      normOp = case rawOp of
        XImm k       -> XImm k
        XCopy a      -> XCopy (s a)
        XLeft a      -> XLeft (s a)
        XRight a     -> XRight (s a)
        XCons a b    -> XCons (s a) (s b)
        XConsNZ a b  -> XConsNZ (s a) (s b)
        XSucc a      -> XSucc (s a)
        XCall t a    -> XCall t (s a)
        XPrim1 p a   -> XPrim1 p (s a)
        XPrim2 p a b -> XPrim2 p (s a) (s b)
  in case normOp of
    XImm k -> emitImm k
    XCopy a -> aliasTo a
    XCall{} -> emitOp normOp Nothing
    XLeft a -> case shapeOf env a of
      Just (SImm _)    -> emitImm 0
      Just (SPair x _) -> aliasTo x
      Just (SSucc _)   -> emitImm 0
      _                -> emitOp (XLeft a) Nothing
    XRight a -> case shapeOf env a of
      Just (SImm k)    -> emitImm (if k == 0 then 0 else k - 1)
      Just (SPair _ y) -> aliasTo y
      Just (SSucc y)   -> aliasTo y
      _                -> emitOp (XRight a) Nothing
    XCons a b
      | isKnownZero env a -> simpSimple env dst (XSucc b)
      | isKnownNonZero env a -> emitOp (XConsNZ a b) (Just (SPair a b))
      | otherwise -> emitOp (XCons a b) (Just (SPair a b))
    XConsNZ a b -> emitOp (XConsNZ a b) (Just (SPair a b))
    XSucc b -> case shapeOf env b of
      Just (SImm k) | k < pairTag - 1 -> emitImm (k + 1)
      _ -> emitOp (XSucc b) (Just (SSucc b))
    XPrim1 p a -> case shapeOf env a of
      Just (SPair x y) -> simpSimple env dst (XPrim2 (primToPrim2 p) x y)
      Just (SSucc y) -> do
        z <- freshRef
        (zOps, env1) <- simpSimple env z (XImm 0)
        (pOps, env2) <- simpSimple env1 dst (XPrim2 (primToPrim2 p) (subst env1 z) y)
        pure (zOps ++ pOps, env2)
      Just (SImm k) -> do
        z <- freshRef
        b <- freshRef
        (zOps, env1) <- simpSimple env z (XImm 0)
        (bOps, env2) <- simpSimple env1 b (XImm (if k == 0 then 0 else k - 1))
        (pOps, env3) <- simpSimple env2 dst (XPrim2 (primToPrim2 p) (subst env2 z) (subst env2 b))
        pure (zOps ++ bOps ++ pOps, env3)
      _ -> emitOp (XPrim1 p a) Nothing
    XPrim2 p a b -> simpPrim2 env dst p a b emitOp emitImm aliasTo

simpPrim2
  :: SimpEnv -> Ref -> Prim2Op -> Ref -> Ref
  -> (XOp -> Maybe Shape -> State Int ([([Ref], XInstr)], SimpEnv))
  -> (Word64 -> State Int ([([Ref], XInstr)], SimpEnv))
  -> (Ref -> State Int ([([Ref], XInstr)], SimpEnv))
  -> State Int ([([Ref], XInstr)], SimpEnv)
simpPrim2 env _dst p a b emitOp emitImm aliasTo =
  case (shapeOf env a, shapeOf env b) of
    (Just (SImm x), Just (SImm y)) -> case p of
      P2Add | x + y < pairTag -> emitImm (x + y)
      P2Monus -> emitImm (if x > y then x - y else 0)
      P2Mul | y == 0 || x <= (pairTag - 1) `div` y -> emitImm (x * y)
      P2Lt -> emitImm (if x < y then 1 else 0)
      P2Eq -> emitImm (if x == y then 1 else 0)
      P2Quot -> emitImm (if y == 0 then 0 else x `quot` y)
      P2Rem -> emitImm (if y == 0 then x else x `rem` y)
      _ -> emitOp (XPrim2 p a b) Nothing
    _ -> case p of
      P2Add | isKnownZero env b -> aliasTo a
      P2Monus
        | isKnownZero env b -> aliasTo a
        | isKnownZero env a -> emitImm 0
      P2Mul
        | isKnownZero env a || isKnownZero env b -> emitImm 0
      P2Lt | a == b -> emitImm 0
      P2Eq | a == b -> emitImm 1
      P2Quot | isKnownZero env b -> emitImm 0
      P2Rem | isKnownZero env b -> aliasTo a
      _ -> emitOp (XPrim2 p a b) Nothing

--------------------------------------------------------------------------------
-- Pass 2: Divmod single-projection fusion (P2Divmod -> P2Quot / P2Rem)
--------------------------------------------------------------------------------

data UseKind = ULeft | URight | UOther deriving (Eq)

collectUses :: XGraph -> IM.IntMap [UseKind]
collectUses = goBlock IM.empty
  where
    add k r m = IM.insertWith (++) r [k] m
    addMany k rs m = foldl' (\acc r -> add k r acc) m rs
    goBlock m (XBlock ops out) = add UOther out (foldl' goInstr m ops)
    goMulti m (XBlock ops outs) = addMany UOther outs (foldl' goInstr m ops)
    goTailBlock m (XBlock ops tl) = goTail (foldl' goInstr m ops) tl
    goTail m tl = case tl of
      XTailDynamic f s -> add UOther f (add UOther s m)
      XTailStop r -> add UOther r m
      XTailContinue vs pk -> addMany UOther vs (addMany UOther (packUses pk) m)
      XTailChoose c l r -> goTailBlock (goTailBlock (add UOther c m) l) r
    goInstr m (_, ins) = case ins of
      XSimple (XLeft r)  -> add ULeft r m
      XSimple (XRight r) -> add URight r m
      XSimple op         -> addMany UOther (xopUses op) m
      XChoose c l r      -> goMulti (goMulti (add UOther c m) l) r
      XLoop f is pk _ b  -> goTailBlock (add UOther f (addMany UOther is (addMany UOther (packUses pk) m))) b

fuseDivmod :: XGraph -> XGraph
fuseDivmod g =
  let usesMap = collectUses g
      -- Collect all P2Divmod definitions: ref -> (a, b)
      divmods = collectDivmods g
      onlyLeft r = case IM.lookup r usesMap of
        Just ks -> not (null ks) && all (== ULeft) ks
        Nothing -> False
      onlyRight r = case IM.lookup r usesMap of
        Just ks -> not (null ks) && all (== URight) ks
        Nothing -> False
      rwBlock (XBlock ops out) = XBlock (map rwInstr ops) out
      rwMulti (XBlock ops outs) = XBlock (map rwInstr ops) outs
      rwTailBlock (XBlock ops tl) = XBlock (map rwInstr ops) (rwTail tl)
      rwTail tl = case tl of
        XTailChoose c l r -> XTailChoose c (rwTailBlock l) (rwTailBlock r)
        _ -> tl
      rwInstr (ds, ins) = case ins of
        XSimple (XLeft r) | onlyLeft r, Just (a, b) <- IM.lookup r divmods ->
          (ds, XSimple (XPrim2 P2Quot a b))
        XSimple (XRight r) | onlyRight r, Just (a, b) <- IM.lookup r divmods ->
          (ds, XSimple (XPrim2 P2Rem a b))
        XChoose c l r -> (ds, XChoose c (rwMulti l) (rwMulti r))
        XLoop f is pk ps b -> (ds, XLoop f is pk ps (rwTailBlock b))
        _ -> (ds, ins)
  in rwBlock g
  where
    collectDivmods (XBlock ops _) = foldl' goIns IM.empty ops
    collectMulti (XBlock ops _) = foldl' goIns IM.empty ops
    collectTail (XBlock ops tl) = IM.union (foldl' goIns IM.empty ops) (goTl tl)
    goTl (XTailChoose _ l r) = IM.union (collectTail l) (collectTail r)
    goTl _ = IM.empty
    goIns m ([r], XSimple (XPrim2 P2Divmod a b)) = IM.insert r (a, b) m
    goIns m (_, XChoose _ l r) = IM.union m (IM.union (collectMulti l) (collectMulti r))
    goIns m (_, XLoop _ _ _ _ b) = IM.union m (collectTail b)
    goIns m _ = m

--------------------------------------------------------------------------------
-- Pass 3: Loop tail-branch deforestation (XTailChoose / XTailStop / XTailContinue)
--------------------------------------------------------------------------------

type DefMap = IM.IntMap XOp

defSimple :: [([Ref], XInstr)] -> DefMap -> DefMap
defSimple ops m = foldl' add m ops
  where
    add acc ([r], XSimple op) = IM.insert r op acc
    add acc _ = acc

deforestLoopTails :: XGraph -> State Int XGraph
deforestLoopTails = goBlock IM.empty
  where
    goBlock dm (XBlock ops out) = do
      ops' <- goOps dm ops
      pure (XBlock ops' out)
    goMulti dm (XBlock ops outs) = do
      ops' <- goOps dm ops
      pure (XBlock ops' outs)
    goOps _ [] = pure []
    goOps dm ((ds, ins) : rest) = do
      ins' <- case ins of
        XSimple _ -> pure ins
        XChoose c l r -> XChoose c <$> goMulti dm l <*> goMulti dm r
        XLoop f is pk ps body -> XLoop f is pk ps <$> goTailBlock dm body
      let dm' = case (ds, ins') of
            ([r], XSimple op) -> IM.insert r op dm
            _ -> dm
      more <- goOps dm' rest
      pure ((ds, ins') : more)
    goTailBlock dm (XBlock ops tl) = do
      ops' <- goOps dm ops
      let dm' = defSimple ops' dm
      case tl of
        XTailChoose c l r -> do
          l' <- goTailBlock dm' l
          r' <- goTailBlock dm' r
          pure (XBlock ops' (XTailChoose c l' r'))
        XTailDynamic fl st -> pushTail dm' ops' fl st
        _ -> pure (XBlock ops' tl)

-- Recognize trailing XChoose feeding (fl, st) and push into XTailChoose.
pushTail :: DefMap -> [([Ref], XInstr)] -> Ref -> Ref -> State Int (XBlock XLoopTail)
pushTail dm ops fl st = case reverse ops of
  -- Pattern A: [fl, st] = XChoose c l r (in either order)
  ([d1, d2], XChoose c (XBlock lops [l1, l2]) (XBlock rops [r1, r2])) : revInit
    | (d1 == fl && d2 == st) -> do
        l' <- pushTail (defSimple lops dm) lops l1 l2
        r' <- pushTail (defSimple rops dm) rops r1 r2
        pure (XBlock (reverse revInit) (XTailChoose c l' r'))
    | (d1 == st && d2 == fl) -> do
        l' <- pushTail (defSimple lops dm) lops l2 l1
        r' <- pushTail (defSimple rops dm) rops r2 r1
        pure (XBlock (reverse revInit) (XTailChoose c l' r'))
  -- Pattern B: [ch] = XChoose c l r followed by fl = Left ch, st = Right ch
  _ -> case matchTrailingPairChoose ops fl st of
    Just (prefixOps, c, l, r) -> do
      l' <- blockToTail dm l
      r' <- blockToTail dm r
      pure (XBlock prefixOps (XTailChoose c l' r'))
    Nothing -> pure (XBlock ops (classifyFlag dm fl st))

matchTrailingPairChoose
  :: [([Ref], XInstr)] -> Ref -> Ref
  -> Maybe ([([Ref], XInstr)], Ref, XBlock Ref, XBlock Ref)
matchTrailingPairChoose ops fl st = case reverse ops of
  ([a], XSimple opA) : ([b], XSimple opB) : ([ch], XChoose c (XBlock lops [lo]) (XBlock rops [ro])) : revInit
    | (a == fl && b == st && opA == XLeft ch && opB == XRight ch)
      || (a == st && b == fl && opA == XRight ch && opB == XLeft ch) ->
        Just (reverse revInit, c, XBlock lops lo, XBlock rops ro)
  _ -> Nothing

blockToTail :: DefMap -> XBlock Ref -> State Int (XBlock XLoopTail)
blockToTail dm (XBlock ops out) =
  let dm' = defSimple ops dm
  in case reverse ops of
    ([ch], XChoose c (XBlock lops [lo]) (XBlock rops [ro])) : revInit | ch == out -> do
      l' <- blockToTail dm' (XBlock lops lo)
      r' <- blockToTail dm' (XBlock rops ro)
      pure (XBlock (reverse revInit) (XTailChoose c l' r'))
    _ -> case IM.lookup out dm' of
      Just (XCons a b)   -> pure (XBlock ops (classifyFlag dm' a b))
      Just (XConsNZ a b) -> pure (XBlock ops (classifyFlag dm' a b))
      Just (XSucc b)     -> pure (XBlock ops (XTailStop b))
      Just (XImm 0)      -> pure (XBlock ops (XTailStop out))
      Just (XImm k) -> do
        r <- freshRef
        pure (XBlock (ops ++ [([r], XSimple (XImm (k - 1)))]) (XTailStop r))
      _ -> do
        fl <- freshRef
        st <- freshRef
        pure (XBlock (ops ++ [([fl], XSimple (XLeft out)), ([st], XSimple (XRight out))]) (XTailDynamic fl st))

classifyFlag :: DefMap -> Ref -> Ref -> XLoopTail
classifyFlag dm fl st = case IM.lookup fl dm of
  Just (XImm 0)      -> XTailStop st
  Just (XImm _)      -> XTailContinue [st] (PLeaf st)
  Just (XCons _ _)   -> XTailContinue [st] (PLeaf st)
  Just (XConsNZ _ _) -> XTailContinue [st] (PLeaf st)
  Just (XSucc _)     -> XTailContinue [st] (PLeaf st)
  _                  -> XTailDynamic fl st

--------------------------------------------------------------------------------
-- Pass 4: Multi-result Choose deforestation
--------------------------------------------------------------------------------

deforestChoose :: XGraph -> State Int XGraph
deforestChoose g =
  let usesMap = collectUses g
      onlyProj r = case IM.lookup r usesMap of
        Just ks -> not (null ks) && all (\k -> k == ULeft || k == URight) ks
        Nothing -> False
      goBlock dm splitMap (XBlock ops out) = do
        (ops', _) <- goOps dm splitMap ops
        pure (XBlock ops' out)
      goMulti dm splitMap (XBlock ops outs) = do
        (ops', _) <- goOps dm splitMap ops
        pure (XBlock ops' outs)
      goTailBlock dm splitMap (XBlock ops tl) = do
        (ops', sm') <- goOps dm splitMap ops
        tl' <- case tl of
          XTailChoose c l r -> XTailChoose c <$> goTailBlock (defSimple ops' dm) sm' l <*> goTailBlock (defSimple ops' dm) sm' r
          _ -> pure tl
        pure (XBlock ops' tl')
      goOps _ sm [] = pure ([], sm)
      goOps dm sm ((ds, ins) : rest) = case (ds, ins) of
        ([r], XSimple (XLeft x)) | Just (l, _) <- IM.lookup x sm -> do
          (more, smFinal) <- goOps (IM.insert r (XCopy l) dm) sm rest
          pure (([r], XSimple (XCopy l)) : more, smFinal)
        ([r], XSimple (XRight x)) | Just (_, ri) <- IM.lookup x sm -> do
          (more, smFinal) <- goOps (IM.insert r (XCopy ri) dm) sm rest
          pure (([r], XSimple (XCopy ri)) : more, smFinal)
        ([r], XChoose c l@(XBlock lops [lo]) ri@(XBlock rops [ro]))
          | onlyProj r && (canSplitForProj (defSimple lops dm) lo || canSplitForProj (defSimple rops dm) ro) -> do
              XBlock lops1 louts1 <- goMulti dm sm l
              XBlock rops1 routs1 <- goMulti dm sm ri
              case (louts1, routs1) of
                ([lo1], [ro1]) -> do
                  l2 <- splitArmProj (defSimple lops1 dm) lops1 lo1
                  r2 <- splitArmProj (defSimple rops1 dm) rops1 ro1
                  a <- freshRef
                  b <- freshRef
                  let sm' = IM.insert r (a, b) sm
                  (more, smFinal) <- goOps dm sm' rest
                  pure (([a, b], XChoose c l2 r2) : more, smFinal)
                _ -> error "deforestChoose: expected single-output arms"
        (_, XChoose c l ri) -> do
          l' <- goMulti dm sm l
          r' <- goMulti dm sm ri
          (more, smFinal) <- goOps dm sm rest
          pure ((ds, XChoose c l' r') : more, smFinal)
        (_, XLoop f is pk ps b) -> do
          b' <- goTailBlock dm sm b
          (more, smFinal) <- goOps dm sm rest
          pure ((ds, XLoop f is pk ps b') : more, smFinal)
        ([r], XSimple op) -> do
          (more, smFinal) <- goOps (IM.insert r op dm) sm rest
          pure (([r], XSimple op) : more, smFinal)
        _ -> do
          (more, smFinal) <- goOps dm sm rest
          pure ((ds, ins) : more, smFinal)
  in goBlock IM.empty IM.empty g

canSplitForProj :: DefMap -> Ref -> Bool
canSplitForProj dm r = case IM.lookup r dm of
  Just (XCons _ _)   -> True
  Just (XConsNZ _ _) -> True
  Just (XSucc _)     -> True
  Just (XImm _)      -> True
  _                  -> False

splitArmProj :: DefMap -> [([Ref], XInstr)] -> Ref -> State Int (XBlock [Ref])
splitArmProj dm ops out = case IM.lookup out dm of
  Just (XCons a b)   -> pure (XBlock ops [a, b])
  Just (XConsNZ a b) -> pure (XBlock ops [a, b])
  Just (XSucc b) -> do
    z <- freshRef
    pure (XBlock (ops ++ [([z], XSimple (XImm 0))]) [z, b])
  Just (XImm k) -> do
    z <- freshRef
    t <- freshRef
    pure (XBlock (ops ++ [([z], XSimple (XImm 0)), ([t], XSimple (XImm (if k == 0 then 0 else k - 1)))]) [z, t])
  _ -> do
    a <- freshRef
    b <- freshRef
    pure (XBlock (ops ++ [([a], XSimple (XLeft out)), ([b], XSimple (XRight out))]) [a, b])

--------------------------------------------------------------------------------
-- Pass 5: Loop state scalarization (unpacking loop-carried pairs into scalars)
--------------------------------------------------------------------------------

maxLoopArity :: Int
maxLoopArity = 4

scalarizeLoops :: XGraph -> State Int XGraph
scalarizeLoops g =
  let usesMap = collectUses g
      onlyProj r = case IM.lookup r usesMap of
        Just ks -> not (null ks) && all (\k -> k == ULeft || k == URight) ks
        Nothing -> False
      goBlock dm (XBlock ops out) = XBlock <$> goOps dm ops <*> pure out
      goMulti dm (XBlock ops outs) = XBlock <$> goOps dm ops <*> pure outs
      goTailBlock dm (XBlock ops tl) = do
        ops' <- goOps dm ops
        let dm' = defSimple ops' dm
        tl' <- case tl of
          XTailChoose c l r -> XTailChoose c <$> goTailBlock dm' l <*> goTailBlock dm' r
          _ -> pure tl
        pure (XBlock ops' tl')
      goOps _ [] = pure []
      goOps dm ((ds, ins) : rest) = case ins of
        XSimple op -> do
          let dm' = case ds of [r] -> IM.insert r op dm; _ -> dm
          more <- goOps dm' rest
          pure ((ds, ins) : more)
        XChoose c l r -> do
          l' <- goMulti dm l
          r' <- goMulti dm r
          more <- goOps dm rest
          pure ((ds, XChoose c l' r') : more)
        XLoop f inits initPk ps body -> do
          body1 <- goTailBlock dm body
          (preOps, ins') <- tryScalarizeLoop onlyProj dm (XLoop f inits initPk ps body1)
          more <- goOps dm rest
          pure (preOps ++ [(ds, ins')] ++ more)
  in goBlock IM.empty g

-- Split a ref that can be losslessly reconstructed via Cons(a, b) (excludes XImm 0!).
canSplitExact :: DefMap -> Ref -> Bool
canSplitExact dm r = case IM.lookup r dm of
  Just (XCons _ _)   -> True
  Just (XConsNZ _ _) -> True
  Just (XSucc _)     -> True
  Just (XImm k)      -> k >= 1
  _                  -> False

splitExact :: DefMap -> Ref -> State Int ([([Ref], XInstr)], Ref, Ref)
splitExact dm r = case IM.lookup r dm of
  Just (XCons a b)   -> pure ([], a, b)
  Just (XConsNZ a b) -> pure ([], a, b)
  Just (XSucc b) -> do
    z <- freshRef
    pure ([([z], XSimple (XImm 0))], z, b)
  Just (XImm k) | k >= 1 -> do
    z <- freshRef
    t <- freshRef
    pure ([([z], XSimple (XImm 0)), ([t], XSimple (XImm (k - 1)))], z, t)
  _ -> error "splitExact called on unsplittable ref"

tryScalarizeLoop :: (Ref -> Bool) -> DefMap -> XInstr -> State Int ([([Ref], XInstr)], XInstr)
tryScalarizeLoop onlyProj dm lp@(XLoop f inits initPk ps body)
  | length ps >= maxLoopArity = pure ([], lp)
  | hasDynamicTail body = pure ([], lp)
  | otherwise =
      case [ idx
           | (idx, (p, ini)) <- zip [0..] (zip ps inits)
           , onlyProj p
           , canSplitExact dm ini
           , allContinuesSplittable idx dm body
           ] of
        [] -> pure ([], lp)
        idx : _ -> do
          let p = ps !! idx
              ini = inits !! idx
          (preOps, i1, i2) <- splitExact dm ini
          p1 <- freshRef
          p2 <- freshRef
          let inits' = replaceAt idx [i1, i2] inits
              ps' = replaceAt idx [p1, p2] ps
              initPk' = replacePackLeaf ini (PCons (PLeaf i1) (PLeaf i2)) initPk
          body' <- rewriteLoopBody idx p p1 p2 dm body
          pure (preOps, XLoop f inits' initPk' ps' body')
tryScalarizeLoop _ _ other = pure ([], other)

hasDynamicTail :: XBlock XLoopTail -> Bool
hasDynamicTail (XBlock _ tl) = case tl of
  XTailDynamic _ _ -> True
  XTailChoose _ l r -> hasDynamicTail l || hasDynamicTail r
  _ -> False

allContinuesSplittable :: Int -> DefMap -> XBlock XLoopTail -> Bool
allContinuesSplittable idx dm (XBlock ops tl) =
  let dm' = defSimple ops dm
  in case tl of
    XTailDynamic _ _ -> False
    XTailStop _ -> True
    XTailContinue vs _ -> canSplitExact dm' (vs !! idx)
    XTailChoose _ l r -> allContinuesSplittable idx dm' l && allContinuesSplittable idx dm' r

rewriteLoopBody :: Int -> Ref -> Ref -> Ref -> DefMap -> XBlock XLoopTail -> State Int (XBlock XLoopTail)
rewriteLoopBody idx p p1 p2 dm (XBlock ops tl) = do
  let ops' = map rwInstr ops
      dm' = defSimple ops' dm
  case tl of
    XTailStop r -> pure (XBlock ops' (XTailStop r))
    XTailDynamic fl st -> pure (XBlock ops' (XTailDynamic fl st))
    XTailChoose c l r -> do
      l' <- rewriteLoopBody idx p p1 p2 dm' l
      r' <- rewriteLoopBody idx p p1 p2 dm' r
      pure (XBlock ops' (XTailChoose c l' r'))
    XTailContinue vs pk -> do
      let v = vs !! idx
      (extra, v1, v2) <- splitExact dm' v
      let vs' = replaceAt idx [v1, v2] vs
          pk' = replacePackLeaf v (PCons (PLeaf v1) (PLeaf v2)) pk
      pure (XBlock (ops' ++ extra) (XTailContinue vs' pk'))
  where
    rwInstr (ds, ins) = case ins of
      XSimple (XLeft x)  | x == p -> (ds, XSimple (XCopy p1))
      XSimple (XRight x) | x == p -> (ds, XSimple (XCopy p2))
      XChoose c l r -> (ds, XChoose c (rwMulti l) (rwMulti r))
      XLoop f is pk ps b -> (ds, XLoop f is pk ps (rwNestedTail b))
      _ -> (ds, ins)
    rwMulti (XBlock bops outs) = XBlock (map rwInstr bops) outs
    rwNestedTail (XBlock bops btl) = XBlock (map rwInstr bops) $ case btl of
      XTailChoose c l r -> XTailChoose c (rwNestedTail l) (rwNestedTail r)
      _ -> btl

replaceAt :: Int -> [a] -> [a] -> [a]
replaceAt i repl xs = take i xs ++ repl ++ drop (i + 1) xs

replacePackLeaf :: Ref -> PackTree -> PackTree -> PackTree
replacePackLeaf target repl (PLeaf r)
  | r == target = repl
  | otherwise   = PLeaf r
replacePackLeaf target repl (PCons a b) =
  PCons (replacePackLeaf target repl a) (replacePackLeaf target repl b)

--------------------------------------------------------------------------------
-- Pass 6: Dead code elimination
--------------------------------------------------------------------------------

dce :: XGraph -> XGraph
dce = fst . dceBlock (:[])

dceBlock :: (a -> [Ref]) -> XBlock a -> (XBlock a, IS.IntSet)
dceBlock roots (XBlock ops out) = (XBlock kept out, liveIn)
  where
    (kept, liveIn) = foldr visit ([], IS.fromList (roots out)) ops
    visit (ds, ins) (acc, live)
      | all (`IS.notMember` live) ds = (acc, live)
      | otherwise =
          let liveAfter = foldl' (flip IS.delete) live ds
          in case ins of
            XSimple op ->
              ((ds, ins) : acc, foldl' (flip IS.insert) liveAfter (xopUses op))
            XChoose c l r ->
              -- Narrow multi-result Choose to only live outputs!
              let mask = map (`IS.member` live) ds
                  pick xs = [x | (x, True) <- zip xs mask]
                  ds' = pick ds
                  XBlock lops louts = l
                  XBlock rops routs = r
                  (l', u) = dceBlock id (XBlock lops (pick louts))
                  (r', v) = dceBlock id (XBlock rops (pick routs))
              in ((ds', XChoose c l' r') : acc, IS.insert c (IS.unions [u, v, liveAfter]))
            XLoop f inits initPk ps body ->
              let (body', caps) = dceTailBlock body
                  free = foldl' (flip IS.delete) caps ps
                  needed = IS.unions
                    [ IS.singleton f
                    , IS.fromList inits
                    , IS.fromList (packUses initPk)
                    , free
                    , liveAfter
                    ]
              in ((ds, XLoop f inits initPk ps body') : acc, needed)

dceTailBlock :: XBlock XLoopTail -> (XBlock XLoopTail, IS.IntSet)
dceTailBlock (XBlock ops tl) =
  let (tl', tailLive) = case tl of
        XTailDynamic f s -> (tl, IS.fromList [f, s])
        XTailStop r -> (tl, IS.singleton r)
        XTailContinue vs pk -> (tl, IS.fromList (vs ++ packUses pk))
        XTailChoose c l r ->
          let (l', u) = dceTailBlock l
              (r', v) = dceTailBlock r
          in (XTailChoose c l' r', IS.insert c (IS.union u v))
      (XBlock ops' _, liveIn) = dceBlock (const (IS.toList tailLive)) (XBlock ops ())
  in (XBlock ops' tl', liveIn)

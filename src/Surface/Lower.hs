-- | From first-order IR to one core term.
--
-- Each group of mutually recursive instances becomes an @repeat@ running a
-- small machine: one transition per iteration, with an explicit stack when
-- some recursive call is not a tail call (spec 3.7b, 11.1). A single return
-- site can use a separate counted loop for unwinding. Entry fuel comes from
-- the rule that accepted the recursion (11.2, 11.3); where that rule needs
-- a node count, bounds are threaded alongside the values (11.7).
module Surface.Lower (lower, lowerWithFunctions, lowerWithBody, checkTermination,
                      checkMeasureDependencies, unboundedInstances) where

import Control.Monad (forM, guard, unless)
import Control.Monad.State.Strict
import Data.Graph (SCC (..), stronglyConnComp)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (elemIndex)
import qualified Data.Map as M
import Data.Maybe (fromMaybe, mapMaybe)
import qualified Data.Set as S
import Numeric.Natural (Natural)

import Core.Build
import qualified Core.Growth as G
import Core.Library
import Core.Opt (simplify)
import Core.Term
import Surface.IR
import qualified Surface.Recursion as P
import qualified Surface.Traversal as T

-- | How a recursive group's number of calls is bounded.
data Kind
  = KStruct (IM.IntMap Int) Bool Bool
    -- ^ structural (11.2): the argument position per member; whether the
    -- recursion follows only the right spine; whether calls made by one
    -- invocation go to disjoint parts
  | KMeasure Bool
    -- ^ stated measure (11.3); whether the calls' measures provably sum to
    -- at most the caller's (11.3a)

data Group = Group
  { grMembers :: [Int]
  , grKind :: Kind
  }

-- | @lower linear program@: @linear@ holds the instances for which the
-- prover established 11.3a. The program must already be erased.
lower :: IS.IntSet -> Program -> Either String (Term, [String], Maybe P.Plan)
lower linear prog = do
  (step,warnings,plan,_) <- lowerWithFunctions linear prog
  pure (step,warnings,plan)

-- Keep standalone specializations for resource analysis. The executable
-- still goes through the ordinary whole-step simplifier.
lowerWithFunctions :: IS.IntSet -> Program
                   -> Either String (Term, [String], Maybe P.Plan, [(Name,Term)])
lowerWithFunctions linear prog = do
  (step,warnings,plan,functions,_) <- lowerWithBody linear prog
  pure (step,warnings,plan,functions)

lowerWithBody :: IS.IntSet -> Program
              -> Either String (Term, [String], Maybe P.Plan, [(Name,Term)], T.Body)
lowerWithBody linear prog0 = do
  let reach = reachable prog0
      insts0 = IM.restrictKeys (progInsts prog0) reach
      sccs = stronglyConnComp
               [ (i, i, IS.toList (instCalls inst)) | (i, inst) <- IM.toList insts0 ]
      cyclic = [ ms | CyclicSCC ms <- sccs ]
            ++ [ [i] | AcyclicSCC i <- sccs, i `IS.member` instCalls (insts0 IM.! i) ]
  groups <- forM cyclic $ \ms -> do
    k <- classify linear insts0 ms
    pure (Group ms k)
  let groupOf = IM.fromList [ (i, g) | g <- groups, i <- grMembers g ]
      prog1 = sizePass groupOf prog0 { progInsts = insts0 }
      (body, warns, functions) = codegen groupOf prog1
  pure (T.emit body, warns, candidate groupOf prog1, functions, body)

-- Fuel must be computable before entering the machine. A measure edge
-- inside a component would also change the groups used by the prover.
checkMeasureDependencies :: Program -> Either String ()
checkMeasureDependencies prog = mapM_ check cycles
  where
    insts = progInsts prog
    cycles = [ IS.fromList ms | CyclicSCC ms <- stronglyConnComp
                 [ (i, i, IS.toList (instCalls f)) | (i,f) <- IM.toList insts ] ]
    check group = mapM_ (member group . (insts IM.!)) (IS.toList group)
    member group f = case instMeasure f of
      Just b | not (IS.disjoint group (blockCalls b)) ->
        Left (show (instPos f) ++ ": cyclic dependency in the measure of " ++ instName f)
      _ -> Right ()

-- | Every recursive group must be accepted by 11.2 or 11.3, including
-- functions that only contracts mention: induction over a function that
-- does not terminate would prove anything.
checkTermination :: IS.IntSet -> Program -> Either String ()
checkTermination linear prog = case terminationFailures linear prog of
  (_,msg) : _ -> Left msg
  [] -> Right ()

-- The linearity proof affects the cost of measured fuel, never whether
-- a group has a bound. Use the same classifier to select retry targets.
unboundedInstances :: Program -> IS.IntSet
unboundedInstances = IS.fromList . concatMap fst . terminationFailures IS.empty

terminationFailures :: IS.IntSet -> Program -> [([Int],String)]
terminationFailures linear prog =
  [ (ms,msg) | CyclicSCC ms <- sccs, Left msg <- [classify linear insts ms] ]
  where
    insts = progInsts prog
    sccs = stronglyConnComp
      [ (i, i, IS.toList (blockCalls (instBody inst))) | (i, inst) <- IM.toList insts ]

instCalls :: Inst -> IS.IntSet
instCalls i = IS.union (blockCalls (instBody i)) (maybe IS.empty blockCalls (instMeasure i))

reachable :: Program -> IS.IntSet
reachable p = go IS.empty (IS.toList (blockCalls (progMain p)))
  where
    go seen [] = seen
    go seen (i : rest)
      | i `IS.member` seen = go seen rest
      | otherwise = case IM.lookup i (progInsts p) of
          Just inst -> go (IS.insert i seen) (IS.toList (instCalls inst) ++ rest)
          Nothing -> go seen rest

-- Classification (11.2, 11.3) ------------------------------------------------

-- | Calls into the group made by a block, with the origins of their
-- arguments.
groupCalls :: IS.IntSet -> Block -> [(Int, [Maybe Origin])]
groupCalls grp (Block ss _) = concatMap stmt ss
  where
    stmt s = case s of
      SLet _ (RCall g _ orgs _) | g `IS.member` grp -> [(g, orgs)]
      SLet _ (RIf _ a b) -> groupCalls grp a ++ groupCalls grp b
      SOblig _ b -> groupCalls grp b
      SAssume b -> groupCalls grp b
      _ -> []

classify :: IS.IntSet -> IM.IntMap Inst -> [Int] -> Either String Kind
classify linear insts ms =
  case [ k | k@(KStruct _ True True) <- structural ] of
    k : _ -> Right k
    [] | all hasMeasure ms -> Right (KMeasure (all (`IS.member` linear) ms))
       | k : _ <- structural -> Right k
       | otherwise -> Left (show (instPos first) ++ ": cannot bound the recursion of "
            ++ instName first ++ ": no argument gets structurally smaller in every \
               \recursive call (spec 11.2). State a measure with a `decreasing` clause \
               \(11.3), or pass an explicit fuel argument (11.6b).")
  where
    root = head ms
    first = insts IM.! root
    grp = IS.fromList ms
    hasMeasure i = maybe False (const True) (instMeasure (insts IM.! i))
    -- On a call f -> g, choosing g's decreasing parameter forces f's:
    -- its argument must have a unique origin strictly inside that parameter.
    -- Every member can reach root, so following incoming calls from root
    -- determines the whole assignment, or finds a conflict. Trying root's
    -- parameters in order preserves the order of valid assignments.
    incoming = IM.fromListWith (++)
      [ (g, [(f, orgs)]) | f <- ms, (g, orgs) <- groupCalls grp (instBody (insts IM.! f)) ]
    arity g = length (instParams (insts IM.! g))
    structural = sortBest (mapMaybe try [0 .. arity root - 1])
    sortBest ks = [ k | k@(KStruct _ True True) <- ks ] ++ [ k | k@(KStruct _ False True) <- ks ]
               ++ [ k | k@(KStruct _ _ False) <- ks ]
    try k = follow IM.empty True [(root,k)]
    follow pos spine [] = do
      guard (IM.size pos == IS.size grp)
      pure (KStruct pos spine (all (disjoint pos) ms))
    follow pos spine ((g,k):todo) = case IM.lookup g pos of
      Just j -> guard (j == k) >> follow pos spine todo
      Nothing -> do
        guard (k >= 0 && k < arity g)
        callers <- forM (IM.findWithDefault [] g incoming) $ \(f,orgs) ->
          case drop k orgs of
            Just (j,p) : _ | not (null p) -> Just ((f,j), and p)
            _ -> Nothing
        follow (IM.insert g k pos) (spine && all snd callers) (map fst callers ++ todo)
    -- Count positions, including zero leaves. An ancestor in one branch
    -- and a descendant in another are compatible, never simultaneous.
    disjoint pos f = G.maxWeight (usage pos (instBody (insts IM.! f))) <= 1
    usage pos (Block ss _) = foldr (G.together . stmt) G.none ss
      where
        stmt s = case s of
          SLet _ (RCall g _ orgs _) | g `IS.member` grp -> case drop (pos IM.! g) orgs of
            Just (_, p) : _ -> G.subtree p
            _ -> G.none
          SLet _ (RIf _ a b) -> G.alternative (usage pos a) (usage pos b)
          _ -> G.none

-- Size bounds (11.7) ---------------------------------------------------------

-- | The argument position whose node count fuels calls into this group
-- from outside, if the group needs one.
needsBound :: Group -> Int -> Maybe Int
needsBound g i = case grKind g of
  KStruct pos False _ -> IM.lookup i pos
  _ -> Nothing

data Demand = Demand { dVars :: S.Set Name, dRes :: IS.IntSet }

sizePass :: IM.IntMap Group -> Program -> Program
sizePass groupOf prog
  | S.null (dVars demand) && IS.null (dRes demand) && not anyFuel = prog
  | otherwise = prog { progInsts = IM.map trInst insts, progMain = trBlock Nothing False (progMain prog) }
  where
    insts = progInsts prog
    (ins, ini, iss, ii) = progInputs prog
    inputBound = M.fromList [(ins, ins), (ini, ini), (iss, ins), (ii, ini)]

    -- every block with the instance it belongs to
    contexts :: [(Maybe Int, Block)]
    contexts = (Nothing, progMain prog)
      : concat [ (Just i, instBody inst) : [ (Just i, m) | Just m <- [instMeasure inst] ]
               | (i, inst) <- IM.toList insts ]

    sameGroup ctx g = case (ctx >>= (`IM.lookup` groupOf), IM.lookup g groupOf) of
      (Just a, Just b) -> grMembers a == grMembers b
      _ -> False

    -- the argument that must come with a bound at this call, if any
    fuelArg ctx g args
      | sameGroup ctx g = Nothing
      | otherwise = do
          grp <- IM.lookup g groupOf
          k <- needsBound grp g
          pure (args !! k)

    allStmts :: [(Maybe Int, Stmt)]
    allStmts = concat [ map ((,) ctx) (stmts b) | (ctx, b) <- contexts ]
      where stmts (Block ss _) = concatMap (\s -> s : sub s) ss
            sub s = case s of
              SLet _ (RIf _ a b) -> stmts a ++ stmts b
              _ -> []

    anyFuel = not (null [ () | (ctx, SLet _ (RCall g as _ _)) <- allStmts, Just _ <- [fuelArg ctx g as] ])

    defs :: M.Map Name Rhs
    defs = M.fromList [ (x, rhs) | (_, SLet x rhs) <- allStmts ]
    -- Follow only projections and aliases. The two fields of a rebuilt
    -- pair can share one size bound if no input position occurs twice.
    projection :: Atom -> (Atom, Path)
    projection a = walk a []
      where
        walk v@(AVar x) path = case M.lookup x defs of
          Just (RFst u) -> walk u (False : path)
          Just (RSnd u) -> walk u (True : path)
          Just (RAtom u) -> walk u path
          _ -> (v, path)
        walk v path = (v, path)

    -- The shallower companion is the root bound minus the shorter
    -- path length (saturating). That many ancestors lie outside both
    -- subtrees whenever either contributes any nodes.
    sharedBound :: Atom -> Atom -> Maybe Atom
    sharedBound a b =
      let (x,p) = projection a
          (y,q) = projection b
      in if x == y && G.maxWeight (G.together (G.subtree p) (G.subtree q)) <= 1
           then Just (if length p <= length q then a else b)
           else Nothing

    paramOf :: M.Map Name (Int, Int)
    paramOf = M.fromList [ (p, (i, k)) | (i, inst) <- IM.toList insts, (k, p) <- zip [0 ..] (instParams inst) ]
    callSites :: IM.IntMap [[Atom]]
    callSites = IM.fromListWith (++) [ (g, [as]) | (_, SLet _ (RCall g as _ _)) <- allStmts ]

    demand :: Demand
    demand = execState (mapM_ seed allStmts) (Demand S.empty IS.empty)
      where
        seed (ctx, s) = case s of
          SLet _ (RCall g as _ _) -> mapM_ need (fuelArg ctx g as)
          _ -> pure ()
        need a = case a of
          ANat _ -> pure ()
          AVar x
            | x `M.member` inputBound -> pure ()
            | otherwise -> do
                seen <- gets (S.member x . dVars)
                unless seen $ do
                  modify (\d -> d { dVars = S.insert x (dVars d) })
                  case (M.lookup x defs, M.lookup x paramOf) of
                    (Just rhs, _) -> needRhs rhs
                    (_, Just (i, k)) ->
                      mapM_ (\as -> need (as !! k)) (IM.findWithDefault [] i callSites)
                    _ -> pure ()
        needRhs rhs = case rhs of
          RAtom a -> need a
          RPair a b -> maybe (need a >> need b) need (sharedBound a b)
          RFst a -> need a
          RSnd a -> need a
          RPrim p a b -> case p of
            PAdd -> need a >> need b
            PMonus -> need a
            PDivmod -> need a
            _ -> pure ()
          RIf _ (Block _ a) (Block _ b) -> need a >> need b
          RCall g _ _ _ -> do
            seen <- gets (IS.member g . dRes)
            unless seen $ do
              modify (\d -> d { dRes = IS.insert g (dRes d) })
              case IM.lookup g insts of
                Just inst -> let Block _ r = instBody inst in need r
                Nothing -> pure ()

    wanted x = x `S.member` dVars demand
    sizedRes g = g `IS.member` dRes demand
    extraParams i = [ k | (k, p) <- zip [0 ..] (instParams (insts IM.! i)), wanted p ]

    bnd a = case a of
      ANat n -> ANat n
      AVar x -> AVar (fromMaybe (x ++ "#") (M.lookup x inputBound))

    trInst inst = inst
      { instParams = instParams inst ++ [ p ++ "#" | p <- instParams inst, wanted p ]
      , instBody = trBlock (Just (instId inst)) (sizedRes (instId inst)) (instBody inst)
      , instMeasure = trBlock (Just (instId inst)) False <$> instMeasure inst }

    -- with sized = True the block returns (bound, value)
    trBlock ctx sized (Block ss r)
      | not sized = Block (concatMap (tr ctx) ss) r
      | otherwise = case (reverse ss, r) of
          (SLet x rhs : before, AVar x') | x == x', passes rhs ->
            let stmts' = concatMap (tr ctx) (reverse before)
            in Block (stmts' ++ [SLet (x ++ "#p") (trCall ctx True rhs)]) (AVar (x ++ "#p"))
          _ -> let rp = "ret#" ++ show (length ss) ++ atomName r
               in Block (concatMap (tr ctx) ss ++ [SLet rp (RPair (bnd r) r)]) (AVar rp)
    atomName (AVar x) = x
    atomName (ANat n) = show n
    -- right-hand sides that can produce the (bound, value) pair themselves
    passes rhs = case rhs of
      RCall g _ _ _ -> sizedRes g
      RIf {} -> True
      _ -> False

    trCall ctx sized rhs = case rhs of
      RCall g as orgs _ ->
        let ks = extraParams g
        in RCall g (as ++ [ bnd (as !! k) | k <- ks ]) (orgs ++ map (const Nothing) ks)
                 (bnd <$> fuelArg ctx g as)
      RIf c a b -> RIf c (trBlock ctx sized a) (trBlock ctx sized b)
      _ -> rhs

    tr ctx s = case s of
      SLet x rhs@(RCall g _ _ _)
        | sizedRes g -> [SLet (x ++ "#p") (trCall ctx True rhs)]
                        ++ [ SLet (x ++ "#") (RFst (AVar (x ++ "#p"))) | wanted x ]
                        ++ [SLet x (RSnd (AVar (x ++ "#p")))]
        | otherwise -> [SLet x (trCall ctx False rhs)]
      SLet x rhs@(RIf {})
        | wanted x -> [ SLet (x ++ "#p") (trCall ctx True rhs)
                      , SLet (x ++ "#") (RFst (AVar (x ++ "#p")))
                      , SLet x (RSnd (AVar (x ++ "#p"))) ]
        | otherwise -> [SLet x (trCall ctx False rhs)]
      SLet x rhs
        | wanted x -> s : companion x rhs
        | otherwise -> [s]
      _ -> [s]

    companion x rhs =
      let xb = x ++ "#"
          t = x ++ "#t"
          q = x ++ "#q"
      in case rhs of
        RAtom a -> [SLet xb (RAtom (bnd a))]
        RPair a b -> case sharedBound a b of
          Just v -> [SLet xb (RPair (ANat 0) (bnd v))]
          Nothing -> [SLet t (RPrim PAdd (bnd a) (bnd b)), SLet xb (RPair (ANat 0) (AVar t))]
        RFst a -> [SLet xb (RSnd (bnd a))]
        RSnd a -> [SLet xb (RSnd (bnd a))]
        RPrim p a b -> case p of
          PAdd -> [SLet xb (RPrim PAdd (bnd a) (bnd b))]
          PMonus -> [SLet xb (RAtom (bnd a))]
          PMul -> [SLet xb (RAtom (AVar x))]
          PLt -> [SLet xb (RAtom (ANat 1))]
          PEq -> [SLet xb (RAtom (ANat 1))]
          PDivmod -> [ SLet q (RFst (AVar x)), SLet t (RPrim PAdd (AVar q) (bnd a))
                     , SLet xb (RPair (ANat 0) (AVar t)) ]
        _ -> []

-- Machines -------------------------------------------------------------------

-- | A function body in tail form with respect to its recursive group.
data Tail
  = TRet Atom
  | TLet Name Rhs Tail
  | TIf Atom Tail Tail
  | TCall Int [Atom] (Maybe Kont)       -- ^ Nothing: a tail call
  | TPush Kont Tail                     -- ^ the tail returns into the frame

data Kont = Kont { kId :: Int, kVar :: Name, kSaved :: [Name], kBody :: Tail }

hasRec :: IS.IntSet -> Block -> Bool
hasRec grp b = not (null (groupCalls grp b))

toTail :: IS.IntSet -> Block -> State Int Tail
toTail grp (Block ss0 r) = go ss0
  where
    go ss = case ss of
      [] -> pure (TRet r)
      SLet x (RCall g as _ _) : rest | g `IS.member` grp ->
        if null rest && r == AVar x then pure (TCall g as Nothing)
        else TCall g as . Just <$> kont x rest
      SLet x (RIf c a b) : rest | hasRec grp a || hasRec grp b -> do
        ta <- toTail grp a
        tb <- toTail grp b
        if null rest && r == AVar x then pure (TIf c ta tb)
        else (\k -> TPush k (TIf c ta tb)) <$> kont x rest
      SLet x rhs : rest -> TLet x rhs <$> go rest
      _ : rest -> go rest
    kont x rest = do
      n <- state (\k -> (k, k + 1))
      body <- go rest
      pure (Kont n x (S.toList (S.delete x (freeVarsStmts rest r))) body)

-- Dispatch indexes this list by kId. Follow the allocation order in
-- toTail, which visits both branches before numbering their join.
konts :: Tail -> [Kont]
konts t = case t of
  TRet _ -> []
  TLet _ _ k -> konts k
  TIf _ a b -> konts a ++ konts b
  TCall _ _ k -> maybe [] (\kk -> kk : konts (kBody kk)) k
  TPush k b -> konts b ++ (k : konts (kBody k))

-- | Largest number of recursive calls one invocation makes on any path (B
-- of 11.3), and of join frames it pushes.
countCalls, countJoins :: Tail -> Natural
countCalls t = case t of
  TRet _ -> 0
  TLet _ _ k -> countCalls k
  TIf _ a b -> max (countCalls a) (countCalls b)
  TCall _ _ k -> 1 + maybe 0 (countCalls . kBody) k
  TPush k b -> countCalls b + countCalls (kBody k)
countJoins t = case t of
  TRet _ -> 0
  TLet _ _ k -> countJoins k
  TIf _ a b -> max (countJoins a) (countJoins b)
  TCall _ _ k -> maybe 0 (countJoins . kBody) k
  TPush k b -> 1 + countJoins b + countJoins (kBody k)

-- The two-phase machine initializes its private stack inside the loop wrapper.
data Entry = Arguments | MemberAndArguments | MemberArgumentsAndStack
data Step = General | Descend | Unwind

data CG = CG
  { cgMachines :: IM.IntMap (Term, Natural, Entry, Natural)
    -- ^ per entry instance: loop term, B, entry layout, entry fuel per call
  , cgPlain :: IM.IntMap Term
  , cgMeasure :: IM.IntMap Term
  , cgWarn :: [String]
  , cgNext :: Int
  }

type C = State CG

tupleE :: [E] -> E
tupleE [] = Z
tupleE [a] = a
tupleE (a : as) = a :& tupleE as

-- | Bind names to the components of a tuple built by 'tupleE'.
untuple :: [Name] -> E -> E -> E
untuple names t body = foldr bind body (zip [0 :: Int ..] names)
  where
    n = length names
    bind (k, x) b = Let x (proj k) b
    proj k | k == n - 1 = iterate Sn t !! k
           | otherwise = Fs (iterate Sn t !! k)

-- | A numeral constant. Large ones are computed, so that terms stay small.
natLit :: Natural -> E
natLit n | n <= 32 = natE n
         | otherwise = ap2 addT (ap2 mulT (natLit (n `div` 16)) (natE 16)) (natE (n `mod` 16))

atomE :: Atom -> E
atomE (AVar x) = V x
atomE (ANat n) = natLit n

powT :: Natural -> Term
powT b = lam $ \e ->
  pure (Loop e oneE ("s", oneE :& ap2 mulT (V "s") (natE b)))

codegen :: IM.IntMap Group -> Program -> (T.Body, [String], [(Name,Term)])
codegen groupOf prog =
  let (ins, ini, iss, ii) = progInputs prog
      env = [ (ins, Fst >>> Fst), (ini, Fst >>> Snd), (iss, Snd >>> Fst), (ii, Snd >>> Snd) ]
      (e, st) = runState (blockE (progMain prog)) (CG IM.empty IM.empty IM.empty [] 0)
      -- A unary, single-entry spine traversal uses the argument plus
      -- one final fuel node. Other layouts require different contracts.
      functions =
        [ (instName inst, simplify (Pair suc Id >>> loop))
        | (i,(loop,b,Arguments,1)) <- IM.toList (cgMachines st)
        , let inst = insts IM.! i
        , [_] <- [instParams inst]
        , KStruct _ True disjoint <- [grKind (groupOf IM.! i)]
        , disjoint || b <= 1 ]
  in (T.Body env e, reverse (cgWarn st), functions)
  where
    insts = progInsts prog

    blockE :: Block -> C E
    blockE (Block ss r) = go ss
      where
        go [] = pure (atomE r)
        go (SLet x rhs : rest) = Let x <$> rhsE rhs <*> go rest
        go (_ : rest) = go rest

    rhsE :: Rhs -> C E
    rhsE rhs = case rhs of
      RAtom a -> pure (atomE a)
      RPair a b -> pure (atomE a :& atomE b)
      RFst a -> pure (Fs (atomE a))
      RSnd a -> pure (Sn (atomE a))
      RPrim p a b -> pure (ap2 (primTerm p) (atomE a) (atomE b))
      RIf c a b -> IfZ (atomE c) <$> blockE b <*> blockE a
      RCall g as _ fb -> case IM.lookup g groupOf of
        Nothing -> do
          t <- plainTerm g
          pure (Ap t (tupleE (map atomE as)))
        Just grp -> do
          (loop, b, entry, perCall) <- machine grp g
          fuel <- fuelE grp g b perCall as fb
          let ms = grMembers grp
              idx = fromMaybe 0 (elemIndex g ms)
              args = tupleE (map atomE as)
              ini = case entry of
                Arguments -> args
                MemberAndArguments -> natE (fromIntegral idx) :& args
                MemberArgumentsAndStack -> natE (fromIntegral idx + 1) :& (args :& Z)
          pure (Ap loop (fuel :& ini))

    -- an instance outside any recursive group, as a closed term over its arguments
    plainTerm :: Int -> C Term
    plainTerm g = do
      memo <- gets cgPlain
      case IM.lookup g memo of
        Just t -> pure t
        Nothing -> do
          let inst = insts IM.! g
          body <- blockE (instBody inst)
          let t = compileE [("%a", Id)] (optE (untuple (instParams inst) (V "%a") body))
          modify (\s -> s { cgPlain = IM.insert g t (cgPlain s) })
          pure t

    measureTerm :: Int -> C Term
    measureTerm g = do
      memo <- gets cgMeasure
      case IM.lookup g memo of
        Just t -> pure t
        Nothing -> do
          let inst = insts IM.! g
          body <- maybe (pure Z) blockE (instMeasure inst)
          let t = compileE [("%a", Id)] (optE (untuple (instParams inst) (V "%a") body))
          modify (\s -> s { cgMeasure = IM.insert g t (cgMeasure s) })
          pure t

    -- Fuel for a call from outside the group. Include the base case:
    -- the loop needs c * N transitions when
    -- the group makes at most N calls.
    fuelE :: Group -> Int -> Natural -> Natural -> [Atom] -> Maybe Atom -> C E
    fuelE grp g b c as fb = do
      let inst = insts IM.! g
          scale k e | k == 1 = e
                    | otherwise = ap2 mulT e (natLit k)
          linearIn a d | c * a == 1 = sucE d
                       | otherwise = ap2 addT (scale (c * a) d) (natLit c)
          expo d = do
            modify (\s -> s { cgWarn = (show (instPos inst) ++ ": warning: the fuel for "
              ++ instName inst ++ " is exponential (" ++ show b ++ " recursive calls that are \
                 \not proven to share out their argument); the cost bound will be very loose")
              : cgWarn s })
            pure (scale c (Ap (powT b) (sucE d)))
      case grKind grp of
        KStruct pos spine disjoint -> do
          let d | spine = atomE (as !! (pos IM.! g))
                | otherwise = maybe Z atomE fb
          if disjoint || b <= 1
            then pure (linearIn (if spine then 1 else 2) d)
            else expo d
        KMeasure lin -> do
          mt <- measureTerm g
          let m = Ap mt (tupleE (map atomE as))
          if b <= 1 then pure (linearIn 1 m)
          else if lin then pure (linearIn (2 * b) m)
          else expo m

    machine :: Group -> Int -> C (Term, Natural, Entry, Natural)
    machine grp g = do
      memo <- gets cgMachines
      case IM.lookup g memo of
        Just r -> pure r
        Nothing -> do
          r <- build grp
          modify (\s -> s { cgMachines = IM.insert g r (cgMachines s) })
          pure r

    build :: Group -> C (Term, Natural, Entry, Natural)
    build grp = do
      let ms = grMembers grp
          gset = IS.fromList ms
          tails = evalState (mapM (\m -> toTail gset (instBody (insts IM.! m))) ms) 0
          ks = concatMap konts tails
          stackless = null ks
          b = maximum (map countCalls tails)
          joins = maximum (map countJoins tails)
          perCall = if stackless then 1 else 2 + joins
          index m = fromIntegral (fromMaybe 0 (elemIndex m ms)) :: Natural
          single = length ms == 1

          freshStk = state (\s -> ("%stk" ++ show (cgNext s), s { cgNext = cgNext s + 1 }))

          tailE :: Step -> E -> Tail -> C E
          tailE phase stk t = case t of
            TRet a -> pure $ case phase of
              Descend -> Z :& (stk :& atomE a)
              Unwind -> atomE a
              General | stackless -> Z :& atomE a
                      | otherwise -> oneE :& (Z :& (atomE a :& stk))
            TLet x rhs k -> Let x <$> rhsE rhs <*> tailE phase stk k
            TIf c a e -> IfZ (atomE c) <$> tailE phase stk e <*> tailE phase stk a
            TCall _ as k | Descend <- phase ->
              let frames = maybe stk (\ret -> saved ret :& stk) k
              in pure (oneE :& (tupleE (map atomE as) :& frames))
            TCall m as Nothing
              | stackless -> pure (oneE :& (if single then args else natE (index m) :& args))
              | otherwise -> pure (oneE :& (natE (index m + 1) :& (args :& stk)))
              where args = tupleE (map atomE as)
            TCall m as (Just k) ->
              pure (oneE :& (natE (index m + 1) :& (tupleE (map atomE as) :& (frame k :& stk))))
            TPush k body -> do
              s <- freshStk
              Let s (frame k :& stk) <$> tailE phase (V s) body
          saved k = tupleE (map V (kSaved k))
          frame k = natE (fromIntegral (kId k)) :& saved k

          -- choose among alternatives by a numeral tag
          dispatch :: E -> [C E] -> C E
          dispatch _ [] = pure Z
          dispatch _ [x] = x
          dispatch tag (x : xs) = IfZ tag <$> x <*> dispatch (Sn tag) xs

          member stk payload (m, tl) = do
            body <- tailE General stk tl
            pure (untuple (instParams (insts IM.! m)) payload body)

          trans :: E -> C E
          trans st
            | stackless =
                if single then member Z st (head ms, head tails)
                else dispatch (Fs st) (map (member Z (Sn st)) (zip ms tails))
            | otherwise = do
                let mode = Fs st
                    payload = Fs (Sn st)
                    stk = Sn (Sn st)
                calls <- dispatch (Sn mode) (map (member stk payload) (zip ms tails))
                pops <- dispatch (Fs (Fs stk))
                  [ do body <- tailE General (Sn stk) (kBody k)
                       pure (Let (kVar k) payload (untuple (kSaved k) (Sn (Fs stk)) body))
                  | k <- ks ]
                pure (IfZ mode (IfZ stk (Z :& payload) pops) calls)

          st = V "%st"
          compileStep = compileE [("%st", Id)] . optE

      case (ms, tails, ks) of
        -- No join can push another kind of frame, and B = 1 rules out
        -- re-entering this group from the continuation. Tail calls in
        -- other branches simply carry the frames through unchanged.
        ([m], [tl], [k]) | b == 1, joins == 0 -> do
          body <- tailE Descend (Sn st) tl
          combine <- tailE Unwind Z (kBody k)
          let down = compileStep (untuple (instParams (insts IM.! m)) (Fs st) body)
              ret = Let (kVar k) (Sn st) (untuple (kSaved k) (Fs (Fs st)) combine)
              up = compileStep (Sn (Fs st) :& ret)
              -- Repeat stops with (frames, result). The frames themselves
              -- supply exactly one Iter step per pending return.
              loop = Pair Fst (Pair Snd Zero) >>> Repeat down
                  >>> Pair Fst Id >>> Iter up >>> Snd
          pure (loop, b, Arguments, 1)
        _ -> do
          step <- trans st
          let entry | not stackless = MemberArgumentsAndStack
                    | single = Arguments
                    | otherwise = MemberAndArguments
          pure (Repeat (compileStep step), b, entry, perCall)

-- Match the entire sized step and both continuations. The machine starts
-- numbering at zero for a singleton group. Its first frame saves n and
-- its second saves the first result. Neither can carry any other roots.
candidate :: IM.IntMap Group -> Program -> Maybe P.Plan
candidate groups prog = do
  let (_,_,s,i) = progInputs prog
  -- The fast path admits only numeral inputs. Converting such an input
  -- to its spine length leaves the value unchanged.
  let Block stmts out = progMain prog
      (arg,bodyStmts) = case stmts of
        SLet v (RPrim PAdd (ANat 0) a):rest | a == AVar i -> (AVar v,rest)
        _ -> (AVar i,stmts)
  [SLet y (RCall g [input] _ Nothing),SLet z (RPair state result)] <- pure bodyStmts
  guard (input == arg && state == AVar s && result == AVar y && out == AVar z)
  Group [_] (KMeasure linear) <- IM.lookup g groups
  inst <- IM.lookup g (progInsts prog)
  let body = evalState (toTail (IS.singleton g) (instBody inst)) 0
  [n] <- pure (instParams inst)
  let x = AVar n
      small v = do
        guard (v <= 65535)
        pure (fromIntegral v)
  guard (instMeasure inst == Just (Block [] x))
  TLet c (RPrim PLt arg (ANat t)) (TIf cond (TRet base) calls) <- pure body
  guard (arg == x && cond == AVar c && t >= 2)
  k <- small t
  initial <- case base of
    ANat v -> Just <$> small v
    _ | base == x -> Just Nothing
    _ -> Nothing
  let call child v (TCall h [a] (Just r)) = do
        guard (g == h && a == AVar v)
        pure (child,r)
      call _ _ _ = Nothing
      edge (TLet v (RPrim PMonus a (ANat d)) next) = do
        guard (a == x && d > 0 && d <= t)
        call (P.Minus (fromIntegral d)) v next
      edge (TLet qr (RPrim PDivmod a (ANat d)) (TLet q (RFst pair) next)) = do
        guard (a == x && pair == AVar qr && d >= 2 && d <= t)
        case next of
          TLet v (RPrim PMonus u w) rest | u == x && w == AVar q ->
            call (P.Complement (fromIntegral d)) v rest
          _ -> call (P.Quotient (fromIntegral d)) q next
      edge _ = Nothing
  (e1,r1) <- edge calls
  (e2,r2) <- edge (kBody r1)
  guard (kSaved r1 == [n] && kSaved r2 == [kVar r1] && map kId [r1,r2] == [0,1])
  let finish v (TLet u (RPrim PAdd l r) (TRet ret)) =
        l == AVar v && r == AVar (kVar r1) && ret == AVar u
      finish _ _ = False
  extra <- case kBody r2 of
    TLet v (RPrim PAdd (ANat j) a) rest | a == AVar (kVar r2) && finish v rest -> small j
    rest | finish (kVar r2) rest -> Just 0
    _ -> Nothing
  pure (P.Plan k initial extra e1 e2 linear)

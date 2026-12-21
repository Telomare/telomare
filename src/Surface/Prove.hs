-- | Discharging obligations (spec item 12).
--
-- Every obligation has one shape: given some facts, show that a value is
-- nonzero. The prover runs each function body symbolically. A state of the
-- run is a "world": what is known about each unknown tree, plus linear
-- constraints on numerals, spine lengths and logical node counts.
-- The floor rules map onto it:
--
--   1. Compute     known values are evaluated; a recursive function is
--                  unfolded when the constructors it matches on are known
--   2. Split       a test on an unknown forks the world
--   3. Assume      each fork records what it learned
--   4. Summarize   other recursive calls stay folded; their contracts are
--                  assumed by the statements that follow the call
--   5. Arithmetic  exact linear feasibility over the naturals
--   6. Induction   on demand, for a predicate of a recursive call's result
module Surface.Prove (Failure (..), prove, provesBody, totalLength, proveInvariant) where

import Control.Monad
import Data.Containers.ListUtils (nubOrd)
import Data.Graph (SCC, flattenSCC)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (elemIndex, find)
import Data.Maybe (listToMaybe, mapMaybe)
import qualified Data.List.NonEmpty as NE
import qualified Data.Map as M
import qualified Data.Set as S
import Numeric.Natural (Natural)

import Core.Library (Prim (..))
import Surface.IR
import Surface.Linear
import qualified Surface.Transition as T
import qualified Surface.Shape as Shape
import Surface.Syntax (Pos (..))

data Failure = Failure { failPos :: Pos, failWhat :: String }
  deriving (Eq, Ord)

instance Show Failure where
  show (Failure p w) = show p ++ ": cannot prove: " ++ w

-- Worlds ---------------------------------------------------------------------

-- | Symbolic values. An unknown @SAt a@ also names the arithmetic variable
-- for the length of its right spine.
data SV = SP SV SV | SNum Lin | SAt Int
  deriving (Eq, Ord, Show)

data Stuck = Stuck { stInst :: Int, stArgs :: [SV], stRes :: Int }

data W = W
  { wBind :: IM.IntMap SV
  , wNodes :: IM.IntMap Int          -- ^ spine variable to node count variable
  , wCons :: [Lin]
  , wStuck :: [Stuck]
  , wPrims :: [(Prim, SV, SV, SV)] -- exact applications with abstract results
  , wProducts :: [((Lin, Lin), Int)]
  , wMeasures :: [Lin]            -- ^ measures of the recursive calls so far
  , wCallerM :: Maybe Lin
  }

data G = G
  { gNext :: !Int
  , gFails :: S.Set Failure
  , gBudget :: !Int
  , gUnfolds :: !Int
  , gNonLinear :: Bool
  , gDropped :: IS.IntSet             -- ^ hypotheses a recursive call broke
  , gLemmas :: M.Map Lemma (Either (NE.NonEmpty Failure) ())
  }

data Shape = Zero | Nonzero
  deriving (Eq, Ord, Show)

-- | A fact about the arguments of a call.
data Fact
  = FNat Int                -- ^ this argument is a numeral
  | FShape Int Shape        -- ^ empty or nonempty argument
  | FLinear Lin             -- ^ nonnegative expression over argument lengths
  | FCall Int [Int] Shape   -- ^ result of a folded call on these argument positions
  deriving (Eq, Ord, Show)

-- | "If the facts hold of the arguments, every obligation in the body
-- holds, and the predicate holds of the result" (Nothing marks the result
-- among the predicate's arguments).
data Post = Predicate Int [Maybe Int] | Expression Block [(Name, Maybe Int)]
  deriving (Eq, Ord, Show)

data Lemma = Lemma { lmInst :: Int, lmPre :: [Fact], lmPost :: Maybe Post }
  deriving (Eq, Ord, Show)

-- An exact affine length or a bound relative to one argument.
-- Each member of a recursive group uses its own parameter positions.
data SpineClaim = Exact Lin | At Int Relation
data Relation = Upper Integer | Lower Integer | NotBothEmpty | EmptyIfZero

data Cx = Cx
  { cxInsts :: IM.IntMap Inst
  , cxLoops :: IM.IntMap T.Loop        -- ^ recursive groups and their fixed environments
  , cxScrut :: IM.IntMap [Int]        -- ^ parameters each instance matches on
  , cxZero :: Shape.Claims             -- ^ arguments forced to zero by a zero result
  , cxSpine :: IM.IntMap [SpineClaim]
  , cxBad :: IM.IntMap [Lin]           -- ^ caller-dependent instances and candidate invariants
  , cxSite :: Bool                    -- ^ running code that is being verified
  , cxLemma :: Maybe Lemma            -- ^ the induction in progress
  , cxIntervals :: Bool               -- ^ literal alternatives in the first step proof
  , cxUnfolded :: IM.IntMap Int       -- ^ known constructors on the current unfolding path
  }

newtype PM a = PM { unPM :: W -> G -> ([(a, W)], G) }

instance Functor PM where
  fmap = liftM

instance Applicative PM where
  pure a = PM (\w g -> ([(a, w)], g))
  (<*>) = ap

instance Monad PM where
  PM m >>= f = PM $ \w g ->
    let (rs, g1) = m w g
        step (acc, gg) (a, w') = let (rs', g') = unPM (f a) w' gg in (rs' : acc, g')
        (parts, g2) = foldl' step ([], g1) rs
    in (concat (reverse parts), g2)

-- | Run a computation for its outcomes, without splitting this world.
sandbox :: PM a -> PM [a]
sandbox (PM m) = PM (\w g -> let (rs, g') = m w g in ([(map fst rs, w)], g'))

dead :: PM a
dead = PM (\_ g -> ([], g))

fork :: [PM a] -> PM a
fork ms = PM $ \w g ->
  let step (acc, gg) m = let (rs, g') = unPM m w gg in (rs : acc, g')
      (parts, g1) = foldl' step ([], g) ms
  in (concat (reverse parts), g1)

getW :: PM W
getW = PM (\w g -> ([(w, w)], g))

modW :: (W -> W) -> PM ()
modW f = PM (\w g -> ([((), f w)], g))

getG :: PM G
getG = PM (\w g -> ([(g, w)], g))

modG :: (G -> G) -> PM ()
modG f = PM (\w g -> ([((), w)], f g))

freshAtom :: PM Int
freshAtom = PM (\w g -> ([(gNext g, w)], g { gNext = gNext g + 1 }))

failure :: Oblig -> String -> PM ()
failure ob extra = modG (\g -> g { gFails = S.insert (Failure (obPos ob) (obWhat ob ++ extra)) (gFails g) })

zeroS :: SV
zeroS = SNum (lconst 0)

mkPair :: SV -> SV -> SV
mkPair (SNum z) (SNum e) | isConst z == Just 0 = SNum (ladd e (lconst 1))
mkPair a b = SP a b

resolve :: SV -> PM SV
resolve v = do
  w <- getW
  pure (res (wBind w) v)
  where
    res bs x = case x of
      SAt a -> case IM.lookup a bs of
        Just y -> res bs y
        Nothing -> x
      SP a b -> mkPair (res bs a) (res bs b)
      SNum _ -> x

-- | Length of the right spine, as a linear expression.
lenOf :: SV -> PM Lin
lenOf v = do
  v' <- resolve v
  pure (len v')
  where
    len x = case x of
      SNum l -> l
      SP _ b -> ladd (lconst 1) (len b)
      SAt a -> lvar a

-- Logical size counts each occurrence, including a shared child twice.
-- Only trees whose size is observed need a second variable. An unknown
-- has at least its spine length in nodes. Binding it refines this bound
-- to the equation for its constructor, before any suspended call wakes.
nodesOf :: SV -> PM Lin
nodesOf v = resolve v >>= count
  where
    count (SNum l) = pure l
    count (SP x y) = ladd (lconst 1) <$> (ladd <$> count x <*> count y)
    count (SAt a) = do
      w <- getW
      case IM.lookup a (wNodes w) of
        Just n -> pure (lvar n)
        Nothing -> do
          n <- freshAtom
          assertGE (lsub (lvar n) (lvar a))
          modW (\u -> u { wNodes = IM.insert a n (wNodes u) })
          pure (lvar n)

-- The host supplies the exact node count of each boundary tree (§8.4).
-- When the proof ignores that number, leave the two inputs independent
-- so that matching the tree never builds unused size equations.
boundaryTree :: Bool -> PM (Lin,SV)
boundaryTree observed = do
  tree <- SAt <$> freshAtom
  size <- if observed then nodesOf tree else lvar <$> freshAtom
  pure (size,tree)

-- Test additional inequalities over the variables of a query. A zero
-- spine forces a zero node count. Check this under the proposed branch,
-- since several trees can be forced empty by the same comparison.
refute :: W -> Lin -> [Lin] -> Bool
refute w = check
  where
    check l =
      let vars = lvars l
          prior = cone (wCons w) vars ++
            [nonzero v | v <- IS.toList vars, IM.lookup v products == Just True]
          observed = [(a,n) | (a,n) <- IM.toList (wNodes w), IS.member a vars || IS.member n vars]
      in \extra ->
        let rows = extra ++ prior
            zeros = [lscale (-1) (lvar n) | (a,n) <- observed, unsat (nonzero a : rows)]
        in unsat rows || (not (null zeros) && unsat (zeros ++ rows))
    nonzero a = lsub (lvar a) (lconst 1)
    -- A guard may constrain a factor after multiplication. Follow only
    -- variables in the expression itself. Each factor predates its
    -- product, whereas the linear constraints can cycle.
    products = IM.fromList [(v, positive a && positive b) | ((a,b),v) <- wProducts w]
    positive a = check a [lscale (-1) a]

entails :: Lin -> PM Bool
entails l = case isConst l of
  Just c -> pure (c >= 0)
  Nothing -> do
    w <- getW
    let goal = lsub (lconst (-1)) l
    pure (refute w l [goal])

-- | Add @l >= 0@; the world dies if that is impossible.
assertGE :: Lin -> PM ()
assertGE l = case isConst l of
  Just c -> unless (c >= 0) dead
  Nothing -> do
    w <- getW
    if refute w l [l] then dead
      else modW (\w' -> w' { wCons = l : wCons w' })

assertEQ :: Lin -> Lin -> PM ()
assertEQ a b = case isConst diff of
  Just n -> unless (n == 0) dead
  Nothing -> do
    w <- getW
    let rev = lscale (-1) diff
    if refute w diff [diff,rev] then dead
      else modW (\u -> u { wCons = rev : diff : wCons u })
  where diff = lsub a b

-- | Decide @l >= 0@, forking if the world does not settle it.
decide :: Lin -> PM Bool
decide l = case isConst l of
  Just n -> pure (n >= 0)
  Nothing -> do
    w <- getW
    let neg = lsub (lconst (-1)) l
        reject = refute w l
        record t = modW (\u -> u { wCons = t : wCons u })
    case (reject [neg], reject [l]) of
      (True,True) -> dead
      (True,_) -> pure True
      (_,True) -> pure False
      _ -> fork [record l >> pure True, record neg >> pure False]

bindAtom :: Cx -> Int -> SV -> PM ()
bindAtom cx a v = do
  size <- IM.lookup a . wNodes <$> getW
  modW (\w -> w { wBind = IM.insert a v (wBind w), wNodes = IM.delete a (wNodes w) })
  l <- lenOf v
  unless (l == lvar a) $ assertEQ (lvar a) l
  forM_ size $ \n -> nodesOf v >>= assertEQ (lvar n)
  wake cx

-- | Is the value nonzero? Forks when unknown.
testNZ :: Cx -> SV -> PM Bool
testNZ cx v = do
  v' <- resolve v
  case v' of
    SP _ _ -> pure True
    SNum l -> decide (lsub l (lconst 1))
    SAt _ -> fork
      [ assumeNZ cx v' >> pure True
      , assumeZero cx v' >> pure False ]

-- An argument forced to zero can itself be a folded result. Follow
-- its checked implications before unification wakes the enclosing call.
assumeZero :: Cx -> SV -> PM ()
assumeZero cx v = do
  v' <- resolve v
  case v' of
    SAt a -> do
      w <- getW
      forM_ (wStuck w) $ \s -> when (stRes s == a) $ do
        let positions = IM.findWithDefault IS.empty (stInst s) (cxZero cx)
        forM_ (zip [0..] (stArgs s)) $ \(i,arg) ->
          when (IS.member i positions) (assumeZero cx arg)
    _ -> pure ()
  unify cx v' zeroS

-- | Learn that a value is nonzero.
assumeNZ :: Cx -> SV -> PM ()
assumeNZ cx v = do
  v' <- resolve v
  case v' of
    SP _ _ -> pure ()
    SNum l -> assertGE (lsub l (lconst 1))
    SAt a -> do
      w <- getW
      -- a result of the Nat predicate says its argument is a numeral
      let nats = [ s | s <- wStuck w, stRes s == a, instIsNat (cxInsts cx IM.! stInst s) ]
      case nats of
        s : _ -> do
          modW (\w' -> w' { wStuck = [ t | t <- wStuck w', stRes t /= a ] })
          bindAtom cx a (SNum (lconst 1))
          arg <- resolve (head (stArgs s))
          makeNat cx arg
        [] -> do
          x <- freshAtom
          y <- freshAtom
          bindAtom cx a (SP (SAt x) (SAt y))

-- | Learn that a value is a numeral.
makeNat :: Cx -> SV -> PM ()
makeNat cx v = do
  v' <- resolve v
  case v' of
    SNum _ -> pure ()
    SAt b -> bindAtom cx b (SNum (lvar b))
    SP a b -> do
      unify cx a zeroS
      makeNat cx b

unify :: Cx -> SV -> SV -> PM ()
unify cx x y = do
  x' <- resolve x
  y' <- resolve y
  case (x', y') of
    (SAt a, SAt b) | a == b -> pure ()
    (SAt a, _) -> bindAtom cx a y'
    (_, SAt b) -> bindAtom cx b x'
    (SNum a, SNum b) -> assertEQ a b
    (SP a b, SP c d) -> unify cx a c >> unify cx b d
    (SNum l, SP a b) -> numPair l a b
    (SP a b, SNum l) -> numPair l a b
  where
    numPair l a b = do
      assertGE (lsub l (lconst 1))
      unify cx a zeroS
      unify cx b (SNum (lsub l (lconst 1)))

-- Symbolic execution ---------------------------------------------------------

type Env = M.Map Name SV

atomV :: Env -> Atom -> SV
atomV env a = case a of
  ANat n -> SNum (lconst (toInteger n))
  AVar x -> M.findWithDefault zeroS x env

proj :: Cx -> Bool -> SV -> PM SV
proj cx second v = do
  v' <- resolve v
  case v' of
    SP a b -> pure (if second then b else a)
    SNum l
      | not second -> pure zeroS
      | otherwise -> do
          nz <- decide (lsub l (lconst 1))
          pure (if nz then SNum (lsub l (lconst 1)) else zeroS)
    SAt _ -> do
      nz <- testNZ cx v'
      if nz then proj cx second v' else pure zeroS

isNumeral :: SV -> Bool
isNumeral (SNum _) = True
isNumeral _ = False

-- Results with fresh unknowns must keep their identity on repeated tests.
-- Re-resolve the operands because intervening matches can refine a tree.
-- Only pure primitives use this cache. Call-site obligations still run.
cachedPrim :: Prim -> SV -> SV -> PM (Maybe SV)
cachedPrim p x y = getW >>= findResult . wPrims
  where
    findResult [] = pure Nothing
    findResult ((q,a,b,r):rest)
      | p /= q = findResult rest
      | otherwise = do
          a' <- resolve a
          b' <- resolve b
          if a' == x && b' == y then pure (Just r) else findResult rest

-- | The library arithmetic and its contracts (rule 5).
prim :: Cx -> Prim -> SV -> SV -> PM SV
prim cx p x0 y0 = do
  x <- resolve x0
  y <- resolve y0
  la <- lenOf x
  lb <- lenOf y
  let flag b = SNum (lconst (if b then 1 else 0))
      abstract compute = do
        cached <- cachedPrim p x y
        case cached of
          Just r -> resolve r
          Nothing -> do
            result <- compute
            modW (\w -> w { wPrims = (p,x,y,result) : wPrims w })
            pure result
      -- A match may turn an abstract application into an exact one.
      -- Preserve facts learned about the earlier result in this world.
      exact result = do
        cached <- cachedPrim p x y
        case cached of
          Nothing -> pure result
          Just r -> unify cx r result >> resolve result
      -- Materialize only short constant prefixes. Larger counts use
      -- exact length constraints without narrowing an Integer to Int.
      shortPrefix = case isConst lb of
        Just k | k >= 0 && k <= 4096 -> Just k
        _ -> Nothing
      freshLen l = do
        r <- freshAtom
        assertEQ (lvar r) l
        pure (SAt r)
  case p of
    PAdd
      | isNumeral x -> exact (SNum (ladd la lb))
      | Just k <- shortPrefix -> exact (foldr (const (mkPair zeroS)) x [1 .. k])
      | Just k <- isConst lb, k > 0 ->
          abstract (mkPair zeroS <$> freshLen (ladd la (lconst (k-1))))
      | otherwise -> abstract (freshLen (ladd la lb))
    PMonus
      | isNumeral x -> do
          ge <- decide (lsub la lb)
          exact (if ge then SNum (lsub la lb) else zeroS)
      | Just k <- shortPrefix -> foldM (\v _ -> proj cx True v) x [1 .. k] >>= exact
      | otherwise -> abstract $ do
          ge <- decide (lsub la lb)
          if ge then freshLen (lsub la lb) else pure zeroS
    PMul -> case (isConst la, isConst lb) of
      (Just k, _) -> exact (SNum (lscale k lb))
      (_, Just k) -> exact (SNum (lscale k la))
      _ -> abstract $ do
        w <- getW
        case lookup (la, lb) (wProducts w) of
          Just v -> pure (SNum (lvar v))
          Nothing -> do
            v <- freshAtom
            modW (\w' -> w' { wProducts = ((la, lb), v) : ((lb, la), v) : wProducts w' })
            pure (SNum (lvar v))
    PLt -> flag <$> decide (lsub (lsub lb la) (lconst 1))
    PEq -> do
      products <- wProducts <$> getW
      if not (null products) && polynomialZero products (lsub la lb)
        then pure (flag True)
        else do
          ge <- decide (lsub la lb)
          if not ge then pure (flag False) else do
            le <- decide (lsub lb la)
            pure (flag le)
    PDivmod | isNumeral x, Just a <- isConst la, Just b <- isConst lb, b > 0 ->
      let (q,r) = a `divMod` b in exact (mkPair (SNum (lconst q)) (SNum (lconst r)))
    PDivmod -> abstract $ do
      pos <- decide (lsub lb (lconst 1))
      if not pos then pure (mkPair zeroS x) else do
        q <- freshAtom
        r <- freshAtom
        let lq = lvar q
            lr = lvar r
        assertGE (lsub (lsub lb lr) (lconst 1))          -- r < b
        assertGE (lsub la lq)                            -- q <= a
        assertGE (lsub la lr)                            -- r <= a
        case isConst lb of
          Just k -> assertEQ la (ladd (lscale k lq) lr)  -- a = k q + r
          Nothing -> pure ()
        pure (mkPair (SNum lq) (if isNumeral x then SNum lr else SAt r))

-- At a loop header the induction premise supplies safety. The usual
-- independently proved summaries still constrain the returned value.
data Mode = Direct | Verify | Inline | Visit T.Loop IS.IntSet Lemma

spend :: PM ()
spend = do
  g <- getG
  if gBudget g <= 0 then dead else modG (\g' -> g' { gBudget = gBudget g' - 1 })

-- | Is the value known to be nonzero in this world?
holds :: SV -> PM Bool
holds v = do
  v' <- resolve v
  case v' of
    SP _ _ -> pure True
    SNum l -> entails (lsub l (lconst 1))
    SAt a -> entails (lsub (lvar a) (lconst 1))

execBlock :: Cx -> Mode -> Int -> Env -> Block -> PM SV
execBlock cx0 mode self env0 (Block ss r) = go env0 ss
  where
    checking = case mode of
      Inline -> False
      _ -> True
    direct = case mode of
      Direct -> True
      _ -> False
    cx = cx0 { cxSite = checking }
    approximate = cxIntervals cx && self == -1 && checking
    -- Both literal arms are statement-free. Each use gets a fresh
    -- variable so unrelated conditionals cannot imply equal results.
    interval a b = do
      l <- lvar <$> freshAtom
      assertGE (lsub l (lconst (toInteger (min a b))))
      assertGE (lsub (lconst (toInteger (max a b))) l)
      pure (SNum l)
    go env [] = resolve (atomV env r)
    go env (s : rest) = do
      spend
      case s of
        -- Avoid splitting an immediately consumed comparison before its
        -- conditional. Preserve possible flag values for any later uses.
        SLet x (RPrim p _ _) | approximate, p `elem` [PLt,PEq]
          , SLet _ (RIf (AVar y) (Block [] ANat{}) (Block [] ANat{})) : _ <- rest
          , x == y -> do
            v <- interval (0 :: Integer) 1
            go (M.insert x v env) rest
        SLet x rhs -> do
          v <- evalRhs env rhs
          go (M.insert x v env) rest
        SUniversal x -> do
          v <- SAt <$> freshAtom
          go (M.insert x v env) rest
        SAssume b -> do
          v <- execBlock cx mode self env b
          assumeNZ cx v
          go env rest
        SOblig ob b
          | not checking -> go env rest       -- checked where the instance is verified
          | otherwise -> do
              -- Prove it in every case the condition's own code splits
              -- into. Those splits are dropped afterwards, unless there
              -- was just one case, whose facts are kept.
              outcomes <- sandbox (do v <- execBlock cx mode self env b
                                      ok <- holds v
                                      ok' <- if ok || direct then pure ok else induction cx v
                                      when ok' (assumeNZ cx v)
                                      w <- getW
                                      pure (ok', w))
              case outcomes of
                [(True, w)] -> modW (const w)
                _ | all fst outcomes -> pure ()
                  | direct -> failure ob "" >> dead
                  | otherwise -> do
                      -- Comparison may have split away the folded result.
                      -- Retry from the unsplit world with the original goal.
                      proved <- expressionInduction cx env b
                      unless proved (failure ob "")
                      v <- execBlock cx Inline self env b
                      assumeNZ cx v
              go env rest
        SFail ob -> do
          when checking $ failure ob " (this case is not shown to be unreachable)"
          dead
        SDecr p caller callee m' m
          | checking && caller == self
            , Just loop <- IM.lookup caller (cxLoops cx)
            , IS.member callee (T.members loop) -> do
              lm' <- lenOf (atomV env m')
              lm <- lenOf (atomV env m)
              ok <- entails (lsub (lsub lm lm') (lconst 1))
              unless ok $ failure (Oblig p "the measure must decrease in this recursive call") ""
              modW (\w -> w { wMeasures = lm' : wMeasures w, wCallerM = Just lm })
              go env rest
          | otherwise -> go env rest
    evalRhs env rhs = case rhs of
      RAtom a -> pure (atomV env a)
      RPair a b -> mkPair <$> resolve (atomV env a) <*> resolve (atomV env b)
      RFst a -> proj cx False (atomV env a)
      RSnd a -> proj cx True (atomV env a)
      RPrim p a b -> prim cx p (atomV env a) (atomV env b)
      RIf _ (Block [] (ANat a)) (Block [] (ANat b)) | approximate -> interval a b
      RIf c a b -> do
        nz <- testNZ cx (atomV env c)
        execBlock cx mode self env (if nz then a else b)
      RCall i as _ _ -> case mode of
        Visit loop headers lm
          | IS.member i headers -> do
              args <- mapM (resolve . atomV env) as
              when (i == lmInst lm) (preserve cx lm args)
              summarize cx { cxSite = False, cxLemma = Nothing } i args
          | IS.member i (T.members loop) ->
              let f = cxInsts cx IM.! i
                  bindings = M.fromList (zip (instParams f) (map (atomV env) as))
              in execBlock cx mode i bindings (instBody f)
        _ -> call cx i (map (atomV env) as)

-- | Arithmetic guards can hide which parameters a function tests.
-- A fully concrete argument list also permits bounded evaluation.
-- A known pair can package two entirely unknown numerals. Rebuilding
-- that pair after arithmetic does not give another constructor to
-- inspect. Summarize such calls instead of unfolding the same shape
-- again until the global evaluation budget is exhausted.
knownSize :: [SV] -> Int
knownSize = sum . map count
  where
    count (SP x y) = 1 + count x + count y
    count (SNum n) | Just _ <- isConst n = 1
    count _ = 0

shouldUnfold :: Cx -> Int -> [SV] -> PM Bool
shouldUnfold cx i args = do
  g <- getG
  let scrut = IM.findWithDefault [] i (cxScrut cx)
      known v = case v of
        SP _ _ -> True
        SNum l -> isConst l /= Nothing
        SAt _ -> False
      ground (SP a b) = ground a && ground b
      ground v = known v
      knownTests = not (null scrut) && all (\k -> known (args !! k)) scrut
      smaller = maybe True (knownSize args <) (IM.lookup i (cxUnfolded cx))
  pure (gUnfolds g > 0 && ((knownTests && smaller) || all ground args))

-- Equality of spine lengths proves tree equality only for numerals.
-- Keep the two components of a known pair independent, so a nested
-- product can use the same arithmetic identities as a scalar.
sameValue :: W -> SV -> SV -> Bool
sameValue _ a b | a == b = True
sameValue w (SNum a) (SNum b) =
  not (null (wProducts w)) && polynomialZero (wProducts w) (lsub a b)
sameValue w (SP a b) (SP c d) = sameValue w a c && sameValue w b d
sameValue _ _ _ = False

call :: Cx -> Int -> [SV] -> PM SV
call cx i args0 = do
  args <- mapM resolve args0
  world <- getW
  let inst = cxInsts cx IM.! i
  case args of
    [SNum _] | instIsNat inst -> pure (SNum (lconst 1))
    -- structural equality is reflexive (2.4)
    [a, b] | instIsSame inst, sameValue world a b -> pure (SNum (lconst 1))
    _ -> do
      unf <- shouldUnfold cx i args
      if unf then unfold cx i args else summarize cx i args

-- Share the result and its proved shape even when the safety premise
-- has already been discharged at a loop edge.
summarize :: Cx -> Int -> [SV] -> PM SV
summarize cx i args = do
  w <- getW
  case [ stRes s | s <- wStuck w, stInst s == i, stArgs s == args ] of
    r : _ -> do
      -- The value may have been computed while replaying a predicate
      -- with checks disabled. Sharing it does not discharge this call.
      when (cxSite cx && i `IM.member` cxBad cx) (folded cx i args r)
      pure (SAt r)
    [] -> do
      r <- freshAtom
      modW (\w' -> w' { wStuck = Stuck i args r : wStuck w' })
      folded cx i args r
      forM_ (IM.findWithDefault [] i (cxSpine cx)) $ \claim -> case claim of
        Exact l -> instantiate args l >>= assertEQ (lvar r)
        At k rel -> do
          a <- lenOf (args !! k)
          relation rel a (lvar r) >>= assertGE
      pure (SAt r)

-- | A call that stays folded (rule 4). Inside an induction, a recursive
-- call must re-establish the hypothesis and may then use the conclusion.
-- Elsewhere, a callee whose obligations depend on its caller (9.5) is
-- checked against the facts at this call.
folded :: Cx -> Int -> [SV] -> Int -> PM ()
folded cx i args r = case cxLemma cx of
  Just lm | lmInst lm == i -> do
    preserve cx lm args
    forM_ (lmPost lm) $ \post -> do
      v <- applyPost cx post args (SAt r)
      assumeNZ cx v
  _ | cxSite cx, Just candidates <- IM.lookup i (cxBad cx) -> do
      let scope = case IM.lookup i (cxLoops cx) of
            Just loop -> Local loop args r
            _ -> Independent
          fixed = IM.keysSet (captures scope i i)
      facts <- factsAbout fixed args
      extra <- filterM (factHolds cx args)
        [FLinear l | l <- candidates, not (lvars l `IS.isSubsetOf` fixed)]
      res <- proveUnder cx scope (Lemma i (nubOrd (facts ++ extra)) Nothing)
      case res of
        Right () -> pure ()
        Left fs -> do
          ok <- checkEntry cx i args r
          unless ok $ modG (\g -> g { gFails = S.union (S.fromList (NE.toList fs)) (gFails g) })
    | otherwise -> pure ()

-- The entry may have a stronger guard than subsequent visits. Check it
-- once with actual arguments, including all calls it makes. The ordinary
-- unfolding stack prevents another entry attempt along the same path.
-- Keep the original diagnostic on failure. Never use a partial search.
checkEntry :: Cx -> Int -> [SV] -> Int -> PM Bool
checkEntry cx i args r = PM $ \w g ->
  if IM.member i (cxUnfolded cx) || gUnfolds g <= 0 || gBudget g <= 0
  then ([(False,w)],g)
  else
    let entry = unfold cx { cxLemma = Nothing } i args
        end = snd (unPM entry (callerWorld r w) g { gFails = S.empty })
        ok = gBudget end > 0 && S.null (gFails end)
    in ([(ok,w)],g { gNext = gNext end, gBudget = gBudget end, gUnfolds = gUnfolds end })

-- Facts at the call precede the result. A nested invocation cannot
-- contribute ranks to its caller's sum or replace its parent rank.
callerWorld :: Int -> W -> W
callerWorld r w = w { wStuck = filter ((/= r) . stRes) (wStuck w)
                    , wMeasures = [], wCallerM = Nothing }

preserve :: Cx -> Lemma -> [SV] -> PM ()
preserve cx lm args =
  forM_ (zip [0 ..] (lmPre lm)) $ \(k, fact) -> do
    ok <- factHolds cx args fact
    unless ok $ modG (\g -> g { gDropped = IS.insert k (gDropped g) })

-- A local proof is valid only at this call, in this particular world.
-- Each environment slot identifies one formal in every group member.
data Scope = Independent | Local T.Loop [SV] Int

captures :: Scope -> Int -> Int -> IM.IntMap SV
captures Independent _ _ = IM.empty
captures (Local loop args _) entry member = IM.fromList
  [(slots IM.! member, args !! (slots IM.! entry)) | slots <- T.environment loop]

-- Candidate variables are argument positions, never caller atom IDs.
-- Substitute simultaneously, even when two actuals are the same value.
instantiate :: [SV] -> Lin -> PM Lin
instantiate args = lsubst (lenOf . (args !!))

factHolds :: Cx -> [SV] -> Fact -> PM Bool
factHolds cx args fact = case fact of
  FLinear l -> instantiate args l >>= entails
  FNat k -> isNumeral <$> resolve (args !! k)
  FShape k Zero -> knownZero (args !! k)
  FShape k Nonzero -> holds (args !! k)
  FCall q idxs shape -> do
    v <- call cx { cxSite = False, cxLemma = Nothing } q (map (args !!) idxs)
    case shape of
      Zero -> knownZero v
      Nonzero -> holds v

-- Zero is the only tree with an empty spine, even for a folded result.
knownZero :: SV -> PM Bool
knownZero v = lenOf v >>= entails . lscale (-1)

-- A nonempty argument may have more than one guaranteed cell, even
-- when it is an opaque result. Find the minimum feasible spine length
-- with logarithmically many entailment tests. The query can bring
-- together shape implications that make this path impossible. Check
-- feasibility before searching, or every lower bound could succeed.
minimumSpine :: Lin -> PM Integer
minimumSpine l
  | Just n <- isConst l = pure n
  | otherwise = do
      w <- getW
      let reject = refute w l
          atLeast n = reject [lsub (lconst (n-1)) l]
          grow n | atLeast (2*n) = grow (2*n)
                 | otherwise = search n (2*n)
          search lo hi
            | hi == lo + 1 = lo
            | atLeast mid = search mid hi
            | otherwise = search lo mid
            where mid = (lo + hi) `div` 2
      when (reject []) dead
      pure (grow 1)

-- | Keep shape facts by argument position. A captured list and the
-- initial traversal argument can coincide, then differ on the next call.
factsAbout :: IS.IntSet -> [SV] -> PM [Fact]
factsAbout fixed args = do
  w <- getW
  rargs <- mapM resolve args
  let indexed = [(k,v) | (k,v) <- zip [0 ..] rargs, IS.notMember k fixed]
      nats = [ FNat k | (k, SNum l) <- indexed, isConst l == Nothing ]
  bounds <- boundsAbout indexed
  calls <- fmap concat $ forM (wStuck w) $ \s -> do
    sargs <- mapM resolve (stArgs s)
    case mapM (`elemIndex` rargs) sargs of
      Just idxs | any (`IS.notMember` fixed) idxs -> do
        -- The guard can constrain a result (e.g. map f xs) while the
        -- arguments of the folded call are still unknown.
        let res = SAt (stRes s)
            fact = FCall (stInst s) idxs
        nz <- holds res
        if nz then pure [fact Nonzero] else do
          z <- knownZero res
          pure [fact Zero | z]
      _ -> pure []
  pure (nats ++ bounds ++ nubOrd calls)

boundsAbout :: [(Int,SV)] -> PM [Fact]
boundsAbout indexed = do
  bounds <- forM indexed $ \(k,v) -> do
    l <- lenOf v
    nz <- holds v
    n <- if nz then minimumSpine l else pure 0
    exact <- entails (lsub (lconst n) l)
    -- A recursive update may break only one side of an exact length,
    -- or preserve only the first cell.
    let lower = lsub (lvar k) (lconst n)
    pure ([FShape k Nonzero | nz] ++ [FShape k Zero | exact && n == 0] ++
          [FLinear lower | n > 1] ++ [FLinear (lscale (-1) lower) | exact && n > 0])
  pure (concat bounds)

-- | Rule 6. The obligation's value is a folded predicate call on the
-- result of a folded recursive call: try once to verify the function's
-- body against "facts about the arguments imply the predicate".
induction :: Cx -> SV -> PM Bool
induction cx v = do
  v' <- resolve v
  w <- getW
  case v' of
    SAt q | cxSite cx -> do
      let candidates =
            [ (sp, sf)
            | sp <- wStuck w, stRes sp == q
            , sf <- wStuck w, SAt (stRes sf) `elem` stArgs sp, stInst sf /= stInst sp ]
      case candidates of
        (sp, sf) : _ -> do
          fargs <- mapM resolve (stArgs sf)
          pargs <- mapM resolve (stArgs sp)
          let slot a | a == SAt (stRes sf) = Just Nothing
                     | otherwise = Just <$> lookup a (zip fargs [0 ..])
          case mapM slot pargs of
            Nothing -> pure False
            Just slots -> do
              facts <- factsAbout IS.empty fargs
              res <- tryLemma cx (Lemma (stInst sf) facts (Just (Predicate (stInst sp) slots)))
              pure (either (const False) (const True) res)
        [] -> pure False
    _ -> pure False

-- Rebind the same formula at each recursive edge and at every return.
-- Never evaluate the predicate under its own induction hypothesis.
applyPost :: Cx -> Post -> [SV] -> SV -> PM SV
applyPost cx post args result = case post of
  Predicate p slots -> call clean p (map slot slots)
  Expression b bindings ->
    execBlock clean Inline (-1) (M.fromList [(x,slot k) | (x,k) <- bindings]) b
  where
    clean = cx { cxSite = False, cxLemma = Nothing }
    slot = maybe result (args !!)

-- Rule 6 for primitive expressions. The original verification pass checks
-- nested obligations. Only replay total operations in the fresh lemma:
-- besides core primitives, allow the prelude's total spine-length function.
expressionInduction :: Cx -> Env -> Block -> PM Bool
expressionInduction cx env original
  | Just _ <- cxLemma cx = pure False
  -- Erasing a fresh callback result leaves a free name with no argument
  -- slot. Such an expression cannot be replayed as an induction lemma.
  | not (all (`M.member` env) names) = pure False
  | not (all total (IS.toList (blockCalls b))) = pure False
  | otherwise = do
      w <- getW
      inputs <- mapM (resolve . (env M.!)) names
      let candidate s = do
            let result = SAt (stRes s)
            args <- mapM resolve (stArgs s)
            let slot a | a == result = Just Nothing
                       | otherwise = Just <$> lookup a (zip args [0..])
            case mapM slot inputs of
              Just slots | Nothing `elem` slots -> do
                facts <- factsAbout IS.empty args
                let post = Expression b (zip names slots)
                proof <- tryLemma cx (Lemma (stInst s) facts (Just post))
                pure (either (const False) (const True) proof)
              _ -> pure False
      case [s | s <- wStuck w, SAt (stRes s) `elem` inputs] of
        s:_ -> candidate s
        [] -> pure False
  where
    b = erase original
    names = S.toList (freeVarsBlock b)
    total i = totalLength (cxInsts cx IM.! i)

-- This use of provenance affects proof search, not just diagnostics.
totalLength :: Inst -> Bool
totalLength f = (instName f,posFile (instPos f)) `elem`
  [("length","<prelude>"),("@Prelude.length","<lib/Prelude.surface>")]

-- | Verify an instance's body against a lemma. Hypotheses that recursive
-- calls fail to re-establish are dropped and the proof is retried.
tryLemma :: Cx -> Lemma -> PM (Either (NE.NonEmpty Failure) ())
tryLemma cx = proveUnder cx Independent

-- Independent lemmas start from a fresh world and can be cached. Local
-- proofs retain the caller's world but neither its rank accumulator nor
-- the pending result. Each header starts from that same snapshot. Only
-- the entry gets state hypotheses, checked on every edge back to it.
proveUnder :: Cx -> Scope -> Lemma -> PM (Either (NE.NonEmpty Failure) ())
proveUnder cx scope lm = do
  g <- getG
  let entry = lmInst lm
      inst = cxInsts cx IM.! entry
      cached = case scope of
        Independent -> M.lookup lm (gLemmas g)
        Local{} -> Nothing
      publish r = case scope of
        Independent -> M.insert lm r
        Local{} -> id
      check mode j = do
        let f = cxInsts cx IM.! j
            pre = if j == entry then lmPre lm else []
            fixed = captures scope entry j
        params <- forM (zip [0..] (instParams f)) $ \(k,_) -> case IM.lookup k fixed of
          Just v -> pure v
          Nothing | FShape k Zero `elem` pre -> pure zeroS
                  | FNat k `elem` pre -> SNum . lvar <$> freshAtom
                  | otherwise -> SAt <$> freshAtom
        forM_ pre $ \fact -> case fact of
          FLinear l -> instantiate params l >>= assertGE
          FNat _ -> pure ()
          FShape _ Zero -> pure ()
          FShape k Nonzero -> assumeNZ cx (params !! k)
          FCall q idxs shape -> do
            let clean = cx { cxSite = False, cxLemma = Nothing }
            v <- call clean q (map (params !!) idxs)
            case shape of
              Zero -> assumeZero clean v
              Nonzero -> assumeNZ clean v
        let env = M.fromList (zip (instParams f) params)
            active = case scope of
              Independent -> Just lm
              Local{} -> Nothing
        res <- execBlock cx { cxLemma = active } mode j env (instBody f)
        forM_ (lmPost lm) $ \post -> do
          v <- applyPost cx post params res
          ok <- holds v
          unless ok $ failure (Oblig (instPos inst) ("induction over " ++ instName inst ++ " does not establish the property")) ""
  case cached of
    Just r -> pure r
    Nothing -> do
      modG (\g' -> g' { gLemmas = publish (Right ()) (gLemmas g), gFails = S.empty, gDropped = IS.empty })
      case scope of
        Independent -> void (isolated (check Verify entry))
        Local loop _ r -> do
          let headers = T.headers (cxInsts cx) loop entry
          forM_ (IS.toList headers) $ \j -> void $ sandbox $ do
            modW (callerWorld r)
            check (Visit loop headers lm) j
      g' <- getG
      let fails = NE.nonEmpty (S.toList (gFails g'))
          dropped = gDropped g'
          gaveUp = gBudget g' <= 0
          reject msg = Left (NE.singleton (Failure (instPos inst) (msg ++ instName inst)))
          -- Nested proofs may rely on this provisional hypothesis. They
          -- cannot escape to another caller if it fails or is weakened.
          restore r = modG (\gg -> gg { gFails = gFails g, gDropped = gDropped g
                                      , gLemmas = publish r (gLemmas g) })
      if gaveUp then do
        let r = reject "the prover gave up on "
        restore r
        pure r
      else if not (IS.null dropped) then do
        -- Block re-entry through a mutual call during the retry. Dropping
        -- a hypothesis can be the only failure of the abandoned attempt.
        restore (maybe (reject "cannot re-establish the induction hypothesis for ") Left fails)
        let pre' = [ f | (k, f) <- zip [0 ..] (lmPre lm), not (k `IS.member` dropped) ]
        r <- proveUnder cx scope lm { lmPre = pre' }
        modG (\gg -> gg { gLemmas = publish r (gLemmas gg) })
        pure r
      else do
        let r = maybe (Right ()) Left fails
        restore r
        pure r

unfold :: Cx -> Int -> [SV] -> PM SV
unfold cx i args = do
  modG (\g -> g { gUnfolds = gUnfolds g - 1 })
  let inst = cxInsts cx IM.! i
      -- a callee that relies on its caller is checked in place
      mode = if cxSite cx && i `IM.member` cxBad cx then Verify else Inline
      inside = cx { cxUnfolded = IM.insert i (knownSize args) (cxUnfolded cx) }
  execBlock inside mode i (M.fromList (zip (instParams inst) args)) (instBody inst)

-- | After a world learns something, folded calls may become computable.
wake :: Cx -> PM ()
wake cx = getW >>= scan [] . wStuck
  where
    -- Remember the arguments even when the unfolding limit blocks a
    -- retry. Returning from an unfold can lift that limit, but only a
    -- new refinement of this call's inputs should trigger another try.
    scan seen [] = modW (\w -> w { wStuck = reverse seen })
    scan seen (s:rest) = do
      args <- mapM resolve (stArgs s)
      if args == stArgs s then scan (s:seen) rest else do
        let i = stInst s
            nat = instIsNat (cxInsts cx IM.! i) && all isNumeral args
        unf <- shouldUnfold cx i args
        if nat || unf then do
          modW (\w -> w { wStuck = reverse seen ++ rest })
          v <- call cx { cxSite = False } i args
          unify cx (SAt (stRes s)) v
          wake cx
        else scan (s { stArgs = args } : seen) rest

-- Skip the main block's trailing pure computations, preserving every
-- call and nested proof statement.
proofPrefix :: Block -> Block
proofPrefix (Block ss _) = Block (reverse (dropWhile plain (reverse ss))) (ANat 0)

plain :: Stmt -> Bool
plain (SLet _ RCall{}) = False
plain (SLet _ (RIf _ (Block a _) (Block b _))) = all plain a && all plain b
plain (SLet _ _) = True
plain _ = False

-- Recognize a call-free, check-free decision tree whose leaves are
-- positive literals. Exhaustive coverage tests often have this form.
alwaysPositive :: Block -> Bool
alwaysPositive (Block ss (ANat n)) = n > 0 && all plain ss
alwaysPositive (Block ss (AVar x)) = case reverse ss of
  SLet y (RIf _ a b) : rest -> x == y && all plain rest && alwaysPositive a && alwaysPositive b
  _ -> False

-- The block result is discarded. An assumption supplies facts to other
-- checks, but is not itself a goal. Inspect its computation for nested
-- checks, including calls that still need facts from their caller.
needsProof :: IS.IntSet -> Block -> Bool
needsProof bad (Block ss _) = any needed ss
  where
    needed (SLet _ (RCall i _ _ _)) = IS.member i bad
    needed (SLet _ (RIf _ a b)) = needsProof bad a || needsProof bad b
    needed (SLet _ _) = False
    needed SUniversal{} = False
    needed (SAssume b) = needsProof bad b
    needed (SOblig _ b) = not (alwaysPositive b)
    needed SFail{} = True
    needed SDecr{} = True

-- Standalone instance checks must retain calls to the given set of
-- caller-dependent instances. Main keeps all calls and assumptions.
data Target = MainProof | InstanceProof IS.IntSet

-- Backwards demand for a verification whose result is discarded. Spine
-- preserves right-spine length, which also determines zero. Take the maximum
-- across all uses of a binding, including both branches.
data Need = Unused | Spine | Whole deriving (Eq, Ord)
type Needs = M.Map Name Need

want :: Need -> Atom -> Needs
want Unused _ = M.empty
want _ (ANat _) = M.empty
want n (AVar x) = M.singleton x n

slice :: Target -> Need -> Block -> (Block,Needs)
slice target n (Block ss r) = (Block kept result, inputs)
  where
    result = if n == Unused then ANat 0 else r
    (kept,inputs) = foldr step ([],want n r) ss
    step s (rest,live) =
      let keep t uses = (t:rest, M.unionWith max uses live)
          check wrap b
            | InstanceProof _ <- target, alwaysPositive b = (rest,live)
            | otherwise = let (b',uses) = slice target Whole b in keep (wrap b') uses
      in case s of
        SFail _ -> keep s M.empty
        SDecr _ _ _ a b -> keep s (M.union (want Whole a) (want Whole b))
        SOblig ob b -> check (SOblig ob) b
        SAssume b -> check SAssume b
        -- A signature's arbitrary input introduces no facts or checks.
        -- A dead binder alone would force the entire entry proof to run.
        SUniversal x
          | M.member x live -> (s:rest,M.delete x live)
          | otherwise -> (rest,live)
        SLet x rhs ->
          let need = M.findWithDefault Unused x live
              earlier = M.delete x live
              putRhs t uses = (SLet x t:rest, M.unionsWith max (earlier:uses))
              skip = (rest,earlier)
          in case rhs of
            -- A call can require caller facts even if its result is dead.
            -- Explicit preconditions and descent are separate statements.
            RCall i _ _ _
              | need == Unused, InstanceProof bad <- target, IS.notMember i bad -> skip
            RCall _ args _ fb -> putRhs rhs (map (want Whole) (args ++ maybe [] pure fb))
            RIf c yes no ->
              let (a@(Block as _),u) = slice target need yes
                  (b@(Block bs _),v) = slice target need no
              in if need == Unused && null as && null bs then skip
                 else putRhs (RIf c a b) [want Spine c,u,v]
            _ | need == Unused -> skip
            RAtom a -> putRhs rhs [want need a]
            RPair a b
              | need == Spine -> putRhs (RPair (ANat 0) b) [want Spine b]
              | otherwise -> putRhs rhs [want Whole a,want Whole b]
            RFst a -> putRhs rhs [want Whole a]
            RSnd a -> putRhs rhs [want need a]
            -- All primitives use only the length of their second operand.
            -- Addition, subtraction and division may retain the first tree.
            RPrim p a b ->
              let left = if p `elem` [PMul,PLt,PEq] then Spine else need
              in putRhs rhs [want left a,want Spine b]

-- A decision used only to compute a value can multiply the worlds in
-- which a later, unrelated decrease must be checked. First try a stronger
-- goal with a fresh arbitrary result in its place. Keep all checks and
-- caller-dependent calls. Slicing again drops their unused dependencies.
abstractChoices :: IS.IntSet -> Block -> Block
abstractChoices bad (Block ss r) = Block (map abstract ss) r
  where
    abstract (SLet x (RIf c a b))
      | not (needsProof bad a || needsProof bad b) = SUniversal x
      | otherwise = SLet x (RIf c (abstractChoices bad a) (abstractChoices bad b))
    abstract (SLet x (RCall i _ _ _)) | IS.notMember i bad = SUniversal x
    abstract s = s

-- Driver ---------------------------------------------------------------------

emptyW :: W
emptyW = W IM.empty IM.empty [] [] [] [] [] Nothing

-- The same inequalities are checked on returns and assumed on calls.
-- Lengths are natural, so a + r >= 1 says at least one is nonempty.
relation :: Relation -> Lin -> Lin -> PM Lin
relation (Upper d) a r = pure (ladd (lsub a r) (lconst d))
relation (Lower d) a r = pure (ladd (lsub r a) (lconst d))
relation NotBothEmpty a r = pure (lsub (ladd a r) (lconst 1))
relation EmptyIfZero a r = do
  empty <- entails (lscale (-1) a)
  pure (if empty then lscale (-1) r else lconst 0)

-- Check one conclusion under the current induction hypotheses.
-- Each completed subcall has a smaller evaluation tree, including
-- calls to other members of the group.
checkSpine :: Cx -> SpineClaim -> Int -> Inst -> Bool
checkSpine cx claim i inst =
  freeVarsBlock body `S.isSubsetOf` S.fromList names &&
  gBudget end > 0 && not (null cases) && all fst cases
  where
    names = instParams inst
    body = instBody inst
    start = G 0 S.empty 512 0 False IS.empty M.empty
    (cases,end) = unPM check emptyW start
    check = do
      args <- forM (zip [0..] names) $ \(j,_) -> case claim of
        At k EmptyIfZero | j == k -> pure zeroS
        _ -> SAt <$> freshAtom
      result <- execBlock cx Inline i (M.fromList (zip names args)) body >>= lenOf
      case claim of
        Exact l -> do
          expected <- instantiate args l
          (&&) <$> entails (lsub result expected) <*> entails (lsub expected result)
        At k rel -> do
          a <- lenOf (args !! k)
          relation rel a result >>= entails

-- An affine function is determined by its values at zero and each
-- unit vector. Use short executions on numerals to propose an equation.
-- Nothing about these executions is assumed by checkSpine.
guessLength :: Cx -> Int -> [Int] -> Maybe Lin
guessLength cx i slots =
  case unPM probe emptyW (G 0 S.empty 512 0 False IS.empty M.empty) of
    ([(l,_)],g) | gBudget g > 0 -> Just l
    _ -> Nothing
  where
    sample k = do
      modG (\g -> g { gUnfolds = 8 })
      results <- isolated $ do
        v <- unfold cx i [if k == Just j then SNum (lconst 1) else zeroS | j <- slots]
        isConst <$> lenOf v
      case results of
        [Just n] -> pure n
        _ -> dead
    probe = do
      base <- sample Nothing
      terms <- forM slots $ \j -> do
        n <- sample (Just j)
        pure (lscale (n - base) (lvar j))
      pure (foldl' ladd (lconst base) terms)

-- Share the lazy summaries across worlds. Give a group access only to
-- earlier groups, even when erasure has removed some of its edges.
context :: IM.IntMap Inst -> [SCC Int] -> IM.IntMap Inst -> Cx
context insts sccs erased = cx
  where
    cx = Cx insts (T.loops insts sccs) (IM.map scrutinized erased) (Shape.summaries sccs erased)
            (foldl' add IM.empty sccs) IM.empty False Nothing False IM.empty
    bare = cx { cxInsts = erased, cxZero = IM.empty, cxSpine = IM.empty }
    add known group =
      let local = IM.restrictKeys erased (IS.fromList (flattenSCC group))
          earlier = bare { cxSpine = known }
          -- Keep the shared proof lazy until a caller needs a member.
          joint = mutualSpines earlier local
          solve i f
            | IM.size local > 1 = joint IM.! i
            | otherwise = singleSpines earlier i f
      in IM.union (IM.mapWithKey solve local) known

parameterIndices :: Inst -> [Int]
parameterIndices f = [0 .. length (instParams f) - 1]

equations :: Cx -> Int -> Inst -> [SpineClaim]
equations cx i f = case guessLength cx { cxSpine = IM.empty } i (parameterIndices f) of
  Just l -> [Exact l]
  Nothing -> [Exact (foldl' ladd (lconst 0) (map lvar (parameterIndices f))), Exact (lconst 0)]

-- A single body can check one relation at a time. Avoid coupling all
-- its parameters in every arithmetic query, especially on wide loops.
singleSpines :: Cx -> Int -> Inst -> [SpineClaim]
singleSpines cx i f =
  let valid c = checkSpine cx { cxSpine = IM.insert i [c] (cxSpine cx) } c i f
      bound k = find valid (map (At k) [Upper 0,NotBothEmpty,EmptyIfZero])
  in case find valid (equations cx i f) of
    Just eq -> [eq]
    Nothing -> mapMaybe bound (parameterIndices f)

-- Try the equations together. A member without an equation can still
-- have one-sided bounds. Allow one cell of slack per other member:
-- alternating zero and two outputs gives r <= a here and r <= a+1
-- at the next function. The offset limit only affects search.
mutualSpines :: Cx -> IM.IntMap Inst -> IM.IntMap [SpineClaim]
mutualSpines cx local = IM.unionWith (++) exact bounds
  where
    exact = establish cx (IM.mapWithKey (\i f -> [equations cx i f]) local)
    bounds = establish cx { cxSpine = IM.union exact (cxSpine cx) }
                       (IM.mapWithKey candidates local)
    candidates i f
      | null (exact IM.! i) = concatMap choices (parameterIndices f)
      | otherwise = []
    choices k = [map (At k) (map Upper offsets ++ [EmptyIfZero]),
                 map (At k) (map Lower offsets ++ [NotBothEmpty])]
    offsets = [0 .. toInteger (IM.size local) - 1]

    -- The front of each list is one proposed fact. After any failure
    -- advance that list and replay every surviving proof. A discarded
    -- hypothesis may have hidden a reachable return in another body.
    establish base options =
      let claims = IM.map (mapMaybe listToMaybe) options
          trial = base { cxSpine = IM.unionWith (++) claims (cxSpine base) }
          test i opts@(c:cs)
            | checkSpine trial c i (local IM.! i) = (False,opts)
            | otherwise = (True,cs)
          test _ [] = (False,[])
          results = IM.mapWithKey (map . test) options
      in if any (any fst) results
         then establish base (IM.map (map snd) results)
         else claims

-- | Both programs have already passed the ordinary, unconditional checks.
-- Execute only erased code. No stream assumption can discharge a source
-- obligation or affect the code that gets priced.
proveInvariant :: Natural -> Natural -> Program -> Program -> Either String ()
proveInvariant stateCap inputCap predicate step = do
  base <- outcomes (valid zeroS >>= holds)
  unless (and base) (Left "cannot prove the invariant at state zero")
  paths <- outcomes transition
  unless (all fst paths) (Left "cannot prove the invariant on every successor")
  unless (all snd paths) (Left ("cannot prove successor nodes <= " ++ show stateCap))
  where
    outcomes action =
      let start = G 0 S.empty 400000 2000 False IS.empty M.empty
          (cases,g) = unPM action emptyW start
      in if gBudget g <= 0 then Left "proof budget exhausted checking the state invariant"
         else if null cases then Left "no feasible cases for the state invariant"
         else Right (map fst cases)
    erasedContext prog =
      let insts = progInsts prog
      in context insts (T.bodyGroups insts) insts
    pc = erasedContext predicate
    sc = erasedContext step
    run cx prog ns ni s i = do
      -- Instance numbers are local to one specialization. Forget folded
      -- calls when crossing between programs, retaining arithmetic facts.
      modW (\w -> w { wStuck = [] })
      let (a,b,c,d) = progInputs prog
      execBlock cx Inline (-1) (M.fromList [(a,ns),(b,ni),(c,s),(d,i)]) (progMain prog)
    valid s = run pc predicate zeroS zeroS s zeroS
    limit = lconst . toInteger
    transition = do
      (ns,s) <- boundaryTree True
      (ni,i) <- boundaryTree True
      assertGE (lsub (limit stateCap) ns)
      assertGE (lsub (limit inputCap) ni)
      valid s >>= assumeNZ pc
      result <- run sc step (SNum ns) (SNum ni) s i
      next <- proj sc False result
      post <- valid next
      size <- nodesOf next
      (,) <$> holds post <*> entails (lsub (limit stateCap) size)

-- | Run a computation in a world of its own.
isolated :: PM a -> PM [a]
isolated (PM m) = PM (\w g -> let (rs, g') = m emptyW g in ([(map fst rs, w)], g'))

-- A return path suggests comparisons the body uses. Rebind only rows
-- expressed entirely in terms of its formal arguments. Both directions
-- are useful when an equality allows swapping the arguments. Even a
-- failed assertion can suggest a row, so prove it afresh at the call
-- and on every edge that uses the hypothesis.
linearCandidates :: [([Int], W)] -> [Lin]
linearCandidates paths = S.toList $ S.fromList
  [ candidate
  | (atoms,w) <- paths, let slots = IM.fromList (zip atoms (map lvar [0..]))
  , row <- wCons w, Just l <- [lsubst (`IM.lookup` slots) row]
  , candidate <- [l, lscale (-1) l] ]

-- Most independent checks need only explicit contracts, shared calls
-- and ordinary evaluation. Limit the cost of overlooking a useful
-- summary. A miss retries the same slice with the original proof state.
runReduced :: Cx -> G -> (Cx -> Mode -> PM a) -> ([(a, W)], G)
runReduced cx start action
  | IM.null (cxBad cx), gBudget end > 0, S.null (gFails end), not (gNonLinear end) = trial
  | otherwise = unPM (action cx Verify) emptyW start
  where
    basic = cx { cxZero = IM.empty, cxSpine = IM.empty }
    trial@(_,end) = unPM (action basic Direct) emptyW start { gBudget = 4096 }

-- | Check every obligation of a program. Returns what could not be proven,
-- and the instances whose recursive calls' measures were shown to sum to at
-- most the caller's (11.3a).
prove :: Program -> ([Failure], IS.IntSet)
prove = fst . checks

-- Probe one proposed measure in isolation, without relying on the
-- arguments of a convenient caller. A probe supplies no proof evidence
-- to lowering. The selected program must still pass the complete check.
provesBody :: Program -> Int -> Bool
provesBody prog = snd (checks prog)

checks :: Program -> (([Failure], IS.IntSet), Int -> Bool)
checks prog =
  let erased = eraseProgram prog
      einsts = progInsts erased
      sccs = T.bodyGroups insts
      insts = progInsts prog
      cx0 = context insts sccs einsts
      budget = 400000
      g0 = G 0 S.empty budget 2000 False IS.empty M.empty
      fresh g = g { gBudget = budget, gUnfolds = 2000, gNonLinear = False, gFails = S.empty }
      gaveUp inst g
        | gBudget g <= 0 = S.insert (Failure (instPos inst)
            ("the prover gave up on " ++ instName inst ++ " (too many cases)")) (gFails g)
        | otherwise = gFails g
      verify cx g (i, inst) =
        let start block ctx mode = do
              atoms <- mapM (const freshAtom) (instParams inst)
              let env = M.fromList (zip (instParams inst) (map SAt atoms))
              _ <- execBlock ctx mode i env block
              w <- getW
              case wCallerM w of
                Nothing -> pure ()
                Just m -> do
                  ok <- entails (lsub m (foldr ladd (lconst 0) (wMeasures w)))
                  unless ok $ modG (\g' -> g' { gNonLinear = True })
              pure atoms
            body = instBody inst
            -- Slicing may lose facts from a match. Retry from the same
            -- incoming lemma cache and fresh budgets. A failed retry for
            -- a tighter measure bound cannot invalidate a safe proof.
            dutiesHere = IM.keysSet (cxBad cx)
            reduced
              | not (needsProof dutiesHere body) = ([],fresh g)
              | succeeds trial && not (gNonLinear (snd trial)) = trial
              | otherwise = runReduced cx (fresh g) (start sliced)
            trim = fst . slice (InstanceProof dutiesHere) Unused
            sliced = trim body
            simple = trim (abstractChoices dutiesHere sliced)
            trial = unPM (start simple cx Direct) emptyW (fresh g) { gBudget = 4096 }
            full = unPM (start body cx Verify) emptyW (fresh g)
            succeeds (_,result) = S.null (gaveUp inst result)
            (paths,g')
              | not (succeeds reduced) = full
              | gNonLinear (snd reduced) && succeeds full = full
              | otherwise = reduced
            -- Release the symbolic worlds before verifying the next
            -- instance. Only a caller-dependent failure needs candidates.
            fs = gaveUp inst g'
            candidates
              | S.null fs || instContract inst = []
              | otherwise = linearCandidates paths
        in candidates `seq` (g', fs, candidates)
      -- first, every instance on its own
      pass1 (g, acc) (i, inst) =
        case verify cx0 g (i, inst) of
          (g', fs, cs) -> (g', (i, fs, gNonLinear g', cs) : acc)
      (g1, results) = foldl' pass1 (g0, []) (IM.toList insts)
      -- A failed verification can stop before checking the path sum.
      -- Caller-specific retries establish safety, not a uniform sum.
      linear = IS.fromList [ i | (i, fs, False, _) <- results, S.null fs ]
      -- Instances without a contract whose obligations depend on the
      -- caller are checked again at each call with the facts in scope there.
      bad = IM.fromList
        [ (i,cs) | (i,fs,_,cs) <- results, not (S.null fs), not (instContract (insts IM.! i)) ]
      -- Pass one alone supplies linear bounds. A caller-dependent helper
      -- can update wCallerM and wMeasures when checked inside its caller.
      -- Pass two proves safety only, processing callees before their callers.
      component (cx,g,failures) group =
        settle cx g (filter (\i -> IM.notMember i (cxBad cx)) (flattenSCC group))
        where
          settle ctx start members =
            let visit (state,added,errs) i =
                  let inst = insts IM.! i
                      (next,fs,cs) = verify ctx state (i,inst)
                  in if S.null fs || instContract inst
                     then (next,added,S.union errs fs)
                     else (next,IM.insert i cs added,errs)
                (end,extra,errors) = foldl' visit (start,IM.empty,failures) members
            -- A new caller-dependent member can change other proofs in
            -- its cycle. Discard provisional results and the lemma cache.
            in if IM.null extra then (ctx,end,errors)
               else settle ctx { cxBad = IM.union extra (cxBad ctx) } g0
                       (filter (`IM.notMember` extra) members)
      (cx1,g2,fails2)
        | IM.null bad = (cx0,g1,S.unions [fs | (_,fs,_,_) <- results])
        | otherwise = foldl' component (cx0 { cxBad = bad },g0,S.empty) sccs
      (ins, ini, iss, ii) = progInputs prog
      mainRun block cx mode = do
        let inputs = freeVarsBlock block
        (ns,s) <- boundaryTree (S.member ins inputs)
        (ni,i) <- boundaryTree (S.member ini inputs)
        let env = M.fromList [(ins,SNum ns), (ini,SNum ni), (iss,s), (ii,i)]
        _ <- execBlock cx mode (-1) env block
        pure ()
      -- An interval may forget a relation between the guard and result.
      -- Retry from the same verified instances, without any trial facts,
      -- provisional lemmas, diagnostics or budget consumption.
      original = proofPrefix (progMain prog)
      slicedMain = fst (slice MainProof Unused (progMain prog))
      trial = snd (runReduced cx1 { cxIntervals = True } (fresh g2) (mainRun slicedMain))
      g3 | S.null (gFails trial) && gBudget trial > 0 = trial
         | otherwise = snd (unPM (mainRun original cx1 Verify) emptyW (fresh g2))
      duties = IM.keysSet (cxBad cx1)
      mainFails
        -- If any goal remains, keep all potentially useful assumptions.
        | not (needsProof duties (progMain prog)) = S.empty
        | gBudget g3 <= 0 = S.insert (Failure (progStepPos prog) "the prover gave up on step (too many cases)") (gFails g3)
        | otherwise = gFails g3
      independent i = case IM.lookup i insts of
        Nothing -> False
        Just inst -> let (_,fs,_) = verify cx0 g0 (i,inst) in S.null fs
  in ((S.toList (S.union fails2 mainFails), IS.difference linear duties), independent)

-- | The parameters an instance tests, directly or through projections.
scrutinized :: Inst -> [Int]
scrutinized inst =
  [ k | (k, p) <- zip [0 ..] (instParams inst), p `S.member` roots ]
  where
    (derived, tested) = walk (instBody inst) (M.fromList [ (p, p) | p <- instParams inst ], S.empty)
    roots = S.fromList [ r | x <- S.toList tested, Just r <- [M.lookup x derived] ]
    walk (Block ss _) acc = foldl stmt acc ss
    stmt (dm, ts) s = case s of
      SLet x (RFst (AVar y)) | Just r <- M.lookup y dm -> (M.insert x r dm, ts)
      SLet x (RSnd (AVar y)) | Just r <- M.lookup y dm -> (M.insert x r dm, ts)
      SLet _ (RIf c a b) ->
        let ts' = case c of
              AVar y -> S.insert y ts
              _ -> ts
        in walk b (walk a (dm, ts'))
      _ -> (dm, ts)

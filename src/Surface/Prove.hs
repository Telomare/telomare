-- | Discharging obligations (spec item 12).
--
-- Every obligation has one shape: given some facts, show that a value is
-- nonzero. The prover runs each function body symbolically. A state of the
-- run is a "world": what is known about each unknown tree, plus linear
-- constraints on numerals and spine lengths. The floor rules map onto it:
--
--   1. Compute     known values are evaluated; a recursive function is
--                  unfolded when the constructors it matches on are known
--   2. Split       a test on an unknown forks the world
--   3. Assume      each fork records what it learned
--   4. Summarize   other recursive calls stay folded; their contracts are
--                  assumed by the statements that follow the call
--   5. Arithmetic  Fourier-Motzkin elimination over the integers
--   6. Induction   on demand, for a predicate of a recursive call's result
module Surface.Prove (Failure (..), prove) where

import Control.Monad
import Data.Graph (SCC (..), stronglyConnComp)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (nub)
import qualified Data.Map as M
import qualified Data.Set as S

import Core.Library (Prim (..))
import Surface.IR
import Surface.Syntax (Pos)

data Failure = Failure { failPos :: Pos, failWhat :: String }
  deriving (Eq, Ord)

instance Show Failure where
  show (Failure p w) = show p ++ ": cannot prove: " ++ w

-- Linear arithmetic ----------------------------------------------------------

-- | A linear expression: coefficients by variable, and a constant.
data Lin = Lin (M.Map Int Integer) Integer
  deriving (Eq, Ord, Show)

lconst :: Integer -> Lin
lconst = Lin M.empty

lvar :: Int -> Lin
lvar v = Lin (M.singleton v 1) 0

ladd, lsub :: Lin -> Lin -> Lin
ladd (Lin a c) (Lin b d) = Lin (M.filter (/= 0) (M.unionWith (+) a b)) (c + d)
lsub a b = ladd a (lscale (-1) b)

lscale :: Integer -> Lin -> Lin
lscale 0 _ = lconst 0
lscale k (Lin a c) = Lin (M.map (* k) a) (k * c)

isConst :: Lin -> Maybe Integer
isConst (Lin a c) | M.null a = Just c
                  | otherwise = Nothing

lvars :: Lin -> IS.IntSet
lvars (Lin a _) = IS.fromList (M.keys a)

-- | Tighten @l >= 0@ over the integers.
tighten :: Lin -> Lin
tighten l@(Lin a c)
  | M.null a = l
  | otherwise = let g = foldr gcd 0 (M.elems a)
                in Lin (M.map (`div` g) a) (c `div` g)

-- | Is the conjunction of @l >= 0@ unsatisfiable over the naturals?
-- Sound (True is always right) but not complete.
unsat :: [Lin] -> Bool
unsat cs0 = go (S.fromList (map tighten (cs0 ++ [ lvar v | v <- IS.toList vars0 ])))
  where
    vars0 = IS.unions (map lvars cs0)
    go cs
      | any (\l -> maybe False (< 0) (isConst l)) (S.toList cs) = True
      | S.size cs > 400 = False
      | otherwise =
          let live = S.filter (\l -> isConst l == Nothing) cs
              vs = IS.toList (IS.unions (map lvars (S.toList live)))
          in case vs of
               [] -> False
               _ ->
                 let coeff v (Lin a _) = M.findWithDefault 0 v a
                     cost v = let ks = map (coeff v) (S.toList live)
                              in length (filter (> 0) ks) * length (filter (< 0) ks)
                     v = snd (minimum [ (cost x, x) | x <- vs ])
                     pos = [ l | l <- S.toList live, coeff v l > 0 ]
                     neg = [ l | l <- S.toList live, coeff v l < 0 ]
                     rest = [ l | l <- S.toList live, coeff v l == 0 ]
                     new = [ tighten (ladd (lscale (negate (coeff v n)) p) (lscale (coeff v p) n))
                           | p <- pos, n <- neg ]
                 in go (S.fromList (rest ++ new))

-- | The constraints connected to a goal through shared variables.
cone :: [Lin] -> IS.IntSet -> [Lin]
cone cs vs0 = pick vs0 cs []
  where
    pick vs pending acc =
      let (hit, miss) = foldr (\l (h, m) -> if IS.null (IS.intersection (lvars l) vs)
                                              then (h, l : m) else (l : h, m)) ([], []) pending
      in if null hit then acc
         else pick (IS.unions (vs : map lvars hit)) miss (hit ++ acc)

-- Worlds ---------------------------------------------------------------------

-- | Symbolic values. An unknown @SAt a@ also names the arithmetic variable
-- for the length of its right spine.
data SV = SP SV SV | SNum Lin | SAt Int
  deriving (Eq, Ord, Show)

data Stuck = Stuck { stInst :: Int, stArgs :: [SV], stRes :: Int }

data W = W
  { wBind :: IM.IntMap SV
  , wCons :: [Lin]
  , wStuck :: [Stuck]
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
  , gLemmas :: M.Map Lemma (Either [Failure] ())
  }

-- | A fact about the arguments of a call.
data Fact
  = FNat Int                -- ^ this argument is a numeral
  | FPred Int [Int]         -- ^ this predicate instance holds of these arguments
  deriving (Eq, Ord, Show)

-- | "If the facts hold of the arguments, every obligation in the body
-- holds, and the predicate holds of the result" (Nothing marks the result
-- among the predicate's arguments).
data Lemma = Lemma { lmInst :: Int, lmPre :: [Fact], lmPost :: Maybe (Int, [Maybe Int]) }
  deriving (Eq, Ord, Show)

data Cx = Cx
  { cxInsts :: IM.IntMap Inst
  , cxGroup :: IM.IntMap Int          -- ^ recursive group of each instance
  , cxScrut :: IM.IntMap [Int]        -- ^ parameters each instance matches on
  , cxBad :: IS.IntSet                -- ^ instances to check at each call (9.8)
  , cxSite :: Bool                    -- ^ running code that is being verified
  , cxLemma :: Maybe Lemma            -- ^ the induction in progress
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

entails :: Lin -> PM Bool
entails l = case isConst l of
  Just c -> pure (c >= 0)
  Nothing -> do
    w <- getW
    let goal = lsub (lconst (-1)) l
    pure (unsat (goal : cone (wCons w) (lvars l)))

-- | Add @l >= 0@; the world dies if that is impossible.
assertGE :: Lin -> PM ()
assertGE l = case isConst l of
  Just c -> unless (c >= 0) dead
  Nothing -> do
    w <- getW
    if unsat (l : cone (wCons w) (lvars l)) then dead
      else modW (\w' -> w' { wCons = l : wCons w' })

assertEQ :: Lin -> Lin -> PM ()
assertEQ a b = assertGE (lsub a b) >> assertGE (lsub b a)

-- | Decide @l >= 0@, forking if the world does not settle it.
decide :: Lin -> PM Bool
decide l = do
  yes <- entails l
  if yes then pure True else do
    no <- entails (lsub (lconst (-1)) l)
    if no then pure False
      else fork [ assertGE l >> pure True, assertGE (lsub (lconst (-1)) l) >> pure False ]

bindAtom :: Cx -> Int -> SV -> PM ()
bindAtom cx a v = do
  modW (\w -> w { wBind = IM.insert a v (wBind w) })
  l <- lenOf v
  unless (l == lvar a) $ assertEQ (lvar a) l
  wake cx

-- | Is the value nonzero? Forks when unknown.
testNZ :: Cx -> SV -> PM Bool
testNZ cx v = do
  v' <- resolve v
  case v' of
    SP _ _ -> pure True
    SNum l -> decide (lsub l (lconst 1))
    SAt a -> fork
      [ do x <- freshAtom; y <- freshAtom
           bindAtom cx a (SP (SAt x) (SAt y))
           pure True
      , bindAtom cx a zeroS >> pure False ]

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
    SAt b -> do
      modW (\w -> w { wBind = IM.insert b (SNum (lvar b)) (wBind w) })
      wake cx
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

-- | The library arithmetic and its contracts (rule 5).
prim :: Cx -> Prim -> SV -> SV -> PM SV
prim cx p x0 y0 = do
  x <- resolve x0
  y <- resolve y0
  la <- lenOf x
  lb <- lenOf y
  let flag b = SNum (lconst (if b then 1 else 0))
      freshLen l = do
        r <- freshAtom
        assertEQ (lvar r) l
        pure (SAt r)
  case p of
    PAdd
      | isNumeral x -> pure (SNum (ladd la lb))
      | Just k <- isConst lb -> pure (iterate (mkPair zeroS) x !! fromInteger k)
      | otherwise -> freshLen (ladd la lb)
    PMonus
      | isNumeral x -> do
          ge <- decide (lsub la lb)
          pure (if ge then SNum (lsub la lb) else zeroS)
      | Just k <- isConst lb -> foldM (\v _ -> proj cx True v) x [1 .. k]
      | otherwise -> do
          ge <- decide (lsub la lb)
          if ge then freshLen (lsub la lb) else pure zeroS
    PMul -> case (isConst la, isConst lb) of
      (Just k, _) -> pure (SNum (lscale k lb))
      (_, Just k) -> pure (SNum (lscale k la))
      _ -> do
        w <- getW
        case lookup (la, lb) (wProducts w) of
          Just v -> pure (SNum (lvar v))
          Nothing -> do
            v <- freshAtom
            modW (\w' -> w' { wProducts = ((la, lb), v) : ((lb, la), v) : wProducts w' })
            pure (SNum (lvar v))
    PLt -> flag <$> decide (lsub (lsub lb la) (lconst 1))
    PEq -> do
      ge <- decide (lsub la lb)
      if not ge then pure (flag False) else do
        le <- decide (lsub lb la)
        pure (flag le)
    PDivmod -> do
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

data Mode = Verify | Inline
  deriving Eq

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
    SAt _ -> pure False

execBlock :: Cx -> Mode -> Int -> Env -> Block -> PM SV
execBlock cx0 mode self env0 (Block ss r) = go env0 ss
  where
    cx = cx0 { cxSite = mode == Verify }
    go env [] = resolve (atomV env r)
    go env (s : rest) = do
      spend
      case s of
        SLet x rhs -> do
          v <- evalRhs env rhs
          go (M.insert x v env) rest
        SAssume b -> do
          v <- execBlock cx mode self env b
          assumeNZ cx v
          go env rest
        SOblig ob b
          | mode == Inline -> go env rest       -- checked where the instance is verified
          | otherwise -> do
              -- Prove it in every case the condition's own code splits
              -- into. Those splits are dropped afterwards, unless there
              -- was just one case, whose facts are kept.
              outcomes <- sandbox (do v <- execBlock cx mode self env b
                                      ok <- holds v
                                      ok' <- if ok then pure True else induction cx v
                                      when ok' (assumeNZ cx v)
                                      w <- getW
                                      pure (ok', w))
              case outcomes of
                [(True, w)] -> modW (const w)
                _ | all fst outcomes -> pure ()
                  | otherwise -> do
                      -- report it once, then carry on as if it held
                      failure ob ""
                      v <- execBlock cx Inline self env b
                      assumeNZ cx v
              go env rest
        SFail ob -> do
          when (mode == Verify) $ failure ob " (this case is not shown to be unreachable)"
          dead
        SDecr p caller callee m' m
          | mode == Verify && caller == self
            && IM.lookup caller (cxGroup cx) == IM.lookup callee (cxGroup cx) -> do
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
      RIf c a b -> do
        nz <- testNZ cx (atomV env c)
        execBlock cx mode self env (if nz then a else b)
      RCall i as _ _ -> call cx i (map (atomV env) as)

-- | Rule 1: the constructors the instance matches on are all known.
shouldUnfold :: Cx -> Int -> [SV] -> PM Bool
shouldUnfold cx i args = do
  g <- getG
  let scrut = IM.findWithDefault [] i (cxScrut cx)
      known v = case v of
        SP _ _ -> True
        SNum l -> isConst l /= Nothing
        SAt _ -> False
  pure (gUnfolds g > 0 && not (null scrut) && all (\k -> known (args !! k)) scrut)

call :: Cx -> Int -> [SV] -> PM SV
call cx i args0 = do
  args <- mapM resolve args0
  let inst = cxInsts cx IM.! i
  case args of
    [SNum _] | instIsNat inst -> pure (SNum (lconst 1))
    -- structural equality is reflexive (2.4)
    [a, b] | instIsSame inst, a == b -> pure (SNum (lconst 1))
    _ -> do
      unf <- shouldUnfold cx i args
      if unf then unfold cx i args else do
        w <- getW
        case [ stRes s | s <- wStuck w, stInst s == i, stArgs s == args ] of
          r : _ -> pure (SAt r)
          [] -> do
            r <- freshAtom
            modW (\w' -> w' { wStuck = Stuck i args r : wStuck w' })
            folded cx i args r
            pure (SAt r)

-- | A call that stays folded (rule 4). Inside an induction, a recursive
-- call must re-establish the hypothesis and may then use the conclusion.
-- Elsewhere, a callee whose obligations depend on its caller (9.8) is
-- checked against the facts at this call.
folded :: Cx -> Int -> [SV] -> Int -> PM ()
folded cx i args r = case cxLemma cx of
  Just lm | lmInst lm == i -> do
    forM_ (zip [0 ..] (lmPre lm)) $ \(k, fact) -> do
      ok <- factHolds cx args fact
      unless ok $ modG (\g -> g { gDropped = IS.insert k (gDropped g) })
    forM_ (lmPost lm) $ \(p, slots) -> do
      v <- call cx p (map (maybe (SAt r) (args !!)) slots)
      assumeNZ cx v
  _ | cxSite cx && i `IS.member` cxBad cx -> do
        facts <- factsAbout cx args
        res <- tryLemma cx (Lemma i facts Nothing)
        case res of
          Right () -> pure ()
          Left fs -> modG (\g -> g { gFails = S.union (S.fromList fs) (gFails g) })
    | otherwise -> pure ()

factHolds :: Cx -> [SV] -> Fact -> PM Bool
factHolds cx args fact = case fact of
  FNat k -> isNumeral <$> resolve (args !! k)
  FPred q idxs -> do
    v <- call cx { cxSite = False } q (map (args !!) idxs)
    holds v

-- | What this world knows about some values: which are numerals, and
-- which folded predicate calls on them are known to be nonzero.
factsAbout :: Cx -> [SV] -> PM [Fact]
factsAbout _ args = do
  w <- getW
  rargs <- mapM resolve args
  let index v = lookup v (zip rargs [0 ..])
      nats = [ FNat k | (k, SNum l) <- zip [0 ..] rargs, isConst l == Nothing ]
  preds <- fmap concat $ forM (wStuck w) $ \s -> do
    res <- resolve (SAt (stRes s))
    sargs <- mapM resolve (stArgs s)
    ok <- holds res
    pure (case mapM index sargs of
      Just idxs | ok, not (null idxs) -> [FPred (stInst s) idxs]
      _ -> [])
  pure (nub (nats ++ preds))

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
              facts <- factsAbout cx fargs
              res <- tryLemma cx (Lemma (stInst sf) facts (Just (stInst sp, slots)))
              pure (either (const False) (const True) res)
        [] -> pure False
    _ -> pure False

-- | Verify an instance's body against a lemma. Hypotheses that recursive
-- calls fail to re-establish are dropped and the proof is retried.
tryLemma :: Cx -> Lemma -> PM (Either [Failure] ())
tryLemma cx lm = do
  g <- getG
  case M.lookup lm (gLemmas g) of
    Just r -> pure r
    Nothing -> do
      let inst = cxInsts cx IM.! lmInst lm
      -- while it is being proven, the lemma may be used: that is the
      -- induction, and it is sound because the recursion terminates
      modG (\g' -> g' { gLemmas = M.insert lm (Right ()) (gLemmas g'), gFails = S.empty, gDropped = IS.empty })
      _ <- isolated $ do
        atoms <- mapM (const freshAtom) (instParams inst)
        let val k a | FNat k `elem` lmPre lm = SNum (lvar a)
                    | otherwise = SAt a
            params = zipWith val [0 ..] atoms
            env = M.fromList (zip (instParams inst) params)
        forM_ (lmPre lm) $ \fact -> case fact of
          FNat _ -> pure ()
          FPred q idxs -> do
            v <- call cx { cxSite = False, cxLemma = Nothing } q (map (params !!) idxs)
            assumeNZ cx v
        res <- execBlock cx { cxLemma = Just lm } Verify (lmInst lm) env (instBody inst)
        forM_ (lmPost lm) $ \(p, slots) -> do
          v <- call cx { cxSite = False, cxLemma = Nothing } p (map (maybe res (params !!)) slots)
          ok <- holds v
          unless ok $ failure (Oblig (instPos inst) ("induction over " ++ instName inst ++ " does not establish the property")) ""
      g' <- getG
      let fails = S.toList (gFails g')
          dropped = gDropped g'
          gaveUp = gBudget g' <= 0
          restore r = modG (\gg -> gg { gFails = gFails g, gDropped = gDropped g
                                      , gLemmas = M.insert lm r (gLemmas gg) })
      if gaveUp then restore (Left [Failure (instPos inst) ("the prover gave up on " ++ instName inst)]) >> pure (Left [])
      else if not (IS.null dropped) then do
        -- weaker hypothesis, one more try
        restore (Left fails)
        let pre' = [ f | (k, f) <- zip [0 ..] (lmPre lm), not (k `IS.member` dropped) ]
        r <- tryLemma cx lm { lmPre = pre' }
        modG (\gg -> gg { gLemmas = M.insert lm r (gLemmas gg) })
        pure r
      else do
        let r = if null fails then Right () else Left fails
        restore r
        pure r

unfold :: Cx -> Int -> [SV] -> PM SV
unfold cx i args = do
  modG (\g -> g { gUnfolds = gUnfolds g - 1 })
  let inst = cxInsts cx IM.! i
      -- a callee that relies on its caller is checked in place
      mode = if cxSite cx && i `IS.member` cxBad cx then Verify else Inline
  execBlock cx mode i (M.fromList (zip (instParams inst) args)) (instBody inst)

-- | After a world learns something, folded calls may become computable.
wake :: Cx -> PM ()
wake cx = do
  w <- getW
  ready <- filterM (\s -> do
    args <- mapM resolve (stArgs s)
    let nat = instIsNat (cxInsts cx IM.! stInst s) && all isNumeral args
    unf <- shouldUnfold cx (stInst s) args
    pure (nat || unf)) (wStuck w)
  case ready of
    [] -> do
      -- keep the arguments of folded calls up to date, for rule 4's lookup
      stuck' <- forM (wStuck w) $ \s -> do
        args <- mapM resolve (stArgs s)
        pure s { stArgs = args }
      modW (\w' -> w' { wStuck = stuck' })
    s : _ -> do
      modW (\w' -> w' { wStuck = [ t | t <- wStuck w', stRes t /= stRes s ] })
      v <- call cx { cxSite = False } (stInst s) (stArgs s)
      unify cx (SAt (stRes s)) v
      wake cx

-- Driver ---------------------------------------------------------------------

emptyW :: W
emptyW = W IM.empty [] [] [] [] Nothing

-- | Run a computation in a world of its own.
isolated :: PM a -> PM [a]
isolated (PM m) = PM (\w g -> let (rs, g') = m emptyW g in ([(map fst rs, w)], g'))

-- | Check every obligation of a program. Returns what could not be proven,
-- and the instances whose recursive calls' measures were shown to sum to at
-- most the caller's (11.3a).
prove :: Program -> ([Failure], IS.IntSet)
prove prog =
  let erased = eraseProgram prog
      einsts = progInsts erased
      sccs = stronglyConnComp [ (i, i, IS.toList (blockCalls (instBody inst))) | (i, inst) <- IM.toList einsts ]
      groups = IM.fromList (concat
        [ case scc of
            CyclicSCC ms -> [ (m, k) | m <- ms ]
            AcyclicSCC m | m `IS.member` blockCalls (instBody (einsts IM.! m)) -> [(m, k)]
                         | otherwise -> []
        | (k, scc) <- zip [0 :: Int ..] sccs ])
      insts = progInsts prog
      cx0 = Cx insts groups (IM.map scrutinized einsts) IS.empty False Nothing
      budget = 400000
      g0 = G 0 S.empty budget 2000 False IS.empty M.empty
      fresh g = g { gBudget = budget, gUnfolds = 2000, gNonLinear = False, gFails = S.empty }
      gaveUp inst g
        | gBudget g <= 0 = S.insert (Failure (instPos inst)
            ("the prover gave up on " ++ instName inst ++ " (too many cases)")) (gFails g)
        | otherwise = gFails g
      verify cx g (i, inst) =
        let start = do
              atoms <- mapM (const freshAtom) (instParams inst)
              let env = M.fromList (zip (instParams inst) (map SAt atoms))
              _ <- execBlock cx Verify i env (instBody inst)
              w <- getW
              case wCallerM w of
                Nothing -> pure ()
                Just m -> do
                  ok <- entails (lsub m (foldr ladd (lconst 0) (wMeasures w)))
                  unless ok $ modG (\g' -> g' { gNonLinear = True })
            (_, g') = unPM start emptyW (fresh g)
        in (g', gaveUp inst g')
      -- first, every instance on its own
      pass1 (g, acc) (i, inst) =
        let (g', fs) = verify cx0 g (i, inst) in (g', (i, fs, gNonLinear g') : acc)
      (g1, results) = foldl pass1 (g0, []) (IM.toList insts)
      linear = IS.fromList [ i | (i, _, False) <- results ]
      -- instances without a contract whose obligations depend on the
      -- caller: checked again at each call, with the facts in scope there
      bad = IS.fromList [ i | (i, fs, _) <- results, not (S.null fs)
                            , not (instContract (insts IM.! i)) ]
      cx1 = cx0 { cxBad = bad }
      pass2 (g, acc) (i, inst)
        | i `IS.member` bad = (g, acc)
        | otherwise = let (g', fs) = verify cx1 g (i, inst) in (g', S.union fs acc)
      (g2, fails2) = foldl pass2 (g1 { gLemmas = M.empty }, S.empty) (IM.toList insts)
      (ins, ini, iss, ii) = progInputs prog
      mainRun = do
        a <- freshAtom; b <- freshAtom; c <- freshAtom; d <- freshAtom
        -- the host supplies sizes as numerals (8.4)
        let env = M.fromList [ (ins, SNum (lvar a)), (ini, SNum (lvar b)), (iss, SAt c), (ii, SAt d) ]
        _ <- execBlock cx1 Verify (-1) env (progMain prog)
        pure ()
      (_, g3) = unPM mainRun emptyW (fresh g2)
      mainFails
        | gBudget g3 <= 0 = S.insert (Failure (mainPos prog) "the prover gave up on step (too many cases)") (gFails g3)
        | otherwise = gFails g3
  in (S.toList (S.union fails2 mainFails), linear)
  where
    mainPos p = case IM.elems (progInsts p) of
      i : _ -> instPos i
      [] -> error "no position"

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

-- | Appendix B. Generate a core predictor with step-local storage bounds.
module Core.CostProgram
  ( costTerm, wrapper, initialSpace, spineInfo, initialWidth, localReport
  , make, firstD, splitD, pairReport, sequenceReport, sndReport, repeatBlocks
  ) where

import Control.Monad.State.Strict (evalState, get, put)
import qualified Data.Map.Strict as M
import qualified Core.Demand as D
import qualified Data.Set as Set
import Core.Build
import Core.Dag (shareTerm)
import Core.Cost (Model(..))
import Core.Library
import Core.Term

plus, lo, hi :: E -> E -> E
plus = ap2 addT
lo a b = IfZ (ap2 ltT a b) b a
hi a b = IfZ (ap2 ltT a b) a b

-- Piecewise metadata. Value plus a bound on every contained right spine,
-- its digit threshold, fresh caps F,H,U,B, and optional child descriptions.
val, width, magnitude, dt, costDigits, caps, fcap, hcap, unionCap, backbone, kids :: E -> E
val = Fs
width = Fs . Sn
magnitude = Fs . width
dt = Sn . width
costDigits = Fs . dt
caps = Fs . Sn . Sn
fcap = Fs . Fs . caps
hcap = Sn . Fs . caps
unionCap = Fs . Sn . caps
backbone = Sn . Sn . caps
kids = Sn . Sn . Sn

node :: E -> E -> E -> E -> E -> E -> E -> E
node v w f h u b children = v :& (w :& (((f :& h) :& (u :& b)) :& children))

empty :: E
empty = node Z (Z :& (Z :& oneE)) Z Z Z Z Z

-- (digits, threshold), with m < threshold = 2^digits.
bump :: E -> E -> E
bump m d = IfZ (ap2 ltT m (Sn d))
  (sucE (Fs d) :& plus (Sn d) (Sn d)) d

initialWidth :: Term
initialWidth = lam $ \m -> do
  let d = V "d"
  pure (m :& Loop m (Z :& oneE) ("d",IfZ (ap2 ltT m (Sn d))
          (oneE :& bump m d) (Z :& d)))

pairWidth :: Term
pairWidth = lam $ \x -> do
  let a = Fs x; b = Sn x
  m <- share (hi (magnitude a) (sucE (magnitude b)))
  d <- share (IfZ (ap2 ltT (Sn (dt a)) (Sn (dt b))) (dt a) (dt b))
  pure (m :& bump m d)

-- Zero denotes no positive numeral. Prefix recognizes 1 and 2, ruling out a
-- nonzero first or second head. For longer candidates use the width bound.
price :: E -> E -> E
price v d = IfZ v Z (IfZ (Fs v)
  (IfZ (Sn v) oneE (IfZ (Fs (Sn v)) (IfZ (Sn (Sn v)) (sucE oneE) d) Z)) Z)

-- (description, allocation). In the ambiguous case cover both possible
-- representations. A compressed list has zero element union.
make :: Term
make = lam $ \x -> do
  let a = Fs (Sn x); b = Sn (Sn x)
  w <- share (Ap pairWidth (a :& b))
  v <- share (val a :& val b)
  k <- share (price v (Fs (Sn w)))
  ordinary <- share (sucE (lo (Fs x) (plus (fcap a) (fcap b))))
  f <- share (hi ordinary k)
  u <- share (lo (Sn f) (plus (fcap a) (unionCap b)))
  h <- share (lo u (hi (fcap a) (hcap b)))
  b' <- share (lo f (hi (sucE (backbone b)) k))
  pure (node v w f h u b' (a :& b) :& hi oneE k)

firstD :: Term
firstD = lam $ \x -> do
  let v = Fs (val x); n = hcap x
  pure (IfZ v empty (IfZ (kids x) (node v (width x) n n n n Z) (Fs (kids x))))

-- Taking a numeral tail may create a fresh cell even when the original
-- right child was inherited. Restore the logical child, then cover that
-- possible new root in both F and B. The numeral has no nonzero heads.
splitD :: Term
splitD = lam $ \x -> do
  v <- share (Sn (val x))
  ifz v (pure (empty :& Z)) $ do
    let b = Sn (backbone x)
    f <- share (lo (Sn (fcap x)) (plus b (unionCap x)))
    u <- share (lo (Sn f) (unionCap x))
    r <- share (IfZ (kids x) (node v (width x) f (lo u (hcap x)) u b Z) (Sn (kids x)))
    k <- share (IfZ (Fs (val x)) (price v (costDigits r)) Z)
    let update = node v (width r) (hi k (fcap r)) (hcap r) (unionCap r)
                      (hi k (backbone r)) (kids r)
    pure (IfZ k r update :& k)

trimD :: Maybe (Term,Term) -> Term
trimD fields = lam $ \x -> do
  let children = case fields of
        Nothing -> Z
        Just (a,b) -> IfZ (kids x) Z
          (Ap a (Fs (kids x)) :& Ap b (Sn (kids x)))
  pure (val x :& (width x :& (caps x :& children)))

-- Compile a static provenance plan. Splits here are queries on the
-- predictor, and do not charge the predicted program.
groupCap :: D.Plan -> Term
groupCap (D.Plan arity pinned) = lam (goField 1)
  where
    field i = if Set.member i pinned then fcap else unionCap
    goField i x
      | i == arity = pure (field i x)
      | otherwise = do
          r <- share (Fs (Ap splitD x))
          rest <- goField (i+1) r
          pure (plus (field i (Ap firstD x)) rest)

-- walk returns (refined description, extra storage outside the group).
-- Missing tuple detail uses the original cap as a safe extra.
refineD :: D.Plan -> Term
refineD (D.Plan arity pinned) = lam $ \arg -> do
  let limit = Fs arg
      field i x
        | Set.member i pinned = pure (x :& Z)
        | otherwise = do
            u <- share (lo limit (unionCap x))
            f <- share (lo (fcap x) (plus u (backbone x)))
            pure (node (val x) (width x) f (lo u (hcap x)) u (backbone x) (kids x)
                  :& backbone x)
      walk i x
        | i == arity = field i x
        | otherwise = ifz (kids x) (pure (x :& fcap x)) $ do
            l <- share =<< field i (Fs (kids x))
            r <- share =<< walk (i+1) (Sn (kids x))
            extra <- share (sucE (plus (Sn l) (Sn r)))
            -- A zero left field allows compression. The ordinary tuple
            -- formula cannot price a newly allocated numeral, so skip it.
            let f = lo (fcap x) (plus extra limit)
                y = node (val x) (width x) f (hcap x) (unionCap x) (backbone x) (Fs l :& Fs r)
            pure (IfZ (Fs (val x)) (x :& fcap x) (y :& extra))
  Fs <$> walk 1 (Sn arg)

-- Run = (result,(time,(peak,allocation))). Peak excludes outer frames.
report :: E -> E -> E -> E -> E
report v t p a = v :& (t :& (p :& a))

time, peak, alloc :: E -> E
time = Fs . Sn
peak = Fs . Sn . Sn
alloc = Sn . Sn . Sn

-- A spine consists of ordinary pairs followed by a possibly empty numeral.
-- The last nonzero head ends the ordinary prefix. Track its position without
-- inspecting representation tags. Return (length,(pair count,physical work)).
spineInfo :: Term
spineInfo = lam $ \v -> do
  let s = V "spine"
      next = sucE (Fs (Sn s))
      cells = IfZ (Fs (Fs s)) (Sn (Sn s)) next
      step = oneE :& (Sn (Fs s) :& (next :& cells))
  r <- share (Sn (Loop v (v :& (Z :& Z)) ("spine",step)))
  let n = Fs r; pairs = Sn r
  pure (n :& (pairs :& plus pairs (bitCount (ap2 monusT n pairs))))

bitCount :: E -> E
bitCount = Fs . Sn . Ap initialWidth

-- Mirror primCV. Reading the two arguments is free, even for compressed
-- input. Dropping exactly the ordinary prefix reuses the terminal numeral.
intrinsic :: Prim -> Term
intrinsic p = lam $ \x -> do
  result <- share (Ap (primTerm p) (val x))
  a <- share (Ap firstD x)
  let finish w f k work = do
        size <- share k
        live <- share (IfZ result Z (plus f size))
        let desc = node result w live live live live Z
        pure (report desc (sucE (plus work size)) (hi (fcap x) live) size)
      numeral work = do
        w <- share (Ap initialWidth result)
        finish w Z (Fs (Sn w)) work
  b <- share (Ap spineInfo (Sn (val x)))
  let lb = Fs b; wb = Sn (Sn b)
  info <- share (Ap spineInfo (val a))
  let la = Fs info; pairs = Fs (Sn info); wa = Sn (Sn info)
      productWork = ap2 mulT (hi oneE wa) wb
      -- For a positive drop past the prefix, the remaining numeral is new.
      tailSize k = IfZ (ap2 ltT pairs k) Z (bitCount (ap2 monusT la k))
      dropped k extra work = do
        let retained = IfZ (ap2 ltT pairs k) (fcap a) Z
        finish (width x) retained (plus extra (tailSize k)) (plus work (lo pairs k))
  case p of
    PAdd -> ifz lb (pure (report a oneE (fcap x) Z)) $
      ifz pairs (numeral wb) $ do
        w <- share (Ap initialWidth (plus (magnitude a) lb))
        finish w (fcap a) lb wb
    PMonus -> dropped lb Z wb
    PMul -> numeral productWork
    PLt -> numeral (lo wa wb)
    PEq -> numeral (lo wa wb)
    PDivmod -> ifz (Fs result)
      (do -- A zero quotient returns (0,a), possibly a compressed numeral.
          w <- share (Ap initialWidth (sucE (magnitude a)))
          finish w (IfZ pairs Z (fcap a)) (IfZ pairs (bitCount (sucE la)) oneE) (lo wa wb))
      (do let q = Fs result
          k <- share (ap2 mulT q lb)
          -- The nonzero quotient forces an ordinary outer pair. The
          -- remainder spine is strictly shorter than the dividend.
          dropped k (sucE (bitCount q)) productWork)

-- Two successive shares leave (second report,(first report,input)).
-- Keep the fixed accounting code separate from the two variable calls.
pairReport :: Term
pairReport = lam $ \env -> do
  let b = Fs env; a = Fs (Sn env); x = Sn (Sn env)
  tot <- share (plus (alloc a) (alloc b))
  available <- share (plus (fcap x) tot)
  z <- share (Ap make (available :& (Fs a :& Fs b)))
  p <- share (plus (fcap x) (lo (peak a) (alloc a)))
  q <- share (lo available (plus (fcap (Fs a)) (peak b)))
  pure (report (Fs z) (plus (plus (time a) (time b)) (Sn z))
               (hi (hi p q) (fcap (Fs z))) (plus tot (Sn z)))

sequenceReport :: Term
sequenceReport = lam $ \env -> do
  let b = Fs env; a = Fs (Sn env)
  pure (report (Fs b) (plus (time a) (time b)) (hi (peak a) (peak b))
               (plus (alloc a) (alloc b)))

-- Accounting for one trip, including the empty fuel and early exit paths.
repeatStep :: Term -> Maybe D.Plan -> Term -> Term
repeatStep bodyTerm plan trimState = lam $ \arg -> do
  let prev = Fs arg; cur = Fs prev
  n <- share (Ap firstD cur)
  s <- share (Ap splitD cur)
  t <- share (plus (sucE (time prev)) (Sn s))
  a <- share (plus (alloc prev) (Sn s))
  p <- share (hi (peak prev) (plus (fcap n) (fcap (Fs s))))
  ifz (val n) (pure (Z :& report (Fs s) t p a)) $ do
    body <- share (Ap bodyTerm (Fs s))
    next <- share (Ap splitD (Fs body))
    u <- share (case plan of
      Nothing -> Fs next
      Just proof -> Ap (refineD proof) (Sn arg :& Fs next))
    t' <- share (plus t (plus (time body) (Sn next)))
    a' <- share (plus a (plus (alloc body) (Sn next)))
    p' <- share (hi p (plus (fcap n) (hi (peak body) (fcap u))))
    ifz (Fs (val (Fs body))) (pure (Z :& report u t' p' a')) $ do
      b <- share (Ap splitD n)
      available <- share (plus (fcap cur) (plus (Sn s) (plus (alloc body) (plus (Sn next) (Sn b)))))
      z <- share (Ap make (available :& (Fs b :& u)))
      t'' <- share (plus t' (plus (hi oneE (Sn b)) (Sn z)))
      a'' <- share (plus a' (plus (Sn b) (Sn z)))
      p'' <- share (hi p' (hi (plus (fcap (Fs b)) (fcap u)) (fcap (Fs z))))
      pure (oneE :& report (Ap trimState (Fs z)) t'' p'' a'')

sndReport :: Term
sndReport = lam $ \x -> do
  r <- share (Ap splitD x)
  pure (report (Fs r) (hi oneE (Sn r)) (hi (fcap x) (fcap (Fs r))) (Sn r))

-- A share compiles to Pair rhs Id. Extract only runs of these bindings
-- from a sample trip. The interpreter checks the entire compiled run
-- before using it, so a different layout simply misses the shortcut.
repeatBlocks :: [Term]
repeatBlocks =
  let (entry,afterTest) = bindings (repeatStep Id Nothing (trimD Nothing))
      (active,afterFlag) = bindings afterTest
      (rebuild,_) = bindings afterFlag
      -- Two spines with a shared element budget are common in maps.
      -- For any other refinement, match only the common accounting
      -- after the body, result split and refinement bindings.
      twoSpines = Just (D.Plan 2 Set.empty)
      (_,afterTest') = bindings (repeatStep Id twoSpines (trimD Nothing))
      (refined,_) = bindings afterTest'
  in map comps [entry,drop 1 active,drop 1 refined,drop 3 active,rebuild]
  where
    bindings t = case span binding (chain t) of
      (xs,[IfZero _ _ more]) -> (xs,more)
      (xs,_) -> (xs,Id)
    binding (Pair _ Id) = True
    binding _ = False

-- Intern execution plans bottom up. Equal plans share their *syntax*,
-- including the loop analysis, while each call still charges its cost.
-- Key on child IDs so lookup never compares whole subtrees.
data PlanKey = Primitive Prim | Sequence [Int] | Constant | First | Second
             | Both Int Int | Trip Int | TrimLeaf | TrimFork Int Int
  deriving (Eq,Ord)

translate :: Model -> Term -> Term
translate model t = shareTerm $ snd (evalState (tr (compile (model == Digits) t)) M.empty)
  where
    sharePlan key = build key . pure
    build key action = do
      table <- get
      case M.lookup key table of
        Just cached -> pure cached
        Nothing -> do
          term <- action
          table' <- get
          let entry = (M.size table',term)
          put $! M.insert key entry table'
          pure entry
    tr (KPrim p) = sharePlan (Primitive p) (intrinsic p)
    tr (KSeq []) = sharePlan (Sequence []) (lam $ \x -> pure (report x Z (fcap x) Z))
    tr (KSeq cs) = do
      parts <- mapM tr cs
      sharePlan (Sequence (map fst parts)) (foldr1 sequenceD (map snd parts))
    tr KZero = sharePlan Constant (lam $ \x -> pure (report empty oneE (fcap x) Z))
    tr KFst = sharePlan First (lam $ \x -> pure (report (Ap firstD x) oneE (fcap x) Z))
    tr KSnd = sharePlan Second sndReport
    tr (KPair f g) = do
      (i,a) <- tr f
      (j,b) <- tr g
      sharePlan (Both i j) (Pair a Id >>> Pair (Snd >>> b) Id >>> pairReport)
    tr (KRepeat h) = do
      (i,body) <- tr h
      build (Trip i) $ do
        (_,trimState) <- trim (D.codeMask h)
        pure (loop h body trimState)
    trim D.Leaf = sharePlan TrimLeaf (trimD Nothing)
    trim (D.Fork l r) = do
      (i,a) <- trim l
      (j,b) <- trim r
      sharePlan (TrimFork i j) (trimD (Just (a,b)))
    loop h body trimState = lam $ \x -> do
      let plan = D.inferGroup (model == Digits) h
          limit = case plan of
            Nothing -> Z
            Just p -> Ap (groupCap p) (Fs (Ap splitD x))
          -- One extra fuel node accounts for the final test.
          step = repeatStep body plan trimState
      c <- share limit
      pure (Loop (sucE (Fs (val x))) (report x Z (fcap x) Z)
                 ("prev",Ap step (V "prev" :& c)))

    sequenceD f g = Pair f Id >>> Pair (Fst >>> Fst >>> g) Id >>> sequenceReport

-- | Compressed storage with sharing unfolded (8.9). Input is (fuel,value).
-- Each transition counts one nonempty physical occurrence. L logical nodes
-- suffice, even when every occurrence is a separate cell.
initialSpace :: Term
initialSpace = lam $ \x -> do
  let start = Z :& ((Sn x :& Z) :& Z)
  pure (Fs (Loop (Fs x) start ("s",Ap visit (V "s"))))
  where
    -- An entry (v,p) records a known ordinary prefix of p pairs. Once
    -- exhausted, examine the suffix afresh. Skip zero children entirely.
    visit = lam $ \s -> do
      let total = Fs s; stack = Sn s
          v = Fs (Fs stack); p = Sn (Fs stack); rest = Sn stack
          push a n todo = IfZ a todo ((a :& n) :& todo)
          finish r todo = do
            q <- share todo
            pure (q :& (r :& q))
          pair n = finish (sucE total) (push (Fs v) Z (push (Sn v) n rest))
      -- A nonzero head proves an ordinary pair. On a zero head, scan
      -- once for the last nonzero head, then carry the remaining prefix.
      ifz p
        (ifz (Fs v)
          (do info <- share (Ap spineInfo v)
              let count = Fs (Sn info)
              ifz count (finish (plus total (Sn (Sn info))) rest) (pair (Sn count)))
          (pair Z))
        (pair (Sn p))

-- The annotated boundary is inherited, including its size numerals.
wrapper :: Model -> Term -> Term
wrapper model t = lam $ \x -> do
  -- Node count of the entire boundary bounds all its spines.
  n <- share (plus (Fs (Fs x)) (Sn (Fs x)))
  logical <- share (sucE (sucE (sucE (plus n n))))
  w <- share (Ap initialWidth logical)
  initial <- share (Ap initialSpace (logical :& x))
  account model t x w initial

-- | The same computation with the initial width supplied by the caller
-- and the inherited reserve factored out. Used for symbolic analysis.
localReport :: Model -> Term -> Term
localReport model t = lam $ \x -> account model t (Fs x) (Sn x) Z

account :: Model -> Term -> E -> E -> E -> G E
account model t x w initial = do
  r <- share (Ap (translate model t) (node x w Z Z Z Z Z))
  pure (val (Fs r) :& ((time r :& plus initial (lo (peak r) (alloc r))) :& (peak r :& alloc r)))

costTerm :: Model -> Term -> Term
costTerm model t = wrapper model t >>> Snd >>> Fst

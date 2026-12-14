-- Generate a closed core predictor for a scheduled arena plan.
-- All dynamic inputs, including logical sizes, come from the step boundary.
module BlockPrediction (Stage(..),staging,Mode(..),generate,accounting,limbs,widthModes,widthTerm,withWidth,survey,taggedSurvey,headSurvey,quickSurvey,frontSurvey,suffixNodes,both,oneSide,prefixSide,headGap) where

import qualified Backend.Arena.ArithmeticRule as Rule
import qualified SurveyDemand as SD
import CutPlacement (shareCuts)
import StatePlacement (trimState)
import qualified Data.Set as S
import BranchPlacement (localize,pruneFields)
import qualified JoinPlan as J
import qualified Backend.Arena.Graph as G
import qualified Backend.Arena.Roots as R
import Control.Monad (foldM)
import PlanBuild
import Backend.Arena.Machine (Stage(..))
import Core.CostProgram (spineInfo)
import Core.Library
import Core.Term (Term(Id,Pair,Repeat),chain,comps)
import Data.List (stripPrefix)
import qualified Data.IntMap.Strict as M
import qualified Data.IntSet as I
import Numeric.Natural
import qualified SiteWindowRule as Site
import qualified SumWindowRule as W

data Mode = Frame | Fused | Compact | Fair | Exact | Bound | Separate | Joint
          | Guarded | Cached | Final | Selective | Heads Int | Planned
          | Shared | Local | Trim | Direct | Scoped | Pruned
          | Common | Carry | Hybrid | Ready | FullFuel | DeferredFuel | IncrementalFuel | WindowFuel
          | TrimState | ChildState | LeanState | BuiltState | BoundCut | StrictCut
          | PairSurvey | EagerSurvey | TailSurvey | BranchSurvey | RightFirst
          | LiveSurvey | ArmSurvey | StorageSurvey | ArmTail | GuardTail
          | RightOnly | LeftDelta | EarlyRight | EarlyLeft | ShortSide
          | CountLeft | PrefixLeft | NumericTail
          | RelayState | RelayNested | RelayReady | RelaySplit | RelayBuilt | RelayLean
          | CellHeads | LoopHeads | ScanHeads | HybridHeads | QuickHeads | LagFuel | LinkFuel
          | LargerHeads | MaxHeads | SumHeads | FreeHeads
          | ByteWidth | Word16Width | GuardWidth | SquareWidth deriving (Eq,Show)

plus,minus,times,high :: E -> E -> E
plus = ap2 addT
minus = ap2 monusT
times = ap2 mulT
high a b = plus b (minus a b)

-- Build large configuration constants without a unary literal.
constant :: Natural -> G E
constant n | n < 4 = pure (natE n)
constant n = do
  x <- constant (n `div` 2)
  share ((if odd n then sucE else id) (plus x x))

-- Count bits by division, stopping as soon as the quotient is zero.
-- Values with fewer than 64 bits are immediate, including zero.
limbs :: Term
limbs = lam $ \n -> do
  word <- constant 64
  let s = V "bits"
      q = Fs (ap2 divmodT (Fs s) (natE 2))
      body = Let "q" q (V "q" :& (V "q" :& sucE (Sn s)))
  ifz (ap2 ltT n word)
    (do bits <- share (Sn (Loop n (n :& Z) ("bits",body)))
        pure (IfZ (ap2 ltT bits word)
              (sucE (Fs (ap2 divmodT (Sn bits) word))) Z))
    (pure Z)

widthModes :: [Mode]
widthModes = [ByteWidth,Word16Width,GuardWidth,SquareWidth]

-- Drop 64 bits per trip without constructing a limb-sized constant.
-- The top chunk of the first group distinguishes an immediate from
-- a one-limb value. Every subsequent nonempty group contributes one.
widthTerm :: Mode -> Term
widthTerm style
  | style `notElem` widthModes = limbs
  | style == SquareWidth = lam $ \n -> do
      sixteen <- share (times (natE 4) (natE 4))
      byte <- share (times sixteen sixteen)
      ifz (ap2 ltT n byte) (count byte n) (pure Z)
  | otherwise = lam $ \n -> do
      word <- constant 64
      guardSize <- if style == GuardWidth then share (times word word) else pure word
      let measure = share (times word (natE 4)) >>= flip count n
      ifz (ap2 ltT n guardSize) measure (pure Z)
  where
    count byte n = do
      -- Halving 65536 by repeated subtraction is expensive without
      -- intrinsics. Halve 256 instead, then scale the result.
      halfByte <- share (Fs (ap2 divmodT byte (natE 2)))
      half <- if style == ByteWidth then pure halfByte else share (times halfByte byte)
      radix <- if style == ByteWidth then pure byte else share (plus half half)
      let groups = if style == ByteWidth then 8 else 4
          divide v = Fs (ap2 divmodT v radix)
          s = V "chunks"
          used = Sn s
      body <- reset $ do
        top <- share (iterate divide (Fs s) !! (groups-1))
        q <- share (divide top)
        let first = IfZ (ap2 ltT top half) oneE Z
        pure (q :& q :& IfZ used first (sucE used))
      pure (Sn (Loop n (n :& Z) ("chunks",body)))

-- Apply the experiment to every closed width call, including those
-- embedded in survey helpers. Composition is right-associated, so a
-- call followed by more code is a contiguous segment of a chain.
withWidth :: Mode -> Term -> Term
withWidth style
  | style `elem` widthModes = rewrite
  | otherwise = id
  where
    patternTerms = chain limbs
    replacement = widthTerm style
    rewrite = comps . walk . chain
    walk [] = []
    walk xs | Just rest <- stripPrefix patternTerms xs = replacement : walk rest
    walk (Pair a b:xs) = Pair (rewrite a) (rewrite b) : walk xs
    walk (Repeat a:xs) = Repeat (rewrite a) : walk xs
    walk (t:xs) = t : walk xs

-- For an unknown tree, visit each ordinary pair once and count each
-- compressed terminal numeral once. The stack never contains zero.
-- The supplied upper bound on logical nodes suffices even without sharing.
storage :: Term
storage = lam $ \x -> do
  let v = Sn x
      s = V "todo"
      pending = Sn s
      item = Fs pending
      rest = Sn pending
      push t r = IfZ t r (t :& r)
      finish n stack = do
        z <- share stack
        pure (z :& (n :& z))
      split = finish (sucE (Fs s)) (push (Fs item) (push (Sn item) rest))
  body <- reset $ ifz (Fs item)
    (ifz (Fs (Sn (Ap spineInfo item)))
        (finish (plus (Fs s) (Ap limbs item)) rest) split)
    split
  pure (IfZ v Z (Fs (Loop (Fs x) (Z :& (v :& Z)) ("todo",body))))

-- len counts the whole right spine. pref counts its ordinary pairs.
-- fuel bounds logical node count for future subtree scans. A constructed
-- pair also retains its exact child descriptions at generation time.
data D = D { val :: E, len :: E, pref :: E, cells :: E, fuel :: E,
             children :: (Maybe D,Maybe D), cachedTail :: Maybe E, path :: Maybe Path,
             headRemainder :: Maybe E }

zero :: D
zero = D Z Z Z Z Z (Nothing,Nothing) Nothing Nothing Nothing

root,numberCells :: D -> E
root x = IfZ (pref x) (cells x) oneE
numberCells x | Just trail <- path x = pathWidth trail
numberCells x = IfZ (pref x) (cells x) Z

number :: E -> G D
number v = do
  n <- share v
  k <- share (Ap limbs n)
  pure (D n n Z k n (Nothing,Nothing) Nothing Nothing Nothing)

describe :: E -> E -> E -> E -> G D
describe v n p bound = do
  x <- share v
  l <- share n
  k <- share p
  b <- share bound
  size <- share (IfZ k (Ap limbs x) (Ap storage (b :& x)))
  pure (D x l k size b (Nothing,Nothing) Nothing Nothing Nothing)

-- A boundary tree with as many spine links as nodes has only zero
-- heads. Multiplying by one computes spine length on arbitrary trees.
initial :: E -> E -> G D
initial v n = do
  x <- share v
  l <- share (times oneE x)
  describe x l (IfZ (minus n l) Z (Fs (Sn (Ap spineInfo x)))) n

-- Input (exact nodes, spine length, value). Output (prefix, storage).
-- The gap counts nodes outside all discovered spines. Each nonzero
-- head exposes a new spine. Once the gap is zero all pending spines
-- consist entirely of zero heads, including any deferred zero run.
survey :: Term
survey = surveyWith False

taggedSurvey :: Term
taggedSurvey = surveyWith True

-- Optionally record whether any non-root spine has a nonzero head.
surveyWith :: Bool -> Term
surveyWith tagged = lam $ \x -> do
  let s = V "survey"
      gap = Fs s
      prefix = Fs (Sn s)
      acc = Fs (Sn (Sn s))
      total = if tagged then Fs acc else acc
      nested = Sn acc
      now = Fs (Sn (Sn (Sn s)))
      later = Sn (Sn (Sn (Sn s)))
      item = Fs now
      rest = Sn now
      top = Fs item
      zeros = Fs (Sn item)
      v = Sn (Sn item)
      h = Fs v
      t = Sn v
      -- Reverse traversal order each round by exchanging stacks.
      -- Every visit consumes at least one logical node, even when
      -- finishing a whole suffix. Never enqueue an empty spine.
      finish g p value stack = do
        let n = if tagged then value :& IfZ top (IfZ h nested oneE) nested else value
        z <- share stack
        let a = IfZ rest z rest
            b = IfZ rest Z z
        pure (a :& (g :& p :& n :& a :& b))
      numeric = finish gap prefix (plus total (Ap limbs (plus zeros v))) later
      defer = finish gap prefix total ((top :& sucE zeros :& t) :& later)
      expose = do
        k <- share (sucE zeros)
        let more = IfZ t later ((top :& Z :& t) :& later)
        finish (minus gap (times oneE h)) (IfZ top prefix (plus prefix k))
          (plus total k) ((Z :& Z :& h) :& more)
      endRun = finish gap prefix (plus total (Ap limbs (sucE zeros))) later
      start = minus (Fs x) (Fs (Sn x))
      rootItem = oneE :& Z :& Sn (Sn x)
  body <- reset (ifz gap numeric (ifz h (ifz t endRun defer) expose))
  r <- share (Loop (Fs x) (start :& Z :& (if tagged then Z :& Z else Z) :& (rootItem :& Z) :& Z) ("survey",body))
  pure (Fs (Sn r) :& Fs (Sn (Sn r)))

-- A bounded vector of independent storage totals. A missing suffix
-- represents all zeros, since both projections of zero return zero.
addAt :: Int -> E -> E -> E -> E
addAt n _ _ totals | n <= 0 = totals
addAt n i delta totals = IfZ i
  (plus (Fs totals) delta :& Sn totals)
  (Fs totals :& addAt (n-1) (Sn i) delta (Sn totals))

-- Same fair traversal as survey, with an owner on each pending spine.
-- Zero denotes the root, one denotes an untracked head, and i+2 denotes
-- the zero-based head i. Descendants inherit the owner unchanged.
-- Return (prefix, storage, nested flag, head storage totals).
headSurvey :: Int -> Term
headSurvey limit = lam $ \x -> do
  let s = V "heads"
      gap = Fs s
      prefix = Fs (Sn s)
      acc = Fs (Sn (Sn s))
      total = Fs acc
      nested = Fs (Sn acc)
      totals = Sn (Sn acc)
      now = Fs (Sn (Sn (Sn s)))
      later = Sn (Sn (Sn (Sn s)))
      item = Fs now
      rest = Sn now
      owner = Fs item
      zeros = Fs (Sn item)
      v = Sn (Sn item)
      h = Fs v
      t = Sn v
      finish g p info stack = do
        z <- share stack
        let a = IfZ rest z rest
        pure (a :& g :& p :& info :& a :& IfZ rest Z z)
      charge amount flag = do
        d <- share amount
        let updated = IfZ (Sn owner) totals
              (IfZ d totals (addAt limit (Sn (Sn owner)) d totals))
        pure (plus total d :& flag :& updated)
      numeric y = do
        info <- charge (Ap limbs y) nested
        finish gap prefix info later
      defer = finish gap prefix acc ((owner :& sucE zeros :& t) :& later)
      expose = do
        k <- share (sucE zeros)
        pos <- share (IfZ owner (plus prefix k) prefix)
        let more = IfZ t later ((owner :& Z :& t) :& later)
            index = IfZ (minus pos (natE (fromIntegral limit))) (sucE pos) oneE
            child = IfZ owner index owner
        info <- charge k (IfZ owner nested oneE)
        finish (minus gap (times oneE h)) pos info ((child :& Z :& h) :& more)
      start = minus (Fs x) (Fs (Sn x))
      rootItem = Z :& Z :& Sn (Sn x)
  body <- reset (ifz gap (numeric (plus zeros v)) (ifz h (ifz t (numeric (sucE zeros)) defer) expose))
  r <- share (Loop (Fs x) (start :& Z :& Z :& (rootItem :& Z) :& Z) ("heads",body))
  pure (Fs (Sn r) :& Fs (Sn (Sn r)))

surveyed :: E -> E -> G D
surveyed v n = do
  x <- share v
  l <- share (times oneE x)
  info <- share (IfZ (minus n l) (Z :& Ap limbs x) (Ap survey (n :& l :& x)))
  pure (D x l (Fs info) (Sn info) n (Nothing,Nothing) Nothing Nothing Nothing)

pair :: D -> D -> G D
pair a b = do
  x <- share (val a :& val b)
  l <- share (sucE (len b))
  p <- share (IfZ (val a) (IfZ (pref b) Z (sucE (pref b))) (sucE (pref b)))
  size <- share (IfZ p (Ap limbs x) (sucE (plus (cells a) (cells b))))
  bound <- share (sucE (plus (fuel a) (fuel b)))
  pure (D x l p size bound (Just a,Just b) Nothing Nothing Nothing)

-- Count nodes after dropping k links. The tag is zero for excluded
-- spines, one for included spines and k+1 for a pending cut. Charge
-- each newly exposed spine to the suffix iff its parent link survives.
suffixNodes :: Term
suffixNodes = lam $ \x -> do
  let n = Fs x
      l = Fs (Sn x)
      k = Fs (Sn (Sn x))
      v = Sn (Sn (Sn x))
      s = V "cut"
      gap = Fs s
      count = Fs (Sn s)
      now = Fs (Sn (Sn s))
      later = Sn (Sn (Sn s))
      tag = Fs (Fs now)
      item = Sn (Fs now)
      rest = Sn now
      h = Fs item
      t = Sn item
  body <- reset $ do
    width <- share (times oneE h)
    g <- share (minus gap width)
    keep <- share (IfZ (Sn tag) tag Z)
    let next = IfZ (Sn tag) tag (Sn tag)
        total = IfZ keep count (plus count width)
    tails <- share (IfZ t later ((next :& t) :& later))
    stack <- share (IfZ h tails ((keep :& h) :& tails))
    pure (g :& g :& total :& IfZ rest stack rest :& IfZ rest Z stack)
  let start = minus n l :& minus l k :& ((sucE k :& v) :& Z) :& Z
  pure (IfZ (minus n l) (minus l k) (Fs (Sn (Loop n start ("cut",body)))))

-- Exact and its variants maintain fuel equal to the node count at every operation.
-- A suffix past the last nonzero head needs no tree traversal.
remaining :: D -> E -> E
remaining x k = IfZ k (fuel x) (IfZ (minus (pref x) k) (minus (len x) k)
  (Ap suffixNodes (fuel x :& len x :& k :& val x)))

-- Survey both children with a single gap. Each pending spine carries
-- a side and a flag indicating the main spine of that child. Summing
-- discovered lengths on the left suffices to recover both node counts.
-- Input (nodes below root, left length, right length, original value).
-- Output (left nodes, (left prefix, storage), (right prefix, storage)).
both :: Term
both = lam $ \x -> do
  let n = Fs x
      a = Fs (Sn x)
      b = Fs (Sn (Sn x))
      v = Sn (Sn (Sn x))
      s = V "both"
      gap = Fs s
      count = Fs (Sn s)
      l = Fs (Sn (Sn s))
      r = Fs (Sn (Sn (Sn s)))
      now = Fs (Sn (Sn (Sn (Sn s))))
      later = Sn (Sn (Sn (Sn (Sn s))))
      item = Fs now
      rest = Sn now
      rightSide = Fs item
      top = Fs (Sn item)
      zeros = Fs (Sn (Sn item))
      u = Sn (Sn (Sn item))
      h = Fs u
      t = Sn u
      push side main y z = IfZ y z ((side :& main :& Z :& y) :& z)
      finish g c new stack = do
        z <- share stack
        let current = IfZ rest z rest
            next = IfZ rest Z z
        pure (current :& g :& c :& IfZ rightSide new l :& IfZ rightSide r new :& current :& next)
  body <- reset $ do
    old <- share (IfZ rightSide l r)
    let save p k = share (p :& plus (Sn old) k)
        numeric y = do
          new <- save (Fs old) (Ap limbs y)
          finish gap count new later
        defer = finish gap count old ((rightSide :& top :& sucE zeros :& t) :& later)
        expose = do
          k <- share (sucE zeros)
          width <- share (times oneE h)
          new <- save (IfZ top (Fs old) (plus (Fs old) k)) k
          let tails = push rightSide top t later
          finish (minus gap width) (IfZ rightSide (plus count width) count) new
            ((rightSide :& Z :& Z :& h) :& tails)
    ifz gap (numeric (plus zeros u)) (ifz h (ifz t (numeric (sucE zeros)) defer) expose)
  let stack = push Z oneE (Fs v) (push oneE oneE (Sn v) Z)
      empty = Z :& Z
      start = minus n (plus a b) :& a :& empty :& empty :& stack :& Z
  result <- share (Sn (Loop n start ("both",body)))
  pure (Fs result :& Fs (Sn result) :& Fs (Sn (Sn result)))

-- Input (combined nodes, selected length, other length, selected, other).
-- Return just the selected subtree's (nodes,storage). Both sides
-- contribute to the gap. A zero tag excludes a spine from accounting;
-- a positive tag is one plus its deferred run of zero heads.
oneSide :: Bool -> Term
oneSide = sideSurvey False

-- With prefix tracking, the selected root spine has a separate flag.
-- Return (nodes,storage,prefix) and retain the same fair scheduling.
prefixSide :: Term
prefixSide = sideSurvey True True

sideSurvey :: Bool -> Bool -> Term
sideSurvey track stopEarly = lam $ \x -> do
  let n = Fs x
      a = Fs (Sn x)
      b = Fs (Sn (Sn x))
      values = Sn (Sn (Sn x))
      s = V "side"
      gap = Fs s
      count = Fs (Sn s)
      totals = Fs (Sn (Sn s))
      size = if track then Fs totals else totals
      prefix = Sn totals
      pack k p = if track then k :& p else k
      mark top run = if track then top :& run else run
      run = if track then Sn tag else tag
      advance = if track then IfZ (Fs tag) prefix (plus prefix run) else Z
      now = Fs (Sn (Sn (Sn s)))
      lastFields = Sn (Sn (Sn (Sn s)))
      later = if stopEarly then Fs lastFields else lastFields
      pending = Sn lastFields
      fields stack live = if stopEarly then stack :& live else stack
      tag = Fs (Fs now)
      v = Sn (Fs now)
      rest = Sn now
      h = Fs v
      t = Sn v
      push mark y z = IfZ y z ((mark :& y) :& z)
      finish g c k live stack = do
        z <- share stack
        let current = IfZ rest z rest
        -- One selected spine splits into two only when both
        -- children are nonempty. The other side never changes live.
        remainingSpines <- if stopEarly then share live else pure current
        pure (remainingSpines :& g :& c :& k :& current :& fields (IfZ rest Z z) remainingSpines)
      numeric y = finish gap count (pack (IfZ tag size (plus size (Ap limbs y))) prefix) (IfZ tag pending (Sn pending)) later
      defer = finish gap count totals pending (((IfZ tag Z (mark (Fs tag) (sucE run))) :& t) :& later)
      expose = do
        width <- share (times oneE h)
        keep <- share (IfZ tag Z oneE)
        let next = if track then IfZ tag Z (mark (Fs tag) oneE) else keep
            child = if track then IfZ tag Z (mark Z oneE) else keep
            more = push next t later
        finish (minus gap width) (IfZ tag count (plus count width))
          (pack (plus size run) advance) (IfZ tag pending (IfZ t pending (sucE pending))) ((child :& h) :& more)
      stack = push (mark oneE oneE) (Fs values) (push Z (Sn values) Z)
      start = minus n (plus a b) :& a :& pack Z Z :& stack :& fields Z oneE
  body <- reset (ifz gap (numeric (plus (Sn run) v)) (ifz h (ifz t (numeric run) defer) expose))
  ifz a (pure (Z :& pack Z Z)) $ do
    result <- share (Sn (Loop n start ("side",body)))
    pure (Fs result :& Fs (Sn result))

-- Removing a root link from a compressed number can change its
-- limb count. Only an ordinary parent costs one plus its children.
splitSeed :: Mode -> E -> E -> G D
splitSeed mode v n = do
  x <- share v
  l <- share (times oneE x)
  let total = Sn n
      missing = minus n l
      a = Fs x
      b = Sn x
  (first,second) <- if mode == Separate then do
      rn <- share (IfZ missing (Sn l) (Ap suffixNodes (n :& l :& oneE :& x)))
      (,) <$> surveyed a (minus total rn) <*> surveyed b rn
    else do
      al <- share (times oneE a)
      let bl = Sn l
          numbers = al :& (Z :& Ap limbs a) :& (Z :& Ap limbs b)
      info <- share (IfZ (minus missing al) numbers (Ap both (total :& al :& bl :& x)))
      let child y width k d = D y width (Fs d) (Sn d) k (Nothing,Nothing) Nothing Nothing Nothing
      pure (child a al (Fs info) (Fs (Sn info)),
            child b bl (minus total (Fs info)) (Sn (Sn info)))
  p <- share (IfZ missing Z (sucE (pref second)))
  size <- share (IfZ missing (Ap limbs x) (sucE (plus (cells first) (cells second))))
  pure (D x l p size n (Just first,Just second) Nothing Nothing Nothing)

-- For a boundary subtraction with a known subtrahend source, retain
-- just the tail's (cells,nodes) on a one-link cut. Z marks a miss,
-- distinct from a valid entry (0,0) for the empty tail.
guardedSeed :: E -> E -> E -> G D
guardedSeed amount v n = do
  x <- share v
  l <- share (times oneE x)
  let pack d entry = pref d :& cells d :& entry
      full = do
        d <- splitSeed Joint x n
        case snd (children d) of
          Just t -> pure (pack d (cells t :& fuel t))
          Nothing -> error "split lost children"
      simple = do
        d <- surveyed x n
        pure (pack d Z)
  info <- ifz (ap2 eqT amount oneE) simple full >>= share
  pure (D x l (Fs info) (Fs (Sn info)) n (Nothing,Nothing) (Just (Sn (Sn info))) Nothing Nothing)

cachedDrop :: D -> E -> E -> E -> G D
cachedDrop x entry k suffix = do
  let pack d = cells d :& fuel d
      miss = do
        n <- share (remaining x k)
        pack <$> surveyed suffix n
  info <- ifz k (pure (pack x))
    (ifz (IfZ (ap2 eqT k oneE) Z entry) miss (pure entry)) >>= share
  pure (D suffix (minus (len x) k) (minus (pref x) k) (Fs info) (Sn info) (Nothing,Nothing) Nothing Nothing Nothing)

data Need = Chain Int | Always | WhenOne Int deriving Eq

-- Track boundary projections before the allocator reuses slots.
data Origin = TailOf Int Int | Seed Int | Joined Origin Origin | Other
demanded :: Bool -> Mode -> G.Graph -> M.IntMap Need
demanded incremental mode (G.Block ops _) = snd (foldl' visit (M.singleton 0 boundary,M.empty) ops)
  where
    tails = pathMode mode
    boundary = Joined Other (Joined (Seed 0) (Seed 1))
    child f (Joined a b) = f a b
    child _ _ = Other
    mark (Seed i) = M.insertWith merge i Always
    mark _ = id
    merge (Chain a) (Chain b) = Chain (max a b)
    merge c@(Chain _) _ = c
    merge _ c@(Chain _) = c
    merge u v = if u == v then u else Always
    visit (env,seen) (dst,G.Simple op) =
      let at i = env M.! i
          use y add = (M.insert dst y env,add seen)
      in case op of
        G.Const -> use Other id
        G.Cons i j -> use (Joined (at i) (at j)) id
        G.LeftOf i -> use (child const (at i)) (mark (at i))
        G.RightOf i -> case at i of
          Seed j | tails -> use (TailOf j 1) (mark (at i))
          TailOf j d -> use (TailOf j (d+1)) (M.insertWith merge j (Chain (d+1)))
          src -> use (child (flip const) src) (mark src)
        G.Apply p i ->
          let cut = case (if tails then Guarded else mode,p,at i) of
                (Guarded,PMonus,Joined (Seed a) (Seed b)) ->
                  M.insertWith merge a (WhenOne b)
                (Guarded,_,_) -> id
                _ | p `elem` [PMonus,PDivmod] -> mark (child const (at i))
                  | otherwise -> id
          in use Other (mark (at i) . cut)
    visit (env,seen) (dst,G.Choose _ (G.Block a _) (G.Block b _)) =
      let arm body = snd (foldl' visit (env,M.empty) body)
      in (M.insert dst Other env,M.unionsWith merge [seen,arm a,arm b])
    visit (env,seen) (dst,G.Loop f _ arg (G.Block body _)) =
      let request = case env M.! f of
            Seed j | incremental -> M.insertWith merge j (Chain 1) seen
            _ -> seen
          (_,needs) = foldl' visit (M.insert arg Other env,request) body
      in (M.insert dst Other env,needs)

exact :: Mode -> Bool
exact mode = mode `elem` [Exact,Bound] || splitMode mode

splitMode, pathMode :: Mode -> Bool
splitMode mode = mode `elem` [Separate,Joint,Guarded] || pathMode mode
pathMode (Heads _) = True
pathMode Planned = True
pathMode mode = mode `elem` [Final,Cached,Selective]

-- Preserve the earlier Exact translation as a control. A computed
-- node count otherwise occurs in both the guard and the survey input.
counted :: Mode -> E -> E -> G D
counted Exact x n = surveyed x n
counted _ x n = share n >>= surveyed x

-- Logical tail path, independent of physical slot reuse. A nonzero
-- nested flag means some head is itself an ordinary tree. Width is
-- zero for ordinary pairs and the limb count for compressed numerals.
data Path = Path { pathBase :: D, pathDepth :: Int, hasNested :: E,
                   pathWidth :: E, flatCells :: E, headCells :: E, headCapacity :: Int }

-- Speculate only on a prefix of nonzero, short numeric heads. Subtract
-- their spine lengths from the exact off-spine node count. Success
-- certifies every examined head and the remaining tail as numeric.
-- Quit at the first zero head (possibly an enormous compressed suffix).
quickSurvey :: Int -> Term
quickSurvey limit = lam $ \x -> do
  threshold <- constant 64
  let s = V "quick"
      gap = Fs s
      prefix = Fs (Sn s)
      v = Sn (Sn s)
      h = Fs v
      stop = pure (Z :& s)
      advance = do
        g <- share (minus gap h)
        pure (g :& g :& sucE prefix :& Sn v)
      l = Fs (Sn x)
      initialGap = minus (Fs x) l
  body <- reset (ifz h stop (ifz (Fs h) (ifz (ap2 ltT h threshold) stop advance) stop))
  result <- share (Loop l (initialGap :& Z :& Sn (Sn x)) ("quick",body))
  let p = Fs (Sn result)
      size = plus p (Ap limbs (Sn (Sn result)))
  pure (IfZ (Fs result) (p :& size :& Z :& Z) (Ap (headSurvey limit) x))

-- Boundary-only survey for tail loops. Unlike a projection path it
-- needs no vector of individual head charges. A hidden nested pair
-- leaves a positive gap, so speculative totals are never used for it.
frontSurvey :: Mode -> Term
frontSurvey style = lam $ \x -> do
  word <- constant 64
  threshold <- share (times word word)
  let s = V "front"
      gap = Fs s
      p = Fs (Sn s)
      acc = Fs (Sn (Sn s))
      v = Sn (Sn (Sn s))
      h = Fs v
      small n = ap2 ltT n threshold
      width n = IfZ (small n) (Ap limbs n) Z
      stop = pure (Z :& s)
      advance = do
        g <- share (minus gap h)
        let next = case style of
              LargerHeads -> Z
              MaxHeads -> high acc (times oneE h)
              _ -> plus acc (width h)
        pure (g :& g :& sucE p :& next :& Sn v)
      attempt | style == LargerHeads = ifz (small h) stop advance
              | otherwise = advance
      l = Fs (Sn x)
      initial = minus (Fs x) l
  body <- reset (ifz h stop (ifz (Fs h) attempt stop))
  result <- share (Loop l (initial :& Z :& Z :& Sn (Sn x)) ("front",body))
  let prefix = Fs (Sn result)
      total = Fs (Sn (Sn result))
      rest = Sn (Sn (Sn result))
      extra = if style == MaxHeads then Z else total
      answer = prefix :& plus (plus prefix extra) (Ap limbs rest) :& Z
      fallback = Ap taggedSurvey x
      reject = if style == MaxHeads then plus (Fs result) (width total) else Fs result
  pure (IfZ reject answer fallback)

headLimit :: Mode -> Int -> Int
headLimit (Heads n) _ = max 0 n
headLimit Planned depth = min 8 depth
headLimit _ _ = 0

pathSeed :: Mode -> Int -> E -> E -> G D
pathSeed mode depth v n = do
  x <- share v
  l <- share (times oneE x)
  let limit = headLimit mode depth
      tagged = mode `elem` [Cached,Selective] || limit > 0
      traverseTree | mode == Planned = quickSurvey limit
                   | limit > 0 = headSurvey limit
                   | otherwise = surveyWith tagged
      numberInfo = if tagged then Z :& (Ap limbs x :& Z) else Z :& Ap limbs x
  info <- share (IfZ (minus n l) numberInfo (Ap traverseTree (n :& l :& x)))
  let p = Fs info
      size = if tagged then Fs (Sn info) else Sn info
      nested | limit > 0 = Fs (Sn (Sn info))
             | tagged = Sn (Sn info)
             | otherwise = Z
      totals = if limit > 0 then Sn (Sn (Sn info)) else Z
      base = D x l p size n (Nothing,Nothing) Nothing Nothing Nothing
  pure base {path = Just (Path base 0 nested (numberCells base) size totals limit)}

-- Each projection still executes its own window update. The original
-- seed and total distance suffice to reconstruct any requested suffix.
nextTail :: Mode -> D -> Path -> G D
nextTail mode x trail = do
  let base = pathBase trail
      depth = pathDepth trail
      nested = hasNested trail
  v <- share (Sn (val x))
  l <- share (Sn (len x))
  p <- share (Sn (pref x))
  width <- share (IfZ p (Ap limbs v) Z)
  let distance = natE (fromIntegral (depth+1))
      count = remaining base distance
      scan n = Sn (Ap survey (n :& l :& v))
      result size n fast = D v l p size n (Nothing,Nothing) Nothing (Just next) Nothing
        where next = Path base (depth+1) nested width fast (Sn (headCells trail)) (headCapacity trail)
  if depth < headCapacity trail then do
    let subtractHead = minus (Sn (cells x)) (Fs (headCells trail))
    size <- share (IfZ p width subtractHead)
    pure (result size count size)
  else if mode == Selective || headCapacity trail > 0 then do
    -- Keep the cheap recurrence independent of the general survey.
    -- optE can drop any survey whose suffix never needs storage.
    let subHead = minus (Sn (flatCells trail)) (Ap limbs (Fs (val x)))
    fast <- share (IfZ nested (IfZ p Z subHead) Z)
    n <- share count
    size <- share (IfZ p width (IfZ nested fast (scan n)))
    pure (result size n fast)
  else if mode == Cached then do
    -- On a certified list, the removed head is a numeral. The last
    -- ordinary link can expose a compressed suffix of any width.
    let h = Fs (val x)
    n <- share (IfZ p l (IfZ nested (minus (Sn (fuel x)) h) count))
    size <- share (IfZ p width (IfZ nested (minus (Sn (cells x)) (Ap limbs h)) (scan n)))
    pure (result size n Z)
  else pure (result (IfZ p width (scan count)) count Z)

left,right :: Mode -> D -> G D
left _ x | Just a <- fst (children x) = pure a
left mode x | exact mode = counted mode (Fs (val x)) (minus (Sn (fuel x)) (remaining x oneE))
left _ x = do
  v <- share (Fs (val x))
  info <- share (Ap spineInfo v)
  describe v (Fs info) (Fs (Sn info)) (fuel x)
right _ x | Just b <- snd (children x) = pure b
right mode x | Just trail <- path x = nextTail mode x trail
right mode x | exact mode = counted mode (Sn (val x)) (remaining x oneE)
right _ x = describe (Sn (val x)) (Sn (len x)) (Sn (pref x)) (fuel x)

data Charge = Charge E E E -- allocation, bank width, extra work
plain :: Charge
plain = Charge Z Z Z

primitive :: Mode -> Prim -> D -> G (D,Charge)
primitive mode op x = do
  a <- left mode x
  b <- right mode x
  v <- share (Ap (primTerm op) (val x))
  let dropBy k suffix | Just entry <- cachedTail a = cachedDrop a entry k suffix
      dropBy k suffix | splitMode mode, Just t <- snd (children a) =
                          cachedDrop a (cells t :& fuel t) k suffix
      dropBy k suffix | exact mode = counted mode suffix (remaining a k)
      dropBy k suffix = describe suffix (minus (len a) k) (minus (pref a) k) (fuel a)
  (y,result) <- case op of
    PAdd -> do
      p <- share (IfZ (pref a) Z (plus (pref a) (len b)))
      size <- share (IfZ p (Ap limbs v) (plus (cells a) (len b)))
      n <- share (plus (len a) (len b))
      bound <- share (plus (fuel a) (len b))
      pure (D v n p size bound (Nothing,Nothing) Nothing Nothing Nothing,Rule.Result (IfZ p size oneE) p size Z Z)
    PMonus -> do
      r <- dropBy (len b) v
      pure (r,Rule.Result (root r) (pref r) (numberCells r) Z Z)
    PDivmod -> do
      q <- number (Fs v)
      k <- share (times (val q) (len b))
      r <- dropBy k (Sn v)
      z <- pair q r
      pure (z {val=v},Rule.Result (root z) (pref z) (cells z) (cells q) (numberCells r))
    _ -> do
      z <- number v
      pure (z,Rule.Result (root z) Z (cells z) Z Z)
  let ops = Rule.Ops Z oneE sucE plus times high IfZ constant share
      operand t = Rule.Operand (pref t) (len t) (Ap limbs (len t))
  (alloc,w,extra) <- Rule.rule ops op (root x) (operand a) (operand b) result
  pure (y,Charge alloc w extra)

operation :: Mode -> M.IntMap D -> G.Op -> G (D,Charge)
operation mode env op = case op of
  G.Const -> pure (zero,plain)
  G.LeftOf i -> do y <- left mode (at i)
                   pure (y,plain)
  G.RightOf i -> do
    let x = at i
    y <- right mode x
    let allocated = case path y of
          Just _ -> numberCells y
          Nothing -> cells y
    pure (y,Charge (IfZ (pref x) allocated Z) (numberCells x) (numberCells x))
  G.Cons i j -> do
    y <- pair (at i) (at j)
    pure (y,Charge (root y) (numberCells y) (numberCells y))
  G.Apply p i -> primitive mode p (at i)
  where at = (env M.!)

-- Input (ordinary prefix, nodes outside the root spine, value).
-- Subtract each head's spine length. The remainder is zero iff every
-- head is numeric. Never enumerate the compressed suffix.
headGap :: Term
headGap = lam $ \x -> do
  let s = V "headGap"
      gap = Fs s
      v = Sn s
  body <- reset $ do
    next <- share (minus gap (Fs v))
    pure (next :& next :& Sn v)
  pure (Fs (Loop (Fs x) (Sn x) ("headGap",body)))

-- Rebuild the size of an ordinary fuel suffix from its original
-- annotated description. This expression stays inside the refresh arm.
suffixStorage :: D -> E -> E
suffixStorage seed v =
  let l = times oneE v
      n = remaining seed (minus (len seed) l)
  in Sn (Ap survey (n :& l :& v))

-- The output is (value,instructions,work,bank,window state).
-- Window state contains current, credit, peak, attempts and check count.
generate :: Mode -> Natural -> Natural -> G.Graph -> Either String Term
generate = generateWith False

-- Internal tuple (work,instructions,fresh,capacity,bank). The cumulative
-- profile needs no per-site root refresh or survivor prediction.
accounting :: G.Graph -> Either String Term
accounting = generateWith True Word16Width 0 0

generateWith :: Bool -> Mode -> Natural -> Natural -> G.Graph -> Either String Term
generateWith cumulative style capacity slack graph =
  fst <$> planWith cumulative style capacity slack graph

-- Terminal choices alone can select different staging policies. The
-- second projection of planWith never lowers an expression to core.
staging :: G.Graph -> Either String (Stage ())
staging graph = snd <$> planWith True Word16Width 0 0 graph

planWith :: Bool -> Mode -> Natural -> Natural -> G.Graph -> Either String (Term,Stage ())
planWith cumulative style capacity slack graph
  | style `elem` widthModes = do
      (t,stages) <- planWith cumulative FreeHeads capacity slack graph
      pure (withWidth style t,stages)
planWith cumulative style capacity slack graph = do
  let front = style `elem` [LargerHeads,MaxHeads,SumHeads,FreeHeads]
      linked = front || style `elem` [LagFuel,LinkFuel]
      quick = style == QuickHeads || linked
      hybrid = style == HybridHeads || quick
      certify = hybrid || style `elem` [CellHeads,LoopHeads,ScanHeads]
      plannedRelay = certify || style `elem` [RelayReady,RelaySplit,RelayBuilt,RelayLean]
      relayMode = plannedRelay || style `elem` [RelayState,RelayNested]
      relayShape flag y body = relayMode && case reverse body of
        r:l:(dst,R.If _ a b):_ -> J.returnReads dst flag y [l,r] &&
          all (J.returnsPair (style /= RelayState)) [a,b]
        _ -> False
      derive = relayMode || style `elem` [CountLeft,PrefixLeft,NumericTail]
      specialized = derive || style `elem` [RightOnly,LeftDelta,EarlyRight,EarlyLeft,ShortSide]
      guarded = specialized || style == GuardTail
      demandPass = specialized || style `elem` [LiveSurvey,ArmSurvey,StorageSurvey,ArmTail,GuardTail]
      joint = demandPass || style `elem` [PairSurvey,EagerSurvey,TailSurvey,BranchSurvey,RightFirst]
      strict = joint || style == StrictCut
      builtLoop = strict || style `elem` [BuiltState,BoundCut]
      trimLoop = builtLoop || style `elem` [TrimState,LeanState]
      carryLoop = style `elem` [ChildState,LeanState]
      windowFuel = trimLoop || carryLoop || style == WindowFuel
      repeats = windowFuel || style `elem` [FullFuel,DeferredFuel,IncrementalFuel]
      joins = repeats || style `elem` [Common,Carry,Hybrid,Ready]
      policy = case style of
        Common -> J.StaticOnly
        Carry -> J.SendOnly
        _ | repeats || style == Ready -> J.Available
        _ -> J.Both
      prune = style == Pruned || joins
      direct = prune || style `elem` [Direct,Scoped]
      branches = direct || style `elem` [Shared,Local,Trim]
      mode = if branches then Planned else style
      physical = G.lastUse G.Reuse graph
      plan@(R.CodeBlock ops out) = R.programWith (const True) physical
      simple (dst,R.Do op roots) = Right (dst,op,roots)
      simple (_,R.If {}) = Left "choice in straight-line plan"
      simple (_,R.Repeat {}) = Left "loop in straight-line plan"
      validate :: R.CodeBlock a -> Either String ()
      validate (R.CodeBlock xs _) = mapM_ (check . snd) xs
      check R.Do {} = Right ()
      check (R.If _ a b) = validate a >> validate b
      check (R.Repeat _ _ _ _ body) | repeats = validate body
      check R.Repeat {} = Left "loop in conditional plan"
  code <- if branches then validate plan >> pure [] else mapM simple ops
  let place | prune = localize . optE . pruneFields
            | style `elem` [Local,Trim,Scoped] = localize
            | otherwise = id
      finishLoops | strict || style == BoundCut = optE . shareCuts suffixNodes strict . optE . trimState
                  | trimLoop = optE . trimState
                  | otherwise = id
      build f =
        let raw probe select = runPlan (f probe select (V "boundary"))
            render = finishLoops . place . optE
            selected | demandPass = SD.eligible (style /= LiveSurvey) (guarded || style == ArmTail) guarded
                                     (render (fst (raw True (const SD.Joint))))
                     | otherwise = const SD.Joint
            (body,stage) = raw False selected
            term | demandPass || mode `elem` [Compact,Fair] || exact mode =
                     compileE [("boundary",Id)] (render body)
                 | otherwise = compileE [("boundary",Id)] body
        in (term,stage)
  pure $ build $ \probe select boundary -> do
    c <- constant capacity
    w <- constant slack
    ns <- number (Fs (Fs boundary))
    ni <- number (Sn (Fs boundary))
    let flatInputs = J.flatSeeds plan
        wanted = demanded (windowFuel || style == IncrementalFuel) mode graph
        seed j | splitMode mode, Just need <- M.lookup j wanted =
                   case need of
                     Chain depth -> pathSeed mode depth
                     Always -> splitSeed mode
                     WhenOne b -> guardedSeed ((if b == 0 then Fs else Sn) (Sn boundary))
               | front && S.member j flatInputs = \v n -> do
                   x <- share v
                   l <- share (times oneE x)
                   info <- share (IfZ (minus n l) (Z :& Ap limbs x :& Z)
                                     (Ap (frontSurvey style) (n :& l :& x)))
                   pure (D x l (Fs info) (Fs (Sn info)) n (Nothing,Nothing)
                           Nothing Nothing (Just (Sn (Sn info))))
               | quick && S.member j flatInputs = \v n -> do
                   d <- pathSeed Planned 1 v n
                   pure (d {path=Nothing,headRemainder=hasNested <$> path d})
               | mode == Fair || exact mode = surveyed
               | otherwise = initial
    s <- seed 0 (Fs (Sn boundary)) (val ns)
    i <- seed 1 (Sn (Sn boundary)) (val ni)
    sizes <- pair ns ni
    values <- pair s i
    input <- pair sizes values
    pinned <- share (plus (cells s) (cells ns))
    count <- if branches then pure oneE else constant (fromIntegral (length ops)+1)
    let same (V x) (V y) = x == y
        same _ _ = False
        -- Only inspect direct reads of this binding, including on its
        -- final overwrite. Reads inside a choice have their own scope.
        projections (G.LeftOf i) = Just (i,[J.L])
        projections (G.RightOf i) = Just (i,[J.R])
        projections (G.Apply _ i) = Just (i,[J.L,J.R])
        projections _ = Nothing
        later i ((dst,act):rest) =
          let here = case act of
                R.Do op _ | Just (j,sides) <- projections op, i == j -> sides
                _ -> []
          in here ++ if i == dst then [] else later i rest
        later _ [] = []
        -- A tail is numeric exactly when the parent's ordinary
        -- prefix has at most one link. In that case neither the
        -- head's size nor its structure needs to be inspected.
        jointTail x = do
          v <- share (Sn (val x))
          l <- share (Sn (len x))
          p <- share (Sn (pref x))
          let ordinary
                | specialized = do
                    let h = Fs (val x)
                        total = Sn (fuel x)
                        -- A positive tail prefix proves an ordinary parent,
                        -- whose storage is one plus both child sizes.
                        difference info = minus total (Fs info) :& minus (Sn (cells x)) (Sn info)
                        scan = oneSide (derive || style `elem` [EarlyRight,EarlyLeft,ShortSide])
                    a <- share (times oneE h)
                    let fromHead = a :& l :& h :& v
                        fromTail = l :& a :& v :& h
                        side inputs = Ap scan (total :& inputs)
                    case style of
                      _ | derive || style == ShortSide -> do
                        -- Spine length only guides cost. Either side is exact.
                        shorter <- share (ap2 ltT a l)
                        info <- share (side (IfZ shorter fromTail fromHead))
                        pure (IfZ shorter info (difference info))
                      _ | style `elem` [LeftDelta,EarlyLeft] -> difference <$> share (side fromHead)
                        | otherwise -> pure (side fromTail)
                | otherwise = do
                    d <- splitSeed Joint (val x) (fuel x)
                    r <- right mode d
                    pure (fuel r :& cells r)
          info <- ifz p (pure (l :& Ap limbs v)) ordinary >>= share
          pure (D v l p (Sn info) (Fs info) (Nothing,Nothing) Nothing Nothing Nothing)
        deriveChildren x = do
          let a = Fs (val x)
              b = Sn (val x)
              total = Sn (fuel x)
              bl = Sn (len x)
          first <- if style == CountLeft then left mode x else do
            al <- share (times oneE a)
            let numbers = al :& Ap limbs a :& Z
                scan = Ap prefixSide (total :& al :& bl :& a :& b)
                -- If the tail is numeric its node count is already
                -- known, so a plain left storage survey suffices.
                inspect | style == NumericTail = ifz (Sn (pref x))
                            (do an <- share (minus total bl)
                                d <- share (Ap survey (an :& al :& a))
                                pure (an :& Sn d :& Fs d))
                            (pure scan)
                        | otherwise = pure scan
                -- Each ordinary prefix link costs a cell. If nothing
                -- else costs storage, no head can contain a pair.
                full = ifz (minus total (plus al bl)) (pure numbers) inspect
                local | style == CellHeads || hybrid = ifz (minus (cells x) (pref x)) (pure numbers) full
                      | otherwise = full
                choose | style == FreeHeads, Just gap <- headRemainder x =
                         ifz (minus (cells x) (pref x)) (pure (al :& Z :& Z))
                           (ifz gap (pure numbers) full)
                       | Just gap <- headRemainder x = ifz gap (pure numbers) local
                       | otherwise = local
            info <- choose >>= share
            pure (D a al (Sn (Sn info)) (Fs (Sn info)) (Fs info) (Nothing,Nothing) Nothing Nothing Nothing)
          -- Only an ordinary parent contributes a separate root cell.
          -- Decrementing a compressed numeral can change its width.
          size <- share (IfZ (pref x) (Ap limbs b) (minus (Sn (cells x)) (cells first)))
          n <- share (minus total (fuel first))
          let second = D b bl (Sn (pref x)) size n (Nothing,Nothing) Nothing Nothing Nothing
          pure (Just first,Just second)
        tagged site side d
          | probe = let tag = SD.mark site side
                    in d {pref=tag (pref d),cells=tag (cells d),
                          fuel=if style == StorageSurvey then fuel d else tag (fuel d)}
          | otherwise = d
        enrich site frame@(slots,w0,b,t) dst op rest
          | joint, Just (i,sides) <- projections op
          , let x = slots M.! i
          , Nothing <- path x, (Nothing,Nothing) <- children x
          , let following | i == dst = []
                          | demandPass || style == BranchSurvey || (style == RightFirst && sides == [J.R]) = S.toList (J.demand i rest)
                          | otherwise = later i rest
                uses = sides ++ following
          , let bothUsed = all (\side -> side `elem` uses) [J.L,J.R]
          , style == EagerSurvey || bothUsed || (style == TailSurvey && sides == [J.R])
          , select site /= SD.Separate = do
              kids <- if select site == SD.Tail || (style == TailSurvey && not bothUsed) then do
                  r <- jointTail x
                  pure (Nothing,Just r)
                else if derive && not probe then deriveChildren x
                else children <$> splitSeed Joint (val x) (fuel x)
              let (l,r) = kids
                  marked = (tagged site False <$> l,tagged site True <$> r)
              pure (M.insert i (x {children=marked}) slots,w0,b,t)
          | otherwise = pure frame
        step active (env,old,bank,work) (dst,op,roots) = do
          -- The boundary has a pair on the left, so its tail is free.
          -- Its values pair can allocate on Snd only when state is
          -- zero and input is numeric. Then pinned storage is zero.
          let from d = case op of
                G.RightOf r -> direct && same (val (env M.! r)) (val d)
                _ -> False
              project = from values
          (y,Charge rawCharge width extra) <- if from input then pure (values,plain)
            else if project then do
              ordinary <- share (IfZ (val s) (minus (val ni) (len i)) oneE)
              width <- share (IfZ ordinary (Ap limbs (val values)) Z)
              pure (i,Charge (IfZ ordinary (Ap limbs (val i)) Z) width width)
            else operation mode env op
          -- A numeric decrement can use the width of its result.
          -- Its charge alone need not request a full child survey.
          let charge = case op of
                G.RightOf j | probe -> IfZ (pref (env M.! j)) (Ap limbs (val y)) Z
                _ -> rawCharge
              replace state b t = pure (M.insert dst y env,state,b,t)
          case op of
            _ | from input -> replace old bank work
            G.Const -> replace old bank work
            G.LeftOf _ -> replace old bank work
            _ -> do
              a <- share charge
              let -- Read the entry map before overwriting the destination.
                  -- A refresh on RightOf implies a positive limb charge,
                  -- so the source must be numeric. Other roots still
                  -- need their full entry sizes, even on a tail path.
                  sizeAt r = case op of
                    G.RightOf j | project, r == j -> width
                    G.RightOf i | r == i, Just _ <- path (env M.! i) -> numberCells (env M.! i)
                    _ -> cells (env M.! r)
                  sumAt base = pure (foldl' plus base (active ++ [sizeAt r | r <- I.toList roots]))
                  frame = foldr (:&) Z [maybe Z cells (M.lookup r env) | r <- [0..G.frameSize physical-1]]
                  args = c :& w :& pinned :& a :& (frame :& Z) :& old
              next <- case mode of
                _ | cumulative -> share (plus old a)
                Frame -> share (Ap (Site.term Site.Scan (0,roots)) args)
                _ -> W.updateWith share ifz sumAt c w (if project then Z else pinned) a old >>= share
              b <- share (high width bank)
              t <- share (plus work (plus a extra))
              replace next b t
        initialFrame = M.singleton 0 input
        initialWindow | cumulative = Z
                      | otherwise = Z :& Z :& Z :& Z :& Z

        pack d = val d :& len d :& pref d :& cells d :& fuel d
        unpack d =
          let tail2 = Sn (Sn d)
          in D (Fs d) (Fs (Sn d)) (Fs tail2) (Fs (Sn tail2))
               (Sn (Sn tail2)) (Nothing,Nothing) Nothing Nothing Nothing
        child J.L = fst . children
        child J.R = snd . children
        sent J.Carry = True
        sent _ = False
        extended (a,b) = sent a || sent b
        field J.Carry _ d | Z <- val d = pure (pack zero)
        field J.Carry project d = pack <$> project mode d
        field _ _ _ = pure Z
        receive J.Skip _ = Nothing
        receive (J.Reuse d) _ = Just d
        receive J.Carry x = Just (unpack x)
        -- Produce the portable charge and its native policy together.
        -- A compressed result always uses width, independent of the leaf.
        stageResult d = do
          width <- share (Ap limbs (fuel d))
          let (policy,ordinary) = case fst (children d) of
                Nothing -> (Whole,times (cells d) width)
                Just v -> (Child,IfZ (pref v) Z (times (cells v) (Ap limbs (fuel v))))
          pure (IfZ (pref d) width ordinary :& width,policy)
        send routes@(a,b) d
          | extended routes = do
              l <- field a left d
              r <- field b right d
              pure (pack d :& l :& r)
          | otherwise = pure (pack d)
        decodeState transfer@(a,b) x =
          let d = unpack (if extended transfer then Fs x else x)
          in d {children=(receive a (Fs (Sn x)),receive b (Sn (Sn x)))}
        -- A zero flag cannot re-enter the body. Its parent description
        -- is still needed for the charged Snd and the loop result.
        sendReturn transfer d = do
          flag <- left mode d
          next <- right mode d
          let stopState = pure (pack next :& Z :& Z)
              carry = send transfer next
          payload <- case val flag of
            Z -> stopState
            _ -> ifz (val flag) stopState carry
          pure (pack d :& pack flag :& payload)
        -- A choice takes Test + Move even for an empty arm. Account
        -- for them in the enclosing block. Only the selected arm adds
        -- its own count. Work here excludes the instruction count.
        block scope relay active bodyFlag terminal routes (env,state,bank,extra) incoming (R.CodeBlock xs result) = do
          let cost (_,R.If {}) = 2
              cost _ = 1
          ticks <- constant (sum (map cost xs))
          n <- share (plus incoming ticks)
          let walk (slots,window,b,t) k [] = do
                let resultD = slots M.! result
                (value,stage) <- case relay of
                  Just transfer -> (,Whole) <$> sendReturn transfer resultD
                  Nothing | terminal && cumulative -> stageResult resultD
                          | terminal -> pure (val resultD,Whole)
                          | otherwise -> (,Whole) <$> send routes resultD
                let payload = case bodyFlag of
                      Nothing -> value
                      Just flag -> val (slots M.! flag) :& value
                pure (payload :& k :& t :& b :& window,stage)
              walk frame k ((dst,R.Do op roots):rest) = do
                prepared <- enrich (length rest:scope) frame dst op rest
                frame' <- step active prepared (dst,op,roots)
                walk frame' k rest
              walk frame@(slots,_,_,_) k ((dst,R.If test yes no):rest) = do
                let finish = (style == Trim || direct) && terminal && null rest && dst == result
                    forward = case relay of
                      Just _ -> null rest && dst == result
                      Nothing -> False
                    returning = case bodyFlag of
                      Just f -> relayMode && extended routes && J.returnReads dst f result rest
                      Nothing -> False
                    onward | forward = relay
                           | returning = Just routes
                           | otherwise = Nothing
                    requested@(a,b)
                      | forward || returning = (J.Skip,J.Skip)
                      | joins && not finish = J.plan policy (\x z -> same (val x) (val z)) child slots dst yes no rest
                      | otherwise = (J.Skip,J.Skip)
                    arm side = block (side:length rest:scope) onward active Nothing finish requested frame k
                    flag = val (slots M.! test)
                    mark | returning && plannedRelay = Ap Id (Ap Id flag)
                         | forward || returning = flag
                         | extended requested = Ap Id (Ap Id flag)
                         | prune && not finish = Ap Id flag
                         | otherwise = flag
                (l,leftStage) <- scoped (arm 0 yes)
                (r,rightStage) <- scoped (arm 1 no)
                joined <- share (IfZ (Ap Id mark) l r)
                if finish || forward then pure (joined,Fork () leftStage rightStage) else do
                  let payload = Fs joined
                      base = unpack (if extended requested then Fs payload else payload)
                      y | returning = (unpack (Fs payload)) {children=
                            (Just (unpack (Fs (Sn payload))),Just (decodeState routes (Sn (Sn payload))))}
                        | otherwise = base {children=(receive a (Fs (Sn payload)),receive b (Sn (Sn payload)))}
                      more = Sn joined
                      totals = Sn (Sn more)
                      -- The allocator reserves through-slots in both
                      -- arms. Only the destination crosses this join.
                      next = (M.insert dst y slots,Sn totals,Fs totals,Fs (Sn more))
                  walk next (Fs more) rest
              walk (slots,old,b,t) k ((dst,R.Repeat f z arg roots (R.CodeBlock body (flag,y))):rest) = do
                let seed = slots M.! z
                    cached = case children seed of
                      (Just _,Just _) -> True
                      _ -> False
                    empty d = case val d of Z -> True; _ -> False
                    relayResult = relayShape flag y body && case style of
                      RelayReady -> cached
                      _ | certify || style `elem` [RelayBuilt,RelayLean] -> J.rebuilds (M.map empty slots) arg body
                      _ -> True
                    built = builtLoop && (J.builtResult y body || relayResult)
                    wantedSide side | (built || carryLoop) && S.member side (J.demand arg body) = J.Carry
                                    | otherwise = J.Skip
                    leanReturn = style == RelayLean && relayResult &&
                      all (\side -> S.member side (J.demand arg body)) [J.L,J.R]
                    transfer | leanReturn = (J.Carry,J.Skip)
                             | otherwise = (wantedSide J.L,wantedSide J.R)
                    decode = decodeState transfer
                name <- fresh (if extended transfer then "children" else "repeat")
                -- A zero-trip guarded seed has no child descriptions.
                -- Expose only its parent to the continuation in this mode.
                let prepare
                      | (certify || style `elem` [RelaySplit,RelayBuilt,RelayLean]) && relayResult && not cached = do
                          kids <- deriveChildren seed
                          send transfer (seed {children=kids})
                      | otherwise = send transfer seed
                initialState <- if built && extended transfer
                  then ifz (val (slots M.! f)) (pure (pack seed :& Z :& Z)) prepare
                  else prepare
                let advances = relayResult && J.advancesLeft (M.map empty slots) arg body
                evidence <- case children seed of
                  (Just source,_) | hybrid || style `elem` [LoopHeads,ScanHeads], advances -> do
                    let excess = minus (cells source) (pref source)
                        scan = Ap headGap (pref source :& minus (fuel source) (len source) :& val source)
                        proof | Just known <- headRemainder source = known
                              | style == LoopHeads = excess
                              | otherwise = IfZ excess Z scan
                    Just <$> share (IfZ (val (slots M.! f)) Z proof)
                  _ -> pure Nothing
                let seedFuel = slots M.! f
                    -- Fuel and the left state field both lose one link per
                    -- continuation. Compare bindings only at loop entry.
                    follows d = case (children seed,transfer) of
                      ((Just source,_),(J.Carry,_)) -> linked && advances && same (val source) (val d)
                      _ -> False
                    lag = maybe False follows (snd (children seedFuel))
                    synced = (front || style == LinkFuel) && follows seedFuel
                    compact = (front || style == LinkFuel) && lag
                    lean = style == DeferredFuel
                    incremental = windowFuel || style == IncrementalFuel
                    deferred = windowFuel || style == DeferredFuel
                    byShape flat nested = case path seedFuel of
                      Just trail -> IfZ (hasNested trail) flat nested
                      Nothing -> nested
                    initialFuel | synced = Z
                                | compact = pref seedFuel :& cells seedFuel
                                | lean = val seedFuel :& pref seedFuel :& numberCells seedFuel
                                | incremental = val seedFuel :& pref seedFuel :& cells seedFuel
                                | otherwise = pack seedFuel
                    start = initialFuel :& initialState :& k :& t :& b :& old
                    current = V name
                    token = Fs current
                    full = unpack token
                    v = Fs token
                    p | synced = pref currentLeft
                      | compact = Fs token
                      | otherwise = Fs (Sn token)
                    stored = Sn (Sn token)
                    rescan = suffixStorage seedFuel v
                    size | synced = cells currentLeft
                         | compact = Sn token
                         | lag = stored
                         | lean = IfZ p stored rescan
                         | windowFuel = IfZ p width (byShape stored rescan)
                         | incremental = stored
                         | otherwise = cells full
                    width | lag || synced = IfZ p size Z
                          | lean = stored
                          | incremental = IfZ p stored Z
                          | otherwise = numberCells full
                    iter = Sn current
                    counters = Sn iter
                    totals = Sn (Sn counters)
                    -- The parent and left child suffice to reconstruct
                    -- the right descriptor at body entry, never on exit.
                    argument = decode (Fs iter)
                    leftField d = case children d of
                      (Just l,_) -> l
                      _ -> error "missing carried left field"
                    currentLeft = leftField argument
                    restored = case children argument of
                      (Just l,_) | leanReturn ->
                        let v' = Sn (val argument)
                            size' = IfZ (pref argument) (Ap limbs v')
                              (minus (Sn (cells argument)) (cells l))
                            n' = minus (Sn (fuel argument)) (fuel l)
                            r = D v' (Sn (len argument)) (Sn (pref argument)) size' n'
                                  (Nothing,Nothing) Nothing Nothing Nothing
                        in argument {children=(Just l,Just r)}
                      _ -> argument
                    certified = case (children restored,evidence) of
                      ((Just l,r),Just gap) -> restored {children=(Just (l {headRemainder=Just gap}),r)}
                      _ -> restored
                    local = M.insert arg certified slots
                    frame = (local,Sn totals,Fs totals,Fs (Sn counters))
                h <- reset $ do
                  -- The block count includes Enter. Every body execution
                  -- pays for Back, even if it returns a zero flag.
                  (payload,_) <- block (2:length rest:scope) Nothing (size:active) (Just flag) False transfer
                         frame (sucE (Fs counters)) (R.CodeBlock body y)
                  r <- share (if trimLoop then Ap Id payload else payload)
                  let go = Fs (Fs r)
                      next = Sn (Fs r)
                      counts = Sn r
                      costs = Sn (Sn counts)
                      stop = pure (Z :& Z :& next :& counts)
                      continue = do
                        -- Only a continuing edge guarantees a valid next child.
                        (token',charge) <- if lag || synced then do
                            let suffix = if synced then leftField (decode next) else currentLeft
                                info = pref suffix :& cells suffix
                                token' | synced = Z
                                       | compact = info
                                       | otherwise = Sn v :& info
                            pure (token',IfZ p (cells suffix) Z)
                          else if incremental then do
                            -- Only a certified flat spine admits subtraction
                            -- of the removed pair and numeric head storage.
                            let fallback = if deferred then Z else suffixStorage seedFuel (Sn v)
                                ordinary = byShape (minus (Sn stored) (Ap limbs (Fs v))) fallback
                            size' <- share (IfZ (Sn p) (Ap limbs (Sn v)) ordinary)
                            pure (Sn v :& Sn p :& size',IfZ p size' Z)
                          else if lean then do
                            w' <- share (IfZ (Sn p) (Ap limbs (Sn v)) Z)
                            pure (Sn v :& Sn p :& w',IfZ p w' Z)
                          else do
                            f' <- right mode full
                            pure (pack f',IfZ (pref full) (cells f') Z)
                        a <- share charge
                        -- The continuing edge protects next and the old
                        -- fuel in addition to outer fuels and mapped slots.
                        -- Back can refresh only on a numeric fuel decrement.
                        let sizesAtBack = cells (decode next) : width : active ++
                              [cells (slots M.! i) | i <- I.toList roots]
                            sumAt base = pure (foldl' plus base sizesAtBack)
                        win <- if cumulative then share (plus (Sn costs) a)
                               else W.updateWith share ifz sumAt c w pinned a (Sn costs) >>= share
                        let work' = plus (Fs (Sn counts)) (plus a width)
                            bank' = high width (Fs costs)
                        pure (oneE :& token' :& next :& Fs counts :& work' :& bank' :& win)
                  ifz go stop continue
                done <- share (Sn (Loop (val seedFuel) start (name,place (optE h))))
                let counts = Sn done
                    costs = Sn (Sn counts)
                    outState = decode (Fs done)
                    exit = if built then outState {children=(Nothing,Nothing)} else outState
                    next = (M.insert dst exit slots,Sn costs,Fs costs,Fs (Sn counts))
                walk next (Fs counts) rest
          walk (env,state,bank,extra) n xs
    let terminalBlock = block [] Nothing [] Nothing True (J.Skip,J.Skip) (initialFrame,initialWindow,oneE,Z) count plan
    if branches then do
      (summary0,stage) <- terminalBlock
      summary <- share summary0
      let k = Fs (Sn summary)
          totals = Sn (Sn summary)
      if not cumulative then pure (Fs summary :& k :& plus k (Fs totals) :& Sn totals,stage)
      else do
        let output = Fs summary
            freshCells = Sn (Sn totals)
            countCost d size = IfZ (pref d) Z (times (cells d) (cells size))
        -- Each ordinary node may need a count as wide as the whole
        -- tree. A numeric result needs only its split predecessor.
        let width = Sn output
        loaded <- share (plus pinned (cells i))
        let seed = plus (cells s) (countCost s ns)
            loading = plus loaded (countCost i ni)
            entry = foldl' plus loaded [cells ni,root sizes,root values,root input]
            staging = Fs output
            dispatch = plus entry (plus freshCells staging)
        capacityBound <- foldM (\x y -> share (high x y)) dispatch [seed,loading]
        bankBound <- foldM (\x y -> share (high x y)) (Fs (Sn totals))
          [cells ns,cells ni,root sizes,root values,root input,width]
        pure (plus k (Fs totals) :& k :& freshCells :& capacityBound :& bankBound,stage)
    else do
      (env,state,bank,work) <- foldM (step []) (initialFrame,initialWindow,oneE,count) code
      pure (val (env M.! out) :& count :& work :& bank :& state,Whole)

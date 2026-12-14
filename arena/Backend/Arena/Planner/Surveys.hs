-- Closed core terms used to measure spine lengths and stored cells.
module Backend.Arena.Planner.Surveys
  ( plus, minus, times, high, constant, limbs, withWidth, survey, suffixNodes
  , both, oneSide, prefixSide, quickSurvey, frontSurvey, headGap ) where

import Backend.Arena.Planner.PlanBuild
import Core.Library
import Core.Term (Term(Pair,Repeat,IfZero,Iter),chain,comps)
import Data.List (stripPrefix)
import Numeric.Natural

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

widthTerm :: Term
widthTerm = lam $ \n -> do
      word <- constant 64
      let measure = share (times word (natE 4)) >>= flip count n
      ifz (ap2 ltT n word) measure (pure Z)
  where
    count byte n = do
      -- Halving 65536 by repeated subtraction is expensive without
      -- intrinsics. Halve 256 instead, then scale the result.
      halfByte <- share (Fs (ap2 divmodT byte (natE 2)))
      half <- share (times halfByte byte)
      radix <- share (plus half half)
      let groups = 4
          divide v = Fs (ap2 divmodT v radix)
          s = V "chunks"
          used = Sn s
      body <- reset $ do
        top <- share (iterate divide (Fs s) !! (groups-1))
        q <- share (divide top)
        let first = IfZ (ap2 ltT top half) oneE Z
        pure (q :& q :& IfZ used first (sucE used))
      pure (Sn (Loop n (n :& Z) ("chunks",body)))

-- Replace every closed width call, including calls in survey helpers.
withWidth :: Term -> Term
withWidth = rewrite
  where
    patternTerms = chain limbs
    replacement = widthTerm
    rewrite = comps . walk . chain
    walk [] = []
    walk xs | Just rest <- stripPrefix patternTerms xs = replacement : walk rest
    walk (Pair a b:xs) = Pair (rewrite a) (rewrite b) : walk xs
    walk (Repeat a:xs) = Repeat (rewrite a) : walk xs
    walk (IfZero p f g:xs) = IfZero (rewrite p) (rewrite f) (rewrite g) : walk xs
    walk (Iter f:xs) = Iter (rewrite f) : walk xs
    walk (t:xs) = t : walk xs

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
-- contribute to the gap. A zero tag excludes a spine from accounting.
-- A positive tag is one plus its deferred run of zero heads.
oneSide :: Term
oneSide = sideSurvey False

-- With prefix tracking, the selected root spine has a separate flag.
-- Return (nodes,storage,prefix) and retain the same fair scheduling.
prefixSide :: Term
prefixSide = sideSurvey True

sideSurvey :: Bool -> Term
sideSurvey track = lam $ \x -> do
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
      later = Fs lastFields
      pending = Sn lastFields
      fields stack live = stack :& live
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
        remainingSpines <- share live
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
frontSurvey :: Term
frontSurvey = lam $ \x -> do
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
        let next = plus acc (width h)
        pure (g :& g :& sucE p :& next :& Sn v)
      l = Fs (Sn x)
      initial = minus (Fs x) l
  body <- reset (ifz h stop (ifz (Fs h) advance stop))
  result <- share (Loop l (initial :& Z :& Z :& Sn (Sn x)) ("front",body))
  let prefix = Fs (Sn result)
      total = Fs (Sn (Sn result))
      rest = Sn (Sn (Sn result))
      answer = prefix :& plus (plus prefix total) (Ap limbs rest) :& Z
  pure (IfZ (Fs result) answer (Ap taggedSurvey x))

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

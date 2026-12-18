{-# LANGUAGE ViewPatterns #-}
-- | Universal bounds for traversals. Work on the same Code that the
-- predictor translates, including its choice of arithmetic intrinsics.
module Core.Recurrence
  ( Formula(..), atSize, within, render, bounds, timeBound, timeLowerBound, select
  , upperUsage, lowerUsage
  , Contract, inferContract, cachedContract, contractBounds, boundsWith
  , Bounds, extractionEstimate, extractionOrder, paretoOrder
  ) where

import Control.Monad (unless)
import Control.Monad.Except (MonadError, liftEither, throwError)
import qualified Data.ByteString.Char8 as B
import Data.Function (on)
import Data.List (intercalate, minimumBy, nubBy, partition, sortOn, stripPrefix)
import Data.Maybe (listToMaybe)
import Data.Ord (comparing)
import Numeric.Natural (Natural)
import Text.Read (readMaybe)
import Core.Content
import Core.Cost (Model(..),modelName)
import Core.Library (Code(..), CodeF(..), CodePlan, Prim(..), compilePlan, memoPlan, planCode, planId, planOp)
import Core.LowerBound (timeLowerBound,lowerUsage)
import Core.Potential (Side(..), Destination(..), Transfer(..), transferPlan)
import Core.Report (Field(..),Usage(..))
import qualified Core.Symbolic as S
import Core.Term (Term)
import Core.Value (digits)

-- a + bD + cL + dLD where L is the whole boundary size and D = digits L.
data Formula = Formula !Natural !Natural !Natural !Natural deriving (Eq,Read,Show)

atSize :: Natural -> Formula -> Natural
atSize l (Formula a b c d) = a + b*w + l*(c+d*w)
  where w = digits l

-- Let x = D-2, y = L-3. Then 0 <= x <= y because increasing L by
-- one adds at most one digit. Compare in the basis 1, x, y-x, xy.
within :: Formula -> Formula -> Bool
within x y = and (zipWith (<=) (shift x) (shift y))
  where shift (Formula a b c d) = [a+2*b+3*c+6*d,b+c+5*d,c+2*d,d]

render :: Formula -> String
render (Formula 0 0 0 0) = "0"
render (Formula a b c d) = intercalate "+"
  [ (if n == 1 && suffix /= "" then "" else show n) ++ suffix
  | (n,suffix) <- [(a,""),(b,"D"),(c,"L"),(d,"LD")], n /= 0 ]

-- Constant and three nonnegative variables. Contracts use logical height,
-- outer spine length and descriptor magnitude. A whole-step analysis may
-- instead use state size, input size and initial descriptor magnitude.
data Line = Line !Natural !Natural !Natural !Natural deriving (Eq,Ord,Show,Read)

constant :: Natural -> Line
constant a = Line a 0 0 0

input, zero, unit :: Line
input = Line 0 1 0 0
zero = constant 0
unit = constant 1

add, cover :: Line -> Line -> Line
add (Line a b c d) (Line e f g h) = Line (a+e) (b+f) (c+g) (d+h)
cover (Line a b c d) (Line e f g h) = Line (max a e) (max b f) (max c g) (max d h)

scale :: Line -> Natural -> Line
scale (Line a b c d) k = Line (k*a) (k*b) (k*c) (k*d)

common :: Line -> (Natural,Natural)
common (Line a b c d) = (a,b+c+d)

substitute :: Line -> Line -> Line -> Line -> Line
substitute heightBound lengthBound magnitude (Line a b c d) =
  add (add (constant a) (scale heightBound b)) (add (scale lengthBound c) (scale magnitude d))

-- Logical structure is independent of predictor metadata. A leaf bounds
-- every spine in its value. A fork records both actual logical children,
-- even when the predictor has discarded their individual descriptions.
data Kind = Numeral | Arbitrary deriving (Eq,Ord,Show,Read)
-- A leaf carries an all-spines bound and a possibly tighter outer length.
data Shape = Empty | Leaf Kind Line Line | Fork !Int Shape Shape deriving (Eq,Ord,Show,Read)

leaf :: Kind -> Line -> Shape
leaf k n = Leaf k n n

-- Repeatedly pairing a value with itself would otherwise make a join
-- visit exponentially many paths. Forget structure, keeping valid bounds.
fork :: Shape -> Shape -> Shape
fork a b
  | n <= 256 = Fork n a b
  | otherwise = Fork 3 (collapse a) (collapse b)
  where
    n = 1 + size a + size b
    size (Fork count _ _) = count
    size _ = 1
    collapse Empty = Empty
    collapse x = Leaf (kind x) (height x) (spine x)

kind :: Shape -> Kind
kind Empty = Numeral
kind (Leaf k _ _) = k
kind (Fork _ Empty r) = kind r
kind Fork{} = Arbitrary

height, spine :: Shape -> Line
height Empty = zero
height (Leaf _ n _) = n
height (Fork _ l r) = cover (height l) (add unit (height r))
spine (Fork _ _ r) = add unit (spine r)
spine (Leaf _ _ n) = n
spine Empty = zero

first, second :: Shape -> Shape
first (Fork _ l _) = l
first (Leaf Numeral _ _) = Empty
first (Leaf Arbitrary h _) = leaf Arbitrary h
first Empty = Empty
second (Fork _ _ r) = r
second x = x

join :: Shape -> Shape -> Shape
join Empty Empty = Empty
join (Fork _ a b) (Fork _ c d) = fork (join a c) (join b d)
join x y = Leaf k (cover (height x) (height y)) (cover (spine x) (spine y))
  where k = if kind x == Numeral && kind y == Numeral then Numeral else Arbitrary

-- A loop retains the common tuple prefix and any proven zero or numeral
-- fields. Use a fresh variable for the maximum height across its leaves.
rebase :: Line -> Shape -> Shape
rebase _ Empty = Empty
rebase n (Leaf k _ _) = leaf k n
rebase n (Fork count a b) = Fork count (rebase n a) (rebase n b)

-- Ignore only tuple nodes known to survive the loop. If a field lost
-- its own structure during closure, include that entire initial value.
fields :: Shape -> Shape -> Line
fields (Fork _ a b) (Fork _ l r) = cover (fields a l) (fields b r)
fields _ v = height v

-- Ordinary charges + wide charges times B. B bounds the digits of
-- every intermediate magnitude and is fixed only after composition.
data Charge = Charge !Line !Line deriving (Show,Read)

data Summary = Summary
  { shape :: Shape, result :: !Line, peak :: !Line
  , work :: !Charge, allocation :: !Charge, uses :: [String] }

free, tick, wide :: Charge
free = Charge zero zero
tick = Charge unit zero
wide = Charge zero unit

infixl 6 <+>
(<+>) :: Charge -> Charge -> Charge
Charge a b <+> Charge c d = Charge (add a c) (add b d)

identity :: Shape -> Line -> Summary
identity x m = Summary x m m free free []

-- All summaries in a sequence use the same size variable.
thenRun :: Summary -> Summary -> Summary
thenRun p q = q {peak = cover (peak p) (peak q),
                 work = work p <+> work q, allocation = allocation p <+> allocation q,
                 uses = uses p ++ uses q}

alternative :: Summary -> Summary -> Summary
alternative p q =
  let larger (Charge a b) (Charge c d) = Charge (cover a c) (cover b d)
  in Summary (join (shape p) (shape q)) (cover (result p) (result q))
       (cover (peak p) (peak q)) (larger (work p) (work q)) (larger (allocation p) (allocation q))
       (uses p ++ uses q)

-- A bounded right spine limits ordinary-prefix work. With a bounded
-- numeral on the left and a numeral accumulator on the right, addition
-- instead reads and produces at most B digits, regardless of spine length.
arithmetic :: Prim -> Shape -> Line -> Either String Summary
arithmetic p x m =
  let a = first x
      b = second x
      priced y out cost cells = Right (Summary y out (cover m out) (tick <+> cost <+> cells) cells [])
      fixed k = Charge (constant k) zero
      boolean k = priced (leaf Numeral unit) unit (fixed k) tick
      plusK n k = add n (constant k)
  in case (p,common (spine b)) of
    (PAdd,(k,0)) -> priced (Leaf (kind a) (plusK (height a) k) (plusK (spine a) k)) (plusK m k)
                              (fixed k) (fixed k <+> wide)
    (PAdd,_) | (k,0) <- common (spine a), kind a == Numeral, kind b == Numeral ->
      priced (leaf Numeral (plusK (spine b) k)) (plusK m k) wide wide
    (PMonus,(k,0)) -> priced (Leaf (kind a) (height a) (spine a)) m (fixed (2*k)) wide
    (PLt,(k,0)) -> boolean k
    (PEq,(k,0)) -> boolean k
    _ -> Left "arithmetic without a supported spine bound"

-- A contract is opaque. The complete compiled specialization, including
-- the unwind loop, must match before any of its guarantees are used.
data Seed = Argument | WithZero deriving Eq
data Contract = Contract Model Seed [CodePlan] Summary
type Contracts = [(String,Contract)]

-- Keep published contract charges and plan ranking stable. Admission
-- analyzes the complete step and can refine individual predictor prices.
data Analysis = Universal Contracts | Admission

-- Lowering supplies fuel from the same argument used to initialize
-- the payload. Recover the argument only when both copies agree.
entryArgument :: CodePlan -> Maybe (CodePlan,Seed)
entryArgument entry
  | Both fuel seed <- planOp entry
  , Both (planOp -> Constant) arg <- planOp fuel =
      case planOp seed of
        _ | planId seed == planId arg -> Just (arg,Argument)
        Both a (planOp -> Constant) | planId a == planId arg -> Just (arg,WithZero)
        _ -> Nothing
  | otherwise = Nothing

inferContract :: Model -> Term -> Either String Contract
inferContract model term = do
  (attach,proof) <- standalone model term
  attach <$> proof

-- Always recover the matching instructions from the current specialization.
-- The second component is lazy so a hit skips the standalone proof.
standalone :: Model -> Term -> Either String (Summary -> Contract,Either String Summary)
standalone model term
  | Sequence (entry:body@(loop:_)) <- planOp code
  , Trip{} <- planOp loop
  , Just (arg,seed) <- entryArgument entry
  , Sequence [] <- planOp arg =
      Right (Contract model seed body, summarize (Universal []) code
        (Leaf Arbitrary input (Line 0 0 1 0)) (Line 0 0 0 1))
  | otherwise = Left "expected a standalone unary spine traversal"
  where code = compilePlan (model == Digits) term

-- | Persist only successful open summaries in a trusted store. The
-- standalone proof has no callees. Names, caller ceilings and the final
-- digit-width substitution must never become part of this summary.
-- Bump the version for any change to pricing, instruction selection,
-- recurrence rules, summary representation or interpretation.
cachedContract :: FilePath -> Model -> Term -> IO (Either String Contract,Bool)
cachedContract dir model term = case standalone model term of
  Left reason -> pure (Left reason,False)
  Right (attach,proof) -> do
    source <- storeTerm dir term
    let key = artifactKey (B.pack ("contract/1/" ++ modelName model)) [source]
    record <- loadArtifact dir key
    case record >>= readMaybe . B.unpack of
      Just (x,m,h,t,a) -> pure (Right (attach (Summary x m h t a [])),True)
      Nothing -> case proof of
        Left reason -> pure (Left reason,False)
        Right s -> do
          let payload = (shape s,result s,peak s,work s,allocation s)
          storeArtifact dir key (B.pack (show payload))
          pure (Right (attach s),False)

-- For display only. Composition uses the open charges below, so all
-- callees share the caller's bound on intermediate digit widths.
contractBounds :: Contract -> [(Field,Formula)]
contractBounds (Contract _ _ _ s) = finish s

matchCall :: Contracts -> [CodePlan] -> Maybe (String,CodePlan,Summary,[CodePlan])
matchCall [] _ = Nothing
matchCall env (entry:cs) = do
  (arg,template) <- entryArgument entry
  listToMaybe [(name,arg,s,rest) | (name,Contract _ start body s) <- env,
                start == template, Just rest <- [stripPrefix body cs]]
matchCall _ [] = Nothing

-- Instantiate the argument's logical height separately from its
-- descriptor magnitude. The latter may include inherited parent width.
-- The two argument evaluations replace two free identities in the entry.
applyContract :: String -> Summary -> Summary -> Summary
applyContract name arg s =
  let sub = substitute (height (shape arg)) (spine (shape arg)) (result arg)
      value Empty = Empty
      value (Leaf k h n) = Leaf k (sub h) (sub n)
      value (Fork count a b) = Fork count (value a) (value b)
      cost (Charge a b) = Charge (sub a) (sub b)
  in thenRun (thenRun arg arg)
       (Summary (value (shape s)) (sub (result s)) (sub (peak s))
                (cost (work s)) (cost (allocation s)) [name])

-- CostProgram.price examines the first two heads. A known nonzero
-- head in either position rules out a numeral charge. A zero tail
-- leaves at most the one-digit numeral 1.
zeroPrice :: Shape -> Bool
zeroPrice Empty = True
zeroPrice (Fork _ Fork{} _) = True
zeroPrice (Fork _ _ (Fork _ Fork{} _)) = True
zeroPrice _ = False

-- Construction and KSnd cost at least one, even when the split inside
-- a conditional could be free.
cellCharge :: Analysis -> Shape -> Charge
cellCharge Admission v | zeroPrice v = tick
cellCharge Admission (Fork _ _ Empty) = tick
cellCharge _ _ = wide

splitCharge :: Analysis -> Shape -> Charge
splitCharge Admission x | zeroPrice (second x) = free
splitCharge env x = cellCharge env (second x)

-- One table per analysis mode and contract environment. An instruction
-- sees the logical shape and inherited descriptor magnitude independently.
-- Cache its local charges only. Each use still contributes to its caller.
summarize :: Analysis -> CodePlan -> Shape -> Line -> Either String Summary
summarize env root x m = memoPlan visit (\go -> go root (x,m))
  where
    visit query op (value,width) = instruction env go op value width
      where go c y n = query c (y,n)

type Summarize m = CodePlan -> Shape -> Line -> m Summary

instruction :: MonadError String m => Analysis -> Summarize m -> CodeF CodePlan
            -> Shape -> Line -> m Summary
instruction _ _ Constant _ m = pure (Summary Empty zero m tick free [])
instruction _ _ First x m = pure (identity (first x) m) {work = tick}
instruction env _ Second x m = case first x of
  Fork{} -> pure (identity (second x) m) {work = tick}
  _ -> let cost = cellCharge env (second x)
       in pure (identity (second x) m) {work = cost, allocation = cost}
instruction env go (Both f g) x m = do
  a <- go f x m
  b <- go g x m
  let out = cover (result a) (add unit (result b))
      value = fork (shape a) (shape b)
      cells = case shape a of Fork{} -> tick; _ -> cellCharge env value
  pure (Summary value out (cover out (cover (peak a) (peak b)))
          (work a <+> work b <+> cells) (allocation a <+> allocation b <+> cells)
          (uses a ++ uses b))
instruction env go (Sequence cs) x m = run cs (identity x m)
  where
    run [] acc = pure acc
    run codes acc | Universal contracts <- env, Just (name,arg,s,rest) <- matchCall contracts codes = do
      a <- go arg (shape acc) (result acc)
      run rest (thenRun acc (applyContract name a s))
    -- The transfer proof belongs to this entry and loop together. Only
    -- the body can share summaries with a loop reached by another entry.
    run (entry : (planOp -> Trip h) : rest) acc
      | Just proof <- transferPlan entry (planCode h) = do
          start <- advance entry acc
          loop <- traversal go (Just proof) h (shape start) (result start)
          run rest (thenRun start loop)
    -- Keep the branch flag correlated with the payload through the
    -- second test. Joining earlier can put a frame in the result slot.
    run ((planOp -> Trip h) : t : rest) acc
      | KPair KZero _ <- planCode h, KRepeat (KPair KZero _) <- planCode t = do
          paths <- once env go h (shape acc) (result acc) (advance t)
          run rest (thenRun acc paths)
    run (c:rest) acc = advance c acc >>= run rest
    advance c acc = thenRun acc <$> go c (shape acc) (result acc)
instruction _ _ (Primitive p) x m = liftEither (arithmetic p x m)
instruction env go (Trip h) x m
  | KPair KZero _ <- planCode h = once env go h x m pure
  | otherwise = traversal go Nothing h x m

-- An explicit stop flag allows at most one trip. With nonempty fuel
-- the first split is free. The body result can still cost B to split.
once :: Monad m => Analysis -> Summarize m -> CodePlan -> Shape -> Line
     -> (Summary -> m Summary) -> m Summary
once env go h x m continue = case first x of
  Empty -> continue skip
  Fork{} -> step
  Leaf{} -> alternative <$> continue skip <*> step
  where
    skip = let cost = splitCharge env x
           in Summary (second x) m m (tick <+> cost) cost []
    step = do
      s <- go h (second x) m
      let cost = splitCharge env (shape s)
      continue s {shape = second (shape s),work = tick <+> work s <+> cost,
                  allocation = allocation s <+> cost}

-- Only constrain the accumulator's outer length. A single element
-- may itself contain a much longer spine. Keep one entire upper bound
-- since taking coefficientwise minima need not be sound.
transferResult :: Transfer -> Shape -> Shape -> Shape
transferResult proof (Fork _ a b) out =
  let p = add (spine a) (spine b)
      rank n = let (c,d) = common n in (d,c)
      limit (Leaf k h n) | rank p < rank n = Leaf k h p
      limit other = other
      place OnLeft = fork (limit (first out)) Empty
      place OnRight = fork Empty (limit (second out))
  in case proof of
    Counted OnLeft -> place OnRight
    Counted OnRight -> place OnLeft
    Guarded _ Whole -> limit out
    Guarded _ (InField side) -> place side
transferResult _ _ out = out

traversal :: MonadError String m => Summarize m -> Maybe Transfer -> CodePlan
          -> Shape -> Line -> m Summary
traversal go proof body x m = do
  let seed = second x
      trips = spine (first x)
      -- Each retry drops a fork, a known zero or a numeral fact. The
      -- stable shape covers both zero trips and all body exits.
      close template = do
        h <- go body template input
        let joined = join template (second (shape h))
            next = rebase input joined
        if next == template then pure (h,joined) else close next
  (h,inv) <- close (rebase input seed)
  let (g,k) = common (result h)
      (delta,slope) = common (fields inv inv)
  unless (k <= 1 && slope <= 1) (throwError "loop body may grow magnitude multiplicatively")
  -- Only payload fields persist. Tuple wrappers and the control flag
  -- do not add to the logical spine growth on each trip.
  let generic = rebase (add (fields inv seed) (scale trips delta)) inv
      out = maybe generic (\p -> transferResult p seed generic) proof
      repeatCharge (Charge x y) | (a,0) <- common x, (b,0) <- common y =
        pure (Charge (scale trips a) (scale trips b))
      repeatCharge _ = throwError "nested traversal has size-dependent work per trip"
      -- Positive fuel and a continue flag make both payload splits
      -- free. Dropping fuel costs at most B. Rebuilding costs one
      -- unless this was the last node. A stop costs only its split.
      overhead = wide <+> tick
  time <- repeatCharge (tick <+> work h <+> overhead)
  cells <- repeatCharge (allocation h <+> overhead)
  -- Descriptor widths can still inherit the whole pair after a trim.
  let final = add m (scale trips (g+1))
      high = cover final (substitute final final final (peak h))
      -- Pay once for a potentially compressed last rebuild and the
      -- empty-fuel test and split. A guarded transfer stops before both.
      (endTime,endCells) = case proof of
        Just Guarded{} -> (free,free)
        _ -> (tick <+> wide <+> wide,wide <+> wide)
  pure (Summary out final high (endTime <+> time) (endCells <+> cells) (uses h))

-- For L >= 3, a+bL <= qL where q = b+ceil(a/3).
-- Therefore digits(a+bL) <= D + ceil(log2 q).
finish :: Summary -> [(Field,Formula)]
finish s =
  let (a,b) = common (peak s)
      q = max 1 (b + (a+2) `div` 3)
      extra = digits (q-1)
      price (Charge x y) =
        let (u,v) = common x
            (w,z) = common y
        in Formula (u+w*extra) w (v+z*extra) z
      cells = price (allocation s)
  in [(Time,price (work s)),(Space,cells),(Allocation,cells)]

-- Retain the more precise analysis of bounded computations. The
-- recurrence fallback bounds extra live space by total allocation.
bounds :: Model -> Term -> Either String [(Field,Formula)]
bounds model term = boundsFor model term (compilePlan (model == Digits) term)

boundsFor :: Model -> Term -> CodePlan -> Either String Bounds
boundsFor model term plan = case S.bounds model term of
  Right fs -> Right [(f,Formula a b 0 0) | (f,S.Affine a b) <- fs]
  Left reason -> case summarize (Universal []) plan (leaf Arbitrary input) input of
    Left why -> Left (reason ++ ", " ++ why)
    Right s -> Right (finish s)

-- A caller deciding one record knows both node counts. Keep them separate
-- in loop trip counts, while descriptions still inherit the full width.
-- Prepare the proof once. Only linear arithmetic and digit counts depend
-- on the record. Either analysis may succeed without the other.
timeBound :: Model -> Term -> Maybe (Natural -> Natural -> Natural)
timeBound model term = (\f s i -> timeUnits (f s i)) <$> upperUsage model term

-- Space is additional to the inherited reserve. The recurrence charges
-- cumulative allocation, which also covers peak fresh storage.
upperUsage :: Model -> Term -> Maybe (Natural -> Natural -> Usage)
upperUsage model term =
  let stateSize = Line 0 1 0 0
      inputSize = Line 0 0 1 0
      magnitude = Line 0 0 0 1
      fieldsOf k = fork (leaf k stateSize) (leaf k inputSize)
      boundary = fork (fieldsOf Numeral) (fieldsOf Arbitrary)
      plan = compilePlan (model == Digits) term
      precise = summarize Admission plan boundary magnitude
      general = do
        fs <- either (const Nothing) Just (boundsFor model term plan)
        t <- lookup Time fs
        s <- lookup Space fs
        a <- lookup Allocation fs
        pure $ \ns ni -> let at = atSize (size ns ni) in Usage (at t) (at s) (at a)
      size s i = 2*(s+i)+3
      price r s i =
        let at (Line a b c d) = a + b*s + c*i + d*size s i
            width = digits (at (peak r))
            cost (Charge fixed wide) = at fixed + at wide * width
            cells = cost (allocation r)
        in Usage (cost (work r)) cells cells
      tighter (Usage t s a) (Usage u p b) = Usage (min t u) (min s p) (min a b)
  in case precise of
    Left _ -> general
    Right r -> case general of
      Nothing -> Just (price r)
      Just f -> Just (\s i -> tighter (f s i) (price r s i))

analyze :: Model -> Contracts -> CodePlan -> Either String Summary
analyze model contracts =
  let env = [(name,c) | (name,c@(Contract m _ _ _)) <- contracts, m == model]
  in \plan -> summarize (Universal env) plan (leaf Arbitrary input) input

-- Try composition before expanding the whole cost program. A contract
-- can lose caller-specific facts, so retain the ordinary proof fallback.
boundsWith :: Model -> Contracts -> Term -> Either String ([(Field,Formula)],[String])
boundsWith model contracts term = case analyze model contracts plan of
  Right s | not (null (uses s)) -> Right (finish s,uses s)
  _ -> (,[]) <$> boundsFor model term plan
  where plan = compilePlan (model == Digits) term

type Bounds = [(Field,Formula)]
type Growth = (Natural,Natural,Natural,Natural)

coefficients :: Formula -> Growth
coefficients (Formula a b c d) = (d,c,b,a)

growth :: Bounds -> [Growth]
growth bs = [coefficients f | field <- [Time,Space,Allocation], Just f <- [lookup field bs]]

fits :: Bounds -> Bounds -> Bool
fits caps bs = all (\(field,limit) -> maybe False (`within` limit) (lookup field bs)) caps

-- Order whole callers without building predictors. The final analysis
-- can still succeed for unknown or over-budget estimates.
extractionEstimate :: Model -> Contracts -> Term -> Either String Bounds
extractionEstimate model contracts = fmap finish . analyze model contracts . compilePlan (model == Digits)

extractionOrder :: Model -> Contracts -> Bounds -> [(Term,a)] -> [a]
extractionOrder model contracts caps callers =
  paretoOrder caps [(extractionEstimate model contracts term,x) | (term,x) <- callers]

-- Estimates have the same three fields and arrive in size order.
-- Retain one representative per nondominated profile first, followed
-- by the remaining implementations as backups for later expansions.
paretoOrder :: Bounds -> [(Either String Bounds,a)] -> [a]
paretoOrder caps estimates = prioritize feasible ++ unknown ++ prioritize over
  where
    unknown = [x | (Left _,x) <- estimates]
    (feasible,over) = partition (fits caps . fst) [(bs,x) | (Right bs,x) <- estimates]
    prioritize xs =
      let (front,backups) = sweep [] (sortOn (growth . fst) xs)
      in map snd (spread front ++ backups)

    -- A strict improvement under 'within' sorts earlier by growth.
    -- Compare against the actual formulas, since bounds can cross.
    sweep _ [] = ([],[])
    sweep seen (entry@(bs,_):rest)
      | any (fits bs) seen = let (fs,bs') = sweep seen rest in (fs,entry:bs')
      | otherwise = let (fs,bs') = sweep (bs:seen) rest in (entry:fs,bs')

    -- A narrow beam gets the time leader, then the space and allocation
    -- leaders if distinct. Break ties by growth, then original size order.
    spread [] = []
    spread front =
      let best field = minimumBy (comparing (fmap coefficients . lookup field . fst)) front
      in nubBy ((==) `on` fst) (map best [Time,Space,Allocation] ++ front)

select :: [(Field,Formula)] -> [Either String [(Field,Formula)]] -> Maybe Int
select caps results =
  let feasible = [(i,bs) | (i,Right bs) <- zip [0..] results, fits caps bs]
  in case feasible of
       [] -> Nothing
       _ -> Just (fst (minimumBy (comparing (growth . snd)) feasible))

-- | Mandatory work in traversals that move a spine into an accumulator.
-- Prove a lower bound on modeled execution, hence on the time report.
module Core.LowerBound (timeLowerBound, lowerUsage) where

import Control.Monad.State.Strict (State, modify', runState)
import Numeric.Natural (Natural)
import Core.Cost (Model(..))
import Core.Library (Code(..), Prim(..), compile)
import Core.Report (Usage(..))
import Core.Term (Term)
import Core.Value

-- On trip j of n, Source is nonempty, Rest is its actual tail and
-- Count is the numeral j. Keep Source distinct from reconstructed pairs.
data Symbol = Source | Rest | Count | Next | Stack | Nil | Cons Symbol Symbol | Unknown

-- Fixed units, digits of j, tail projections of Source and mandatory
-- pair constructions. Each construction allocates at least one unit.
data Work = Work !Natural !Natural !Natural !Natural

charge :: Natural -> Natural -> Natural -> Natural -> State Work ()
charge a b c k = modify' $ \(Work x y z p) -> Work (x+a) (y+b) (z+c) (p+k)

run :: Code -> Symbol -> State Work Symbol
run (KSeq cs) v = steps cs v
  where
    steps [] x = pure x
    -- If the first test is empty, the second one-shot runs on the
    -- saved argument. Otherwise the first body disables the second.
    -- Only charge work common to both possibilities.
    steps (KRepeat (KPair KZero (KPair KZero g)) : KRepeat (KPair KZero f) : rest)
          (Cons Unknown seed@(Cons Cons{} arg)) = do
      let (_,Work a b c k) = runState (run f arg) (Work 4 0 0 1)
          (_,Work p q r l) = runState (run g seed) (Work 6 0 0 2)
      charge (min a p) (min b q) (min c r) (min k l)
      steps rest Unknown
    steps (k:ks) x = run k x >>= steps ks
run KZero _ = charge 1 0 0 0 >> pure Nil
run KFst (Cons l _) = charge 1 0 0 0 >> pure l
run KSnd (Cons _ r) = charge 1 0 0 0 >> pure r
run KSnd Source = charge 0 0 1 0 >> pure Rest
run (KPair a b) v = do
  l <- run a v
  r <- run b v
  case (l,r) of
    (Nil,Count) -> charge 0 1 0 1 >> pure Next
    _ -> charge 1 0 0 1 >> pure (Cons l r)
-- The zero case returns 1 without allocation. Otherwise the work and
-- result allocation each cost at least digits(j).
run (KPrim PAdd) (Cons (Cons Nil Nil) Count) = charge 1 2 0 0 >> pure Next
-- Nonempty right argument: one unit each for the instruction,
-- spine work and fresh result. Divmod always constructs a pair.
run (KPrim PAdd) (Cons _ Cons{}) = charge 3 0 0 1 >> pure Unknown
run (KPrim PDivmod) _ = charge 2 0 0 1 >> pure Unknown
run (KRepeat (KPair KZero f)) (Cons test seed) = case test of
  Nil -> charge 1 0 0 0 >> pure seed
  Source -> step
  Cons{} -> step
  _ -> charge 1 0 0 0 >> pure Unknown
  where
    -- Test, zero flag, and construction of the body result.
    step = charge 3 0 0 1 >> run f seed
-- For a nested loop with positive fuel, its first body is mandatory.
-- Ignore subsequent trips and forget the result.
run (KRepeat body) (Cons Cons{} seed) =
  charge 1 0 0 0 >> run body seed >> pure Unknown
-- Every other single instruction costs at least one, including the
-- first fuel test of a repeat. Do not infer its result.
run _ _ = charge 1 0 0 0 >> pure Unknown

-- Each successful trip tests fuel, takes its tail and rebuilds the
-- loop pair. The original fuel is either Source or (0,Source).
data Move = Increment Work | Push Work

-- A traversal can carry an environment alongside the source spine.
-- Forget that field on every trip, including the final empty one.
data Cursor = Plain | WithEnv

cursor :: Cursor -> Symbol -> Symbol
cursor Plain s = s
cursor WithEnv s = Cons Unknown s

move :: Cursor -> Code -> Maybe Move
move form body = case trip Count of
  (Cons Cons{} (Cons r Next),work) | advances form r -> Just (Increment work)
  -- An arbitrary pushed element preserves length but can destroy
  -- compression. Recheck without any numeral facts about the stack.
  _ -> case trip Stack of
    (Cons Cons{} (Cons r (Cons _ Stack)),work) | advances form r -> Just (Push work)
    _ -> Nothing
  where
    trip acc = runState (run body (Cons (cursor form Source) acc)) (Work 2 0 1 1)
    advances Plain Rest = True
    advances WithEnv (Cons _ Rest) = True
    advances _ _ = False

-- The extra fuel node runs the body once on empty input. Require a
-- stop flag and the original accumulator paired with zero for unwind.
guarded :: Code -> Code -> Code -> Maybe (Move,Usage)
guarded src seed body = do
  form <- case seed of
    _ | seed == src -> Just Plain
    KPair _ s | s == src -> Just WithEnv
    _ -> Nothing
  down <- move form body
  case runState (run body (Cons (cursor form Nil) Stack)) (Work 1 0 0 0) of
    (Cons Nil (Cons Stack Nil),Work t _ _ k) -> Just (down,Usage t (min 1 k) k)
    _ -> Nothing

numeralResult :: Move -> Bool
numeralResult (Increment _) = True
numeralResult (Push _) = False

-- Mandatory time and allocation add across instructions. Simultaneous
-- storage need only cover the largest individual peak.
combine :: Usage -> Usage -> Usage
combine (Usage t s a) (Usage u p b) = Usage (t+u) (max s p) (a+b)

-- Sum digits(j) for 0 <= j < n by counting the values >= each power of two.
-- Both j and n-j-1 run through this range. For guarded fuel the tail
-- is one node longer, so the same lower bound still holds.
price :: (Move,Usage) -> Maybe Move -> (Natural,Bool) -> Usage
price (down,exit) up (n,compressed) =
  let d = digits n
      total = n*d + 1 - 2^d
      loop numeric movement =
        let Work a b c k = case movement of Increment w -> w; Push w -> w
            -- Each numeral tail allocates its digits. An ordinary
            -- projection still costs time but may allocate nothing.
            cells = if numeric then c*total else 0
        in Usage (a*n + b*total + max (c*n) cells) 0 (k*n + cells)
      -- The guarded descent builds a fresh spine of length n from
      -- zero. Even complete compression takes digits(n) live units.
      descent = (loop compressed down) {extraSpace = d}
      unwind u = combine (Usage 1 0 0) (loop (numeralResult down) u)
  in combine exit (maybe descent (combine descent . unwind) up)

-- Follow projections, constructors and proved spine lengths. Never
-- evaluate an arbitrary computation to obtain a traversal argument.
data Origin = Direct (Val -> Val) | Fields Origin Origin
            | Spine (Val -> (Natural,Bool)) | Lost

project :: Origin -> Code -> Origin
project _ KZero = Spine (const (0,True))
project arg (KPair f g) = Fields (project arg f) (project arg g)
project (Direct f) KFst = Direct (fstV . f)
project (Direct f) KSnd = Direct (sndV . f)
project (Fields a _) KFst = a
project (Fields _ b) KSnd = b
project arg (KSeq cs) = foldl' project arg cs
project _ _ = Lost

spine :: Origin -> Maybe (Val -> (Natural,Bool))
spine (Direct f) = Just $ \x -> case f x of
  N n -> (n,True)
  v -> (spineLen v,False)
spine (Spine f) = Just f
-- Each constructor adds one node even if its head is unknown. Do not
-- assume the resulting spine is compressed.
spine (Fields _ r) = do
  tailSize <- spine r
  pure (\x -> (1 + fst (tailSize x),False))
spine _ = Nothing

-- Pair branches always run. The guarded transfer proves the final
-- empty-source trip returns (count,0), so the optional second loop
-- starts with exactly n fuel nodes and a fresh zero accumulator.
lower :: Origin -> Code -> State [Val -> Usage] Origin
lower x (KPair f g) = Fields <$> lower x f <*> lower x g
lower x (KSeq cs) = chain x cs
  where
    chain v [] = pure v
    chain v (KPair (KPair KZero src) (KPair seed KZero) : KRepeat body : rest)
      | Just arg <- spine (project v src)
      , Just down <- guarded src seed body = case rest of
          KPair KFst (KSeq []) : KRepeat h : KSnd : more | Just up <- move Plain h -> do
            modify' ((price down (Just up) . arg):)
            -- The unwind preserves length. A later traversal can use
            -- this fact, without evaluating or projecting its elements.
            chain (Spine (\b -> (fst (arg b),numeralResult up))) more
          _ -> do
            modify' ((price down Nothing . arg):)
            chain Lost rest
    chain v (k:ks) = lower v k >>= \w -> chain w ks
lower x code = pure (project x code)

-- | Prepare once, then supply the same boundary as the predictor.
timeLowerBound :: Model -> Term -> Maybe (Val -> Natural)
timeLowerBound model term = (timeUnits .) <$> traversalFloor (compile (model == Digits) term)

traversalFloor :: Code -> Maybe (Val -> Usage)
traversalFloor code = case runState (lower (Direct id) code) [] of
  (_,[]) -> Nothing
  (_,checks) -> let base = straightLine code
                in Just (\x -> foldl' combine base [f x | f <- checks])

-- All instructions outside repeats run. Loop charges include their
-- own tests and bodies, but never entry code or caller projections.
straightLine :: Code -> Usage
straightLine (KPair f g) = combine (Usage 1 1 1) (combine (straightLine f) (straightLine g))
straightLine (KSeq cs) = foldl' combine (Usage 0 0 0) (map straightLine cs)
straightLine KRepeat{} = Usage 0 0 0
straightLine _ = Usage 1 0 0

lowerUsage :: Model -> Term -> Val -> Usage
lowerUsage model term =
  let code = compile (model == Digits) term
  in case traversalFloor code of
       Nothing -> const (straightLine code)
       Just f -> f

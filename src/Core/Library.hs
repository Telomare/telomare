{-# LANGUAGE DeriveAnyClass #-}
-- | The library of defining terms (spec 7.2, Appendix A.2).
module Core.Library
  ( Prim (..), allPrims, primName, primTerm
  , addT, monusT, mulT, ltT, eqT, divmodT
  , Code (..), compile, primChains, matchPrim, matchBranch
  , CodeF(..), foldCompiled, primitiveFactors, matchPrefix
  , CodePlan, planId, planOp, planCode, indexCode, compilePlan, foldPlans, matchPlanBranch
  , memoPlan, foldTermPlans
  , primVal
  ) where

import Control.Monad (guard, void, zipWithM_)
import Control.Monad.State.Strict (StateT, gets, runState, evalState, evalStateT, get, put, lift)
import Data.Bifunctor (first)
import Data.Foldable (toList)
import Data.Functor.Identity (runIdentity)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import qualified Data.IntMap as IM
import qualified Core.Dag as D
import Core.Sharing (importShared)
import Core.Syntax (Node(..), Factor(..), factors, view, conditional, PathStep(..), simplePath)
import Data.Binary (Binary)
import GHC.Generics (Generic)
import Data.List (sortOn, isPrefixOf)
import Numeric.Natural (Natural)

import Core.Term
import Core.Value

data Prim = PAdd | PMonus | PMul | PLt | PEq | PDivmod
  deriving (Eq, Ord, Show, Enum, Bounded, Generic, Binary)

allPrims :: [Prim]
allPrims = [minBound .. maxBound]

primName :: Prim -> String
primName p = case p of
  PAdd -> "add"; PMonus -> "monus"; PMul -> "mul"
  PLt -> "lt"; PEq -> "eq"; PDivmod -> "divmod"

primTerm :: Prim -> Term
primTerm p = case p of
  PAdd -> addT; PMonus -> monusT; PMul -> mulT
  PLt -> ltT; PEq -> eqT; PDivmod -> divmodT

addT, monusT, mulT, ltT, eqT, divmodT, dmstep :: Term
addT   = swap >>> Repeat (go suc)
monusT = swap >>> Repeat (go Snd)
mulT   = Pair Snd (Pair Fst Zero) >>> Repeat (go (Pair Fst (swap >>> addT))) >>> Snd
ltT    = swap >>> monusT >>> bool
eqT    = Pair monusT (swap >>> monusT) >>> cond Fst (cond Snd one Zero) Zero
divmodT =
  cond Snd
       (Pair Zero Fst)
       (Pair Fst (Pair Zero Id) >>> Repeat dmstep >>> Pair Fst (Snd >>> Fst))
dmstep =
  cond (Snd >>> ltT)
               (go (Pair (Fst >>> suc) (Snd >>> Pair monusT Snd)))
               (stop Id)

-- | Terms prepared for execution. With intrinsics enabled, occurrences of
-- the defining terms are replaced by 'KPrim' (7.1).
data Code
  = KZero | KFst | KSnd
  | KPair Code Code
  | KRepeat Code
  | KSeq [Code]
  | KPrim Prim
  deriving (Eq, Show)

-- A single instruction with its children already compiled. Whole-program
-- consumers can produce an analysis alongside Code without walking Code.
data CodeF a = Constant | First | Second | Both a a | Trip a
             | Sequence [a] | Primitive Prim
  deriving (Eq, Ord, Functor, Foldable, Traversable)

code :: CodeF Code -> Code
code op = case op of
  Constant -> KZero
  First -> KFst
  Second -> KSnd
  Both a b -> KPair a b
  Trip h -> KRepeat h
  Sequence cs -> KSeq cs
  Primitive p -> KPrim p

codeView :: Code -> CodeF Code
codeView c = case c of
  KZero -> Constant
  KFst -> First
  KSnd -> Second
  KPair a b -> Both a b
  KRepeat h -> Trip h
  KSeq cs -> Sequence cs
  KPrim p -> Primitive p

-- | A structural instruction ID is local to one plan table. Keep the
-- ordinary Code view for consumers that don't need node identities.
data CodePlan = CodePlan !Int (CodeF CodePlan) Code

-- Cross-plan comparisons (e.g. an imported contract and its caller)
-- cannot compare local IDs directly. Both tables are interned, so each
-- left ID must consistently match a single right ID.
instance Eq CodePlan where
  a == b = isJust (evalStateT (match a b) IM.empty)
    where
      match x y = do
        seen <- get
        case IM.lookup (planId x) seen of
          Just j -> guard (j == planId y)
          Nothing -> do
            let p = planOp x
                q = planOp y
            guard (void p == void q)
            put $! IM.insert (planId x) (planId y) seen
            zipWithM_ match (toList p) (toList q)

planId :: CodePlan -> Int
planId (CodePlan i _ _) = i

planOp :: CodePlan -> CodeF CodePlan
planOp (CodePlan _ op _) = op

planCode :: CodePlan -> Code
planCode (CodePlan _ _ c) = c

-- | Keep one context table for a traversal of a compiled plan. Only
-- cache operations with children or a primitive definition to analyze.
memoPlan :: (Monad m, Ord ctx)
         => (D.Query CodePlan ctx m a -> D.Query (CodeF CodePlan) ctx m a)
         -> (D.Query CodePlan ctx m a -> D.Memo ctx a m b)
         -> m b
memoPlan visit = D.memoWhen reusable planId (\go -> visit go . planOp)
  where
    reusable node = case planOp node of
      Both{} -> True
      Trip{} -> True
      Sequence (_:_) -> True
      Primitive{} -> True
      _ -> False

type Plans a = M.Map (CodeF Int) (CodePlan,a)

internPlan :: Monad m => (CodeF (CodePlan,a) -> m a) -> CodeF (CodePlan,a)
           -> StateT (Plans a) m (CodePlan,a)
internPlan analyze inputs = do
  plans <- get
  let op = fmap fst inputs
      key = fmap planId op
  case M.lookup key plans of
    Just result -> pure result
    Nothing -> do
      a <- lift (analyze inputs)
      let !plan = CodePlan (M.size plans) op (code (fmap planCode op))
          result = (plan,a)
      put $! M.insert key result plans
      pure result

-- | Import standalone Code with the same interner used by the compiler.
indexCode :: Code -> CodePlan
indexCode root = fst (evalState (importShared codeView (internPlan (const (pure ()))) root) M.empty)

-- The interpreter keeps its lazy input. Only whole-program passes build
-- a DAG. They use the same lowering rules, including the flat branch
-- sequence recognized by the arena backend.
compile :: Bool -> Term -> Code
compile intr = snd . rec . canon
  where
    rec = lower view library code rec
    library = [(p, factors view (canon (primTerm p))) | intr, (p,_) <- primChains]

-- Match primitive prefixes by local IDs, including inside longer chains.
primitiveFactors :: D.Build [(Prim,[Factor Int])]
primitiveFactors = mapM entry primChains
  where
    entry (p,_) = do
      i <- D.intern (canon (primTerm p))
      nodes <- gets D.dNodes
      pure (p,factors (nodes IM.!) i)

-- Compile each distinct subprogram once. A derived control or a library
-- prefix can also produce the same instruction in several different
-- chains. Intern those by child IDs before running the analysis, especially
-- for loops whose body needs demand and provenance proofs.
foldCompiled :: Monad m => Bool -> (CodeF (Code,a) -> m a) -> D.Graph -> m a
foldCompiled intr analyze = foldPlans intr (analyze . fmap (first planCode))

-- | Like 'foldCompiled', retaining child IDs for further analyses.
foldPlans :: Monad m => Bool -> (CodeF (CodePlan,a) -> m a) -> D.Graph -> m a
foldPlans intr analyze (D.Graph root d) =
  snd <$> buildPlans analyze library (D.Graph root table)
  where (library,table) = if intr then runState primitiveFactors d else ([],d)

-- | For a fresh term we can share the immutable library table across
-- compilations. Graph callers above already have an assigned ID space.
foldTermPlans :: Monad m => Bool -> (CodeF (CodePlan,a) -> m a) -> Term -> m a
foldTermPlans intr analyze term = snd <$> termPlans intr analyze term

-- | Lower once for analyses that start at the root with an input context.
compilePlan :: Bool -> Term -> CodePlan
compilePlan intr = fst . runIdentity . termPlans intr (const (pure ()))

primitiveTable :: ([(Prim,[Factor Int])], D.Dag)
primitiveTable = runState primitiveFactors D.emptyDag

termPlans :: Monad m => Bool -> (CodeF (CodePlan,a) -> m a) -> Term -> m (CodePlan,a)
termPlans intr analyze term = case simplePath term of
  Just steps -> evalStateT (pack emit (map (emit . atom) steps)) M.empty
  Nothing -> buildPlans analyze library (D.Graph root table)
  where
    (library,seed) = if intr then primitiveTable else ([],D.emptyDag)
    (root,table) = runState (D.internCanonical term) seed
    emit actions = sequenceA actions >>= internPlan analyze
    atom TakeLeft = First
    atom TakeRight = Second
    atom Clear = Constant

buildPlans :: Monad m => (CodeF (CodePlan,a) -> m a) -> [(Prim,[Factor Int])]
           -> D.Graph -> m (CodePlan,a)
buildPlans analyze library (D.Graph root d) =
  evalStateT (D.memoNodes visit root) M.empty
  where
    nodes = D.dNodes d
    visit rec i = snd (build i)
      where
        build = lower (nodes IM.!) library emit child
        child j = (fst (build j),rec j)
    emit actions = sequenceA actions >>= lift . internPlan analyze

pack :: (CodeF a -> a) -> [a] -> a
pack _ [c] = c
pack emit cs = emit (Sequence cs)

lower :: Eq a => (a -> Node a) -> [(Prim,[Factor a])]
      -> (CodeF b -> b) -> (a -> ([b],b)) -> a -> ([b],b)
lower at library emit child t = (cs,pack emit cs)
  where
    -- A conditional prepends a projection to its nonzero arm. Keep the
    -- flat instructions available even when pack removes a singleton.
    cs = instructions (factors at t)
    rec = snd . child
    sequenceOf = fst . child
    instructions [] = []
    instructions ts@(part : rest)
      | Just (p,n) <- matchPrefix library ts =
          emit (Primitive p) : instructions (drop n ts)
      | otherwise = case part of
          Branch p f g -> branch (rec p) (rec f) (sequenceOf g) ++ instructions rest
          Loop h -> trip (rec h) : instructions rest
          Plain u -> single u : instructions rest
    zero = emit Constant
    ident = pack emit []
    second = emit Second
    pair a b = emit (Both a b)
    trip = emit . Trip
    flag = pair zero zero
    branch p f gs =
      [pair p (pair flag ident), trip (pair zero (pair zero (pack emit (second:gs)))),
       trip (pair zero f)]
    single u = case at u of
      NZero -> zero
      NFst -> emit First
      NSnd -> second
      NPair a b -> pair (rec a) (rec b)
      NIter h -> case at h of
        NId -> second
        NZero -> trip (pair zero zero)
        -- Inactive states are fixed points. Test the updated state before
        -- decrementing fuel, retaining the entire state on exit.
        NComp a r | NComp b c <- at r, Just (p,f,g) <- conditional at a b c
                  , NFst <- at p, NId <- at f ->
          let first = emit First
              body = pack emit (sequenceOf g ++ [pair first ident])
          in pack emit (branch (pack emit [second,first]) second [trip body])
        _ -> trip (pair flag (rec h))
      NId -> ident
      NComp{} -> rec u

-- | Recover both arms on the original argument only for the complete
-- conditional emitted by compile. The nonzero arm skips its saved tag.
matchBranch :: [Code] -> Maybe (Code,Code,Code,[Code])
matchBranch cs = do
  (p,f,no,rest) <- branchParts codeView cs
  pure (p,f,KSeq no,rest)

-- Stripping the saved tag leaves a sequence of existing instructions.
-- Keep their IDs instead of synthesizing a new sequence node.
matchPlanBranch :: [CodePlan] -> Maybe (CodePlan,CodePlan,[CodePlan],[CodePlan])
matchPlanBranch = branchParts planOp

branchParts :: (a -> CodeF a) -> [a] -> Maybe (a,a,[a],[a])
branchParts at (start:no:yes:rest)
  | Both p tagged <- at start
  , Both flag ident <- at tagged
  , Both l r <- at flag
  , Constant <- at l, Constant <- at r
  , Sequence [] <- at ident
  , Just saved <- stopped no
  , Both z g <- at saved, Constant <- at z
  , Just f <- stopped yes = case at g of
      Second -> Just (p,f,[],rest)
      Sequence (s:cs) | Second <- at s -> Just (p,f,cs,rest)
      _ -> Nothing
  where
    stopped t
      | Trip h <- at t, Both z body <- at h, Constant <- at z = Just body
      | otherwise = Nothing
branchParts _ _ = Nothing

-- | The defining terms as canonical chains, longest first, so that lt wins
-- over the monus inside it.
primChains :: [(Prim, [Term])]
primChains = sortOn (negate . length . snd)
               [ (p, chain (canon (primTerm p))) | p <- allPrims ]

-- | Does this chain start with a defining term? Returns its length.
matchPrim :: [Term] -> Maybe (Prim, Int)
matchPrim = matchPrefix primChains

matchPrefix :: Eq a => [(Prim,[a])] -> [a] -> Maybe (Prim,Int)
matchPrefix library ts = case [ (p, length pc) | (p, pc) <- library, pc `isPrefixOf` ts ] of
  r : _ -> Just r
  [] -> Nothing

-- | Native meaning of each intrinsic, equal to its defining term on every
-- value (7.4a), including values that are not numerals (A.4).
primVal :: Prim -> Val -> Val
primVal p x = case p of
  PAdd    -> consZeros lb a
  PMonus  -> dropSpine lb a
  PMul    -> N (la * lb)
  PLt     -> N (if la < lb then 1 else 0)
  PEq     -> N (if la == lb then 1 else 0)
  PDivmod
    | isZero b  -> pairV zeroV a
    | otherwise -> let q = la `div` lb in pairV (N q) (dropSpine (q * lb) a)
  where
    a = fstV x
    b = sndV x
    la = spineLen a
    lb = spineLen b

consZeros :: Natural -> Val -> Val
consZeros k (N m) = N (m + k)
consZeros 0 v     = v
consZeros k v     = consZeros (k - 1) (P (N 0) v)

dropSpine :: Natural -> Val -> Val
dropSpine k (N m)   = N (if m > k then m - k else 0)
dropSpine 0 v       = v
dropSpine k (P _ b) = dropSpine (k - 1) b

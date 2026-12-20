-- Extract a separate validity question for every check in the original IR.
-- Unknown computations lose precision. No call discharges a callee's goals.
module Extract (Goal(..), Summary(..), Condition(..), extract, obligations, induction, sample) where

import Control.Monad (foldM,when)
import Control.Monad.State.Strict
import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.IntMap.Strict as IM
import qualified Data.IntSet as IS
import qualified Data.Map.Strict as M
import Numeric.Natural (Natural)
import Core.Library (Prim(..))
import Surface.IR
import Surface.Linear
import qualified Surface.Shape as Shape
import Logic

data Goal = Goal Int Oblig Problem deriving Show

data Condition = Always | OnList | OnNat deriving (Eq,Show)
data Summary = Affine Natural Natural | Recognizes | Produces Condition deriving (Eq,Show)

predict :: Natural -> Natural -> [Value] -> Lin
predict base delta args = ladd (lconst (toInteger base))
  (lscale (toInteger delta) (foldr (ladd . len) zero args))

-- An unknown tree's variable denotes its right-spine length. Even equal
-- lengths don't identify two trees. Only projections of the same tree
-- share their unknowns.
data Value = Num Lin | Pair Value Value | Tree Int | Flag Int Formula
-- Numerals are canonical. Tree and flag identifiers name particular
-- values. Skip constructed pairs so a shared DAG never expands into a key.
type Key = Either Lin Int

key :: Value -> Maybe Key
key (Num n) = Just (Left n)
key (Tree i) = Just (Right i)
key (Flag i _) = Just (Right i)
key Pair{} = Nothing

data Table = Table
  { next :: !Int, defs :: IM.IntMap (IS.IntSet,Formula)
  , fields :: M.Map (Int,Bool) Value
  , calls :: M.Map (Either Prim Int,[Key]) Value, goals :: [Goal], unfolds :: !Int
  , parents :: [Lin], rank :: (Int,Lin)
  , requiresZero :: IM.IntMap Int, shapes :: Shape.Claims
  , joins :: IM.IntMap (Formula,Value,Value), shareCalls :: Bool }
type Build = State Table
type Env = M.Map Name Value

fresh :: Build Int
fresh = do
  i <- gets next
  modify' (\s -> s { next = i+1 })
  pure i

-- Keep definitions separate from assumptions. Their variables are fresh
-- and they describe total operations on arbitrary trees.
define :: (Lin -> Formula) -> Build Int
define relation = do
  i <- fresh
  record [i] (relation (lvar i))
  pure i

-- A joint definition is needed even if only one output is used.
record :: [Int] -> Formula -> Build ()
record ids f = modify' $ \s ->
  let keys = IS.fromList ids
  in s { defs = IM.union (IM.fromSet (const (keys,f)) keys) (defs s) }

zero, one :: Lin
zero = lconst 0
one = lconst 1

len :: Value -> Lin
len (Num n) = n
len (Pair _ b) = ladd one (len b)
len (Tree i) = lvar i
len (Flag i _) = lvar i

row :: Lin -> Formula
row l = case isConst l of
  Just c -> if c >= 0 then All [] else Any []
  Nothing -> Row l

neg :: Formula -> Formula
neg (Row l) = row (lsub (lconst (-1)) l)
neg (All xs) = Any (map neg xs)
neg (Any xs) = All (map neg xs)

nz :: Value -> Formula
nz Pair{} = All []
nz (Flag _ f) = f
nz v = row (lsub (len v) one)

-- Use a disjoint variable namespace for numeral status. Nonzero is
-- true. A zero-length tree is always the numeral zero.
numeric :: Value -> Formula
numeric t@(Tree i) = Any [neg (nz t),row (lsub (lvar (-1-2*i)) one)]
numeric (Pair h t) = All [neg (nz h),numeric t]
numeric _ = All []

preserve :: Value -> Value -> Build Value
preserve a b@(Tree i) = do
  record [-1-2*i] (Any [neg (numeric a),numeric b])
  pure b
preserve _ b = pure b

-- A numeral consists of zero heads, all of them numerals themselves.
each :: Value -> Formula
each t@(Tree i) = Any [numeric t,row (lsub (lvar (-2-2*i)) one)]
each (Pair h t) = All [numeric h,each t]
each _ = All []

requires :: Condition -> Value -> Formula
requires Always _ = All []
requires OnList t = each t
requires OnNat t = numeric t

summarize :: Maybe Summary -> [Value] -> Build Value
summarize (Just (Affine a b)) args = Tree <$> define (equal (predict a b args))
summarize (Just Recognizes) [a] = flag (each a)
summarize (Just (Produces c)) [a] = do
  i <- fresh
  record [-2-2*i] (Any [neg (requires c a),each (Tree i)])
  pure (Tree i)
summarize _ _ = Tree <$> fresh

equal :: Lin -> Lin -> Formula
equal x y | Just n <- isConst (lsub x y) = if n == 0 then All [] else Any []
equal x y = All [row (lsub x y),row (lsub y x)]

choose :: Formula -> Formula -> Formula -> Formula
choose c a b = Any [All [c,a],All [neg c,b]]

flag :: Formula -> Build Value
flag (All []) = pure (Num one)
flag (Any []) = pure (Num zero)
flag f = do
  i <- define (\n -> choose f (equal n one) (equal n zero))
  pure (Flag i f)

select :: Formula -> Value -> Value -> Build Value
select (All []) a _ = pure a
select (Any []) _ b = pure b
select c (Flag _ f) (Num b) | b == zero = flag (All [c,f])
select c (Num a) (Num b)
  | a == b = pure (Num a)
  | a == one && b == zero = flag c
  | a == zero && b == one = flag (neg c)
select c a b = do
  i <- define (\n -> choose c (equal n (len a)) (equal n (len b)))
  modify' (\s -> s {joins=IM.insert i (c,a,b) (joins s)})
  pure (Tree i)

-- A sufficient condition only. Distinct unknowns might still be equal.
-- Stop following a shared decision tree after a bounded number of nodes.
same :: Value -> Value -> Build Formula
same a b = do
  choices <- gets joins
  let go :: Value -> Value -> State Int Formula
      go x y = do
        left <- get
        if left == 0 then pure (Any []) else do
          put (left-1)
          case (x,y) of
            _ | Just k <- key x, key y == Just k -> pure (All [])
            (Num m,Num n) -> pure (equal m n)
            (Pair h t,Pair u v) -> All <$> sequence [go h u,go t v]
            (Tree i,_) | Just r <- IM.lookup i choices -> split r y
            (_,Tree i) | Just r <- IM.lookup i choices -> split r x
            _ -> pure (Any [])
      split (c,u,v) z = do
        yes <- go u z
        no <- go v z
        pure (All [Any [neg c,yes],Any [c,no]])
  pure (evalState (go a b) 256)

-- max(0,x) is a choice of linear constraints.
clamp :: Lin -> Build Lin
clamp x = case isConst x of
  Just n -> pure (lconst (max 0 n))
  Nothing -> lvar <$> define (\n -> choose (row x) (equal n x) (equal n zero))

project :: Bool -> Value -> Build Value
project right (Pair l r) = pure (if right then r else l)
project _ Flag{} = pure (Num zero)
project False Num{} = pure (Num zero)
project True (Num l) = Num <$> clamp (lsub l one)
project right t@(Tree i) = do
  prior <- gets (M.lookup (i,right) . fields)
  case prior of
    Just v -> pure v
    Nothing -> do
      joined <- gets (IM.lookup i . joins)
      v <- case joined of
        Just (c,a,b) -> do
          u <- project right a
          w <- project right b
          select c u w
        Nothing | right -> do
          j <- define (\n -> choose (nz t) (equal (ladd n one) (len t)) (equal n zero))
          preserve t (Tree j)
        Nothing -> do
          j <- define (\n -> Any [neg (numeric t),equal n zero])
          record [-1-2*j] (Any [neg (each t),numeric (Tree j)])
          pure (Tree j)
      modify' (\s -> s { fields = M.insert (i,right) v (fields s) })
      pure v

primitive :: Prim -> Value -> Value -> Build Value
primitive p a b = case p of
  PLt | x == zero -> flag (nz b)
      | y == zero -> flag (Any [])
  PEq | x == zero -> flag (neg (nz b))
      | y == zero -> flag (neg (nz a))
  PLt -> flag (row (lsub (lsub y x) one))
  PEq -> flag (equal x y)
  PAdd | Just k <- isConst y, k > 0, not (numeral a) -> do
    tailV <- if k == 1 then pure a else likeFirst (ladd x (lconst (k-1)))
    pure (Pair (Num zero) tailV)
  PAdd -> likeFirst (ladd x y)
  PMonus -> clamp (lsub x y) >>= likeFirst
  PMul | Just k <- isConst x -> pure (Num (lscale k y))
       | Just k <- isConst y -> pure (Num (lscale k x))
       | otherwise -> Num . lvar <$> fresh
  PDivmod -> do
    i <- fresh
    r <- fresh
    let q = lvar i
        z = lvar r
    record [i,r] (choose (nz b)
          (All ([row (lsub (lsub y z) one),row (lsub x q),row (lsub x z)] ++
                [equal x (ladd (lscale k q) z) | Just k <- [isConst y]]))
          (All [equal q zero,equal z x]))
    Pair (Num q) <$> preserve a (Tree r)
  where
    x = len a
    y = len b
    numeral Num{} = True
    numeral Flag{} = True
    numeral _ = False
    likeFirst n = case a of
      Num{} -> pure (Num n)
      Flag{} -> pure (Num n)
      _ -> (Tree <$> define (equal n)) >>= preserve a

-- Follow definitions backwards from this goal and its local premises.
-- Definitions mention only earlier variables apart from their own keys.
problem :: IM.IntMap (IS.IntSet,Formula) -> Problem -> Problem
problem _ (Any []:_) = [Any []]
problem ds ps = ps ++ walk IS.empty (IS.unions (map variables ps))
  where
    walk seen pending = case IS.maxView pending of
      Nothing -> []
      Just (i,rest) ->
        let done = IS.insert i seen
        in case IM.lookup i ds of
          Nothing -> walk done rest
          Just (keys,f) ->
            let known = IS.union keys done
            in f : walk known (IS.difference (IS.union rest (variables f)) known)

emit :: Int -> Oblig -> Problem -> Formula -> Build ()
emit self ob ctx test = do
  ds <- gets defs
  let goal = Goal self ob (problem ds (neg test : ctx))
  modify' (\s -> s {goals = goal : goals s})

-- The additional facts returned from a block hold on successful exit.
-- Keep them guarded at a join. Never propagate one arm into its sibling.
block :: IM.IntMap Inst -> IM.IntMap Summary -> Int -> IS.IntSet -> Env -> Problem -> Block -> Build (Value,Problem)
block insts summaries self group = go
  where
    atom _ (ANat n) = Num (lconst (toInteger n))
    atom env (AVar x) = env M.! x
    memo k args result = case traverse key args of
      Nothing -> result
      Just ks -> do
        prior <- gets (M.lookup (k,ks) . calls)
        case prior of
          Just v -> pure v
          Nothing -> do
            v <- result
            modify' (\s -> s { calls = M.insert (k,ks) v (calls s) })
            pure v
    call k args = do
      share <- gets shareCalls
      if share then memo (Right k) args (apply k args) else apply k args
    apply k args = do
      budget <- gets unfolds
      case IM.lookup k insts of
        Just f | instIsNat f, [a] <- args -> flag (numeric a)
        Just f | instIsSame f, [a,b] <- args -> do
          sufficient <- same a b
          Tree <$> define (\n -> Any [neg sufficient,row (lsub n one)])
        Just f | budget > 0 && all concrete args -> do
          modify' (\s -> s {unfolds = budget-1})
          let env = M.fromList (zip (instParams f) args)
          fst <$> block insts summaries (-2) IS.empty env [] (computation (instBody f))
        _ -> summarize (IM.lookup k summaries) args
    concrete (Num n) = isConst n /= Nothing
    concrete (Pair a b) = concrete a && concrete b
    concrete _ = False
    go env ctx (Block ss out) = do
      (env',extra) <- foldM (step ctx) (env,[]) ss
      pure (atom env' out,extra)
    step outer (env,extra) stmt = do
      let ctx = extra ++ outer
      case stmt of
        SLet x r -> do
          (v,facts) <- case r of
            -- Only the erased expansion may omit the other arm entirely.
            RIf c y _ | self == -2, nz (atom env c) == All [] -> go env ctx y
            RIf c _ n | self == -2, nz (atom env c) == Any [] -> go env ctx n
            RIf c y n -> do
              let test = nz (atom env c)
              (width,prior) <- gets rank
              modify' (\s -> s {rank=(0,zero)})
              (yes,ys) <- go env (test:ctx) y
              (wy,ry) <- gets rank
              modify' (\s -> s {rank=(0,zero)})
              (no,ns) <- go env (neg test:ctx) n
              (wn,rn) <- gets rank
              -- Sequential calls add. Exclusive alternatives contribute
              -- only the selected arm's total to the surrounding block.
              total <- select test (Num ry) (Num rn)
              modify' (\s -> s {rank=(width + max wy wn,ladd prior (len total))})
              value <- select test yes no
              pure (value,[choose test (All ys) (All ns) | not (null ys && null ns)])
            RAtom a -> pure (atom env a,[])
            RPair a b -> pure (Pair (atom env a) (atom env b),[])
            RFst a -> (,[]) <$> project False (atom env a)
            RSnd a -> (,[]) <$> project True (atom env a)
            RPrim p a b -> do
              let u = atom env a
                  v = atom env b
              (,[]) <$> memo (Left p) [u,v] (primitive p u v)
            RCall k as _ _ -> do
              let args = map (atom env) as
              required <- gets (IM.lookup k . requiresZero)
              case required of
                Just i | self /= -2 -> do
                  let ob = Oblig (instPos (insts IM.! k)) "inferred zero argument"
                  emit self ob ctx (neg (nz (args !! i)))
                _ -> pure ()
              v <- call k args
              ps <- gets (IM.findWithDefault IS.empty k . shapes)
              pure (v,[Any [neg (nz a),nz v] | (i,a) <- zip [0..] args, IS.member i ps])
          pure (M.insert x v env,facts ++ extra)
        SUniversal x -> do
          v <- Tree <$> fresh
          pure (M.insert x v env,extra)
        SAssume b -> do
          (v,_) <- go env ctx b
          pure (env,[nz v | nz v /= All []] ++ extra)
        SOblig ob b -> do
          (v,inner) <- go env ctx b
          emit self ob (inner ++ ctx) (nz v)
          pure (env,extra)
        SFail ob -> emit self ob ctx (Any []) >> pure (env,extra)
        SDecr pos caller callee child parent -> do
          when (caller == self && IS.member callee group) $ do
            let m = len (atom env parent)
                sub = len (atom env child)
            emit self (Oblig pos "decrease") ctx (row (lsub (lsub m sub) one))
            (n,total) <- gets rank
            modify' (\s -> s {parents=m:parents s,rank=(n+1,ladd total sub)})
          pure (env,extra)

initial :: Table
initial = Table 0 IM.empty M.empty M.empty [] 64 [] (0,zero) IM.empty IM.empty IM.empty False

-- Interface predicates can introduce a fresh symbolic result inside a
-- recursive instance. Executable erasure drops its binder. Keep it here.
computation :: Block -> Block
computation (Block ss out) = Block (concatMap keep ss) out
  where
    keep (SLet x (RIf c a b)) = [SLet x (RIf c (computation a) (computation b))]
    keep s@SLet{} = [s]
    keep s@SUniversal{} = [s]
    keep _ = []

symbolic :: Block -> Bool
symbolic (Block ss _) = any freshInput ss
  where
    freshInput SUniversal{} = True
    freshInput (SLet _ (RIf _ a b)) = symbolic a || symbolic b
    freshInput _ = False

-- Untrusted candidate generation. Two concrete lengths determine one
-- possible affine equation. Induction below still checks arbitrary trees.
sample :: Inst -> Integer -> Maybe Integer
sample f n | [x] <- instParams f =
  let env = M.singleton x (Num (lconst n))
      action = block (IM.singleton (instId f) f) IM.empty (-2) IS.empty env [] (computation (instBody f))
  in isConst (len (fst (evalState action initial)))
sample _ _ = Nothing

-- Induction on the height of a finite call tree. Check the erased body
-- with just its own hypothesis, without using contracts or other summaries.
induction :: Program -> Inst -> Summary -> Problem
induction p f claim = case claim of
  Affine a b -> trial (mapM (const tree) (instParams f))
    (\args out -> equal (predict a b args) (len out))
  _ | [_] <- instParams f ->
    [Any [All (trial ((:[]) <$> arg) unary) | arg <- [pure (Num zero),Pair <$> tree <*> tree]]]
  _ -> []
  where
    tree = Tree <$> fresh
    k = instId f
    unary [arg] out = case claim of
      Recognizes -> All [numeric out,choose (each arg) (equal (len out) one) (equal (len out) zero)]
      Produces c -> Any [neg (requires c arg),each out]
      _ -> Any []
    unary _ _ = Any []
    trial arguments post = evalState (do
      args <- arguments
      let env = M.fromList (zip (instParams f) args)
          builtins = IM.filter instIsNat (progInsts p)
      (out,_) <- block builtins (IM.singleton k claim) (-2) IS.empty env [] (computation (instBody f))
      ds <- gets defs
      pure (problem ds [neg (post args out)])) initial

extract :: IM.IntMap Summary -> Program -> [Goal]
extract summaries = fst . obligations IM.empty summaries

-- Optional aggregate proofs control the linear fuel set. With at most
-- one call on every path, strict decrease already implies the sum bound.
obligations :: IM.IntMap Int -> IM.IntMap Summary -> Program -> ([Goal], IM.IntMap Problem)
obligations pre summaries p = (concatMap fst results, IM.fromList (concatMap snd results))
  where
    shapeFacts | IM.null pre = IM.empty
               | otherwise = Shape.summaries groups insts
    start = initial {requiresZero=pre, shapes=shapeFacts,
                     shareCalls=not (any (symbolic . instBody) insts)}
    results = concatMap instanceGoals groups ++ [forBody (-1) IS.empty inputs (progMain p)]
    insts = progInsts p
    (a,b,s,i) = progInputs p
    inputs = [(a,True),(b,True),(s,False),(i,False)]
    groups = stronglyConnComp [(k,k,IS.toList (blockCalls (instBody f))) | (k,f) <- IM.toList insts]
    instanceGoals group =
      let ids = case group of AcyclicSCC k -> [k]; CyclicSCC ks -> ks
          oneBody k = let f = insts IM.! k
                      in forBody k (IS.fromList ids) [(x,False) | x <- instParams f] (instBody f)
      in map oneBody ids
    forBody k _ _ body
      | IM.null pre || IS.disjoint (IM.keysSet pre) (blockCalls body)
      , Just obs <- trivial body = ([Goal k ob [Any []] | ob <- obs],[])
    forBody k peers names body =
      let ((_,facts),end) = runState (build k peers names body) start
          (width,total) = rank end
          bound = case parents end of
            m:ms | all (==m) ms -> problem (defs end) (neg (row (lsub m total)):facts)
            _ -> [] -- no uniform parent, so no evidence of a bound
      in (reverse (goals end),[(k,bound) | width > 1])
    build k peers names body = do
      let param (x,numeral) = do
            j <- fresh
            pure (x,if numeral then Num (lvar j) else Tree j)
      env <- M.fromList <$> mapM param names
      let ctx = [neg (nz (env M.! x)) | Just j <- [IM.lookup k pre], (x,_) <- take 1 (drop j names)]
      block insts summaries k peers env ctx body

-- Fast path for match checks whose every leaf returns a positive literal.
-- Visit nested checks too. Callee bodies are checked independently.
trivial :: Block -> Maybe [Oblig]
trivial (Block ss _) = concat <$> mapM scan ss
  where
    scan (SLet _ (RIf _ y n)) = (++) <$> trivial y <*> trivial n
    scan SLet{} = Just []
    scan SUniversal{} = Just []
    scan (SAssume b) = trivial b
    scan (SOblig ob b) | positive b = (++ [ob]) <$> trivial b
    scan _ = Nothing
    positive (Block _ (ANat n)) = n > 0
    positive (Block stmts (AVar x)) = case reverse stmts of
      SLet z (RIf _ y n):_ -> x == z && positive y && positive n
      _ -> False

-- | Conditional suffix relationships across calls. Keep a bounded set of
-- complete paths for this analysis: evidence for a later call must come
-- from a result and constructor tests already available at that point.
module Surface.Descent.Returns (Summaries, infer, consuming) where

import Control.Monad (foldM, guard)
import Control.Monad.State.Strict (StateT, evalStateT, get, put)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Data.List (inits, stripPrefix)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Numeric.Natural (Natural)

import Surface.IR

data Root = Input Int | Result Name deriving (Eq,Ord)
data Term = Ref Root Path | Lit Natural | Cons Term Term | Unknown
type Facts = M.Map (Root,Path) Bool
data Call = Call Name Int [Term] Facts
data Exit = Exit [Call] Facts Term

-- The field at this path is a suffix of argument i whenever the tests
-- on the returned value hold. Only projections and bits cross the call.
data Field = Field Path [(Path,Bool)] deriving (Eq,Ord)
data Progress = Weak | Strict deriving (Eq,Ord)
type Summary = M.Map (Field,Int) Progress
type Summaries = IM.IntMap Summary
type Positions = IM.IntMap Int

project :: Term -> Bool -> Term
project (Ref x p) side = Ref x (p ++ [side])
project (Cons l r) side = if side then r else l
project (Lit n) side = Lit (if side && n > 0 then n-1 else 0)
project Unknown _ = Unknown

at :: Term -> Path -> Term
at = foldl' project

shape :: Facts -> Term -> Maybe Bool
shape fs (Ref x p) = M.lookup (x,p) fs
shape _ (Lit n) = Just (n /= 0)
shape _ Cons{} = Just True
shape _ Unknown = Nothing

assume :: Facts -> Term -> Bool -> Maybe Facts
assume fs t b = case t of
  Ref x p -> foldM add fs (if b then inits p else [p])
    where
      add given q = do
        guard (M.lookup (x,q) given /= Just (not b))
        pure (M.insert (x,q) b given)
  _ -> fs <$ guard (shape fs t /= Just (not b))

-- Enumerate acyclic SSA paths without expanding calls. A budget overrun
-- discards the whole analysis, never just the unexplored alternatives.
type Search = StateT Int Maybe

spend :: Search ()
spend = do
  left <- get
  guard (left > 0)
  put (left-1)

exits :: Inst -> Search [Exit]
exits f = walk initial [] M.empty (instBody f)
  where
    initial = M.fromList (zip (instParams f) [Ref (Input i) [] | i <- [0..]])
    atom _ (ANat n) = Lit n
    atom env (AVar x) = M.findWithDefault Unknown x env
    walk env calls fs (Block ss a) = do
      spend
      case ss of
        [] -> do
          -- Later checks inspect prefixes of this trace.
          guard (null (drop 64 calls))
          pure [Exit (reverse calls) fs (atom env a)]
        SLet x rhs : rest ->
          let more cs known v = walk (M.insert x v env) cs known (Block rest a)
              next = more calls fs
              arg = atom env
              arm c b body = case assume fs (arg c) b of
                Nothing -> pure []
                Just facts -> do
                  paths <- walk env calls facts body
                  concat <$> mapM (\(Exit cs known v) -> more (reverse cs) known v) paths
          in case rhs of
            RAtom t -> next (arg t)
            RFst t -> next (project (arg t) False)
            RSnd t -> next (project (arg t) True)
            RPair l r -> next (Cons (arg l) (arg r))
            RPrim{} -> next Unknown
            RIf c yes no -> (++) <$> arm c True yes <*> arm c False no
            RCall g args _ _ -> more (Call x g (map arg args) fs : calls) fs (Ref (Result x) [])
        -- Proof statements cannot supply facts or runtime calls. Their
        -- own recursive edges still need the ordinary termination check.
        _ : rest -> walk env calls fs (Block rest a)

-- Use concrete return constructors to propose field paths. For example
-- (0,(value,rest)) suggests the path [True,True] under a zero first
-- field and two pair tests. These are proposals, checked on every exit.
-- A literal tag n can be tested by following n right edges to zero.
fields :: Term -> [Field]
fields = go [] [] []
  where
    go p parents tags v =
      Field p [] : [Field p (parents ++ concat ts) | ts <- inits tags, not (null p)] ++
      case v of
        Cons l r | length p < 6 ->
          let side d child sibling =
                let tag = case sibling of
                      Lit n | n <= 8 -> [[(p ++ [not d] ++ replicate i True,i < fromIntegral n)
                                         | i <- [0..fromIntegral n]]]
                      _ -> []
                in go (p ++ [d]) ((p,True):parents) (tags ++ tag) child
          in side False l r ++ side True r l
        _ -> []

-- Resolve suffixes on a path in execution order. A result can inherit
-- the bases of its actual argument only under the corresponding tests.
-- Result x also marks a suffix of the remainder returned by that call.
type Bases = M.Map Root Progress

sources :: Summaries -> [Call] -> Facts -> Term -> Bases
sources book calls fs = resolve (foldl' bind M.empty calls)
  where
    bind table (Call x g args _) = M.insert x fieldsAtCall table
      where
        fieldsAtCall =
          [ (p,M.insert (Result x) Weak (M.map (max progress) (resolve table actual)))
          | ((Field p tests,i),progress) <- M.toList (IM.findWithDefault M.empty g book)
          , all (\(q,b) -> M.lookup (Result x,q) fs == Just b) tests
          , actual:_ <- [drop i args] ]
    resolve _ (Ref root@(Input _) p)
      | and p = M.singleton root (advance root [] p)
    resolve table (Ref root@(Result x) path) =
      M.unionsWith max
        [ M.map (max (advance root p rest)) bases
        | (p,bases) <- M.findWithDefault [] x table
        , Just rest <- [stripPrefix p path], and rest ]
    -- Reconstructing both fields of a tested pair preserves the value.
    resolve table (Cons (Ref x p) (Ref y q))
      | x == y, not (null p), not (last p)
      , let parent = init p
      , q == parent ++ [True], M.lookup (x,parent) fs == Just True =
        resolve table (Ref x parent)
    resolve _ _ = M.empty
    advance root p rest
      | not (null rest), M.lookup (root,p) fs == Just True = Strict
      | otherwise = Weak

-- In the fuel proof, after a child call only its unconsumed remainder
-- can be returned to the parent. On other paths we may charge the whole
-- input, including when a failed parse exposes no remainder at all.
data Proof = Containment | Consumption Positions

required :: Proof -> Int -> [Call] -> Root
required Containment i _ = Input i
required (Consumption pos) i calls = foldl' advance (Input i) calls
  where advance root (Call x g _ _) = if IM.member g pos then Result x else root

establish :: Proof -> Summaries -> [Exit] -> (Field,Int) -> Maybe Progress
establish proof book paths (Field p tests,i) = foldM check Strict paths
  where
    check strength (Exit calls fs v) =
      case foldM (\given (q,b) -> assume given (at v q) b) fs tests of
        Nothing -> Just strength
        Just facts ->
          let returned = at v p
              base = required proof i calls
          in if shape facts returned == Just False
             then Just (min strength (if M.lookup (Input i,[]) facts == Just True then Strict else Weak))
             else min strength <$> M.lookup base (sources book calls facts returned)

-- Simultaneous induction. Discard unsupported properties and weaken
-- strictness until every remaining implication follows from the bodies.
-- Only suffix information is hypothetical. It never eliminates a path.
solve :: Proof -> Summaries -> IM.IntMap Inst -> Maybe (Summaries, IM.IntMap [Exit])
solve proof known group = do
  paths <- evalStateT (traverse exits group) 4096
  let -- A member may forward another helper's result unchanged.
      proposed (Exit calls _ v@(Ref (Result x) [])) =
        fields v ++ [field | Call y g _ _ <- calls, x == y
                           , (field,_) <- M.keys (IM.findWithDefault M.empty g known)]
      proposed (Exit _ _ v) = fields v
      sites = S.fromList (concatMap proposed (concat (IM.elems paths)))
      positions f = case proof of
        Containment -> [0..length (instParams f)-1]
        Consumption pos -> [pos IM.! instId f]
      initial = IM.map (\f -> M.fromList [ ((field,i),Strict) | field <- S.toList sites, i <- positions f ]) group
      step approx =
        let book = IM.union approx known
            refine g = M.mapMaybeWithKey (\key prior -> min prior <$> establish proof book (paths IM.! g) key)
            next = IM.mapWithKey refine approx
        in if next == approx then approx else step next
  guard (S.size sites <= 128 && S.size sites * sum (map (length . positions) (IM.elems group)) <= 512)
  pure (step initial, paths)

-- A site reached through multiple arms needs the same decreasing
-- parameter on every incoming path. Only earlier calls and facts at
-- the site can justify it, never a test of the site's own result.
evidence :: Summaries -> Summaries -> [Exit] -> M.Map (Name,Int) IS.IntSet
evidence known claims paths = M.fromListWith IS.intersection
  [ ((x,k),inputs arg)
  | Exit calls _ _ <- paths
  , (prefix,Call x g args fs) <- zip (inits calls) calls, IM.member g claims
  , let bases = sources book prefix fs
        inputs arg@(Ref Result{} _) = IS.fromList [i | (Input i,Strict) <- M.toList (bases arg)]
        inputs (Ref root@(Input i) p)
          | not (null p), and p, M.lookup (root,init p) fs == Just True = IS.singleton i
        inputs _ = IS.empty
  , (k,arg) <- zip [0..] args ]
  where book = IM.union claims known

annotate :: M.Map (Name,Int) IS.IntSet -> Inst -> Inst
annotate sites f = f { instBody = block (instBody f) }
  where
    block (Block ss a) = Block (map stmt ss) a
    stmt (SLet x (RIf c t e)) = SLet x (RIf c (block t) (block e))
    stmt (SLet x (RCall g args os fuel)) =
      SLet x (RCall g args (zipWith (add x) [0..] os) fuel)
    stmt s = s
    add _ _ o@Just{} = o
    add x k Nothing = do
      is <- M.lookup (x,k) sites
      (i,_) <- IS.minView is
      callOrigin [(i,[True])]

-- The caller must check every recursive edge of the annotated group
-- before publishing any of these summaries to later components.
infer :: Summaries -> IM.IntMap Inst -> (Summaries, IM.IntMap Inst)
infer known group = (IM.mapWithKey summary group,IM.mapWithKey enrich group)
  where
    solved = solve Containment known group
    summary g _ = maybe M.empty ((IM.! g) . fst) solved
    enrich g f = case solved of
      Nothing -> f
      Just (claims,paths) -> annotate (evidence known claims (paths IM.! g)) f

-- Establish a linear bound independently on the erased bodies. Every
-- activation with children consumes at least one token before the first
-- call. Every subsequent child starts on a suffix of the previous
-- child's remainder. No backtracking or double use is allowed here.
consuming :: Summaries -> IM.IntMap Inst -> Positions -> Bool
consuming known group pos = case solve (Consumption pos) known group of
  Nothing -> False
  Just (claims,paths) -> and
    [ sequential (IM.union claims known) [] (Input i) calls
    | (g,results) <- IM.toList paths, let i = pos IM.! g, Exit calls _ _ <- results ]
  where
    sequential _ _ _ [] = True
    sequential book prefix base (c@(Call x g args fs):cs) =
      case IM.lookup g pos of
        Nothing -> sequential book (c:prefix) base cs
        Just k -> case drop k args of
          [] -> False
          arg:_ ->
            let bases = sources book (reverse prefix) fs arg
                enough = case base of
                  Input _ -> M.lookup base bases == Just Strict
                  Result _ -> M.member base bases
            in enough && sequential book (c:prefix) (Result x) cs

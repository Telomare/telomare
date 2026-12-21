-- | Forward must analysis on specialized, single-assignment blocks. The
-- only control-flow joins within an instance are the results of RIf.
-- Across instances we can use the results of bounded dependencies.
module Surface.Descent (Descent(..), analyzeDescent, inferMeasures) where

import Control.Monad (foldM, guard)
import Data.Graph (SCC(..), flattenSCC)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, listToMaybe)

import Surface.Descent.Domain
import qualified Surface.Descent.Returns as Returns
import Surface.IR
import Surface.Prove (provesBody)
import Surface.Termination (dependencyGroups, instCalls, unboundedInstances)
import Surface.Transition (bodyGroups)

-- After structural descent and specialization retries, try a natural
-- parameter from the typed definition. The same projection must work
-- at every recursive call, including calls made inside proof blocks.
inferMeasures :: IM.IntMap [Name] -> Descent -> Maybe Program
inferMeasures ranks (Descent prog _ failed) = do
  guard (IS.fromList singles == failed)
  foldM choose prog singles
  where
    singles = [i | CyclicSCC [i] <- bodyGroups (progInsts prog), IS.member i failed]
    choose current i =
      let inst = progInsts current IM.! i
          trial (k,x) =
            let ranked = inst { instMeasure = Just (Block [] (AVar x))
                              , instBody = mark inst k (AVar x) (instBody inst) }
            in current { progInsts = IM.insert i ranked (progInsts current) }
          eligible = IM.findWithDefault [] i ranks
      in listToMaybe
           [p | arg@(_,x) <- zip [0..] (instParams inst), x `elem` eligible,
                let p = trial arg, provesBody p i]
    mark inst k parent = walk
      where
        i = instId inst
        walk (Block ss a) = Block (concatMap insert ss) a
        insert s@(SLet _ (RCall j args _ _)) | i == j =
          [SDecr (instPos inst) i j (args !! k) parent, s]
        insert (SLet x (RIf c a b)) = [SLet x (RIf c (walk a) (walk b))]
        insert (SOblig ob b) = [SOblig ob (walk b)]
        insert (SAssume b) = [SAssume (walk b)]
        insert s = [s]

-- Preserve the shape and cost of code already justified by direct
-- matches. Only groups needing more evidence (including specialization
-- retries) need guard propagation and normalization. Always start from
-- the original IR, never from another pass's call annotations.
data Mode = Direct | Guards (IM.IntMap Summary)

data Descent = Descent
  { analyzed :: Program
  , guarded :: IS.IntSet   -- ^ groups that needed more than direct matches
  , unbounded :: IS.IntSet -- ^ groups still lacking a bound
  }

analyzeDescent :: IS.IntSet -> Program -> Descent
analyzeDescent retried prog
  | IS.null targets = Descent direct targets IS.empty
  | IS.null failed = Descent updated targets IS.empty
  | otherwise = Descent final targets (unboundedInstances final)
  where
    raw = progInsts prog
    direct = prog { progInsts = IM.map (fst . analyze Direct) raw }
    targets = IS.union retried (unboundedInstances direct)
    updated = direct { progInsts = IM.union
      (IM.map (fst . analyze (Guards IM.empty)) (IM.restrictKeys raw targets)) (progInsts direct) }

    failed = unboundedInstances updated
    final = withSummaries failed raw updated

-- Keep existing bounds and code for groups that succeeded locally.
-- Check the remaining groups in dependency order on the original graph.
-- Try independent summaries first. Conditional suffix induction can
-- justify later calls using results of earlier calls. Publish only if
-- the classifier validates every edge, including the first call.
withSummaries :: IS.IntSet -> IM.IntMap Inst -> Program -> Program
withSummaries failed raw prog = prog { progInsts = insts }
  where
    (_,_,insts) = foldl' visit (IM.empty,IM.empty,progInsts prog) (dependencyGroups raw)
    visit prior@(known,returns,done) component
      | not (all (`IM.member` known) (IS.toList dependencies)) = prior
      | needsInduction && lacksBound enriched = prior
      | otherwise = (IM.union published known, IM.union claims returns, IM.union replacements done)
      where
        members = IS.fromList (flattenSCC component)
        group = IM.restrictKeys raw members
        dependencies = IS.difference (IS.unions (map instCalls (IM.elems group))) members
        checked = IM.map (analyze (Guards known)) group
        retries = IM.map fst (IM.restrictKeys checked failed)
        local = IM.union retries (IM.restrictKeys done members)
        lacksBound fs = not (IS.null (unboundedInstances (prog { progInsts = fs })))
        needsInduction = not (IM.null retries) && lacksBound local
        (claims,enriched) = Returns.infer returns local
        replacements | needsInduction = enriched
                     | otherwise = retries
        published = case component of
          AcyclicSCC _ -> IM.map snd checked
          CyclicSCC _ -> inductiveSummaries known group

-- Only after establishing the bound, prove suffix relationships by
-- simultaneous induction. Start with every formal of each member and
-- discard unsupported claims until all remaining hypotheses hold. Use
-- only the results of this analysis, never its tentative call origins.
inductiveSummaries :: IM.IntMap Summary -> IM.IntMap Inst -> IM.IntMap Summary
inductiveSummaries known group = IM.mapWithKey (\i _ -> proven IM.! i) group
  where
    -- Keep the fixed point lazy. A failed caller can trigger the
    -- summary pass in a program with many unrelated recursive groups.
    proven = solve (IM.map positions group)
    positions f = IS.fromDistinctAscList [0 .. length (instParams f) - 1]
    solve candidates
      | next == candidates = inferred
      | otherwise = solve next
      where
        assumptions = IM.union (IM.map hypothesis candidates) known
        inferred = IM.map (snd . analyze (Guards assumptions)) group
        next = IM.intersectionWith IS.intersection candidates (IM.map suffixParams inferred)

data Scope = Scope
  { mode :: Mode
  , values :: M.Map Name Value
  , sources :: M.Map Origin Atom
  , facts :: Facts
  }

analyze :: Mode -> Inst -> (Inst, Summary)
analyze how inst = (inst { instBody = body }, summarize result)
  where
    (body,result) = block initial (instBody inst)
    initial = foldr (uncurry bind) (Scope how M.empty M.empty empty)
      [ (x, one (Projection (i,[]))) | (i,x) <- zip [0..] (instParams inst) ]

bind :: Name -> Value -> Scope -> Scope
bind x v env = env { values = M.insert x v (values env), sources = src }
  where
    src = case path v of
      Just o -> M.insertWith (flip const) o (AVar x) (sources env)
      Nothing -> sources env

value :: Scope -> Atom -> Value
value _ (ANat n) = one (Literal n)
value env (AVar x) = feasible (facts env) (M.findWithDefault unknown x (values env))

block :: Scope -> Block -> (Block, Value)
block env (Block ss r) = go env ss
  where
    go scope [] = (Block [] r, value scope r)
    go scope (SLet x rhs : rest) =
      let result@(Block out a,v) = binding scope x rhs
          (Block more b,w) = go (bind x v scope) rest
          alias = [SLet x (RAtom a) | a /= AVar x]
      -- Returning the selected arm directly preserves tail calls.
      in if null rest && r == AVar x then result
         else (Block (out ++ alias ++ more) b,w)
    go scope (s:rest) =
      -- Check calls in proofs under the current facts. Never import a
      -- proof's assumptions or result into the enclosing computation.
      let check = fst . block scope
          stmt = case s of
            SOblig ob b -> SOblig ob (check b)
            SAssume b -> SAssume (check b)
            _ -> s
          (Block more a,v) = go scope rest
      in (Block (stmt:more) a,v)

emit :: Name -> Rhs -> Value -> (Block, Value)
emit x rhs v = (Block [SLet x rhs] (AVar x),v)

binding :: Scope -> Name -> Rhs -> (Block, Value)
binding env x rhs = case rhs of
  RAtom a -> keep (value env a)
  RPair l r -> keep (one (Pair (value env l) (value env r)))
  RFst a -> project False a
  RSnd a -> project True a
  RPrim p a b -> keep $ case mode env of
    Direct -> unknown
    Guards _ -> primitive p (value env a) (value env b)
  RIf c t f -> branch env x c t f
  RCall g args _ fuel ->
    let vs = map (value env) args
        call = RCall g (zipWith argument args vs) (map (origin (facts env)) vs) fuel
        result = case mode env of
          Guards known | Just summary <- IM.lookup g known -> instantiate summary vs
          _ -> unknown
    in emit x call result
  where
    keep = emit x rhs
    -- Restore the literal for an empty child after recording which
    -- child it denotes. Leave parameters forwarded as-is.
    argument a v | Just o@(_,_:_) <- path v
                 , M.lookup o (shapes (facts env)) == Just False = ANat 0
                 | otherwise = a
    project side a =
      let v = field side (value env a)
          r | Guards _ <- mode env, Just o <- path v
              , Just src <- M.lookup o (sources env) = RAtom src
            | otherwise = rhs
      in emit x r v

branch :: Scope -> Name -> Atom -> Block -> Block -> (Block, Value)
branch env x c t f = case mode env of
  -- Keep both arms and forget their result in the direct pass. A
  -- computed guard can only contribute evidence in the full analysis.
  Direct -> emit x (RIf c (arm True t) (arm False f)) unknown
  Guards _ -> case (enter True, enter False) of
    (Nothing, _) -> block env f
    (_, Nothing) -> block env t
    (Just yes, Just no) ->
      let (a,u) = block (env { facts = yes }) t
          (b,v) = block (env { facts = no }) f
          rhs = case equivalent (sources env) yes no of
            Just (source,True) -> RIf source a b
            Just (source,False) -> RIf source b a
            Nothing -> RIf c a b
      in emit x rhs (merge x yes u no v)
  where
    enter yes = outcome yes (value env c) >>= refine (facts env)
    arm yes = fst . block (env { facts = fromMaybe (facts env) (enter yes) })

-- A one-way implication suffices for descent, but rewriting a test
-- requires opposite facts about the same in-scope value on both edges.
equivalent :: M.Map Origin Atom -> Facts -> Facts -> Maybe (Atom,Bool)
equivalent src yes no = listToMaybe
  [ (a,b) | (o,b) <- M.toList (shapes yes), M.lookup o (shapes no) == Just (not b)
          , Just a <- [M.lookup o src] ]

-- | Shared recursion rules for specialization retries, proof checking and
-- fuel planning. Check all calls before erasure, then classify the reachable
-- runtime groups again because erasure can split a component.
module Surface.Termination
  ( checkTermination, checkMeasureDependencies, unboundedInstances
  , dependencyGroups, instCalls
  , Kind(..), Group(..), runtimeGroups, groupCalls
  ) where

import Control.Monad (foldM)
import Data.Graph (SCC (..), flattenSCC, stronglyConnComp)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import qualified Data.List.NonEmpty as NE

import qualified Core.Growth as G
import qualified Surface.Descent.Returns as Returns
import Surface.IR
import Surface.Transition (Flow(..), Edge(..), groupCalls, bodyGroups, component, assignments)

-- | How a recursive group's number of calls is bounded.
data Kind
  = KStruct (IM.IntMap Int) Bool Bool
    -- ^ structural (11.2): the argument position per member; whether the
    -- recursion follows only the right spine; whether calls made by one
    -- invocation go to disjoint parts
  | KMeasure Bool
    -- ^ stated measure (11.3); whether the calls' measures provably sum to
    -- at most the caller's (11.3a)
  | KConsume (IM.IntMap Int)
    -- ^ sequential calls sharing a spine through returned suffixes

data Group = Group
  { grMembers :: [Int]
  , grKind :: Kind
  }

-- | Callees before callers, including proof-only calls and measures.
dependencyGroups :: IM.IntMap Inst -> [SCC Int]
dependencyGroups insts = stronglyConnComp
  [ (i, i, IS.toList (instCalls inst)) | (i, inst) <- IM.toList insts ]

runtimeGroups :: IS.IntSet -> Program -> Either String (IM.IntMap Group, Program)
runtimeGroups linear prog0 = do
  let reach = reachable prog0
      insts0 = IM.restrictKeys (progInsts prog0) reach
      sccs = dependencyGroups insts0
      -- Recompute on erased bodies. A helper between two recursive
      -- children may advance the remainder further (e.g. a delimiter).
      visit (known,groups) component = do
        let ms = flattenSCC component
            group = IM.restrictKeys insts0 (IS.fromList ms)
            (claims,_) = Returns.infer known group
        groups' <- case component of
          AcyclicSCC i | i `IS.notMember` instCalls (insts0 IM.! i) -> pure groups
          _ -> do
            k <- classify linear insts0 ms
            let g = Group ms (planConsumption known group k)
            pure (IM.union (IM.map (const g) group) groups)
        pure (IM.union claims known,groups')
  (_,groupOf) <- foldM visit (IM.empty,IM.empty) sccs
  pure (groupOf, prog0 { progInsts = insts0 })

-- Overlapping input suffixes may consume disjoint tokens. Prefer the
-- existing direct bounds. For a measured group with no structural
-- positions, try a bounded number of parameter assignments.
planConsumption :: Returns.Summaries -> IM.IntMap Inst -> Kind -> Kind
planConsumption known group kind = case kind of
  KStruct pos True False -> try [pos]
  KMeasure False | any branching group ->
    try (take 32 (traverse (\f -> [0 .. length (instParams f)-1]) group))
  _ -> kind
  where
    branching = (> 1) . length . groupCalls (IM.keysSet group) . instBody
    try positions = case filter (Returns.consuming known group) positions of
      pos : _ -> KConsume pos
      [] -> kind

-- Fuel must be computable before entering the machine. A measure edge
-- inside a component would also change the groups used by the prover.
checkMeasureDependencies :: Program -> Either String ()
checkMeasureDependencies prog = mapM_ check cycles
  where
    insts = progInsts prog
    cycles = [ IS.fromList ms | CyclicSCC ms <- dependencyGroups insts ]
    check group = mapM_ (member group . (insts IM.!)) (IS.toList group)
    member group f = case instMeasure f of
      Just b | not (IS.disjoint group (blockCalls b)) ->
        Left (show (instPos f) ++ ": cyclic dependency in the measure of " ++ instName f)
      _ -> Right ()

-- | Every recursive group must be accepted by 11.2 or 11.3, including
-- functions that only contracts mention: induction over a function that
-- does not terminate would prove anything.
checkTermination :: Program -> Either String ()
checkTermination prog = case terminationFailures prog of
  (_,msg) : _ -> Left msg
  [] -> Right ()

-- The linearity proof affects the cost of measured fuel, never whether
-- a group has a bound. Use the same classifier to select retry targets.
unboundedInstances :: Program -> IS.IntSet
unboundedInstances = IS.fromList . concatMap fst . terminationFailures

terminationFailures :: Program -> [([Int],String)]
terminationFailures prog =
  [ (ms,msg) | CyclicSCC ms <- sccs, Left msg <- [classify IS.empty insts ms] ]
  where
    insts = progInsts prog
    sccs = bodyGroups insts

instCalls :: Inst -> IS.IntSet
instCalls i = IS.union (blockCalls (instBody i)) (maybe IS.empty blockCalls (instMeasure i))

reachable :: Program -> IS.IntSet
reachable p = go IS.empty (IS.toList (blockCalls (progMain p)))
  where
    go seen [] = seen
    go seen (i : rest)
      | i `IS.member` seen = go seen rest
      | otherwise = case IM.lookup i (progInsts p) of
          Just inst -> go (IS.insert i seen) (IS.toList (instCalls inst) ++ rest)
          Nothing -> go seen rest

-- Classification (11.2, 11.3) ------------------------------------------------

classify :: IS.IntSet -> IM.IntMap Inst -> [Int] -> Either String Kind
classify linear insts ms =
  case [ k | k@(KStruct _ True True) <- structural ] of
    k : _ -> Right k
    [] | all hasMeasure ms -> Right (KMeasure (all (`IS.member` linear) ms))
       | k : _ <- structural -> Right k
       | otherwise -> Left (show (instPos first) ++ ": cannot bound the recursion of "
            ++ instName first ++ ": no argument gets structurally smaller in every \
               \recursive call (spec 11.2). State a measure with a `decreasing` clause \
               \(11.3), or pass an explicit fuel argument (11.6b).")
  where
    root = head ms
    first = insts IM.! root
    grp = IS.fromList ms
    hasMeasure i = maybe False (const True) (instMeasure (insts IM.! i))
    flows = component insts grp
    source _ e k = do
      Just (CallOrigin j _) : _ <- pure (drop k (origins e))
      pure j
    pathsAt pos e = case drop (pos IM.! target e) (origins e) of
      Just (CallOrigin _ paths) : _ -> NE.toList paths
      _ -> [] -- excluded by source
    spineOnly pos = all (all and . pathsAt pos)
    disjoint pos = (<= 1) . G.maxWeight . usage pos
    structural = sortBest
      [ KStruct pos (all (spineOnly pos) flows) (all (disjoint pos) flows)
      | pos <- assignments insts flows root source ]
    sortBest ks = [ k | k@(KStruct _ True True) <- ks ] ++ [ k | k@(KStruct _ False True) <- ks ]
               ++ [ k | k@(KStruct _ _ False) <- ks ]
    -- Require strict descent even in proofs, but price only executable
    -- calls. A common continuation runs once after the chosen arm.
    usage pos = go
      where
        go (Return _) = G.none
        go (Invoke _ e rest) = G.together
          (foldr (G.alternative . G.subtree . NE.toList) G.none (pathsAt pos e)) (go rest)
        go (Branch _ a b rest) = G.together (G.alternative (go a) (go b)) (go rest)
        go (Proof _ rest) = go rest

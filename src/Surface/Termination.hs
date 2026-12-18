-- | Shared recursion rules for specialization retries, proof checking and
-- fuel planning. Check all calls before erasure, then classify the reachable
-- runtime groups again because erasure can split a component.
module Surface.Termination
  ( checkTermination, checkMeasureDependencies, unboundedInstances
  , dependencyGroups, instCalls
  , Kind(..), Group(..), runtimeGroups, groupCalls
  ) where

import Control.Monad (forM, guard)
import Data.Graph (SCC (..), stronglyConnComp)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import qualified Data.List.NonEmpty as NE
import Data.Maybe (mapMaybe)

import qualified Core.Growth as G
import Surface.IR

-- | How a recursive group's number of calls is bounded.
data Kind
  = KStruct (IM.IntMap Int) Bool Bool
    -- ^ structural (11.2): the argument position per member; whether the
    -- recursion follows only the right spine; whether calls made by one
    -- invocation go to disjoint parts
  | KMeasure Bool
    -- ^ stated measure (11.3); whether the calls' measures provably sum to
    -- at most the caller's (11.3a)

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
      cyclic = [ ms | CyclicSCC ms <- sccs ]
            ++ [ [i] | AcyclicSCC i <- sccs, i `IS.member` instCalls (insts0 IM.! i) ]
  groups <- forM cyclic $ \ms -> do
    k <- classify linear insts0 ms
    pure (Group ms k)
  let groupOf = IM.fromList [ (i, g) | g <- groups, i <- grMembers g ]
  pure (groupOf, prog0 { progInsts = insts0 })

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
    sccs = stronglyConnComp
      [ (i, i, IS.toList (blockCalls (instBody inst))) | (i, inst) <- IM.toList insts ]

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

-- | Calls into the group made by a block, with the origins of their
-- arguments.
groupCalls :: IS.IntSet -> Block -> [(Int, [Maybe CallOrigin])]
groupCalls grp (Block ss _) = concatMap stmt ss
  where
    stmt s = case s of
      SLet _ (RCall g _ orgs _) | g `IS.member` grp -> [(g, orgs)]
      SLet _ (RIf _ a b) -> groupCalls grp a ++ groupCalls grp b
      SOblig _ b -> groupCalls grp b
      SAssume b -> groupCalls grp b
      _ -> []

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
    -- On a call f -> g, choosing g's decreasing parameter forces f's:
    -- all possible paths for that argument start at one caller parameter.
    -- Every member can reach root, so following incoming calls from root
    -- determines the whole assignment, or finds a conflict. Trying root's
    -- parameters in order preserves the order of valid assignments.
    incoming = IM.fromListWith (++)
      [ (g, [(f, orgs)]) | f <- ms, (g, orgs) <- groupCalls grp (instBody (insts IM.! f)) ]
    arity g = length (instParams (insts IM.! g))
    structural = sortBest (mapMaybe try [0 .. arity root - 1])
    sortBest ks = [ k | k@(KStruct _ True True) <- ks ] ++ [ k | k@(KStruct _ False True) <- ks ]
               ++ [ k | k@(KStruct _ _ False) <- ks ]
    try k = follow IM.empty True [(root,k)]
    follow pos spine [] = do
      guard (IM.size pos == IS.size grp)
      pure (KStruct pos spine (all (disjoint pos) ms))
    follow pos spine ((g,k):todo) = case IM.lookup g pos of
      Just j -> guard (j == k) >> follow pos spine todo
      Nothing -> do
        guard (k >= 0 && k < arity g)
        callers <- forM (IM.findWithDefault [] g incoming) $ \(f,orgs) ->
          case drop k orgs of
            Just (CallOrigin j paths) : _ -> Just ((f,j), all and paths)
            _ -> Nothing
        follow (IM.insert g k pos) (spine && all snd callers) (map fst callers ++ todo)
    -- Count positions, including zero leaves. A call visits just one
    -- candidate subtree. Separate calls can visit the same subtree.
    disjoint pos f = G.maxWeight (usage pos (instBody (insts IM.! f))) <= 1
    usage pos (Block ss _) = foldr (G.together . stmt) G.none ss
      where
        stmt s = case s of
          SLet _ (RCall g _ orgs _) | g `IS.member` grp -> case drop (pos IM.! g) orgs of
            Just (CallOrigin _ paths) : _ ->
              foldr (G.alternative . G.subtree . NE.toList) G.none paths
            _ -> G.none
          SLet _ (RIf _ a b) -> G.alternative (usage pos a) (usage pos b)
          _ -> G.none

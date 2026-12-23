-- | Prove descent before erasing any calls, including proof expressions.
module Surface.Termination
  ( checkTermination, checkMeasureDependencies, unboundedInstances
  , dependencyGroups, instCalls
  ) where

import Data.Graph (SCC(..), stronglyConnComp)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import Surface.IR
import Surface.Transition (Edge(..), bodyGroups, component, assignments)

-- | Callees before callers, including proof-only calls and measures.
dependencyGroups :: IM.IntMap Inst -> [SCC Int]
dependencyGroups insts = stronglyConnComp
  [ (i, i, IS.toList (instCalls inst)) | (i, inst) <- IM.toList insts ]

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

unboundedInstances :: Program -> IS.IntSet
unboundedInstances = IS.fromList . concatMap fst . terminationFailures

terminationFailures :: Program -> [([Int],String)]
terminationFailures prog =
  [ (ms,msg) | CyclicSCC ms <- sccs, Left msg <- [classify insts ms] ]
  where
    insts = progInsts prog
    sccs = bodyGroups insts

instCalls :: Inst -> IS.IntSet
instCalls i = IS.union (blockCalls (instBody i)) (maybe IS.empty blockCalls (instMeasure i))

classify :: IM.IntMap Inst -> [Int] -> Either String ()
classify insts ms
  | all hasMeasure ms = Right ()
  | not (null (assignments insts flows root source)) = Right ()
  | otherwise = Left (show (instPos first) ++ ": cannot bound the recursion of "
            ++ instName first ++ ": no argument gets structurally smaller in every \
               \recursive call (spec 11.2). State a measure with a `decreasing` clause \
               \(11.3), or pass an explicit fuel argument (11.6).")
  where
    root = head ms
    first = insts IM.! root
    grp = IS.fromList ms
    hasMeasure i = maybe False (const True) (instMeasure (insts IM.! i))
    flows = component insts grp
    source _ e k = do
      Just (CallOrigin j _) : _ <- pure (drop k (origins e))
      pure j

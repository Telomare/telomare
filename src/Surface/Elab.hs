module Surface.Elab (elaborate, elaborateProof, elaborateTest, specialize) where

import Control.Monad.Except (MonadError, liftEither, catchError)
import qualified Data.IntMap as IM
import qualified Data.IntSet as IS
import qualified Data.Map as M
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import qualified Data.Set as S

import qualified Surface.Descent as Descent
import Surface.IR
import Surface.Lower
import qualified Surface.ProofCache as Proof
import Surface.Resolve
import qualified Surface.Semantic as Sem
import Surface.Syntax

-- | Elaborate a program: the prelude, all modules by name, and the name of
-- the main module, whose @step@ is the entry point (13.10).
elaborate :: Module -> M.Map String Module -> String -> Either String (Program, [String])
elaborate = elaborateWith False Nothing

-- A checked nullary Bool needs no host boundary. Retain the normal
-- store semantics within its dependency closure, including a local step.
elaborateTest :: String -> Module -> M.Map String Module -> String -> Either String (Program,[String])
elaborateTest name prelude mods =
  let (pre,linked) = testSources name prelude mods
  in elaborateWith False (Just name) pre linked

testSources :: String -> Module -> M.Map String Module -> (Module,M.Map String Module)
testSources name prelude mods =
  let index = M.fromList [(defName d,d) | m <- prelude : M.elems mods, d <- modDefs m]
      used = reachableDefs index [name]
      keep m = m {modDefs = filter ((`S.member` used) . defName) (modDefs m)}
  in (keep prelude,M.map keep mods)

-- Resolve against the current source even on a hit. Warnings can change
-- under alpha renaming and never belong to a stored specialization.
specialize :: MonadError String m => Proof.Checker m -> Proof.Goal -> Maybe String
           -> Module -> M.Map String Module -> String -> m (Program,[String])
specialize checker goal test prelude mods owner =
  let (proof,label) = case goal of
        Proof.Promise name -> (True,name)
        Proof.Entry name -> (False,name)
      (pre,linked) = maybe (prelude,mods) (\name -> testSources name prelude mods) test
      raw = liftEither (elaborateWith proof test pre linked owner)
      resolved = resolveProgram pre linked owner
      entry = fromMaybe "step" test
  in if not (Proof.enabled checker) || not (null (resErrors resolved)) then raw else
       case Sem.linked Proof.fingerprint entry pre linked owner of
         Nothing -> raw
         Just (graph,kernel,modules,key,restore) -> do
           let compute = fst <$> liftEither (elaborateWith proof (key <$ test) kernel modules owner)
               reuse = do
                 ir <- Proof.memo checker ("specialize " ++ label) "specialize/35/"
                         (proof,isJust test,graph) compute
                 pure (restore ir,resWarnings resolved)
           catchError reuse (const raw)

-- Each application of an unknown callback can have a different result.
-- The synthetic host containing these inputs is discarded after proving.
elaborateProof :: Module -> M.Map String Module -> String -> Either String Program
elaborateProof prelude mods mainName = fst <$> elaborateWith True Nothing prelude mods mainName

elaborateWith :: Bool -> Maybe String -> Module -> M.Map String Module -> String -> Either String (Program,[String])
elaborateWith proof test prelude mods mainName = do
  (run,warnings) <- lower proof test prelude mods mainName
  let attempt targets budget = do
        (raw,keys,matches,ranks) <- run targets budget
        -- Fresh IDs can change between specialization attempts.
        let retried = IS.fromList (M.elems (M.restrictKeys keys targets))
        pure (Descent.analyzeDescent retried raw,keys,matches,ranks)
  (first,keys,matches,ranks) <- attempt S.empty Nothing
  let original = Descent.analyzed first
      failed = Descent.unbounded first
      affected = M.filter (`IS.member` failed) keys
      -- Splitting an immediate match can eliminate the intermediate
      -- layer even when its fields already prove descent. Keep the
      -- analyzed program as a fallback. Only failures justify unfolding.
      selected = IS.union failed (IS.intersection matches (Descent.guarded first))
      targets = M.keysSet (M.filter (`IS.member` selected) keys)
      -- Keep independent contract proofs and measure checks on the
      -- ordinary path, even when the actual arguments look convenient.
      eligible (SFun _ args _) i =
        let inst = progInsts original IM.! i
        in any callback args && not (instContract inst) && not (isJust (instMeasure inst))
      eligible _ _ = False
      callback SFun{} = True
      callback _ = False
      helpers = M.keysSet (M.filterWithKey eligible affected)
      budgets = Nothing : [Just (Unfold helpers 32 1024 False) | not (S.null helpers)]
      retries = [(rs,c) | b <- budgets, Right (c,_,_,rs) <- [attempt targets b]]
      -- Prefer structural bounds. One group may need unfolding while
      -- another needs a natural measure in the same specialization.
      chosen | S.null targets = original
             | c:_ <- [c | (_,c) <- retries, IS.null (Descent.unbounded c)] = Descent.analyzed c
             | IS.null failed = original
             | p:_ <- mapMaybe (uncurry Descent.inferMeasures) ((ranks,first):retries) = p
             | otherwise = original
  pure (chosen, warnings)

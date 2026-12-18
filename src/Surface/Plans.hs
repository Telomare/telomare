{-# LANGUAGE OverloadedStrings #-}
-- | Whole-step alternatives for selection. A stored step does not have
-- the source IR, proofs or recursion metadata of the current compilation.
module Surface.Plans (StepPlan(..), stepPlan, Extraction(..), searchPlans, searchPlansWith) where

import Control.Monad (forM, forM_, guard, unless)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Maybe (MaybeT(..))
import Control.Monad.Writer.Strict (runWriterT, tell)
import qualified Data.ByteString.Char8 as B
import Data.Containers.ListUtils (nubOrd)
import Data.Maybe (catMaybes, isJust)
import qualified Data.Map.Strict as M
import qualified Data.Sequence as Q
import qualified Data.Set as S
import Text.Read (readMaybe)

import Core.Content
import Core.Cost (Model,modelName)
import qualified Core.Recurrence as R
import Core.Report (Field)
import Core.Term (Term(Id))
import Surface.Compile (Compiled, cStep, cFunctions, cBody, compilePlansWith)
import qualified Surface.EGraph as G
import qualified Surface.Traversal as T

data StepPlan = StepPlan { planStep :: Term, planFunctions :: [(String,Term)] }

stepPlan :: Compiled -> StepPlan
stepPlan c = StepPlan (cStep c) (cFunctions c)

data Extraction = BySize | ByCost Model [(Field,R.Formula)]

-- An equality of complete steps on valid host boundaries only. Bump for
-- changes to that boundary, Core semantics, proof rules or record format.
-- Older links can include a step with misnumbered join continuations.
relation :: B.ByteString
relation = "checked-step-equivalence/2"

-- A separate namespace for functions proved equal on arbitrary trees.
unary :: B.ByteString
unary = "unary/1/" <> relation

data Direction = Forward | Backward deriving (Read,Show)
data Link = Link Direction [String] [(String,String)] deriving (Read,Show)

-- Only compilePlans can introduce a new equality. Its source and every
-- distinct proposal have passed type, obligation and termination checks.
searchPlans :: Maybe FilePath -> Int -> FilePath
            -> IO (Either String (Compiled,[(StepPlan,[String])],[String]))
searchPlans = searchPlansWith BySize

searchPlansWith :: Extraction -> Maybe FilePath -> Int -> FilePath
                -> IO (Either String (Compiled,[(StepPlan,[String])],[String]))
searchPlansWith extraction store limit file = do
  checked <- compilePlansWith store limit file
  case checked of
    Left err -> pure (Left err)
    Right (original,rewrites,notes) -> do
      let fresh = [(stepPlan c,changes) | (c,changes) <- rewrites]
      extra <- case store of
        Nothing -> pure []
        Just dir -> extend extraction dir limit original rewrites
      let stored = ["stored " ++ show (length fresh) ++ " checked step " ++
                    (if length fresh == 1 then "equivalence" else "equivalences")
                   | Just _ <- [store], not (null fresh)]
      pure (Right (original,fresh ++ extra,notes ++ stored))

save :: FilePath -> StepPlan -> IO (Digest,[(String,String)])
save dir plan = do
  root <- storeTerm dir (planStep plan)
  functions <- forM (planFunctions plan) $ \(name,body) -> do
    key <- storeTerm dir body
    pure (name,show key)
  pure (root,functions)

-- Function bodies are optional hints for contract inference. Call matching
-- still checks the entire specialization in the recovered step.
recover :: FilePath -> Digest -> Digest -> IO (Maybe (StepPlan,Direction,[String]))
recover dir source target = do
  record <- loadLink dir relation source target
  case record >>= readMaybe . B.unpack of
    Just (Link direction changes functions) | not (null changes) -> do
      term <- loadTerm dir target
      case term of
        Nothing -> pure Nothing
        Just t -> do
          fs <- forM functions $ \(name,key) -> case parseDigest key of
            Nothing -> pure Nothing
            Just k -> fmap (name,) <$> loadTerm dir k
          pure (Just (StepPlan t (catMaybes fs),direction,changes))
    _ -> pure Nothing

describe :: Int -> Direction -> Digest -> [String] -> [String]
describe parent direction target changes =
  ("stored equivalence from plan " ++ show parent ++ " (" ++ way ++ ") " ++ show target)
  : map ("source proof " ++) changes
  where
    way = case direction of
      Forward -> "forward"
      Backward -> "backward"

-- Keep fresh alternatives first. Traverse both directions breadth first,
-- visiting each ID once. The limit also caps the total alternatives that
-- selection has to price, regardless of the connected component's size.
extend :: Extraction -> FilePath -> Int -> Compiled -> [(Compiled,[String])] -> IO [(StepPlan,[String])]
extend extraction dir limit original fresh = do
  (root,functions) <- save dir (stepPlan original)
  seeds <- forM fresh $ \(compiled,changes) -> do
    (target,fs) <- save dir (stepPlan compiled)
    storeLink dir relation root target (B.pack (show (Link Forward changes fs)))
    storeLink dir relation target root (B.pack (show (Link Backward changes functions)))
    forM_ (T.equalities (cBody original) (cBody compiled)) $ \(f,g) -> do
      a <- storeTerm dir f
      b <- storeTerm dir g
      storeLink dir unary a b (B.pack (show (show root,show target)))
      storeLink dir unary b a (B.pack (show (show target,show root)))
    pure target
  let start = root : seeds
  let room = limit - length fresh
  whole <- visit room (S.fromList start) (Q.fromList (zip [0..] start))
  let known = S.fromList (start ++ map (termId . planStep . fst) whole)
  substitutions <- compose extraction dir original known (room - length whole)
  pure (whole ++ substitutions)
  where
    visit 0 _ _ = pure []
    visit _ _ Q.Empty = pure []
    visit room seen ((parent,source) Q.:<| queue) = do
      targets <- linkTargets dir relation source
      let scan _ _ _ 0 = pure []
          scan [] known pending n = visit n known pending
          scan (target:rest) known pending n
            | S.member target known = scan rest known pending n
            | otherwise = do
                found <- recover dir source target
                case found of
                  Nothing -> scan rest known pending n
                  Just (plan,direction,changes) -> do
                    let index = limit - n + 1
                        trace = describe parent direction target changes
                    more <- scan rest (S.insert target known) (pending Q.|> (index,target)) (n-1)
                    pure ((plan,trace):more)
      scan targets seen queue room

-- A derived link points back to its checked step proof. Require both
-- records and the complete replacement term before touching the caller.
replacement :: FilePath -> Digest -> Digest -> IO (Maybe (Term,[String]))
replacement dir source target = do
  entry <- loadLink dir unary source target
  let endpoints = do
        (a,b) <- entry >>= readMaybe . B.unpack
        (,) <$> parseDigest a <*> parseDigest b
  case endpoints of
    Nothing -> pure Nothing
    Just (a,b) -> do
      proof <- loadLink dir relation a b
      case proof >>= readMaybe . B.unpack of
        Just (Link direction changes _) | not (null changes) -> do
          term <- loadTerm dir target
          let evidence = ("checked steps " ++ show a ++ " -> " ++ show b ++
                          " (" ++ show direction ++ ")") : map ("source proof " ++) changes
          pure ((,evidence) <$> term)
        _ -> pure Nothing

-- A frontier is a derived artifact, never a new equality. Record the
-- successful and empty rule lookups, ranking inputs, and retained steps
-- (including backups). Function IDs refer to model-specific contracts
-- through the same store as ordinary builds.
type Estimate = Either String R.Bounds
data Batch = Partial [Estimate] | Complete [(Estimate,String)] deriving (Read,Show)
type Dependency = (String,String)
type SavedPlan = (String,[(String,String)],[String])
data Frontier = Frontier [Dependency] R.Bounds [Batch] [SavedPlan]
  deriving (Read,Show)

-- Replay only the comparisons. A different prefix can expose completely
-- different callers downstream, so it requires a fresh search. At the
-- last expansion we can freely reorder the stored steps by their IDs.
replay :: Int -> S.Set Digest -> R.Bounds -> R.Bounds -> [Batch] -> [SavedPlan] -> Maybe [SavedPlan]
replay room known old new batches saved
  | old == new = Just saved
  | otherwise = check batches
  where
    check [] = Just saved
    check (Partial bs:rest) = do
      let order caps = take room (R.paretoOrder caps (zip bs [0::Int ..]))
      guard (order old == order new)
      check rest
    check [Complete scored] = do
      let table = M.fromList [(key,p) | p@(key,_,_) <- saved]
      keys <- mapM parseDigest (R.paretoOrder new scored)
      mapM (\k -> M.lookup (show k) table) (take room (filter (`S.notMember` known) (nubOrd keys)))
    check _ = Nothing

type Rules = Digest -> IO [(Term,[String])]

fingerprint :: [(Term,[String])] -> String
fingerprint rs = show (artifactKey (B.pack (show (map snd rs))) (map (termId . fst) rs))

loadFrontier :: FilePath -> Digest -> Rules -> Int -> S.Set Digest -> R.Bounds
             -> IO (Maybe ([(StepPlan,[String])],Bool))
loadFrontier dir key rules room known limits = runMaybeT $ do
  bytes <- MaybeT (loadArtifact dir key)
  Frontier deps old batches saved <- MaybeT (pure (readMaybe (B.unpack bytes)))
  selected <- MaybeT (pure (replay room known old limits batches saved))
  forM_ deps $ \(source,expected) -> do
    k <- digest source
    current <- liftIO (rules k)
    guard (fingerprint current == expected)
  plans <- forM selected $ \(step,functions,trace) -> do
    t <- restore step
    hints <- forM functions $ \(name,k) -> (name,) <$> restore k
    pure (StepPlan t hints,trace)
  pure (plans,not (null batches))
  where
    digest = MaybeT . pure . parseDigest
    restore s = digest s >>= MaybeT . loadTerm dir

-- Re-emit the complete caller. Only the selected bindings change. No
-- predictor, resource decision or recursion metadata is inherited.
compose :: Extraction -> FilePath -> Compiled -> S.Set Digest -> Int -> IO [(StepPlan,[String])]
compose _ _ _ _ 0 = pure []
compose _ _ original _ _ | not (any (isJust . snd) (T.calls (cBody original))) = pure []
compose extraction dir original known room = map attach <$> case extraction of
  BySize -> do
    (cs,_) <- G.searchWith room (rules . termId) (const (pure G.bySize)) body
    pure (plans cs)
  ByCost model limits -> do
    -- Bump for changes to traversal recognition, saturation, emission,
    -- pricing or ranking. The same simplified step may expose different
    -- bindings before simplification, so include the lowering as well.
    let T.Body env expr = body
        tag = "frontier/1/" <> unary <> B.pack (show (model,room,env,expr))
        key = artifactKey tag (termId (cStep original) : S.toAscList known)
        status hit = "frontier " ++ modelName model ++ if hit then " [cached]" else " [miss]"
        annotate _ _ [] = []
        annotate hit pruned ((p,why):rest) =
          let notes = ["cost-directed extraction (" ++ modelName model ++ "), Pareto frontier" | pruned]
          in (p,status hit : notes ++ why):rest
        observe f = do
          let source = termId f
          rs <- liftIO (rules source)
          tell [(show source,fingerprint rs)]
          pure rs
        prepare functions = do
          results <- liftIO (mapM (R.cachedContract dir model) functions)
          let contracts = [("",c) | (Right c,_) <- results]
          pure $ \stage xs ->
            let bs = map (R.extractionEstimate model contracts . fst) xs
                record = case stage of
                  G.Prefix -> Partial bs
                  G.Final -> Complete (zip bs (map (show . termId . fst) xs))
            in (R.paretoOrder limits (zip bs (map snd xs)),record)
    found <- loadFrontier dir key rules room known limits
    case found of
      Just (cached,pruned) -> pure (annotate True pruned cached)
      Nothing -> do
        ((cs,batches),deps) <- runWriterT (G.searchWith room observe prepare body)
        let selected = plans cs
        unless (null selected) $ do
          saved <- forM selected $ \(plan,trace) -> do
            (step,fs) <- save dir plan
            pure (show step,fs,trace)
          storeArtifact dir key (B.pack (show (Frontier deps limits batches saved)))
        pure (annotate False (not (null batches)) selected)
  where
    body = cBody original
    attach (p,trace) = (p { planFunctions = cFunctions original ++ planFunctions p },trace)
    rules source = do
      targets <- linkTargets dir unary source
      catMaybes <$> mapM (replacement dir source) (take room targets)
    plans = take room . distinct known
    distinct _ [] = []
    distinct seen (candidate:rest)
      | S.member digest seen = distinct seen rest
      | otherwise = (StepPlan step hints,trace) : distinct (S.insert digest seen) rest
      where
        edits = G.bindings candidate
        proofs = M.toList (G.evidence candidate)
        step = T.replaceMany body edits
        digest = termId step
        hints = [("stored-" ++ take 12 (show (termId g)),g) | (_,g) <- M.elems edits, g /= Id]
        trace = ("e-graph used " ++ show (length proofs) ++
                (if length proofs == 1 then " traversal proof" else " traversal proofs")) :
          concat [ ("stored traversal " ++ show (termId f) ++ " -> " ++ show (termId g) ++
                    ", calls " ++ show n) : proof
                 | (G.Rule f g proof,n) <- proofs ]

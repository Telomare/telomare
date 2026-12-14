-- Attribute executed SSA instructions without changing the predictor.
module ProfileStudy where

import qualified Backend.Arena.Graph as G
import BlockPrediction
import ArenaPrediction (instructions)
import qualified BlockStudy as B
import Control.Monad (unless,forM_,when)
import Control.Monad.State.Strict
import Core.Library
import Core.Term (Term)
import Core.Value
import qualified Data.IntMap.Strict as I
import qualified Data.Map.Strict as Map
import qualified Data.Set as S
import Data.List (intercalate)
import qualified PredictionStudy as P
import qualified RepeatStudy as R
import qualified StateStudy as T
import System.Environment

-- Mirror the branch recognizer and visit both arms in lowering order.
-- Pruning can delete loops but never reorder them. Reject a missing loop.
bodies :: Code -> [Code]
bodies (KRepeat h) = h:bodies h
bodies (KPair a b) = bodies a ++ bodies b
bodies (KSeq xs) = walk xs where
  walk (KPair p (KPair (KPair KZero KZero) (KSeq [])):
        KRepeat (KPair KZero (KPair KZero g)):KRepeat (KPair KZero f):rest)
    | startsSnd g = bodies p ++ bodies f ++ bodies g ++ walk rest
  walk (a:r) = bodies a ++ walk r
  walk [] = []
  startsSnd KSnd = True
  startsSnd (KSeq (KSnd:_)) = True
  startsSnd _ = False
bodies _ = []

loops :: G.Block a -> [Int]
loops (G.Block xs _) = concatMap (visit . snd) xs where
  visit (G.Choose _ a b) = loops a ++ loops b
  visit (G.Loop _ _ arg b) = arg:loops b
  visit _ = []

data Kind = Step | Cut | Survey | Split | SideScan | PrefixScan | GapScan | Quick | HeadScan | Width | Other deriving (Eq,Ord,Show)

identify :: Code -> Kind
identify h = maybe Step id (lookup h templates)
  where
    templates = [(body,k) | (k,t) <- [(Width,limbs),(Cut,suffixNodes),(Survey,survey),(Survey,taggedSurvey),(Split,both),(SideScan,oneSide False),(SideScan,oneSide True),(PrefixScan,prefixSide),(GapScan,headGap)]
                  ++ [(Quick,frontSurvey m) | m <- [LargerHeads,MaxHeads,SumHeads]]
                  ++ [(Quick,quickSurvey j) | j <- [1..8]] ++ [(HeadScan,headSurvey j) | j <- [1..8]],
                  mode <- FreeHeads : widthModes,
                  body <- take 1 (bodies (compile True (withWidth mode t)))]

data Phase = Entry | Body Int | Exit deriving (Eq,Ord,Show)
data Site = Site Phase Int Kind Int deriving (Eq,Ord)
-- Calls, iterations, dispatch, repeated calls, repeated dispatch,
-- previously seen tree dispatch, same-iteration repeat dispatch.
data Counts = Counts !Int !Int !Int !Int !Int !Int !Int
data Owner = Owner Site Bool Bool Bool
data Trace = Trace !(Map.Map Site Counts) !(S.Set (Kind,Val)) !(S.Set Val) !(S.Set (Kind,Val))
type Run = State Trace

add :: Site -> Counts -> Run ()
add site c = modify' $ \(Trace rows calls trees local) ->
  Trace (Map.insertWith combine site c rows) calls trees local
  where combine (Counts a b d e f g u) (Counts h i j k l m v) =
          Counts (a+h) (b+i) (d+j) (e+k) (f+l) (g+m) (u+v)

-- CompileE pairs the initial loop state with the enclosing environment.
-- For these two closed helpers that environment is exactly their argument.
seen :: Kind -> Val -> Run (Bool,Bool,Bool)
seen kind z | kind == Cut || kind == Survey = do
  let x = sndV z
      rest = sndV (sndV x)
      tree = if kind == Cut then sndV rest else rest
  unless (fstV x == N (nodeCount tree) && fstV (sndV x) == N (spineLen tree))
    (error "unexpected traversal environment")
  Trace rows calls trees local <- get
  -- Check the reported one-link finding on this workload.
  when (kind == Cut && S.member (kind,x) local && fstV rest /= N 1)
    (error "same-iteration repeat cut more than one link")
  put (Trace rows (S.insert (kind,x) calls) (S.insert tree trees) (S.insert (kind,x) local))
  pure (S.member (kind,x) calls,S.member tree trees,S.member (kind,x) local)
seen _ _ = pure (False,False,False)

clearLocal :: Run ()
clearLocal = modify' $ \(Trace rows calls trees _) -> Trace rows calls trees S.empty

-- Charge Enter, each Back and every body instruction to the helper.
-- Nested width tests belong to the enclosing traversal. Keep overhead
-- outside helpers separate, including argument preparation and unpacking.
profile :: I.IntMap Kind -> G.Graph -> Val -> (Val,Map.Map Site Counts)
profile labels graph x = (env I.! out,rows)
  where
    (env,Trace rows _ _ _) = runState (block Entry 0 Nothing (I.singleton 0 x) graph)
      (Trace (Map.singleton (Site Exit 0 Other 0) (Counts 0 0 1 0 0 0 0)) S.empty S.empty S.empty) -- Halt
    G.Block _ out = graph
    tick site n = add site (Counts 0 0 n 0 0 0 0)
    charge (Owner site repeated known local) k n =
      let cost flag = if flag then n else 0
      in add site (Counts 0 k n 0 (cost repeated) (cost known) (cost local))
    block :: Phase -> Int -> Maybe Owner -> I.IntMap Val -> G.Block a -> Run (I.IntMap Val)
    block phase depth owner slots (G.Block ops _) = walk phase slots ops
      where
        walk _ mem [] = pure mem
        walk ph mem ((dst,op):xs) = do
          let at = (mem I.!)
              next p y = walk p (I.insert dst y mem) xs
              overhead = Site ph depth Other 0
              pay n = case owner of
                Nothing -> tick overhead n
                Just o -> charge o 0 n
              simple G.Const = zeroV
              simple (G.LeftOf i) = fstV (at i)
              simple (G.RightOf i) = sndV (at i)
              simple (G.Cons i j) = pairV (at i) (at j)
              simple (G.Apply p i) = primVal p (at i)
          case op of
            G.Simple o -> pay 1 >> next ph (simple o)
            G.Choose c a b -> do
              pay 2
              let arm@(G.Block _ r) = if isZero (at c) then a else b
              m <- block ph (depth+1) owner mem arm
              next ph (m I.! r)
            G.Loop n z arg body@(G.Block _ (flag,y)) -> do
              let kind = labels I.! arg
                  site = Site ph depth kind arg
                  step = kind == Step
                  inside = case ph of Body j -> Body (j+1); _ -> Body 1
                  after = if step && ph == Entry then Exit else ph
              own <- case owner of
                Just o -> pure (Just o)
                Nothing | step -> pure Nothing
                Nothing -> do
                  (r,t,u) <- seen kind (at z)
                  add site (Counts 1 0 0 (fromEnum r) 0 0 0)
                  pure (Just (Owner site r t u))
              let edge k = case own of
                    Just o@(Owner s _ _ _) -> charge o (if s == site then k else 0) 1
                    Nothing -> tick (if k == 0 then overhead else Site inside depth Other 0) 1
                  loop f v | isZero f = pure v
                           | otherwise = do
                      when step clearLocal
                      m <- block (if step then inside else ph) depth own (I.insert arg v mem) body
                      edge 1
                      let result = m I.! y
                      if isZero (m I.! flag) then pure result else loop (sndV f) result
              edge 0
              value <- loop (at n) (at z)
              when step clearLocal
              next after value

main :: IO ()
main = do
  args <- getArgs
  unless (null args) (fail "expected no arguments")
  jobs >>= report [WindowFuel,BuiltState]

jobs :: IO [(String,Term,Val,Val)]
jobs = do
  source <- R.sources
  let larger = [(name ++ show n,t,s,input) | (name,t,s,_) <- source,
                  (n,input) <- case name of
                    "reverse" -> [(16::Int,listV (map N [1..16]))]
                    "sum" -> [(12,listV (map N [1..12]))]
                    "fib" -> [(7,N 7)]
                    _ -> []]
  pure (source ++ larger ++ [job | job@(name,_,_,_) <- T.jobs,name `elem` ["push24","swap24"]])

report :: [Mode] -> [(String,Term,Val,Val)] -> IO ()
report modes samples = do
  putStrLn "program,mode,phase,branch_depth,kind,site,calls,iterations,dispatch,repeat_calls,repeat_dispatch,seen_tree_dispatch,local_repeat_dispatch"
  forM_ samples $ \(name,t,s,i) -> do
    let (g,_) = P.prepare (compile True t)
        x = P.boundary s i
    forM_ modes $ \mode -> do
      term <- B.build mode 65536 32 g
      let code = compile True term
          (graph,flat) = P.prepare code
          kinds = map identify (bodies code)
          ids = loops graph
          (result,rows) = profile (I.fromList (zip ids kinds)) graph x
          total = sum [n | Counts _ _ n _ _ _ _ <- Map.elems rows]
          want = B.expected 65536 32 g x
      unless (length ids == length kinds && length (filter (== Step) kinds) == length (loops g))
        (fail ("loop mismatch " ++ show (name,mode,length ids,length kinds,filter (== Step) kinds,loops g)))
      let (actual,_) = P.raw flat 4096 8 x
      unless (result == want && actual == Right want)
        (fail ("answer mismatch " ++ name))
      cost <- P.check (graph,flat) x want
      unless (fromIntegral total == instructions cost) (fail (show (name,total,cost)))
      forM_ (Map.toList rows) $ \(Site ph depth kind arg,Counts a b c d e f u) ->
        putStrLn (intercalate "," ([name,show mode,show ph,show depth,show kind] ++ map show [arg,a,b,c,d,e,f,u]))

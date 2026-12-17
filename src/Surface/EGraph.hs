-- | A ground e-graph for unary calls in one lowered step. Variables name
-- values in this caller. Only equalities valid on every tree may enter
-- through the rule lookup. Whole-step links never enter this graph.
module Surface.EGraph (Rule(..), Candidate(..), Stage(..), search, searchWith, bySize) where

import Control.Monad (forM)
import Data.Containers.ListUtils (nubOrdOn)
import Data.List (sortOn)
import qualified Data.Map.Strict as M
import qualified Data.Set as S

import Core.Term
import qualified Surface.Traversal as T

data Rule = Rule Term Term [String] deriving (Eq,Ord)
type Proof = S.Set Rule

data Candidate = Candidate
  { bindings :: M.Map String (String,Term)
  , evidence :: M.Map Rule Int
  }

-- Each child is an existing binding, so we can recover the original
-- argument when extracting a call. Congruence uses the child's class.
data Node = Var String | Apply Term String deriving (Eq,Ord)
type Graph = M.Map Node (Node,Proof)

find :: Graph -> Node -> (Node,Proof)
find graph x = case M.lookup x graph of
  Just (y,why) | x /= y ->
    let (root,rest) = find graph y in (root,S.union why rest)
  _ -> (x,S.empty)

-- Representatives decrease in a fixed order. Keep witnesses on the
-- parent edges so extracted alternatives can report their dependencies.
merge :: Graph -> (Node,Node,Proof) -> Graph
merge graph (x,y,why)
  | a == b = graph
  | otherwise = M.insert (max a b) (min a b,S.unions [p,q,why]) graph
  where
    (a,p) = find graph x
    (b,q) = find graph y

-- Rebuild the index after unions. If x = y then f(x) = f(y), even
-- when the two applications came from different source expressions.
rebuild :: Graph -> Graph
rebuild graph
  | next == graph = graph
  | otherwise = rebuild next
  where
    groups = M.fromListWith (++)
      [ ((f,root),[(node,proof)]) | node@(Apply f x) <- M.keys graph
                                  , let (root,proof) = find graph (Var x) ]
    next = foldl' merge graph
      [(a,b,S.union p q) | (a,p):others <- M.elems groups, (b,q) <- others]

-- A match names the result, the actual argument and the evidence for
-- any intermediate equality. Matching through an e-class can expose a
-- fusion after another rewrite has proved an intervening call redundant.
matches :: Graph -> [(Term,Node,String,Proof)]
matches graph = singles ++ pairs
  where
    apps = [ (node,f,x) | node@(Apply f x) <- M.keys graph ]
    singles = [(f,node,x,S.empty) | (node,f,x) <- apps]
    byResult = M.fromListWith (++)
      [(root,[(f,x,p)]) | (node,f,x) <- apps, let (root,p) = find graph node]
    pairs = [(f >>> g,node,x,S.union p q)
            | (node,g,y) <- apps, let (root,q) = find graph (Var y)
            , (f,x,p) <- M.findWithDefault [] root byResult]

-- A round consults the store once per distinct function, including
-- negative lookups. Bound rounds and the number of new function keys
-- per round so reverse links cannot force unbounded exploration.
search :: Monad m => Int -> (Term -> m [(Term,[String])]) -> T.Body -> m [Candidate]
search limit lookupRules body =
  take limit . fst <$> searchWith limit lookupRules (const (pure bySize)) body

data Stage = Prefix | Final
type Rank a = Stage -> [(Term,Choice)] -> ([Choice],a)

bySize :: Rank ()
bySize _ xs = (map snd xs,())

-- Prepare a ranker only when the product of the choices exceeds the
-- budget. Retain one ranking record per contested expansion, in order.
-- The ranker sees complete callers, with any undecided bindings
-- retaining their original code.
-- Return the last expansion in priority order so the driver can skip
-- duplicate steps before charging the final alternative budget.
searchWith :: Monad m => Int -> (Term -> m [(Term,[String])])
           -> ([Term] -> m (Rank a)) -> T.Body -> m ([Candidate],[a])
searchWith limit lookupRules prepare body
  | limit <= 0 = pure ([],[])
  | otherwise = do
      graph <- saturate limit M.empty initial
      let choices = options entries graph
          -- Divide the budget instead of multiplying potentially huge
          -- choice counts. Reserve one additional slot for the source.
          prune = foldl' (\n xs -> div n (toInteger (length xs))) (toInteger limit + 1) choices == 0
          functions = S.toAscList (S.fromList [f | Apply f _ <- M.keys graph])
      if prune then do
        rank <- prepare functions
        pure (extract limit body rank choices)
      else pure (fst (extract limit body bySize choices),[])
  where
    entries = T.calls body
    variables = M.fromList [(v,(v,S.empty)) | (name,Just (x,_)) <- entries, v <- [Var x,Var name]]
    initial = foldl' merge variables
      [(Var name,Apply f x,S.empty) | (name,Just (x,f)) <- entries]
    width = max limit (2 * length entries)
    saturate 0 _ graph = pure graph
    saturate fuel memo graph = do
      let work = matches graph
          keys = S.fromList [f | (f,_,_,_) <- work, M.notMember f memo]
      additions <- forM (take width (S.toAscList keys)) $ \f -> do
        rules <- lookupRules f
        pure (f,take limit rules)
      let cache = M.union memo (M.fromList additions)
          -- A two-call expression already in this class need not be
          -- reintroduced as a single opaque application by a reverse edge.
          signature result f x = (fst (find graph result),f,fst (find graph (Var x)))
          present = S.fromList [signature result f x | (f,result,x,_) <- work]
          apply Id x = Var x
          apply f x = Apply f x
          next = rebuild $ foldl' merge graph
            [(result,apply g x,S.insert (Rule f g trace) proof)
            | (f,result,x,proof) <- work, (g,trace) <- M.findWithDefault [] f cache
            , S.notMember (signature result g x) present]
      if next == graph then pure graph else saturate (fuel-1) cache next

type Choice = (Integer,[(String,(String,Term),Proof)])

-- Keep the unmodified prefix available for later decisions, even when
-- every prior substitution was cheaper. Only score contested slots.
extract :: Int -> T.Body -> Rank a -> [[Choice]] -> ([Candidate],[a])
extract limit body rank choices =
  let (selected,records) = expand [(0,[])] choices
      candidates = [ Candidate (editsMap edits)
                       (M.fromListWith (+) [(rule,1) | (_,_,p) <- edits, rule <- S.toList p])
                   | (_,edits) <- selected, not (null edits) ]
  in (candidates,records)
  where
    editsMap edits = M.fromList [(name,call) | (name,call,_) <- edits]
    expand prior [] = (prior,[])
    expand prior (next:rest) =
      let variants = [(a+b,xs ++ ys) | (a,xs) <- next, (b,ys) <- prior]
          changed = filter (not . null . snd) variants
          -- Different sets of edits can emit the same caller after
          -- simplification. Share its score and keep one representative.
          callers = [(T.replaceMany body (editsMap edits),choice)
                    | choice@(_,edits) <- sortOn fst changed]
          stage = if null rest then Final else Prefix
          (best,record)
            | length changed > limit = let (xs,r) = rank stage (nubOrdOn fst callers) in (xs,[r])
            | otherwise = (sortOn fst changed,[])
          (selected,records) = case rest of
            [] -> (best,[])
            _ -> expand (filter (null . snd) variants ++ take limit best) rest
      in (selected,record ++ records)

-- Keep SSA scope when extracting, including when a class contains
-- cycles. A binding may only refer to an earlier binding or a host input.
options :: [(String,Maybe (String,Term))] -> Graph -> [[Choice]]
options entries graph = snd (foldl' choose (M.empty,[]) entries)
  where
    position = M.fromList (zip (map fst entries) [1::Int ..])
    earlier x y = M.findWithDefault 0 x position < position M.! y
    classes = M.fromListWith (++)
      [(root,[(node,p)]) | node <- M.keys graph
                         , let (root,p) = find graph node]
    asCall (Var x) = (x,Id)
    asCall (Apply f x) = (x,f)
    -- Reusing an earlier binding adds no application of its own.
    cost _ (_,Id) = 0
    cost prices (x,f) = M.findWithDefault 0 x prices + termSize f
    choose (prices,acc) (_,Nothing) = (prices,acc)
    choose (prices,acc) (name,Just original) =
      let (root,why) = find graph (Var name)
          alternatives =
            [(cost prices call,[(name,call,p)])
            | (node,reason) <- M.findWithDefault [] root classes
            , let call@(x,_) = asCall node
            , earlier x name, call /= original
            , let p = S.union why reason, not (S.null p)]
          ranked = sortOn fst ((cost prices original,[]):alternatives)
          more = if null alternatives then acc else ranked : acc
      in (M.insert name (fst (head ranked)) prices,more)

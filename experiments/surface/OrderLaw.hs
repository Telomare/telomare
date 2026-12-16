-- A stronger interpretation of the existing public equations. The
-- observation consists of a Boolean and the calls to one bound predicate.
module OrderLaw (Ordered, Path(..), checkOrder, observations, checkTraversal) where

import CallTrace
import Control.Monad (forM, unless)
import Control.Monad.State.Strict (lift)
import Data.Bifunctor (first)
import Data.List (find, nub)
import Data.Maybe (fromMaybe)
import Families (Source)
import FieldUse (predicateTable)
import PublicLaw (Law, arity, equation)
import Sealing (Public, provide)
import Surface.Syntax (Expr(..), modDefs, defName)
import SyntaxStudy (checkLibrary)

-- A question names the public arguments of one complete callback.
-- Keep every occurrence, including repeated questions with the same answer.
type Question = [String]
type Answers = [(Question,Bool)]
data Path = Path [(Question,Bool)] Bool deriving (Eq,Show)
data Ordered = Ordered Public [(Law,[Path])]

observations :: Ordered -> (Public,[(Law,[Path])])
observations (Ordered api proofs) = (api,proofs)

answer :: Answers -> Question -> Bool
answer known q = fromMaybe False (lookup q known)

predicate :: [String] -> Answers -> Int -> Value
predicate fields known = collect []
  where
    collect args n = Function $ \v -> case v of
      Mark x | elem x fields -> do
        let q = args ++ [x]
        if n > 1 then pure (collect q (n-1)) else do
          -- Identifiers from the law parser contain no whitespace.
          record (unwords q)
          pure (Bit (answer known q))
      _ -> lift (Left "expected an opaque public field")

verify :: Env -> Int -> Law -> Either String [Path]
verify env n law = case equation law of
  (pos,p:fields,lhs,rhs) -> first ((show pos ++ "  ") ++) $ do
    let observe known expr = do
          let scope = (p,predicate fields known n) : [(x,Mark x) | x <- fields] ++ env
          (result,calls) <- runTrace (evaluate scope expr)
          case result of
            Bit b -> pure (Path [(q,answer known q) | q <- map words calls] b)
            _ -> Left "expected a Boolean observation"
        render (Path calls result) = unwords
          (["[" ++ unwords (p:q) ++ " = " ++ show b ++ "]" | (q,b) <- calls] ++
           ["returns",show result])
        -- A difference under the default completion is a real witness.
        -- On agreement split only on the first fresh question reached.
        visit known = do
          actual@(Path calls _) <- observe known lhs
          expected <- observe known rhs
          unless (actual == expected) $
            Left ("ordered law fails\n  observed " ++ render actual ++
                  "\n  expected " ++ render expected)
          case find (\(q,_) -> lookup q known == Nothing) calls of
            Nothing -> pure [actual]
            Just (q,_) -> (++) <$> visit ((q,False):known) <*> visit ((q,True):known)
    visit []
  _ -> Left "expected a predicate parameter"

checkOrder :: (String,Source) -> FilePath -> String -> [Law] -> Either String Ordered
checkOrder (owner,src) file input laws = do
  unless (not (null laws)) (Left "expected an ordered law")
  signature@(name,_) <- checkLibrary src
  (api,body) <- provide [(owner,signature)] file input
  -- Establish public meaning before exposing any implementation to the proof.
  typed <- mapM (arity api) laws
  let ds = modDefs body
      names = map defName ds
  unless (names == nub names && all (\x -> notElem x (name:map fst base)) names)
    (Left "unsupported provider shadowing")
  (env,_) <- runTrace $ do
    ops <- library src name
    definitions (ops ++ base) ds
  proofs <- forM (zip typed laws) $ \(n,law) -> (,) law <$> verify env n law
  pure (Ordered api proofs)

-- Pointwise equality of two derived predicates on the same description.
-- Comparing child requests (with their origins checked by FieldUse)
-- lets us substitute the corresponding traces at each induction step.
checkTraversal :: Source -> Source -> Law -> Either String ()
checkTraversal impl model law = do
  let (pos,params,lhs,rhs) = equation law
      spine (EVar _ x) = Just [x]
      spine (EApp f (EVar _ x)) = (++ [x]) <$> spine f
      spine _ = Nothing
  first ((show pos ++ "  ") ++) $ do
    (f,n,actual) <- predicateTable impl
    (g,m,expected) <- predicateTable model
    unless (n == m && length params == n+1 && f /= g && all (flip notElem params) [f,g]
            && spine lhs == Just (f:params) && spine rhs == Just (g:params))
      (Left "expected corresponding predicate applications")
    unless (length actual == length expected) (Left "different structural cases")
    let render calls b = "calls " ++ show calls ++ " returns " ++ show b
    mapM_ (\((path,xs,a),(other,ys,b)) ->
      unless (path == other && xs == ys && a == b) $
        Left (path ++ "\n  observed " ++ render xs a ++ "\n  expected " ++ render ys b))
      (zip actual expected)

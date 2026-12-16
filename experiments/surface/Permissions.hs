-- A safety interface for finite observations. Only the public call
-- pattern and its guarded permissions survive the projection.
module Permissions (Permissions, Rule(..), publish, requirements, accepts, sameResults) where

import Control.Monad (forM_, unless)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Families (Source)
import OrderLaw (Ordered, Path(..), checkOrder, observations)
import PublicLaw (Law, equation, observationOnly)
import Sealing (Public)

type Question = [String]
type Answer = (Question,Bool)
type Guard = Set.Set Answer
data Rule = Allow [Answer] Question deriving (Eq,Ord,Show)
data Permissions = Permissions Public [(Law,[Rule])]

requirements :: Permissions -> (Public,[(Law,[Rule])])
requirements (Permissions api rules) = (api,rules)

-- Each question is guarded by facts available BEFORE it is asked.
-- Multiplicity and order of those facts have no significance.
prefixes :: Path -> [(Question,Guard)]
prefixes (Path calls _) = zip (map fst calls) (scanl (flip Set.insert) Set.empty calls)

-- Drop subsumed guards. Two guards that differ only in the answer to
-- one question allow the request independently of that answer.
simplify :: Set.Set Guard -> [Guard]
simplify guards
  | minimal == expanded = Set.toList minimal
  | otherwise = simplify expanded
  where
    xs = Set.toList guards
    minimal = Set.filter (\g -> not (any (\h -> Set.isProperSubsetOf h g) xs)) guards
    expanded = Set.union minimal (Set.fromList
      [rest | g <- Set.toList minimal, (q,True) <- Set.toList g,
              let rest = Set.delete (q,True) g,
              Set.member (Set.insert (q,False) rest) minimal])

publish :: Ordered -> Permissions
publish ordered = Permissions api [(observationOnly law, rules paths) | (law,paths) <- laws]
  where
    (api,laws) = observations ordered
    rules paths =
      let groups = Map.fromListWith Set.union
            [(q,Set.singleton g) | path <- paths, (q,g) <- prefixes path]
      in [Allow (Set.toList g) q | (q,gs) <- Map.toList groups, g <- simplify gs]

-- Reuse the order checker's complete exploration on each public call.
-- A reflexive observation only gathers paths. It imposes no order.
inspect :: Public -> [Law] -> (String,Source) -> FilePath -> String -> Either String [[Path]]
inspect api laws lib file input = do
  (actual,cases) <- observations <$> checkOrder lib file input (map observationOnly laws)
  unless (api == actual) (Left "different public signature")
  pure (map snd cases)

accepts :: Permissions -> (String,Source) -> FilePath -> String -> Either String ()
accepts (Permissions api cases) lib file input = do
  traces <- inspect api (map fst cases) lib file input
  forM_ (zip cases traces) $ \((law,rules),paths) ->
    forM_ (concatMap prefixes paths) $ \(q,seen) -> do
      let allowed (Allow facts call) = call == q && all (flip Set.member seen) facts
          (pos,_,_,_) = equation law
      unless (any allowed rules) $
        Left (show pos ++ "  no permission for " ++ unwords q ++ " after " ++ show (Set.toList seen))

-- An independent check for clients that also require the original
-- results. Two paths can coexist iff their shared answers agree.
sameResults :: Ordered -> (String,Source) -> FilePath -> String -> Either String ()
sameResults reference lib file input = do
  let (api,cases) = observations reference
      compatible xs ys = all (\(q,b) -> maybe True (== b) (lookup q ys)) xs
  traces <- inspect api (map fst cases) lib file input
  forM_ (zip cases traces) $ \((law,paths),actual) ->
    forM_ [(x,y) | Path xs x <- paths, Path ys y <- actual, compatible xs ys] $ \(x,y) ->
      let (pos,_,_,_) = equation law
      in unless (x == y) (Left (show pos ++ "  different public answer"))

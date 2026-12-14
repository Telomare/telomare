-- Compile-time evidence for combining child surveys. A site is a
-- reversed path of instruction positions and arm numbers in the plan.
module Backend.Arena.Planner.SurveyDemand (Site,Plan(..),mark,eligible) where

import Core.Build
import Data.List (stripPrefix)
import qualified Data.Set as S

type Site = [Int]

-- Only the analysis copy contains these free names. Keep the actual
-- field as well so that dependencies on earlier sites survive trimming.
mark :: Site -> Bool -> E -> E
mark site right x = Fs (x :& V ((if right then "R@" else "L@") ++ show site))

-- Possible left reads, possible right reads and sites with a path
-- that reads both. Products, lets and tests combine their dependencies.
-- Never take a cross product between mutually exclusive alternatives.
-- The last two sets record sites with an unavoidable right read and
-- sites with a possible left read in the absence of a right read.
type Sites = S.Set String
data Uses = Uses !Sites !Sites !Sites !Sites !Sites

data Plan = Separate | Joint | Tail deriving Eq

eligible :: Bool -> Bool -> Bool -> E -> Site -> Plan
eligible together tails avoidHeadOnly expr = \site ->
  let k = show site
  in if S.member k chosen then Joint
     else if tails && S.member k r && S.notMember k l then Tail
     else Separate
  where
    Uses l r paired _ headOnly = visit expr
    chosen | avoidHeadOnly = S.difference paired headOnly
           | together = paired
           | otherwise = S.intersection l r
    merge strict (Uses a b c u v) (Uses d e f w z) =
      let extra | strict = S.intersection a e <> S.intersection b d
                | otherwise = S.empty
          required = if strict then u <> w else S.intersection u w
          alone | strict = S.difference v w <> S.difference z u
                | otherwise = v <> z
      in Uses (a <> d) (b <> e) (c <> f <> extra) required alone
    both = merge True
    visit (V n) | Just k <- stripPrefix "L@" n = Uses (S.singleton k) S.empty S.empty S.empty (S.singleton k)
                | Just k <- stripPrefix "R@" n = Uses S.empty (S.singleton k) S.empty (S.singleton k) S.empty
    visit (a :& b) = both (visit a) (visit b)
    visit (Fs a) = visit a
    visit (Sn a) = visit a
    visit (Ap _ a) = visit a
    visit (Let _ a b) = both (visit a) (visit b)
    visit (IfZ c a b) = both (visit c) (merge False (visit a) (visit b))
    -- A zero-trip loop does not require any field read by the body.
    visit (Loop n a (_,h)) = both (visit n) (both (visit a) (merge False empty (visit h)))
    visit _ = empty
    empty = Uses S.empty S.empty S.empty S.empty S.empty

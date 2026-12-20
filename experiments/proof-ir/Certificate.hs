-- Regenerate the obligations from the program on replay.
-- An untrusted search proposes summary templates and proof trees.
module Certificate (Lemmas, Certificate(..), check, verify, checkLemmas) where

import Control.Monad (guard)
import Data.Maybe (isJust)
import qualified Data.IntSet as IS
import qualified Data.IntMap.Strict as IM
import Surface.IR
import Logic
import Extract

type Lemmas = IM.IntMap (Summary,Proof)
data Certificate = Certificate Lemmas (IM.IntMap Int) [Proof] (IM.IntMap Proof)

checkLemmas :: Program -> Lemmas -> Bool
checkLemmas p = all valid . IM.toList
  where
    valid (i,(claim,proof)) = case IM.lookup i (progInsts p) of
      Just f -> i == instId f && replay (induction p f claim) proof
      Nothing -> False

check :: Program -> Certificate -> Bool
check p = isJust . verify p

verify :: Program -> Certificate -> Maybe IS.IntSet
verify p (Certificate lemmas pre proofs sums) = do
  guard (checkLemmas p lemmas)
  guard (IM.isSubmapOfBy allowed pre (progInsts p))
  let (required,optional) = obligations pre (IM.map fst lemmas) p
  guard (cover required proofs)
  guard (IM.isSubmapOfBy (flip replay) sums optional)
  pure (IM.keysSet (progInsts p) IS.\\ IM.keysSet (IM.difference optional sums) IS.\\ IM.keysSet pre)
  where
    allowed j f = j >= 0 && j < length (instParams f) &&
                  not (instContract f) && instMeasure f == Nothing
    cover [] [] = True
    cover (Goal _ _ fs : gs) (q:qs) = replay fs q && cover gs qs
    cover _ _ = False

-- Instrument the real test suite without letting a trial decision
-- authorize code generation or suppress a seed error.
module Shadow (observe) where

import qualified Data.IntSet as IS
import qualified Data.IntMap.Strict as IM
import Data.Maybe (isNothing)
import Debug.Trace (trace)
import qualified AtomVariant
import Certificate
import Extract
import Search
import Surface.IR

observe :: Program -> ([a],IS.IntSet) -> ([a],IS.IntSet)
observe p result@(fs,linear) =
  let outcome = case propose p of
        Just proof -> case verify p proof of
          Nothing -> error "invalid trial proof"
          Just ids | not (null fs) -> "trial-only"
                   | ids /= linear -> "bounds-differ"
                   | otherwise -> "both"
        Nothing | null fs -> "seed-only"
                | otherwise -> "neither"
      (af,al) = AtomVariant.prove p
      atom | null af /= null fs = "atom-verdict-differs"
           | null fs && al /= linear = "atom-bounds-differ"
           | otherwise = "atom-agrees"
      detail | outcome == "seed-only" =
                 let (ls,pre) = discover p
                     (gs,_) = obligations pre (IM.map fst ls) p
                 in concat (take 1 [" " ++ show (obPos o) ++ " " ++ obWhat o
                                    | Goal _ o problem <- gs, isNothing (search 128 problem)])
             | otherwise = ""
  in trace (unwords ["proof-ir",outcome,atom,show (progStepPos p)] ++ detail) result

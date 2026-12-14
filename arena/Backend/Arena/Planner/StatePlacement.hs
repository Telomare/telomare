-- Work backwards from loop exits, adding dependencies around the cycle.
module Backend.Arena.Planner.StatePlacement (trimState) where

import Backend.Arena.Planner.BranchPlacement (readsField)
import Core.Build
import Core.Term (Term(Id))
import Data.List (isPrefixOf)
import qualified Data.Set as S

-- Only predictor repeats have a repeat% binder and a marked body result.
-- The output binding drops the fuel token. Its first field is the state.
trimState :: E -> E
trimState (Let j (Sn (Loop f (token :& state :& counts) (name,h))) rest)
  | "repeat%" `isPrefixOf` name || "children%" `isPrefixOf` name =
    let after = trimState rest
        body = trimState h
        fields = [[False],[True,False],[True,True,False],[True,True,True,False],[True,True,True,True]]
        extended = "children%" `isPrefixOf` name
        paths = [prefix ++ p | prefix <- if extended then [[False],[True,False],[True,True]] else [[]], p <- fields]
        mask live p (a :& b) | p `notElem` paths =
          mask live (p ++ [False]) a :& mask live (p ++ [True]) b
        mask live p x | any (p `isPrefixOf`) (S.toList live) = x
                      | otherwise = Z
        edge live (Let r (Ap Id ((flag :& payload) :& totals)) k) =
          Just (Let r ((flag :& mask live [] payload) :& totals) k)
        edge live (Let r a k) = Let r a <$> edge live k
        edge _ _ = Nothing
        exits = S.fromList [p | p <- paths, readsField j (False:p) after]
        -- Back can refresh on the new state's storage even if nobody
        -- reads that field on exit or at the next iteration.
        storage = [True,True,True,False]
        required = S.singleton (if extended then False:storage else storage)
        close live = case edge live body of
          Nothing -> (state,body)
          Just updated ->
            let reduced = optE updated
                next = live <> S.fromList [p | p <- paths, readsField name (True:False:p) reduced]
            in if next == live then (mask live [] state,reduced) else close next
        (initial,step) = close (exits <> required)
    in Let j (Sn (Loop f (token :& initial :& counts) (name,step))) after
trimState (Let j a b) = Let j (trimState a) (trimState b)
trimState (IfZ c a b) = IfZ c (trimState a) (trimState b)
trimState (Loop f a (name,h)) = Loop f a (name,trimState h)
trimState (Sn a) = Sn (trimState a)
trimState x = x

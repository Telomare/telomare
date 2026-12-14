-- Sink a binding only when all its uses are in one selected arm.
-- Core.Build supplies globally unique names. The generator marks
-- source-level tests with Ap Id to distinguish accounting guards.
module Backend.Arena.Planner.BranchPlacement (localize,pruneFields,readsField) where

import Core.Build
import Core.Term (Term(Id))
import qualified Data.Set as S

refs :: E -> S.Set String
refs x = case x of
  V n -> S.singleton n
  Z -> S.empty
  a :& b -> both a b
  Fs a -> refs a
  Sn a -> refs a
  Ap _ a -> refs a
  Let _ a b -> both a b
  IfZ c a b -> refs c <> both a b
  Loop n a (_,b) -> refs n <> both a b
  where both a b = refs a <> refs b

-- Process a sequence of bindings backwards from each join. A moved
-- binding brings its dependencies with it only if no other path needs
-- them. No binding or continuation is duplicated.
localize :: E -> E
localize = walk []
  where
    bind (name,a) = Let name a
    walk pending (Let j (IfZ (Ap Id test) yes no) rest) =
      join pending test yes no (refs rest) (\choice -> Let j choice (localize rest))
    walk pending (IfZ (Ap Id test) yes no) = join pending test yes no S.empty id
    walk pending (Let n a b) = walk ((n,a):pending) b
    walk pending out = foldl' (flip bind) out pending
    join pending test yes no after finish =
      let step (outer,l,r,o,x,y) item@(n,a)
            | S.notMember n o && S.member n x && S.notMember n y =
                (outer,bind item l,r,o,x <> refs a,y)
            | S.notMember n o && S.member n y && S.notMember n x =
                (outer,l,bind item r,o,x,y <> refs a)
            | otherwise = (item:outer,l,r,o <> refs a,x,y)
          (keep,left,right,_,_,_) = foldl' step
            ([],yes,no,refs test <> after,refs yes,refs no) pending
      in foldr bind (finish (IfZ test (localize left) (localize right))) keep

-- Identity markers distinguish ordinary and extended join payloads.
-- Test projection paths after dead let elimination. If a consumer uses
-- a whole subtree, conservatively retain every field below it.
pruneFields :: E -> E
pruneFields (Let j (IfZ (Ap Id (Ap Id mark)) yes no) rest) =
  let after = pruneFields rest
      (extended,test) = case mark of
        Ap Id t -> (True,t)
        _ -> (False,mark)
      desc at (v :& l :& p :& c :& n) =
        let keep suffix a = if readsField j (False:at ++ suffix) after then a else Z
        in keep [False] v :& keep [True,False] l :& keep [True,True,False] p :&
           keep [True,True,True,False] c :& keep [True,True,True,True] n
      desc _ other = other
      pack (Let n a b) = Let n a (pack b)
      pack ((d :& l :& r) :& totals) | extended =
        (desc [False] d :& desc [True,False] l :& desc [True,True] r) :& totals
      pack (d :& totals) | not extended = desc [] d :& totals
      pack other = other
      arm = pack . pruneFields
  in Let j (IfZ (Ap Id test) (arm yes) (arm no)) after
pruneFields (Let n a b) = Let n (pruneFields a) (pruneFields b)
pruneFields (IfZ c a b) = IfZ c (pruneFields a) (pruneFields b)
pruneFields x = x

readsField :: String -> [Bool] -> E -> Bool
readsField name target = go []
  where
    go path (V n) = n == name && and (zipWith (==) path target)
    go path (Fs a) = go (False:path) a
    go path (Sn a) = go (True:path) a
    go _ (a :& b) = anyUse [a,b]
    go _ (Let _ a b) = anyUse [a,b]
    go _ (Ap _ a) = go [] a
    go _ (IfZ c a b) = anyUse [c,a,b]
    go _ (Loop f a (_,b)) = anyUse [f,a,b]
    go _ Z = False
    anyUse = any (go [])

-- One proof fragment for total predicates and lists. The client receives
-- only the checked law, with no access to the producer's implementation.
module ElementLaw (Checked, producer, prove) where

import Control.Monad (unless)
import Data.List (nub)
import Surface.Syntax

newtype Checked = Checked { producer :: String }

require :: Bool -> String -> Either String ()
require ok err = unless ok (Left err)

distinct :: [String] -> Either String ()
distinct names = require (nub names == names) "shadowed binder in list law"

-- Recognize the defining equations, independently of the chosen name.
-- The current parser represents && by if, [] by 0, and cons by pairing.
checkEvery :: Def -> Either String ()
checkEvery d = case defClauses d of
  [ Clause _ [PVar _ _, PNat 0] (ENat 1)
    , Clause _ [PVar _ p, PPair (PVar _ x) (PVar _ xs)]
        (EIf _ (EApp (EVar _ test) (EVar _ item))
         (EApp (EApp (EVar _ recur) (EVar _ predArg)) (EVar _ tailArg)) (ENat 0))
    ] -> do
      distinct [defName d,p,x,xs]
      require ((test,item,recur,predArg,tailArg) == (p,x,defName d,p,xs))
        "expected the same predicate on the head and tail"
      case (defHeader d,defSig d) of
        (Nothing,Nothing) -> pure ()
        _ -> Left "unexpected contract on list predicate"
  _ -> Left "unrecognized list predicate"

-- The only element in scope is the head x. Check every constructed value
-- for both possible outcomes of p x. An unchanged recursive call on the
-- tail carries the induction hypothesis. Nothing is assumed about xs itself.
checkStep :: String -> String -> String -> String -> Bool -> Expr -> Either String ()
checkStep self p x xs holds = go True
  where
    go _ (ENat 0) = pure ()
    go reachable (EPair (EVar _ y) rest) = do
      require (y == x) "expected the current head"
      require (not reachable || holds) "emitted a head without establishing the predicate"
      go reachable rest
    go _ (EApp (EApp (EVar _ f) (EVar _ q)) arg) = case arg of
      EVar _ ys | (f,q,ys) == (self,p,xs) -> pure ()
      _ -> Left "induction requires the same predicate and a proper tail"
    go reachable (EIf _ (EApp (EVar _ q) (EVar _ y)) t f) = do
      require ((q,y) == (p,x)) "unknown branch test"
      go (reachable && holds) t
      go (reachable && not holds) f
    go reachable (EVar _ y) | y == xs =
      require (not reachable) "no element guarantee on the original tail"
    go _ _ = Left "unsupported step in list proof"

prove :: [Def] -> Def -> Either String Checked
prove scope d = do
  let self = defName d
  case (defHeader d,defSig d) of
    (Just (Header _ [PVar _ p,PVar _ xs] Nothing
      (Just (ELam _ [PVar _ out] (EApp (EApp (EVar _ law) (EVar _ q)) (EVar _ ys)))) Nothing),Nothing) -> do
        distinct [self,p,xs,out,law]
        require ((p,out) == (q,ys)) "law must describe the supplied predicate and result"
        case filter ((== law) . defName) scope of
          [def] -> checkEvery def
          _ -> Left "missing or ambiguous list predicate"
    _ -> Left "expected an element postcondition"
  case defClauses d of
    [Clause _ [PVar _ p,PVar _ xs] body] -> do
      distinct [self,p,xs]
      case body of
        ENat 0 -> pure ()
        EVar _ v | v == xs -> Left "no element guarantee on the original list"
        _ -> Left "unsupported nonrecursive producer"
    [ Clause _ [PVar _ _,PNat 0] (ENat 0)
      , Clause _ [PVar _ p, PPair (PVar _ x) (PVar _ xs)] body
      ] -> do
        distinct [self,p,x,xs]
        mapM_ (\holds -> checkStep self p x xs holds body) [False,True]
    _ -> Left "expected a complete structural list definition"
  pure (Checked self)

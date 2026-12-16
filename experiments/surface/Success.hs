-- Infer conditional result facts from the predicate's public domain.
-- No implementation or proof program is part of the client's interface.
module Success (Contract, infer, inferBoth, forget, forgetAnswer, describe, accepts,
                checkTrial, predicateName, answerTest, domainTest) where

import Control.Monad (unless)
import Data.List (nubBy, sort)
import qualified Data.Map as Map
import Guarded (checkClient, checkPredicate)
import OrderLaw (Ordered)
import Surface.Compile (Loaded(..), compileLoaded)
import Surface.Parser (parseModule)
import Surface.Syntax
import SyntaxStudy (binding, call, studyPrelude, var)

-- Each answer can have its own necessary condition. No condition means
-- we must consider that answer possible on every legal input.
data Contract = Contract String Expr (Maybe Expr) (Maybe Expr)

predicateName :: Contract -> String
predicateName (Contract name _ _ _) = name

forgetAnswer :: Bool -> Contract -> Contract
forgetAnswer True (Contract f pre _ no) = Contract f pre Nothing no
forgetAnswer False (Contract f pre yes _) = Contract f pre yes Nothing

forget :: Contract -> Contract
forget = forgetAnswer True . forgetAnswer False

-- A public projection for diagnostics. Source positions and local
-- parameter names have already been erased.
describe :: Contract -> String
describe (Contract name pre yes no) =
  name ++ " a b requires " ++ render pre ++ ensures yes no
  where
    ensures Nothing Nothing = ""
    ensures t f = " ensures \\ok -> if ok then " ++ maybe "True" render t
      ++ " else " ++ maybe "True" render f
    render (EVar _ "@a") = "a"
    render (EVar _ "@b") = "b"
    render (EVar _ x) = x
    render (ENat n) = show n
    render (EApp (EApp (EVar _ op) x) y) | elem op [">","<","==","+"] =
      "(" ++ render x ++ " " ++ op ++ " " ++ render y ++ ")"
    render (EApp f x) = "(" ++ render f ++ " " ++ render x ++ ")"
    render (EIf _ c x y) = "(if " ++ render c ++ " then " ++ render x ++ " else " ++ render y ++ ")"
    render _ = error "unexpected binder in contract"

params :: [String]
params = ["@a","@b"]

-- Simultaneous renaming in a binder-free, first-order requirement.
rename :: [(String,String)] -> Expr -> Either String Expr
rename env = go
  where
    go (EVar _ x) = pure (var (maybe x id (lookup x env)))
    go (EApp f x) = EApp <$> go f <*> go x
    go (EIf _ c x y) = EIf noPos <$> go c <*> go x <*> go y
    go n@(ENat _) = pure n
    go _ = Left "expected a binder-free predicate requirement"

predicate :: Module -> Either String Def
predicate (Module [] [] [d]) = do
  unless (notElem (defName d) ["mod","step","trial"]) (Left "reserved predicate name")
  checkPredicate 2 d
  pure d
predicate _ = Left "expected one closed predicate"

-- The ordinary prover checks a wrapper over two independent, arbitrary
-- natural inputs. Check the domain before calling the implementation.
-- A replacement can accept more inputs than the published domain.
accepts :: Contract -> Module -> Either String ()
accepts (Contract name pre yes no) impl = do
  d <- predicate impl
  unless (name == defName d) (Left "different predicate name")
  base <- studyPrelude
  let pos = Pos "<contract>" 1 1
      pats = map (PVar pos) params
      post Nothing Nothing = Nothing
      post t f = Just (ELam pos [PVar pos "@ok"]
        (EIf pos (var "@ok") (maybe (var "True") id t) (maybe (var "True") id f)))
      invoke = foldl EApp (EVar pos name) (map var params)
      wrapper = (binding "@published" params invoke)
        {defPos = pos,defHeader = Just (Header pos pats (Just pre) (post yes no) Nothing)}
      test = call "@published" (map var params)
      guardNat x body = EIf pos (call "Nat" [var x]) body (ENat 0)
      check = foldr guardNat (EIf pos pre test (ENat 0)) params
      site = Pos "<probe>" 1 1
      arg = PPair PWild (foldr1 PPair pats)
      step = Def "step" site
        [Clause site [arg] (EPair (ENat 0) check),
         Clause site [PWild] (EPair (ENat 0) (ENat 0))] Nothing Nothing
      probe = Module [] [] [d,wrapper,step]
  () <$ compileLoaded (Loaded base (Map.singleton "Probe" probe) "Probe")

-- The original experiment tries only the exchanged arguments on True.
infer :: Module -> Either String Contract
infer = inferWith [True] [reverse params]

-- All non-identity ways to supply two arguments from two parameters.
inferBoth :: Module -> Either String Contract
inferBoth = inferWith [True,False] [[x,y] | x <- params, y <- params, [x,y] /= params]

inferWith :: [Bool] -> [[String]] -> Module -> Either String Contract
inferWith answers roles impl = do
  d <- predicate impl
  let name = defName d
  (pre,candidates) <- case defHeader d of
    Nothing -> pure (var "True",[])
    Just h | Just req <- hdRequires h -> do
      let args = [x | PVar _ x <- hdParams h]
          instantiate names = rename (zip args names) req
      domain <- instantiate params
      expressions <- mapM instantiate roles
      pure (domain,nubBy same expressions)
    _ -> Left "expected an input requirement"
  -- Check safety before trying any optional fact. A constant answer
  -- tests whether the input domain alone would imply the candidate.
  let basic = Contract name pre Nothing Nothing
      useful b fact =
        let constant = Module [] [] [binding name params (var (show b))]
            test = if b then Contract name pre (Just fact) Nothing
                        else Contract name pre Nothing (Just fact)
        in case (accepts test constant, accepts test impl) of
          (Left _,Right ()) -> True
          _ -> False
      facts b | notElem b answers = Nothing
              | otherwise = combine (filter (useful b) candidates)
      combine [] = Nothing
      combine es = Just (foldr1 (\x y -> EIf noPos x y (ENat 0)) es)
  accepts basic impl
  let inferred = Contract name pre (facts True) (facts False)
  accepts inferred impl
  pure inferred
  where
    same (EVar _ x) (EVar _ y) = x == y
    same (ENat x) (ENat y) = x == y
    same (EApp f x) (EApp g y) = same f g && same x y
    same (EIf _ c x y) (EIf _ d u v) = same c d && same x u && same y v
    same _ _ = False

-- Proof-only test for one answer. The requirement is checked before
-- the corresponding condition becomes available in a continuation.
model :: Contract -> [String] -> Expr -> Def
model (Contract name pre _ _) args condition =
  let pos = Pos "<answer>" 1 1
      header = Header pos (map (PVar pos) args) (Just pre) Nothing Nothing
  in (binding name args condition) {defPos = pos,defHeader = Just header}

answerTest :: Contract -> Def
answerTest contract@(Contract _ _ yes no) =
  model contract (params ++ ["@answer"]) $
    EIf noPos (var "@answer") (maybe (var "True") id yes) (maybe (var "True") id no)

-- Inference established that this test itself is defined on all inputs.
domainTest :: Contract -> Def
domainTest (Contract _ pre _ _) =
  (binding "@domain" params pre) {defPos = Pos "<domain>" 1 1}

-- For positive short-circuit conjunction, taking every permitted success
-- reaches the longest possible prefix. The result of this proof-only
-- predicate must not escape into an arbitrary continuation.
checkTrial :: (String,Ordered) -> (String,Contract) -> Module -> Either String ()
checkTrial observer@(owner,_) (policy,contract@(Contract _ _ yes _)) (Module imports [] [trial]) = do
  unless (owner /= policy && sort (map snd imports) == sort [owner,policy])
    (Left "expected the observer and predicate imports")
  let positive = model contract params (maybe (var "True") id yes)
      client = Module [(noPos,owner)] [] [positive,trial]
  -- Probe all Nat inputs. The host only returns the answer, so no later
  -- obligation can depend on the model's choice of a permitted True.
  host <- parseModule "<trial>" (unlines
    ["import Client","step (_, (s,x)) = (s, if Nat x then trial x else 0)","step _ = (0,0)"])
  checkClient observer host client
checkTrial _ _ _ = Left "expected one client observation"

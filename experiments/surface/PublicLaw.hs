-- Laws over one abstract field domain and a total field predicate.
module PublicLaw (Law, parseLaws, equation, observationOnly, arity, checkProvider, Witness, diagnostic, replay,
                  Verified, publish, publishWithBody, checkImplementation, facts, Cover, parseCover) where

import Control.Monad (forM, unless, when)
import Data.Bifunctor (first)
import Data.List (find, nub)
import qualified Data.Set as Set
import Families (Source(..), bool, expr)
import Sealing (Public, enter, provideWithDecl)
import Representation (Cover, parseCover, coverage)
import Symbolic
import Surface.Lexer
import Surface.Syntax
import SyntaxStudy (Decl, binding, call, checkLibrary, var)
import Unify

-- Both sides are expressions. Lowercase names on the left are applications,
-- never patterns. Lower Boolean connectives to the same conditional
-- forms as the surface parser. Each proof pass checks its own fragment.
data Law = Law Pos String [String] Expr Expr

equation :: Law -> (Pos,[String],Expr,Expr)
equation (Law p op args lhs rhs) = (p,op:args,lhs,rhs)

-- A request to observe the left side without retaining a proposed
-- implementation, traversal or value promise. Its equation is reflexive.
observationOnly :: Law -> Law
observationOnly (Law p op args lhs _) = Law p op args lhs lhs

parseLaws :: FilePath -> String -> Either String [Law]
parseLaws file input = do
  tokens <- lexSource file input
  case tokens of
    Token _ TVOpen : rest -> items rest
    _ -> Left "expected at least one law"
  where
    items (Token p (TVar "law") : ts) = do
      let (line,next) = break (\t -> elem (tok t) [TSym ';',TVClose]) ts
      l <- first ((show p ++ "  ") ++) (equation p line)
      case next of
        [Token _ TVClose,Token _ TEOF] -> Right [l]
        Token _ (TSym ';') : more -> (l:) <$> items more
        _ -> Left "expected end of law"
    items _ = Left "expected law"
    equation p ts = do
      let (params,body) = break ((== TOp ".") . tok) ts
      names <- forM params $ \t -> case tok t of
        TVar x | x /= "_" -> Right x
        _ -> Left "expected a bound name"
      unless (names == nub names) (Left "duplicate law parameter")
      case (names,body) of
        (op:args,_:rest) -> do
          (lhs,more) <- term rest
          case more of
            Token _ (TOp "="):rhs -> do
              (result,end) <- term rhs
              unless (null end) (Left "unexpected token after equation")
              pure (Law p op args lhs result)
            _ -> Left "expected ="
        _ -> Left "expected a predicate and a dot"
    term (Token p (TKw "if"):ts) = do
      (c,more) <- term ts
      case more of
        Token _ (TKw "then"):yes -> do
          (t,next) <- term yes
          case next of
            Token _ (TKw "else"):no -> do
              (e,rest) <- term no
              pure (EIf p c t e,rest)
            _ -> Left "expected else in law"
        _ -> Left "expected then in law"
    term ts = do
      (x,more) <- conjunction ts
      case more of
        Token p (TOp "||"):right -> do
          (y,rest) <- term right
          pure (EIf p x (ENat 1) y,rest)
        _ -> pure (x,more)
    conjunction ts = do
      (x,more) <- atom ts
      application x more
    application x (Token p (TOp "&&"):ts) = do
      (y,rest) <- conjunction ts
      pure (EIf p x y (ENat 0),rest)
    application x ts@(t:_) | notElem (tok t) [TSym ')',TOp "=",TOp "||",TKw "then",TKw "else"] = do
      (y,more) <- atom ts
      application (EApp x y) more
    application x ts = Right (x,ts)
    atom (Token p (TVar x):ts) = Right (EVar p x,ts)
    atom (Token p (TCon x):ts) = Right (EVar p x,ts)
    atom (Token _ (TSym '('):ts) = do
      (x,more) <- term ts
      case more of
        Token _ (TSym ')'):rest -> Right (x,rest)
        _ -> Left "unclosed parenthesis"
    atom _ = Left "expected a law expression"

-- Establish the public meaning before unfolding any implementation.
-- Infer predicate arity from the uses. Neither operand can specialize
-- the field domain to a concrete type.
arity :: Public -> Law -> Either String Int
arity api (Law _ op args lhs rhs) = run $ do
  let public = enter (Rigid 0) api
      field = Atom "field"
  when (any (\x -> elem x (map fst public)) (op:args)) $
    reject "law parameter shadows an export"
  predicate <- fresh
  let env = (op,pure predicate) : [(x,pure field) | x <- args] ++ public ++
            [("True",pure bool),("False",pure bool)]
      count n (Bin "→" x y) = unify x field >> count (n+1) y
      count n t | n > 0 && t == bool = pure n
                | otherwise = reject "expected a field predicate"
  expr nat env lhs >>= unify bool
  expr nat env rhs >>= unify bool
  resolve predicate >>= count 0

data Witness = Witness Pos (Maybe Def) Expr Expr Bool Bool

-- Only look for short witnesses AFTER proving a difference. For a reversal
-- try making the first arguments large and comparing with (>).
orderWitness :: Formula -> Formula -> Maybe (Set.Set String,Bool,Bool)
orderWitness (All a) (All b) = find distinguishes (map trial [a,b])
  where
    trial tests =
      let high = Set.fromList [x | [x,_] <- Set.toList tests]
          greater [x,y] = Set.member x high && Set.notMember y high
          greater _ = False
      in (high,all greater a,all greater b)
    distinguishes (_,x,y) = x /= y
orderWitness _ _ = Nothing

separate :: Int -> Law -> Formula -> Formula -> Maybe Witness
separate n (Law p op args lhs rhs) left right
  | left == right = Nothing
  | otherwise = Just (Witness p helper (ground lhs) (ground rhs) actual promised)
  where
    params = ["x" ++ show i | i <- [1..n]]
    (predicate,numbers,helper,actual,promised) = case (left,right) of
      (All a,All b)
        | n == 2, Just (high,x,y) <- orderWitness left right ->
            (">",[if Set.member v high then 1 else 0 | v <- args],Nothing,x,y)
        | otherwise ->
            -- Distinct numerals isolate one unmatched call. Give it
            -- the answer False and return True on every other tuple.
            let xs = Set.findMin (Set.union (Set.difference a b) (Set.difference b a))
                test (v,x) rest = EIf p (call "==" [var v,ground (var x)]) rest (var "True")
                body = foldr test (var "False") (zip params xs)
            in (op,[0..],Just (binding op params body),Set.notMember xs a,Set.notMember xs b)
      -- All calls true separates an impossible side from any conjunction.
      _ | n == 2 -> ("==",repeat 0,Nothing,left /= Never,right /= Never)
        | otherwise -> (op,repeat 0,Just (binding op params (var "True")),left /= Never,right /= Never)
    subst = zip args (map ENat numbers)
    ground (EVar _ x) | Just v <- lookup x subst = v
    ground (EVar _ x) | x == op = var predicate
    ground (EApp f x) = EApp (ground f) (ground x)
    ground (EIf q x y z) = EIf q (ground x) (ground y) (ground z)
    ground x = x

-- Derive the public signature and executable bindings from the same sources.
-- Check every equation against the interface before evaluating any of them.
-- An unsupported proof is distinct from a refutation with a witness.
checkProvider :: (String,Source) -> FilePath -> String -> [Law]
              -> Either String ((Public,Module),[Witness])
checkProvider library file input laws = do
  when (null laws) (Left "expected a law")
  (_,provider,_,ws) <- assess (Just library) file input laws
  pure (provider,ws)

assess :: Maybe (String,Source) -> FilePath -> String -> [Law]
       -> Either String (Decl,(Public,Module),Values,[Witness])
assess supply file input laws = do
  (imports,operations) <- case supply of
    Nothing -> pure ([],Nothing)
    Just (owner,library) -> do
      signature <- checkLibrary library
      pure ([(owner,signature)],Just (fst signature,library))
  (decl,provider@(api,body)) <- provideWithDecl imports file input
  typed <- forM laws $ \law@(Law p _ _ _ _) ->
    first ((show p ++ "  ") ++) (arity api law)
  impl <- bindings operations body
  outcomes <- forM (zip typed laws) $ \(n,law@(Law p op args lhs rhs)) -> do
    let env = (op,observe n []) : [(x,Field x) | x <- args] ++ constants ++ impl
        side e = first ((show p ++ "  ") ++) (evaluate env e >>= asBool)
    actual <- side lhs
    promised <- side rhs
    pure (separate n law actual promised)
  pure (decl,provider,impl,[w | Just w <- outcomes])

-- The client can inspect this interface but cannot attach unchecked
-- equations, a different provider's coverage, or an implementation.
data Verified = Verified Public [Law] [(String,Int)]

facts :: Verified -> (Public,[Law],[(String,Int)])
facts (Verified api laws cases) = (api,laws,cases)

publish :: (String,Source) -> FilePath -> String -> [Law] -> Maybe Cover
        -> Either String Verified
publish library file input laws claim =
  fst <$> publishWithBody (Just library) file input laws claim

-- Only the linker needs the body. Client proofs take the first component.
publishWithBody :: Maybe (String,Source) -> FilePath -> String -> [Law] -> Maybe Cover
                -> Either String (Verified,Module)
publishWithBody library file input laws claim = do
  (verified,_,_,body) <- checkImplementation library file input laws claim
  pure (verified,body)

-- A private adapter can match on this declaration. Keep its definitions
-- and symbolic environment tied to the same verified implementation.
checkImplementation :: Maybe (String,Source) -> FilePath -> String -> [Law] -> Maybe Cover
                    -> Either String (Verified,Decl,Values,Module)
checkImplementation library file input laws claim = do
  (decl,(api,body),impl,ws) <- assess library file input laws
  unless (null ws) (Left (concatMap diagnostic ws))
  cases <- case claim of
    Nothing -> Right []
    Just cover -> coverage api decl impl cover
  pure (Verified api laws cases,decl,impl,body)

render :: Expr -> String
render (EVar _ x) | elem x ["==",">"] = "(" ++ x ++ ")"
render (EVar _ x) = x
render (ENat n) = show n
render (EApp (EApp (EVar _ op) x) y) | elem op ["==",">"] =
  render x ++ " " ++ op ++ " " ++ render y
render (EApp f x) = render f ++ " " ++ case x of
  EApp _ _ -> "(" ++ render x ++ ")"
  _ -> render x
render (EIf _ x y (ENat 0)) = render x ++ " && " ++ render y
render (EIf _ x y z) = "if " ++ render x ++ " then " ++ render y ++ " else " ++ render z
render _ = error "not a law expression"

diagnostic :: Witness -> String
diagnostic (Witness p helper lhs rhs actual promised) = unlines $
  [show p ++ "  law fails"] ++
  [unwords (defName d : [x | PVar _ x <- ps]) ++ " = " ++ render e
    | Just d <- [helper], [Clause _ ps e] <- [defClauses d]] ++
  ["  " ++ render lhs ++ " gives " ++ show actual,
   "  expected " ++ show promised ++ explanation]
  where
    explanation | render rhs == show promised = ""
                | otherwise = " from " ++ render rhs

-- The witness is executable using just the public module.
replay :: String -> Witness -> (Module,(Bool,Bool))
replay owner (Witness p helper lhs rhs actual promised) =
  let step = Def "step" p [Clause p [PWild] (EPair (ENat 0) (EPair lhs rhs))] Nothing Nothing
  in (Module [(p,owner)] [] ([d | Just d <- [helper]] ++ [step]),(actual,promised))

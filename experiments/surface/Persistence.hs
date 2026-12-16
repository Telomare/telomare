-- Public and private storage adapters. The proof and the runtime consume the same
-- checked clauses. Only their interpretation of the saved data differs.
module Persistence (Adapter, prepare, preparePublic, storage, reconstruction, observations) where

import BuilderCases
import Control.Monad (foldM, forM, forM_, unless, when)
import Data.Bifunctor (first)
import Data.List (nub, sort)
import Families (Source(..), bool, expr)
import PublicLaw
import Representation (admits, build, image)
import Sealing (Public, enter, link)
import Surface.Lexer (lexSource)
import Surface.Parser (parseModule)
import Surface.Syntax
import Symbolic
import SyntaxStudy (Decl(..), applied, call, checkDefinitions, constructorEnv, var)
import Unify

type Cases = [(String,Int)]
data Adapter = Adapter
  { api :: Public
  , builders :: Cases
  , wire :: Decl
  , env :: Values
  , explain :: Value -> Either String String
  , modules :: [(String,Module)]
  }

-- One flat constructor pattern per case. Results apply one output
-- operation to a selection of the bound fields. This checks totality and
-- forbids a codec from inspecting, inventing or coercing opaque fields.
clauses :: Cases -> Cases -> Def -> Either String ()
clauses inputs outputs d = do
  case (defHeader d,defSig d) of
    (Nothing,Nothing) -> pure ()
    _ -> Left "unsupported adapter contract"
  names <- forM (defClauses d) $ \(Clause p pats body) -> first ((show p ++ "  ") ++) $ do
    (name,fields) <- case pats of
      [PCon _ x ps] | lookup x inputs == Just (length ps) -> Right (x,ps)
      _ -> Left ("expected one complete input pattern for " ++ defName d)
    bound <- fmap concat $ forM fields $ \pat -> case pat of
      PVar _ x -> Right [x]
      PWild -> Right []
      _ -> Left "cannot inspect a field"
    unless (nub bound == bound) (Left "repeated pattern variable")
    let check (EApp f (EVar _ x)) n | elem x bound = check f (n+1)
        check (EVar _ f) n | notElem f bound && lookup f outputs == Just n = Right ()
        check _ _ = Left ("invalid " ++ defName d ++ " result")
    check body 0
    pure name
  unless (sort names == sort (map fst inputs)) $
    Left (defName d ++ " needs exactly one equation per alternative")

prepare :: Maybe (String,Source) -> [Law] -> Cover -> Decl
        -> (FilePath,String) -> (FilePath,String) -> Either String Adapter
prepare supply laws cover schema@(Decl _ _ constructors) (file,input) (path,text) = do
  (verified,Decl _ _ private,impl,body) <- checkImplementation supply file input laws (Just cover)
  let (public,_,cases) = facts verified
  m <- parseModule path text
  (save,restore) <- case modDefs m of
    [s,r] | map defName [s,r] == ["save","restore"], null (modImports m), null (modData m) ->
      Right (s,r)
    _ -> Left "expected save and restore"
  when (any (\x -> elem x ["save","restore"]) (map fst (enter (Rigid 0) public))) $
    Left "shadowed adapter operation"
  clauses private constructors save
  clauses constructors cases restore
  lowered <- mapM (privatePattern impl) (defClauses save)
  let writer = save {defClauses = lowered}
  scope <- define (map stored constructors ++ impl) writer >>= flip define restore
  -- Interpret the same restore clauses with public builders that record
  -- their arguments. Diagnostics need no names from the representation.
  traceEnv <- define (map stored cases) restore
  finish supply schema verified body [writer,restore] scope traceEnv

-- Only the provider needs to produce the eliminator. Typecheck the
-- ordinary library using its signature and the two public interfaces.
preparePublic :: [String] -> Maybe (String,Source) -> [Law] -> Cover -> Decl
              -> (FilePath,String) -> (FilePath,String) -> Either String Adapter
preparePublic selection supply laws cover schema@(Decl wireName _ cs) (file,input) (path,text) = do
  provider@(verified,_,impl,body) <- checkImplementation supply file input laws (Just cover)
  (chosen,foldEdit) <- publicCases "foldEdit" selection provider
  let (public,_,cases) = facts verified
      edit = Rigid 0
      visible = enter edit public
      ops = [("foldEdit",caseType edit chosen),("foldSaved",caseType (Atom wireName) cs)]
      foldSaved = dataCases "foldSaved" schema
      signatures = ops ++ visible ++ constructorEnv schema
  m <- parseModule path text
  tokens <- lexSource path text
  unless (map snd (modImports m) == ["Edits"] && null (modData m)) $
    Left "expected a library importing Edits"
  let names = map fst signatures ++ map defName (modDefs m)
  unless (names == nub names) (Left "shadowed library operation")
  (lib,exports) <- checkDefinitions Nothing [] signatures (Source m tokens)
  let a = Atom "field"
      abstract = Bin "app" edit a
      saved = applied wireName a
      require x t = maybe (reject ("missing " ++ x)) (>>= unify t) (lookup x exports)
  run $ do
    require "save" (abstract ~> saved)
    require "restore" (saved ~> abstract)
  let defs = foldEdit : foldSaved : modDefs lib
      visibleValues = filter (\(x,_) -> x `elem` map fst visible) impl
      interpret vs = foldM define (map stored cs ++ vs) defs
  scope <- interpret visibleValues
  traceEnv <- interpret (map stored cases ++ visibleValues)
  finish supply schema verified body defs scope traceEnv

finish :: Maybe (String,Source) -> Decl -> Verified -> Module -> [Def]
       -> Values -> Values -> Either String Adapter
finish supply schema@(Decl wireName _ constructors) verified body defs scope traceEnv = do
  let (public,_,cases) = facts verified
      names = wireName : map fst constructors
  unless (nub names == names && all (\x -> notElem x ["L","R","Nat","True","False"]) names) $
    Left "ambiguous saved declaration"
  -- Check validity even for well-formed records that save never emits.
  patterns <- mapM (\b -> build scope "" b >>= image) cases
  forM_ constructors $ \c -> do
    record <- build (map stored constructors) "field" c
    result <- invoke scope "restore" [record] >>= image
    unless (any (admits result) patterns) (Left ("invalid restore for " ++ fst c))
  let describe saved = invoke traceEnv "restore" [saved] >>= displayCall
  -- The host example specializes the field to Nat. Its stored format
  -- uses the current compiler's data encoding and membership predicate.
  let dataDecl = DataDecl (Pos "<saved>" 1 1) wireName
        [(x,replicate n (var "Nat")) | (x,n) <- constructors]
      adapter = Module [(noPos,"Edits")] [dataDecl] defs
      imported = [(name,lib) | Just (name,Source lib _) <- [supply]]
      linked = ("Storage",adapter) : link "Edits" (public,body) ++ imported
  pure (Adapter public cases schema scope describe linked)

storage :: Adapter -> [(String,Module)]
storage = modules

displayCall :: Value -> Either String String
displayCall (Stored name fields) = do
  let field (Field x) = Right x
      field _ = Left "expected a symbolic field"
  xs <- mapM field fields
  pure (unwords (name:xs))
displayCall _ = Left "expected a constructor or builder call"

-- Separate providers have distinct domain identities. Relate their values
-- by calling corresponding public builders with the same abstract fields.
compatible :: Adapter -> Adapter -> Either String ()
compatible old new = do
  let schema (Decl name _ cs) = (name,cs)
  unless (schema (wire old) == schema (wire new)) (Left "different saved schemas")
  unless (api old == api new && sort (builders old) == sort (builders new)) $
    Left "different public interfaces"

invoke :: Values -> String -> [Value] -> Either String Value
invoke bindings' op args =
  let xs = ["@" ++ show i | i <- [1::Int .. length args]]
  in evaluate (zip xs args ++ bindings') (call op (map var xs))

-- Equality here is meta-level identity of target tags and field origins.
-- The old representation is never compared to the new one.
reconstruction :: Adapter -> Adapter -> Either String [String]
reconstruction old new = do
  compatible old new
  fmap concat $ forM (builders old) $ \b@(name,n) -> do
    before <- build (env old) "x" b
    saved <- invoke (env old) "save" [before]
    want <- build (env new) "x" b >>= image
    got <- invoke (env new) "restore" [saved] >>= image
    if want == got then pure [] else do
      let original = unwords (name:["x" ++ show i | i <- [1..n]])
      record <- displayCall saved
      resumed <- explain new saved
      pure [original ++ " -> " ++ record ++ " -> " ++ resumed]

-- A resume law binds a field predicate, the state being persisted and
-- an independent probe. The right side runs before the boundary. On the
-- left only save accepts an old state and only restore accepts saved data.
observations :: Law -> Adapter -> Adapter -> Either String [String]
observations law old new = first ((show p ++ "  ") ++) $ do
  compatible old new
  (predicate,state,probe) <- case vars of
    [f,x,y] -> pure (f,x,y)
    _ -> Left "expected a predicate, a saved state and a probe"
  let field = Atom "field"
      writer = Atom "writer"
      reader = Atom "reader"
      edit i = Bin "app" i field
      saved = Atom "saved state"
      public i a = enter i (api a)
      names = ["save","restore"] ++ map fst (public writer old)
      types i = [(predicate,pure (field ~> field ~> bool)),
                 (state,pure (edit writer)),(probe,pure (edit i)),
                 ("True",pure bool),("False",pure bool)]
      codec = [("save",pure (edit writer ~> saved)),("restore",pure (saved ~> edit reader))]
  when (any (flip elem names) vars) (Left "law shadows a binding")
  run $ do
    expr nat (types writer ++ public writer old) before >>= unify bool
    expr nat (types reader ++ codec ++ public reader new) after >>= unify bool
  save <- evaluate (env old) (var "save")
  fmap concat $ forM (builders old) $ \stateCase@(name,_) -> do
    x <- build (env old) "x" stateCase
    let inputs y = [(predicate,observe 2 []),(state,x),(probe,y)]
    results <- forM (builders old) $ \b -> do
      u <- build (env old) "y" b
      v <- build (env new) "y" b
      expected <- evaluate (inputs u ++ env old) before >>= asBool
      actual <- evaluate (inputs v ++ ("save",save):env new) after >>= asBool
      pure (expected == actual)
    pure [name | not (and results)]
  where
    (p,vars,after,before) = equation law

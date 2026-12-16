-- Static module boundaries for the one-declaration syntax experiment.
module Sealing (Public, provide, describe, client, enter, link, provideWithDecl, exposesStructure) where

import Control.Monad (forM, unless, when)
import Data.List (nub, sort)
import Families (Env, Source(..))
import Surface.Lexer
import Surface.Parser
import Surface.Syntax
import SyntaxStudy
import Unify

-- This is the complete input to client checking, apart from other imports.
-- No constructor list, field counts, labels or implementation expressions.
data Public = Public String Bool [(String,Ty)] deriving Eq

exposesStructure :: Public -> Bool
exposesStructure (Public _ exposed _) = exposed

describe :: Public -> String
describe (Public d exposed ops) = unlines $
  ["type " ++ d ++ " a"] ++ ["structure " ++ d | exposed] ++
  [x ++ " : " ++ display t | (x,t) <- ops]

-- A one-line export list and one single-line data declaration. Retain
-- source coordinates of the remaining imports and equations.
split :: FilePath -> String -> Either String (Decl,Bool,[String],Source)
split file input = do
  ts <- lexSource file input
  (declLine,decl) <- case [posLine p | Token p (TKw "data") <- ts] of
    [i] -> do
      d <- declaration file (lines input !! (i-1))
      pure (i,d)
    _ -> Left "expected one declaration"
  let Decl d _ _ = decl
      (header,rest) = break ((== TSym ';') . tok) ts
  (headerLine,shape,names) <- case header of
    Token _ TVOpen : Token p (TVar "export") : Token _ (TSym '(') : Token _ (TCon t) : more
      | t == d, all ((== posLine p) . posLine . tokPos) more -> do
          (exposed,ops) <- items d False [] (map tok more)
          pure (posLine p,exposed,ops)
    _ -> Left ("expected export list beginning with " ++ d)
  unless (names == nub names) (Left "duplicate export")
  let blank i s | i == declLine || i == headerLine = ""
                | otherwise = s
  m <- parseModule file (unlines (zipWith blank [1..] (lines input)))
  unless (null (modData m)) (Left "unexpected declaration")
  pure (decl,shape,sort names,Source m rest)
  where
    items _ shape names [TSym ')'] = Right (shape,names)
    items d False names (TSym ',' : TVar "structure" : TCon t : more)
      | d == t = items d True names more
    items d shape names (TSym ',' : TVar x : more) = items d shape (x:names) more
    items _ _ _ _ = Left "invalid export list"

provide :: Libraries -> FilePath -> String -> Either String (Public,Module)
provide libs file input = snd <$> provideWithDecl libs file input

-- Keep the checked declaration for proofs inside the provider boundary.
provideWithDecl :: Libraries -> FilePath -> String -> Either String (Decl,(Public,Module))
provideWithDecl libs file input = do
  (decl@(Decl d _ _),exposed,names,src@(Source original _)) <- split file input
  unless (all (\(_,name) -> elem name (map fst libs)) (modImports original)) (Left "unknown import")
  (m,locals) <- checkDefinitions (Just (d,Atom d)) libs (constructorEnv decl) src
  exports <- forM names $ \x -> do
    ty <- maybe (Left ("undefined export " ++ x)) run (lookup x locals)
    -- Inspect the entire inferred signature, including callback arguments.
    when (not exposed && contains (structureType (Atom d)) ty) $
      Left ("private structure " ++ d ++ " escapes through " ++ x)
    pure (x,ty)
  let body = m {modDefs = modDefs (lowerDecl decl) ++ modDefs m}
  pure (decl,(Public d exposed exports,body))

-- All operations from one opening share its supplied rigid identity.
-- Freshen only their field variables on lookup.
enter :: Ty -> Public -> Env
enter identity (Public d _ ops) =
  [(name,instanceOf (rename ty)) | (name,ty) <- ops]
  where
    rename t | t == structureType (Atom d) = structureType identity
    rename (Bin "app" (Atom t) a) | t == d = Bin "app" identity (rename a)
    rename (Bin op a b) = Bin op (rename a) (rename b)
    rename t = t

client :: Libraries -> String -> Public -> Ty -> Source -> Either String (Module,Env)
client libs owner api@(Public d exposed _) identity src@(Source m _) = do
  let imports = map snd (modImports m)
  unless (null (modData m)) (Left "client declarations outside this fragment")
  unless (elem owner imports) (Left ("missing import " ++ owner))
  unless (all (flip elem (owner : map fst libs)) imports) (Left "unknown import")
  let visible = if exposed then Just (d,identity) else Nothing
  checkDefinitions visible libs (enter identity api) src

-- The old compiler exports every top-level binding. Give its clients a
-- forwarding module containing only the checked names. The intermediate
-- aliases prevent a forwarding definition from resolving to itself.
link :: String -> (Public,Module) -> [(String,Module)]
link owner (Public d exposed ops,body) =
  [(impl,body {modDefs = modDefs body ++ aliases}),
   (owner,Module [(noPos,impl)] [] forwards)]
  where
    impl = "@body." ++ owner
    names = map fst ops ++ [shapeName d | exposed]
    alias x = "@export." ++ x
    project file lhs rhs = zipWith (\i x ->
      (binding (lhs x) [] (var (rhs x))) {defPos = Pos file i 1}) [1..] names
    aliases = project impl alias id
    forwards = project ("@public." ++ owner) id alias

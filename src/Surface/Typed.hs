-- | Module checking and erasure for .surface sources. Each provider is
-- checked once. Its clients receive only the published interface.
module Surface.Typed (checkModules, typedPrelude, Interface) where

import Control.Monad (foldM, forM, forM_, unless, when)
import Control.Monad.State.Strict (get, put)
import Control.Monad.Trans.Class (lift)
import Data.List (nub, isPrefixOf)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Surface.Parser (TypedModule(..), parseModule, parseTyped)
import Surface.Prelude (kernelSource, preludeSource)
import Surface.Syntax
import Surface.Typed.Check
import Surface.Typed.Conditions (published,matching)
import qualified Surface.Typed.Data as D
import Surface.Typed.Environment
import Surface.Typed.Types
import Surface.Typed.Verify

type Interface = [String]

-- Cache the verified module together with the supply of fresh variables
-- used in its exported schemes. A client starts with its own copy.
library :: Either String (Env,Module,Store)
library = run $ do
  initial <- standard
  primitives <- lift kernel
  src <- lift (parseTyped "<lib/Prelude.surface>" preludeSource)
  (api,m,_,cs) <- checkModule "Prelude" False initial src
  checked <- lift (verifyInterfaces primitives cs (M.singleton "Prelude" m))
  let runtime = modDefs (executable "Prelude" (checked M.! "Prelude"))
  state <- get
  pure (union api initial,primitives {modDefs = modDefs primitives ++ runtime},state)

typedPrelude :: String -> Either String Module
typedPrelude "Prelude" = kernel
typedPrelude _ = (\(_,m,_) -> m) <$> library

kernel :: Either String Module
kernel = do
  m <- parseModule "<prelude>" (kernelSource ++ extraPrelude)
  let alias i (name,old) = Def name (Pos "<static>" i 1)
        [Clause noPos [] (EVar noPos old)] Nothing Nothing
      aliases = zipWith alias [1..] [("@char","Char"),("@identity","id"),("@interpretStructure","interpretStructure"),
                 ("@descendLayer","descendLayer"),("@positive","isPositive"),("@nonempty","hasHead")]
  pure m {modDefs = aliases ++ modDefs m}

distinct :: String -> [String] -> Infer ()
distinct kind = go S.empty
  where
    go _ [] = pure ()
    go seen (x:xs)
      | S.member x seen = reject ("duplicate " ++ kind ++ " " ++ x)
      | otherwise = go (S.insert x seen) xs

checkModules :: M.Map String TypedModule -> String -> Either String (M.Map String Module,Interface)
checkModules source mainName = run $ do
  when (mainName /= "Prelude" && M.member "Prelude" source)
    (reject "Prelude is already imported implicitly")
  base <- if mainName == "Prelude" then standard else do
    (env,_,state) <- lift library
    put state
    pure env
  let visit stack done name
        | M.member name done = pure done
        | S.member name stack = reject ("cyclic import through " ++ name)
        | otherwise = case M.lookup name source of
            Nothing -> reject ("missing module " ++ name)
            Just m -> do
              let imports = map snd (modImports (typedBody m))
              distinct "import" imports
              loaded <- foldM (visit (S.insert name stack)) done imports
              let imported = [e | n <- imports,Just (e,_,_,_) <- [M.lookup n loaded]]
              distinct "imported domain" (concatMap (M.keys . domains) imported)
              distinct "imported binding" (concatMap (M.keys . terms) imported)
              let env = foldr union base imported
              result <- checkModule name (name == mainName) env m
              pure (M.insert name result loaded)
  done <- visit S.empty M.empty mainName
  let (_,_,api,_) = done M.! mainName
      candidates = concat [cs | (_,_,_,cs) <- M.elems done]
  prelude <- lift (typedPrelude mainName)
  verified <- lift (verifyInterfaces prelude candidates (M.map (\(_,m,_,_) -> m) done))
  annotations <- forM (M.toList done) $ \(owner,(interface,_,_,_)) -> do
        let public = S.fromList (map symbol (M.elems (terms interface)))
        notes <- lift (mapM (published owner public)
                  [d | d <- modDefs (verified M.! owner),S.member (defName d) public])
        pure [note | note <- notes,owner == mainName,not (null note)]
  pure (M.mapWithKey executable verified,api ++ concat annotations)

executable :: String -> Module -> Module
executable owner m = m {modDefs = filter (not . isLaw . defName) (modDefs m)}
  where isLaw = isPrefixOf ("@" ++ owner ++ ".@law.")

checkModule :: String -> Bool -> Env -> TypedModule -> Infer (Env,Module,Interface,[Candidate])
checkModule owner main outer parsed = do
  let m = typedBody parsed
      ds = modDefs m
      params = parameters parsed
      keys = [(n,(owner ++ "." ++ n,length args)) | (n,args) <- params]
      names = map defName ds
      localTypes = M.fromList keys
      typeEnv = M.union localTypes (domains outer)
  distinct "domain" (map fst params)
  forM_ (map fst params) $ \n ->
    when (M.member n (domains outer)) (reject ("domain " ++ n ++ " is already in scope"))
  forM_ (wireAliases parsed) $ \(p,n,e) -> at p ("in wire " ++ n) $ do
    ty <- D.parseType typeEnv [] e
    value ty
  descriptions' <- sequence [D.describe typeEnv owner vs d | ((_,vs),d) <- zip params (modData m)]
  entries <- concat <$> mapM declaration descriptions'
  distinct "binding" (names ++ map fst entries)
  let constructors = map fst entries
      internal = M.fromList [(D.identity d,d) | d <- descriptions']
  forM_ (names ++ constructors) $ \n ->
    when (n `elem` ["assert","structure","derive","descend","roll","layer","Nat","True","False","L","R",
                     "Nil","Cons","Unit","RawPair","RawZero"])
      (reject ("reserved binding " ++ n))
  let initial = (extend outer entries) {domains = typeEnv,
                         descriptions = M.union internal (descriptions outer)}
  (checked,defs) <- definitions (Just (owner,main)) initial ds
  let own = M.restrictKeys (terms checked) (S.fromList (names ++ constructors))
      -- Handler names in a derive declaration are library implementation
      -- details by default. An explicit export list can publish them.
      handlers (EApp f (EVar _ n)) | Just ns <- handlers f = Just (n:ns)
      handlers (EVar _ "derive") = Just []
      handlers _ = Nothing
      hidden = [n | d <- ds,Clause _ [] e <- defClauses d,Just ns <- [handlers e],n <- ns]
      defaults = [(noPos,n) | n <- nub (map fst params ++ constructors ++ names),notElem n hidden,not ("@law." `isPrefixOf` n)]
      requested = maybe defaults id (exports parsed)
      explicit = isJust (exports parsed)
      wanted = S.fromList (map snd requested)
      publicTypes = M.restrictKeys localTypes wanted
      public = M.filterWithKey (\n e -> (S.member n wanted &&
                    not (explicit && M.member n localTypes)) ||
                    (isJust (constructor e) && S.member ("constructor " ++ n) wanted)) own
      private = [key | (n,(key,_)) <- keys,M.notMember n publicTypes]
      visible = [d | (n,d) <- zip (map fst params) descriptions',
                         S.member ("structure " ++ n) wanted]
  distinct "export" (map snd requested)
  forM_ requested $ \(p,n) ->
    unless (M.member n own || M.member n localTypes ||
            any (\(k,e) -> isJust (constructor e) && "constructor " ++ k == n) entries)
      (reject (show p ++ ": unknown export " ++ n))
  let safe (T "@shape" [T k _]) = k `elem` map D.identity visible
      safe (T n args) = n `notElem` private && all safe args
      safe _ = True
  forM_ (M.toList public) $ \(n,entry) -> do
    let Forall _ _ t = scheme entry
    unless (safe t) (reject ("private domain or structure escapes through " ++ n))
  forM_ visible $ \d ->
    unless (all safe (D.nameOf d : D.fields d))
      (reject ("private domain escapes through structure " ++ D.identity d))
  let layerInfo = M.fromList [(D.identity d,d) | d <- visible]
      interface = Env False public publicTypes layerInfo
      api = ["type " ++ unwords (n:vs) | (n,vs) <- params,M.member n publicTypes] ++
            [if take 10 n == "structure " then n else n ++ " : " ++ display ty |
              (n,e) <- M.toList public,let Forall _ _ ty = scheme e]
      erased = Module (modImports m) [] (concatMap D.generated descriptions' ++ defs)
      candidates = [(owner,d,ty,isJust (defSig source) || isJust (defHeader source)) |
                    source <- ds, Just e <- [M.lookup (defName source) own],
                    let Forall _ _ ty = scheme e, d <- defs, defName d == symbol e]
      hiddenNames = S.fromList constructors S.\\ M.keysSet public
      partial = [source | source <- ds,Just e <- [M.lookup (defName source) public],
                 d <- defs,defName d == symbol e,not (isJust (defHeader d >>= hdRequires)),
                 length (defClauses source) == length (defClauses d),
                 not (covers checked (map clPats (defClauses source)))]
  matches <- lift (mapM (matching hiddenNames) partial)
  pure (interface,erased,api ++ matches,candidates)

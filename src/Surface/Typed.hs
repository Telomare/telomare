-- | Module checking and erasure for .surface sources. Each provider is
-- checked once. Its clients receive only the published interface.
module Surface.Typed (checkModules, typedPrelude, Interface) where

import Control.Monad (foldM, forM, forM_, unless, when)
import Control.Monad.Except (catchError)
import Control.Monad.State.Strict (get, put)
import Control.Monad.Trans.Class (lift)
import Data.List (nub, isPrefixOf)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Surface.Parser (TypedModule(..), InterfaceDecl(..), Implementation(..), Equation(..), parseModule, parseTyped)
import Surface.Prelude (kernelSource, preludeSource)
import Surface.Resolve (fvDef)
import Surface.Syntax
import Surface.Typed.Check
import qualified Surface.Typed.Calculus as Calculus
import Surface.Typed.Conditions (published,matching)
import qualified Surface.Typed.Data as D
import Surface.Typed.Environment
import qualified Surface.Typed.Equation as EQ
import qualified Surface.Typed.Interface as I
import qualified Surface.Typed.Mapping as Mapping
import qualified Surface.Typed.Product as Product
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
  (api,m,_,cs) <- checkModule "Prelude" False initial [primitives] src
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
  prelude <- lift (typedPrelude mainName)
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
              -- Two descendants can re-export the same ancestor.
              distinct "imported domain" (map fst (nub (concatMap (M.toList . domains) imported)))
              distinct "imported binding" (map fst (nub [(k,symbol v) | e <- imported,(k,v) <- M.toList (terms e)]))
              let env = foldr union base imported
              result <- checkModule name (name == mainName) env (prelude : [body | (_,body,_,_) <- M.elems loaded]) m
              pure (M.insert name result loaded)
  done <- visit S.empty M.empty mainName
  let (_,_,api,_) = done M.! mainName
      candidates = concat [cs | (_,_,_,cs) <- M.elems done]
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

checkModule :: String -> Bool -> Env -> [Module] -> TypedModule -> Infer (Env,Module,Interface,[Candidate])
checkModule owner main outer dependencies' parsed = do
  let ifaceNames = [n | InterfaceDecl _ n _ _ _ _ <- interfaces parsed]
      imported = M.fromList [(n,a) | (n,(k,_)) <- M.toList (domains outer),
                                    Just a <- [M.lookup k (algebras outer)]]
  distinct "domain" ifaceNames
  let m = typedBody parsed
      params = parameters parsed
      dataKeys = D.dataDomains (domains outer) owner (zip (map snd params) (modData m))
  distinct "domain" (map fst params)
  algs <- EQ.declareAll owner (M.union dataKeys (domains outer)) imported (interfaces parsed)
  let keys = M.toList dataKeys ++ [(n,(k,[if isFamily k then D.Unary else D.Ordinary])) |
                                  (n,alg) <- zip ifaceNames algs,let k = EQ.identity alg]
      localTypes = M.fromList keys
      typeEnv = M.union localTypes (domains outer)
      theories = M.union (M.fromList [(EQ.identity alg,alg) | alg <- algs]) (algebras outer)
  distinct "domain" (map fst keys)
  forM_ (map fst keys) $ \n ->
    when (M.member n (domains outer)) (reject ("domain " ++ n ++ " is already in scope"))
  distinct "law" ([n | Equation _ n _ _ _ <- equations parsed] ++
                  [drop 5 (defName d) | d <- modDefs m, "@law." `isPrefixOf` defName d])
  descriptions' <- sequence [D.describe typeEnv owner vs d | ((_,vs),d) <- zip params (modData m)]
  let internal = M.fromList [(D.identity d,d) | d <- descriptions']
      base = outer {domains = typeEnv, algebras = theories,
                    descriptions = M.union internal (descriptions outer)}
  methods <- concat <$> mapM I.projections algs
  impls <- mapM (I.implementation owner base) (implementations parsed)
  extra <- I.proofBindings
  let ds = modDefs m ++ concat [bodies | (_,_,bodies,_) <- impls] ++ I.equationsOf (equations parsed)
      promises = M.fromList (concat [sigs | (_,_,_,sigs) <- impls])
      names = map defName ds
      methodNames = map (fst . fst) methods
      staticNames = methodNames ++ [n | Implementation _ n _ _ _ _ <- implementations parsed]
      isEquation d = ("@" ++ owner ++ ".@equation.") `isPrefixOf` defName d
  when ("step" `elem` staticNames) (reject "reserved binding step")
  forM_ (wireAliases parsed) $ \(p,n,e) -> at p ("in wire " ++ n) $ do
    ty <- D.parseType typeEnv [] e
    value ty
  entries <- concat <$> mapM declaration descriptions'
  distinct "binding" (names ++ methodNames ++ map fst entries)
  let constructors = map fst entries
  forM_ (names ++ methodNames ++ constructors) $ \n ->
    when (n `elem` ["assert","structure","derive","descend","roll","layer","Nat","True","False","L","R",
                     "Nil","Cons","Unit","RawPair","RawZero"])
      (reject ("reserved binding " ++ n))
  let bindings = entries ++ map fst methods ++ [e | (e,_,_,_) <- impls] ++ extra
      initial = extend base bindings
  (checked,allDefs) <- definitions (Just (owner,main)) promises initial ds
  let own = M.restrictKeys (terms checked) (S.fromList (names ++ methodNames ++ constructors))
      defs = filter (not . isEquation) allDefs
      bodies = M.fromList [(defName d,d) | d <- allDefs]
  let -- Handler names in a derive declaration are library implementation
      -- details by default. An explicit export list can publish them.
      handlers (EApp f (EVar _ n)) | Just ns <- handlers f = Just (n:ns)
      handlers (EVar _ "derive") = Just []
      handlers _ = Nothing
      hidden = [n | d <- ds,Clause _ [] e <- defClauses d,Just ns <- [handlers e],n <- ns]
      defaults = [(noPos,n) | n <- nub (map fst keys ++ constructors ++ methodNames ++ names),
                              notElem n hidden,not ("@" `isPrefixOf` n)]
      requested = maybe defaults id (exports parsed)
      explicit = isJust (exports parsed)
      -- Export the parent interfaces too, preserving original symbols
      -- through imports so two paths to a common ancestor agree.
      -- An explicit export may name an imported interface. Keep the
      -- original methods and laws together, just as for a parent.
      publishedInterfaces = [a | (_,n) <- requested, explicit || n `elem` ifaceNames,
                                  Just (k,_) <- [M.lookup n typeEnv],
                                  Just a <- [M.lookup k theories]]
      exported = concatMap EQ.lineage publishedInterfaces
      exportedAlgs = M.fromList [(EQ.identity a,a) | a <- exported]
      exposed = M.filter (\(k,_) -> M.member k exportedAlgs) typeEnv
      inherited = M.fromList [(m,EQ.selector a m) | a <- exported,(_,m,_) <- EQ.ownMethods a]
      wanted = S.fromList (map snd requested ++ M.keys exposed ++ M.keys inherited)
      publicTypes = M.union exposed (M.restrictKeys localTypes wanted)
      public = M.filterWithKey (\n e -> (S.member n wanted &&
                    not (explicit && M.member n localTypes)) ||
                    (isJust (constructor e) && S.member ("constructor " ++ n) wanted))
                    (M.union own (M.restrictKeys (terms outer) (M.keysSet inherited)))
      private = [key | (n,(key,_)) <- keys,M.notMember n publicTypes]
      visible = [d | (n,d) <- zip (map fst params) descriptions',
                         S.member ("structure " ++ n) wanted]
  distinct "export" (map snd requested)
  forM_ (M.toList inherited) $ \(n,original) ->
    unless ((symbol <$> M.lookup n public) == Just original)
      (reject ("conflicting inherited method " ++ n))
  forM_ requested $ \(p,n) ->
    unless (M.member n own || M.member n localTypes || M.member n imported ||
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
      interface = Env False public publicTypes layerInfo exportedAlgs
      api = ["type " ++ unwords (n:vs) | (n,vs) <- params,M.member n publicTypes] ++
            concat [EQ.heading alg :
                     map ("  " ++) (map EQ.renderRule (EQ.rules alg) ++ map EQ.renderMapLaw (EQ.mapLaws alg))
                   | alg <- publishedInterfaces] ++
            [if take 10 n == "structure " then n else n ++ " : " ++ display ty |
              (n,e) <- M.toList public,let Forall _ _ ty = scheme e]
      providers = nub (map EQ.provider (M.elems imported))
      dependencies = modImports m ++ [(noPos,n) | n <- providers,n /= "Prelude",n `notElem` map snd (modImports m)]
      erased = Module dependencies [] (concatMap D.generated descriptions' ++
                  map snd methods ++ [f | (_,f,_,_) <- impls] ++ defs)
      proofInputs (T "->" [a,b]) = D.productInput (descriptions base) a ~> proofInputs b
      proofInputs t = t
      candidates = [(owner,d,proofInputs ty,M.member (defName source) promises || isJust (defSig source) || isJust (defHeader source),theories) |
                    source <- ds, Just e <- [M.lookup (defName source) own],
                    let Forall _ _ ty = scheme e, d <- defs, defName d == symbol e]
      hiddenNames = S.fromList constructors S.\\ M.keysSet public
      partial = [source | source <- ds,Just e <- [M.lookup (defName source) public],
                 d <- defs,defName d == symbol e,not (isJust (defHeader d >>= hdRequires)),
                 length (defClauses source) == length (defClauses d),
                 not (covers checked (map clPats (defClauses source)))]
  let linked = M.fromList [(defName d,d) | m' <- erased:dependencies', d <- modDefs m']
      -- Client reasoning can unfold local definitions, mapping selectors
      -- and the two prelude combinators. Imported helpers stay abstract.
      allowed = S.fromList (["@Prelude.id","@Prelude.compose"] ++
                [EQ.selector a n | a <- M.elems theories,(_,n,_) <- EQ.ownMethods a])
      abstract = M.union bodies (M.restrictKeys linked allowed)
      -- An imported wrapper can have the same erased code as the
      -- identity. Only a published structure licenses opening its payload.
      structural = S.fromList (["@identity","id","@interpretStructure","interpretStructure",
                                "@Prelude.const","@Prelude.zipPairWith"] ++
                              [defName d | desc <- M.elems shapes,d <- D.generated desc])
      local = M.unions [abstract,M.fromList [(defName d,d) | d <- modDefs erased],
                        M.restrictKeys linked structural]
      -- Mapping providers also use the prelude's structural library.
      -- Imported builders are available by their public evidence only.
      mappingDefs = M.union local (M.fromList [(defName d,d) | pre <- take 1 dependencies',
                                                               d <- modDefs pre])
      shapes = descriptions initial
  forM_ [kind | alg <- algs, EQ.MapLaw _ _ kind <- EQ.ownMapLaws alg] $ \kind -> do
    let helper = case kind of EQ.Identity -> "id"; EQ.Composition -> "compose"
    unless ((symbol <$> M.lookup helper (terms checked)) == Just ("@Prelude." ++ helper))
      (reject ("mapping law requires the prelude definition of " ++ helper))
  -- Definitions are in dependency order. A map can use the laws of
  -- earlier bundles when mapping a field with an opaque representation.
  let entryType e = let Forall _ _ ty = scheme e in ty
      signatures = M.fromList [(symbol e,entryType e) | e <- M.elems (terms checked),
                                  Just d <- [M.lookup (symbol e) linked],Nothing <- [defHeader d]]
      available = Mapping.evidence theories [(symbol e,t) | e <- M.elems (terms outer),
                                             Just t <- [M.lookup (symbol e) signatures]]
      implementationsByName = M.fromList
        [(symbol e,(p,n,entryType e)) | Implementation p n _ _ _ _ <- implementations parsed,
                                         let e = own M.! n]
      prove known (key,(p,n,ty)) = at p ("in implementation " ++ n) $ case EQ.result ty of
        T k [carrier] | Just alg <- M.lookup k theories -> do
          let inputs = EQ.arguments (bodies M.! key) ty
          if isFamily k
            then lift (Mapping.checkProvider theories mappingDefs known shapes owner n inputs alg carrier)
            else unless (null inputs) $
              lift (Product.checkProvider theories local shapes owner n inputs alg carrier)
          pure (Mapping.evidence theories [(key,ty)] ++ known)
        _ -> reject "invalid implementation type"
  proven <- foldM prove available [(key,impl) | d <- defs, let key = defName d,
                                    Just impl <- [M.lookup key implementationsByName]]
  forM_ (equations parsed) $ \(Equation _ n _ _ _) -> do
    let entry = own M.! ("@equation." ++ n)
        Forall _ _ ty = scheme entry
        equation = bodies M.! symbol entry
        family (_,T k [_]) = isFamily k
        family _ = False
        mapping = any family (EQ.arguments equation ty) || any ((`S.member` fvDef equation) . fst) proven
        specialized
          | Product.byResult theories signatures equation ty = pure ()
          | mapping = Mapping.checkClient theories abstract proven equation ty
          | Product.applicable theories shapes equation ty = Product.checkClient theories local shapes equation ty
          | otherwise = EQ.checkEquation theories bodies equation ty
    case Calculus.proves theories abstract signatures equation ty of
      Just True -> pure ()
      Nothing -> specialized
      Just False -> catchError specialized $ \_ -> at (defPos equation) ("in law " ++ n) $
        reject (if mapping then "cannot prove mapping equation from the interface laws"
                           else "cannot prove equation from the interface laws")
  matches <- lift (mapM (matching hiddenNames) partial)
  pure (interface,erased,api ++ matches,candidates)

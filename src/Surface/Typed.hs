-- | Module checking and erasure for .surface sources. Each provider is
-- checked once. Its clients receive only the published interface.
module Surface.Typed (checkModules, checkWithRewrites, checkTests, typedPrelude, Interface
                     , checkWithRewritesUsing, checkTestsUsing, checkForCompilation) where

import Control.Monad (foldM, forM, forM_, unless, when)
import Control.Monad.Except (MonadError, catchError, liftEither, throwError)
import Control.Monad.State.Strict (StateT, get, put, modify)
import Control.Monad.Trans.Class (lift)
import Data.Char (isUpper)
import Data.List (nub, isPrefixOf)
import Data.Maybe (isJust)
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Surface.Parser (TypedModule(..), InterfaceDecl(..), Implementation(..), Equation(..), parseModule, parseTyped)
import Surface.Prelude (kernelSource, preludeSource)
import qualified Surface.ProofCache as Proof
import Surface.Resolve (fvDef)
import Surface.Syntax
import Surface.Typed.Check
import qualified Surface.Typed.Calculus as Calculus
import Surface.Typed.Conditions (published,matching)
import qualified Surface.Typed.Data as D
import Surface.Typed.Environment
import qualified Surface.Typed.Equation as EQ
import qualified Surface.Typed.Interface as I
import qualified Surface.Typed.Layer as Layer
import qualified Surface.Typed.LayerLaws as LayerLaws
import qualified Surface.Typed.Mapping as Mapping
import qualified Surface.Typed.Optimize as Opt
import qualified Surface.Typed.Product as Product
import Surface.Typed.Types
import Surface.Typed.Verify

type Interface = [String]

data CheckedModule = CheckedModule
  { exportsEnv :: Env
  , erasedModule :: Module
  , publicAPI :: Interface
  , obligations :: [Candidate]
  , symbols :: M.Map String String
  , rewrites :: [Opt.Rule]
  }

-- Cache the verified module together with the supply of fresh variables
-- used in its exported schemes. A client starts with its own copy.
library :: Either String (Env,Module,Store,[Opt.Rule])
library = run $ do
  initial <- standard
  primitives <- lift kernel
  src <- lift (parseTyped "<lib/Prelude.surface>" preludeSource)
  result <- checkModule Proof.verify "Prelude" False initial [primitives] src
  checked <- lift (verifyInterfaces Proof.verify primitives (obligations result) (M.singleton "Prelude" (erasedModule result)))
  let runtime = modDefs (executable "Prelude" (checked M.! "Prelude"))
  state <- get
  pure (union (exportsEnv result) initial,primitives {modDefs = modDefs primitives ++ runtime},state,rewrites result)

typedPrelude :: String -> Either String Module
typedPrelude "Prelude" = kernel
typedPrelude _ = (\(_,m,_,_) -> m) <$> library

kernel :: Either String Module
kernel = do
  m <- parseModule "<prelude>" (kernelSource ++ extraPrelude)
  let alias i (name,old) = Def name (Pos "<static>" i 1)
        [Clause noPos [] (EVar noPos old)] Nothing Nothing
      aliases = zipWith alias [1..] [("@char","Char"),("@identity","id"),("@interpretStructure","interpretStructure"),
                 ("@descendLayer","descendLayer"),("@positive","isPositive"),("@nonempty","hasHead"),
                 ("@packFix","id"),("@firstOrLeaf","fst"),("@tailOrEmpty","snd")]
  pure m {modDefs = aliases ++ modDefs m}

distinct :: MonadError String m => String -> [String] -> m ()
distinct kind = go S.empty
  where
    go _ [] = pure ()
    go seen (x:xs)
      | S.member x seen = throwError ("duplicate " ++ kind ++ " " ++ x)
      | otherwise = go (S.insert x seen) xs

checkModules :: M.Map String TypedModule -> String -> Either String (M.Map String Module,Interface)
checkModules source mainName = fst <$> checkWithRewrites source mainName

-- Ordinary compilation never forces the proposed source transformation.
checkWithRewrites :: M.Map String TypedModule -> String ->
  Either String ((M.Map String Module,Interface),[(TypedModule,[String])])
checkWithRewrites source mainName = snd <$> checkWithRewritesUsing Proof.verify source mainName

checkWithRewritesUsing :: MonadError String m => Proof.Checker m -> M.Map String TypedModule -> String ->
  m (Module,((M.Map String Module,Interface),[(TypedModule,[String])]))
checkWithRewritesUsing checker source mainName = do
  (prelude,checked,plans,_) <- checkForCompilation checker source mainName
  pure (prelude,(checked,plans))

-- Retain the typed lookup for the original source, including private
-- definitions. Only a stream build requests a predicate after erasure.
checkForCompilation :: MonadError String m => Proof.Checker m -> M.Map String TypedModule -> String ->
  m (Module,(M.Map String Module,Interface),[(TypedModule,[String])],String -> Either String String)
checkForCompilation checker source owner = do
  (prelude,checked,plans,entry) <- checkAll checker source owner
  let types = [(defName d,t) | (_,d,t,_,_) <- obligations entry]
      predicate name = case M.lookup name (symbols entry) of
        Nothing -> Left ("unknown state invariant " ++ name)
        Just key | lookup key types == Just (hostTree ~> bool) -> pure key
                 | otherwise -> Left ("state invariant " ++ name ++ " must have type Fix List -> Bool")
  pure (prelude,checked,plans,predicate)

-- Discover tests in the requested module, including private definitions.
-- Use checked types before erasure so that a truthy numeral cannot pass.
checkTests :: M.Map String TypedModule -> String -> Either String (M.Map String Module,[(String,String)])
checkTests source mainName = snd <$> checkTestsUsing Proof.verify source mainName

checkTestsUsing :: MonadError String m => Proof.Checker m -> M.Map String TypedModule -> String ->
  m (Module,(M.Map String Module,[(String,String)]))
checkTestsUsing checker source mainName = do
  (prelude,(modules,_),_,entry) <- checkAll checker source mainName
  let names = [defName d | d <- modDefs (typedBody (source M.! mainName)),
                           't':'e':'s':'t':c:_ <- [defName d], isUpper c || c == '_']
      types = M.fromList [(defName d,t) | (_,d,t,_,_) <- obligations entry]
  tests <- forM names $ \name -> case M.lookup name (symbols entry) of
    Just key | M.lookup key types == Just bool -> pure (name,key)
    _ -> throwError (name ++ " must have type Bool")
  when (null tests) (throwError "no tests found (expected testName or test_name of type Bool)")
  pure (prelude,(modules,tests))

inferModules :: MonadError String m => Proof.Checker m -> M.Map String TypedModule -> String ->
  m (Module,[Opt.Rule],M.Map String CheckedModule)
inferModules checker source mainName = run $ do
  when (mainName /= "Prelude" && M.member "Prelude" source)
    (throwError "Prelude is already imported implicitly")
  (base,prelude,preRules) <- if mainName == "Prelude"
    then (,,[]) <$> infer standard <*> liftEither kernel
    else do
      -- The bundled prelude is a single closed, verified provider.
      -- Its version covers the primitive environment and proof rules too.
      (env,runtime,state,rules) <- lift $ Proof.memo checker "prelude" "prelude/32/"
        (kernelSource,extraPrelude,preludeSource) (liftEither library)
      put state
      pure (env,runtime,rules)
  let visit stack done name
        | M.member name done = pure done
        | S.member name stack = throwError ("cyclic import through " ++ name)
        | otherwise = case M.lookup name source of
            Nothing -> throwError ("missing module " ++ name)
            Just m -> do
              let imports = map snd (modImports (typedBody m))
              distinct "import" imports
              loaded <- foldM (visit (S.insert name stack)) done imports
              let imported = [exportsEnv m' | n <- imports,Just m' <- [M.lookup n loaded]]
              -- Two descendants can re-export the same ancestor.
              distinct "imported domain" (map fst (nub (concatMap (M.toList . domains) imported)))
              distinct "imported binding" (map fst (nub [(k,symbol v) | e <- imported,(k,v) <- M.toList (terms e)]))
              let primitives = if bundled m && name == "Recursion" then Layer.publish base else id
                  env = primitives (foldr union base imported)
              result <- checkModule checker name (name == mainName) env (prelude : map erasedModule (M.elems loaded)) m
              let api = primitives (exportsEnv result)
              pure (M.insert name (result {exportsEnv = api}) loaded)
  done <- visit S.empty M.empty mainName
  pure (prelude,preRules,done)

checkAll :: MonadError String m => Proof.Checker m -> M.Map String TypedModule -> String ->
  m (Module,(M.Map String Module,Interface),[(TypedModule,[String])],CheckedModule)
checkAll checker source mainName = do
  (prelude,preRules,done) <- inferModules checker source mainName
  let entry = done M.! mainName
      rules = preRules ++ concatMap rewrites (M.elems done)
      candidates = concatMap obligations (M.elems done)
  verified <- verifyInterfaces checker prelude candidates (M.map erasedModule done)
  annotations <- forM (M.toList done) $ \(owner,m) -> do
        let public = S.fromList (map symbol (M.elems (terms (exportsEnv m))))
        notes <- liftEither (mapM (published owner public)
                  [d | d <- modDefs (verified M.! owner),S.member (defName d) public])
        pure [note | note <- notes,owner == mainName,not (null note)]
  pure (prelude,(M.mapWithKey executable verified,publicAPI entry ++ concat annotations),
        Opt.rewrite (symbols entry) rules (source M.! mainName),entry)

executable :: String -> Module -> Module
executable owner m = m {modDefs = filter (not . isLaw . defName) (modDefs m)}
  where isLaw = isPrefixOf ("@" ++ owner ++ ".@law.")

checkModule :: MonadError String m => Proof.Checker m -> String -> Bool -> Env -> [Module]
            -> TypedModule -> StateT Store m CheckedModule
checkModule checker owner main outer dependencies' parsed = do
  let ifaceNames = [n | InterfaceDecl _ n _ _ _ _ <- interfaces parsed]
      imported = M.fromList [(n,a) | (n,(k,_)) <- M.toList (domains outer),
                                    Just a <- [M.lookup k (algebras outer)]]
  distinct "domain" ifaceNames
  let m = typedBody parsed
      original = parameters parsed
      requests = layerRequests parsed
      dataKeys = D.dataDomainsWithLayers (map snd requests) (domains outer) owner
                   (zip (map snd original) (modData m))
  distinct "domain" (map fst original)
  distinct "derive Layer" (map snd requests)
  unless (null requests || D.hasLayer (domains outer))
    (throwError "derive Layer requires import Recursion from the bundled library")
  let dataScope = M.union dataKeys (domains outer)
      associations = S.fromList [k | (n,(k,_)) <- M.toList dataScope,
        Just (l,_) <- [M.lookup (n ++ ".Layer") dataScope], l == layerKey k]
  modify (\s -> s {visibleLayers = associations, layerInterfaces = S.empty})
  algs <- infer (EQ.declareAll owner dataScope imported (interfaces parsed))
  let keys = M.toList dataKeys ++ [(n,(k,[if isFamily k then D.Unary else D.Ordinary])) |
                                  (n,alg) <- zip ifaceNames algs,let k = EQ.identity alg]
      localTypes = M.fromList keys
      typeEnv = M.union localTypes (domains outer)
      theories = M.union (M.fromList [(EQ.identity alg,alg) | alg <- algs]) (algebras outer)
      readersAndWriters = M.keysSet (M.filter EQ.layerInterface theories)
  modify (\s -> s {layerInterfaces = readersAndWriters})
  distinct "domain" (map fst keys)
  forM_ (map fst keys) $ \n ->
    when (M.member n (domains outer)) (throwError ("domain " ++ n ++ " is already in scope"))
  distinct "law" ([n | Equation _ n _ _ _ <- equations parsed] ++
                  [drop 5 (defName d) | d <- modDefs m, "@law." `isPrefixOf` defName d])
  declared <- infer $ sequence [D.describe typeEnv owner vs d | ((_,vs),d) <- zip original (modData m)]
  derived <- infer (Layer.derive original declared requests)
  let params = original ++ map Layer.parameters derived
      descriptions' = declared ++ map Layer.description derived
      providers' = implementations parsed ++ concatMap Layer.implementations derived
      internal = M.fromList [(D.identity d,d) | d <- descriptions']
      base = outer {domains = typeEnv, algebras = theories,
                    descriptions = M.union internal (descriptions outer)}
  methods <- infer (concat <$> mapM I.projections algs)
  impls <- infer (mapM (I.implementation owner base) providers')
  extra <- infer I.proofBindings
  let ds = modDefs m ++ concatMap Layer.conversions derived ++
           concat [bodies | (_,_,bodies,_) <- impls] ++ I.equationsOf (equations parsed)
      promises = M.fromList (concat [sigs | (_,_,_,sigs) <- impls])
      names = map defName ds
      methodNames = map (fst . fst) methods
      staticNames = methodNames ++ [n | Implementation _ n _ _ _ _ <- providers']
      isEquation d = ("@" ++ owner ++ ".@equation.") `isPrefixOf` defName d
  when ("step" `elem` staticNames) (throwError "reserved binding step")
  infer $ forM_ (wireAliases parsed) $ \(p,n,e) -> at p ("in wire " ++ n) $ do
    ty <- D.parseType typeEnv [] e
    value ty
  entries <- infer (concat <$> mapM declaration descriptions')
  distinct "binding" (names ++ methodNames ++ map fst entries)
  let constructors = map fst entries
  forM_ (names ++ methodNames ++ constructors) $ \n ->
    when (n `elem` ["assert","structure","derive","descend","roll","layer","Nat","True","False","L","R",
                     "Nil","Cons","Unit","PackFix"])
      (throwError ("reserved binding " ++ n))
  let bindings = entries ++ map fst methods ++ [e | (e,_,_,_) <- impls] ++ extra
      initial = extend base bindings
  (checked,allDefs) <- definitionsUsing checker (Just (owner,main)) promises initial ds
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
  forM_ requests $ \(_,n) ->
    when (M.member (n ++ ".Layer") publicTypes && M.notMember n publicTypes)
      (throwError ("export " ++ n ++ " with " ++ n ++ ".Layer"))
  forM_ (M.toList inherited) $ \(n,original) ->
    unless ((symbol <$> M.lookup n public) == Just original)
      (throwError ("conflicting inherited method " ++ n))
  forM_ requested $ \(p,n) ->
    unless (M.member n own || M.member n localTypes || M.member n imported ||
            any (\(k,e) -> isJust (constructor e) && "constructor " ++ k == n) entries)
      (throwError (show p ++ ": unknown export " ++ n))
  let safe (T "@shape" [T k _]) = k `elem` map D.identity visible
      safe (T k [carrier@(T n _)]) | S.member k readersAndWriters =
        k `notElem` private && layerKey n `notElem` private && safe carrier
      safe (T n args) = n `notElem` private && all safe args
      safe _ = True
  forM_ (M.toList public) $ \(n,entry) -> do
    let Forall _ _ t = scheme entry
    unless (safe t) (throwError ("private domain or structure escapes through " ++ n))
  forM_ visible $ \d ->
    unless (all safe (D.nameOf d : D.fields d))
      (throwError ("private domain escapes through structure " ++ D.identity d))
  let layerInfo = M.fromList [(D.identity d,d) | d <- visible]
      interface = Env False public publicTypes layerInfo exportedAlgs
      api = ["type " ++ unwords (n:vs) | (n,vs) <- params,M.member n publicTypes] ++
            concat [EQ.heading alg :
                     map ("  " ++) (map EQ.renderRule (EQ.rules alg) ++ map EQ.renderMapLaw (EQ.mapLaws alg) ++
                                   map EQ.renderLayerLaw (EQ.layerLaws alg))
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
      -- Client reasoning can unfold local definitions, mapping selectors,
      -- the list projection aliases and two prelude combinators.
      -- Imported helpers stay abstract.
      allowed = S.fromList (["@Prelude.id","@Prelude.compose","@firstOrLeaf","@tailOrEmpty"] ++
                [EQ.selector a n | a <- M.elems theories,(_,n,_) <- EQ.ownMethods a])
      abstract = M.union bodies (M.restrictKeys linked allowed)
      -- An imported wrapper can have the same erased code as the
      -- identity. Only a published structure licenses opening its payload.
      structural = S.fromList (["@identity","@packFix","id","@interpretStructure","interpretStructure",
                                "@Prelude.const","@Prelude.zipPairWith"] ++
                              [defName d | desc <- M.elems shapes,d <- D.generated desc])
      local = M.unions [abstract,M.fromList [(defName d,d) | d <- modDefs erased],
                        M.restrictKeys linked structural]
      -- The bundled library publishes the two Fix conversions as part
      -- of the primitive's specification. Check their actual definitions.
      layerDefs = M.union local (M.restrictKeys linked (S.fromList
        [name | D.hasLayer typeEnv, name <- ["@Recursion.embed","@Recursion.project"]]))
      -- Mapping providers also use the prelude's structural library.
      -- Imported builders are available by their public evidence only.
      mappingDefs = M.union local (M.fromList [(defName d,d) | pre <- take 1 dependencies',
                                                               d <- modDefs pre])
      shapes = descriptions initial
  forM_ [kind | alg <- algs, EQ.MapLaw _ _ kind <- EQ.ownMapLaws alg] $ \kind -> do
    let helper = case kind of EQ.Identity -> "id"; EQ.Composition -> "compose"
    unless ((symbol <$> M.lookup helper (terms checked)) == Just ("@Prelude." ++ helper))
      (throwError ("mapping law requires the prelude definition of " ++ helper))
  -- Definitions are in dependency order. A map can use the laws of
  -- earlier bundles when mapping a field with an opaque representation.
  let entryType e = let Forall _ _ ty = scheme e in ty
      signatures = M.fromList [(symbol e,entryType e) | e <- M.elems (terms checked),
                                  Just d <- [M.lookup (symbol e) linked],Nothing <- [defHeader d]]
      available = Mapping.evidence theories [(symbol e,t) | e <- M.elems (terms outer),
                                             Just t <- [M.lookup (symbol e) signatures]]
      implementationsByName = M.fromList
        [(symbol e,(p,n,entryType e)) | Implementation p n _ _ _ _ <- providers',
                                         let e = own M.! n]
      prove known (key,(p,n,ty)) = at p ("in implementation " ++ n) $ case EQ.result ty of
        T k [carrier] | Just alg <- M.lookup k theories -> do
          let inputs = EQ.arguments (bodies M.! key) ty
          lift (LayerLaws.checkProvider theories layerDefs shapes owner n inputs alg carrier
                  (n `elem` [name ++ ".iso" | (_,name) <- requests]))
          if isFamily k
            then lift (Mapping.checkProvider theories mappingDefs known shapes owner n inputs alg carrier)
            else unless (null inputs) $
              lift (Product.checkProvider theories local shapes owner n inputs alg carrier)
          pure (Mapping.evidence theories [(key,ty)] ++ known)
        _ -> reject "invalid implementation type"
  proven <- infer $ foldM prove available [(key,impl) | d <- defs, let key = defName d,
                                    Just impl <- [M.lookup key implementationsByName]]
  rules <- infer $ forM (equations parsed) $ \(Equation _ n _ _ _) -> do
    let entry = own M.! ("@equation." ++ n)
        Forall _ _ ty = scheme entry
        equation = bodies M.! symbol entry
        family (_,T k [_]) = isFamily k || maybe False EQ.layerInterface (M.lookup k theories)
        family _ = False
        refs = fvDef equation
        mapping = any family (EQ.arguments equation ty) || any ((`S.member` refs) . fst) proven
        layerUse = or [S.member (EQ.selector a m) refs | a <- M.elems theories, EQ.layerInterface a,
                                                       (_,m,t) <- EQ.ownMethods a, EQ.arity t == 1]
        specialized
          | Product.byResult theories signatures equation ty = pure ()
          | mapping = Mapping.checkClient theories abstract proven equation ty
          | Product.applicable theories shapes equation ty = Product.checkClient theories local shapes equation ty
          | otherwise = EQ.checkEquation theories bodies equation ty
    case Calculus.proves associations theories abstract signatures equation ty of
      Just True -> pure (Opt.client signatures (owner ++ "." ++ n) equation ty)
      Nothing -> [] <$ specialized
      Just False -> catchError ([] <$ specialized) $ \_ -> at (defPos equation) ("in law " ++ n) $
        reject (if layerUse then "cannot prove layer equation from the interface laws"
                else if mapping then "cannot prove mapping equation from the interface laws"
                else "cannot prove equation from the interface laws")
  matches <- liftEither (mapM (matching hiddenNames) partial)
  pure (CheckedModule interface erased (api ++ matches) candidates (M.map symbol (terms checked))
        (concatMap Opt.methods algs ++ concat rules))

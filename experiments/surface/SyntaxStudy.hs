-- Shared front end for CheckSyntax and CheckModules.
module SyntaxStudy where
import Control.Monad (foldM, forM, replicateM, unless)
import Control.Monad.State.Strict (mapStateT)
import Data.Bifunctor (first)
import Data.Char (ord)
import Data.List (isInfixOf, nub)
import Families
import Surface.Syntax
import Surface.Parser
import Surface.Lexer
import Surface.Prelude
import Unify

-- The declaration fragment has one parameter, repeated zero or more
-- times per constructor. Preserve its identity across occurrences.
data Decl = Decl String String [(String,Int)] deriving Show

declaration :: String -> String -> Either String Decl
declaration file input = do
  tokens <- map tok <$> lexSource file input
  case tokens of
    TVOpen : TKw "data" : TCon d : TVar a : TOp "=" : rest -> do
      cs <- constructors a rest
      unless (length cs == length (nub (map fst cs))) (Left "duplicate constructor")
      unless (any ((>0) . snd) cs) (Left "unused parameter")
      pure (Decl d a cs)
    _ -> Left "expected a data declaration with one parameter"
  where
    constructors a (TCon c : ts) =
      let (fields,more) = span (== TVar a) ts
          con = (c,length fields)
      in case more of
        TOp "|" : rest -> (con :) <$> constructors a rest
        [TVClose,TEOF] -> Right [con]
        _ -> Left ("expected fields of domain " ++ a ++ " in " ++ c)
    constructors _ _ = Left "expected a constructor"

var :: String -> Expr
var = EVar noPos

call :: String -> [Expr] -> Expr
call = foldl EApp . var

binding :: String -> [String] -> Expr -> Def
binding name args body = Def name noPos
  [Clause noPos (map (PVar noPos) args) body] Nothing Nothing

shapeName :: String -> String
shapeName = ("@structure." ++)

-- Use the structural view directly as the experimental representation.
-- Inject payloads on the same paths as the operations that consume them.
lowerDecl :: Decl -> Module
lowerDecl (Decl d _ cs) = Module [] [] (zipWith locate [1..] (shape : constructors id cs))
  where
    -- The old resolver uses source positions as definition identities.
    locate i def = def {defPos = Pos ("<" ++ d ++ ">") i 1}
    shape = binding (shapeName d) ["u","b","c","n","field"] $
      foldr1 (\x y -> call "c" [x,y]) (map alternative cs)
    alternative (name,k) = call "n" [label,fields]
      where
        label = foldr (EPair . ENat . fromIntegral . ord) (ENat 0) name
        fields | k == 0 = var "u"
               | otherwise = foldr1 (\x y -> call "b" [x,y]) (replicate k (var "field"))
    constructors _ [] = []
    constructors inject ((name,k):rest) =
      let args = ["x" ++ show i | i <- [1..k]]
          payload = if null args then ENat 0 else foldr1 EPair (map var args)
          tag = if null rest then id else EApp (var "L")
      in binding name args (inject (tag payload)) :
         constructors (inject . EApp (var "R")) rest

-- The static prelude gives derive its Algebra interface. Only this
-- binding form needs family inference. No operation names are built in.
type Export = (String,Ty)

checkLibrary :: Source -> Either String Export
checkLibrary = checkLibraryWith inferFamily

checkLibraryWith :: (Library -> Infer Ty) -> Source -> Either String Export
checkLibraryWith infer src@(Source m _) = case
    [(defName d,(u,b,c,n)) | d <- modDefs m,
      [Clause _ [] (EApp (EApp (EApp (EApp (EVar _ "derive")
        (EVar _ u)) (EVar _ b)) (EVar _ c)) (EVar _ n))] <- [defClauses d]] of
  [(name,handlers)] -> run $ do
    _ <- definition src name
    -- The study prelude supplies both injections, including in
    -- expression position when a handler rebuilds a sum.
    let inject side = do
          a <- fresh
          b <- fresh
          pure (side a b ~> plus a b)
        sums = [("L",inject const),("R",inject (flip const))]
    k <- infer (algebra (handlerIn sums src) handlers)
    pure (name,k)
  _ -> Left "expected a single derive binding"

applied :: String -> Ty -> Ty
applied name = Bin "app" (Atom name)

variables :: Ty -> [Int]
variables (U i) = [i]
variables (Bin _ a b) = variables a ++ variables b
variables _ = []

display :: Ty -> String
display ty = render ty
  where
    names = zip (nub (variables ty)) ([[c] | c <- ['a'..'z']] ++ ["a" ++ show i | i <- [1::Int ..]])
    render (Bin "→" a b) = argument a ++ " -> " ++ render b
    render (Bin "app" d a) = render d ++ " " ++ argument a
    render (Bin "×" a b) = "(" ++ render a ++ ", " ++ render b ++ ")"
    render (U i) = maybe (pretty (U i)) id (lookup i names)
    render t = pretty t
    argument t@(Bin "→" _ _) = "(" ++ render t ++ ")"
    argument t = render t

type Libraries = [(String,Export)]

-- Reuse the checked signature, freshening the free variables of this
-- closed top-level definition. No subsequent lookup rechecks its body.
instanceOf :: Ty -> Infer Ty
instanceOf ty = do
  renaming <- mapM (\i -> do t <- fresh; pure (i,t)) (nub (variables ty))
  let rename (U i) = maybe (reject "unbound parameter") pure (lookup i renaming)
      rename (Bin op a b) = Bin op <$> rename a <*> rename b
      rename t = pure t
  rename ty

positive :: Ty
positive = AtLeast 1 nat

-- Check the result before the arguments. An expected Edit Positive
-- determines both field obligations even when the first field is a Nat
-- literal. The parser retains positions for names but not numerals.
ordinary :: Env -> Def -> Infer Ty
ordinary env def = case defClauses def of
  [Clause _ pats body] -> do
    params <- forM pats $ \pat -> case pat of
      PVar _ x -> do t <- fresh; pure (x,t)
      _ -> reject "expected a simple client parameter"
    result <- fresh
    needs <- check params [] body result
    let input (x,t) = if elem x needs then positive else t
    resolve (foldr (~>) result (map input params))
  _ -> reject "expected one client equation"
  where
    check params context e expected = do
      want <- resolve expected
      case e of
        ENat n | want == positive ->
          if n > 0 then pure [] else reject (unlines (context ++ ["  0 is not positive"]))
        ENat _ -> unify want nat >> pure []
        EIf _ c t f -> do
          guards <- check params context c bool
          yes <- check params context t want
          no <- check params context f want
          pure (guards ++ yes ++ no)
        EPair x y -> do
          a <- fresh
          b <- fresh
          unify want (prod a b)
          (++) <$> check params context x a <*> check params context y b
        EVar _ x | Just t <- lookup x params, want == positive ->
          unify t nat >> pure [x]
        _ -> collect params context want e []
    collect params context want (EApp f x) xs = collect params context want f (x:xs)
    collect params context want (EVar p f) xs = do
      ty <- case lookup f params of
        Just t -> pure t
        Nothing -> maybe (reject ("unknown name " ++ f)) id (lookup f env)
      slots <- replicateM (length xs) fresh
      let message err | null xs && not (null context) =
                          unlines (context ++ ["  " ++ show p ++ "  " ++ f ++ " supplies " ++ display ty])
                      | otherwise = show p ++ "  " ++ err
      mapStateT (first message) (unify ty (foldr (~>) want slots))
      fmap concat $ forM (zip3 [1::Int ..] xs slots) $ \(i,x,slot) -> do
        need <- resolve slot
        let arg = if length xs == 1 then "" else " argument " ++ show i
            here = show p ++ "  " ++ f ++ arg ++ " expects " ++ display need
        check params (context ++ [here]) x need
    collect _ _ _ _ _ = reject "unsupported client expression"

fixture :: String -> FilePath
fixture name = "experiments/surface/syntax/" ++ name ++ ".surface"

checked :: Either String a -> IO a
checked = either fail pure

failure :: [String] -> Either String a -> IO ()
failure wanted result = case result of
  Left msg | all (flip isInfixOf msg) wanted -> putStrLn msg
  Left msg -> fail ("unexpected diagnostic " ++ msg)
  Right _ -> fail ("expected rejection mentioning " ++ show wanted)

studyPrelude :: Either String Module
studyPrelude = parseModule "<prelude>" (kernelSource ++
  unlines [ "data Choice = L Any | R Any"
          , "derive u b c n shape = shape u b c n"
          , "mod a b requires b > 0 ensures \\r -> r < b"
          , "mod a b = a % b"
          , "append [] ys = ys"
          , "append (x:xs) ys = x : append xs ys" ])

-- In this fragment the constructors, description and abstract domain
-- can enter the environment independently.
constructorEnv :: Decl -> Env
constructorEnv (Decl d _ cs) =
  [(name,do a <- fresh; pure (foldr (~>) (applied d a) (replicate k a)))
    | (name,k) <- cs]

structureType :: Ty -> Ty
structureType identity = Bin "structure" identity one

checkClient :: (String,Decl) -> Libraries -> Source -> Either String (Module,Env)
checkClient (owner,decl@(Decl d _ _)) libs src@(Source m _)
  | elem owner (map snd (modImports m)) =
      checkDefinitions (Just (d,Atom d)) libs (constructorEnv decl) src
  | otherwise = checkDefinitions Nothing libs [] src

-- A client can be checked without receiving a declaration or a provider
-- body. An explicitly supplied description is tied to its domain identity.
checkDefinitions :: Maybe (String,Ty) -> Libraries -> Env -> Source -> Either String (Module,Env)
checkDefinitions visible libs supplies src@(Source m _) = do
  (defs,env) <- foldM check ([],initial) (modDefs m)
  pure (m {modDefs = reverse defs},take (length defs) env)
  where
    imports = map snd (modImports m)
    initial = supplies ++ structural ++ [("True",pure bool),("False",pure bool)] ++
      [("==",pure cmp),(">",pure cmp),("%",pure (nat ~> positive ~> nat))]
    structural = case visible of
      Nothing -> []
      Just (d,identity) ->
        let shape = structureType identity
            -- One description instantiates each independent field domain.
            -- Repeated indices share a variable, and all use the same owner.
            derived k = instanceOf
              (shape ~> atIndices U k ~> atIndices (Bin "app" identity . U) k)
        in (shapeName d,pure shape) :
           [(name,derived k) | (owner,(name,k)) <- libs, elem owner imports]
    cmp = nat ~> nat ~> bool
    lower (EApp (EVar _ "structure") (EVar p t))
      | Just (d,_) <- visible, t == d = Right (EVar p (shapeName d))
      | otherwise = Left (show p ++ "  no visible structure for " ++ t)
    lower (EApp f x) = EApp <$> lower f <*> lower x
    lower (EPair x y) = EPair <$> lower x <*> lower y
    lower (EIf p x y z) = EIf p <$> lower x <*> lower y <*> lower z
    lower e = pure e
    check (defs,env) def = do
      let name = defName def
      _ <- run (definition src name)
      clauses <- forM (defClauses def) $ \cl -> do
        body <- lower (clBody cl)
        pure cl {clBody = body}
      let lowered = def {defClauses = clauses}
      signature <- run (ordinary env lowered)
      pure (lowered:defs,(name,instanceOf signature):env)

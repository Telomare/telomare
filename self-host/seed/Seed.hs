{-# LANGUAGE DeriveLift #-}
-- Trusted source translator for the one compiler shipped with the host.
-- This path cannot produce a VerifiedProgram or accept a user entry point.
module Seed (compilerImage, UnitKind(..)) where

import Control.Monad (unless)
import Data.ByteString (ByteString)
import Data.List (nub)
import qualified Data.IntMap as IM
import qualified Data.Map.Strict as M
import qualified Data.Set as S
import Language.Haskell.TH.Syntax (Lift)
import qualified Runtime.Image as Image
import Surface.IR (progInsts, instPos)
import Surface.Encoding
import Surface.Lower
import Surface.Parser
import Surface.Prelude
import Surface.Resolve (patVars, reachableDefs)
import Surface.Sources
import Surface.Syntax

-- These are the application combinators in CompilationUnit.tel.
-- Only the bootstrap needs to know how they are spelled. Positions
-- identify declarations before specialization and all their instances.
data UnitKind = Verification | Inference | Specialization | Proof | Lowering | Routine
  deriving (Eq,Ord,Show,Lift)

units :: [(String,UnitKind)]
units = [("moduleVerification",Verification), ("moduleInference",Inference),
         ("specializationUnit",Specialization),
         ("proofUnit",Proof), ("nativeBody",Lowering), ("nativeRoutine",Routine)]

compilerImage :: IO (Either String (ByteString,[(Int,UnitKind)]))
compilerImage = do
  sources <- loadSources "self-host/BuildMain.tel"
  pure $ do
    modules <- sources
    pre <- parseTyped "<lib/Prelude.tel>" preludeSource
    primitives <- kernel
    let defs = link (M.insert "Prelude" pre modules)
        used = reachableDefs defs ["step"]
        mainModule = Module [] [] (M.elems (M.restrictKeys defs used))
        boundaries = M.fromList [(defPos d,kind) | (name,kind) <- units,
                       Just d <- [M.lookup ("@CompilationUnit." ++ name) defs]]
    (attempt,_) <- lowerKeeping (M.keysSet boundaries) False Nothing primitives
                     (M.singleton "BuildMain" mainModule) "BuildMain"
    (program,_,_,_) <- attempt S.empty Nothing
    let executable = Image.executable program
        table = IM.mapMaybe (\inst -> M.lookup (instPos inst) boundaries) (progInsts executable)
        missing = [name | (name,kind) <- units, kind `notElem` IM.elems table]
    unless (null missing) (Left ("missing compilation units: " ++ unwords missing))
    pure (Image.snapshot (Image.resolve executable), IM.toList table)

-- Resolve source names before flattening the import graph. Each constructor
-- carries its branch and the number of alternatives for pattern erasure.
type Scope = M.Map String (String,Maybe (Int,Int))

link :: M.Map String TypedModule -> M.Map String Def
link modules = M.fromList [(defName d,d) | d <- concat (M.elems bodies)]
  where
    bodies = M.mapWithKey translate modules
    public = M.mapWithKey (\owner m -> M.filterWithKey (visible m) (local owner m)) modules
    visible m n _ = case exports m of
      Nothing -> True
      Just xs -> n `elem` map snd xs || ("constructor " ++ n) `elem` map snd xs
    qualify "BuildMain" "step" = "step"
    qualify owner n = "@" ++ owner ++ "." ++ n
    constructors m =
      [(ddPos d,n,i,length (ddCons d),length fields) | d <- modData (typedBody m),
        (i,(n,fields)) <- zip [0..] (ddCons d)]
    ordinary m = modDefs (typedBody m) ++ dictionaries m
    local owner m = M.fromList
      ([(defName d,(qualify owner (defName d),Nothing)) | d <- ordinary m] ++
       [(n,(qualify owner n,Just (i,count))) | (_,n,i,count,_) <- constructors m])
    translate owner m =
      let deps = map snd (modImports (typedBody m)) ++ ["Prelude"]
          scope = M.unions (local owner m : map (public M.!) deps)
          named d = (eraseDef scope d) {defName = qualify owner (defName d)}
          constructor (p,n,i,count,arity) =
            let name = qualify owner n
                site = p {posFile = "<" ++ name ++ ">"}
                xs = ["@field" ++ show j | j <- [1..arity]]
            in Def name site [Clause site (map (PVar p) xs) (constructorBody p i count xs)] Nothing Nothing
      in map named (ordinary m) ++ map constructor (constructors m)

-- A selector is a continuation taking all the methods in a fixed order.
-- This lets a child dictionary serve every parent without inferred views.
-- Only closed dictionaries with simple fields are needed by BuildMain.
dictionaries :: TypedModule -> [Def]
dictionaries m = selectors ++ implementations'
  where
    methods = [(p,n) | InterfaceDecl _ _ _ _ fs _ <- interfaces m, (p,n,_) <- fs]
    slots = nub (map snd methods)
    selectors = [Def n p [select p n] Nothing Nothing | (p,n) <- methods]
    select p n =
      let args = [if k == n then PVar p "@x" else PWild | k <- slots]
      in Clause p [PVar p "@dict"] (EApp (EVar p "@dict") (ELam p args (EVar p "@x")))
    implementations' =
      [Def n p [Clause p [PVar p "@select"] (foldl EApp (EVar p "@select")
        [maybe (ENat 0) clBody (lookup k fs) | k <- slots])] Nothing Nothing
      | Implementation p n [] _ _ fs <- implementations m, all (null . clPats . snd) fs]

eraseDef :: Scope -> Def -> Def
eraseDef env (Def name p cs _ _) = Def name p (map clause cs) Nothing Nothing
  where
    clause (Clause q ps e) = Clause q (map (patternOf env) ps) (body env ps e)

-- A local binding can shadow a primitive alias such as shorter.
-- Deleting it from the scope would bring the primitive back into scope.
bind :: String -> Scope -> Scope
bind n = M.insert n (n,Nothing)

body :: Scope -> [Pat] -> Expr -> Expr
body env ps = erase (foldr bind env (map snd (concatMap patVars ps)))

erase :: Scope -> Expr -> Expr
erase env = go
  where
    go (EVar p n) = EVar p (maybe (primitiveName n) fst (M.lookup n env))
    go (EApp (EVar _ "@literal") x) = x
    go (EApp (EApp (EVar _ "assert") _) x) = go x
    go (EApp f x) = EApp (go f) (go x)
    go (EPair a b) = EPair (go a) (go b)
    go (EIf p c t e) = EIf p (go c) (go t) (go e)
    go (ELam p ps e) = ELam p (map (patternOf env) ps) (body env ps e)
    go (ECase p x alts) = ECase p (go x) [(patternOf env pat,body env [pat] e) | (pat,e) <- alts]
    go (ELet p ds e) =
      let local = foldr (bind . defName) env ds
      in ELet p (map (eraseDef local) ds) (erase local e)
    go (EAnn _ e _) = go e
    go e@ENat{} = e
    go EUnreachable = EUnreachable

patternOf :: Scope -> Pat -> Pat
patternOf env = go
  where
    go (PNat n) = PCheckedNat n
    go (PPair x y) = PPair (go x) (go y)
    go (PCon p n xs) = case M.lookup n env of
      Just (_,Just (i,count)) -> constructorPat i count (map go xs)
      _ -> case (n,map go xs) of
        ("Cons",[x,y]) -> PPair x y
        ("PackFix",[x]) -> x
        ("L",[x]) -> PPair (PNat 0) x
        ("R",[x]) -> PPair (PNat 1) x
        ("True",[]) -> PNat 1
        (_,[]) | n `elem` ["False","Unit","Nil"] -> PNat 0
        _ -> PCon p n xs
    go pat = pat

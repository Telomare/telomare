-- | Derive one layer from a resolved, directly recursive declaration.
-- Keep constructor labels in the description. Only the public names
-- have a path, so structural interpreters see the original labels.
module Surface.Typed.Layer (publish, derive, Derived(..)) where

import Control.Monad (forM, unless)
import qualified Data.Graph as G
import Data.List (intercalate)
import qualified Data.Map.Strict as M
import Surface.Parser (Implementation(..))
import Surface.Syntax
import qualified Surface.Typed.Data as D
import Surface.Typed.Environment (Env(..), extend)
import Surface.Typed.Types

-- The loader distinguishes the bundled provider from a sibling file.
-- Capture the prelude bindings used by generated code before a client
-- can shadow id or deriveMap.
publish :: Env -> Env -> Env
publish prelude api = extend (api {domains = M.insert "Layer"
    ("@layer",[D.Ordinary,D.Ordinary]) (domains api)})
  [(alias,e) | (alias,n) <- [("@layerId","id"),("@layerMap","deriveMap")],
               Just e <- [M.lookup n (terms prelude)]]

data Derived = Derived
  { parameters :: (String,[String])
  , description :: D.Description
  , conversions :: [Def]
  , implementations :: [Implementation]
  }

derive :: [(String,[String])] -> [D.Description] -> [(Pos,String)] -> Infer [Derived]
derive params descriptions requests =
  forM requests $ \(p,n) -> at p ("in derive Layer " ++ n) $
    case M.lookup n local of
      Nothing -> reject "expected a local data declaration"
      Just (vs,d) -> do
        case M.lookup (D.identity d) cycles of
          Just group -> reject ("recursive declaration cycle involving " ++
                                 intercalate ", " (map domainName group))
          Nothing -> pure ()
        unless (D.recursive d) (reject "expected at least one direct recursive field")
        generate p n vs d
  where
    local = M.fromList [(n,(vs,d)) | ((n,vs),d) <- zip params descriptions]
    -- Direct self fields are absent from fields. Follow the remaining
    -- references, including those under applications and through layers.
    owners = M.fromList [(layerKey (D.identity d),D.identity d) | d <- descriptions]
    refs (T k ts) = M.findWithDefault k k owners : concatMap refs ts
    refs _ = []
    graph = [(k,k,concatMap refs (D.fields d)) | d <- descriptions, let k = D.identity d]
    cycles = M.fromList [(k,ks) | G.CyclicSCC ks <- G.stronglyConnComp graph, k <- ks]

generate :: Pos -> String -> [String] -> D.Description -> Infer Derived
generate p n vs d = do
  let base = n ++ ".Layer"
      child = Slot (length vs)
      freshChild = head [s | i <- [0::Int ..], let s = "child" ++ show i, s `notElem` vs]
      replace t | t == D.nameOf d = child
                | otherwise = t
      shape = D.Description p (layerKey (D.identity d)) (D.parameters d ++ [D.Ordinary])
                [(c,map replace ts) | (c,ts) <- D.alternatives d]
  unless (D.layer d id child == D.layer shape id child) (reject "inconsistent generated layer layout")
  let -- Definition positions distinguish specializations, even when
      -- several generated definitions originate at the same directive.
      site member = p {posFile = posFile p ++ " [" ++ member ++ "]"}
      var = EVar p
      applied name = foldl EApp (var name) (map var vs)
      whole = applied n
      here = EApp (applied base) whole
      structure name = EApp (var "structure") (var name)
      convert suffix from to sig =
        let name = n ++ suffix
            q = site name
            open = EApp (EApp (var "layer") (structure from)) (var "@x")
            body = EApp (EApp (var "roll") (structure to)) open
        in Def name q [Clause q [PVar q "@x"] body] Nothing (Just sig)
      project = convert ".project" n base [whole,here]
      embed = convert ".embed" base n [here,whole]
      -- Use the operation order of the actual description. Child
      -- positions are identified before instantiating any parameters.
      mapping t = var (if t == child then "@h" else "@layerId")
      body = foldl EApp (EApp (var "@layerMap") (structure base)) (map mapping (D.fields shape))
      ops = base ++ ".functor"
      q = site (ops ++ ".fmap")
      impl = Implementation (site ops) ops [] "Functor" (applied base)
                [("fmap",Clause q [PVar q "@h"] body)]
      iso = n ++ ".iso"
      method m key = (m,Clause (site (iso ++ "." ++ m)) [] (var key))
      pairImpl = Implementation (site iso) iso [] "LayerIso" whole
        [method "observe" (defName project),method "layerOps" ops,method "build" (defName embed)]
      parent suffix iface =
        let name = n ++ suffix
            q = site name
        in Def name q [Clause q [] (var iso)] Nothing (Just [EApp (var iface) whole])
      reader = parent ".recursive" "Recursive"
      writer = parent ".corecursive" "Corecursive"
  pure (Derived (base,vs ++ [freshChild]) shape [project,embed,reader,writer] [impl,pairImpl])

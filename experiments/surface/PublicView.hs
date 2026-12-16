-- A checked set of public cases determines a separate sum of products.
-- Generic libraries see its ordinary description. Only the conversions
-- need the provider implementation.
module PublicView (Interface, present, checkViewClient) where

import BuilderCases
import Control.Monad (foldM, forM_, unless, when)
import Families (Env, Source(..))
import PublicLaw
import Representation (build, image)
import Sealing (Public, enter, link)
import Surface.Syntax
import Symbolic
import SyntaxStudy
import Unify

-- Labels, order and arities belong to the interface, even if this
-- particular client ignores all labels.
data Interface = Interface Public [(String,Int)] deriving Eq

present :: Maybe (String,Source) -> [Law] -> Cover -> [String]
        -> (FilePath,String) -> Either String (Interface,[(String,Module)])
present supply laws cover selection (path,text) = do
  provider@(verified,_,impl,body) <- checkImplementation supply path text laws (Just cover)
  let (api,_,generators) = facts verified
  when (any (\(x,_) -> elem x ["project","rebuild"]) (enter (Rigid 0) api)) $
    Left "shadowed view operation"
  (chosen,projectCases) <- publicCases "@projectCases" selection provider
  let view = Decl "View" "a" chosen
      ordinary = lowerDecl view
      -- Preserve public labels in the description. Keep the corresponding
      -- constructor bindings distinct from the module's actual builders.
      con x = "@view." ++ x
      rename d | elem (defName d) selection = d {defName = con (defName d)}
               | otherwise = d
      cases = dataCases "@rebuildCases" view
  repr <- bindings Nothing ordinary
  pats <- mapM (privatePattern repr) (defClauses cases)
  let rebuildCases = cases {defClauses = pats}
      conversion i f op names = (binding f [] (call op (map var names)))
        {defPos = Pos "<view>" i 1}
      defs = map rename (modDefs ordinary) ++ [projectCases,rebuildCases,
             conversion 1 "project" "@projectCases" (map con selection),
             conversion 2 "rebuild" "@rebuildCases" selection]
      views = Module [(noPos,"Edits")] [] defs
  -- Check the actual conversions on independent symbolic fields. Include
  -- omitted generators, which may be aliases of selected cases.
  scope <- foldM define impl defs
  let convert op x = evaluate (("@arg",x):scope) (call op [var "@arg"])
      agree context a b = do
        x <- image a
        y <- image b
        unless (x == y) (Left ("view equation failed for " ++ context))
  forM_ generators $ \b -> do
    x <- build impl "x" b
    restored <- convert "project" x >>= convert "rebuild"
    agree (fst b) x restored
  forM_ chosen $ \b@(name,_) -> do
    v <- build repr "x" b
    x <- build impl "x" b
    convert "project" x >>= agree ("project " ++ name) v
    convert "rebuild" v >>= agree ("rebuild " ++ name) x
  pure (Interface api chosen,("Views",views) : link "Edits" (api,body))

-- Separate identities prevent both reading a private value as a public
-- sum and returning a sum where the module's abstract type is required.
checkViewClient :: Libraries -> Interface -> Source -> Either String (Module,Env)
checkViewClient libs (Interface api _) src@(Source m _) = do
  let imports = map snd (modImports m)
      owner = Rigid 0
      view = Rigid 1
      convert from to = do
        a <- fresh
        pure (Bin "app" from a ~> Bin "app" to a)
      visible = [("project",convert owner view),("rebuild",convert view owner)]
  unless (null (modData m) && all (flip elem imports) ["Edits","Views"] &&
          all (flip elem ("Edits":"Views":map fst libs)) imports) $
    Left "expected public imports of Edits and Views"
  checkDefinitions (Just ("View",view)) libs (visible ++ enter owner api) src

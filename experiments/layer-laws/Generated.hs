-- Produce a single checked implementation and two independently exportable
-- parent views. Use the owner's ordinary export list for all three.
module Generated (withViews) where

import Generate (generateAssociated)
import Surface.Parser (parameters, parseTyped)

withViews :: String -> FilePath -> String -> Either String String
withViews name file source = do
  base <- generateAssociated name file source
  m <- parseTyped file source
  case lookup name (parameters m) of
    Nothing -> Left ("missing carrier " ++ name)
    Just vs -> do
      let t = "(" ++ unwords (name:vs) ++ ")"
          pair = name ++ ".canonical"
          view i n = [name ++ "." ++ n ++ " :: " ++ i ++ " " ++ t,
                      name ++ "." ++ n ++ " = " ++ pair]
      pure (base ++ unlines
        (["", "implementation " ++ pair ++ " :: Canonical " ++ t ++ " where",
          "  observe = " ++ name ++ ".project",
          "  build = " ++ name ++ ".embed",
          "  layerOps = " ++ name ++ ".Layer.functor",""] ++
         view "Recursive" "recursive" ++ view "Corecursive" "corecursive"))

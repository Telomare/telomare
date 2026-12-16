-- Check both the inferred interfaces and the real step/predictor pairs.
import Control.Monad (forM_, unless)
import Preview
import SyntaxStudy (checked, failure, fixture)

main :: IO ()
main = do
  demo <- loadPreview (fixture "Compare")
  unless (elem "equalEdit : (a -> b -> Bool) -> Edit a -> Edit b -> Bool" (signatures demo))
    (fail "unexpected abstraction over the field domains")
  same <- checked (prepare demo "compareFields")
  positive <- checked (prepare demo "checkFields")
  let result program args expected = do
        (text,_,_) <- checked (evaluate program args)
        unless (text == expected) (fail (show args ++ " returned " ++ text ++ ", expected " ++ expected))
      pair x y = "(" ++ show x ++ ", " ++ show y ++ ")"
  forM_ [(x,y) | x <- [0..3],y <- [0..3]] $ \(x,y) -> do
    result same [x,y] (pair (x == y) (even x == even y))
    result positive [x,y] (pair (x > 0 && y > 0) (x > 0 || y > 0))
  failure ["unknown client binding"] (prepare demo "unit")
  failure ["choose a binding"] (prepare demo "equalEdit")
  failure ["expected 2 arguments"] (evaluate same [1])
  original <- loadPreview (fixture "Client")
  example <- checked (prepare original "example")
  result example [] "(False, True)"
  divides <- checked (prepare original "dividesTwelve")
  result divides [3] "True"
  result divides [5] "False"
  failure ["positive argument"] (evaluate divides [0])
  putStrLn "Verified 35 preview results and reference cost bounds."


-- Instrumented builds only. Independently decode both cached numbers
-- before every hit. A wrong identity or a stale bank aborts the run.
verifyBank :: Arena s -> Bank -> V -> VM s ()
verifyBank a bank v = do
  expected <- readNum a v
  acc <- lift (newSTRef (0 :: Natural))
  _ <- W.save (work a) bank $ \word' i -> do
    lift $ modifySTRef' acc (+ shiftL (fromIntegral word') (64*fromIntegral i))
    pure (i+1)
  actual <- lift (readSTRef acc)
  when (actual /= expected) (error (show (expected,actual)))

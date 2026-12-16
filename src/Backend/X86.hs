-- | Optimizing AOT x86-64 machine code backend for newlang.
--
-- Pipeline:
--   Core.Term -> Core.Library.compile True -> Backend.Arena.Graph.lower
--   -> Backend.X86.Opt.optimize -> Backend.X86.RegAlloc.preparePlan
--   -> Backend.X86.Codegen.generateCode -> Backend.X86.Encode.encode
--   -> Backend.X86.ELF.buildElfObject
module Backend.X86
  ( Artifact(..), Stats(..), defaultSymbolPrefix
  , compileTerm, formatArtifact
  , writeObject, linkExecutable, findCCompiler
  ) where

import qualified Backend.Arena.Graph as G
import Backend.Arena.Workspace (Failure)
import Backend.X86.Codegen (generateCode)
import Backend.X86.ELF (ElfInput(..), buildElfObject)
import Backend.X86.Encode (Encoded(..), Inst, encode, formatInsts)
import Backend.X86.IR (countXOps)
import Backend.X86.Opt (optimize)
import Backend.X86.RegAlloc (CompiledPlan(..), FuelLoc(..), Loc(..), preparePlan)
import Backend.X86.Runtime (arenaHeaderSource, arenaRuntimeSource, hostDriverSource)
import Control.Exception (bracket)
import Core.Library (compile)
import Core.Term (Term)
import qualified Data.ByteString as BS
import Data.Char (isAlphaNum, isDigit, toLower)
import qualified Data.IntMap.Strict as IM
import Data.List (intercalate)
import System.Directory
  ( createDirectory, createDirectoryIfMissing, findExecutable
  , getTemporaryDirectory, removeDirectoryRecursive, removeFile
  )
import System.Environment (lookupEnv)
import System.Exit (ExitCode(..))
import System.FilePath (takeDirectory, (</>))
import System.IO (hClose, openTempFile)
import System.Process (readProcessWithExitCode)

data Stats = Stats
  { stCodeBytes   :: !Int
  , stInsts       :: !Int
  , stSlots       :: !Int
  , stRegSlots    :: !Int
  , stSites       :: !Int
  , stFuelSlots   :: !Int
  , stSimpleOps   :: !Int
  , stConsOps     :: !Int
  , stPrim2Ops    :: !Int
  , stLoops       :: !Int
  , stChoices     :: !Int
  } deriving (Eq, Show)

data Artifact = Artifact
  { artPrefix   :: !String
  , artPlan     :: !CompiledPlan
  , artInsts    :: ![Inst]
  , artEncoded  :: !Encoded
  , artElfBytes :: !BS.ByteString
  , artStats    :: !Stats
  } deriving (Show)

defaultSymbolPrefix :: String -> String
defaultSymbolPrefix s =
  let clean = map (\c -> if isAlphaNum c then toLower c else '_') s
  in case clean of
       "" -> "nl_mod"
       c:_ | isDigit c -> "nl_" ++ clean
           | otherwise -> clean

-- | Compile a Core.Term to an optimized x86-64 ELF64 relocatable object artifact.
compileTerm :: String -> Term -> Either Failure Artifact
compileTerm prefix term = do
  let rawGraph = G.lower (compile True term)
      optGraph = optimize rawGraph
      (nSimple, nCons, nPrim2, nLoops, nChoices) = countXOps optGraph
  plan <- preparePlan optGraph
  let insts = generateCode plan
      enc = encode insts
      elf = buildElfObject ElfInput
        { elfPrefix    = prefix
        , elfText      = encBytes enc
        , elfRelocs    = encRelocs enc
        , elfSlots     = fromIntegral (cpSlots plan)
        , elfSites     = fromIntegral (cpSites plan)
        , elfFuelSlots = fromIntegral (cpFuelSlots plan)
        , elfBitmap    = cpBitmap plan
        , elfIndices   = cpIndices plan
        }
      regSlots = length [() | InReg _ <- IM.elems (cpSlotLoc plan)]
      stats = Stats
        { stCodeBytes = BS.length (encBytes enc)
        , stInsts     = length insts
        , stSlots     = cpSlots plan
        , stRegSlots  = regSlots
        , stSites     = cpSites plan
        , stFuelSlots = cpFuelSlots plan
        , stSimpleOps = nSimple
        , stConsOps   = nCons
        , stPrim2Ops  = nPrim2
        , stLoops     = nLoops
        , stChoices   = nChoices
        }
  pure Artifact
    { artPrefix   = prefix
    , artPlan     = plan
    , artInsts    = insts
    , artEncoded  = enc
    , artElfBytes = elf
    , artStats    = stats
    }

-- | Render annotated Intel-syntax disassembly and optimization summary.
formatArtifact :: Artifact -> String
formatArtifact art =
  let st = artStats art
      plan = artPlan art
      slotLine = intercalate ", "
        [ "s" ++ show k ++ "=" ++ showLoc l | (k, l) <- IM.toAscList (cpSlotLoc plan) ]
      fuelLine = intercalate ", "
        [ "f" ++ show k ++ "=" ++ showFuel l | (k, l) <- IM.toAscList (cpFuelLoc plan) ]
      showLoc (InReg r)   = show r
      showLoc (InFrame n) = "frame[" ++ show n ++ "]"
      showFuel (FuelInReg r) = show r
      showFuel (FuelInMem n) = "fuels[" ++ show n ++ "]"
  in unlines $
       [ "; newlang x86-64 AOT compilation"
       , "; symbol: " ++ artPrefix art ++ "_dispatch (" ++ show (stCodeBytes st) ++ " bytes, "
         ++ show (stInsts st) ++ " asm items)"
       , "; SSA IR: simple=" ++ show (stSimpleOps st) ++ " cons=" ++ show (stConsOps st)
         ++ " prim2=" ++ show (stPrim2Ops st) ++ " loops=" ++ show (stLoops st)
         ++ " choices=" ++ show (stChoices st)
       , "; layout: slots=" ++ show (stSlots st) ++ " (in-reg=" ++ show (stRegSlots st)
         ++ ") fuels=" ++ show (stFuelSlots st) ++ " safepoints=" ++ show (stSites st)
       , "; slots:  " ++ slotLine
       ]
       ++ ["; fuels:  " ++ fuelLine | not (IM.null (cpFuelLoc plan))]
       ++ [ ""
          , artPrefix art ++ "_dispatch:"
          , formatInsts (artInsts art)
          ]

writeObject :: FilePath -> Artifact -> IO ()
writeObject path art = do
  createDirectoryIfMissing True (takeDirectory path)
  BS.writeFile path (artElfBytes art)

withTempDir :: (FilePath -> IO a) -> IO a
withTempDir = bracket make removeDirectoryRecursive
  where
    make = do
      tmp <- getTemporaryDirectory
      (path, h) <- openTempFile tmp "newlang-x86"
      hClose h
      removeFile path
      createDirectory path
      pure path

-- | Locate a C compiler/linker via $CC, PATH (cc/gcc/clang), or ghc --info.
findCCompiler :: IO (Either String FilePath)
findCCompiler = do
  env <- lookupEnv "CC"
  case env of
    Just p | not (null p) -> pure (Right p)
    _ -> do
      found <- findFirst ["cc", "gcc", "clang"]
      case found of
        Just p -> pure (Right p)
        Nothing -> do
          mGhc <- findExecutable "ghc"
          case mGhc of
            Nothing -> pure (Left "no C compiler/linker found (set CC or install cc/gcc/clang)")
            Just ghc -> do
              (code, out, _) <- readProcessWithExitCode ghc ["--info"] ""
              if code /= ExitSuccess
                then pure (Left "could not query ghc --info for C compiler")
                else case lookup "C compiler command" (read out :: [(String, String)]) of
                  Just p | not (null p) -> pure (Right p)
                  _ -> pure (Left "ghc --info did not report a C compiler command")
  where
    findFirst [] = pure Nothing
    findFirst (x:xs) = do
      r <- findExecutable x
      case r of
        Just p  -> pure (Just p)
        Nothing -> findFirst xs

-- | Link a compiled x86-64 Artifact (must have prefix "nl_main") with the
-- embedded C99 arena runtime and standalone host driver into an executable.
linkExecutable :: FilePath -> Artifact -> IO (Either String ())
linkExecutable outPath art = do
  eCC <- findCCompiler
  case eCC of
    Left err -> pure (Left err)
    Right cc -> withTempDir $ \dir -> do
      let objFile  = dir </> "prog.o"
          hdrFile  = dir </> "newlang_arena.h"
          rtFile   = dir </> "newlang_arena.c"
          hostFile = dir </> "newlang_host.c"
      BS.writeFile objFile (artElfBytes art)
      writeFile hdrFile arenaHeaderSource
      writeFile rtFile arenaRuntimeSource
      writeFile hostFile hostDriverSource
      createDirectoryIfMissing True (takeDirectory outPath)
      let args =
            [ "-std=c99", "-O2", "-I" ++ dir
            , objFile, rtFile, hostFile
            , "-o", outPath
            ]
      (code, _, err) <- readProcessWithExitCode cc args ""
      case code of
        ExitSuccess -> pure (Right ())
        ExitFailure n -> pure (Left ("linking executable failed (exit " ++ show n ++ "):\n" ++ err))

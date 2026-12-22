-- Frame one frozen native request and package its reply one function at
-- a time. Holding every chunk as a Val during ELF assembly is expensive.
module Main where

import Backend.X86.ELF (ElfInput(..), buildElfModule)
import Control.Monad (replicateM, unless)
import Core.Selection (boundary)
import Core.Value
import Data.Binary.Get
import Data.ByteString.Builder (Builder, toLazyByteString, word64LE)
import qualified Data.ByteString.Lazy as B
import qualified Data.ByteString as S
import Data.List (foldl')
import Data.List.NonEmpty (NonEmpty(..))
import NativeReply (decodeNative)
import SourceBundle (libraryFiles, nativeBundle, readSources)
import System.Environment (getArgs)

wire :: Val -> Builder
wire (N n) | n < 2^(63::Int) = word64LE (fromIntegral n)
wire (N _) = error "unexpected wide request field"
wire (P x y) = word64LE maxBound <> wire x <> wire y

pair :: Get ()
pair = getWord64le >>= \v -> unless (v == maxBound) (fail "expected pair")

-- Native rows are lists of small naturals, sometimes with a numeric tail.
row :: Get Val
row = pair >> go []
  where
    go !acc = do
      w <- getWord64le
      if w == maxBound then do
        n <- getWord64le
        unless (n < 2^(63::Int)) (fail "invalid native field")
        go (N (fromIntegral n):acc)
      else pure $! foldl' (flip pairV) (N (fromIntegral w)) acc

function :: Get ElfInput
function = do
  body <- row
  links <- row
  let header = listV [N 0,N 0,N 10,N 1,N 1]
  case decodeNative "nl_main" (listV [N 0,header,body,links]) of
    Right (f :| []) -> length (elfRelocs f) `seq` pure f
    _ -> fail "bad native function"

reply :: Get [ElfInput]
reply = do
  -- State and status must both be zero.
  let zero = getWord64le >>= \v -> unless (v == 0) (fail "expected zero")
  pair >> zero >> pair >> zero
  header <- row
  case fromListV header of
    [N 0,N 0,N 10,N 1,N count] | count > 0 -> do
      fs <- replicateM (fromIntegral count) function
      zero
      pure fs
    _ -> fail "bad native header"

main :: IO ()
main = getArgs >>= \args -> case args of
  ["request",out] -> do
    files <- readSources "self-host"
    let request = nativeBundle "BuildMain" files libraryFiles
    B.writeFile out (toLazyByteString (wire (boundary zeroV request)))
  ["package",path,out] -> do
    bytes <- B.readFile path
    case runGetOrFail reply bytes of
      Right (rest,_,f:fs) | B.null rest -> do
        print (length fs + 1, sum (map (S.length . elfText) (f:fs)))
        S.writeFile out (buildElfModule f fs)
      Left (_,_,msg) -> fail msg
      _ -> fail "invalid native reply"
  _ -> fail "usage: SelfBuild request OUTPUT | package REPLY OBJECT"

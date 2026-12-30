module Main (main) where

import Foldback (runCommand)
import System.Environment (getArgs)
import System.Exit (die)
import System.IO (hSetEncoding, stderr, stdout, utf8)

main :: IO ()
main = do
  -- Paths handed to us by argv or the filesystem can contain bytes no
  -- locale encoding represents. Printing receipts or typed errors in the
  -- locale encoding would then throw after the work succeeded (and flip
  -- the exit code); UTF-8 encodes every character we can hold, so output
  -- never fails for path content.
  hSetEncoding stdout utf8
  hSetEncoding stderr utf8
  result <- getArgs >>= runCommand
  either (die . renderable) (putStr . renderable) result

-- Surrogate escapes (U+DC80..U+DCFF) stand for single undecodable bytes;
-- no text encoding can emit them. Substitute one '?' per such byte so
-- output is always complete -- and the exit code reflects the outcome.
renderable :: String -> String
renderable = map substitute
 where
  substitute character
    | code >= 0xD800 && code <= 0xDFFF = '?'
    | otherwise = character
   where
    code = fromEnum character

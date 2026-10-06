-- Copyright 2020 Google LLC
--
-- Licensed under the Apache License, Version 2.0 (the "License");
-- you may not use this file except in compliance with the License.
-- You may obtain a copy of the License at
--
--      http://www.apache.org/licenses/LICENSE-2.0
--
-- Unless required by applicable law or agreed to in writing, software
-- distributed under the License is distributed on an "AS IS" BASIS,
-- WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
-- See the License for the specific language governing permissions and
-- limitations under the License.

-- The time and allocation of the library's operations, to show what each
-- call costs a client.  They are the operations of the nine array modules
-- at Double, a few of them also at narrower elements and at Complex Double,
-- the conversions between those modules and to their generic arrays,
-- the comparisons of the generic arrays, and the unordered vectors of
-- Data.Array.Internal.
--
-- Each operation runs at the vector kinds that have it, at three sizes,
-- [400, 500], [3, 3] and [0, 3], and on the nine views of Call's View.  The
-- empty size leaves out the window, which has no array of no rows.  Beside
-- the call of an operation are its calls on other inputs, each named for the
-- operation and the input.  Calls for which one view is enough run once a size,
-- as 'callOnce' in Call says.
--
-- Between them, the calls at the two smaller sizes take every arm of the
-- library's code, with these exceptions: arms that fail, the Left of a
-- conversion to a shape that the Shaped modules reject, arms that no operation
-- reaches, the list instance of Vector, the Data and Generic instances and
-- those that print, parse or generate arrays, the slice of a longer vector that
-- normalize and force take, and arms that need an element other than Double,
-- Complex Double, Word8, Int16 and Bool, or a shape whose extents overflow Int
-- before one of 0.
--
-- A row is the family, the operation, the size and the view.  A cell is
-- the time of a call, the fastest of three batches of calls, and the bytes
-- it allocates.  The result of the call is forced to normal form or, given
-- --summed, summed: every component is taken apart, as by a client that
-- consumes it.  The figures are per element of the view at the large size and
-- per call at the others, which show what a call costs once.  Other arguments,
-- if any, select the rows whose names contain one of them.
-- Between two builds the bytes can be compared but the times cannot, as a
-- paragraph below says.
--
-- Given --iters N and -m glob PATTERN, as criterion takes them, the benchmark
-- makes instead one batch of N calls of the one cell whose name matches
-- PATTERN, and prints its nanoseconds and bytes a call.  The name of a cell is
-- that of its row and that of its vector kind, joined by a slash.  This mode is
-- for counting the instructions of one cell with a counter outside the process.
-- The counts of two runs, at N calls and at 2N, differ by that of N calls,
-- because the setup of the process cancels.  N is fixed, because the number of
-- calls in a batch of 5 ms varies between builds.
--
-- Through cabal the options go in --benchmark-options, as in the line below:
--
--   cabal bench specialisation --benchmark-options='--summed /small/'
--
-- The two tables, forced and summed, are compared and never combined.  If they
-- lead to different conclusions about a change, the divergence is investigated,
-- and one that cannot be removed gets a note at the responsible code that says
-- why.
--
-- The calls of each family are written once, in an include file that the C
-- preprocessor instantiates for each vector kind and size, with the module,
-- the shape and the indices fixed.  So every call is monomorphic code, as a
-- client writes it, with the literal shapes that are common in clients.  None
-- is polymorphic in the vector kind or in anything else, an unlikely use that
-- the benchmark does not cover.
--
-- Every call applies each operation of the library to all its arguments, and a
-- composition, a section or a partial application is written as a lambda that
-- names them.  GHC inlines an INLINE function only at a call that gives it
-- every argument its definition names.
--
-- No construction keeps the following property, so check it once a year or
-- every 100 commits, whichever comes first.  The rows of the large size and of
-- the small size take the same arms of the library's code.  It last held on
-- 2026-12-12, on GHC HEAD 10.1.20261120.  If it fails, widen a call until it
-- holds again, instead of adding a narrow one.  From the package's directory,
-- with the hpc of the GHC that builds it:
--
--   cabal build bench:specialisation --ghc-options=-fhpc --builddir=dist-hpc
--   B=$(find dist-hpc -type f -name specialisation -perm -u+x)
--   rm -f specialisation.tix
--   $B /large/ > /dev/null; mv specialisation.tix large.tix
--   $B /small/ > /dev/null; mv specialisation.tix small.tix
--   P=$(cd .hpc && ls -d orthotope-*-inplace)
--   for t in large small; do
--     hpc draft --hpcdir=.hpc/$P --include=$P: $t.tix > $t.draft; done
--   diff large.draft small.draft
--
-- A run adds to the specialisation.tix that it finds, hence the rm.  The diff
-- prints each arm that only one of the two sizes entered.  If the property
-- holds, there are none.
--
-- The table's times measure no change between two builds, because loop
-- placement moves a reading by more than many changes do.  Its bytes compare
-- exactly, but at the large size only to 0.01 an element, which is 2000 bytes
-- a call of [400, 500].  To compare two builds' times, build each on GHC HEAD
-- in a fresh build directory and run the two binaries interleaved, one row a
-- process, pinned to one core.
module Main (main) where

import Control.Monad (forM_, when)
import Data.List (isInfixOf, isPrefixOf, tails)
import System.Environment (getArgs)
import System.Exit (ExitCode (..), exitWith)
import System.IO (hPutStr, hPutStrLn, stderr)
import Text.Printf (printf)

import Call (Form (..))
import Harness (Mode (..), measure)
import qualified Rows

main :: IO ()
main = do
  allArgs <- getArgs
  let summing = "--summed" `elem` allArgs
      mode = if summing then Summing else Forced
  case options (filter (/= "--summed") allArgs) of
    _ | any (`elem` ["--help", "-h"]) allArgs -> putStr usage
    (Just k, Just pattern, _) -> counted mode k pattern
    (Nothing, Nothing, args)
      | a : _ <- filter ("--" `isPrefixOf`) args -> unknown a
      | otherwise -> table mode args
    _ -> error "--iters and -m glob go together"

-- What --help prints: what each mode takes and is for.
usage :: String
usage = unlines
  [ "Usage: specialisation [OPTION...], or through cabal:"
  , "  cabal bench specialisation --benchmark-options='OPTION...'"
  , ""
  , "[--summed] [FILTER...]"
  , "  the table of each call's costs; two builds' bytes compare, times do not"
  , "--iters N -m glob PATTERN [--summed]"
  , "  one batch of N calls of one cell, for an instruction counter run outside"
  , ""
  , "FILTER selects the rows whose names contain it.  The header comment of"
  , "bench/Specialisation.hs describes every option."
  ]

-- Fail with the usage, on an argument that starts with -- and that the table
-- does not take.
unknown :: String -> IO ()
unknown a = do
  hPutStr stderr $ "unknown option " ++ a ++ "\n\n" ++ usage
  exitWith $ ExitFailure 2

-- Print the table of the rows that the arguments select.
table :: Mode -> [String] -> IO ()
table mode args = do
  let rows = [ r | r@(row, _, _) <- Rows.rows
                 , null args || any (`isInfixOf` row) args ]
  when (null rows) $ do
    hPutStrLn stderr $ "no row's name contains any of " ++ unwords args
    exitWith $ ExitFailure 2
  printf "%-48s %s, the result %s\n" ""
         "ns, then bytes, an element at the large size, a call at the others"
         (case mode of Forced -> "forced"; Summing -> "summed")
  let cols = concatMap (printf "%9s") Rows.kinds :: String
  printf "%-48s %s %s\n" "" cols cols
  forM_ rows $ \ (row, per, cells) -> do
    ms <- mapM (traverse (measure mode Nothing)) (cells Viewed)
    let time = maybe "-" (\ (t, _) -> printf "%.2f" (t / fromIntegral per))
        bytes = maybe "-" (\ (_, a) -> printf "%.2f"
                             (fromIntegral a / fromIntegral per :: Double))
        figures f = concatMap (printf "%9s" . f) ms :: String
    printf "%-48s %s %s\n" row (figures time) (figures bytes)

-- Run one batch of the given number of calls of the one cell that the pattern
-- matches, and print its nanoseconds and bytes a call.
counted :: Mode -> Int -> String -> IO ()
counted mode k pattern =
  case [ (cell, c) | (row, _, cells) <- Rows.rows
                   , (kind, Just c) <- zip Rows.kinds (cells Viewed)
                   , let cell = row ++ "/" ++ kind
                   , glob pattern cell ] of
    [(cell, c)] -> do
      (t, a) <- measure mode (Just k) c
      printf "%s %.2f %d\n" cell t a
    cs -> error $ "-m glob matches " ++ show (length cs) ++ " cells, not one"

-- The count of --iters, the pattern of -m glob and the other arguments.
options :: [String] -> (Maybe Int, Maybe String, [String])
options ("--iters" : k : as) = let (_, p, rest) = options as
                               in (Just $! positive k, p, rest)
options ("-m" : "glob" : p : as) = let (i, _, rest) = options as
                                   in (i, Just p, rest)
options (a : as) = let (i, p, rest) = options as in (i, p, a : rest)
options [] = (Nothing, Nothing, [])

-- The count of --iters.  Fails if it is not a positive number.
positive :: String -> Int
positive k = case reads k of
  [(i, "")] | i >= 1 -> i
  _ -> error $ "--iters " ++ k ++ ": not a positive number"

-- Whether the pattern matches the full name, where * matches any string and ?
-- any character.
glob :: String -> String -> Bool
glob ('*' : p) s = any (glob p) (tails s)
glob ('?' : p) (_ : s) = glob p s
glob (c : p) (d : s) = c == d && glob p s
glob p [] = all (== '*') p
glob [] (_ : _) = False

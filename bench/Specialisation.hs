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
-- the call of an operation are calls of the arms of its code that it leaves
-- untaken, and of the code that GHC compiles for an element or a function of
-- another kind, each named for the operation and the arm or the input.  Calls
-- for which one view is enough run once a size, as 'callOnce' in Call says.
--
-- Between them, the calls at the two smaller sizes take every arm of the
-- library's code, with these exceptions: arms that fail, the Left of a
-- conversion to a shape that the Shaped modules reject, arms that no operation
-- reaches, the list instance of Vector, the Data and Generic instances and
-- those that print, parse or generate arrays, arms that only a run longer than
-- their rows reaches, and arms that need an element other than Double, Complex
-- Double, Word8, Int16 and Bool, or a shape whose extents overflow Int before
-- one of 0.
--
-- A row is the family, the operation, the size and the view.  A cell is
-- the time of a call, the fastest of three batches of calls, and the bytes
-- it allocates.  The result of the call is forced to normal form or, given
-- --summed, summed: every component is taken apart, as by a client that
-- consumes it.  The figures are per element of the view at the large size and
-- per call at the others, which show what a call costs once.  Other arguments,
-- if any, select the rows whose names contain one of them.  Between two builds
-- the bytes can be compared but the times cannot, as a paragraph below says.
--
-- Given --iters N and -m glob PATTERN, as criterion takes them, the benchmark
-- makes instead one batch of N calls of the one cell whose name matches
-- PATTERN, and prints its nanoseconds and bytes a call.  The name of a cell is
-- that of its row and that of its vector kind, joined by a slash.  This mode is
-- for counting the instructions of one cell with a counter outside the process,
-- while --count below counts many cells inside it.  The counts of two runs,
-- at N calls and at 2N, differ by that of N calls, because the setup of the
-- process cancels.  N is fixed, because the number of calls in a batch of 5 ms
-- varies between builds.
--
-- Without --summed, the probes of Materialize follow, which show for each type
-- that the library marks as never to be built whether a client's call builds
-- it.  They are in a separate table at each of Storable and Unboxed, printed if
-- it has rows.  Their bytes can be compared exactly.
--
-- Through cabal the options go in --benchmark-options, as in the first line
-- below.  cabal bench prints other lines among the benchmark's, so where a
-- later run reads the output, run the binary, as in the second:
--
--   cabal bench specialisation --benchmark-options='--summed /small/'
--   $(cabal list-bin bench:specialisation) > forced
--
-- Given --cells full or file:PATH, the benchmark takes the cells one at a time
-- instead.  This is for comparing two builds cell by cell, in runs that can be
-- split over cores, stopped and resumed, and whose files --compare reads.  Here
-- a summed cell has summed: before its name.
--
-- The selection full is every cell to which the tables give a time: those of
-- the forced table, then those of the summed one, in the order of the tables.
-- The selection file:PATH is the cells that the file PATH names, one a line,
-- in its order.  If PATH cannot be read or gives a name twice, the exit is 2
-- before any cell is taken.  --forced or --summed keeps only the forced or the
-- summed cells, and other arguments keep those whose names contain one of them.
-- --shard I/K keeps those whose index among the cells kept is I modulo K.  A
-- listed name that the benchmark does not have goes to the standard error, and
-- the exit is 2.
--
-- With --list it prints the names, given --tables each followed by a tab and
-- its N, and measures nothing.  This is for checking a selection, a shard or
-- the N before a run.
--
-- Otherwise it prints a tab-separated line as each cell ends.  Without --count,
-- that is the name of the cell, its nanoseconds and its bytes, as in its table
-- entry.
--
-- With --count, which is for comparing two builds, it is the name, the
-- instructions a call that the calling thread executes in user space, by
-- Linux's perf_event_open, a status, and the bytes a call, by the allocation
-- counter of the thread.  The status is 0 for a cell that was counted, 1 for
-- one whose repetitions' differences spread over 1% of its figure, and 2 for
-- one that was not counted or whose figure is below 0.  The bytes include
-- those of the loop, 40 a call forced and 32 summed on GHC HEAD 10.1.20261120
-- (2026-12-23).  So the ratio of a small figure in --compare is nearer 1 than
-- that of the call, and no figure goes up from 0.
--
-- Each count is the lowest at 2N calls minus the lowest at N, divided by N, of
-- the repetitions that --reps R gives, 1 by default.  N is that of --iters N if
-- given.  Given --tables FORCED SUMMED, two tables that the benchmark printed
-- without and with --summed, N is sized from the time of the cell in the table
-- of its mode.  A cell kept that has no time there goes to the standard error,
-- and the exit is 2.  With neither option, N is sized from the time of the
-- cell, which is then measured first.  A sized N makes about 20 ms of calls,
-- with a call taken as at least 100 ns, so it is from 10 to 200000.
--
-- The counter covers only the calls of a batch, after the major collection
-- that the count of the bytes makes.  All batches run in one process, whose
-- heap earlier batches have used.  In fresh processes, one a batch, which
-- ran on nursery blocks used for the first time, perf stat counted 0.16%
-- more instructions a call over the full selection.  The figure of a large
-- cell can move with N and with the cells counted before it.  That of
-- Shaped/mapA/large/flip/boxed falls by a sixth from N 10 to N 20, in fresh
-- processes too, and by 4% at N 10 after the forced large cells of mapA and
-- fmap before it.  So two counts of such a cell compare only at one N, as
-- --iters or --tables fixes it, and with the same cells before it.  Off Linux,
-- or if the kernel refuses the counter, the benchmark says so and gives only
-- the bytes, and the exit is 2.
--
-- Given --out FILE, it appends the lines to FILE and passes over the cells
-- that FILE has, so that a stopped run resumes.  It removes the lines of
-- status 2 from FILE and counts those cells again.  Given --cpu C, it pins the
-- process to CPU C.  --shard and --cpu are for spreading one selection over
-- K processes, each on one core and with a separate --out file.  The K files
-- together have each cell once.
--
-- Given --compare A B [N], it compares two such files, the figures of B against
-- those of A, as Compare describes.  It lists the N worst cells and the N
-- highest of those up from 0, 20 by default.  This is for judging a change: A
-- is of the build before it and B of the one after, both counted by the recipes
-- at the end of this comment.
--
-- Given --compare-bytes FORCED_A SUMMED_A FORCED_B SUMMED_B, the tables of
-- two builds A and B, it prints the names of the cells whose bytes differ
-- between the tables, one a line, in the order of A's tables.  It leaves out
-- the cells to which the tables of A give no bytes.  The output is for --cells
-- file:PATH, so that --count counts only the cells whose bytes a change moved.
-- The exit is 2 if a table cannot be read or if the tables of the two builds
-- list different rows.
--
-- A cell is not counted, and has status 2, if the kernel gave the hardware's
-- counters to other events, such as those of a perf run, during a part of one
-- of its batches.  The exit is 2 if a cell is not counted, if the arguments of
-- the table select neither a row nor a probe, or if those of a run of --cells
-- keep none of the cells listed, before --shard and --out leave any out.  An
-- empty PATH, which --compare-bytes writes if no bytes moved, lists no cell:
-- the run then does nothing and exits 0.  A file of --out has lines of one
-- kind, times or counts.  The exit is 2 if --out names a file with lines of
-- the other kind, or if --compare is given files of both kinds or one that has
-- complete lines but none of a cell.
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
-- the small size take the same arms of the library's code, except those chosen
-- by the length of a run or a row, such as the copy of genericFillInto and
-- those under longRowT.  It last held on 2026-12-29, on GHC HEAD 10.1.20261120.
-- If it fails, widen a call until it holds again, instead of adding a narrow
-- one.  From the package's directory, with the hpc of the GHC that builds it:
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
-- holds, those are only the arms of longer runs.
--
-- BenchViewsTest checks, on the large size's calls on the strided view, that
-- a client specialises the operations.  It checks what they allocate, which
-- shows a call that passes its element dictionary at run time.  The time does
-- not show it: such an Unboxed rotate took less time than the boxed one on GHC
-- HEAD.
--
-- The table's times measure no change between two builds, because loop
-- placement moves a reading by more than many changes do.  Its bytes compare
-- exactly, but at the large size only to 0.01 an element, which is 2000 bytes
-- a call of [400, 500].  To compare two builds' times, build each on GHC HEAD
-- in a fresh build directory and run the two binaries interleaved, one row a
-- process, pinned to one core.
--
-- To compare two builds' instruction counts, count the cells of both at the N
-- that one build's tables give, each over the same shards, and compare the two
-- files.  Here $A and $B are the binaries of the two builds, and the runs use
-- four cores:
--
--   $A > forced; $A --summed > summed
--   for i in 0 1 2 3; do
--     $A --cells full --count --tables forced summed --shard $i/4 --cpu $i \
--       --out counts.a.$i &
--   done; wait
--   for i in 0 1 2 3; do
--     $B --cells full --count --tables forced summed --shard $i/4 --cpu $i \
--       --out counts.b.$i &
--   done; wait
--   cat counts.a.? > counts.a; cat counts.b.? > counts.b
--   $A --compare counts.a counts.b
--
-- A stopped loop resumes when it is run again, because each process passes
-- over the cells that its --out file has.  To count only the cells whose bytes
-- a change moved, compare the tables of the two builds and count the cells
-- listed:
--
--   $A > forced.a; $A --summed > summed.a
--   $B > forced.b; $B --summed > summed.b
--   $A --compare-bytes forced.a summed.a forced.b summed.b > moved
--   $A --cells file:moved --count --tables forced.a summed.a --out moved.a
--   $B --cells file:moved --count --tables forced.a summed.a --out moved.b
--   $A --compare moved.a moved.b
module Main (main) where

import Control.Monad (forM_, unless, when)
import Data.List (isInfixOf, isPrefixOf, tails)
import System.Environment (getArgs)
import System.Exit (ExitCode(..), exitWith)
import System.IO (hPutStr, hPutStrLn, stderr)
import Text.Printf (printf)

import Call (Form(..), allocatedSecond)
import Cells (cellFlags, cellsMain, compareBytes)
import Compare (compareFiles)
import Harness (Mode(..), measure)
import Materialize (Probe(..), probes, probesU)
import qualified Rows

main :: IO ()
main = do
  allArgs <- getArgs
  let summing = "--summed" `elem` allArgs
      mode = if summing then Summing else Forced
  case allArgs of
    _ | any (`elem` ["--help", "-h"]) allArgs -> putStr usage
    ["--compare", a, b] -> compareFiles a b 20 >>= exitWith
    ["--compare", a, b, k] | [(k', "")] <- reads k ->
      compareFiles a b k' >>= exitWith
    ["--compare-bytes", fa, sa, fb, sb] ->
      compareBytes (fa, sa) (fb, sb) >>= exitWith
    _ | "--compare" `elem` allArgs -> error "--compare A B [N]"
      | "--compare-bytes" `elem` allArgs ->
        error "--compare-bytes FORCED_A SUMMED_A FORCED_B SUMMED_B"
      | any (`elem` cellFlags) allArgs -> cellsMain allArgs >>= exitWith
    _ -> case options (filter (/= "--summed") allArgs) of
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
  , "--cells full|file:PATH [SELECT...] --list [--tables FORCED SUMMED]"
  , "  the names of the cells selected, given tables each with its N, to check"
  , "--cells full|file:PATH [SELECT...] [--out FILE] [--cpu C]"
  , "  each cell timed alone, a line a cell, as its table entry is timed"
  , "--cells full|file:PATH [SELECT...] --count [--reps R] [--out FILE]"
  , "    [--cpu C] [--iters N | --tables FORCED SUMMED]"
  , "  each cell's counts, to compare builds"
  , "--compare A B [N]"
  , "  two runs' lines of cells compared, B's against A's, to judge a change"
  , "--compare-bytes FORCED_A SUMMED_A FORCED_B SUMMED_B"
  , "  the cells whose bytes differ between two builds' tables, to count"
  , ""
  , "FILTER selects the rows or cells whose names contain it, and SELECT is a"
  , "FILTER, --forced, --summed or --shard I/K.  The header comment of"
  , "bench/Specialisation.hs describes every option and gives recipes for"
  , "comparing two builds."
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
  let rows = [ r | r@(row, _, _) <- Rows.rows, selected row ]
  when (null rows && null (probed probes) && null (probed probesU)) $ do
    hPutStrLn stderr $ "no row's name contains any of " ++ unwords args
    exitWith $ ExitFailure 2
  unless (null rows) $ do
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
  probeTable "Storable" probes
  probeTable "Unboxed" probesU
 where
  selected row = null args || any (`isInfixOf` row) args
  -- The probes that the arguments select.
  probed :: [Probe a] -> [Probe a]
  probed ps = case mode of
    Summing -> []
    Forced -> [ p | p@(Probe row _ _ _) <- ps, selected row ]
  -- Print those of the named kind in a separate table.
  probeTable :: String -> [Probe a] -> IO ()
  probeTable kind ps = do
    unless (null (probed ps)) $
      printf "\n%-48s %s\n" ""
        ("bytes a call at " ++ kind
         ++ ": as compiled, the value built, the difference")
    forM_ (probed ps) $ \ (Probe row f g a) -> do
      af <- allocatedSecond f a
      ag <- allocatedSecond g a
      printf "%-48s %9d%9d%9d\n" row af ag (ag - af)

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

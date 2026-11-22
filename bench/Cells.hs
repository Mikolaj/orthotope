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

-- The specialisation benchmark's cells one at a time, with a line for each,
-- timed as in the tables or counted in instructions and bytes a call.  The
-- selection is every cell or the cells that a file names.  Also the cells
-- whose bytes differ between two builds' tables, named as in such a file.
-- Specialisation's header gives the options.
{-# LANGUAGE BangPatterns #-}
{-# OPTIONS_GHC -fno-full-laziness #-}
module Cells (cellFlags, cellsMain, compareBytes) where

import Control.Exception (IOException, evaluate, try)
import Control.Monad (foldM, forM, forM_, unless, void, when)
import Data.Bifunctor (bimap)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, isPrefixOf, stripPrefix)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust, isNothing)
import qualified Data.Set as S
import qualified Data.Vector as V
import qualified Data.Vector.Unboxed as VU
import GHC.Conc (getAllocationCounter)
import System.Directory (renameFile)
import System.Exit (ExitCode (..))
import System.IO ( BufferMode (..), IOMode (..), hPutStrLn
                 , hSetBuffering, readFile', stderr, stdout, withFile )
import Text.Printf (printf)
import Text.Read (readMaybe)

import Call (Call, Form (..))
import Compare (complete, fixed, splitTabs)
import qualified Counter
import Harness (Mode (..), measure, measureAround)
import qualified Rows

-- | The options that only a run of cells takes.  Any of them makes a run one of
-- cells.
cellFlags :: [String]
cellFlags = [ "--cells", "--forced", "--list", "--count", "--reps", "--tables"
            , "--out", "--shard", "--cpu" ]

data Selection = Full | File FilePath

data Options = Options
  { optCells :: Maybe Selection
  , optForced, optSummed, optList, optCount :: Bool
  , optIters :: Maybe Int
  , optReps :: Int
  , optTables :: Maybe (FilePath, FilePath)
  , optOut :: Maybe FilePath
  , optShard :: Maybe (Int, Int)
  , optCpu :: Maybe Int
  , optPatterns :: [String] }

defaults :: Options
defaults = Options Nothing False False False False Nothing 1 Nothing Nothing
                   Nothing Nothing []

options :: Options -> [String] -> Either String Options
options o args = case args of
  [] -> Right o {optPatterns = reverse (optPatterns o)}
  "--cells" : s : as -> case s of
    "full" -> options o {optCells = Just Full} as
    _ | Just path <- stripPrefix "file:" s ->
        options o {optCells = Just (File path)} as
      | otherwise ->
        Left $ "--cells " ++ s ++ ": not full or file:PATH"
  "--forced" : as -> options o {optForced = True} as
  "--summed" : as -> options o {optSummed = True} as
  "--list" : as -> options o {optList = True} as
  "--count" : as -> options o {optCount = True} as
  "--reps" : r : as -> positive "--reps" r >>= \ k ->
    options o {optReps = k} as
  "--iters" : k : as -> positive "--iters" k >>= \ i ->
    options o {optIters = Just i} as
  "--tables" : f : g : as -> options o {optTables = Just (f, g)} as
  ["--tables", _] -> Left "--tables needs two files, FORCED and SUMMED"
  "--out" : f : as -> options o {optOut = Just f} as
  "--shard" : s : as -> case break (== '/') s of
    (i, _ : k) | Just i' <- readMaybe i, Just k' <- readMaybe k
               , 0 <= i' && i' < k' -> options o {optShard = Just (i', k')} as
    _ -> Left $ "--shard " ++ s ++ ": not I/K, 0 <= I < K"
  "--cpu" : c : as -> case readMaybe c of
    Just c' -> options o {optCpu = Just c'} as
    Nothing -> Left $ "--cpu " ++ c ++ ": not a CPU's number"
  "-m" : _ -> Left "-m glob selects a cell of the tables, not of --cells"
  [a] | a `elem` [ "--cells", "--reps", "--iters", "--tables", "--out"
                 , "--shard", "--cpu" ]
      -> Left $ a ++ " needs a value"
  a : as | "--" `isPrefixOf` a -> Left $ "unknown option " ++ a
         | otherwise -> options o {optPatterns = a : optPatterns o} as
 where
  positive flag s = case readMaybe s of
    Just k | k >= 1 -> Right k
    _ -> Left $ flag ++ " " ++ s ++ ": not a positive number"

-- A cell: its name, its mode, the count that its table's figures are per, the
-- calls of its row and the index of its kind among them.  The call is made anew
-- where it is measured, so that the list of the cells holds no call's input.
data Cell = Cell String Mode Int (Form -> [Maybe Call]) Int

cellName :: Cell -> String
cellName (Cell nm _ _ _ _) = nm

-- The cells of the selection that the options keep and the output file does not
-- have, each with its N if tables are given.  Then whether the selection lists
-- cells but the options keep none, the names it lists that no cell has, and
-- the names of the cells kept to which the tables give no time.  filed has the
-- names in the file of --cells file:PATH.
--
-- Every list of cells is local and built anew at each call, because full
-- laziness is off in this module.  So none of them, nor the tables, stays live
-- while the cells are measured.  As a list of strings, the names of all cells
-- took some 30 MB, which each major collection inside a batch copied.
{-# NOINLINE select #-}
select :: Options -> Selection -> [String] -> S.Set String
       -> Maybe (Table, Table) -> IO (Packed, Bool, [String], [String])
select o sel filed have tables = do
  todo <- packed [ (c, n) | (c, Just n) <- withN ]
  _ <- evaluate (length missing + length untimed)
  let !none = null kept && not (null listed)
  return (todo, none, missing, untimed)
 where
  remaining = [ c | c <- sharded, not (S.member (cellName c) have) ]
  withN = case tables of
    Nothing -> [ (c, Just 0) | c <- remaining ]
    Just ts -> [ (c, tableCalls ts c) | c <- remaining ]
  untimed = [ cellName c | (c, n) <- withN, isNothing n ]
  -- Every cell that has a time in the benchmark's tables: those of the forced
  -- table, then those of the summed one, in their order.
  catalogue =
    [ Cell (prefix ++ row ++ "/" ++ kind) mode per cells k
    | (prefix, mode) <- [("", Forced), ("summed:", Summing)]
    , (row, per, cells) <- Rows.rows
    , (k, kind, Just _) <- zip3 [0 ..] Rows.kinds (cells Viewed) ]
  byName = M.fromList [ (cellName c, c) | c <- catalogue ]
  named nms = ( [ c | nm <- nms, Just c <- [M.lookup nm byName] ]
              , [ nm | nm <- nms, not (M.member nm byName) ] )
  (listed, missing) = case sel of
    Full -> (catalogue, [])
    File _ -> named filed
  kept = [ c | c@(Cell nm mode _ _ _) <- listed
             , case mode of
                 Forced -> optForced o || not (optSummed o)
                 Summing -> optSummed o || not (optForced o)
             , null (optPatterns o) || any (`isInfixOf` nm) (optPatterns o) ]
  sharded = case optShard o of
    Nothing -> kept
    Just (i, k) -> [ c | (j, c) <- zip [0 :: Int ..] kept, j `mod` k == i ]

-- | Run the cells, given every argument.  The exit is 2 if an option, a table,
-- the file of names, the file of --out or a listed name is wrong, if cells are
-- listed but the options keep none of them, if the CPU could not be taken, if a
-- cell kept has no time in the tables or if a cell was not counted.
cellsMain :: [String] -> IO ExitCode
cellsMain args = case options defaults args of
  Left e -> failed e
  Right o -> case optCells o of
    Nothing -> failed "--cells full or file:PATH selects the cells"
    Just _ | isJust (optIters o) && not (optCount o) ->
             failed "--iters, given --cells, is the count of --count"
           | isJust (optIters o) && isJust (optTables o) ->
             failed "--iters and --tables each give N: one of them"
           | isJust (optTables o) && not (optCount o || optList o) ->
             failed "--tables sizes the counts of --count"
           | "--reps" `elem` args && not (optCount o) ->
             failed "--reps repeats the counts of --count"
    Just sel -> do
      got <- traverse readTables (optTables o)
      filed <- case sel of
        File path -> readNames path
        _ -> return (Right [])
      pinned <- maybe (return (Right ())) Counter.pin (optCpu o)
      begun <- case optOut o of
        Just f | not (optList o) -> ofMode (optCount o) f
        _ -> return (Right ())
      case (sequence got, filed, pinned, begun) of
        (Left e, _, _, _) -> failed $ "--tables: " ++ e
        (_, Left e, _, _) -> failed $ "--cells file:" ++ e
        (_, _, Left e, _) -> failed $ "--cpu: " ++ e
        (_, _, _, Left e) -> failed $ "--out: " ++ e
        (Right tables, Right names, Right (), Right ()) -> do
          have <- case optOut o of
            Just f | not (optList o) -> written f
            _ -> return S.empty
          (cells, none, missing, untimed) <- select o sel names have tables
          when none $ hPutStrLn stderr "no cell selected"
          forM_ missing $ \ nm -> hPutStrLn stderr $ "no cell " ++ nm
          forM_ untimed $ \ nm ->
            hPutStrLn stderr $ "no time of " ++ nm ++ " in the tables"
          ok <- if optList o
                then do
                  forM_ (unpacked cells) $ \ (c, n) ->
                    putStrLn $ cellName c
                               ++ if isJust tables then '\t' : show n else ""
                  return True
                else run o cells
          return $ if ok && not none && null missing && null untimed
                   then ExitSuccess else ExitFailure 2
 where
  failed e = hPutStrLn stderr e >> return (ExitFailure 2)

-- The names in the file, one a line, or why they cannot be used: the file
-- cannot be read, or it gives a name twice, which would be counted twice.
readNames :: FilePath -> IO (Either String [String])
readNames path = do
  got <- try (readFile' path)
  return $ case got of
    Left e -> Left $ show (e :: IOException)
    Right text ->
      let names = lines text
          times = M.fromListWith (+) [ (nm, 1 :: Int) | nm <- names ]
          twice = M.keys (M.filter (> 1) times)
      in if null twice then Right names
         else Left $ path ++ " gives twice " ++ unwords twice

-- Measure or count the cells, writing each line as its cell ends.  The result
-- is whether every cell was counted.
run :: Options -> Packed -> IO Bool
run o cells =
  withOutput (optOut o) $ \ out ->
    if optCount o then countCells o out cells
    else timeCells out cells >> return True

-- The cells to measure, their names packed into one unboxed string, with the
-- end of each, and the N of each from the tables, or 0 if none are given.  So
-- little more than the closures of their calls is live while they are measured.
data Packed = Packed (VU.Vector Char) (VU.Vector Int) (V.Vector Cell)
                     (VU.Vector Int)

packed :: [(Cell, Int)] -> IO Packed
packed cells = do
  let names = VU.fromList (concatMap (cellName . fst) cells)
      ends = VU.fromList (scanl1 (+) (map (length . cellName . fst) cells))
      nameless = V.fromList [ Cell "" mode per cs k
                            | (Cell _ mode per cs k, _) <- cells ]
      ns = VU.fromList (map snd cells)
  _ <- evaluate (VU.length names + VU.length ends + V.length nameless
                 + VU.length ns)
  return $! Packed names ends nameless ns

-- The cells with their names, and the N of each from the tables.
unpacked :: Packed -> [(Cell, Int)]
unpacked (Packed names ends nameless ns) =
  [ (Cell (VU.toList (VU.slice start (end - start) names)) mode per cs k, n)
  | (i, Cell _ mode per cs k) <- zip [0 ..] (V.toList nameless)
  , let end = ends VU.! i
        start = if i == 0 then 0 else ends VU.! (i - 1)
        n = ns VU.! i ]

-- Whether the run's lines may be added to the file, or why not: it has lines of
-- the other mode, whose cells 'written' would take to be measured.
ofMode :: Bool -> FilePath -> IO (Either String ())
ofMode counting f = do
  got <- try (readFile' f) :: IO (Either IOException String)
  return $ case got of
    Right s | any ((== other) . length . splitTabs) (complete s) ->
      Left $ f ++ " has lines of " ++ if counting then "times" else "counts"
    _ -> Right ()
  where other = if counting then 3 else 4

-- The names of the cells in the file's complete lines, or none if there is
-- no file.  A line of status 2, whose cell was not counted, is left out and
-- removed from the file, so that the cell is counted again.  A last line that a
-- stopped run left unfinished is removed too, as a later run would take it for
-- a complete one.
written :: FilePath -> IO (S.Set String)
written f = do
  got <- try (readFile f)
  case got :: Either IOException String of
    Left _ -> return S.empty
    Right s -> do
      let ls = complete s
          kept = [ l | l <- ls, case splitTabs l of
                                  [_, _, "2", _] -> False
                                  _ -> True ]
      when (unterminated s || length kept < length ls) $ do
        writeFile (f ++ ".tmp") (unlines kept)
        renameFile (f ++ ".tmp") f
      return $! S.fromList
        [ nm | l <- kept, let fs = splitTabs l, length fs `elem` [3, 4]
             , nm : _ <- [fs] ]

-- Whether the file's text ends in a line a stopped run left unfinished.
unterminated :: String -> Bool
unterminated s = not (null s) && last s /= '\n'

-- Lines appended to the file, whose lines 'written' has left complete, or to
-- the standard output, each as it ends.
withOutput :: Maybe FilePath -> ((String -> IO ()) -> IO a) -> IO a
withOutput Nothing act = do
  hSetBuffering stdout LineBuffering
  act putStrLn
withOutput (Just f) act = withFile f AppendMode $ \ h -> do
  hSetBuffering h LineBuffering
  act (hPutStrLn h)

-- The call of the cell, made anew.
callOf :: Cell -> Call
callOf (Cell nm _ _ cells k) = case drop k (cells Viewed) of
  Just c : _ -> c
  _ -> error $ "no call of " ++ nm

-- Each cell timed as its table entry is, its nanoseconds and bytes in its
-- table's units.
timeCells :: (String -> IO ()) -> Packed -> IO ()
timeCells out cells = forM_ (map fst (unpacked cells)) $
                      \ c@(Cell nm mode per _ _) -> do
  (t, a) <- measure mode Nothing (callOf c)
  out $ printf "%s\t%.2f\t%.2f" nm (t / fromIntegral per)
                (fromIntegral a / fromIntegral per :: Double)

-- The N of a cell whose call takes the given nanoseconds: about 20 ms of calls,
-- with a call taken as at least 100 ns, so from 10 to 200000 calls.
callsFor :: Double -> Int
callsFor ns = max 10 (truncate (2e7 / max ns 100))

-- The N of a cell timed at the nanoseconds given, a call's, the time read
-- as its table prints it.
sized :: Int -> Double -> Int
sized per t =
  callsFor (read (printf "%.2f" (t / fromIntegral per)) * fromIntegral per)

-- A table the benchmark printed, each row's six figures by the row's name.
type Table = M.Map String [String]

-- The two tables of --tables, the forced and the summed one.
readTables :: (FilePath, FilePath) -> IO (Either String (Table, Table))
readTables fg = fmap (bimap M.fromList M.fromList) <$> tableRows fg

-- The rows of a forced and a summed table that the benchmark printed, each as
-- its name and six figures, in the order of its table.  A row is a line of
-- seven fields, with a slash in the first.
tableRows :: (FilePath, FilePath)
          -> IO (Either String ([(String, [String])], [(String, [String])]))
tableRows (f, g) = do
  got <- try ((,) <$> readFile' f <*> readFile' g)
  return $ case got of
    Left e -> Left $ show (e :: IOException)
    Right (tf, tg) -> (,) <$> table f tf <*> table g tg
 where
  table path text =
    case [ (row, fs) | l <- lines text, row : fs <- [words l]
                     , length fs == 6, '/' `elem` row ] of
      [] -> Left (path ++ " has no table row")
      rows -> Right rows

-- The N of a cell by its time in the table of its mode, or Nothing if the table
-- has no number there.
tableCalls :: (Table, Table) -> Cell -> Maybe Int
tableCalls (forced, summed) (Cell nm mode per _ k) = do
  figures <- M.lookup row (case mode of Forced -> forced; Summing -> summed)
  t <- readMaybe =<< case drop k figures of
         f : _ -> Just f
         [] -> Nothing
  return $! callsFor (t * fromIntegral per)
 where
  bare = case mode of
    Forced -> nm
    Summing -> drop (length "summed:") nm
  row = reverse (drop 1 (dropWhile (/= '/') (reverse bare)))

-- Count each cell at N and 2N calls, R times, and write a line of its name, the
-- instructions a call, the status, which Specialisation's header describes, and
-- the bytes a call.  The result is whether every cell was counted.
countCells :: Options -> (String -> IO ()) -> Packed -> IO Bool
countCells o out cells = do
  counter <- Counter.open
  case counter of
    Left e -> hPutStrLn stderr $ "--count: " ++ e ++ ", so bytes alone"
    Right _ -> return ()
  foldM (\ !ok (c@(Cell nm mode per _ _), given) -> do
    let x = callOf c
        -- A batch counted at k calls.  k is forced before the counter starts,
        -- because the sizing of N would otherwise be counted with the first
        -- batch.  The counter covers only the calls, after the major collection
        -- that measure makes to count the bytes.  That collection copies
        -- whatever earlier cells left live.  When it was counted, its cost
        -- moved by hundreds of thousands of instructions from batch to batch.
        once !k = do
          i <- case counter of
            Right ctr -> do
              got <- newIORef Nothing
              let around b = Counter.counted ctr (void b) >>= writeIORef got
                             >> return 0
              _ <- measureAround around mode (Just k) x
              readIORef got
            Left _ -> void (measure mode (Just k) x) >> return Nothing
          a <- getAllocationCounter
          return (i, maxBound - a)
    !n <- case optIters o of
      Just k -> return k
      Nothing | given > 0 -> return given
              | otherwise -> sized per . fst <$> measure mode Nothing x
    runs <- forM [0 .. optReps o - 1] $ \ r ->
      if even r then (,) <$> once n <*> once (2 * n)
      else flip (,) <$> once (2 * n) <*> once n
    let perCall :: Integer -> Integer -> Double
        perCall c1 c2 = fromIntegral (c2 - c1) / fromIntegral n
        lowest f = toInteger (minimum (map f runs))
        bytes = perCall (lowest (snd . fst)) (lowest (snd . snd))
        counts = mapM (\ ((i1, _), (i2, _)) -> (,) <$> i1 <*> i2) runs
        ins = case counts of
          Just is ->
            let lo f = toInteger (minimum (map f is))
                diffs = [ perCall (toInteger c1) (toInteger c2)
                        | (c1, c2) <- is ]
                v = perCall (lo fst) (lo snd)
            in Just (v, maximum diffs - minimum diffs > 0.01 * abs v)
          Nothing -> Nothing
        figure v = if v < 0 then "-" else fixed 1 v
        status = case ins of
          Just (v, wide) | v >= 0 -> if wide then "1" else "0"
          _ -> "2"
    out $ nm ++ "\t" ++ maybe "-" (figure . fst) ins ++ "\t" ++ status ++ "\t"
          ++ figure bytes
    unless (status == "0") $ hPutStrLn stderr $ nm ++ ": status " ++ status
    return $! ok && status /= "2") True (unpacked cells)

-- | Print the names of the cells whose bytes differ between two builds' tables,
-- given the forced and the summed one of each.  The exit is 2 if a table cannot
-- be read or if the tables of the two builds list different rows.
compareBytes :: (FilePath, FilePath) -> (FilePath, FilePath) -> IO ExitCode
compareBytes a b = do
  got <- (,) <$> tableRows a <*> tableRows b
  case got of
    (Left e, _) -> failed e
    (_, Left e) -> failed e
    (Right (fa, sa), Right (fb, sb))
      | names fa /= names fb || names sa /= names sb ->
          failed "the two builds' tables list different rows"
      | otherwise -> do
          putStr $ unlines $ moved "" fa fb ++ moved "summed:" sa sb
          return ExitSuccess
 where
  failed e = do
    hPutStrLn stderr $ "--compare-bytes: " ++ e
    return $ ExitFailure 2
  names = S.fromList . map fst
  moved prefix xs ys =
    let bytesB = M.fromList [ (row, drop 3 fs) | (row, fs) <- ys ]
    in [ prefix ++ row ++ "/" ++ kind
       | (row, fs) <- xs
       , (kind, x, y) <- zip3 Rows.kinds (drop 3 fs) (bytesB M.! row)
       , x /= "-", y /= x ]

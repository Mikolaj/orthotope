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

-- Compares two output files of the specialisation benchmark's cells.  It prints
-- how many cells have a figure other than 0 in both files, and of these, how
-- many are worse by 0.2% and by 1%, with the worst, and how many are better by
-- 0.2%, with their median ratio and the best.  It also prints how many cells
-- are up from 0, with the highest, and how many others have no figure or 0 in
-- each file.  The same follows for the bytes a call, if either file has any.
module Compare (compareFiles, complete, fixed, splitTabs) where

import Control.Exception (IOException, try)
import Control.Monad (mfilter, when)
import Data.List (nub, sort, sortBy)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import Data.Ord (Down (..), comparing)
import Numeric (floatToDigits)
import System.Exit (ExitCode (..))
import System.IO (hPrint, hPutStrLn, readFile', stderr)
import Text.Read (readMaybe)

-- | Compare file B with file A, each given by its path.  The count limits two
-- lists: the worst cells among those worse by 0.2%, and the highest of those
-- up from 0.  The exit is 2 if a file cannot be read or has complete lines
-- but none of a cell, if a figure is no number or if the files mix times and
-- counts.
compareFiles :: FilePath -> FilePath -> Int -> IO ExitCode
compareFiles a b k = do
  got <- try ((,) <$> readFile' a <*> readFile' b)
  case got of
    Left e -> do
      hPrint stderr (e :: IOException)
      return $ ExitFailure 2
    Right (ta, tb) | f : _ <- [ f | (f, t) <- [(a, ta), (b, tb)]
                                  , not (null (complete t)), null (modes t) ]
                   -> do
      hPutStrLn stderr $ "no line of a cell in " ++ f
      return $ ExitFailure 2
    Right (ta, tb) | length (nub (modes ta ++ modes tb)) > 1 -> do
      hPutStrLn stderr $ "times and counts mixed in " ++ a ++ " and " ++ b
      return $ ExitFailure 2
    Right (ta, tb) ->
      case (,,,) <$> load id ta <*> load id tb
                 <*> load reverse ta <*> load reverse tb of
        Left bad -> do
          hPutStrLn stderr $
            "could not convert string to float: '" ++ bad ++ "'"
          return $ ExitFailure 2
        Right (ca, cb, aa, ab) -> do
          putStr $ unlines $ compareCounts a b ca cb k "cells measured"
          let allocating = any (maybe False (/= 0)) . M.elems
          when (allocating aa || allocating ab) $ putStr $ unlines $
            compareCounts a b aa ab k "cells allocating, bytes a call,"
          return ExitSuccess

-- The figure of each cell, or Nothing for a cell whose figure is - or absent.
-- If a figure is no number, the result is Left with that field.  Lines of three
-- or four fields are read, and the last line of a cell counts.  The given
-- function orders the fields after the name so that the figure is first: id for
-- the time or the count, and reverse for the bytes, which are last.
load :: ([String] -> [String]) -> String
     -> Either String (M.Map String (Maybe Double))
load order text = M.fromList <$> mapM figure
  [ fs | l <- complete text, let fs = splitTabs l, length fs `elem` [3, 4] ]
 where
  figure [] = Left ""
  figure (c : fs) = case order fs of
    "-" : _ -> Right (c, Nothing)
    [] -> Right (c, Nothing)
    v : _ -> case readMaybe v of
      Just x -> Right (c, Just x)
      Nothing -> Left v

-- | The text's lines but a last one that a stopped run left unfinished.
complete :: String -> [String]
complete s | null s || last s == '\n' = lines s
           | otherwise = init (lines s)

-- The numbers of fields in the text's lines of cells: three for a time and four
-- for a count.
modes :: String -> [Int]
modes text = nub [ n | l <- complete text, let n = length (splitTabs l)
                     , n `elem` [3, 4] ]

splitTabs :: String -> [String]
splitTabs s = case break (== '\t') s of
  (f, _ : rest) -> f : splitTabs rest
  (f, []) -> [f]

-- The lines of the comparison.  A cell with a figure other than 0 in both files
-- is compared by the ratio of the two.  One that goes from 0 to something is
-- listed with its figure in B.  Any other, also one that falls to 0, is counted
-- under each file where its figure is absent or 0.
compareCounts :: String -> String -> M.Map String (Maybe Double)
              -> M.Map String (Maybe Double) -> Int -> String -> [String]
compareCounts a b ca cb k what =
  [ a ++ " to " ++ b ++ ": " ++ what ++ " in both " ++ show (M.size both)
    ++ " of " ++ show (M.size (M.union ca cb))
  , "  worse by 0.2%: " ++ show (length worse) ++ ", by 1%: "
    ++ show (length [ () | (r, _) <- worse, r - 1 >= bar - 1e-12 ]) ]
  ++ [ "    " ++ fixed 4 r ++ "  " ++ c ++ "  " ++ repr (value ca c) ++ " "
       ++ repr (value cb c)
     | (r, c) <- take k worse ]
  ++ [ "  up from 0: " ++ show (length risen) | not (null risen) ]
  ++ [ "    " ++ repr y ++ "  " ++ c | (y, c) <- take k risen ]
  ++ (case better of
        (r0, c0) : _ ->
          [ "  better by 0.2%: " ++ show (length better) ++ ", median ratio "
            ++ fixed 4 (median (map fst better)) ++ ", best " ++ fixed 4 r0
            ++ " (" ++ c0 ++ ")" ]
        [] -> ["  better by 0.2%: 0"])
  ++ [ "  no count under " ++ lab ++ ": " ++ show (length miss)
       ++ ", the first " ++ m
     | (lab, mine) <- [(a, ca), (b, cb)]
     , let miss = [ c | c <- M.keys (M.difference (M.union ca cb) up)
                      , maybe True (== 0) (M.findWithDefault Nothing c mine) ]
     , m : _ <- [miss] ]
 where
  move = 0.002
  bar = 0.01
  nonzero = M.mapMaybe (mfilter (/= 0))
  both = M.intersectionWith (flip (/)) (nonzero ca) (nonzero cb)
  worse = sortBy (comparing Down)
            [ (r, c) | (c, r) <- M.toList both, r - 1 >= move - 1e-12 ]
  better = sort [ (r, c) | (c, r) <- M.toList both, 1 - r >= move - 1e-12 ]
  up = M.intersection (M.filter (> 0) (M.mapMaybe id cb))
                      (M.filter (== Just 0) ca)
  risen = sortBy (comparing Down) [ (y, c) | (c, y) <- M.toList up ]
  value m c = fromMaybe 0 (M.findWithDefault Nothing c m)

median :: [Double] -> Double
median xs =
  let ys = sort xs
      l = length ys
  in if odd l then ys !! (l `div` 2)
     else (ys !! (l `div` 2 - 1) + ys !! (l `div` 2)) / 2

-- | The number with the given count of decimals, rounded from its exact binary
-- value, a tie to even.  A negative number that rounds to 0 keeps its sign.
fixed :: Int -> Double -> String
fixed d x =
  (if x < 0 || isNegativeZero x then "-" else "")
  ++ show q ++ (if d > 0 then '.' : pad (show r) else "")
 where
  m = round (abs (toRational x) * 10 ^ d) :: Integer
  (q, r) = m `quotRem` (10 ^ d)
  pad s = replicate (d - length s) '0' ++ s

-- A figure in the shortest digits that read back as it, in positional notation
-- where its exponent is from -4 to 15, else in scientific notation.
repr :: Double -> String
repr x
  | isNaN x = "nan"
  | isInfinite x = if x > 0 then "inf" else "-inf"
  | x < 0 || isNegativeZero x = '-' : repr (negate x)
  | x == 0 = "0.0"
  | e - 1 >= -4 && e - 1 < 16 = positional
  | otherwise = scientific
 where
  (ds, e) = floatToDigits 10 x
  digits = concatMap show ds
  positional
    | e <= 0 = "0." ++ replicate (negate e) '0' ++ digits
    | length digits <= e = digits ++ replicate (e - length digits) '0' ++ ".0"
    | otherwise = take e digits ++ "." ++ drop e digits
  scientific =
    take 1 digits ++ (if length digits > 1 then '.' : drop 1 digits else "")
    ++ "e" ++ (if e - 1 < 0 then "-" else "+")
    ++ pad2 (show (abs (e - 1)))
  pad2 s = replicate (2 - length s) '0' ++ s

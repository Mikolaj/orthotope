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

-- The rows of the specialisation benchmark, each a call of an operation at
-- the vector kinds that have it.  The benchmark times them, and BenchRowsTest
-- checks them at the small and the empty size.
module Rows (rows, kinds) where

import Data.List (find)
import Data.Maybe (isJust)

import Call (Call(..), Form(..), View(..), n, viewName, views)
import qualified OpsDynamic as D
import qualified OpsRanked as R
import qualified OpsShaped as S

-- | The name of each row: the family, the operation, the size and the view.
-- The count that its figures are per: the elements of the view at the large
-- size, and one call at the others.  Its call at each vector kind, boxed,
-- Storable and Unboxed, if the kind has the operation, on the view in the given
-- form.
--
-- A call that depends on the form or the view is made anew at each application,
-- so that what holds the rows does not hold its input.  If an input depends on
-- neither, GHC floats it out as a constant, which the run keeps.  On GHC HEAD
-- 10.1.20261019 (2026-10-23) that is so for fromList's large list.
rows :: [(String, Int, Form -> [Maybe Call])]
rows =
  [ (row, per, cells)
  | (family, sizes) <- families
  , name <- merged [ [ nm | Call nm _ _ _ _ <- ops Viewed Strided ]
                   | (_, _, kindOps) <- sizes, ops <- kindOps ]
  , (size, per, kindOps) <- sizes
  , let once = or [ o | ops <- kindOps
                      , Call nm _ _ _ o <- ops Viewed Strided, nm == name ]
  , view <- if once then [Strided]
            else if size == "empty" then filter (/= Window) views
            else views
  , let row = family ++ "/" ++ name ++ "/" ++ size ++ "/" ++ viewName view
        cells form = map (\ ops -> callNamed name (ops form view)) kindOps
  , any isJust (cells Viewed) ]
 where
  families =
    [ ("Dynamic", [ ("large", n, [D.opsBLarge, D.opsSLarge, D.opsULarge])
                  , ("small", 1, [D.opsBSmall, D.opsSSmall, D.opsUSmall])
                  , ("empty", 1, [D.opsBEmpty, D.opsSEmpty, D.opsUEmpty]) ])
    , ("Ranked", [ ("large", n, [R.opsBLarge, R.opsSLarge, R.opsULarge])
                 , ("small", 1, [R.opsBSmall, R.opsSSmall, R.opsUSmall])
                 , ("empty", 1, [R.opsBEmpty, R.opsSEmpty, R.opsUEmpty]) ])
    , ("Shaped", [ ("large", n, [S.opsBLarge, S.opsSLarge, S.opsULarge])
                 , ("small", 1, [S.opsBSmall, S.opsSSmall, S.opsUSmall])
                 , ("empty", 1, [S.opsBEmpty, S.opsSEmpty, S.opsUEmpty]) ]) ]

-- | The vector kinds, in the order of a row's cells.
kinds :: [String]
kinds = ["boxed", "Storable", "Unboxed"]

-- The names of the lists, in the order of each.  A name that no earlier list
-- has is placed before the name that follows it in its list, so that the call
-- of an arm that only one size has stays beside that of its operation.
merged :: [[String]] -> [String]
merged = foldl (\ acc names -> place acc Nothing (reverse names)) []
 where
  place acc _ [] = acc
  place acc next (nm : nms)
    | nm `elem` acc = place acc (Just nm) nms
    | otherwise = place (before next nm acc) (Just nm) nms
  before Nothing nm acc = acc ++ [nm]
  before (Just s) nm acc = let (xs, ys) = break (== s) acc in xs ++ nm : ys

-- The call of the named operation, if the kind has it.
callNamed :: String -> [Call] -> Maybe Call
callNamed name = find (\ (Call m _ _ _ _) -> m == name)

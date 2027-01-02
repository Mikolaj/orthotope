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

{-# LANGUAGE MagicHash #-}
module DynamicTest(test) where

import Control.DeepSeq (rnf)
import Control.Exception (evaluate)
import Data.Array.Convert (convert, convertE)
import Data.Array.Dynamic
import qualified Data.Array.DynamicG as G
import qualified Data.Array.DynamicS as DS
import qualified Data.Array.DynamicU as DU
import qualified Data.Array.Internal as I
import qualified Data.Array.Internal.Dynamic as DI
import qualified Data.Array.Internal.DynamicG as DG
import Data.IORef (IORef, mkWeakIORef, newIORef)
import Data.List (nub, sort)
import qualified Data.Vector as V
import qualified Data.Vector.Storable as VS
import qualified Data.Vector.Unboxed as VU
import Data.Word (Word8)
import GHC.Exts (isTrue#, reallyUnsafePtrEquality#)
import System.Mem.Weak (Weak)
import Test.Framework (Test, testGroup)
import Test.Framework.Providers.HUnit (testCase)
import Test.HUnit (assertEqual)
import Test.QuickCheck (Property, choose, classify, conjoin, counterexample,
                        elements, forAll, property, vectorOf, (.&&.), (===))
import Text.Read (readMaybe)
import Views (Owns(..), View(..), assertCalledFrom, assertOrdAsG,
              assertThrowsIn, assertThrowsWith, assertWhnfThrowsIn, failsWith,
              genRawView, heldAfterGC, mkView, testPropertyN, valuesG)

-- An Eq whose == evaluates neither argument.
data L = L deriving Show

instance Eq L where
  _ == _ = True

-- A number whose 1 fails when evaluated, which tells an element stored
-- evaluated from one stored as a thunk.
newtype OneFails = OneFails Int

instance Num OneFails where
  fromInteger 1 = error "1 evaluated"
  fromInteger i = OneFails (fromInteger i)
  OneFails x + OneFails y = OneFails (x + y)
  OneFails x * OneFails y = OneFails (x * y)
  abs (OneFails x) = OneFails (abs x)
  signum (OneFails x) = OneFails (signum x)
  negate (OneFails x) = OneFails (negate x)

test :: Test
test = testGroup "Dynamic" $
  let a1, a2 :: Array Int
      a1 = fromList [2,3] [1..6]
      a2 = transpose [1,0] a1
      show_1 = assertEqual "1" "fromList [2,3] [1,2,3,4,5,6]" (show a1)
      show_2 = assertEqual "2" "fromList [3,2] [1,4,2,5,3,6]" (show a2)
      eq_1 = assertEqual "1" True (a1 == a1)
      -- == compares the shapes: the elements are alike however they are read.
      eq_3 = assertEqual "3" False
                             (fromList [2,3] (replicate 6 1)
                               == (fromList [3,2] (replicate 6 1) :: Array Int))
      -- == of the generic arrays, which == here uses, and compare tell any two
      -- shapes apart even if all elements are alike, stored one by one or once.
      eq_4 = assertEqual "4" []
               [ (sh, sh') | f <- [ones, once], sh <- shapes, sh' <- shapes
                           , let x = f sh
                                 y = f sh'
                           , (DI.unA x == DI.unA y, compare x y)
                             /= (sh == sh', compare sh sh') ]
        where ones, once :: ShapeL -> Array Int
              ones sh = fromList sh (replicate (product sh) 1)
              once sh = constant sh 1
              shapes = concatMap (mapM (const [0 .. 2]) . enumFromTo 1)
                                 [0 .. 4 :: Int]
      ord_1 = assertEqual "1" EQ (a1 `compare` a1)
      -- compare orders by the shapes first: the elements order the other way.
      ord_3 = assertEqual "3" LT
                              (compare (fromList [2,3] (replicate 6 2))
                                 (fromList [3,2] (replicate 6 1) :: Array Int))
      ord_4 = assertOrdAsG DI.unA (fromList [2])
      -- compare orders the shapes as lists do: by the first dimension that
      -- differs, and a shape before those that extend it.
      ord_5 = assertEqual "5" [LT, LT, GT]
                              [ compare (ones [2,3]) (ones [2,4])
                              , compare (ones [2]) (ones [2,1])
                              , compare (ones [2,1]) (ones [2]) ]
        where ones sh = fromList sh (replicate (product sh) 1) :: Array Int
      shapeL_1 = assertEqual "1" [2,3] (shapeL a1)
      shapeL_2 = assertEqual "2" [3,2] (shapeL a2)
      rank_1 = assertEqual "1" 2 (rank a1)
      rank_2 = assertEqual "2" 2 (rank a2)
      -- x <$ replaces every element by x, which it does not evaluate, and it
      -- forces the array.
      functor_1 = do
        assertEqual "view" (fromList [3,2] (replicate 6 'x')) ('x' <$ a2)
        assertEqual "empty" (fromList [0,3] "")
                    ('x' <$ (fromList [0,3] [] :: Array Int))
        assertEqual "lazy" () (((undefined :: Int) <$ a2) `seq` ())
        assertWhnfThrowsIn "forced" "reshape" (() <$ reshape [5] a1)
      -- Foldable's length and null.
      foldable_1 = assertEqual "1" (6, False, 0, True)
                                   (length a1, null a1, length e, null e)
        where e = (fromList [2,0] [] :: Array Int)
      -- So they take no time on a huge extent.
      foldable_2 = assertEqual "2" (maxBound, False) (length c, null c)
        where c = constant [maxBound] 0 :: Array Int
      index_1 = assertEqual "1" (fromList [3] [1,2,3]) (index a1 0)
      index_2 = assertEqual "2" (fromList [2] [1,4]) (index a2 0)
      index_3 = assertEqual "3" (fromList [] [4]) (a2 `index` 0 `index` 1)
      index_4 = assertThrowsWith "<0" "index: out of bounds (-1,[2,3])"
                                 (index a1 (-1))
      index_5 = assertThrowsIn ">" "index" (index a1 2)
      toList_1 = assertEqual "1" [1,2,3,4,5,6] (toList a1)
      toList_2 = assertEqual "2" [1,4,2,5,3,6] (toList a2)
      -- An empty broadcast lists at once, however long its dimensions before
      -- the empty one.
      toList_3 = do
        assertEqual "3" [] (toList (constant [10 ^ (12 :: Int), 0] (0 :: Int)))
        assertEqual "3" []
          (toList (mapA (+ 1) (constant [10 ^ (9 :: Int), 0, 10 ^ (9 :: Int)]
                                        (0 :: Int))))
      toVector_1 = assertEqual "1" (V.fromList [1,2,3,4,5,6]) (toVector a1)
      toVector_2 = assertEqual "2" (V.fromList [1,4,2,5,3,6]) (toVector a2)
      fromList_1 = assertThrowsIn "sh" "fromList" (fromList [] [1,2::Int])
      fromList_2 = assertThrowsIn "sh" "fromList" (fromList [4,5] [1,2::Int])
      -- A list longer than the shape fails, counted no further than one past
      -- it.
      fromList_3 = assertThrowsWith "3"
                                    "fromList: size mismatch ([3],more than 3)"
                                    (fromList [3] [1 :: Int ..])
      -- A list one element too short fails, and the error has its length.
      fromList_7 = assertThrowsWith "7" "fromList: size mismatch ([3],2)"
                                    (fromList [3] [1, 2 :: Int])
      fromVector_1 = assertEqual "1" a1 (fromVector [2,3] $ V.fromList [1..6])
      fromVector_2 = assertThrowsIn "2" "fromVector"
                                    (fromVector [2,3] $ V.fromList [1..5::Int])
      -- vFromListN keeps at most n elements, and all of a shorter list.
      vFromListN_1 = sequence_
        [ do let ys = take n xs
             assertEqual "list" ys (I.vFromListN n xs)
             assertEqual "boxed" (V.fromList ys) (I.vFromListN n xs)
             assertEqual "Storable" (VS.fromList ys) (I.vFromListN n xs)
             assertEqual "Unboxed" (VU.fromList ys) (I.vFromListN n xs)
        | n <- [-1 .. 4], xs <- [[], [1], [1, 2, 3 :: Int]] ]
      -- vFromListExactN takes only a list of n elements, and returns the length
      -- of a shorter one.
      vFromListExactN_1 = sequence_
        [ do let r = case compare (length xs) n of
                       LT -> Left $ I.TooShort (length xs)
                       EQ -> Right xs
                       GT -> Left I.TooLong
             assertEqual "list" r (I.vFromListExactN n xs)
             assertEqual "boxed" (V.fromList <$> r) (I.vFromListExactN n xs)
             assertEqual "Storable" (VS.fromList <$> r) (I.vFromListExactN n xs)
             assertEqual "Unboxed" (VU.fromList <$> r) (I.vFromListExactN n xs)
        | n <- [0 .. 4], xs <- [[], [1], [1, 2, 3 :: Int]] ]
      vSlice_1 = assertEqual "1" ([2,3], [])
                                 (I.vSlice 1 2 [1,2,3::Int],
                                  I.vSlice 3 0 [1,2,3::Int])
      vSlice_2 = mapM_ (\ (o, n) -> assertThrowsIn "2" "vSlice"
                                                   (I.vSlice o n [1,2,3::Int]))
                       [(2,5), (4,0), (-1,1), (0,-1)]
      normalize_1 = assertEqual "1" a1 (normalize a1)
      -- toVector of a row, of a dense array of shape [n,1] and of a slice of
      -- that one is a slice of the original vector.  normalize keeps it, as it
      -- keeps a normal array and one whose dimension of extent 1 has stride 0.
      -- force copies the row out of the vector, as it copies a normal array.
      normalize_2 = do
        assertEqual "index" True (shares row)
        assertEqual "normalize index" True (shares (normalize row))
        assertEqual "reshape index" True (shares row1)
        assertEqual "normalize reshape index" True (shares (normalize row1))
        assertEqual "reshape reshape" True (shares col)
        assertEqual "slice reshape reshape" True
          (shares (slice [(1000,2000)] col))
        assertEqual "normalize" True (shares (normalize big))
        assertEqual "normalize reshape reshape" True (shares (normalize col))
        assertEqual "force index" False (shares (force row))
        assertEqual "force reshape index" False (shares (force row1))
        assertEqual "force" False (shares (force big))
        where big = fromList [4,1000] [1..4000] :: Array Int
              row = index big 1
              row1 = reshape [1,1000] row
              col = reshape [4000,1] (reshape [4000] big)
              shares a = sameStorage (toVector a) (toVector big)
      -- An empty view whose stride wrapped to 0, which is also the stride of a
      -- dense view of its shape.  Its offset lies past the end of its vector.
      normalize_3 = assertEqual "3" [e, e] [normalize v, force v]
        where v = stride [2^(62 :: Int)] (slice [(4,0), (4,0)] a4x4)
              a4x4 = fromList [4,4] [0 .. 15] :: Array Int
              e = fromList [0,0] []
      -- force of a view that skips elements copies the elements it reads, and
      -- not thunks of the reads.  With the elements unforced, nothing holds the
      -- first element of the source, which is outside the view, while the view
      -- does hold it, by its vector.
      force_1 = do
        held <- mapM (heldAfterGC . make) [force, id]
        assertEqual "the first source element held, after force and by the view"
                    [False, True] held
        where
          -- NOINLINE, so that what make allocates stays reachable only
          -- through what it returns.
          {-# NOINLINE make #-}
          make :: (Array (IORef Int) -> Array (IORef Int))
               -> IO (Array (IORef Int), Weak (IORef Int))
          make op = do
            r0 <- newIORef 0
            r1 <- newIORef 1
            w <- mkWeakIORef r0 (return ())
            b <- evaluate (op (index (transpose [1, 0]
                                        (fromList [2, 2] [r0, r1, r1, r1])) 1))
            return (b, w)
      reshape_1 = assertEqual "1" (fromList [6] [1..6]) (reshape [6] a1)
      reshape_2 = assertEqual "2" (fromList [1,2,3,1] [1,4,2,5,3,6])
                                  (reshape [1,2,3,1] a2)
      -- reshape to a shape of another size fails.
      reshape_3 = assertThrowsWith "3" "reshape: size mismatch ([5],[2,3])"
                    (reshape [5] (fromList [2, 3] [1 .. 6 :: Int]))
      a3, a4 :: Array Int
      a3 = fromList [1] [5]
      a4 = fromList [] [5]
      stretch_1 = assertEqual "1" (fromList [3] [5,5,5]) (stretch [3] a3)
      stretch_2 = assertEqual "2" (fromList [2,2,3,2] [1,1,2,2,3,3,4,4,5,5,6,6,1,1,2,2,3,3,4,4,5,5,6,6])
                                  (stretch [2,2,3,2] $ reshape [1,2,3,1] a1)
      stretch_3 = assertThrowsIn "3" "stretch" (stretch [1,2] a3)
      stretch_4 = assertThrowsIn "4" "stretch" (stretch [4,3] a1)
      -- An axis of extent 0 does not stretch.
      stretch_5 = assertThrowsIn "5" "stretch"
                                 (stretch [3] (fromList [0] [] :: Array Int))
      stretchOuter_1 =
        assertThrowsWith "1"
          "stretchOuter: needs outermost dimension of size 1 [2,3]"
          (stretchOuter 3 a1)
      scalar_1 = assertEqual "1" a4 (scalar 5)
      unScalar_1 = assertEqual "1" 5 (unScalar a4)
      unScalar_2 = assertThrowsIn "2" "unScalar" (unScalar a3)
      constant_1 = assertEqual "1" (fromList [2,3] [1,1,1,1,1,1]) (constant [2,3] (1::Int))
      -- An n below 0 gives vGenerate no elements, at every instance.
      generate_1 = assertEqual "1" (0, 0, 0, 0)
                     ( V.length (I.vGenerate (-1) id :: V.Vector Int)
                     , VS.length (I.vGenerate (-1) id :: VS.Vector Int)
                     , VU.length (I.vGenerate (-1) id :: VU.Vector Int)
                     , length (I.vGenerate (-1) id :: [Int]) )
      iota_1 = assertEqual "1" (map fromIntegral [0..299::Int])
                               (toList (iota 300 :: Array Word8))
      -- iota stores its elements evaluated, so evaluating the array
      -- evaluates its 1.
      iota_2 = assertWhnfThrowsIn "2" "1 evaluated" (iota 3 :: Array OneFails)
      -- So does vGenerate', which iota calls, at vector's DoNotUnboxLazy, whose
      -- write stores an element as it is.
      iota_3 = assertWhnfThrowsIn "3" "1 evaluated"
                                  (I.vGenerate' 3 g
                                     :: VU.Vector (VU.DoNotUnboxLazy Int))
        where g i =
                VU.DoNotUnboxLazy (if i == 1 then error "1 evaluated" else i)
      -- An n below 0 gives vGenerate' no elements, at every instance.
      iota_4 = assertEqual "4" (0, 0, 0, 0)
                 ( V.length (I.vGenerate' (-1) id :: V.Vector Int)
                 , VS.length (I.vGenerate' (-1) id :: VS.Vector Int)
                 , VU.length (I.vGenerate' (-1) id :: VU.Vector Int)
                 , length (I.vGenerate' (-1) id :: [Int]) )
      -- At a list, too, vGenerate' evaluates each element.
      iota_5 = assertWhnfThrowsIn "5" "1 evaluated"
                                  (length (I.vGenerate' 3 g :: [Int]))
        where g i = if i == 1 then error "1 evaluated" else i
      broadcast_1 = assertEqual "1" [1,1,2,2,3,3]
                                    (toList (broadcast [0] [3,2] (index a1 0)))
      broadcast_2 = assertEqual "2" [7,7,7,7,7,7]
                                    (toList (broadcast [1] [2,3]
                                               (constant [3] (7 :: Int))))
      broadcast_3 = assertEqual "3" [1,2,3,1,2,3]
                                    (toList (broadcast [1] [2,3]
                                               (fromList [3] [1,2,3 :: Int])))
      -- No array has a negative extent.
      badShape_1 = mapM_ (\ (f, a) -> assertThrowsIn f f a)
        [ ("fromList", fromList [-2,-3] [1..6])
        , ("fromVector", fromVector [-2,-3] (V.fromList [1..6]))
        , ("reshape", reshape [-2,-3] a1)
        , ("stretch", stretch [-1,3] (reshape [1,3] (index a1 0)))
        , ("stretchOuter", stretchOuter (-1) (reshape [1,3] (index a1 0)))
        , ("broadcast", broadcast [1] [-1,3] (index a1 0))
        , ("slice", slice [(1,-1)] a1)
        , ("window", window [-1] a1)
        , ("pad", pad [(-1,0)] 0 a1)
        , ("generate", generate [-1] (const 0))
        , ("iterateN", iterateN (-1) id 0)
        , ("iota", iota (-1)) ]
      badShape_2 = assertEqual "read" Nothing
                     (readMaybe "fromList [-2,-3] [1,2,3,4,5,6]"
                        :: Maybe (Array Int))
      -- Nor more elements than an Int counts.
      badShape_3 = do
        mapM_ (\ (f, a) -> assertThrowsIn f f a)
          [ ("fromList", fromList [4, h] [] :: Array Int)
          , ("fromVector", fromVector [4, h] V.empty)
          , ("reshape", reshape [4, h] (fromList [0] []))
          , ("constant", constant [4, h] 1)
          , ("generate", generate [4, h] (const 0))
          , ("stretch", stretch [4, h + 1]
                                (reshape [4,1] (fromList [4] [1..4])))
          , ("stretchOuter", stretchOuter h
                                          (reshape [1,4] (fromList [4] [1..4])))
          , ("broadcast", broadcast [1] [4, h] (constant [h] 0))
          , ("pad", pad [(h, 0)] 0 (fromList [4,4] [1..16]))
          , ("window", window [4] (stretch [h] (fromList [1] [1]))) ]
        assertEqual "read" Nothing
          (readMaybe ("fromList " ++ show [4, h] ++ " []") :: Maybe (Array Int))
        where h = maxBound `quot` 2 + 1
      -- Nor does a result of several arrays, each of which has fewer: the error
      -- names the operation.
      badShape_4 = mapM_ (\ (f, a) -> assertThrowsIn f f a)
        [ ("append", append c c)
        , ("concatOuter", concatOuter [c, c])
        , ("ravel", ravel (fromList [2] [c, c]))
        , ("rerank", rerank 1 (\ _ -> c) one2)
        , ("rerank2", rerank2 1 (\ _ _ -> c) one2 one2) ]
        where c = constant [2 ^ (61 :: Int), 3] (0 :: Int)
              one2 = fromList [2] [1, 2 :: Int]
      -- A size past maxBound fails if no later extent is 0, and passes if one
      -- is.
      badShape_5 = do
        assertEqual "1" [4611686018427387904, 4, 0]
          (shapeL (fromList [4611686018427387904, 4, 0] [] :: Array Int))
        assertThrowsIn "2" "fromList"
                       (fromList [4611686018427387904, 4, 3] [] :: Array Int)
      mapA_1 = assertEqual "1" (fromList [2,3] [2..7]) (mapA succ a1)
      mapA_2 = assertEqual "2" (fromList [3,2] [2,5,3,6,4,7]) (mapA succ a2)
      -- mapA maps only the part of the vector that a view reads.  It maps
      -- a broadcast of a view that skips elements without its broadcast
      -- dimensions.
      mapA_3 = assertEqual "3" [100, 100, 2]
                 [ vlen (mapA (+ 1)
                          (stretch [1000,100] (reshape [1,100] (index m 3))))
                 , vlen (mapA (+ 1) (window [50] (iota 100 :: Array Int)))
                 , vlen (mapA (+ 1)
                          (broadcast [1] [1000,2]
                             (stride [2] (fromList [3] [1,2,3 :: Int])))) ]
        where m = fromList [10,100] [1..1000] :: Array Int
      -- Rows of the lengths up to which one loop writes them in a map or a
      -- conversion, and rows longer by one.
      mapA_4 = sequence_
        [ do assertEqual ("mapA " ++ show n) (map succ l) (toList (mapA succ x))
             assertEqual ("convert " ++ show n) [l, l, l, l, l, l]
               [ DU.toList (convert x), DS.toList (convert x)
               , toList (convert u :: Array Int), DS.toList (convert u)
               , toList (convert s :: Array Int), DU.toList (convert s) ]
        | n <- [6, 7, 16, 17]
        , let rows = [(0, 3), (1, n)]
              a = fromList [3, 19] [1 .. 57 :: Int]
              x = slice rows a
              l = toList x
              u = DU.slice rows (convert a)
              s = DS.slice rows (convert a) ]
      zipWithA_1 = assertEqual "1" (fromList [2,3] [2,4..12]) (zipWithA (+) a1 a1)
      zipWithA_2 = assertThrowsIn "2" "zipWithA" (zipWithA (+) a1 a2)
      -- An unforced element of a zip holds the elements it is made from, but
      -- not the one-element vector of an argument.  Here that vector is a part
      -- of a longer one, whose first element nothing else holds.
      zipWithA_5 = do
        held <- mapM (heldAfterGC . make)
                  [ \ a _ -> zipWithA const a a
                  , \ a b -> zipWithA const (stretch [2] a) b
                  , \ a b -> zipWithA (\ _ y -> y) b (stretch [2] a)
                  , \ a _ -> zipWith3A (\ x _ _ -> x) a a a, const ]
        assertEqual
          "the first source element held, after four zips and by the row"
          [False, False, False, False, True] held
        where
          -- NOINLINE, so that what make allocates stays reachable only
          -- through what it returns.
          {-# NOINLINE make #-}
          make :: (Array (IORef Int) -> Array (IORef Int) -> Array (IORef Int))
               -> IO (Array (IORef Int), Weak (IORef Int))
          make op = do
            r0 <- newIORef 0
            r1 <- newIORef 1
            w <- mkWeakIORef r0 (return ())
            let a = normalize (index (fromList [2, 1] [r0, r1]) 1)
            b <- evaluate (op a (fromList [2] [r1, r1]))
            return (b, w)
      zipWith3A_1 = assertEqual "1" (fromList [2,3] [2,6,12,20,30,42]) (zipWith3A (\ x y z -> x*y+z) a1 a1 a1)
      zipWith3A_2 = do
        assertThrowsIn "first" "zipWith3A" (zipWith3A f3 a2 a1 a1)
        assertThrowsIn "second" "zipWith3A" (zipWith3A f3 a1 a2 a1)
        assertThrowsIn "third" "zipWith3A" (zipWith3A f3 a1 a1 a2)
        where f3 x y z = x + y + z
      pad_1 = assertEqual "1" (fromList [5,10] [9,9,9,9,9,9,9,9,9,9,
                                                9,9,9,1,2,3,9,9,9,9,
                                                9,9,9,4,5,6,9,9,9,9,
                                                9,9,9,9,9,9,9,9,9,9,
                                                9,9,9,9,9,9,9,9,9,9])
                              (pad [(1,2),(3,4)] 9 a1)
      pad_2 = assertThrowsIn "2" "pad" (pad [(1,1),(1,1),(1,1)] 0 a1)
      -- Extents summing past maxBound.
      pad_3 = assertThrowsIn "3" "pad"
                             (pad [(maxBound, maxBound)] 0
                                  (fromList [3] [1,2,3::Int]))
      pad_4 = assertThrowsIn "4" "pad"
                             (pad [(0,0),(1,1)] 0
                                  (fromList [0] [] :: Array Int))
      -- A padding of zeros longer than the rank fails like any other.
      pad_9 = assertThrowsIn "9" "pad" (pad [(0,0),(0,0),(0,0)] 0 a1)
      a5 :: Array Int
      a5 = fromList [2,3,4] [1..24]
      transpose_1 = assertEqual "1" (fromList [2,3,4] [1,2,3,4,
                                                       5,6,7,8,
                                                       9,10,11,12,

                                                       13,14,15,16,
                                                       17,18,19,20,
                                                       21,22,23,24])
                                    (transpose [0,1,2] a5)
      transpose_2 = assertEqual "2" (fromList [2,4,3] [1,5,9,
                                                       2,6,10,
                                                       3,7,11,
                                                       4,8,12,

                                                       13,17,21,
                                                       14,18,22,
                                                       15,19,23,
                                                       16,20,24])
                                    (transpose [0,2,1] a5)
      transpose_3 = assertEqual "3" (fromList [3,2,4] [1,2,3,4,
                                                       13,14,15,16,

                                                       5,6,7,8,
                                                       17,18,19,20,

                                                       9,10,11,12,
                                                       21,22,23,24])
                                    (transpose [1,0,2] a5)
      transpose_4 = assertEqual "4" (fromList [3,4,2] [1,13,
                                                       2,14,
                                                       3,15,
                                                       4,16,

                                                       5,17,
                                                       6,18,
                                                       7,19,
                                                       8,20,

                                                       9,21,
                                                       10,22,
                                                       11,23,
                                                       12,24])
                                    (transpose [1,2,0] a5)
      transpose_5 = assertEqual "5" (fromList [4,2,3] [1,5,9,
                                                       13,17,21,

                                                       2,6,10,

                                                       14,18,22,

                                                       3,7,11,
                                                       15,19,23,

                                                       4,8,12,
                                                       16,20,24])
                                    (transpose [2,0,1] a5)
      transpose_6 = assertEqual "6" (fromList [4,3,2] [1,13,
                                                       5,17,
                                                       9,21,

                                                       2,14,
                                                       6,18,
                                                       10,22,

                                                       3,15,
                                                       7,19,
                                                       11,23,

                                                       4,16,
                                                       8,20,
                                                       12,24])
                                    (transpose [2,1,0] a5)
      transpose_7 = assertEqual "7" (fromList [3,2,4] [1,2,3,4,
                                                       13,14,15,16,

                                                       5,6,7,8,
                                                       17,18,19,20,

                                                       9,10,11,12,
                                                       21,22,23,24])
                                    (transpose [1,0] a5)
      transpose_8 = assertThrowsIn "8" "transpose" (transpose [0,1,2,3] a5)
      transpose_9 = assertThrowsIn "9" "transpose" (transpose [0,1,3] a5)
      append_1 = assertEqual "1" (fromList [3,3] [1..9])
                                 (append a1 (fromList [1,3] [7,8,9]))
      -- Extents summing past maxBound.
      append_2 = assertThrowsIn "2" "append"
                                (append (constant [maxBound] 0)
                                        (constant [maxBound] (0::Int)))
      -- Arrays whose inner dimensions differ.
      append_3 = assertThrowsIn "3" "append"
                                (append (fromList [1,2] [1,2])
                                        (fromList [1,3] [1,2,3 :: Int]))
      concatOuter_1 = assertEqual "1" (fromList [6,3] [1,2,3,4,5,6,1,2,3,4,5,6,1,2,3,4,5,6])
                                      (concatOuter [a1, concatOuter [a1,a1]])
      concatOuter_2 = assertThrowsIn "2" "concatOuter" (concatOuter [a1, a2])
      -- Extents summing past maxBound.
      concatOuter_3 = assertThrowsIn "3" "concatOuter"
                                     (concatOuter [constant [maxBound] 0,
                                                   constant [maxBound] 0,
                                                   fromList [3] [1,2,3::Int]])
      concatOuter_4 = assertThrowsWith "4" "concatOuter: empty list"
                                       (concatOuter ([] :: [Array Int]))
      ravel_1 = assertEqual "1" (fromList [3,2,3] [1,2,3,4,5,6,1,2,3,4,5,6,1,2,3,4,5,6])
                                (ravel $ fromList [3] [a1,a1,a1])
      ravel_2 = assertThrowsIn "2" "ravel"
                               (ravel $ fromList [2] [a1, concatOuter [a1,a1]])
      ravel_3 = assertThrowsWith "3"
                  "ravel: outermost array does not have rank 1 [2,1]"
                  (ravel $ fromList [2,1] [a1, a1])
      unravel_1 = assertEqual "1" [a1,a1,a1]
                                  (toList $ unravel $ ravel $ fromList [3] [a1,a1,a1])
      -- With an empty outer dimension, unravel gives an empty array.
      unravel_2 = assertEqual "2" [0]
                    (shapeL (unravel (fromList [0,3] [] :: Array Int)))
      unravel_3 = assertThrowsIn "3" "unravel"
                                 (unravel (scalar (1 :: Int))
                                    :: Array (Array Int))
      a6 :: Array Int
      a6 = fromList [4,5] [1..20]
      window_1 = assertEqual "1" (fromList [2,3,3,3] [1,2,3,
                                                      6,7,8,
                                                      11,12,13,

                                                      2,3,4,
                                                      7,8,9,
                                                      12,13,14,

                                                      3,4,5,
                                                      8,9,10,
                                                      13,14,15,


                                                      6,7,8,
                                                      11,12,13,
                                                      16,17,18,

                                                      7,8,9,
                                                      12,13,14,
                                                      17,18,19,

                                                      8,9,10,
                                                      13,14,15,
                                                      18,19,20])
                                 (window [3,3] a6)
      window_2 = assertThrowsIn "2" "window" (window [3,6] a6)
      window_3 = assertThrowsIn "3" "window" (window [3,3,3] a6)
      -- The window list is checked before the shape, and the message shows
      -- an extent past maxBound as it is.
      window_4 = mapM_ (\ (m, a) -> assertThrowsWith m m a)
        [ ("window: rank mismatch ([0,1],[9223372036854775807])",
           window [0, 1] (constant [maxBound] (0 :: Int)))
        , ("window: bad shape [9223372036854775808,0]",
           window [0] (constant [maxBound] 0)) ]
      -- A window of 0 over an extent of 0 is valid: one window of no elements.
      window_5 = assertEqual "5" ([1, 0], []) (shapeL w, toList w)
        where w = window [0] (fromList [0] [] :: Array Int)
      -- An operation that returns its argument or a view of a part of it shares
      -- the array under the argument's vector, which force copies out.  A
      -- vector is a record around that array, and the records are not compared,
      -- because on GHC 9.0.2 and 9.2.8 update and rotate return a different
      -- one.
      sharing_1 = do
        assertEqual "shares" (replicate 11 True)
          [ shares (pad [(0,0),(0,0)] 0 a1)
          , shares (append a1 (fromList [0,3] []))
          , shares (append (fromList [0,3] []) a1), shares (concatOuter [a1])
          , shares (update a1 [])
          , shares (ravel (fromList [1] [a1]))
          , shares (rerank 1 id (reshape [1,2,3] a1))
          , shares (rerank2 1 (\ x _ -> x) (reshape [1,2,3] a1)
                            (reshape [1,2,3] a1))
          , shares (rotate 0 1 a1)
          , shares (index (index (rotate 0 2 a323) 0) 0)
          , not (shares (force a1)) ]
        assertEqual "elements" (replicate 6 (toList a1))
          [ toList (ravel (fromList [1] [a1]))
          , toList (rerank 1 id (reshape [1,2,3] a1))
          , toList (rotate 0 1 a1), toList (rotate 1 1 a1)
          , toList (pad [(0,0)] 0 a1), toList (force a1) ]
        assertEqual "shapes" [[1,2,3], [1,2,3], [2,1,3]]
          [shapeL (ravel (fromList [1] [a1])), shapeL (rotate 0 1 a1),
           shapeL (rotate 1 1 a1)]
        where shares b = sameStorage (valuesOf b) (valuesOf a1)
              a323 = stretchOuter 3 (reshape [1,2,3] a1)
      -- maximumA and minimumA fail on an empty array.
      maximumA_empty = do
        assertThrowsIn "max" "maximumA"
                       (maximumA (fromList [0] [] :: Array Int))
        assertThrowsIn "min" "minimumA"
                       (minimumA (fromList [2, 0] [] :: Array Int))
      stride_1 = assertEqual "1" (fromList [2,2,2] [1,3,
                                                    9,11,

                                                    13,15,
                                                    21,23])
                                 (stride [1,2,2] a5)
      stride_2 = assertThrowsIn "2" "stride" (stride [1,2,2] a1)
      stride_3 = assertThrowsIn "3" "stride" (stride [0] a1)
      stride_4 = assertThrowsIn "4" "stride" (stride [-1] a1)
      stride_5 = assertEqual "5" (fromList [1] [1])
                                 (stride [maxBound] (fromList [3] [1,2,3::Int]))
      -- stride with fewer strides than dimensions keeps the rest.
      stride_6 = assertEqual "6" (fromList [2, 2] [1, 2, 5, 6])
                                 (stride [2] (fromList [4, 2] [1 .. 8 :: Int]))
      -- compare decides by the first element that differs.  Here the last
      -- element differs the other way.
      compare_1 = assertEqual "1" (GT, GT)
                                  (compare (toList x) (toList y), compare x y)
        where x = transpose [1, 0] (fromList [2, 2] [1, 2, 3, 4 :: Int])
              y = transpose [1, 0] (fromList [2, 2] [0, 2, 3, 9])
      -- read rejects a count of elements that is not the shape's.
      read_1 = assertEqual "1"
                 (Nothing, Just (fromList [2] [1, 2] :: Array Int))
                 (readMaybe "fromList [2] [1,2,3]" :: Maybe (Array Int),
                  readMaybe "fromList [2] [1,2]")
      rotate_1 = assertEqual "1" (fromList [2, 4, 3, 2]
                                           [1, 2, 3, 4, 5, 6,
                                            5, 6, 1, 2, 3, 4,
                                            3, 4, 5, 6, 1, 2,
                                            1, 2, 3, 4, 5, 6,
                                            7, 8, 9, 10, 11, 12,
                                            11, 12, 7, 8, 9, 10,
                                            9, 10, 11, 12, 7, 8,
                                            7, 8, 9, 10, 11, 12])
                                 (rotate 1 4 $ fromList [2, 3, 2] [1 .. 12::Int])
      -- A result shape within maxBound, while the copies of the row pass it.
      rotate_2 = assertThrowsIn "2" "rotate"
                                 (rotate 0 (maxBound `quot` 2 + 2)
                                         (fromList [1] [7::Int]))
      rotate_3 = assertThrowsIn "3" "rotate"
                                (rotate 0 (-2) $ fromList [3] [1,2,3::Int])
      -- A result shape past maxBound.
      rotate_4 = assertThrowsIn "4" "rotate"
                                (rotate 0 (maxBound `quot` 4 + 1)
                                        (fromList [4] [1,2,3,4::Int]))
      rotate_5 = assertEqual "5" (fromList [2, 5, 3, 2]
                                           [3, 4, 5, 6, 1, 2,
                                            1, 2, 3, 4, 5, 6,
                                            5, 6, 1, 2, 3, 4,
                                            3, 4, 5, 6, 1, 2,
                                            1, 2, 3, 4, 5, 6,
                                            9, 10, 11, 12, 7, 8,
                                            7, 8, 9, 10, 11, 12,
                                            11, 12, 7, 8, 9, 10,
                                            9, 10, 11, 12, 7, 8,
                                            7, 8, 9, 10, 11, 12])
                                 (rotate 1 5
                                   $ fromList [2, 3, 2] [1 .. 12::Int])
      rotate_6 = assertEqual "6" (fromList [3,1] [5,5,5])
                                 (rotate 0 3 $ fromList [1] [5::Int])
      rotate_7 = assertEqual "7" (fromList [0,2,3] [])
                                 (rotate 1 2 $ fromList [0,3] ([] :: [Int]))
      rotate_8 = assertEqual "8" 0  -- the empty rotation keeps no vector alive
                                 (vlen (rotate 1 2 (slice [(0,0)] a1)))
      rotate_9 = assertThrowsIn "9" "rotate"
                                (rotate (-1) 2 $ fromList [3] [1,2,3::Int])
      -- A negative size or count and too few broadcast dimensions fail at the
      -- checks of the shape they would make.  An empty outer dimension fails at
      -- ravelOuter's check of its list.
      laterChecks_1 = mapM_ (\ (m, a) -> assertThrowsWith m m a)
        [ ("stretchOuter: bad shape [-1,2]",
           stretchOuter (-1) (fromList [1,2] [1,2 :: Int]))
        , ("rotate: bad shape [-2,3]", rotate 0 (-2) (fromList [3] [1,2,3]))
        , ("broadcast: shape mismatch ([2,3],[0],[2,3])",
           broadcast [0] [2,3] (fromList [2,3] [1..6]))
        , ("rerank: empty outer dimension [0]",
           rerank 1 id (fromList [0,2] [])) ]
      -- The call stack of an error ends at the call of the operation here,
      -- whether a check of the generic module fails or a function that it
      -- calls.
      callStack_1 = mapM_ (uncurry (assertCalledFrom "DynamicTest"))
        [ ("fromList", rnf (fromList [2] [1 :: Int]))
        , ("reshape", rnf (reshape [4] a1))
        , ("index", rnf (index a1 2))
        , ("rerank", rnf (rerank 1 id (fromList [0,2] [] :: Array Int))) ]
      slice_1 = assertEqual "1" (fromList [2,2,1] [8,12,20,24])
                                (slice [(0,2),(1,2),(3,1)] a5)
      slice_2 = assertThrowsIn "2" "slice" (slice [(0,0)] a4)
      slice_3 = assertThrowsIn "3" "slice" (slice [(-1,1)] a5)
      slice_4 = assertThrowsIn "4" "slice" (slice [(10,0)] a5)
      slice_5 = assertThrowsIn "5" "slice" (slice [(0,3)] a5)
      box x = scalar (Just x)
      rerank_1 = assertEqual "1" (box a5)
                                 (rerank 0 box a5)
      rerank_2 = assertEqual "2" (fromList [2] [Just $ fromList [3,4] [1,2,3,4,5,6,7,8,9,10,11,12],
                                                Just $ fromList [3,4] [13,14,15,16,17,18,19,20,21,22,23,24]])
                                 (rerank 1 box a5)
      rerank_3 = assertEqual "3" (fromList [2,3] [Just $ fromList [4] [1,2,3,4],
                                                  Just $ fromList [4] [5,6,7,8],
                                                  Just $ fromList [4] [9,10,11,12],
                                                  Just $ fromList [4] [13,14,15,16],
                                                  Just $ fromList [4] [17,18,19,20],
                                                  Just $ fromList [4] [21,22,23,24]])
                                 (rerank 2 box a5)
      rerank_4 = assertEqual "4" (mapA (\ x -> Just (scalar x)) a5)
                                 (rerank 3 box a5)
      -- Outer extents whose product passes maxBound, beside an empty inner one:
      -- f is applied to the first subarray, as to any other.
      rerank_5 = assertThrowsIn "5" "f"
                   (rerank 2 (\ _ -> error "f" :: Array Int)
                           (constant [4294967296, 4294967296, 0] (0 :: Int)))
      rerank_6 = assertThrowsIn "6" "rerank"
                   (rerank 1 (\ a -> constant [unScalar a] (0 :: Int))
                           (fromList [2] [1,2 :: Int]))
      rerank_7 = assertThrowsIn "7" "rerank" (rerank 4 box a5)
      -- Over an extent of 0 within a huge one, rerank fails at once.
      rerank_8 = assertThrowsIn "8" "rerank"
                   (rerank 2 id (constant [maxBound, 0, 3] (0 :: Int)))
      a7 = mapA succ a5
      dot x y = reduce (+) 0 $ zipWithA (*) x y
      rerank2_1 = assertEqual "1" (fromList [2,3] [40,200,488,904,1448,2120])
                                  (rerank2 2 dot a5 a7)
      rerank2_2 = assertThrowsIn "2" "rerank2"
                    (rerank2 1 (\ a _ -> constant [unScalar a] (0 :: Int)) v v)
        where v = fromList [2] [1,2 :: Int]
      -- Arrays whose outer dimensions differ.
      rerank2_3 = assertThrowsIn "3" "rerank2"
                                 (rerank2 1 const (fromList [3,2] [1..6 :: Int])
                                          (fromList [2,2] [1..4 :: Int]))
      rerank2_4 = assertThrowsIn "4" "rerank2" (rerank2 4 dot a5 a7)
      -- As rerank_8.
      rerank2_5 = assertThrowsIn "5" "rerank2" (rerank2 2 const a a)
        where a = constant [maxBound, 0, 3] (0 :: Int)
      rev_1 = assertEqual "1" (fromList [2,3] [3,2,1,6,5,4])
                              (rev [1] a1)
      rev_2 = assertEqual "2" (fromList [2,3] [6,5,4,3,2,1])
                              (rev [0,1] a1)
      rev_3 = assertThrowsIn "3" "rev" (rev [2] a1)
      -- rnf forces every stride, also that of a dimension of extent 1, which
      -- no read of the view uses.  This is checked at rank 4, at rank 3, where
      -- readRangeT takes another path, and at an empty view.
      rnf_1 = assertThrowsWith "1" "stride"
                (DI.A (DG.A [2,1,2,2] (I.T [4, error "stride", 2, 1] 0
                                           (V.fromList [1 .. 8 :: Int]))))
      rnf_2 = assertThrowsWith "2" "stride"
                (DI.A (DG.A [2,1,2] (I.T [2, error "stride", 1] 0
                                         (V.fromList [1 .. 4 :: Int]))))
      rnf_3 = assertThrowsWith "3" "stride"
                (DI.A (DG.A [0,1,2,2] (I.T [4, error "stride", 2, 1] 0
                                           (V.fromList [1 .. 8 :: Int]))))
      -- The generic arrays' rnf forces the shape, the strides and the elements.
      rnf_4 = do
        assertThrowsWith "4" "extent"
          (DG.A [2, error "extent"] (I.T [1, 1] 0 (V.fromList [1, 2 :: Int])))
        assertThrowsWith "4" "stride"
          (DG.A [2, 1] (I.T [1, error "stride"] 0 (V.fromList [1, 2 :: Int])))
        assertThrowsWith "4" "element"
          (DG.A [2] (I.T [1] 0 (V.fromList [1, error "element" :: Int])))
      reduce_1 = assertEqual "1" (scalar 720) (reduce (*) 1 a1)
      reduce_2 = assertEqual "2" (fromList [2] [6,120])
                                 (rerank 1 (\ r -> reduce (*) 1 r) a1)
      reduce_3 = assertEqual "3" (fromList [3] [4,10,18])
                                 (rerank 1 (\ r -> reduce (*) 1 r) a2)
      -- The result has the folds evaluated.  With its elements unforced,
      -- nothing holds the first element of the source, neither if the rows are
      -- slices of its vector nor if they skip elements, while the source does
      -- hold it.
      reduce_4 = do
        held <- mapM (heldAfterGC . make)
                     [lasts, \ z a -> lasts z (transpose [1, 0] a), const id]
        assertEqual "the first element held, after two reductions or none"
                    [False, False, True] held
        where
          lasts z = rerank 1 (reduce (\ _ y -> y) z)
          -- NOINLINE, as at force_1.
          {-# NOINLINE make #-}
          make :: (IORef Int -> Array (IORef Int) -> Array (IORef Int))
               -> IO (Array (IORef Int), Weak (IORef Int))
          make op = do
            r0 <- newIORef 0
            r1 <- newIORef 1
            w <- mkWeakIORef r0 (return ())
            b <- evaluate (op r1 (fromList [2, 2] [r0, r1, r1, r1]))
            return (b, w)
      -- So if the function fails, evaluating the result to WHNF fails.
      reduce_5 = assertWhnfThrowsIn "5" "f"
                                    (reduce (\ _ _ -> error "f") 0 a1)
      foldrA_1 = assertEqual "1" [1,4,2,5,3,6] (foldrA (:) [] a2)
      -- An empty view at the end of a longer vector, so that reading the
      -- element at the offset fails under the bounds checks.
      allSameA_1 = assertEqual "1" True (allSameA (slice [(2,0)] a1))
      -- As allSame . toList: a single element is compared with nothing, so it
      -- is not evaluated, and a NaN gives True.
      allSameA_2 = assertEqual "2" [ True, True, True, True, False, False, False
                                   , True ]
                                   (map (\ a -> allSameA a)
                                      [ fromList [1] [undefined]
                                      , slice [(0,1)]
                                              (fromList [2] [undefined, 1])
                                      , slice [(1,0)] (fromList [1] [nan])
                                      , fromList [1] [nan]
                                      , fromList [2] [nan, nan]
                                      , constant [3] nan
                                      , normalize (constant [3] nan)
                                      , slice [(0,1)] (fromList [2] [nan, 1]) ])
        where nan = 0 / 0 :: Double
      -- Only == evaluates elements, here on views of runs of 32, which the
      -- views of prop_allSameALazy seldom have.
      allSameA_3 = assertEqual "3" [True, True]
                                   (map (\ a -> allSameA a)
                                      [ slice [(0,2),(1,32)] u
                                      , window [32] (index u 1) ])
        where u = fromList [2,33] (replicate 66 (undefined :: L))
      -- Test fast toVector
      toVector_3 =
        assertEqual "3" (V.fromList [1..24]) (toVector a5)                  -- full vector
      toVector_4 =
        assertEqual "4" (V.fromList [1..12]) (toVector $ slice [(0,1)] a5)  -- reduced length
      toVector_5 =
        assertEqual "5" (V.fromList [13..24]) (toVector $ slice [(1,1)] a5)  -- offset
      toVector_6 =
        assertEqual "6" (V.fromList $ [13..24] ++ [1..12])
                    (toVector $ rev [0] a5)                             -- non-normal dim 0
      toVector_7 =
        assertEqual "7" (V.fromList [9,10,11,12,5,6,7,8,1,2,3,4,21,22,23,24,17,18,19,20,13,14,15,16])
                    (toVector $ rev [1] a5)                             -- non-normal dim 1
      toVector_8 =
        assertEqual "8" (V.fromList [4,3,2,1,8,7,6,5,12,11,10,9,16,15,14,13,20,19,18,17,24,23,22,21])
                    (toVector $ rev [2] a5)                             -- non-normal dim 2
      -- A window over a vector has two axes of stride 1, and 'runRank' picks
      -- one as the run of the unordered route.  On the shelf and on the climb
      -- it is the shorter of the two, and on the plateau the longer, whichever
      -- is the outer axis.  It picks a run on the plateau over one on the
      -- climb.
      runRank_1 = assertEqual "1" [Just 40, Just 41, Just 100, Just 101,
                                   Just 21, Just 20, Just 20]
                    [ runOf (window [40] (fromList [80] [1 .. 80 :: Int]))
                    , runOf (window [50] (fromList [90] [1 .. 90 :: Int]))
                    , runOf (window [100] (fromList [200] [1 .. 200 :: Int]))
                    , runOf (window [150] (fromList [250] [1 .. 250 :: Int]))
                    , runOf (window [10] (fromList [30] [1 .. 30 :: Int]))
                    , runOf (window [20] (fromList [30] [1 .. 30 :: Int]))
                    , runOf (window [20] (fromList [130] [1 .. 130 :: Int])) ]
        where runOf (DI.A (DG.A sh t)) =
                case I.unorderedRouteT sh (product sh) t of
                I.RRuns (I.Axes _ n _) _ _ -> Just n
                _ -> Nothing
      -- The unordered route of a transposed dense array is one slice.
      unorderedRoute_1 = assertEqual "1" True
        (case transpose [1, 0] (fromList [2, 3] [1 .. 6 :: Int]) of
           DI.A (DG.A sh t) -> case I.unorderedRouteT sh (product sh) t of
             I.RSlice _ _ -> True
             _ -> False)

      -- Calls of every wrapper the module under test exports, in the order of
      -- its export list, each against its value.
      wrappers_1 = do
        assertEqual "size" 6 (size a1)
        assertEqual "shapeL" [2, 3] (shapeL a1)
        assertEqual "rank" 2 (rank a1)
        assertEqual "toList" [1 .. 6] (toList a1)
        assertEqual "fromList" [7, 8, 9]
                    (toList (fromList [3] [7, 8, 9] :: Array Int))
        assertEqual "toVector" (V.fromList [1 .. 6]) (toVector a1)
        assertEqual "fromVector" a1 (fromVector [2, 3] (V.fromList [1 .. 6]))
        assertEqual "normalize" (fromList [3, 2] [1, 4, 2, 5, 3, 6])
                    (normalize (transpose [1, 0] a1))
        assertEqual "force" (fromList [3, 2] [1, 4, 2, 5, 3, 6])
                    (force (transpose [1, 0] a1))
        assertEqual "scalar" (fromList [] [5]) (scalar (5 :: Int))
        assertEqual "unScalar" 5 (unScalar (index (index a1 1) 1))
        assertEqual "constant" (fromList [2, 2] [7, 7, 7, 7])
                    (constant [2, 2] (7 :: Int))
        assertEqual "reshape" (fromList [3, 2] [1 .. 6])
                    (reshape [3, 2] a1)
        assertEqual "stretch" (fromList [2, 3] [1, 2, 3, 1, 2, 3])
                    (stretch [2, 3] (slice [(0, 1)] a1))
        assertEqual "stretchOuter" (fromList [2, 3] [1, 2, 3, 1, 2, 3])
                    (stretchOuter 2 (slice [(0, 1)] a1))
        assertEqual "transpose" (fromList [3, 2] [1, 4, 2, 5, 3, 6])
                    (transpose [1, 0] a1)
        assertEqual "index" (fromList [3] [4, 5, 6]) (index a1 1)
        assertEqual "pad" (fromList [2, 5] [0, 1, 2, 3, 0, 0, 4, 5, 6, 0])
                    (pad [(0, 0), (1, 1)] 0 a1)
        assertEqual "mapA" (fromList [2, 3] [2 .. 7]) (mapA (+ 1) a1)
        assertEqual "zipWithA" (fromList [2, 3] [2, 4 .. 12])
                    (zipWithA (+) a1 a1)
        assertEqual "zipWith3A" (fromList [2, 3] [3, 6 .. 18])
                    (zipWith3A (\ a b c -> a + b + c) a1 a1 a1)
        assertEqual "zipWith4A" (fromList [2, 3] [4, 8 .. 24])
                    (zipWith4A (\ a b c d -> a + b + c + d) a1 a1 a1 a1)
        assertEqual "zipWith5A" (fromList [2, 3] [5, 10 .. 30])
                    (zipWith5A (\ a b c d e -> a + b + c + d + e)
                               a1 a1 a1 a1 a1)
        assertEqual "append" (fromList [4, 3] [1, 2, 3, 4, 5, 6,
                                               1, 2, 3, 4, 5, 6])
                    (append a1 a1)
        assertEqual "concatOuter" (fromList [6] [4, 5, 6, 1, 2, 3])
                    (concatOuter [index a1 1, index a1 0])
        assertEqual "ravel" (fromList [2, 3] [4, 5, 6, 1, 2, 3])
                    (ravel (fromList [2] [index a1 1, index a1 0]))
        assertEqual "unravel" (fromList [2] [fromList [3] [1, 2, 3],
                                             fromList [3] [4, 5, 6]])
                    (unravel a1)
        assertEqual "ravel . unravel" a1 (ravel (unravel a1))
        assertEqual "window" (fromList [2, 2] [1, 2, 2, 3])
                    (window [2] (index a1 0))
        assertEqual "stride" (fromList [2, 2] [1, 3, 4, 6]) (stride [1, 2] a1)
        assertEqual "rotate" (fromList [2, 3] [2, 3, 1, 1, 2, 3])
                    (rotate 0 2 (index a1 0))
        assertEqual "slice" (fromList [2, 2] [2, 3, 5, 6])
                    (slice [(0, 2), (1, 2)] a1)
        assertEqual "rerank" (fromList [2] [6, 15])
                    (rerank 1 (\ r -> reduce (+) 0 r) a1)
        assertEqual "rerank2" (fromList [2] [14, 77]) (rerank2 1 dot a1 a1)
        assertEqual "rev" (fromList [2, 3] [4, 5, 6, 1, 2, 3]) (rev [0] a1)
        assertEqual "reduce" (fromList [] [21]) (reduce (+) 0 a1)
        assertEqual "reduce flip" (fromList [] [4]) (reduce (flip (-)) 1 a1)
        assertEqual "foldrA" [1 .. 6] (foldrA (:) [] a1)
        assertEqual "traverseA" (Just (fromList [2, 3] [2 .. 7]))
                    (traverseA (Just . (+ 1)) a1)
        assertEqual "traverseA effects" ([1 .. 6], fromList [2, 3] [2 .. 7])
                    (traverseA (\ e -> ([e], e + 1)) a1)
        assertEqual "allSameA" False (allSameA a1)
        assertEqual "sumA" 21 (sumA a1)
        assertEqual "productA" 720 (productA a1)
        assertEqual "maximumA" 6 (maximumA a1)
        assertEqual "minimumA" 1 (minimumA a1)
        assertEqual "anyA" True (anyA (> 5) a1)
        assertEqual "allA" False (allA (> 1) a1)
        assertEqual "broadcast" (fromList [2, 3] [1, 2, 3, 1, 2, 3])
                    (broadcast [1] [2, 3] (index a1 0))
        assertEqual "update" (fromList [2, 3] [9, 2, 3, 4, 5, 6])
                    (update a1 [([0, 0], 9)])
        assertEqual "generate" (fromList [2, 3] [0 .. 5])
                    (generate [2, 3] (sum . zipWith (*) [3, 1]))
        assertEqual "iterateN" (fromList [3] [1, 2, 4])
                    (iterateN 3 (* 2) (1 :: Int))
        assertEqual "iota" (fromList [3] [0, 1, 2]) (iota 3 :: Array Int)

      tests =
        [ testCase "show_1" show_1
        , testCase "show_2" show_2
        , testCase "eq_1" eq_1
        , testCase "eq_3" eq_3
        , testCase "eq_4" eq_4
        , testCase "ord_1" ord_1
        , testCase "ord_3" ord_3
        , testCase "ord_4" ord_4
        , testCase "ord_5" ord_5
        , testCase "shapeL_1" shapeL_1
        , testCase "shapeL_2" shapeL_2
        , testCase "rank_1" rank_1
        , testCase "rank_2" rank_2
        , testCase "functor_1" functor_1
        , testCase "foldable_1" foldable_1
        , testCase "foldable_2" foldable_2
        , testCase "index_1" index_1
        , testCase "index_2" index_2
        , testCase "index_3" index_3
        , testCase "index_4" index_4
        , testCase "index_5" index_5
        , testCase "toList_1" toList_1
        , testCase "toList_2" toList_2
        , testCase "toList_3" toList_3
        , testCase "toVector_1" toVector_1
        , testCase "toVector_2" toVector_2
        , testCase "fromList_1" fromList_1
        , testCase "fromList_2" fromList_2
        , testCase "fromList_3" fromList_3
        , testCase "fromList_7" fromList_7
        , testCase "fromVector_1" fromVector_1
        , testCase "fromVector_2" fromVector_2
        , testCase "vFromListN_1" vFromListN_1
        , testCase "vFromListExactN_1" vFromListExactN_1
        , testCase "vSlice_1" vSlice_1
        , testCase "vSlice_2" vSlice_2
        , testCase "normalize_1" normalize_1
        , testCase "normalize_2" normalize_2
        , testCase "normalize_3" normalize_3
        , testCase "force_1" force_1
        , testCase "reshape_1" reshape_1
        , testCase "reshape_2" reshape_2
        , testCase "reshape_3" reshape_3
        , testCase "stretch_1" stretch_1
        , testCase "stretch_2" stretch_2
        , testCase "stretch_3" stretch_3
        , testCase "stretch_4" stretch_4
        , testCase "stretch_5" stretch_5
        , testCase "stretchOuter_1" stretchOuter_1
        , testCase "scalar_1" scalar_1
        , testCase "unScalar_1" unScalar_1
        , testCase "unScalar_2" unScalar_2
        , testCase "constant_1" constant_1
        , testCase "generate_1" generate_1
        , testCase "iota_1" iota_1
        , testCase "iota_2" iota_2
        , testCase "iota_3" iota_3
        , testCase "iota_4" iota_4
        , testCase "iota_5" iota_5
        , testCase "broadcast_1" broadcast_1
        , testCase "broadcast_2" broadcast_2
        , testCase "broadcast_3" broadcast_3
        , testCase "badShape_1" badShape_1
        , testCase "badShape_2" badShape_2
        , testCase "badShape_3" badShape_3
        , testCase "badShape_4" badShape_4
        , testCase "badShape_5" badShape_5
        , testCase "mapA_1" mapA_1
        , testCase "mapA_2" mapA_2
        , testCase "mapA_3" mapA_3
        , testCase "mapA_4" mapA_4
        , testCase "zipWithA_1" zipWithA_1
        , testCase "zipWithA_2" zipWithA_2
        , testCase "zipWithA_5" zipWithA_5
        , testCase "zipWith3A_1" zipWith3A_1
        , testCase "zipWith3A_2" zipWith3A_2
        , testCase "pad_1" pad_1
        , testCase "pad_2" pad_2
        , testCase "pad_3" pad_3
        , testCase "pad_4" pad_4
        , testCase "pad_9" pad_9
        , testCase "transpose_1" transpose_1
        , testCase "transpose_2" transpose_2
        , testCase "transpose_3" transpose_3
        , testCase "transpose_4" transpose_4
        , testCase "transpose_5" transpose_5
        , testCase "transpose_6" transpose_6
        , testCase "transpose_7" transpose_7
        , testCase "transpose_8" transpose_8
        , testCase "transpose_9" transpose_9
        , testCase "append_1" append_1
        , testCase "append_2" append_2
        , testCase "append_3" append_3
        , testCase "concatOuter_1" concatOuter_1
        , testCase "concatOuter_2" concatOuter_2
        , testCase "concatOuter_3" concatOuter_3
        , testCase "concatOuter_4" concatOuter_4
        , testCase "ravel_1" ravel_1
        , testCase "ravel_2" ravel_2
        , testCase "ravel_3" ravel_3
        , testCase "unravel_1" unravel_1
        , testCase "unravel_2" unravel_2
        , testCase "unravel_3" unravel_3
        , testCase "window_1" window_1
        , testCase "window_2" window_2
        , testCase "window_3" window_3
        , testCase "window_4" window_4
        , testCase "window_5" window_5
        , testCase "sharing_1" sharing_1
        , testCase "maximumA_empty" maximumA_empty
        , testCase "stride_1" stride_1
        , testCase "stride_2" stride_2
        , testCase "stride_3" stride_3
        , testCase "stride_4" stride_4
        , testCase "stride_5" stride_5
        , testCase "stride_6" stride_6
        , testCase "compare_1" compare_1
        , testCase "read_1" read_1
        , testCase "rotate_1" rotate_1
        , testCase "rotate_2" rotate_2
        , testCase "rotate_3" rotate_3
        , testCase "rotate_4" rotate_4
        , testCase "rotate_5" rotate_5
        , testCase "rotate_6" rotate_6
        , testCase "rotate_7" rotate_7
        , testCase "rotate_8" rotate_8
        , testCase "rotate_9" rotate_9
        , testCase "laterChecks_1" laterChecks_1
        , testCase "callStack_1" callStack_1
        , testCase "slice_1" slice_1
        , testCase "slice_2" slice_2
        , testCase "slice_3" slice_3
        , testCase "slice_4" slice_4
        , testCase "slice_5" slice_5
        , testCase "rerank_1" rerank_1
        , testCase "rerank_2" rerank_2
        , testCase "rerank_3" rerank_3
        , testCase "rerank_4" rerank_4
        , testCase "rerank_5" rerank_5
        , testCase "rerank_6" rerank_6
        , testCase "rerank_7" rerank_7
        , testCase "rerank_8" rerank_8
        , testCase "rerank2_1" rerank2_1
        , testCase "rerank2_2" rerank2_2
        , testCase "rerank2_3" rerank2_3
        , testCase "rerank2_4" rerank2_4
        , testCase "rerank2_5" rerank2_5
        , testCase "rev_1" rev_1
        , testCase "rev_2" rev_2
        , testCase "rev_3" rev_3
        , testCase "rnf_1" rnf_1
        , testCase "rnf_2" rnf_2
        , testCase "rnf_3" rnf_3
        , testCase "rnf_4" rnf_4
        , testCase "reduce_1" reduce_1
        , testCase "reduce_2" reduce_2
        , testCase "reduce_3" reduce_3
        , testCase "reduce_4" reduce_4
        , testCase "reduce_5" reduce_5
        , testCase "foldrA_1" foldrA_1
        , testCase "allSameA_1" allSameA_1
        , testCase "allSameA_2" allSameA_2
        , testCase "allSameA_3" allSameA_3
        , testCase "toVector_3" toVector_3
        , testCase "toVector_4" toVector_4
        , testCase "toVector_5" toVector_5
        , testCase "toVector_6" toVector_6
        , testCase "toVector_7" toVector_7
        , testCase "toVector_8" toVector_8
        , testCase "runRank_1" runRank_1
        , testCase "unorderedRoute_1" unorderedRoute_1
        , testCase "wrappers_1" wrappers_1
        , testPropertyN "prop_readRangeT" prop_readRangeT
        , testPropertyN "prop_eq" prop_eq
        , testPropertyN "prop_compareStops" prop_compareStops
        , testPropertyN "prop_mapA" prop_mapA
        , testPropertyN "prop_toListLazy" prop_toListLazy
        , testPropertyN "prop_lazy" prop_lazy
        , testPropertyN "prop_longRuns" prop_longRuns
        , testPropertyN "prop_reduceRows" prop_reduceRows
        , testPropertyN "prop_allSameALazy" prop_allSameALazy
        , testPropertyN "prop_extremaPartial" prop_extremaPartial
        , testPropertyN "prop_sameElems" prop_sameElems
        , testPropertyN "prop_rnf" prop_rnf
        , testPropertyN "prop_rnfRuns" prop_rnfRuns
        , testPropertyN "prop_convert" prop_convert
        ]
  in  tests

-- The vector of the array.
valuesOf :: Array a -> V.Vector a
valuesOf (DI.A x) = valuesG x

-- The length of the vector of the array.
vlen :: Array a -> Int
vlen x = V.length (valuesOf x)

-- The positions in the vector of the elements a view reads, in the view's
-- order.
viewIndices :: View -> [Int]
viewIndices v@(View sh _) = toList (mkView v [0 .. product sh - 1])

-- The view over the vector of its indices, where the elements outside the view
-- fail when forced.
mkViewOnly :: View -> Array Int
mkViewOnly v@(View sh _) =
  let n = product sh
      is = viewIndices v
  in  mkView v [ if i `elem` is then i else error "outside the view"
               | i <- [0 .. n - 1] ]

-- readRangeT returns the part of the vector that a view reads if the view reads
-- every element of one part, EmptyRange if it reads none, and NoRange if it
-- skips one.  This is checked on a random view and on one that starts with Raw.
prop_readRangeT :: View -> Property
prop_readRangeT v = forAll genRawView $ \ w -> readRange v .&&. readRange w
  where readRange u@(View sh _) =
          let x = mkView u (replicate (product sh) ())
              range is = case sort (nub is) of
                [] -> I.EmptyRange
                js@(j : _) | js == [j .. j + length js - 1] ->
                  I.Range j (length js)
                _ -> I.NoRange
              positions (I.T ss o w) =
                I.T ss o (V.fromList [0 .. V.length w - 1])
          in  case x of DI.A (DG.A sh' t) -> I.readRangeT sh' t
                          === range (I.toListT True sh' (positions t))

-- == agrees with comparing the lists, on the view against itself, the mapped
-- view and the normalized view, and compares no element outside the views.
prop_eq :: View -> Property
prop_eq v =
  let x = mkViewOnly v
      y = mapA (`div` 2) x
  in  (x == x) === True .&&. (x == y) === (toList x == toList y)
      .&&. (x == normalize x) === True

-- compare evaluates no element after the first that differs, in the order of
-- the view.  This is checked between a view and the view with that element
-- changed, and between the view and an array of the changed view's elements,
-- laid out in order or in the reverse order of its dimensions.  == evaluates
-- none after it either, if the view skips elements of its vector ('readRangeT')
-- or the array is laid out in order.  Otherwise == can follow the order of the
-- vectors.  The test misses the evaluation of a later element that repeats an
-- earlier one.
prop_compareStops :: View -> Property
prop_compareStops v@(View sh _) =
  let is = viewIndices v
  in  if null is then property True else forAll (elements is) $ \ j ->
      let pre = takeWhile (/= j) is
          elemsWith e = [ if i == j then e else
                          if i `elem` pre then i else error "after the first"
                        | i <- [0 .. product sh - 1] ]
          x = mkView v (elemsWith 0)
          z = mkView v (elemsWith 1)
          y = fromList (shapeL x) (toList z)
          rv = reverse [0 .. length (shapeL x) - 1]
          yt = transpose rv (fromList (reverse (shapeL x))
                                      (toList (transpose rv z)))
          skips = case x of
            DI.A (DG.A sh' t) -> I.readRangeT sh' t == I.NoRange
      in  classify skips "skipping elements" $
          compare x z === LT .&&. compare z x === GT
          .&&. compare x y === LT .&&. compare y x === GT
          .&&. compare x yt === LT .&&. compare yt x === GT
          .&&. (x == y) === False .&&. (y == x) === False
          .&&. (skips && (x == z || z == x || x == yt || yt == x)) === False

-- mapA agrees with map on the list.  mapA, zipWithA and zipWith3A apply their
-- function to no element outside the view, which a strict vector would force.
prop_mapA :: View -> Property
prop_mapA v =
  let x = mkViewOnly v
      y = mapA (* 2) x
      forced a = V.all (\ e -> e `seq` True) (valuesOf a)
  in  toList y === map (* 2) (toList x)
      .&&. forced y
      .&&. forced (zipWithA (+) x y)
      .&&. forced (zipWith3A (\ a b c -> a + b + c) x y x)

-- A prefix of toList and its length force no element outside the prefix.
prop_toListLazy :: View -> Property
prop_toListLazy v@(View sh _) =
  let n = product sh
      is = viewIndices v
  in  forAll (choose (0, length is)) $ \ k ->
      let pre = take k is
          x = mkView v [ if i `elem` pre then i else error "outside the prefix"
                       | i <- [0 .. n - 1] ]
      in  take k (toList x) === pre .&&. length (toList x) === length is

-- The operations that build a vector from a view, and the reductions by
-- functions that ignore the elements, force no element of the view, which is
-- built first, separately.  The zips are of the view, a dense copy of it and
-- a broadcast of one element, with the view in some position at each arity.
-- They force no result and, with their results forced, no element that their
-- function ignores.
prop_lazy :: View -> Property
prop_lazy v@(View sh _) =
  let x = mkView v [ error ("element " ++ show i) | i <- [0 .. product sh - 1] ]
        :: Array Int
      xsh = shapeL x
      n = product xsh
      DI.A (DG.A _ t) = x
      y = normalize x
      c = constant xsh (error "constant")
      o = fromList xsh (replicate n (0 :: Int))
      r = error "result" :: Int
      unread z = length (toList z) == n
  in  conjoin $ map (uncurry counterexample)
        [ ("view", x `seq` True)
        , ("toVector", V.length (toVector x) == n)
        , ("toVectorListT", sum (map V.length (I.toVectorListT xsh t)) == n)
        , ("toUnorderedVectorListT",
           sum (map V.length (I.toUnorderedVectorListT xsh t)) == n)
        , ("normalize", vlen (normalize x) == n)
        , ("reshape", rank (reshape [n] x) == 1)
        , ("pad", rank (pad [ (1, 1) | not (null xsh) ] 0 x) == length xsh)
        , ("append", null xsh || rank (append x x) == length xsh)
        , ("mapA", toList (mapA (const 0) x) == replicate n (0 :: Int))
        , ("generate", unread (generate xsh (const r)))
        , ("zipWithA", all unread [ zipWithA (\ _ _ -> r) x y
                                  , zipWithA (\ _ _ -> r) c x
                                  , zipWithA (\ _ _ -> r) x c ])
        , ("zipWith3A", unread (zipWith3A (\ _ _ _ -> r) y x c))
        , ("zipWith4A", unread (zipWith4A (\ _ _ _ _ -> r) c y x x))
        , ("zipWith5A", unread (zipWith5A (\ _ _ _ _ _ -> r) x c x y x))
        , ("zips by the last argument", all ((== replicate n 0) . toList)
             [ zipWithA (\ _ b -> b) x o, zipWith3A (\ _ _ b -> b) x y o
             , zipWith4A (\ _ _ _ b -> b) x y x o
             , zipWith5A (\ _ _ _ _ b -> b) x y x y o ])
        , ("reduce", unScalar (reduce (\ _ _ -> 0) 0 x) == 0)
        , ("anyA", anyA (const True) x == (n > 0))
        , ("allA", allA (const False) x == (n == 0)) ]

-- The reductions of views of runs of 32 elements or more agree with the list's.
-- The views are a slice of columns, whose runs lie apart, and a window, whose
-- runs overlap.  A view of such rows of every second element, with larger
-- elements between them, is tested too.  The elements are random, or zeros or
-- ones with at most one changed.  The ones give products other than 0 and an
-- allA that holds.
prop_longRuns :: Property
prop_longRuns =
  forAll (choose (1, 4)) $ \ r ->
  forAll (choose (32, 40)) $ \ n ->
  forAll (choose (1, 3)) $ \ k ->
  forAll (vectorOf (r * (n + k)) (choose (0, 3))) $ \ xs ->
  forAll (choose (0, r * (n + k))) $ \ i ->
  forAll (choose (0, 3)) $ \ t ->
  let views ys = let a = fromList [r, n + k] ys :: Array Int
                     b = fromList [r, n + k, 2] (concatMap (: [4]) ys)
                 in  [ slice [(0, r), (k, n)] a, window [n] (index a (r - 1))
                     , slice [(0, r), (k, n)] (index (transpose [2, 0, 1] b) 0)
                     ]
      raised y = [ if j == i then y + 1 else y | j <- [0 .. r * (n + k) - 1] ]
      check x = let l = toList x
                in  sumA x === sum l .&&. productA x === product l
                    .&&. maximumA x === maximum l .&&. minimumA x === minimum l
                    .&&. anyA (> t) x === any (> t) l
                    .&&. allA (> t) x === all (> t) l
                    .&&. allSameA x === and (zipWith (==) l (drop 1 l))
  in  conjoin (map check (concatMap views [xs, raised 0, raised 1]))

-- reduce of views that are not one slice of their vector folds the elements in
-- the order of the list.  Some rows have fewer than 32 elements and some at
-- least 32, under up to three axes of an extent other than 1.  Some views are
-- backwards along some axes or repeat each element.
prop_reduceRows :: Property
prop_reduceRows =
  forAll (choose (0, 1)) $ \ long ->
  forAll (choose (1, 4)) $ \ short ->
  forAll (vectorOf 3 (choose (1, 3))) $ \ ds ->
  let n = 30 * long + short
      m = n * product ds
  in  forAll (vectorOf m (choose (0, 9))) $ \ xs ->
      let a = transpose [3, 2, 1, 0] (fromList (n : ds) xs) :: Array Int
          check x = reduce (flip (-)) 1 x
                    === scalar (foldl (flip (-)) 1 (toList x))
      in  conjoin (map check
                       [ a, rev [0, 3] a, rev [1] a
                       , stretch (2 : shapeL a)
                                 (reshape (1 : shapeL a) (rev [0] a))
                       , stretch (shapeL a ++ [2])
                                 (reshape (shapeL a ++ [1]) a) ])

-- allSameA evaluates no element of the view except by ==, to which it passes
-- each as stored, and reads none of an empty view.
prop_allSameALazy :: View -> Property
prop_allSameALazy v@(View sh _) =
  allSameA (mkView v (replicate (product sh) (undefined :: L))) === True

-- If no element of a view repeats, maximumA and minimumA compare none with
-- itself.  Of elements that differ in their first part and have no second, they
-- return the list's extrema.  Few random views are runs without a repeated
-- element, so one such view is checked each time.
prop_extremaPartial :: View -> Property
prop_extremaPartial v@(View sh _) =
  let is = viewIndices v
      pairs n = [ (i, error "compared with itself" :: Int) | i <- [0 .. n - 1] ]
      distinct = not (null is) && length (nub is) == length is
      extrema x l = fst (maximumA x) === maximum l
                    .&&. fst (minimumA x) === minimum l
      runs = slice [(0, 3), (1, 2)] (fromList [3, 4] (pairs 12))
  in  classify distinct "no element repeats" $
      extrema runs [1, 2, 5, 6, 9, 10 :: Int]
      .&&. if distinct then extrema (mkView v (pairs (product sh))) is
                       else property True

-- The two are one heap object; neither is forced.
samePtr :: a -> a -> Bool
samePtr a b = isTrue# (reallyUnsafePtrEquality# a b)

-- The vectors built from a boxed view hold the elements of its source, and not
-- thunks of their reads, which would keep the source vector alive.
prop_sameElems :: View -> Property
prop_sameElems v@(View sh _) =
  let n = product sh
      is = viewIndices v
      xs = map Just [0 .. n - 1]
      src = V.fromList xs
      x = mkView v xs
      DI.A (DG.A _ t) = x
      same ys = and [ Just True == (samePtr <$> V.indexM src i
                                            <*> V.indexM ys k)
                    | (k, i) <- zip [0 ..] is ]
      -- The control: an element read from the vector and from vector's copy of
      -- the vector is one heap object, unless the build tells them apart, as a
      -- coverage one can.
      ptrEq = n == 0 || Just True == (samePtr <$> V.indexM src 0
                                              <*> V.indexM (V.force src) 0)
  in  classify (not ptrEq) "pointer equality unavailable" $
      if not ptrEq then property True else
      conjoin $ map (uncurry counterexample)
        [ ("toVector", same (toVector x))
        , ("toVectorListT", same (V.concat (I.toVectorListT (shapeL x) t)))
        , ("normalize", same (toVector (normalize x))) ]

-- rnf forces every element of the view and no element outside it.
prop_rnf :: View -> Property
prop_rnf v@(View sh _) =
  let n = product sh
      is = viewIndices v
  in  rnf (mkViewOnly v) === ()
      .&&. (if null is then property True
            else forAll (elements is) $ \ i ->
                 failsWith "inside the view"
                   (rnf (mkView v [ if j == i then error "inside the view"
                                    else j
                                  | j <- [0 .. n - 1] ])))

-- rnf forces the first and the last element of each run of a view, and no
-- element between the runs.
prop_rnfRuns :: Property
prop_rnfRuns =
  forAll (choose (2, 3)) $ \ r ->
  forAll (choose (4, 6)) $ \ n ->
  forAll (choose (0, r - 1)) $ \ i ->
  forAll (elements [1, n]) $ \ j ->
  let runs bad = slice [(0, r), (1, n)] $ fromList [r, n + 2]
                   [ if k == bad then error "inside the view"
                     else if m == 0 || m > n then error "between the runs"
                     else k
                   | k <- [0 .. r * (n + 2) - 1], let m = k `mod` (n + 2) ]
                 :: Array Int
  in  rnf (runs (-1)) === ()
      .&&. failsWith "inside the view" (rnf (runs (i * (n + 2) + j)))

-- Converting to the other boxings and back gives the view's elements and forces
-- no element outside the view.  The converted vector is no longer than the
-- view.
prop_convert :: View -> Property
prop_convert v =
  let x = mkViewOnly v
      l = toList x
      u = convert x :: DU.Array Int
      s = convert x :: DS.Array Int
  in  DU.toList u === l .&&. DS.toList s === l
      .&&. toList (convert u :: Array Int) === l
      .&&. toList (convert s :: Array Int) === l
      .&&. convertE u === Right (convert u :: Array Int)
      .&&. convertE s === Right (convert s :: Array Int)
      .&&. convertE u === Right (convert u :: DS.Array Int)
      .&&. convertE s === Right (convert s :: DU.Array Int)
      .&&. VU.length (valuesG (convert u :: G.Array VU.Vector Int)) <= length l
      .&&. VS.length (valuesG (convert s :: G.Array VS.Vector Int)) <= length l

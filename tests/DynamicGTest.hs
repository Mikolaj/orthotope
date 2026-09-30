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

{-# LANGUAGE AllowAmbiguousTypes #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
-- The properties of Dynamic arrays, through DynamicG at the boxed, Storable,
-- Unboxed and list instances of Vector.  All but prop_rotate are over random
-- views.  The elements are Ints, and at Storable and Unboxed also Word8s,
-- except in prop_allSameA, whose elements are Doubles.  The list instance runs
-- the generic code with the methods of the lists.
module DynamicGTest(test) where

import Data.Array.DynamicG
import qualified Data.Array.Internal as I
import qualified Data.Array.Internal.DynamicG as DG
import Data.Array.Internal.DynamicS ()
import Data.Array.Internal.DynamicU ()
import qualified Data.Vector as V
import qualified Data.Vector.Storable as VS
import qualified Data.Vector.Unboxed as VU
import Data.Word (Word8)
import Foreign.Storable (Storable)
import Test.Framework (Test, testGroup)
import Test.QuickCheck
  ( Arbitrary (..), Property, choose, conjoin, elements, forAll, shrinkList
  , vectorOf, (.&&.), (===), (==>) )
import Views (Elem, View (..), genShape, mkViewG, mkViewUpTo, testPropertyN)

test :: Test
test = testGroup "DynamicG" $
  backends @Int True ++ [testGroup "Word8" (unboxedBackends @Word8 False)]

-- The properties at each instance of Vector, with elements of an Elem type.
-- prop_allSameA, whose elements are Doubles, runs if asked for.
backends :: forall a . (Elem a, Storable a, VU.Unbox a) => Bool -> [Test]
backends nan =
  [backend @V.Vector @a nan "boxed"] ++ unboxedBackends @a nan
  ++ [backend @[] @a nan "list"]

-- The properties at the Storable and Unboxed instances, whose code depends on
-- the element type.  The boxed and list instances access the elements only
-- through the methods of their classes, which the Int elements exercise as
-- well.
unboxedBackends :: forall a . (Elem a, Storable a, VU.Unbox a) =>
                   Bool -> [Test]
unboxedBackends nan =
  [ backend @VS.Vector @a nan "Storable"
  , backend @VU.Vector @a nan "Unboxed"
  ]

backend :: forall v a . ( I.Vector v, I.VecElem v a, I.VecElem v Double
                        , Elem a, Eq (v a) ) =>
           Bool -> String -> Test
backend nan n = testGroup n $
  [ testPropertyN "prop_allSameA" (prop_allSameA @v) | nan ] ++
  [ testPropertyN "prop_toList" (prop_toList @v @a)
  , testPropertyN "prop_rotate" (prop_rotate @v @a)
  ]

-- allSameA agrees with allSame on the list, NaN included, over random elements
-- and with each element of the source in turn different from the rest.  With
-- only the random ones, about half of the runs miss a walk that skips one
-- element.
prop_allSameA :: forall v . (I.Vector v, I.VecElem v Double) => View -> Property
prop_allSameA v@(View sh _) =
  forAll (elements [[1], [0 / 0], [1, 2], [0 / 0, 1],
                    [1, 1, 1, 2 :: Double]]) $ \ pool ->
  forAll (vectorOf n (elements pool)) $ \ xs ->
  conjoin $ agrees xs : [ agrees [if j == i then 2 else 1 | j <- [1 .. n]]
                        | i <- [1 .. n] ]
  where
    n = product sh
    agrees xs = allSameA x === I.allSame (toList x)
      where x = mkViewG v xs :: Array v Double

-- Every index of the shape, in order.
indices :: [Int] -> [[Int]]
indices sh = mapM (\ s -> [0 .. s - 1]) sh

-- The element of the array at the index.
at :: (I.Vector v, I.VecElem v a) => Array v a -> [Int] -> a
at x is = unScalar (foldl (\ a i -> index a i) x is)

-- toList, toVector and the vectors toVectorListT lists agree with indexing the
-- view element by element.
prop_toList :: forall v a . (I.Vector v, I.VecElem v a, Elem a) =>
               View -> Property
prop_toList v =
  let x = mkViewUpTo v :: Array v a
      l = map (at x) (indices (shapeL x))
      DG.A xsh tx = x
  in  toList x === l .&&. I.vToList (toVector x) === l
      .&&. concatMap I.vToList (I.toVectorListT xsh tx) === l

-- A call of rotate on an array of shape osh ++ h : t, rotating it k times
-- along dimension length osh.
data RotateCase = RotateCase [Int] Int [Int] Int
  deriving Show

instance Arbitrary RotateCase where
  arbitrary = RotateCase <$> genShape 2 <*> choose (0, 4) <*> genShape 2
                         <*> choose (0, 12)
  shrink (RotateCase osh h t k) =
    [ RotateCase osh' h t k | osh' <- shrinkList shrinkExtent osh ] ++
    [ RotateCase osh h' t k | h' <- shrinkExtent h ] ++
    [ RotateCase osh h t' k | t' <- shrinkList shrinkExtent t ] ++
    [ RotateCase osh h t k' | k' <- shrinkExtent k ]

shrinkExtent :: Int -> [Int]
shrinkExtent = filter (>= 0) . shrink

-- rotate agrees with a model on lists: the i'th of the k rotations of a
-- subarray is the subarray rotated left by k-1-i rows.  An array whose
-- elements, 1 to n, the type cannot hold, past 255 in Word8, is discarded,
-- because repeated elements could hide a misplaced one.
prop_rotate :: forall v a . (I.Vector v, I.VecElem v a, Elem a, Eq (v a)) =>
               RotateCase -> Property
prop_rotate (RotateCase osh h t k) =
  let m = product t
      n = product (osh ++ h : t)
      xs = map fromIntegral [1 .. n] :: [a]
      rows ys = [ take m (drop (i * m) ys) | i <- [0 .. h - 1] ]
      rotL j rs = let j' = j `mod` max 1 h in drop j' rs ++ take j' rs
      rot ys = concat [ concat (rotL (k - 1 - i) (rows ys))
                      | i <- [0 .. k - 1] ]
      subs = [ take (h * m) (drop (j * h * m) xs)
             | j <- [0 .. product osh - 1] ]
  in  map toInteger xs == [1 .. toInteger n] ==>
      rotate (length osh) k (fromList (osh ++ h : t) xs :: Array v a)
      === fromList (osh ++ k : h : t) (concatMap rot subs)

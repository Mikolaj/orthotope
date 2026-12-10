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

-- The type arguments of every operation whose order of type variables changed
-- since 0.1.8.0, and of some whose constraints did, applied in the order issue
-- 11 (https://github.com/augustss/orthotope/issues/11) asks for, the shape or
-- rank before the element type, so that this module compiles only while that
-- order holds.
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE TypeApplications #-}
module TypeAppTest(test) where

import qualified Data.Array.Dynamic as D
import qualified Data.Array.Ranked as R
import qualified Data.Array.RankedG as RG
import qualified Data.Array.RankedS as RS
import qualified Data.Array.RankedU as RU
import qualified Data.Array.Shaped as S
import qualified Data.Array.ShapedG as SG
import qualified Data.Array.ShapedS as SS
import qualified Data.Array.ShapedU as SU
import qualified Data.Vector as V
import qualified Data.Vector.Storable as VS
import qualified Data.Vector.Unboxed as VU
import Test.Framework (Test, testGroup)
import Test.Framework.Providers.HUnit (testCase)
import Test.HUnit (assertEqual)

test :: Test
test = testGroup "TypeApp"
  [ testCase "order" $ do
      assertEqual "S" [0, 0, 0, 0, 0]
        (S.toList (S.stretchOuter @5 (S.constant 0 :: S.Array '[1, 1] Int)))
      assertEqual "SS" [0, 0, 0, 0, 0]
        (SS.toList (SS.stretchOuter @5 (SS.constant 0 :: SS.Array '[1, 1] Int)))
      assertEqual "SU" [0, 0, 0, 0, 0]
        (SU.toList (SU.stretchOuter @5 (SU.constant 0 :: SU.Array '[1, 1] Int)))
  , testCase "index" $ do
      assertEqual "SS" [3, 4]
        (SS.toList (SS.index @3 @'[2] @Int
                      (SS.fromList [1 .. 6] :: SS.Array '[3, 2] Int) 1))
      assertEqual "SU" [3, 4]
        (SU.toList (SU.index @3 @'[2] @Int
                      (SU.fromList [1 .. 6] :: SU.Array '[3, 2] Int) 1))
      assertEqual "RS" [3, 4]
        (RS.toList (RS.index @1 @Int
                      (RS.fromList [3, 2] [1 .. 6] :: RS.Array 2 Int) 1))
      assertEqual "RU" [3, 4]
        (RU.toList (RU.index @1 @Int
                      (RU.fromList [3, 2] [1 .. 6] :: RU.Array 2 Int) 1))
      assertEqual "RG" [3, 4]
        (RG.toList (RG.index @1 @V.Vector @Int
                      (RG.fromList [3, 2] [1 .. 6] :: RG.Array 2 V.Vector Int)
                      1))
  , testCase "reshape" $ do
      assertEqual "R" [3, 1, 2]
        (R.shapeL (R.reshape @3 @2 @Int [3, 1, 2]
                     (R.fromList [3, 2] [1 .. 6])))
      assertEqual "RS" [3, 1, 2]
        (RS.shapeL (RS.reshape @3 @2 @Int [3, 1, 2]
                      (RS.fromList [3, 2] [1 .. 6])))
      assertEqual "RU" [3, 1, 2]
        (RU.shapeL (RU.reshape @3 @2 @Int [3, 1, 2]
                      (RU.fromList [3, 2] [1 .. 6])))
      assertEqual "RG" [3, 1, 2]
        (RG.shapeL (RG.reshape @3 @2 @V.Vector @Int [3, 1, 2]
                      (RG.fromList [3, 2] [1 .. 6])))
  , testCase "window" $ do
      assertEqual "R" [2, 2, 2]
        (R.shapeL (R.window @3 @2 @Int [2] (R.fromList [3, 2] [1 .. 6])))
      assertEqual "RS" [2, 2, 2]
        (RS.shapeL (RS.window @3 @2 @Int [2] (RS.fromList [3, 2] [1 .. 6])))
      assertEqual "RU" [2, 2, 2]
        (RU.shapeL (RU.window @3 @2 @Int [2] (RU.fromList [3, 2] [1 .. 6])))
      assertEqual "RG" [2, 2, 2]
        (RG.shapeL (RG.window @3 @2 @V.Vector @Int [2]
                      (RG.fromList [3, 2] [1 .. 6])))
  , testCase "pad" $ do
      assertEqual "R" [0, 1, 2, 0]
        (R.toList (R.pad @1 @Int [(1, 1)] 0 (R.fromList [2] [1, 2])))
      assertEqual "RS" [0, 1, 2, 0]
        (RS.toList (RS.pad @1 @Int [(1, 1)] 0 (RS.fromList [2] [1, 2])))
      assertEqual "RU" [0, 1, 2, 0]
        (RU.toList (RU.pad @1 @Int [(1, 1)] 0 (RU.fromList [2] [1, 2])))
  , testCase "ravel" $ do
      assertEqual "SG" [1, 2, 3, 4, 5, 6]
        (SG.toList (SG.ravel @'[2] @3 @V.Vector @V.Vector @Int
                      (SG.fromList [SG.fromList [1, 2], SG.fromList [3, 4],
                                    SG.fromList [5, 6]])))
      assertEqual "RS" [1 .. 6]
        (RS.toList (RS.ravel @1 @Int
                      (RS.unravel (RS.fromList [3, 2] [1 .. 6]))))
      assertEqual "RU" [1 .. 6]
        (RU.toList (RU.ravel @1 @Int
                      (RU.unravel (RU.fromList [3, 2] [1 .. 6]))))
      assertEqual "RG" [1 .. 6]
        (RG.toList (RG.ravel @1 @V.Vector @V.Vector @Int
                      (RG.unravel (RG.fromList [3, 2] [1 .. 6]))))
      assertEqual "SS" [1 .. 6]
        (SS.toList (SS.ravel @'[2] @3 @Int (SS.unravel (SS.fromList [1 .. 6]))))
      assertEqual "SU" [1 .. 6]
        (SU.toList (SU.ravel @'[2] @3 @Int (SU.unravel (SU.fromList [1 .. 6]))))
  , testCase "fromVector" $ do
      assertEqual "RS" [1 .. 6]
        (RS.toList (RS.fromVector @2 @Int [3, 2] (VS.fromList [1 .. 6])))
      assertEqual "RU" [1 .. 6]
        (RU.toList (RU.fromVector @2 @Int [3, 2] (VU.fromList [1 .. 6])))
  , testCase "toVector" $ do
      assertEqual "SS" (VS.fromList [1 .. 6])
        (SS.toVector @'[3, 2] @Int (SS.fromList [1 .. 6]))
      assertEqual "SU" (VU.fromList [1 .. 6])
        (SU.toVector @'[3, 2] @Int (SU.fromList [1 .. 6]))
      assertEqual "RG" (V.fromList [1 .. 6])
        (RG.toVector @2 @V.Vector @Int (RG.fromList [3, 2] [1 .. 6]))
      assertEqual "SG" (V.fromList [1 .. 6])
        (SG.toVector @'[3, 2] @V.Vector @Int (SG.fromList [1 .. 6]))
  , testCase "stride" $
      assertEqual "RG" [1, 3]
        (RG.toList (RG.stride @1 @V.Vector @Int [2] (RG.fromList [4] [1 .. 4])))
  , testCase "rerank2" $
      assertEqual "RG" [11, 22]
        (RG.toList (RG.rerank2 @1 @0 @0 @V.Vector @Int @Int @Int
                      (RG.zipWithA (+)) (RG.fromList [2] [1, 2])
                      (RG.fromList [2] [10, 20])))
  , testCase "traverseA" $ do
      assertEqual "D" (Just [2, 3])
        ((\ a -> D.toList a) <$> D.traverseA @Int @Int @Maybe
                                   (Just . succ) (D.fromList [2] [1, 2]))
      assertEqual "R" (Just [2, 3])
        ((\ a -> R.toList a) <$> R.traverseA @1 @Int @Int @Maybe
                                   (Just . succ) (R.fromList [2] [1, 2]))
      assertEqual "S" (Just [2, 3])
        ((\ a -> S.toList a) <$> S.traverseA @'[2] @Int @Int @Maybe
                                   (Just . succ) (S.fromList [1, 2]))
  , testCase "toList" $ do
      assertEqual "RS" [1 .. 6]
        (RS.toList @2 @Int (RS.fromList [3, 2] [1 .. 6]))
      assertEqual "RU" [1 .. 6]
        (RU.toList @2 @Int (RU.fromList [3, 2] [1 .. 6]))
      assertEqual "RG" [1 .. 6]
        (RG.toList @2 @V.Vector @Int (RG.fromList [3, 2] [1 .. 6]))
      assertEqual "SG" [1 .. 6]
        (SG.toList @'[3, 2] @V.Vector @Int (SG.fromList [1 .. 6]))
  , testCase "normalize" $ do
      assertEqual "RS" [1 .. 6]
        (RS.toList (RS.normalize @2 @Int (RS.fromList [3, 2] [1 .. 6])))
      assertEqual "RU" [1 .. 6]
        (RU.toList (RU.normalize @2 @Int (RU.fromList [3, 2] [1 .. 6])))
      assertEqual "RG" [1 .. 6]
        (RG.toList (RG.normalize @2 @V.Vector @Int
                      (RG.fromList [3, 2] [1 .. 6])))
      assertEqual "SS" [1 .. 6]
        (SS.toList (SS.normalize @'[3, 2] @Int (SS.fromList [1 .. 6])))
      assertEqual "SU" [1 .. 6]
        (SU.toList (SU.normalize @'[3, 2] @Int (SU.fromList [1 .. 6])))
      assertEqual "SG" [1 .. 6]
        (SG.toList (SG.normalize @'[3, 2] @V.Vector @Int
                      (SG.fromList [1 .. 6])))
  , testCase "constant" $ do
      assertEqual "RS" [7, 7]
        (RS.toList (RS.constant @2 @Int [2, 1] 7))
      assertEqual "RU" [7, 7]
        (RU.toList (RU.constant @2 @Int [2, 1] 7))
  , testCase "mapA" $ do
      assertEqual "R" [2, 4 .. 12]
        (R.toList (R.mapA @2 @Int @Int (* 2) (R.fromList [3, 2] [1 .. 6])))
      assertEqual "RS" [2, 4 .. 12]
        (RS.toList (RS.mapA @2 @Int @Int (* 2) (RS.fromList [3, 2] [1 .. 6])))
      assertEqual "RU" [2, 4 .. 12]
        (RU.toList (RU.mapA @2 @Int @Int (* 2) (RU.fromList [3, 2] [1 .. 6])))
      assertEqual "RG" [2, 4 .. 12]
        (RG.toList (RG.mapA @2 @V.Vector @Int @Int (* 2)
                      (RG.fromList [3, 2] [1 .. 6])))
      assertEqual "SS" [2, 4 .. 12]
        (SS.toList (SS.mapA @'[3, 2] @Int @Int (* 2) (SS.fromList [1 .. 6])))
      assertEqual "SU" [2, 4 .. 12]
        (SU.toList (SU.mapA @'[3, 2] @Int @Int (* 2) (SU.fromList [1 .. 6])))
      assertEqual "SG" [2, 4 .. 12]
        (SG.toList (SG.mapA @'[3, 2] @V.Vector @Int @Int (* 2)
                      (SG.fromList [1 .. 6])))
  , testCase "zipWithA" $ do
      assertEqual "R" [2, 4 .. 12]
        (R.toList (R.zipWithA @2 @Int @Int @Int
                     (+)
                     (R.fromList [3, 2] [1 .. 6])
                     (R.fromList [3, 2] [1 .. 6])))
      assertEqual "RS" [2, 4 .. 12]
        (RS.toList (RS.zipWithA @2 @Int @Int @Int
                      (+)
                      (RS.fromList [3, 2] [1 .. 6])
                      (RS.fromList [3, 2] [1 .. 6])))
      assertEqual "RU" [2, 4 .. 12]
        (RU.toList (RU.zipWithA @2 @Int @Int @Int
                      (+)
                      (RU.fromList [3, 2] [1 .. 6])
                      (RU.fromList [3, 2] [1 .. 6])))
      assertEqual "RG" [2, 4 .. 12]
        (RG.toList (RG.zipWithA @2 @V.Vector @Int @Int @Int
                      (+)
                      (RG.fromList [3, 2] [1 .. 6])
                      (RG.fromList [3, 2] [1 .. 6])))
      assertEqual "SS" [2, 4 .. 12]
        (SS.toList (SS.zipWithA @'[3, 2] @Int @Int @Int
                      (+)
                      (SS.fromList [1 .. 6])
                      (SS.fromList [1 .. 6])))
      assertEqual "SU" [2, 4 .. 12]
        (SU.toList (SU.zipWithA @'[3, 2] @Int @Int @Int
                      (+)
                      (SU.fromList [1 .. 6])
                      (SU.fromList [1 .. 6])))
      assertEqual "SG" [2, 4 .. 12]
        (SG.toList (SG.zipWithA @'[3, 2] @V.Vector @Int @Int @Int
                      (+)
                      (SG.fromList [1 .. 6])
                      (SG.fromList [1 .. 6])))
  , testCase "zipWith3A" $ do
      assertEqual "R" [3, 6 .. 18]
        (R.toList (R.zipWith3A @2 @Int @Int @Int @Int
                     (\ p q r -> p + q + r)
                     (R.fromList [3, 2] [1 .. 6])
                     (R.fromList [3, 2] [1 .. 6])
                     (R.fromList [3, 2] [1 .. 6])))
      assertEqual "RS" [3, 6 .. 18]
        (RS.toList (RS.zipWith3A @2 @Int @Int @Int @Int
                      (\ p q r -> p + q + r)
                      (RS.fromList [3, 2] [1 .. 6])
                      (RS.fromList [3, 2] [1 .. 6])
                      (RS.fromList [3, 2] [1 .. 6])))
      assertEqual "RU" [3, 6 .. 18]
        (RU.toList (RU.zipWith3A @2 @Int @Int @Int @Int
                      (\ p q r -> p + q + r)
                      (RU.fromList [3, 2] [1 .. 6])
                      (RU.fromList [3, 2] [1 .. 6])
                      (RU.fromList [3, 2] [1 .. 6])))
      assertEqual "RG" [3, 6 .. 18]
        (RG.toList (RG.zipWith3A @2 @V.Vector @Int @Int @Int @Int
                      (\ p q r -> p + q + r)
                      (RG.fromList [3, 2] [1 .. 6])
                      (RG.fromList [3, 2] [1 .. 6])
                      (RG.fromList [3, 2] [1 .. 6])))
      assertEqual "SS" [3, 6 .. 18]
        (SS.toList (SS.zipWith3A @'[3, 2] @Int @Int @Int @Int
                      (\ p q r -> p + q + r)
                      (SS.fromList [1 .. 6])
                      (SS.fromList [1 .. 6])
                      (SS.fromList [1 .. 6])))
      assertEqual "SU" [3, 6 .. 18]
        (SU.toList (SU.zipWith3A @'[3, 2] @Int @Int @Int @Int
                      (\ p q r -> p + q + r)
                      (SU.fromList [1 .. 6])
                      (SU.fromList [1 .. 6])
                      (SU.fromList [1 .. 6])))
      assertEqual "SG" [3, 6 .. 18]
        (SG.toList (SG.zipWith3A @'[3, 2] @V.Vector @Int @Int @Int @Int
                      (\ p q r -> p + q + r)
                      (SG.fromList [1 .. 6])
                      (SG.fromList [1 .. 6])
                      (SG.fromList [1 .. 6])))
  , testCase "append" $ do
      assertEqual "RS" [6, 2]
        (RS.shapeL (RS.append @2 @Int (RS.fromList [3, 2] [1 .. 6])
                      (RS.fromList [3, 2] [1 .. 6])))
      assertEqual "RU" [6, 2]
        (RU.shapeL (RU.append @2 @Int (RU.fromList [3, 2] [1 .. 6])
                      (RU.fromList [3, 2] [1 .. 6])))
      assertEqual "RG" [6, 2]
        (RG.shapeL (RG.append @2 @V.Vector @Int (RG.fromList [3, 2] [1 .. 6])
                      (RG.fromList [3, 2] [1 .. 6])))
      assertEqual "SS" [6, 2]
        (SS.shapeL (SS.append @'[2] @3 @3 @Int (SS.fromList [1 .. 6])
                      (SS.fromList [1 .. 6])))
      assertEqual "SU" [6, 2]
        (SU.shapeL (SU.append @'[2] @3 @3 @Int (SU.fromList [1 .. 6])
                      (SU.fromList [1 .. 6])))
      assertEqual "SG" [6, 2]
        (SG.shapeL (SG.append @'[2] @3 @3 @V.Vector @Int (SG.fromList [1 .. 6])
                      (SG.fromList [1 .. 6])))
  , testCase "concatOuter" $ do
      assertEqual "RS" [6, 2]
        (RS.shapeL (RS.concatOuter @2 @Int
                      (replicate 2 (RS.fromList [3, 2] [1 .. 6]))))
      assertEqual "RU" [6, 2]
        (RU.shapeL (RU.concatOuter @2 @Int
                      (replicate 2 (RU.fromList [3, 2] [1 .. 6]))))
      assertEqual "RG" [6, 2]
        (RG.shapeL (RG.concatOuter @2 @V.Vector @Int
                      (replicate 2 (RG.fromList [3, 2] [1 .. 6]))))
  , testCase "unravel" $ do
      assertEqual "RS" [[1, 2], [3, 4], [5, 6]]
        (map RS.toList (R.toList (RS.unravel @1 @Int
                                    (RS.fromList [3, 2] [1 .. 6]))))
      assertEqual "RU" [[1, 2], [3, 4], [5, 6]]
        (map RU.toList (R.toList (RU.unravel @1 @Int
                                    (RU.fromList [3, 2] [1 .. 6]))))
      assertEqual "RG" [[1, 2], [3, 4], [5, 6]]
        (map RG.toList (RG.toList (RG.unravel @1 @V.Vector @V.Vector @Int
                                     (RG.fromList [3, 2] [1 .. 6]))))
      assertEqual "SS" [[1, 2], [3, 4], [5, 6]]
        (map SS.toList (S.toList (SS.unravel @'[2] @3 @Int
                                    (SS.fromList [1 .. 6]))))
      assertEqual "SU" [[1, 2], [3, 4], [5, 6]]
        (map SU.toList (S.toList (SU.unravel @'[2] @3 @Int
                                    (SU.fromList [1 .. 6]))))
      assertEqual "SG" [[1, 2], [3, 4], [5, 6]]
        (map SG.toList (SG.toList (SG.unravel @'[2] @3 @V.Vector @V.Vector @Int
                                     (SG.fromList [1 .. 6]))))
  , testCase "reduce" $ do
      assertEqual "R" [21]
        (R.toList (R.reduce @2 @Int (+) 0 (R.fromList [3, 2] [1 .. 6])))
      assertEqual "RS" [21]
        (RS.toList (RS.reduce @2 @Int (+) 0 (RS.fromList [3, 2] [1 .. 6])))
      assertEqual "RU" [21]
        (RU.toList (RU.reduce @2 @Int (+) 0 (RU.fromList [3, 2] [1 .. 6])))
      assertEqual "RG" [21]
        (RG.toList (RG.reduce @2 @V.Vector @Int (+) 0
                      (RG.fromList [3, 2] [1 .. 6])))
      assertEqual "SS" [21]
        (SS.toList (SS.reduce @'[3, 2] @Int (+) 0 (SS.fromList [1 .. 6])))
      assertEqual "SU" [21]
        (SU.toList (SU.reduce @'[3, 2] @Int (+) 0 (SU.fromList [1 .. 6])))
      assertEqual "SG" [21]
        (SG.toList (SG.reduce @'[3, 2] @V.Vector @Int (+) 0
                      (SG.fromList [1 .. 6])))
  , testCase "foldrA" $ do
      assertEqual "R" [1 .. 6]
        (R.foldrA @2 @Int @[Int] (:) [] (R.fromList [3, 2] [1 .. 6]))
      assertEqual "RS" [1 .. 6]
        (RS.foldrA @2 @Int @[Int] (:) [] (RS.fromList [3, 2] [1 .. 6]))
      assertEqual "RU" [1 .. 6]
        (RU.foldrA @2 @Int @[Int] (:) [] (RU.fromList [3, 2] [1 .. 6]))
      assertEqual "RG" [1 .. 6]
        (RG.foldrA @2 @V.Vector @Int @[Int] (:) []
           (RG.fromList [3, 2] [1 .. 6]))
      assertEqual "SS" [1 .. 6]
        (SS.foldrA @'[3, 2] @Int @[Int] (:) [] (SS.fromList [1 .. 6]))
      assertEqual "SU" [1 .. 6]
        (SU.foldrA @'[3, 2] @Int @[Int] (:) [] (SU.fromList [1 .. 6]))
  , testCase "allSameA" $ do
      assertEqual "R" False
        (R.allSameA @2 @Int (R.fromList [3, 2] [1 .. 6]))
      assertEqual "RS" False
        (RS.allSameA @2 @Int (RS.fromList [3, 2] [1 .. 6]))
      assertEqual "RU" False
        (RU.allSameA @2 @Int (RU.fromList [3, 2] [1 .. 6]))
      assertEqual "RG" False
        (RG.allSameA @2 @V.Vector @Int (RG.fromList [3, 2] [1 .. 6]))
  , testCase "sumA" $ do
      assertEqual "R" 21
        (R.sumA @2 @Int (R.fromList [3, 2] [1 .. 6]))
      assertEqual "RS" 21
        (RS.sumA @2 @Int (RS.fromList [3, 2] [1 .. 6]))
      assertEqual "RU" 21
        (RU.sumA @2 @Int (RU.fromList [3, 2] [1 .. 6]))
      assertEqual "RG" 21
        (RG.sumA @2 @V.Vector @Int (RG.fromList [3, 2] [1 .. 6]))
      assertEqual "S" 21
        (S.sumA @'[3, 2] @Int (S.fromList [1 .. 6]))
      assertEqual "SS" 21
        (SS.sumA @'[3, 2] @Int (SS.fromList [1 .. 6]))
      assertEqual "SU" 21
        (SU.sumA @'[3, 2] @Int (SU.fromList [1 .. 6]))
      assertEqual "SG" 21
        (SG.sumA @'[3, 2] @V.Vector @Int (SG.fromList [1 .. 6]))
  , testCase "productA" $ do
      assertEqual "R" 720
        (R.productA @2 @Int (R.fromList [3, 2] [1 .. 6]))
      assertEqual "RS" 720
        (RS.productA @2 @Int (RS.fromList [3, 2] [1 .. 6]))
      assertEqual "RU" 720
        (RU.productA @2 @Int (RU.fromList [3, 2] [1 .. 6]))
      assertEqual "RG" 720
        (RG.productA @2 @V.Vector @Int (RG.fromList [3, 2] [1 .. 6]))
      assertEqual "S" 720
        (S.productA @'[3, 2] @Int (S.fromList [1 .. 6]))
      assertEqual "SS" 720
        (SS.productA @'[3, 2] @Int (SS.fromList [1 .. 6]))
      assertEqual "SU" 720
        (SU.productA @'[3, 2] @Int (SU.fromList [1 .. 6]))
      assertEqual "SG" 720
        (SG.productA @'[3, 2] @V.Vector @Int (SG.fromList [1 .. 6]))
  , testCase "maximumA" $ do
      assertEqual "R" 6
        (R.maximumA @2 @Int (R.fromList [3, 2] [1 .. 6]))
      assertEqual "RS" 6
        (RS.maximumA @2 @Int (RS.fromList [3, 2] [1 .. 6]))
      assertEqual "RU" 6
        (RU.maximumA @2 @Int (RU.fromList [3, 2] [1 .. 6]))
      assertEqual "RG" 6
        (RG.maximumA @2 @V.Vector @Int (RG.fromList [3, 2] [1 .. 6]))
      assertEqual "S" 6
        (S.maximumA @'[3, 2] @Int (S.fromList [1 .. 6]))
      assertEqual "SS" 6
        (SS.maximumA @'[3, 2] @Int (SS.fromList [1 .. 6]))
      assertEqual "SU" 6
        (SU.maximumA @'[3, 2] @Int (SU.fromList [1 .. 6]))
      assertEqual "SG" 6
        (SG.maximumA @'[3, 2] @V.Vector @Int (SG.fromList [1 .. 6]))
  , testCase "minimumA" $ do
      assertEqual "R" 1
        (R.minimumA @2 @Int (R.fromList [3, 2] [1 .. 6]))
      assertEqual "RS" 1
        (RS.minimumA @2 @Int (RS.fromList [3, 2] [1 .. 6]))
      assertEqual "RU" 1
        (RU.minimumA @2 @Int (RU.fromList [3, 2] [1 .. 6]))
      assertEqual "RG" 1
        (RG.minimumA @2 @V.Vector @Int (RG.fromList [3, 2] [1 .. 6]))
      assertEqual "S" 1
        (S.minimumA @'[3, 2] @Int (S.fromList [1 .. 6]))
      assertEqual "SS" 1
        (SS.minimumA @'[3, 2] @Int (SS.fromList [1 .. 6]))
      assertEqual "SU" 1
        (SU.minimumA @'[3, 2] @Int (SU.fromList [1 .. 6]))
      assertEqual "SG" 1
        (SG.minimumA @'[3, 2] @V.Vector @Int (SG.fromList [1 .. 6]))
  , testCase "anyA" $ do
      assertEqual "R" True
        (R.anyA @2 @Int (> 5) (R.fromList [3, 2] [1 .. 6]))
      assertEqual "RS" True
        (RS.anyA @2 @Int (> 5) (RS.fromList [3, 2] [1 .. 6]))
      assertEqual "RU" True
        (RU.anyA @2 @Int (> 5) (RU.fromList [3, 2] [1 .. 6]))
      assertEqual "RG" True
        (RG.anyA @2 @V.Vector @Int (> 5) (RG.fromList [3, 2] [1 .. 6]))
      assertEqual "SG" True
        (SG.anyA @'[3, 2] @V.Vector @Int (> 5) (SG.fromList [1 .. 6]))
  , testCase "allA" $ do
      assertEqual "R" True
        (R.allA @2 @Int (> 0) (R.fromList [3, 2] [1 .. 6]))
      assertEqual "RS" True
        (RS.allA @2 @Int (> 0) (RS.fromList [3, 2] [1 .. 6]))
      assertEqual "RU" True
        (RU.allA @2 @Int (> 0) (RU.fromList [3, 2] [1 .. 6]))
      assertEqual "RG" True
        (RG.allA @2 @V.Vector @Int (> 0) (RG.fromList [3, 2] [1 .. 6]))
      assertEqual "SG" True
        (SG.allA @'[3, 2] @V.Vector @Int (> 0) (SG.fromList [1 .. 6]))
  , testCase "generate" $ do
      assertEqual "SS" [0, 1, 1, 2]
        (SS.toList (SS.generate @'[2, 2] @Int sum))
      assertEqual "SU" [0, 1, 1, 2]
        (SU.toList (SU.generate @'[2, 2] @Int sum))
  ]

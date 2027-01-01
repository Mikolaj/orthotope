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

{-# OPTIONS_GHC -Wno-orphans #-}
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE CPP #-}
{-# LANGUAGE ConstraintKinds #-}
{-# LANGUAGE DeriveDataTypeable #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE ExplicitForAll #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE RoleAnnotations #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE UndecidableInstances #-}
-- A workaround for https://gitlab.haskell.org/ghc/ghc/-/work_items/23050, which
-- can go once the supported GHCs have its fix.  DynamicS says more.
#if MIN_VERSION_GLASGOW_HASKELL(9,6,3,0)
{-# OPTIONS_GHC -fno-polymorphic-specialisation #-}
#endif
module Data.Array.Internal.DynamicU(
  Array(..), Vector, ShapeL, Unbox,
  size, shapeL, rank,
  toList, fromList, toVector, fromVector,
  normalize, force,
  scalar, unScalar, constant,
  reshape, stretch, stretchOuter, transpose,
  index, pad,
  mapA, zipWithA, zipWith3A, zipWith4A, zipWith5A,
  append, concatOuter,
  ravel, unravel,
  window, stride, rotate,
  slice, rerank, rerank2, rev,
  reduce, foldrA, traverseA,
  allSameA,
  sumA, productA, maximumA, minimumA,
  anyA, allA,
  broadcast,
  update,
  generate, iterateN, iota,
  ) where
import Control.DeepSeq hiding (force)
import Data.Coerce (coerce)
import Data.Data (Data)
import qualified Data.Vector.Unboxed as V
import qualified Data.Vector.Unboxed.Mutable as MV
import GHC.Generics (Generic)
import GHC.Stack (HasCallStack)
import Test.QuickCheck hiding (generate)
import Text.PrettyPrint.HughesPJClass hiding ((<>))

import Data.Array.Internal (ReadMode(..), ShapeL, Vector(..), genericAll,
                            genericAny, genericConcatPadN, genericFillInto,
                            genericFoldlFrom, genericFoldlTail,
                            genericMapStrided, genericUnsafeConcatN,
                            genericUnsafeConcatViewsN, genericUnsafeFillStrided)
import qualified Data.Array.Internal.Dynamic as D
import qualified Data.Array.Internal.DynamicG as G

type Unbox = V.Unbox

instance Vector V.Vector where
  type VecElem V.Vector = Unbox
  -- The point-free methods below are so for the reason given at the boxed
  -- instance in Data.Array.Internal.Dynamic.
  --
  -- A write into a vector of one element replaces vector's singleton,
  -- which fills through its stream loop.  With the write, on GHC HEAD
  -- 10.1.20260918 (2026-10-16), Unboxed scalar, constant, reduce at [3, 3],
  -- rerank2.one and single-row zips ran 12 to 27 fewer instructions a call,
  -- and Unboxed rerank at [3, 3] 31 to 33 fewer.  The write stands in for the
  -- SpecConstr that -O1 leaves off: on GHC HEAD 10.1.20261019 (2026-10-24)
  -- with vector patched as issues 570, 571 and 575 propose and -fspec-constr,
  -- scalar and constant ran up to 5 more instructions a call than through
  -- singleton, and reduce up to 23 more.  The write leaves a DoNotUnboxLazy
  -- component of a pair unevaluated, while singleton's elemseq forces it
  -- (https://github.com/haskell/vector/issues/575).
  --
  -- With the bang, the element is computed before the vector is allocated.  On
  -- GHC HEAD 10.1.20261120 (2026-12-30), Unboxed scalar then ran 5 fewer
  -- instructions a call, and rerank at [3, 3] 10 to 18 fewer.
  --
  -- INLINE: with INLINABLE, on GHC HEAD 10.1.20260918 (2026-10-16), the
  -- specialisation benchmark's summed Shaped reduce at [3, 3] and of an empty
  -- array ran 5 more instructions a call, 1 to 3%, and Dynamic and Ranked
  -- rerank at [3, 3] 6 to 8 fewer, 0.2%.
  {-# INLINE vSingleton #-}
  vSingleton !a = V.create $ do
    v <- MV.unsafeNew 1
    MV.unsafeWrite v 0 a
    return v
  -- vFold and vProduct fold over the indices and read each element as stored,
  -- like vAll and vAny, which stands in for the SpecConstr that -O1 leaves
  -- off.  Compared with vector's, on GHC HEAD 10.1.20261019 (2026-10-24), the
  -- specialisation benchmark's reduce, productA and sumA, whose vSum then
  -- folded so too, ran 8 to 10 fewer instructions a call at [3, 3], 1.4 to
  -- 1.5%, and 1 fewer an element at [400, 500], 14%.  With -fspec-constr they
  -- ran the same number, except reduce at [3, 3], 2 more.
  {-# INLINE vFold #-}
  vFold = genericFoldlFrom ReadAsStored 0
  -- vSum walks the vector's tail ('genericFoldlTail'), which adds no offset to
  -- an index at each element.  In a fold over the indices, inlined into the
  -- walk of a view's runs, the sum of offset and index took a register that the
  -- NCG spilled and reloaded at every element.  With that fold, on GHC HEAD
  -- 10.1.20261120 (2026-12-17), Unboxed sumA of 200 runs of 1000 Word8s ran
  -- 1.60 times the instructions and 1.79 times the cycles in a separate test
  -- program.
  --
  -- vProduct still folds over the indices.  With the walk of the tail, the
  -- specialisation benchmark's productA of a large view ran fewer instructions
  -- but took the same number of cycles at Double, Word8 and Int16, on Zen 3
  -- and the same GHC (2026-12-18), and on GHC 9.12.4 it allocates more.  With
  -- vFold, vAll and vAny walking the tail, reduce of Unboxed Doubles ran up to
  -- 7.8% more instructions and allSameA of Bools 6.3%.
  --
  -- On GHC 9.12.4 (2026-12-18), with the walk of the tail, Unboxed sumA of
  -- the benchmark's large strided view allocated 64 more bytes an element
  -- than boxed sumA, while with the fold over the indices it allocated the
  -- same.  With the walk, sumA of Word8s and Int16s allocated 40 to 60 more.
  -- GHC 9.14.2 and GHC HEAD 10.1.20261120 met BenchViewsTest's bound there.
  -- GHCs before 9.12 are assumed, without a run, to allocate as 9.12.4 does.
  -- The cost is accepted for the gain on later compilers, and BenchViewsTest
  -- exempts those rows on GHCs before 9.14.
  {-# INLINABLE vSum #-}
  vSum = genericFoldlTail (+) 0
  {-# INLINABLE vProduct #-}
  vProduct = genericFoldlFrom ReadAsStored 0 (*) 1
  -- vAll and vAny read like those of the boxed instance, which stands in for
  -- the SpecConstr that -O1 leaves off.  On GHC HEAD 10.1.20261019 (2026-10-24)
  -- with vector patched as issues 570, 571 and 575 propose, the specialisation
  -- benchmark's allA and anyA ran up to 12 fewer instructions a call at [3, 3]
  -- than through vector's, and up to 1 fewer an element at [400, 500], up to
  -- 11%, and with -fspec-constr up to 2 more a call at [3, 3].  They lack the
  -- bangs of the boxed instance, because with those the loop of anyA on a large
  -- view ended in two jumps and ran 9 instructions an element instead of 8, on
  -- GHC HEAD 10.1.20261120 (2026-12-26).
  {-# INLINE vAll #-}
  vAll = genericAll ReadAsStored
  {-# INLINE vAny #-}
  vAny = genericAny ReadAsStored
  {-# INLINE vUnsafeFillStrided #-}
  vUnsafeFillStrided = genericUnsafeFillStrided 16
  {-# INLINE vUnsafeConcatViewsN #-}
  vUnsafeConcatViewsN = genericUnsafeConcatViewsN (genericFillInto 16)
  -- For the limit of 256 elements, see 'genericMapStrided'.
  {-# INLINE vMapStrided #-}
  vMapStrided = genericMapStrided ReadAsStored (\ n _ -> n < 256)
  {-# INLINE vConcatPadN #-}
  vConcatPadN = genericConcatPadN (genericFillInto 16)
  {-# INLINE vUnsafeConcatN #-}
  vUnsafeConcatN = genericUnsafeConcatN

type role Array nominal
newtype Array a = A { unA :: G.Array V.Vector a }
  deriving (Pretty, Generic, Data)

-- Through Generic, so that rnf evaluates the shape, the strides and the offset
-- fully, and the vector to weak head normal form, as vector's rnf does.  It
-- evaluates no element, so a DoNotUnboxLazy element stays as stored.
instance NFData (Array a)

-- Point-free, like the point-free wrappers and instance methods below, for the
-- reason given at the Show instance of Data.Array.Internal.Dynamic.
instance (Show a, Unbox a) => Show (Array a) where
  {-# INLINE showsPrec #-}
  showsPrec p = showsPrec p . unA

instance (Read a, Unbox a) => Read (Array a) where
  {-# INLINABLE readsPrec #-}
  readsPrec p s = [(A a, r) | (a, r) <- readsPrec p s]

instance Eq (G.Array V.Vector a) => Eq (Array a) where
  {-# INLINE (==) #-}
  x == y = unA x == unA y

instance Ord (G.Array V.Vector a) => Ord (Array a) where
  {-# INLINE compare #-}
  compare x y = compare (unA x) (unA y)

-- Not G.size . unA: see Data.Array.Internal.Dynamic's size.
--
-- | The number of elements in the array.
size :: Array a -> Int
size = product . shapeL

-- | The shape of an array, i.e., a list of the sizes of its dimensions.
-- In the linearization of the array the outermost (i.e. first list element)
-- varies most slowly.
-- O(1) time.
{-# INLINE shapeL #-}
shapeL :: Array a -> ShapeL
shapeL = G.shapeL . unA

-- | The rank of an array, i.e., the number of dimensions it has.
-- O(1) time.
{-# INLINE rank #-}
rank :: Array a -> Int
rank = G.rank . unA

-- | Index into an array.  Fails if the array has rank 0 or if the index is out of bounds.
-- O(1) time.
{-# INLINE index #-}
index :: (HasCallStack) => Array a -> Int -> Array a
index a = A . G.index (unA a)

-- | Convert to a list with the elements in the linearization order.
-- O(n) time.
{-# INLINE toList #-}
toList :: (Unbox a) => Array a -> [a]
toList = G.toList . unA

-- | Convert from a list with the elements given in the linearization order.
-- Fails if the given shape does not have the same number of elements as the list.
-- O(n) time.
{-# INLINE fromList #-}
fromList :: (HasCallStack, Unbox a) => ShapeL -> [a] -> Array a
fromList ss = A . G.fromList ss

-- | Convert to a vector with the elements in the linearization order.
-- O(n) or O(1) time (the latter if the vector is already in the linearization order).
-- The O(1) result can be a slice of a larger vector, which it keeps alive;
-- 'force' the array first to get a vector of just its elements.
{-# INLINE toVector #-}
toVector :: (Unbox a) => Array a -> V.Vector a
toVector = G.toVector . unA

-- | Convert from a vector with the elements given in the linearization order.
-- Fails if the given shape does not have the same number of elements as the
-- vector.
-- O(1) time.
{-# INLINE fromVector #-}
fromVector :: (HasCallStack, Unbox a) => ShapeL -> V.Vector a -> Array a
fromVector ss = A . G.fromVector ss

-- | Make sure the underlying vector is in the linearization order.
-- If the elements already lie in that order in one part of the vector, the
-- result shares that part and keeps the whole vector alive; 'force' copies them
-- out.
-- This is semantically an identity function, but can have big performance
-- implications.
-- O(n) or O(1) time.
{-# INLINE normalize #-}
normalize :: (Unbox a) => Array a -> Array a
normalize = A . G.normalize . unA

-- | Copy the elements of the array into a new vector, in the linearization
-- order.  The result shares no storage with another array.  This is especially
-- useful for a view of a large array, such as @'index' a 0@, which keeps all of
-- the vector of @a@ alive.  Forcing it copies only the elements of the view and
-- allows the large vector to be garbage collected, if nothing else refers to
-- it.
-- O(n) time.
{-# INLINE force #-}
force :: (Unbox a) => Array a -> Array a
force = A . G.force . unA

-- | Change the shape of an array.  Fails if the arrays have different number of elements.
-- O(n) or O(1) time.
{-# INLINE reshape #-}
reshape :: (HasCallStack, Unbox a) => ShapeL -> Array a -> Array a
reshape s = A . G.reshape s . unA

-- | Change the size of dimensions with size 1.  These dimensions can be changed
-- to any size.
-- All other dimensions must remain the same.
-- O(1) time.
{-# INLINE stretch #-}
stretch :: (HasCallStack) => ShapeL -> Array a -> Array a
stretch s = A . G.stretch s . unA

-- | Change the size of the outermost dimension by replication.
-- Fails if the outermost dimension is not 1 or the size is negative.
{-# INLINE stretchOuter #-}
stretchOuter :: (HasCallStack) => Int -> Array a -> Array a
stretchOuter s = A . G.stretchOuter s . unA

-- | Convert a value to a scalar (rank 0) array.
-- O(1) time.
{-# INLINE scalar #-}
scalar :: (Unbox a) => a -> Array a
scalar = A . G.scalar

-- | Convert a scalar (rank 0) array to a value.
-- Fails if the array is not a scalar.
-- O(1) time.
{-# INLINE unScalar #-}
unScalar :: (HasCallStack, Unbox a) => Array a -> a
unScalar = G.unScalar . unA

-- | Make an array with all elements having the same value.
-- O(1) time.
{-# INLINE constant #-}
constant :: (HasCallStack, Unbox a) => ShapeL -> a -> Array a
constant sh = A . G.constant sh

-- | Map over the array elements.
-- O(n) time.
{-# INLINE mapA #-}
mapA :: (Unbox a, Unbox b) => (a -> b) -> Array a -> Array b
mapA f = A . G.mapA f . unA

-- | Combine the elements of two arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWithA #-}
zipWithA :: (HasCallStack, Unbox a, Unbox b, Unbox c) =>
            (a -> b -> c) -> Array a -> Array b -> Array c
zipWithA f a b = A $ G.zipWithA f (unA a) (unA b)

-- | Combine the elements of three arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWith3A #-}
zipWith3A :: (HasCallStack, Unbox a, Unbox b, Unbox c, Unbox d) =>
             (a -> b -> c -> d) -> Array a -> Array b -> Array c -> Array d
zipWith3A f a b c = A $ G.zipWith3A f (unA a) (unA b) (unA c)

-- | Combine the elements of four arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWith4A #-}
zipWith4A :: (HasCallStack, Unbox a, Unbox b, Unbox c, Unbox d, Unbox e) =>
             (a -> b -> c -> d -> e) -> Array a -> Array b -> Array c -> Array d -> Array e
zipWith4A f a b c d = A $ G.zipWith4A f (unA a) (unA b) (unA c) (unA d)

-- | Combine the elements of five arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWith5A #-}
zipWith5A :: (HasCallStack, Unbox a, Unbox b, Unbox c, Unbox d, Unbox e, Unbox f) =>
             (a -> b -> c -> d -> e -> f) -> Array a -> Array b -> Array c -> Array d -> Array e -> Array f
zipWith5A f a b c d e = A $ G.zipWith5A f (unA a) (unA b) (unA c) (unA d) (unA e)

-- | Pad each dimension on the low and high side with the given value.
-- Fails if the padding list is longer than the rank or a padding is negative.
-- O(n) time.
-- With no padding, the result is the array itself and shares its vector;
-- 'force' copies it out.
-- A padding of -0.0 at Float or Double, or in a component of a Complex or a
-- tuple, is written as +0.0 by setByteArray of primitive-0.9.1.0, until a
-- primitive release has https://github.com/haskell/primitive/pull/433.
{-# INLINE pad #-}
pad :: (HasCallStack, Unbox a) => [(Int, Int)] -> a -> Array a -> Array a
pad ps v = A . G.pad ps v . unA

-- | Do an arbitrary array transposition.
-- Fails if the transposition argument is not a permutation of the numbers
-- [0..l-1], where l is at most the rank of the array.  It permutes the l
-- outermost dimensions.
-- O(1) time.
{-# INLINE transpose #-}
transpose :: (HasCallStack) => [Int] -> Array a -> Array a
transpose is = A . G.transpose is . unA

-- | Append two arrays along the outermost dimension.
-- All dimensions, except the outermost, must be the same.
-- Fails if either array has rank 0.
-- O(n) time.
-- If the outer extent of one array is 0, the result is the other one and shares
-- its vector; 'force' copies it out.
{-# INLINE append #-}
append :: (HasCallStack, Unbox a) => Array a -> Array a -> Array a
append x y = A $ G.append (unA x) (unA y)

-- | Concatenate a number of arrays into a single array.
-- Fails if the list is empty, an array has rank 0 or any but the outer
-- dimensions differ.
-- O(n) time.
-- With one array, the result is that array and shares its vector; 'force'
-- copies it out.
{-# INLINE concatOuter #-}
concatOuter :: (HasCallStack, Unbox a) => [Array a] -> Array a
concatOuter = A . G.concatOuter . coerce

-- INLINE: see Data.Array.Internal.Dynamic's ravel.
-- | Turn a rank-1 array of arrays into a single array by making the outer array into the outermost
-- dimension of the result array.  All the arrays must have the same shape,
-- and there must be at least one.
-- Fails if the outer array does not have rank 1.
-- O(n) time.
-- With one array, the result is a view of it and shares its vector; 'force'
-- copies it out.
{-# INLINE ravel #-}
ravel :: (HasCallStack, Unbox a) => D.Array (Array a) -> Array a
ravel = A . G.ravel . G.coerceA . D.unA

-- | Turn an array into a nested array, this is the inverse of 'ravel'.
-- I.e., @ravel . unravel == id@ where the outermost dimension is not empty.
-- Fails if the array has rank 0.
{-# INLINE unravel #-}
unravel :: (HasCallStack) => Array a -> D.Array (Array a)
unravel = D.A . G.unravelWith A . unA

-- | Make a window of the outermost dimensions.
-- The rank increases with the length of the window list.
-- E.g., if the shape of the array is @[10,12,8]@ and
-- the window size is @[3,3]@ then the resulting array will have shape
-- @[8,10,3,3,8]@.
--
-- E.g., @window [2] (fromList [4] [1,2,3,4]) == fromList [3,2] [1,2, 2,3, 3,4]@
-- Fails if the window list is longer than the rank or a window is negative or
-- larger than its dimension.
-- O(1) time.
--
-- If the window parameter @ws = [w1,...,wk]@ and @wa = window ws a@ then
-- @wa `index` i1 ... `index` ik == slice [(i1,w1),...,(ik,wk)] a@.
{-# INLINE window #-}
window :: (HasCallStack) => [Int] -> Array a -> Array a
window ws = A . G.window ws . unA

-- | Stride the outermost dimensions.
-- E.g., if the array shape is @[10,12,8]@ and the strides are
-- @[2,2]@ then the resulting shape will be @[5,6,8]@.
-- Fails if the stride list is longer than the rank or a stride is not
-- positive.
-- O(1) time.
{-# INLINE stride #-}
stride :: (HasCallStack) => [Int] -> Array a -> Array a
stride ws = A . G.stride ws . unA

-- | Rotate the array k times along the d'th dimension.
-- E.g., if the array shape is @[2, 3, 2]@, d is 1, and k is 4,
-- the resulting shape will be @[2, 4, 3, 2]@.
-- Fails if d is not a dimension of the array or k is negative, and may fail
-- if the result has more than half of 'maxBound' elements.
-- With k = 1, or if the array is broadcast along that dimension, the result is
-- a view of the array and shares its vector; 'force' copies it out.
{-# INLINE rotate #-}
rotate :: (HasCallStack, Unbox a) => Int -> Int -> Array a -> Array a
rotate d k = A . G.rotate d k . unA

-- | Extract a slice of an array.
-- The first argument is a list of (offset, length) pairs.
-- The length of the slicing argument must not exceed the rank of the array.
-- The extracted slice must fall within the array dimensions.
-- E.g. @slice [(1,2)] (fromList [4] [1,2,3,4]) == fromList [2] [2,3]@.
-- O(1) time.
{-# INLINE slice #-}
slice :: (HasCallStack) => [(Int, Int)] -> Array a -> Array a
slice ss = A . G.slice ss . unA

-- | Apply a function to the subarrays /n/ levels down and make
-- the results into an array with the same /n/ outermost dimensions.
-- The /n/ must be from 0 to the rank of the array, none of those /n/ dimensions
-- may be empty, and the function's results must have the same shape.
-- O(n) time.
-- If the /n/ outermost dimensions all have size 1, the result is a view of the
-- function's result and shares its vector; 'force' copies it out.
{-# INLINE rerank #-}
rerank :: forall a b . (HasCallStack, Unbox b)
       => Int -> (Array a -> Array b) -> Array a -> Array b
rerank n f = A . G.rerank n (unA . f . A) . unA

-- | Apply a two-argument function to the subarrays /n/ levels down and make
-- the results into an array with the same /n/ outermost dimensions.
-- The /n/ must be from 0 to the rank of each array, none of those /n/
-- dimensions may be empty, and the function's results must have the same shape.
-- Fails if the arrays differ in those /n/ outermost dimensions.
-- O(n) time.
-- If the /n/ outermost dimensions all have size 1, the result is a view of the
-- function's result and shares its vector; 'force' copies it out.
{-# INLINE rerank2 #-}
rerank2 :: forall a b c . (HasCallStack, Unbox c) =>
           Int -> (Array a -> Array b -> Array c) -> Array a -> Array b -> Array c
rerank2 n f ta tb = A $ G.rerank2 n (\ a b -> unA $ f (A a) (A b)) (unA ta) (unA tb)

-- | Reverse the given dimensions, with the outermost being dimension 0.
-- Fails if one is not a dimension of the array or is given twice.
-- O(1) time.
{-# INLINE rev #-}
rev :: (HasCallStack) => [Int] -> Array a -> Array a
rev rs = A . G.rev rs . unA

-- | Reduce all elements of an array into a rank 0 array.
-- The element of @reduce f z a@ is @foldl' f z (toList a)@.  Forcing the result
-- evaluates this strict left fold, so it fails if @f@ fails.
-- To reduce parts use 'rerank' and 'transpose' together with 'reduce'.
-- O(n) time.
{-# INLINE reduce #-}
reduce :: (Unbox a) => (a -> a -> a) -> a -> Array a -> Array a
reduce f z = A . G.reduce f z . unA

-- | Constrained version of 'foldr' for Arrays.
{-# INLINE foldrA #-}
foldrA :: (Unbox a) => (a -> b -> b) -> b -> Array a -> b
foldrA f z = G.foldrA f z . unA

-- | Constrained version of 'traverse' for Arrays.
{-# INLINE traverseA #-}
traverseA
  :: (Unbox a, Unbox b, Applicative f) => (a -> f b) -> Array a -> f (Array b)
traverseA f = fmap A . G.traverseA f . unA

-- | Check if all elements of the array are equal.
{-# INLINE allSameA #-}
allSameA :: (Unbox a, Eq a) => Array a -> Bool
allSameA = G.allSameA . unA

instance (Arbitrary a, Unbox a) => Arbitrary (Array a) where
  {-# INLINABLE arbitrary #-}
  arbitrary = A <$> arbitrary

-- INLINABLE: see Data.Array.Internal.Dynamic's sumA.
-- | Sum of all elements.
{-# INLINABLE sumA #-}
sumA :: (Unbox a, Num a) => Array a -> a
sumA = G.sumA . unA

-- | Product of all elements.
{-# INLINE productA #-}
productA :: (Unbox a, Num a) => Array a -> a
productA = G.productA . unA

-- | Maximum of all elements.
-- The layout of the array decides which of several equal elements, such as
-- @0.0@ and @-0.0@, is returned, and which pairs of elements are compared.  An
-- element may be compared with itself.
-- Fails if the array is empty.
{-# INLINE maximumA #-}
maximumA :: (HasCallStack, Unbox a, Ord a) => Array a -> a
maximumA = G.maximumA . unA

-- | Minimum of all elements.
-- The layout of the array decides which of several equal elements, such as
-- @0.0@ and @-0.0@, is returned, and which pairs of elements are compared.  An
-- element may be compared with itself.
-- Fails if the array is empty.
{-# INLINE minimumA #-}
minimumA :: (HasCallStack, Unbox a, Ord a) => Array a -> a
minimumA = G.minimumA . unA

-- | Test if the predicate holds for any element.
-- The elements are tested in no particular order, so if the predicate fails on
-- one of them, the layout of the array decides whether @anyA@ fails.
{-# INLINE anyA #-}
anyA :: Unbox a => (a -> Bool) -> Array a -> Bool
anyA p = G.anyA p . unA

-- | Test if the predicate holds for all elements.
-- The elements are tested in no particular order, so if the predicate fails on
-- one of them, the layout of the array decides whether @allA@ fails.
{-# INLINE allA #-}
allA :: Unbox a => (a -> Bool) -> Array a -> Bool
allA p = G.allA p . unA

-- | Put the dimensions of the argument into the specified dimensions,
-- and just replicate the data along all other dimensions.
-- The list of dimension indices must have the same rank as the argument array
-- and it must be strictly ascending.
-- Fails if an index is not a dimension of the result or if the dimensions of
-- the argument differ from those of the result at these indices.
{-# INLINE broadcast #-}
broadcast :: (HasCallStack) =>
             [Int] -> ShapeL -> Array a -> Array a
broadcast ds sh = A . G.broadcast ds sh . unA

-- | Update the array at the specified indices to the associated value.
-- Fails if an index is out of bounds or does not have the array's rank.  With
-- no updates, the result is the array itself and shares its vector; 'force'
-- copies it out.
{-# INLINE update #-}
update :: (HasCallStack, Unbox a) =>
          Array a -> [([Int], a)] -> Array a
update a = A . G.update (unA a)

-- | Generate an array with a function that computes the value for each index.
{-# INLINE generate #-}
generate :: (HasCallStack, Unbox a) => ShapeL -> ([Int] -> a) -> Array a
generate sh = A . G.generate sh

-- | Iterate a function n times.
-- Fails if n is negative.
{-# INLINE iterateN #-}
iterateN :: (HasCallStack, Unbox a) => Int -> (a -> a) -> a -> Array a
iterateN n f = A . G.iterateN n f

-- | Generate a vector from 0 to n-1.
-- Each element is evaluated to weak head normal form as it is stored.
-- Fails if n is negative.
{-# INLINE iota #-}
iota :: (HasCallStack, Unbox a, Num a) => Int -> Array a
iota = A . G.iota

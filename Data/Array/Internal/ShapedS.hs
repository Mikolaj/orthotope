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
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE CPP #-}
{-# LANGUAGE ConstraintKinds #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DeriveDataTypeable #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE RoleAnnotations #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE UndecidableInstances #-}
-- A workaround for https://gitlab.haskell.org/ghc/ghc/-/work_items/23050, which
-- can go once the supported GHCs have its fix.  DynamicS says more.
#if MIN_VERSION_GLASGOW_HASKELL(9,6,3,0)
{-# OPTIONS_GHC -fno-polymorphic-specialisation #-}
#endif
module Data.Array.Internal.ShapedS(
  Array(..), Shape(..), Size, Rank, Vector, ShapeL, V.Storable, Unbox,
  Window, Stride, Permute, Permutation, ValidDims,
  Broadcast,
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
  bitcast,
  ) where
import Control.DeepSeq hiding (force)
import Data.Coerce (coerce)
import Data.Data (Data)
import qualified Data.Vector.Storable as V
import GHC.Generics (Generic)
import GHC.Stack (HasCallStack)
import GHC.TypeLits (KnownNat, type (+), type (<=))
import Test.QuickCheck hiding (generate)
import Text.PrettyPrint.HughesPJClass hiding ((<>))

import Data.Array.Internal (ShapeL, Vector)
-- bitcastT and the Vector instance
import Data.Array.Internal.DynamicS (bitcastT)
import Data.Array.Internal.Shape
import qualified Data.Array.Internal.Shaped as S
import qualified Data.Array.Internal.ShapedG as G

type Unbox = V.Storable

type role Array nominal nominal
newtype Array sh a = A { unA :: G.Array sh V.Vector a }
  deriving (Pretty, Generic, Data)

-- Through Generic, for the reason given at the NFData instance of
-- Data.Array.Internal.DynamicS.
instance NFData (Array sh a)

-- Point-free, like the point-free wrappers and instance methods below, for the
-- reason given at the Show instance of Data.Array.Internal.Dynamic.
instance (Unbox a, Show a, Shape sh) => Show (Array sh a) where
  {-# INLINE showsPrec #-}
  showsPrec p = showsPrec p . unA

instance (Read a, Unbox a, Shape sh) => Read (Array sh a) where
  {-# INLINABLE readsPrec #-}
  readsPrec p s = [(A a, r) | (a, r) <- readsPrec p s]

instance Eq (G.Array sh V.Vector a) => Eq (Array sh a) where
  {-# INLINE (==) #-}
  x == y = unA x == unA y

instance Ord (G.Array sh V.Vector a) => Ord (Array sh a) where
  {-# INLINE compare #-}
  compare x y = compare (unA x) (unA y)

-- | The number of elements in the array.
{-# INLINE size #-}
size :: forall sh a . (Shape sh) => Array sh a -> Int
size = G.size . unA

-- | The shape of an array, i.e., a list of the sizes of its dimensions.
-- In the linearization of the array the outermost (i.e. first list element)
-- varies most slowly.
-- O(1) time.
{-# INLINE shapeL #-}
shapeL :: (Shape sh) => Array sh a -> ShapeL
shapeL = G.shapeL . unA

-- | The rank of an array, i.e., the number of dimensions it has,
-- which is the length of @sh@ in @Array sh a@.
-- O(1) time.
{-# INLINE rank #-}
rank :: KnownNat (Rank sh) => Array sh a -> Int
rank = G.rank . unA

-- | Index into an array.  Fails if the index is out of bounds.
-- O(1) time.
{-# INLINE index #-}
index :: forall s sh a . (HasCallStack, KnownNat s) =>
         Array (s:sh) a -> Int -> Array sh a
index a = A . G.index (unA a)

-- | Convert to a list with the elements in the linearization order.
-- O(n) time.
{-# INLINE toList #-}
toList :: forall sh a . (Unbox a, Shape sh) => Array sh a -> [a]
toList = G.toList . unA

-- | Convert from a list with the elements given in the linearization order.
-- Fails if the given shape does not have the same number of elements as the list.
-- O(n) time.
{-# INLINE fromList #-}
fromList :: forall sh a . (HasCallStack, Unbox a, Shape sh) => [a] -> Array sh a
fromList = A . G.fromList

-- | Convert to a vector with the elements in the linearization order.
-- O(n) or O(1) time (the latter if the vector is already in the linearization order).
-- The O(1) result can be a slice of a larger vector, which it keeps alive;
-- 'force' the array first to get a vector of just its elements.
{-# INLINE toVector #-}
toVector :: forall sh a . (Unbox a, Shape sh) => Array sh a -> V.Vector a
toVector = G.toVector . unA

-- | Convert from a vector with the elements given in the linearization order.
-- Fails if the given shape does not have the same number of elements as the
-- vector.
-- O(1) time.
{-# INLINE fromVector #-}
fromVector :: forall sh a . (HasCallStack, Unbox a, Shape sh) => V.Vector a -> Array sh a
fromVector = A . G.fromVector

-- | Make sure the underlying vector is in the linearization order.
-- If the elements already lie in that order in one part of the vector, the
-- result shares that part and keeps the whole vector alive; 'force' copies them
-- out.
-- This is semantically an identity function, but can have big performance
-- implications.
-- O(n) or O(1) time.
{-# INLINE normalize #-}
normalize :: forall sh a . (Unbox a, Shape sh) => Array sh a -> Array sh a
normalize = A . G.normalize . unA

-- INLINE, not INLINABLE as DynamicS's and RankedS's force.  With INLINABLE
-- here, on GHC HEAD 10.1.20261019 (2026-10-21), the specialisation benchmark's
-- force ran the same number of instructions and its summed force of a small
-- array allocated 32 more bytes a call.
-- | Copy the elements of the array into a new vector, in the linearization
-- order.  The result shares no storage with another array.  This is especially
-- useful for a view of a large array, such as @'index' a 0@, which keeps all of
-- the vector of @a@ alive.  Forcing it copies only the elements of the view and
-- allows the large vector to be garbage collected, if nothing else refers to
-- it.
-- O(n) time.
{-# INLINE force #-}
force :: forall sh a . (Unbox a, Shape sh) => Array sh a -> Array sh a
force = A . G.force . unA

-- The argument is named for the bang.  With it, on GHC HEAD 10.1.20260918
-- (2026-10-17), the specialisation benchmark's forced reshape ran 8 fewer
-- instructions a call, up to 2.2%.  The caller then takes the array apart and
-- calls the worker of Data.Array.Internal.ShapedG's reshape', while without the
-- bang it called the specialised wrapper, which does that.
-- | Change the shape of an array.  Type error if the arrays have different
-- number of elements.
-- O(n) or O(1) time.
{-# INLINE reshape #-}
reshape :: forall sh' sh a . (Unbox a, Shape sh, Shape sh', Size sh ~ Size sh') =>
           Array sh a -> Array sh' a
reshape !a = A (G.reshape (unA a))

-- | Change the size of dimensions with size 1.  These dimensions can be changed
-- to any size.
-- All other dimensions remain the same, which the types check.  If one of these
-- other dimensions is a type variable, the caller's context needs @ValidStretch
-- sh sh'@, a class of "Data.Array.Shape".
-- O(1) time.
{-# INLINE stretch #-}
stretch :: forall sh' sh a . (Shape sh', ValidStretch sh sh') =>
           Array sh a -> Array sh' a
stretch = A . G.stretch . unA

-- | Change the size of the outermost dimension by replication.
{-# INLINE stretchOuter #-}
stretchOuter :: (KnownNat s, Shape sh) => Array (1 : sh) a -> Array (s : sh) a
stretchOuter = A . G.stretchOuter . unA

-- | Convert a value to a scalar (rank 0) array.
-- O(1) time.
{-# INLINE scalar #-}
scalar :: (Unbox a) => a -> Array '[] a
scalar = A . G.scalar

-- | Convert a scalar (rank 0) array to a value.
-- O(1) time.
{-# INLINE unScalar #-}
unScalar :: (Unbox a) => Array '[] a -> a
unScalar = G.unScalar . unA

-- | Make an array with all elements having the same value.
-- O(1) time.
{-# INLINE constant #-}
constant :: forall sh a . (Unbox a, Shape sh) =>
            a -> Array sh a
constant = A . G.constant

-- | Map over the array elements.
-- O(n) time.
{-# INLINE mapA #-}
mapA :: forall sh a b . (Unbox a, Unbox b, Shape sh) =>
        (a -> b) -> Array sh a -> Array sh b
mapA f = A . G.mapA f . unA

-- | Combine the elements of two arrays.
-- O(n) time.
{-# INLINE zipWithA #-}
zipWithA :: forall sh a b c . (Unbox a, Unbox b, Unbox c, Shape sh) =>
            (a -> b -> c) -> Array sh a -> Array sh b -> Array sh c
zipWithA f a b = A $ G.zipWithA f (unA a) (unA b)

-- | Combine the elements of three arrays.
-- O(n) time.
{-# INLINE zipWith3A #-}
zipWith3A :: forall sh a b c d .
             (Unbox a, Unbox b, Unbox c, Unbox d, Shape sh) =>
             (a -> b -> c -> d) -> Array sh a -> Array sh b -> Array sh c
             -> Array sh d
zipWith3A f a b c = A $ G.zipWith3A f (unA a) (unA b) (unA c)

-- | Combine the elements of four arrays.
-- O(n) time.
{-# INLINE zipWith4A #-}
zipWith4A :: forall sh a b c d e .
             (Unbox a, Unbox b, Unbox c, Unbox d, Unbox e, Shape sh) =>
             (a -> b -> c -> d -> e) -> Array sh a -> Array sh b -> Array sh c
             -> Array sh d -> Array sh e
zipWith4A f a b c d = A $ G.zipWith4A f (unA a) (unA b) (unA c) (unA d)

-- | Combine the elements of five arrays.
-- O(n) time.
{-# INLINE zipWith5A #-}
zipWith5A :: forall sh a b c d e f .
             (Unbox a, Unbox b, Unbox c, Unbox d, Unbox e, Unbox f,
              Shape sh) =>
             (a -> b -> c -> d -> e -> f) -> Array sh a -> Array sh b
             -> Array sh c -> Array sh d -> Array sh e -> Array sh f
zipWith5A f a b c d e =
  A $ G.zipWith5A f (unA a) (unA b) (unA c) (unA d) (unA e)

-- | Pad each dimension on the low and high side with the given value.
-- O(n) time.
-- With no padding, the result is the array itself and shares its vector;
-- 'force' copies it out.
{-# INLINE pad #-}
pad :: forall ps sh' sh a .
       (HasCallStack, Unbox a, Padded ps sh sh', Shape sh) =>
       a -> Array sh a -> Array sh' a
pad v = A . G.pad @ps v . unA

-- | Do an arbitrary array transposition.
-- The transposition argument is a permutation of the numbers [0..l-1], where l
-- is at most the rank of the array, which the types check.  It permutes the l
-- outermost dimensions.
-- O(1) time.
{-# INLINE transpose #-}
transpose :: forall is sh a .
             (HasCallStack, Permutation is, Rank is <= Rank sh, Shape sh,
              Shape is, KnownNat (Rank sh)) =>
             Array sh a -> Array (Permute is sh) a
transpose = A . G.transpose @is . unA

-- | Append two arrays along the outermost dimension.
-- All dimensions but the outermost are the same, which the types check.
-- O(n) time.
-- If the outer extent of one array is 0, the result is the other one and shares
-- its vector; 'force' copies it out.
{-# INLINE append #-}
append :: forall sh m n a .
          (Unbox a, Shape sh, KnownNat m, KnownNat n, KnownNat (m+n)) =>
          Array (m ': sh) a -> Array (n ': sh) a -> Array (m+n ': sh) a
append x y = A $ G.append (unA x) (unA y)

-- | Concatenate a number of arrays into a single array.
-- Fails if the outer extents of the arrays do not sum to that of the result.
-- O(n) time.
-- With one array, the result is that array and shares its vector; 'force'
-- copies it out.
{-# INLINE concatOuter #-}
concatOuter :: forall m n sh a .
               (HasCallStack, Unbox a, KnownNat m, KnownNat n, Shape sh) =>
               [Array (n ': sh) a] -> Array (m ': sh) a
concatOuter = A . G.concatOuter @m @n . coerce

-- INLINE: see Data.Array.Internal.Dynamic's ravel.
-- | Turn a rank-1 array of arrays into a single array by making the outer array into the outermost
-- dimension of the result array.  All the arrays have the same shape, which
-- the types check.
-- O(n) time.
-- With one array, the result is a view of it and shares its vector; 'force'
-- copies it out.
{-# INLINE ravel #-}
ravel :: forall sh s a . (Unbox a, Shape sh, KnownNat s) =>
         S.Array '[s] (Array sh a) -> Array (s:sh) a
ravel = A . G.ravel . G.coerceA . S.unA

-- | Turn an array into a nested array, this is the inverse of 'ravel'.
-- I.e., @ravel . unravel == id@.
{-# INLINE unravel #-}
unravel :: forall sh s a . (Shape sh, KnownNat s) =>
           Array (s:sh) a -> S.Array '[s] (Array sh a)
unravel = S.A . G.unravelWith A . unA

-- | Make a window of the outermost dimensions.
-- The rank increases with the length of the window list.
-- E.g., if the shape of the array is @[10,12,8]@ and
-- the window size is @[3,3]@ then the resulting array will have shape
-- @[8,10,3,3,8]@.
--
-- E.g., @window \@'[2] (fromList \@'[4] [1,2,3,4]) == fromList \@'[3,2] [1,2,
-- 2,3, 3,4]@
-- O(1) time.
--
-- If the window type parameter @ws = '[w1,...,wk]@ and @wa = window \@ws a@
-- then @wa `index` i1 ... `index` ik == slice \@'[ '(i1,w1),...,'(ik,wk)] a@.
{-# INLINE window #-}
window :: forall ws sh' sh a .
          (Window ws sh sh', KnownNat (Rank ws), Shape sh') =>
          Array sh a -> Array sh' a
window = A . G.window @ws . unA

-- | Stride the outermost dimensions.
-- E.g., if the array shape is @[10,12,8]@ and the strides are
-- @[2,2]@ then the resulting shape will be @[5,6,8]@.
-- O(1) time.
{-# INLINE stride #-}
stride :: forall ts sh' sh a .
          (Stride ts sh sh', Shape ts) =>
          Array sh a -> Array sh' a
stride = A . G.stride @ts . unA

-- | Rotate the array k times along the d'th dimension.
-- E.g., if the array shape is @[2, 3, 2]@, d is 1, and k is 4,
-- the resulting shape will be @[2, 4, 3, 2]@.
-- May fail if the result has more than half of 'maxBound' elements.
-- With k = 1, or if the array is broadcast along that dimension, the result is
-- a view of the array and shares its vector; 'force' copies it out.
{-# INLINE rotate #-}
rotate :: forall d k sh a .
          (HasCallStack, KnownNat d, KnownNat k, Unbox a, Shape sh,
           d + 1 <= Rank sh, Shape (Take d sh ++ (k ': Drop d sh))) =>
          Array sh a -> Array (Take d sh ++ (k ': Drop d sh)) a
rotate = A . G.rotate @d @k . unA

-- | Extract a slice of an array.
-- The first type argument is a list of (offset, length) pairs.
-- It is no longer than the rank of the array, and the extracted slice falls
-- within the array dimensions, which the types check.
-- E.g. @slice \@'[ '(1,2)] (fromList \@'[4] [1,2,3,4]) == fromList \@'[2]
-- [2,3]@.
-- O(1) time.
{-# INLINE slice #-}
slice :: forall sl sh' sh a .
         (Slice sl sh sh') =>
         Array sh a -> Array sh' a
slice = A . G.slice @sl . unA

-- | Apply a function to the subarrays /n/ levels down and make
-- the results into an array with the same /n/ outermost dimensions.
-- The /n/ is at most the rank of the array, which the types check.
-- O(n) time.
-- If the /n/ outermost dimensions all have size 1, the result is a view of the
-- function's result and shares its vector; 'force' copies it out.
{-# INLINE rerank #-}
rerank :: forall n i o sh a b .
          (Unbox b,
           Drop n sh ~ i, Shape sh, KnownNat n, Shape o, Shape (Take n sh ++ o)) =>
          (Array i a -> Array o b) -> Array sh a -> Array (Take n sh ++ o) b
rerank f = A . G.rerank @n (unA . f . A) . unA

-- | Apply a two-argument function to the subarrays /n/ levels down and make
-- the results into an array with the same /n/ outermost dimensions.
-- The /n/ is at most the rank of each array, which the types check.
-- O(n) time.
-- If the /n/ outermost dimensions all have size 1, the result is a view of the
-- function's result and shares its vector; 'force' copies it out.
{-# INLINE rerank2 #-}
rerank2 :: forall n i1 i2 o sh1 sh2 r a b c .
           (Unbox c,
            Drop n sh1 ~ i1, Drop n sh2 ~ i2, Shape sh1,
            Take n sh1 ~ r, Take n sh2 ~ r,
            KnownNat n, Shape o, Shape (r ++ o)) =>
           (Array i1 a -> Array i2 b -> Array o c) -> Array sh1 a -> Array sh2 b -> Array (r ++ o) c
rerank2 f ta tb = A $ G.rerank2 @n (\ a b -> unA $ f (A a) (A b)) (unA ta) (unA tb)

-- | Reverse the given dimensions, with the outermost being dimension 0.
-- Fails if a dimension is given twice.
-- O(1) time.
{-# INLINE rev #-}
rev :: forall rs sh a . (HasCallStack, ValidDims rs sh, Shape rs, Shape sh) =>
       Array sh a -> Array sh a
rev = A . G.rev @rs . unA

-- | Reduce all elements of an array into a rank 0 array.
-- The element of @reduce f z a@ is @foldl' f z (toList a)@.  Forcing the result
-- evaluates this strict left fold, so it fails if @f@ fails.
-- To reduce parts use 'rerank' and 'transpose' together with 'reduce'.
-- O(n) time.
{-# INLINE reduce #-}
reduce :: forall sh a . (Unbox a, Shape sh) =>
          (a -> a -> a) -> a -> Array sh a -> Array '[] a
reduce f z = A . G.reduce f z . unA

-- | Constrained version of 'foldr' for Arrays.
{-# INLINE foldrA #-}
foldrA :: forall sh a b . (Unbox a, Shape sh) =>
          (a -> b -> b) -> b -> Array sh a -> b
foldrA f z = G.foldrA f z . unA

-- | Constrained version of 'traverse' for Arrays.
{-# INLINE traverseA #-}
traverseA
  :: forall sh a b f . (Unbox a, Unbox b, Applicative f, Shape sh)
  => (a -> f b) -> Array sh a -> f (Array sh b)
traverseA f = fmap A . G.traverseA f . unA

-- | Check if all elements of the array are equal.
{-# INLINE allSameA #-}
allSameA :: (Shape sh, Unbox a, Eq a) => Array sh a -> Bool
allSameA = G.allSameA . unA

instance (Shape sh, Arbitrary a, Unbox a) => Arbitrary (Array sh a) where
  {-# INLINABLE arbitrary #-}
  arbitrary = A <$> arbitrary

-- INLINABLE: see Data.Array.Internal.Dynamic's sumA.
-- | Sum of all elements.
{-# INLINABLE sumA #-}
sumA :: forall sh a . (Unbox a, Num a, Shape sh) => Array sh a -> a
sumA = G.sumA . unA

-- | Product of all elements.
{-# INLINE productA #-}
productA :: forall sh a . (Unbox a, Num a, Shape sh) => Array sh a -> a
productA = G.productA . unA

-- | Maximum of all elements.
-- The layout of the array decides which of several equal elements, such as
-- @0.0@ and @-0.0@, is returned, and which pairs of elements are compared.  An
-- element may be compared with itself.
{-# INLINE maximumA #-}
maximumA :: forall sh a . (Unbox a, Ord a, Shape sh, 1 <= Size sh) =>
            Array sh a -> a
maximumA = G.maximumA . unA

-- | Minimum of all elements.
-- The layout of the array decides which of several equal elements, such as
-- @0.0@ and @-0.0@, is returned, and which pairs of elements are compared.  An
-- element may be compared with itself.
{-# INLINE minimumA #-}
minimumA :: forall sh a . (Unbox a, Ord a, Shape sh, 1 <= Size sh) =>
            Array sh a -> a
minimumA = G.minimumA . unA

-- | Test if the predicate holds for any element.
-- The elements are tested in no particular order, so if the predicate fails on
-- one of them, the layout of the array decides whether @anyA@ fails.
{-# INLINE anyA #-}
anyA :: (Shape sh, Unbox a) => (a -> Bool) -> Array sh a -> Bool
anyA p = G.anyA p . unA

-- | Test if the predicate holds for all elements.
-- The elements are tested in no particular order, so if the predicate fails on
-- one of them, the layout of the array decides whether @allA@ fails.
{-# INLINE allA #-}
allA :: (Shape sh, Unbox a) => (a -> Bool) -> Array sh a -> Bool
allA p = G.allA p . unA

-- | Put the dimensions of the argument into the specified dimensions,
-- and just replicate the data along all other dimensions.
-- The list of dimension indices is as long as the argument array's rank and
-- strictly ascending, which the types check.
{-# INLINE broadcast #-}
broadcast :: forall ds sh' sh a .
             (Unbox a, Shape sh, Shape sh',
              G.Broadcast ds sh sh') =>
             Array sh a -> Array sh' a
broadcast = A . G.broadcast @ds @sh' @sh . unA

-- | Update the array at the specified indices to the associated value.
-- Fails if an index is out of bounds or does not have the array's rank.  With
-- no updates, the result is the array itself and shares its vector; 'force'
-- copies it out.
{-# INLINE update #-}
update :: forall sh a . (HasCallStack, Unbox a, Shape sh) =>
          Array sh a -> [([Int], a)] -> Array sh a
update a = A . G.update (unA a)

-- | Generate an array with a function that computes the value for each index.
{-# INLINE generate #-}
generate :: forall sh a . (Unbox a, Shape sh) => ([Int] -> a) -> Array sh a
generate = A . G.generate

-- | Iterate a function n times.
{-# INLINE iterateN #-}
iterateN :: forall n a .
            (Unbox a, KnownNat n) => (a -> a) -> a -> Array '[n] a
iterateN f = A . G.iterateN f

-- | Generate a vector from 0 to n-1.
-- Each element is evaluated to weak head normal form as it is stored.
{-# INLINE iota #-}
iota :: (KnownNat n, Unbox a, Num a) => Array '[n] a
iota = A G.iota

-- | Convert between types by just reinterpreting the bits as another type.
-- For instance the floating point number @(1.5 :: Float)@ will convert to
-- @(0x3fc00000 :: Word32)@ since they have the same bit representation.
-- Fails if the two types differ in size or have size 0.
-- The alignments are not compared: the elements of the result are only as
-- aligned as those of the source.
{-# INLINE bitcast #-}
bitcast :: forall sh a b . (HasCallStack, Unbox a, Unbox b) =>
           Array sh a -> Array sh b
bitcast (A (G.A t)) = A (G.A (bitcastT t))

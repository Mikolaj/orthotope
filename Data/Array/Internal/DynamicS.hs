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
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE RoleAnnotations #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE UndecidableInstances #-}
-- On GHC HEAD, where -fpolymorphic-specialisation is on by default,
-- the specialiser copies the INLINABLE functions that this module
-- calls, for the vector type only, and makes the unfoldings that
-- this module exports call the copies.  A copy has no unfolding
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/23050), so a client cannot
-- specialise it on the element type.  On a transposed [400, 500] view of
-- Doubles, pad and rotate took 19 and 8 times as long as with the flag off.
--
-- The flag is off in all six Storable and Unboxed modules.  When it was off
-- only in the Dynamic ones, the Ranked and Shaped ones, which import DynamicS
-- and DynamicU for their instances, made the copies.  The pragma can go once
-- the supported GHCs have the fix of that issue: with the unfoldings of the
-- copies exposed, as by -fexpose-overloaded-unfoldings, clients specialised pad
-- and rotate again.
--
-- F1 is explained at the top of Data.Array.Internal.
#if MIN_VERSION_GLASGOW_HASKELL(9,6,3,0)
{-# OPTIONS_GHC -fno-polymorphic-specialisation #-}
#endif
module Data.Array.Internal.DynamicS(
  Array(..), Vector, ShapeL, V.Storable, Unbox,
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
  bitcast, bitcastT,
  ) where
import Control.DeepSeq hiding (force)
import Control.Monad.ST (ST)
import Data.Coerce (coerce)
import Data.Data (Data)
import qualified Data.Vector.Storable as V
import qualified Data.Vector.Storable.Mutable as MV
import Foreign.ForeignPtr (castForeignPtr)
import Foreign.Storable (sizeOf)
import GHC.Exts (build)
import GHC.Generics (Generic)
import GHC.Stack (HasCallStack)
import Test.QuickCheck hiding (generate)
import Text.PrettyPrint.HughesPJClass hiding ((<>))

import Data.Array.Internal (Axes, ReadMode(..), ShapeL, T(..), Vector(..),
                            genericAll, genericAny, genericConcatPadN,
                            genericFoldlFrom, genericMap, genericMapStrided,
                            genericUnsafeConcatN, genericUnsafeConcatViewsN,
                            genericUnsafeFillStrided,
                            genericUnsafeFillStridedInto, genericZipWith,
                            genericZipWith3, genericZipWith3Strided,
                            genericZipWith4, genericZipWith4Strided,
                            genericZipWith5, genericZipWith5Strided,
                            genericZipWithStrided)
import qualified Data.Array.Internal.Dynamic as D
import qualified Data.Array.Internal.DynamicG as G

type Unbox = V.Storable

instance Vector V.Vector where
  type VecElem V.Vector = Unbox
  -- The point-free methods below are so for the reason given at the boxed
  -- instance in Data.Array.Internal.Dynamic.
  --
  -- INLINE: F1, directly fusing: its list is a build, which fold/build fuses
  -- with a consumer's foldr where it is inlined.
  --
  -- vToList, vFold, vAll and vAny pass each element to a function of the
  -- client, so they read it by index and force it.  vector's versions pass
  -- Storable's read as a thunk (https://github.com/haskell/vector/issues/570).
  -- A function that GHC cannot see into, or a consumer that keeps the elements,
  -- such as traverseA, gets the thunk, which takes 40 bytes an element and
  -- holds the vector.  On GHC HEAD with vector patched as the issue proposes
  -- and -fspec-constr, the operations that read through these methods took 0.95
  -- to 1.02 of the time.  At -O1, patched or not, anyA and allA took 0.61 and
  -- 0.91 of the time, so there vAll and vAny also stand in for the SpecConstr
  -- that -O1 leaves off.
  --
  -- vSum and vProduct fold over the indices to stand in for SpecConstr too.
  -- Their functions are methods of the element's class, which GHC knows in a
  -- call that the client specialises, so the read is no thunk there.  Compared
  -- with vector's, on GHC HEAD 10.1.20261019 (2026-10-24) the specialisation
  -- benchmark's sumA and productA ran 10 fewer instructions a call at [3, 3],
  -- which is 1.6%, and 1 fewer an element at [400, 500], which is 17%, and
  -- the same number with -fspec-constr.  vMaximum and vMinimum fold over the
  -- indices for the reason given at their defaults.
  {-# INLINE vToList #-}
  vToList v = build $ \ cons nil ->
    let !n = V.length v
        go !i | i >= n = nil
              | otherwise = let !x = V.unsafeIndex v i in cons x (go (i + 1))
    in  go 0
  -- A write into a vector of one element replaces vector's singleton, which
  -- fills through its stream loop and, inlined, built the buffer's PlainPtr
  -- twice.  With the write, on GHC HEAD 10.1.20260918 (2026-10-16), Storable
  -- constant and scalar at [3, 3] and of an empty array allocated 16 fewer
  -- bytes a call where forced, and scalar ran 13 to 20 fewer instructions a
  -- call.  The write stands in for the SpecConstr that -O1 leaves off: on GHC
  -- HEAD 10.1.20261019 (2026-10-24) with vector patched as issues 570, 571 and
  -- 575 propose, constant and scalar ran 14 to 30 fewer instructions a call and
  -- allocated 16 fewer bytes where forced, but with -fspec-constr they ran from
  -- 2 fewer to 6 more and allocated the same.
  --
  -- DynamicU has the same code, but with a bang.  With the bang here too, on
  -- GHC HEAD 10.1.20261120 (2026-12-30), rerank of a small array of rank 3 ran
  -- 48 more instructions a call in the Dynamic and Ranked modules, 0.9%, all of
  -- them moves to and from the stack, and rerank.one at [3, 3] from 9 fewer to
  -- 3 more.  With one function over vector's generic create for both, on GHC
  -- HEAD 10.1.20261120 (2026-12-10), the Storable modules' scalar, compiled
  -- unspecialised, bound sizeOf and alignment outside the element's lambda and
  -- returned a closure after its dictionary.
  --
  -- INLINE: with INLINABLE, on GHC HEAD 10.1.20260918 (2026-10-16), the
  -- specialisation benchmark's summed reduce at [3, 3] and constant at [3, 3]
  -- and of an empty array allocated one more PlainPtr, 16 bytes a call, and
  -- reduce ran 9 more instructions.
  {-# INLINE vSingleton #-}
  vSingleton a = V.create $ do
    v <- MV.unsafeNew 1
    MV.unsafeWrite v 0 a
    return v
  -- The map and the zips build their result over the indices, which stands in
  -- for the SpecConstr that -O1 leaves off and avoids the lazy element read of
  -- https://github.com/haskell/vector/issues/570.  vector's stream-fused loops
  -- allocate per element.  A zipWith on Doubles allocated 112 bytes an element
  -- at -O1 instead of 8, and still 64 with the SpecConstr of -O2, 56 of them
  -- for that lazy read.  Through zipWithA and zipWith3A, vector's loops took 7
  -- to 49 times as long.
  --
  -- No fusion is lost.  vector's loops fuse with a vector they read, but each
  -- array operation stores its result, so array operations never fused with
  -- their inputs.
  --
  -- Each read is forced before the function is applied to it.  With a function
  -- that GHC cannot see into, on GHC HEAD with vector patched as issue 570
  -- proposes, on views of 200000 Doubles, mapA allocated 40 bytes an element
  -- instead of 80 and zipWithA 72 instead of 152.  With known functions every
  -- operation ran the same number of instructions as before.
  --
  -- The map, the zips, vGenerate and vGenerate' write their result by one loop
  -- over the indices ('genericZipLoop') instead of vector's generate.  With
  -- it, on GHC HEAD 10.1.20261019 (2026-10-21), the specialisation benchmark's
  -- forced mapA and zips ran 21 to 32 fewer instructions a call at [3, 3],
  -- which is 0.9 to 3%, and 2 fewer an element at [400, 500], which is 6 to
  -- 25%.  zipWith3A, zipWith4A and zipWith5A allocated 16 fewer bytes a call at
  -- [3, 3].  iota, through vGenerate', ran 2 fewer instructions an element at
  -- [400, 500], which is 28%, and 15 to 20 fewer a call at [3, 3].
  --
  -- With -fspec-constr too, on the same GHC (2026-10-24) with vector patched as
  -- issues 570, 571 and 575 propose, generate ran 40 to 49 fewer instructions
  -- a call at [3, 3] and 4 to 5 fewer an element at [400, 500], and at -O1
  -- 34 to 58 and 5 to 6 fewer.  At both it allocated 16 fewer bytes a call
  -- where forced.  iota ran 4 to 10 fewer a call and 1 fewer an element with
  -- -fspec-constr, and at both it allocated 16 fewer bytes a call at every size
  -- in Dynamic and Ranked arrays.
  {-# INLINE vMap #-}
  vMap = genericMap ReadForced
  {-# INLINE vZipWith #-}
  vZipWith = genericZipWith ReadForced
  {-# INLINE vZipWith3 #-}
  vZipWith3 = genericZipWith3 ReadForced
  {-# INLINE vZipWith4 #-}
  vZipWith4 = genericZipWith4 ReadForced
  {-# INLINE vZipWith5 #-}
  vZipWith5 = genericZipWith5 ReadForced
  -- Each element read forced, as at vToList.
  {-# INLINE vFold #-}
  vFold f z v = genericFoldlFrom ReadForced 0 f z v
  {-# INLINABLE vSum #-}
  vSum = genericFoldlFrom ReadForced 0 (+) 0
  {-# INLINABLE vProduct #-}
  vProduct = genericFoldlFrom ReadForced 0 (*) 1
  -- Each element read forced, as at vToList.
  {-# INLINE vAll #-}
  vAll = genericAll ReadForced
  -- Each element read forced, as at vToList.
  {-# INLINE vAny #-}
  vAny = genericAny ReadForced
  -- Forced, as at vToList, so a peek that fails fails here.
  {-# INLINE vUnsafeWithElem #-}
  vUnsafeWithElem v i k = let !x = V.unsafeIndex v i in k x
  {-# INLINE vUnsafeFillStrided #-}
  vUnsafeFillStrided = genericUnsafeFillStrided 16
  {-# INLINE vUnsafeConcatViewsN #-}
  vUnsafeConcatViewsN = genericUnsafeConcatViewsN fillIntoS
  -- The walk writes rows of stride 1 and 48 or more elements by a call each,
  -- because its loop over slices takes one fewer instruction an element than
  -- the one loop, on GHC HEAD 10.1.20261120 (2026-12-30).  For the limit of 256
  -- elements at other strides, see 'genericMapStrided'.
  {-# INLINE vMapStrided #-}
  vMapStrided =
    genericMapStrided ReadForced (\ n t -> n < (if t == 1 then 48 else 256))
  {-# INLINE vConcatPadN #-}
  vConcatPadN = genericConcatPadN fillIntoS
  {-# INLINE vZipWithStrided #-}
  vZipWithStrided = genericZipWithStrided ReadForced
  {-# INLINE vZipWith3Strided #-}
  vZipWith3Strided = genericZipWith3Strided ReadForced
  {-# INLINE vZipWith4Strided #-}
  vZipWith4Strided = genericZipWith4Strided ReadForced
  {-# INLINE vZipWith5Strided #-}
  vZipWith5Strided = genericZipWith5Strided ReadForced
  {-# INLINE vUnsafeConcatN #-}
  vUnsafeConcatN = genericUnsafeConcatN

-- Fill a buffer from a given position on, for 'writeViewT'.  The count is not
-- used: a Storable mutable vector has no offset, so the walk writes at a given
-- position as fast as into a separate buffer.
-- INLINABLE: with INLINE, GHC HEAD 10.1.20261120 (2026-12-30) allocated 1.9%
-- more when it compiled this module and RankedS, and pad and the concatenations
-- ran the same instructions.  Now that 'writeViewT' is inlined in the last
-- phase, INLINE would also hide the call of the fill from GHC's specialiser, as
-- told at the SPECIALISE pragma in Data.Array.Internal.Dynamic.
{-# INLINABLE fillIntoS #-}
fillIntoS :: Unbox a
          => Axes -> Int -> Int -> V.Vector a -> MV.MVector s a -> Int
          -> ST s ()
fillIntoS !ax !ao _ !v !out !p = genericUnsafeFillStridedInto 16 ax ao v out p

-- 'V.unsafeCast' between element types of one size, which keeps the
-- length.  'V.unsafeCast' computes it as (n * size) `div` size, a
-- multiplication and a shift a call, which no compiler may cancel, because the
-- product wraps at a large n.
sameSize :: V.Vector a -> V.Vector b
sameSize v = case V.unsafeToForeignPtr0 v of
  (fp, n) -> V.unsafeFromForeignPtr0 (castForeignPtr fp) n

type role Array nominal
newtype Array a = A { unA :: G.Array V.Vector a }
  deriving (Pretty, Generic, Data)

-- Through Generic, so that rnf evaluates the shape, the strides and the offset
-- fully, and the vector to weak head normal form, as vector's rnf does.  It
-- evaluates no element, because every element is stored evaluated.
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

-- INLINABLE: with force INLINE here and in RankedS, on GHC HEAD 10.1.20260918
-- (2026-10-15), the specialisation benchmark's summed force of a dense
-- [400, 500] array ran 1.35 times the instructions.  Inlined into the
-- summing loop, the fill loop took 2 more instructions an element, because
-- it reloaded the vector's address and length from the C stack at every
-- element.  This is a workaround for the NCG's linear register allocator
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27742).  Out of line,
-- force's specialised worker returns the vector boxed, so a summed call at
-- [3, 3] allocates 32 more bytes, and at [3, 3] and at empty arrays the call
-- takes up to 17 more instructions.
-- | Copy the elements of the array into a new vector, in the linearization
-- order.  The result shares no storage with another array.  This is especially
-- useful for a view of a large array, such as @'index' a 0@, which keeps all of
-- the vector of @a@ alive.  Forcing it copies only the elements of the view and
-- allows the large vector to be garbage collected, if nothing else refers to
-- it.
-- O(n) time.
{-# INLINABLE force #-}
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

-- | Convert between types by just reinterpreting the bits as another type.
-- For instance the floating point number @(1.5 :: Float)@ will convert to
-- @(0x3fc00000 :: Word32)@ since they have the same bit representation.
-- Fails if the two types differ in size or have size 0.
-- The alignments are not compared: the elements of the result are only as
-- aligned as those of the source.
{-# INLINE bitcast #-}
bitcast :: forall a b . (HasCallStack, Unbox a, Unbox b) => Array a -> Array b
bitcast (A (G.A sh t)) = A (G.A sh (bitcastT t))

-- The bitcast of the Storable modules, on a view.  It casts the vector by
-- 'sameSize'.
{-# INLINABLE bitcastT #-}
bitcastT :: forall a b . (HasCallStack, Unbox a, Unbox b)
         => T V.Vector a -> T V.Vector b
bitcastT (T ss o v)
  | sza /= szb || sza == 0
  = error $ "bitcast: the types must have the same, nonzero size. "
    ++ show (sza, szb)
  | otherwise = T ss o (sameSize v)
  where sza = sizeOf (undefined :: a)
        szb = sizeOf (undefined :: b)

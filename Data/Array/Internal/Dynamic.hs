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
-- The structural operations here have no constraint on the element that a
-- client could specialise them on.  The copies that this module makes of the
-- INLINABLE functions it calls, for the vector type only, are therefore their
-- specialisations.  Except for the fills that have a SPECIALISE pragma, only
-- -fpolymorphic-specialisation makes them, and it is off by default before GHC
-- 10.0.  Without it, on 9.12.4, a boxed reshape, pad or append took 5 to 8
-- times as long on a transposed [400, 500] view of Doubles.  DynamicS turns it
-- off for the opposite reason.
--
-- GHC turned polymorphic specialisation off by default, and
-- added the flag, after wrong results at run time, such as
-- https://gitlab.haskell.org/ghc/ghc/-/work_items/23469.  The change made to
-- end those is in GHC since 9.14.1, so on older GHCs the speed comes at the
-- risk of such a result.
#if MIN_VERSION_GLASGOW_HASKELL(9,6,3,0)
{-# OPTIONS_GHC -fpolymorphic-specialisation #-}
#endif
module Data.Array.Internal.Dynamic(
  Array(..), Vector, ShapeL,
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
import Control.Exception (assert)
import Control.Monad.ST (ST)
import Data.Coerce (coerce)
import Data.Data (Data)
import qualified Data.Primitive.Array as P
import qualified Data.Vector as V
import qualified Data.Vector.Mutable as MV
import GHC.Generics (Generic)
import GHC.Stack (HasCallStack)
import Test.QuickCheck hiding (generate)
import Text.PrettyPrint.HughesPJClass hiding ((<>))

import Data.Array.Internal (Axes, None, ReadMode(..), ShapeL, Vector(..),
                            constantT, genericAll, genericAny,
                            genericConcatPadN, genericFoldlFrom,
                            genericMapStrided, genericUnsafeConcatN,
                            genericUnsafeConcatViewsN, genericUnsafeFillStrided,
                            genericUnsafeFillStridedInto, rnfViewT)
import qualified Data.Array.Internal.DynamicG as G

instance Vector V.Vector where
  type VecElem V.Vector = None
  -- Naming the arguments of the point-free methods below, with all calls
  -- saturated, changed no allocation of the specialisation benchmark and
  -- no instruction count by more than 0.5%, on GHC HEAD 10.1.20260918
  -- (2026-10-15), and turned this module's copies of them from aliases into
  -- full bodies.
  --
  -- MV.replicate replaces vector's singleton, which fills through its stream
  -- loop.  With it, on GHC HEAD 10.1.20260918 (2026-10-16), the specialisation
  -- benchmark's boxed scalar, constant, reduce at [3, 3], rerank2.one and
  -- single-row zips ran 24 to 40 fewer instructions a call, and rerank at
  -- [3, 3] 150 to 220 fewer.  With -fspec-constr too, on GHC HEAD 10.1.20261019
  -- (2026-10-24) with vector patched as issues 570, 571 and 575 propose, scalar
  -- and constant ran 3 to 7 fewer and rerank at [3, 3] 104 to 232 fewer, and
  -- rerank and rerank.one allocated up to 120 fewer bytes a call, as at -O1.
  --
  -- INLINE: with INLINABLE, on GHC HEAD 10.1.20260918 (2026-10-16), the
  -- specialisation benchmark's boxed rerank and reduce at [3, 3] and
  -- zipWith3A.singleR of an empty array ran 1 to 3% more instructions,
  -- and summed zipWith3A.singleR at [3, 3] 0.2% fewer.  With DynamicU's
  -- MV.unsafeNew and a write instead of MV.replicate, boxed rerank and reduce
  -- ran 18 and 4 to 6 more instructions a call.
  {-# INLINE vSingleton #-}
  vSingleton a = V.create (MV.replicate 1 a)
  -- vFold is vector's.  With a fold over the indices that reads each element
  -- as stored ('genericFoldlFrom'), on GHC HEAD 10.1.20261019 (2026-10-24),
  -- the specialisation benchmark's reduce ran 12 fewer instructions a call at
  -- [3, 3] and 2 fewer an element at [400, 500], but with -fspec-constr 15 and
  -- 1 more.
  {-# INLINE vFold #-}
  vFold = V.foldl'
  -- INLINE: with INLINABLE, on GHC 9.14.1.20260916 (2026-10-25), this module
  -- and Ranked exported specialisations of DynamicG's and RankedG's sumA at
  -- the boxed Vector, still overloaded in the element and without an unfolding
  -- (https://gitlab.haskell.org/ghc/ghc/-/work_items/23050), and rules that
  -- rewrite clients' boxed sumA into calls of them.  Boxed Dynamic sumA then
  -- added through the Num dictionary, which took 16 more bytes an element.
  -- With INLINE no such specialisation is exported.  The Storable and Unboxed
  -- modules, built with -fno-polymorphic-specialisation, make none and keep
  -- INLINABLE.
  --
  -- vSum and vProduct fold over the indices and read each element as stored,
  -- which stands in for the SpecConstr that -O1 leaves off.  Compared with
  -- vector's, on GHC HEAD 10.1.20261019 (2026-10-24) the specialisation
  -- benchmark's sumA and productA ran 10 fewer instructions a call at [3, 3]
  -- and 1 fewer an element at [400, 500], which is 1.3 and 5.3%, and the same
  -- number with -fspec-constr.
  {-# INLINE vSum #-}
  vSum = genericFoldlFrom ReadAsStored 0 (+) 0
  -- INLINE: see vSum.
  {-# INLINE vProduct #-}
  vProduct = genericFoldlFrom ReadAsStored 0 (*) 1
  -- vMaximum and vMinimum have a named argument for the bang.  With it, on
  -- GHC HEAD 10.1.20260918 (2026-10-17), the specialisation benchmark's boxed
  -- maximumA and minimumA ran 13 to 15 fewer instructions a call, up to 4.2%,
  -- on every view but runs, scaled and window.  GHC then copies the fold into
  -- each branch of the case on the view's start, instead of calling a copy at
  -- the top level from one.  With genericMaximum and genericMinimum, which
  -- Storable and Unboxed use, on GHC HEAD 10.1.20261019 (2026-10-24), maximumA
  -- and minimumA ran 6 more instructions a call at [3, 3] and 1 fewer an
  -- element at [400, 500], and with -fspec-constr maximumA ran 15 more a call
  -- and the same number an element.
  {-# INLINE vMaximum #-}
  vMaximum !a = V.maximum a
  {-# INLINE vMinimum #-}
  vMinimum !a = V.minimum a
  -- vAll and vAny read each element by index through unsafeIndexM, which passes
  -- the stored element to the predicate, where unsafeIndex would pass a thunk
  -- of the read.  They stand in for the SpecConstr that -O1 leaves off: on GHC
  -- HEAD with vector patched as issue 570 proposes, on views of 200000 Doubles,
  -- they ran 0.96 of the instructions of vector's at -O1 and the same number
  -- with -fspec-constr.  The bangs are there as at vMaximum: without them, on
  -- GHC HEAD 10.1.20261120 (2026-12-17), anyA and allA of boxed [3, 3] views of
  -- one slice ran 8 more instructions a call.
  {-# INLINE vAll #-}
  vAll q !v = genericAll ReadAsStored q v
  {-# INLINE vAny #-}
  vAny q !v = genericAny ReadAsStored q v
  {-# INLINE vLazyElems #-}
  vLazyElems _ = True
  -- A separate loop over the vector's array, rnfArrayFrom, which gets its
  -- registers from its arguments.  vector's loop, which the default compiles
  -- inside the array's rnf, got them from the code before it.  On GHC HEAD
  -- 10.1.20261019 (2026-10-25), a change in that code moved the specialisation
  -- benchmark's boxed rnf at [400, 500] between 19, 22 and 23 instructions
  -- an element (https://gitlab.haskell.org/ghc/ghc/-/work_items/27981),
  -- the 19 including the load of a dead SPEC argument
  -- (https://gitlab.haskell.org/ghc/ghc/-/work_items/8327).  The separate loop
  -- ran 16 there.  On GHC 9.12.4 it ran 3 to 6 fewer an element than vector's
  -- at [400, 500], and costs a few instructions a call on a short slice.
  {-# INLINABLE vRnfSlice #-}
  vRnfSlice !lo !n !v = case V.toArraySlice (V.unsafeSlice lo n v) of
    (arr, off, len) -> rnfArrayFrom off (off + len) arr
  -- The fill returns a new buffer, at offset 0, but where the fill is out of
  -- line, its caller gets the offset as a value, which a loop over the vector
  -- adds to every index.  The vector is rebuilt here with a literal offset, so
  -- that the loop indexes the array directly.  With that, toUnorderedVectorT of
  -- a view of runs of 200000 boxed Doubles, summed, ran 10.2 instructions an
  -- element instead of 12.2, on GHC HEAD 10.1.20261120 (2026-12-16).
  {-# INLINE vUnsafeFillStrided #-}
  vUnsafeFillStrided axes !ao !l !v =
    case V.toArraySlice (genericUnsafeFillStrided 5 axes ao l v) of
      (arr, off, n) -> assert (off == 0) $ V.unsafeFromArraySlice arr 0 n
  -- vUnsafeConcatViewsN writes each view when the list yields it.  The concat
  -- of vector first builds every vector and then copies them.  The two were
  -- compared on GHC HEAD 10.1.20261019 (2026-10-23), when vUnsafeConcatViewsN
  -- still filled a view into a separate vector and copied it in.  It ran
  -- 0.86 to 0.99 times the instructions on every concat row at [3, 3].  But
  -- on rerank2 at [400, 500], which 'fillIntoB' does not change, it ran 1.05
  -- times the instructions.  According to callgrind, the collector caused most
  -- of that excess.  A third form forced every view before the first write.
  -- Compared with vUnsafeConcatViewsN, that form ran 0.94 to 0.95 times the
  -- instructions at [400, 500] on rerank2's views other than the dense one, but
  -- 1.07 to 1.16 times at [3, 3] on every row.
  {-# INLINE vUnsafeConcatViewsN #-}
  vUnsafeConcatViewsN = genericUnsafeConcatViewsN fillIntoB
  -- The arguments are named so that the out-of-line copy of this inlines the
  -- map instead of calling a copy of it.  On rows of up to 16 elements, the one
  -- loop is faster, by 37 instructions a row of 2, on GHC HEAD 10.1.20261120
  -- (2026-12-30).
  {-# INLINE vMapStrided #-}
  vMapStrided f sh t =
    genericMapStrided ReadAsStored (\ n _ -> n <= 16) f sh t
  {-# INLINE vConcatPadN #-}
  vConcatPadN = genericConcatPadN fillIntoB
  -- INLINE: with NOINLINE, on GHC HEAD 10.1.20261120 (2026-12-30), rotate of
  -- small Dynamic and Ranked arrays ran up to 97 more instructions a call,
  -- 5.5%.
  --
  -- With vector's concat instead, out of line, rotate 1 2 of a view of 500
  -- rows of 2 elements ran 1.07 to 1.08 times the instructions there, and of
  -- small arrays up to 1.05 times.  In pad and rerank, which once built each
  -- vector when the list yielded it, vector's concat was faster on vectors of
  -- 500 elements or more: this function took up to 1.28 times as long at an
  -- allocation area of 32 MB.  Here only rotate still calls this, and its
  -- slices share one vector.
  {-# INLINE vUnsafeConcatN #-}
  vUnsafeConcatN = genericUnsafeConcatN

-- Fill a buffer from a given position on, for 'writeViewT'.  The count is not
-- used, because every view is filled in place.  A fill by 'genericFillInto'
-- would first write a view without runs of 5 consecutive elements into a
-- separate vector and then copy it.  With it, pad, ravel and concatOuter.map
-- ran up to 1.35 times the instructions at [400, 500] and up to 1.7 times at
-- [3, 3], on GHC HEAD 10.1.20261120 (2026-12-30) with an allocation area of 32
-- MB.  But pad of small Shaped slices ran 27 fewer.
{-# INLINE fillIntoB #-}
fillIntoB :: Axes -> Int -> Int -> V.Vector a -> MV.MVector s a -> Int
          -> ST s ()
fillIntoB !ax !ao _ !v !out !p = genericUnsafeFillStridedInto 5 ax ao v out p

-- The rule that this pragma makes is for clients.  'writeViewT' is inlined
-- after GHC's specialiser has run, so the specialiser does not see the call of
-- the fill in 'fillIntoB'.  Without the rule that call stayed overloaded, and
-- pad of large boxed arrays ran up to 6.5 times the instructions on GHC HEAD
-- 10.1.20261120 (2026-12-30).  With 'fillIntoB' NOINLINE instead, each view of
-- a small boxed array that is filled took 10 more instructions, for one more
-- call.
{-# SPECIALISE genericUnsafeFillStridedInto
  :: Int -> Axes -> Int -> V.Vector a -> MV.MVector s a -> Int -> ST s () #-}
-- The same for the fill into a new vector, in a client of an INLINABLE
-- operation.  GHC follows the calls of such an operation only if it can
-- specialise them by a dictionary that has methods, and that of an element of a
-- boxed vector ('None') has none.  Without this rule, on GHC HEAD
-- 10.1.20261120 (2027-01-01), reshape of a small boxed Shaped array that is
-- filled ran 1.9 to 2.4 times the instructions in a module that fills no boxed
-- vector otherwise.
{-# SPECIALISE genericUnsafeFillStrided
  :: Int -> Axes -> Int -> Int -> V.Vector a -> V.Vector a #-}

-- Reduce the elements of an array at the indices [i .. hi - 1] to normal form.
-- The function is recursive, so that its loop is compiled separately.
{-# INLINABLE rnfArrayFrom #-}
rnfArrayFrom :: NFData a => Int -> Int -> P.Array a -> ()
rnfArrayFrom !i !hi !arr
  | i >= hi = ()
  | otherwise = rnf (P.indexArray arr i) `seq` rnfArrayFrom (i + 1) hi arr

type role Array nominal
newtype Array a = A { unA :: G.Array V.Vector a }
  deriving (Pretty, Generic, Data)

instance NFData a => NFData (Array a) where
  {-# INLINABLE rnf #-}
  rnf (A (G.A sh t)) = rnf sh `seq` rnfViewT sh t

-- Point-free, like the point-free wrappers and instance methods below.  Naming
-- the arguments of them all, with the specialisation benchmark's calls
-- saturated, on GHC HEAD 10.1.20260918 (2026-10-15), changed no allocation but
-- toVector's, 32 bytes less a call at a small dense view of boxed elements.  It
-- changed no instruction count by more than 1% but toVector's, 4% more at the
-- empty size, where the benchmark then called the bare function out of line.
--
-- With the calls as written (2026-10-14), naming the argument of a pragma-free
-- alias of an INLINE function, such as fmap = mapA, while that function stayed
-- point-free, was worse.  The alias applied the function to more arguments than
-- its INLINE counts, got its body and was too big for GHC to inline at any
-- call.  Calls of fmap, foldr, traverse and sequenceA then allocated up to 728
-- more bytes, also where summed.
instance (Show a) => Show (Array a) where
  {-# INLINE showsPrec #-}
  showsPrec p = showsPrec p . unA

instance (Read a) => Read (Array a) where
  {-# INLINABLE readsPrec #-}
  readsPrec p s = [(A a, r) | (a, r) <- readsPrec p s]

instance Eq (G.Array V.Vector a) => Eq (Array a) where
  {-# INLINE (==) #-}
  x == y = unA x == unA y

instance Ord (G.Array V.Vector a) => Ord (Array a) where
  {-# INLINE compare #-}
  compare x y = compare (unA x) (unA y)

-- Not G.size . unA, a wrapper, which would be INLINE.  Inlined into the
-- specialisation benchmark, it ran 3 more instructions a call than this form,
-- which is called out of line, on GHC HEAD 10.1.20261019 (2026-10-23).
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
toList :: Array a -> [a]
toList = G.toList . unA

-- | Convert from a list with the elements given in the linearization order.
-- Fails if the given shape does not have the same number of elements as the list.
-- O(n) time.
{-# INLINE fromList #-}
fromList :: (HasCallStack) => ShapeL -> [a] -> Array a
fromList ss = A . G.fromList ss

-- | Convert to a vector with the elements in the linearization order.
-- O(n) or O(1) time (the latter if the vector is already in the linearization order).
-- The O(1) result can be a slice of a larger vector, which it keeps alive;
-- 'force' the array first to get a vector of just its elements.
{-# INLINE toVector #-}
toVector :: Array a -> V.Vector a
toVector = G.toVector . unA

-- | Convert from a vector with the elements given in the linearization order.
-- Fails if the given shape does not have the same number of elements as the
-- vector.
-- O(1) time.
{-# INLINE fromVector #-}
fromVector :: (HasCallStack) => ShapeL -> V.Vector a -> Array a
fromVector ss = A . G.fromVector ss

-- | Make sure the underlying vector is in the linearization order.
-- If the elements already lie in that order in one part of the vector, the
-- result shares that part and keeps the whole vector alive; 'force' copies them
-- out.
-- This is semantically an identity function, but can have big performance
-- implications.
-- O(n) or O(1) time.
{-# INLINE normalize #-}
normalize :: Array a -> Array a
normalize = A . G.normalize . unA

-- | Copy the elements of the array into a new vector, in the linearization
-- order.  The result shares no storage with another array.  This is especially
-- useful for a view of a large array, such as @'index' a 0@, which keeps all of
-- the vector of @a@ alive.  Forcing it copies only the elements of the view and
-- allows the large vector to be garbage collected, if nothing else refers to
-- it.
-- O(n) time.
{-# INLINE force #-}
force :: Array a -> Array a
force = A . G.force . unA

-- | Change the shape of an array.  Fails if the arrays have different number of elements.
-- O(n) or O(1) time.
{-# INLINE reshape #-}
reshape :: (HasCallStack) => ShapeL -> Array a -> Array a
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
scalar :: a -> Array a
scalar = A . G.scalar

-- | Convert a scalar (rank 0) array to a value.
-- Fails if the array is not a scalar.
-- O(1) time.
{-# INLINE unScalar #-}
unScalar :: (HasCallStack) => Array a -> a
unScalar = G.unScalar . unA

-- | Make an array with all elements having the same value.
-- O(1) time.
{-# INLINE constant #-}
constant :: (HasCallStack) => ShapeL -> a -> Array a
constant sh = A . G.constant sh

-- | Map over the array elements.
-- O(n) time.
{-# INLINE mapA #-}
mapA :: (a -> b) -> Array a -> Array b
mapA f = A . G.mapA f . unA

instance Functor Array where
  {-# INLINE fmap #-}
  fmap = mapA
  -- A view that repeats one element, as constant builds it, while the default
  -- maps over every element.  The array is forced, as by the default.
  {-# INLINE (<$) #-}
  x <$ A (G.A sh _) = A (G.A sh (constantT sh x))

instance Foldable Array where
  {-# INLINE foldr #-}
  foldr = foldrA
  -- length and null use the shape instead of walking the elements.
  {-# INLINE length #-}
  length = size
  null = (== 0) . size

instance Traversable Array where
  {-# INLINE traverse #-}
  traverse = traverseA

-- | Combine the elements of two arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWithA #-}
zipWithA :: (HasCallStack) => (a -> b -> c) -> Array a -> Array b -> Array c
zipWithA f a b = A $ G.zipWithA f (unA a) (unA b)

-- | Combine the elements of three arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWith3A #-}
zipWith3A :: (HasCallStack) => (a -> b -> c -> d) -> Array a -> Array b -> Array c -> Array d
zipWith3A f a b c = A $ G.zipWith3A f (unA a) (unA b) (unA c)

-- | Combine the elements of four arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWith4A #-}
zipWith4A :: (HasCallStack) => (a -> b -> c -> d -> e) -> Array a -> Array b -> Array c -> Array d -> Array e
zipWith4A f a b c d = A $ G.zipWith4A f (unA a) (unA b) (unA c) (unA d)

-- | Combine the elements of five arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWith5A #-}
zipWith5A :: (HasCallStack) => (a -> b -> c -> d -> e -> f) -> Array a -> Array b -> Array c -> Array d -> Array e -> Array f
zipWith5A f a b c d e = A $ G.zipWith5A f (unA a) (unA b) (unA c) (unA d) (unA e)

-- | Pad each dimension on the low and high side with the given value.
-- Fails if the padding list is longer than the rank or a padding is negative.
-- O(n) time.
-- With no padding, the result is the array itself and shares its vector;
-- 'force' copies it out.
{-# INLINE pad #-}
pad :: (HasCallStack) => [(Int, Int)] -> a -> Array a -> Array a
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
append :: (HasCallStack) => Array a -> Array a -> Array a
append x y = A $ G.append (unA x) (unA y)

-- | Concatenate a number of arrays into a single array.
-- Fails if the list is empty, an array has rank 0 or any but the outer
-- dimensions differ.
-- O(n) time.
-- With one array, the result is that array and shares its vector; 'force'
-- copies it out.
{-# INLINE concatOuter #-}
concatOuter :: (HasCallStack) => [Array a] -> Array a
concatOuter = A . G.concatOuter . coerce

-- INLINE: with the wrapper modules' ravel at the pragma that its type suggests,
-- INLINABLE or none, on GHC HEAD 10.1.20260918 (2026-10-15), the specialisation
-- benchmark allocated 16 to 72 more bytes a call.  With INLINE, ravel of one
-- subarray allocates 16 more bytes a call where forced at the small size and 24
-- fewer where summed, through the thunk that DynamicG's header describes for
-- rev.
-- | Turn a rank-1 array of arrays into a single array by making the outer array into the outermost
-- dimension of the result array.  All the arrays must have the same shape,
-- and there must be at least one.
-- Fails if the outer array does not have rank 1.
-- O(n) time.
-- With one array, the result is a view of it and shares its vector; 'force'
-- copies it out.
{-# INLINE ravel #-}
ravel :: (HasCallStack) => Array (Array a) -> Array a
ravel = A . G.ravel . G.coerceA . unA

-- | Turn an array into a nested array, this is the inverse of 'ravel'.
-- I.e., @ravel . unravel == id@ where the outermost dimension is not empty.
-- Fails if the array has rank 0.
{-# INLINE unravel #-}
unravel :: (HasCallStack) => Array a -> Array (Array a)
unravel = A . G.unravelWith A . unA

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
rotate :: (HasCallStack) => Int -> Int -> Array a -> Array a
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
rerank :: (HasCallStack) => Int -> (Array a -> Array b) -> Array a -> Array b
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
rerank2 :: (HasCallStack) => Int -> (Array a -> Array b -> Array c) -> Array a -> Array b -> Array c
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
reduce :: (a -> a -> a) -> a -> Array a -> Array a
reduce f z = A . G.reduce f z . unA

-- | 'foldr' for Arrays, as the modules with constrained elements have it.
--
-- Note that this 'Array' actually has 'Traversable' anyway.
{-# INLINE foldrA #-}
foldrA :: (a -> b -> b) -> b -> Array a -> b
foldrA f z = G.foldrA f z . unA

-- | 'traverse' for Arrays, as the modules with constrained elements have it.
--
-- Note that this 'Array' actually has 'Traversable' anyway.
{-# INLINE traverseA #-}
traverseA :: forall a b f . Applicative f
          => (a -> f b) -> Array a -> f (Array b)
traverseA f = fmap A . G.traverseA f . unA

-- | Check if all elements of the array are equal.
{-# INLINE allSameA #-}
allSameA :: (Eq a) => Array a -> Bool
allSameA = G.allSameA . unA

instance (Arbitrary a) => Arbitrary (Array a) where
  {-# INLINABLE arbitrary #-}
  arbitrary = A <$> arbitrary

-- INLINABLE: with sumA INLINE here, in the other wrapper modules and
-- in DynamicG and RankedG, on GHC HEAD 10.1.20260918 (2026-10-15), the
-- specialisation benchmark's Storable and Unboxed rerank of [3, 3] views whose
-- subarrays are not contiguous allocated 120 more bytes a call.  Inlined
-- into rerank's function, sumT's loop over such a subarray is a closure
-- of 40 bytes (https://gitlab.haskell.org/ghc/ghc/-/work_items/14068),
-- and out of line it is a join point.  On views whose subarrays are
-- contiguous, boxed rerank of [400, 500] ran up to 1.2 times the
-- instructions, because its loop checked the heap at every element
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/25642), and Shaped Unboxed
-- rerank of [400, 500] ran 1.5 times, by an unidentified GHC issue.  Out of
-- line, sumA costs 4 to 8 more instructions a contiguous Storable subarray,
-- which is up to 1.04% at [3, 3], except in Shaped on bcastmid.  ShapedG's sumA
-- stays INLINE, as measured.
-- | Sum of all elements.
{-# INLINABLE sumA #-}
sumA :: (Num a) => Array a -> a
sumA = G.sumA . unA

-- | Product of all elements.
{-# INLINE productA #-}
productA :: (Num a) => Array a -> a
productA = G.productA . unA

-- | Maximum of all elements.
-- The layout of the array decides which of several equal elements, such as
-- @0.0@ and @-0.0@, is returned, and which pairs of elements are compared.  An
-- element may be compared with itself.
-- Fails if the array is empty.
{-# INLINE maximumA #-}
maximumA :: (HasCallStack, Ord a) => Array a -> a
maximumA = G.maximumA . unA

-- | Minimum of all elements.
-- The layout of the array decides which of several equal elements, such as
-- @0.0@ and @-0.0@, is returned, and which pairs of elements are compared.  An
-- element may be compared with itself.
-- Fails if the array is empty.
{-# INLINE minimumA #-}
minimumA :: (HasCallStack, Ord a) => Array a -> a
minimumA = G.minimumA . unA

-- | Test if the predicate holds for any element.
-- The elements are tested in no particular order, so if the predicate fails on
-- one of them, the layout of the array decides whether @anyA@ fails.
{-# INLINE anyA #-}
anyA :: (a -> Bool) -> Array a -> Bool
anyA p = G.anyA p . unA

-- | Test if the predicate holds for all elements.
-- The elements are tested in no particular order, so if the predicate fails on
-- one of them, the layout of the array decides whether @allA@ fails.
{-# INLINE allA #-}
allA :: (a -> Bool) -> Array a -> Bool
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
update :: (HasCallStack) =>
          Array a -> [([Int], a)] -> Array a
update a = A . G.update (unA a)

-- | Generate an array with a function that computes the value for each index.
{-# INLINE generate #-}
generate :: (HasCallStack) => ShapeL -> ([Int] -> a) -> Array a
generate sh = A . G.generate sh

-- | Iterate a function n times.
-- Fails if n is negative.
{-# INLINE iterateN #-}
iterateN :: (HasCallStack) => Int -> (a -> a) -> a -> Array a
iterateN n f = A . G.iterateN n f

-- | Generate a vector from 0 to n-1.
-- Each element is evaluated to weak head normal form as it is stored.
-- Fails if n is negative.
{-# INLINE iota #-}
iota :: (HasCallStack, Num a) => Int -> Array a
iota = A . G.iota

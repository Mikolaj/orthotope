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
-- the specialiser copies the INLINABLE functions this module calls
-- for the vector type alone and rewrites the unfoldings this
-- module exports to call the copies.  A copy has no unfolding
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/23050), so a client cannot
-- specialise it on the element type: on a transposed [400, 500] view of
-- Doubles, pad and rotate took 19 and 8 times as long as with the flag off.
-- The flag is off in all six Storable and Unboxed modules: off in the Dynamic
-- ones alone, it left the Ranked and Shaped ones, which import DynamicS and
-- DynamicU for their instances, making the copies instead.  It can go once
-- the GHCs supported carry the fix of that issue: with the copies' unfoldings
-- exposed, as -fexpose-overloaded-unfoldings does, clients specialised pad and
-- rotate again.  9.6.3 is the first GHC to know the flag.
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
import Control.Exception (assert)
import Control.Monad.ST (ST)
import Data.Coerce (coerce)
import Data.Data (Data)
import qualified Data.Vector.Storable as V
import qualified Data.Vector.Storable.Mutable as MV
import Data.Word (Word16, Word32, Word8)
#if !defined(x86_64_HOST_ARCH) && !defined(aarch64_HOST_ARCH)
import Data.Word (Word64)
#endif
import Foreign.ForeignPtr (castForeignPtr)
import Foreign.Storable (alignment, sizeOf)
import GHC.Exts (build)
import GHC.Generics (Generic)
import GHC.Stack (HasCallStack)
import Test.QuickCheck hiding (generate)
import Text.PrettyPrint.HughesPJClass hiding ((<>))

import Data.Array.Internal (Axes, ReadMode(..), ShapeL, T(..), Vector(..),
                            genericConcatPadN, genericFoldlFrom, genericForce,
                            genericFromListExactN, genericFromListN,
                            genericMapStrided, genericMaximum, genericMinimum,
                            genericUnsafeConcatN, genericUnsafeConcatViewsN,
                            genericUnsafeFillStridedInto,
                            genericUnsafeUpdateOwned, genericUpdate,
                            genericZipWith3Strided, genericZipWith4Strided,
                            genericZipWith5Strided, genericZipWithStrided)
import qualified Data.Array.Internal.Dynamic as D
import qualified Data.Array.Internal.DynamicG as G

type Unbox = V.Storable

instance Vector V.Vector where
  type VecElem V.Vector = Unbox
  -- Point-free, as are the point-free methods below, for the reason at the
  -- boxed instance in Data.Array.Internal.Dynamic.
  {-# INLINE vIndex #-}
  vIndex = (V.!)
  {-# INLINE vUnsafeIndex #-}
  vUnsafeIndex = V.unsafeIndex
  {-# INLINE vLength #-}
  vLength = V.length
  -- INLINE: F1, directly fusing: its list is a build, which fold/build fuses
  -- with a consumer's foldr where it is inlined.
  --
  -- vToList, vFold, vAll and vAny hand each element to a function of the
  -- client's, so they read it by index and force it, where vector's own hand on
  -- Storable's read as a thunk (https://github.com/haskell/vector/issues/570)
  -- that a function GHC cannot see into, or a consumer keeping the elements,
  -- as traverseA does, takes as it is, 40 bytes an element holding the vector.
  -- On GHC HEAD with vector patched as the issue proposes and -fspec-constr,
  -- the operations reading through them took 0.95 to 1.02 of their time; at
  -- -O1, anyA and allA took 0.61 and 0.91 of it, fixed or not, so there vAll
  -- and vAny stand in for the SpecConstr that -O1 leaves off too.  The sums
  -- vSum and vProduct fold over the indices too, which stands in for the
  -- SpecConstr that -O1 leaves off, though their functions are the element's
  -- class methods, which a call the client specialises knows, so the read is no
  -- thunk there: against vector's own, on GHC HEAD 10.1.20261019 (2026-10-24)
  -- the specialisation benchmark's sumA and productA ran 10 instructions a call
  -- fewer at [3, 3], 1.6%, and 1 an element fewer at [400, 500], 17%, and as
  -- many with -fspec-constr; vMaximum and vMinimum fold over the indices, for
  -- the reason at them.
  {-# INLINE vToList #-}
  vToList v = build $ \ cons nil ->
    let !n = V.length v
        go !i | i >= n = nil
              | otherwise = let !x = V.unsafeIndex v i in cons x (go (i + 1))
    in  go 0
  {-# INLINE vFromList #-}
  vFromList = V.fromList
  -- By one foldr, for the reason at 'genericFromListN'.
  {-# INLINE vFromListN #-}
  vFromListN = genericFromListN
  {-# INLINE vFromListExactN #-}
  vFromListExactN = genericFromListExactN
  -- By a write into a vector of one element rather than by vector's singleton,
  -- which fills through its stream loop and, inlined, built the buffer's
  -- PlainPtr twice: on GHC HEAD 10.1.20260918 (2026-10-16) Storable constant
  -- and scalar at [3, 3] and of an empty array allocated 16 bytes a call less
  -- where forced, and scalar ran 13 to 20 instructions a call fewer.  The write
  -- stands in for the SpecConstr that -O1 leaves off: on GHC HEAD 10.1.20261019
  -- (2026-10-24) with vector patched as issues 570, 571 and 575 propose,
  -- constant and scalar ran 14 to 30 instructions a call fewer and allocated
  -- 16 bytes less where forced, but with -fspec-constr from 2 fewer to 6 more,
  -- allocating as many.  Not shared with DynamicU's through one function
  -- over vector's generic create: on GHC HEAD 10.1.20261120 (2026-12-10) the
  -- Storable modules' scalar, compiled unspecialised, then bound sizeOf and
  -- alignment outside the element's lambda and returned a closure after its
  -- dictionary.
  --
  -- INLINE: on GHC HEAD 10.1.20260918 (2026-10-16), under INLINABLE, summed,
  -- the specialisation benchmark's reduce at [3, 3] and constant at [3, 3] and
  -- of an empty array allocated a PlainPtr more, 16 bytes a call, and reduce
  -- ran 9 instructions more.
  {-# INLINE vSingleton #-}
  vSingleton a = V.create $ do
    v <- MV.unsafeNew 1
    MV.unsafeWrite v 0 a
    return v
  {-# INLINE vReplicate #-}
  vReplicate = V.replicate
  -- The map and the zips build their result over the indices, which stands
  -- in for the SpecConstr that -O1 leaves off and works around the lazy
  -- element read of https://github.com/haskell/vector/issues/570: vector's own
  -- stream-fused loops allocate per element, a zipWith on Doubles 112 bytes an
  -- element at -O1, against 8, taking through zipWithA and zipWith3A 7 to 49
  -- times as long, and still 64 with the SpecConstr of -O2, 56 of them that
  -- lazy read.  No fusion is given up: vector's fuse with a vector they read,
  -- but each array operation stores its result, so the array operations never
  -- fused their inputs; a map of a map allocates one vector per map, with
  -- vector's map as with this one.  Each read is forced before the function
  -- takes it: given a function GHC cannot see into, on GHC HEAD with vector
  -- patched as issue 570 proposes, on views of 200000 Doubles, mapA allocated
  -- 40 bytes an element where 80 and zipWithA 72 where 152, and given known
  -- functions every operation ran as many instructions as before.  The map
  -- and the zips write it by a loop of their own ('indexLoop') rather than by
  -- generate, and so do vGenerate and vGenerate': on GHC HEAD 10.1.20261019
  -- (2026-10-21) the specialisation benchmark's forced mapA and zips ran 21 to
  -- 32 instructions a call fewer at [3, 3], 0.9 to 3%, and 2 an element fewer
  -- at [400, 500], 6 to 25%, zipWith3A, zipWith4A and zipWith5A allocating 16
  -- bytes a call less at [3, 3], and iota, through vGenerate', 2 an element
  -- fewer at [400, 500], 28%, and 15 to 20 a call fewer at [3, 3].  With
  -- -fspec-constr too: on GHC HEAD 10.1.20261019 (2026-10-24) with vector
  -- patched as issues 570, 571 and 575 propose, generate, through vGenerate,
  -- ran 40 to 49 instructions a call fewer at [3, 3] and 4 to 5 an element
  -- fewer at [400, 500], as against 34 to 58 and 5 to 6 at -O1, allocating 16
  -- bytes a call less where forced at both; and iota, through vGenerate', 4
  -- to 10 a call fewer at [3, 3] and 1 an element fewer at [400, 500], as
  -- against 15 to 20 and 2, allocating 16 bytes a call less at every size
  -- in Dynamic and Ranked arrays at both.
  {-# INLINE vMap #-}
  vMap f v = indexLoop (V.length v) (\ i -> let !x = V.unsafeIndex v i in f x)
  {-# INLINE vZipWith #-}
  vZipWith f a b =
    indexLoop (V.length a `min` V.length b) $ \ i ->
      let !x = V.unsafeIndex a i
          !y = V.unsafeIndex b i
      in  f x y
  {-# INLINE vZipWith3 #-}
  vZipWith3 f a b c =
    indexLoop (V.length a `min` V.length b `min` V.length c) $ \ i ->
      let !x = V.unsafeIndex a i
          !y = V.unsafeIndex b i
          !z = V.unsafeIndex c i
      in  f x y z
  {-# INLINE vZipWith4 #-}
  vZipWith4 f a b c d =
    indexLoop (V.length a `min` V.length b `min` V.length c
                `min` V.length d) $ \ i ->
      let !x = V.unsafeIndex a i
          !y = V.unsafeIndex b i
          !z = V.unsafeIndex c i
          !u = V.unsafeIndex d i
      in  f x y z u
  {-# INLINE vZipWith5 #-}
  vZipWith5 f a b c d e =
    indexLoop (V.length a `min` V.length b `min` V.length c
                `min` V.length d `min` V.length e) $ \ i ->
      let !x = V.unsafeIndex a i
          !y = V.unsafeIndex b i
          !z = V.unsafeIndex c i
          !u = V.unsafeIndex d i
          !w = V.unsafeIndex e i
      in  f x y z u w
  {-# INLINE vAppend #-}
  vAppend = (V.++)
  -- INLINE: not for fusion; F1 reads no fusion here: V.concat hands its list to
  -- vector's fromVectors, which refers to it three times, so it fuses with no
  -- producer.
  {-# INLINE vConcat #-}
  vConcat = V.concat
  -- Each element read forced, as at vToList.
  {-# INLINE vFold #-}
  vFold f z v = genericFoldlFrom f z 0 v
  {-# INLINE vSlice #-}
  vSlice = V.slice
  {-# INLINE vUnsafeSlice #-}
  vUnsafeSlice = V.unsafeSlice
  -- Named, so that the method's out-of-line copy, which runs where a call
  -- goes through the dictionary, saturates genericFoldlFrom and inlines its
  -- loop: point-free, on GHC HEAD 10.1.20261120 (2026-12-11), that copy called
  -- genericFoldlFrom's own, and a client built -fno-specialise ran sumA at
  -- Double over 10000 elements in 65% more instructions, though productA,
  -- INLINE, in 97% fewer, the client then inlining the method; with the
  -- specialiser on, both forms ran alike.
  {-# INLINABLE vSum #-}
  vSum v = genericFoldlFrom (+) 0 0 v
  -- Named: see vSum's.
  {-# INLINABLE vProduct #-}
  vProduct v = genericFoldlFrom (*) 1 0 v
  -- INLINE as DynamicU's vMaximum and vMinimum, which the header of
  -- Data.Array.Internal measures with productT, maximumT and minimumT.
  --
  -- The maximum and the minimum fold over the indices, in the order of vector's
  -- foldl1', as DynamicU's do: on GHC HEAD 10.1.20261019 (2026-10-21) the
  -- specialisation benchmark's forced maximumA and minimumA ran 3 instructions
  -- a call fewer at [3, 3] and 1 an element fewer at [400, 500], 10 to 12.5%,
  -- than through vector's own.  This stands in for the SpecConstr that -O1
  -- leaves off: on GHC HEAD 10.1.20261019 (2026-10-24) with vector patched
  -- as issues 570, 571 and 575 propose and -fspec-constr, they ran as many
  -- instructions as through vector's own but on views of runs and windows,
  -- whose runs they then folded, 55 to 61 a call more at [3, 3] and 0.06 to
  -- 0.07 an element more at [400, 500].
  {-# INLINE vMaximum #-}
  vMaximum v = genericMaximum v
  -- INLINE and folded as vMaximum is.
  {-# INLINE vMinimum #-}
  vMinimum v = genericMinimum v
  -- Not by (//), for the reason at 'genericUpdate'.
  {-# INLINE vUpdate #-}
  vUpdate = genericUpdate
  {-# INLINE vGenerate #-}
  vGenerate n g = indexLoop (max 0 n) g
  -- Each element read forced, as at vToList.
  {-# INLINE vAll #-}
  vAll q v = go 0
    where !n = V.length v
          go !i | i >= n = True
                | otherwise = let !x = V.unsafeIndex v i in q x && go (i + 1)
  -- Each element read forced, as at vToList.
  {-# INLINE vAny #-}
  vAny q v = go 0
    where !n = V.length v
          go !i | i >= n = False
                | otherwise = let !x = V.unsafeIndex v i in q x || go (i + 1)
  -- Forced, as at vToList, so a peek that fails fails here.
  {-# INLINE vUnsafeWithElem #-}
  vUnsafeWithElem v i k = let !x = V.unsafeIndex v i in k x
  {-# INLINE vGenerate' #-}
  vGenerate' n g = indexLoop (max 0 n) g
  -- The arguments bound and banged, unlike the methods around it: defined as
  -- fillStridedS alone, an unfolding with no binders, of which the specialiser
  -- makes no copy, the method's calls in the specialised code of the test
  -- suite's DynamicGTest, RankedGTest and ShapedGTest went to fillStridedS's
  -- worker unspecialised, with its dictionary, on GHC HEAD 10.1.20261019
  -- (2026-10-24); with the arguments bound and banged, each goes to a
  -- copy specialised to its element type.  Bound but not banged, they are
  -- eta-reduced away, and the unfolding is fillStridedS alone again.
  {-# INLINE vUnsafeFillStrided #-}
  vUnsafeFillStrided !ax !ao !l !v = fillStridedS ax ao l v
  {-# INLINE vForce #-}
  vForce = genericForce
  {-# INLINE vUnsafeUpdateOwned #-}
  vUnsafeUpdateOwned = genericUnsafeUpdateOwned
  {-# INLINE vUnsafeConcatViewsN #-}
  vUnsafeConcatViewsN = genericUnsafeConcatViewsN fillIntoS
  {-# INLINE vMapStrided #-}
  vMapStrided = genericMapStrided ReadForced True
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

-- A vector of n elements, the ith g i, written over the indices.
{-# INLINE indexLoop #-}
indexLoop :: Unbox a => Int -> (Int -> a) -> V.Vector a
indexLoop !n g = V.create $ do
  mv <- MV.unsafeNew n
  let go !i | i >= n = return mv
            | otherwise = MV.unsafeWrite mv i (g i) >> go (i + 1)
  go 0

-- Elements of one byte, and of two, four and eight bytes aligned to a multiple
-- of their size, are filled as Word8, Word16, Word32 and Bits64, so that a
-- caller general in the element type reads and writes no element through
-- its Storable dictionary and boxes none: the dictionary gives the size and
-- the alignment, once a call.  Bits64 is Double, not Word64, on x86-64 and
-- AArch64, whose loads and stores of a Double keep its bits, a NaN's included:
-- with Word64, on x86-64 and GHC HEAD 10.1.20260918 (2026-10-16), the fill
-- copied each element through a general register and spilled another around
-- every second store, one instruction an element more.  Elsewhere it is
-- Word64: there a Double's load or store may change a NaN's bits.  The body
-- of 'vUnsafeFillStrided', outside the instance: on GHC 9.12.4 (2026-10-16)
-- a client called the INLINABLE method unspecialised, and the specialisation
-- benchmark's Storable force of a small strided array ran 16% more instructions
-- in Dynamic and 20% in Shaped than through this function.
{-# INLINABLE fillStridedS #-}
fillStridedS :: forall a. Unbox a
             => Axes -> Int -> Int -> V.Vector a -> V.Vector a
fillStridedS !ax !ao !l !v = assert (l > 0) $ V.create $ do
  out <- MV.unsafeNew l
  fillIntoS ax ao l v out 0
  return out

-- The fill of 'fillStridedS' into a buffer from a position, for 'writeViewT'
-- too, the buffer cast as the vector is: a Storable mutable vector carries no
-- offset, so the walk writes it at a position given as fast as a buffer of its
-- own, the count unused.
{-# INLINABLE fillIntoS #-}
fillIntoS :: forall a s. Unbox a
          => Axes -> Int -> Int -> V.Vector a -> MV.MVector s a -> Int
          -> ST s ()
fillIntoS !ax !ao _ !v !out !p
  | sz == 8 && aligned = intoBits64 ax ao (sameSize v) (sameSizeM out) p
  | sz == 4 && aligned = intoWord32 ax ao (sameSize v) (sameSizeM out) p
  | sz == 2 && aligned = intoWord16 ax ao (sameSize v) (sameSizeM out) p
  | sz == 1 = intoWord8 ax ao (sameSize v) (sameSizeM out) p
  -- Any other element is read by Storable's own read, a thunk holding the
  -- vector (https://github.com/haskell/vector/issues/570), which the store
  -- forces at once where the caller specialises the fill, and which is built
  -- an element where it does not.
  | otherwise = genericUnsafeFillStridedInto 16 ax ao v out p
  where sz = sizeOf (undefined :: a)
        aligned = alignment (undefined :: a) `rem` sz == 0

-- 'V.unsafeCast' between element types of one size, the length
-- kept: 'V.unsafeCast' computes it again, (n * size) `div` size, a
-- multiplication and a shift a call, which no compiler may cancel, the
-- product wrapping at a large n.
sameSize :: V.Vector a -> V.Vector b
sameSize v = case V.unsafeToForeignPtr0 v of
  (fp, n) -> V.unsafeFromForeignPtr0 (castForeignPtr fp) n

-- 'sameSize' of a mutable vector.
sameSizeM :: MV.MVector s a -> MV.MVector s b
sameSizeM v = case MV.unsafeToForeignPtr0 v of
  (fp, n) -> MV.unsafeFromForeignPtr0 (castForeignPtr fp) n

-- The fills 'fillIntoS' uses for elements of one, two, four and eight
-- bytes, one specialisation of 'genericUnsafeFillStridedInto' each.
{-# INLINE intoWord8 #-}
intoWord8 :: Axes -> Int -> V.Vector Word8 -> MV.MVector s Word8 -> Int
          -> ST s ()
intoWord8 = genericUnsafeFillStridedInto 16

{-# INLINE intoWord16 #-}
intoWord16 :: Axes -> Int -> V.Vector Word16 -> MV.MVector s Word16 -> Int
           -> ST s ()
intoWord16 = genericUnsafeFillStridedInto 16

{-# INLINE intoWord32 #-}
intoWord32 :: Axes -> Int -> V.Vector Word32 -> MV.MVector s Word32 -> Int
           -> ST s ()
intoWord32 = genericUnsafeFillStridedInto 16

{-# INLINE intoBits64 #-}
intoBits64 :: Axes -> Int -> V.Vector Bits64 -> MV.MVector s Bits64 -> Int
           -> ST s ()
intoBits64 = genericUnsafeFillStridedInto 16

#if defined(x86_64_HOST_ARCH) || defined(aarch64_HOST_ARCH)
type Bits64 = Double
#else
type Bits64 = Word64
#endif

type role Array nominal
newtype Array a = A { unA :: G.Array V.Vector a }
  deriving (Pretty, Generic, Data)

-- Through Generic, so that rnf evaluates the shape, the strides and the offset
-- fully and the vector to weak head normal form, as vector's own rnf does, and
-- no element, every element being stored evaluated; the boxed modules' rnf
-- evaluates the elements of the view.
instance NFData (Array a)

-- Point-free, as are the point-free wrappers and instance methods below, for
-- the reason at the Show instance of Data.Array.Internal.Dynamic.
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
-- Where the elements already lie in that order in one part of the vector,
-- the result keeps that part without copying it, and so keeps the whole
-- vector alive; 'force' copies them out.
-- This is semantically an identity function, but can have big performance
-- implications.
-- O(n) or O(1) time.
{-# INLINE normalize #-}
normalize :: (Unbox a) => Array a -> Array a
normalize = A . G.normalize . unA

-- INLINABLE: on GHC HEAD 10.1.20260918 (2026-10-15), with force INLINE
-- here and in RankedS, the specialisation benchmark ran summed force of
-- a dense [400, 500] array 1.35 times the instructions, the fill loop
-- inlined into the summing loop costing 2 instructions an element more,
-- the loop reloading the vector's address and length from the C stack at
-- every element.  A workaround for the NCG's linear register allocator
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27742).  Out of line,
-- force's specialised worker returns the vector boxed, so that a summed call at
-- [3, 3] allocates 32 bytes more, and at [3, 3] and at empty arrays the call
-- costs up to 17 instructions more.
-- | Copy the elements of the array into a vector of their own, in the
-- linearization order, sharing no storage with another array.  This is
-- especially useful for a view of a large array, such as @'index' a 0@,
-- which keeps the whole vector of @a@ alive, the elements it does not show
-- included: forcing it copies just its own elements and allows the large
-- vector to be garbage collected, if nothing else refers to it.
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
-- With no padding, the result is the array itself, sharing its vector; 'force'
-- copies it out.
{-# INLINE pad #-}
pad :: (HasCallStack, Unbox a) => [(Int, Int)] -> a -> Array a -> Array a
pad ps v = A . G.pad ps v . unA

-- | Do an arbitrary array transposition.
-- Fails if the transposition argument is not a permutation of the numbers
-- [0..l-1] for an l no greater than the rank of the array, whose l outermost
-- dimensions it permutes.
-- O(1) time.
{-# INLINE transpose #-}
transpose :: (HasCallStack) => [Int] -> Array a -> Array a
transpose is = A . G.transpose is . unA

-- | Append two arrays along the outermost dimension.
-- All dimensions, except the outermost, must be the same.
-- Fails if either array has rank 0.
-- O(n) time.
-- Where one array's outer extent is 0, the result is the other itself, sharing
-- its vector; 'force' copies it out.
{-# INLINE append #-}
append :: (HasCallStack, Unbox a) => Array a -> Array a -> Array a
append x y = A $ G.append (unA x) (unA y)

-- | Concatenate a number of arrays into a single array.
-- Fails if the list is empty, an array has rank 0 or any but the outer
-- dimensions differ.
-- O(n) time.
-- Of one array, the result is that array itself, sharing its vector; 'force'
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
-- Of one array, the result is a view of it, sharing its vector; 'force' copies
-- it out.
{-# INLINE ravel #-}
ravel :: (HasCallStack, Unbox a) => D.Array (Array a) -> Array a
ravel = A . G.ravelWith unA . D.unA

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
-- With k = 1, or along a dimension the array broadcasts, the result is a view
-- of the array, sharing its vector; 'force' copies it out.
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
-- may be empty, and the function's results must all have one shape.
-- O(n) time.
-- Over one outer index, the result is a view of the function's result,
-- sharing its vector; 'force' copies it out.
{-# INLINE rerank #-}
rerank :: forall a b . (HasCallStack, Unbox b)
       => Int -> (Array a -> Array b) -> Array a -> Array b
rerank n f = A . G.rerank n (unA . f . A) . unA

-- | Apply a two-argument function to the subarrays /n/ levels down and make
-- the results into an array with the same /n/ outermost dimensions.
-- The /n/ must be from 0 to the rank of each array, none of those /n/
-- dimensions may be empty, and the function's results must all have one shape.
-- Fails if the arrays differ in those /n/ outermost dimensions.
-- O(n) time.
-- Over one outer index, the result is a view of the function's result,
-- sharing its vector; 'force' copies it out.
{-# INLINE rerank2 #-}
rerank2 :: forall a b c . (HasCallStack, Unbox c) =>
           Int -> (Array a -> Array b -> Array c) -> Array a -> Array b -> Array c
rerank2 n f ta tb = A $ G.rerank2 n (\ a b -> unA $ f (A a) (A b)) (unA ta) (unA tb)

-- | Reverse the given dimensions, with the outermost being dimension 0.
-- Fails if a given dimension is not one of the array's, or is given twice.
-- O(1) time.
{-# INLINE rev #-}
rev :: (HasCallStack) => [Int] -> Array a -> Array a
rev rs = A . G.rev rs . unA

-- | Reduce all elements of an array into a rank 0 array.
-- The element of @reduce f z a@ is @foldl' f z (toList a)@, a strict left fold,
-- which forcing the result evaluates, so that it fails if @f@ fails.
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
-- Of elements that compare equal, as @0.0@ and @-0.0@ do, the one returned
-- depends on the array's layout, and so does which pairs of elements it
-- compares, an element with itself among them.
-- Fails if the array is empty.
{-# INLINE maximumA #-}
maximumA :: (HasCallStack, Unbox a, Ord a) => Array a -> a
maximumA = G.maximumA . unA

-- | Minimum of all elements.
-- Of elements that compare equal, as @0.0@ and @-0.0@ do, the one returned
-- depends on the array's layout, and so does which pairs of elements it
-- compares, an element with itself among them.
-- Fails if the array is empty.
{-# INLINE minimumA #-}
minimumA :: (HasCallStack, Unbox a, Ord a) => Array a -> a
minimumA = G.minimumA . unA

-- | Test if the predicate holds for any element.
-- The elements are tested in no particular order, so where the predicate fails
-- on one of them, whether @anyA@ fails depends on the array's layout.
{-# INLINE anyA #-}
anyA :: Unbox a => (a -> Bool) -> Array a -> Bool
anyA p = G.anyA p . unA

-- | Test if the predicate holds for all elements.
-- The elements are tested in no particular order, so where the predicate fails
-- on one of them, whether @allA@ fails depends on the array's layout.
{-# INLINE allA #-}
allA :: Unbox a => (a -> Bool) -> Array a -> Bool
allA p = G.allA p . unA

-- | Put the dimensions of the argument into the specified dimensions,
-- and just replicate the data along all other dimensions.
-- The list of dimension indices must have the same rank as the argument array
-- and it must be strictly ascending.
-- Fails if an index is not a dimension of the result or the argument's
-- dimensions differ from the result's at those indices.
{-# INLINE broadcast #-}
broadcast :: (HasCallStack) =>
             [Int] -> ShapeL -> Array a -> Array a
broadcast ds sh = A . G.broadcast ds sh . unA

-- | Update the array at the specified indices to the associated value.
-- Fails if an index is out of bounds or not of the array's rank.
-- With no updates, the result is the array itself, sharing its vector; 'force'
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
-- The alignments are not compared: an element of the result is only as
-- aligned as the source's.
{-# INLINE bitcast #-}
bitcast :: forall a b . (HasCallStack, Unbox a, Unbox b) => Array a -> Array b
bitcast (A (G.A sh t)) = A (G.A sh (bitcastT t))

-- The bitcast of the Storable modules on the view, its vector cast by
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

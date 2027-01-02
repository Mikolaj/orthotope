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

{-# OPTIONS_GHC -Wno-incomplete-uni-patterns #-}
{-# LANGUAGE AllowAmbiguousTypes #-}
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE CPP #-}
{-# LANGUAGE DefaultSignatures #-}
{-# LANGUAGE DeriveDataTypeable #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE QuantifiedConstraints #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE RecordWildCards #-}
{-# LANGUAGE RoleAnnotations #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE UndecidableInstances #-}
{-# LANGUAGE UndecidableSuperClasses #-}
-- INLINE throughout, but where a definition carries another pragma or none.
-- The types of these functions suggest INLINABLE, but on GHC HEAD 10.1.20260918
-- (2026-10-15) that cost the specialisation benchmark up to 1960 bytes a call
-- in the conversions, 624 in liftA2, 560 in concatOuter and 384 in pad.  With
-- productT, maximumT and minimumT INLINABLE, and vMaximum and vMinimum of the
-- Unboxed vectors too, productA, maximumA and minimumA ran up to 1.6 times as
-- many instructions, although at boxed Dynamic and Ranked arrays they ran up to
-- 3% fewer.  With no pragma on permute, Ranked transpose ran up to 1.08 times
-- as many.
--
-- Where a definition has another pragma, or none, its type suggests that one,
-- unless a comment there gives a reason, as at emptyVector.  isPermutation
-- and allDistinct are NOINLINE because of a measurement of isPermutation on
-- GHC HEAD 10.1.20260918 (2026-10-13).  Inlined into transpose, the check
-- of a literal permutation was computed once if the library was built with
-- -funfolding-creation-threshold=30, but in every call if it was built at the
-- default thresholds with Dynamic's transpose INLINE.  Out of line, the check
-- of a literal is a constant and is computed once at any threshold.  F1 reads
-- no fusion in allSame, because it matches on its list before 'all' consumes
-- the tail.
--
-- In the notes on pragmas, F1 stands for list fusion: the function consumes or
-- builds a list that fuses, by foldr/build, with the code of its caller.  A3
-- stands for values that are meant never to be built, because the functions
-- that return them and those that take them apart are inlined together.
module Data.Array.Internal(module Data.Array.Internal) where
import Control.DeepSeq
import Control.Exception (assert)
import Control.Monad.ST (ST)
import Data.Coerce (Coercible, coerce)
import Data.Data (Data)
import Data.Kind (Type)
#if !MIN_VERSION_base(4,20,0)
import Data.List (foldl')
#endif
import Data.List (sortOn, unfoldr, zipWith4, zipWith5)
import Data.Proxy
import Data.Vector.Fusion.Util (Box(..))
import qualified Data.Vector.Generic as VG
import qualified Data.Vector.Generic.Mutable as VGM
#if MIN_VERSION_base(4,15,0)
import GHC.Exts (noinline)
#else
import GHC.Base (noinline)
#endif
import GHC.Exts (Constraint, SpecConstrAnnotation(..), build, inline, lazy)
import GHC.Generics (Generic)
import GHC.TypeLits (KnownNat, natVal)
import Test.QuickCheck (Gen, choose, shuffle, sized)
import Text.PrettyPrint
import Text.PrettyPrint.HughesPJClass

{- HLINT ignore "Reduce duplication" -}

-- | How the length of a list differs from the number of elements given to
-- 'vFromListExactN'.
data LengthMismatch = TooShort Int  -- ^ The list is shorter and has this
                                    -- length.
                    | TooLong  -- ^ The list is longer.
  deriving (Eq, Show)

-- | The interface to the underlying storage of the arrays.  'VecElem' is the
-- constraint that the vector type needs on its elements, such as 'Unbox' for
-- unboxed vectors, or a class with an instance for every type if it needs none.
-- 'vConcat' of the empty list must be the empty vector, because concatOuter,
-- rerank and rerank2 of Shaped arrays may concatenate no vectors when an outer
-- extent is 0.  'vIndex' and 'vUnsafeIndex' should take constant time, because
-- operations such as '==' read every element with them.  'vFold' must be a
-- strict left fold from the first element, because reduce has to be one.
class Vector v where
  type VecElem v :: Type -> Constraint
  vIndex    :: (VecElem v a) => v a -> Int -> a
  vLength   :: (VecElem v a) => v a -> Int
  vToList   :: (VecElem v a) => v a -> [a]
  vFromList :: (VecElem v a) => [a] -> v a
  vFromListN:: (VecElem v a) => Int -> [a] -> v a
  vSingleton:: (VecElem v a) => a -> v a
  vReplicate:: (VecElem v a) => Int -> a -> v a
  vMap      :: (VecElem v a, VecElem v b) => (a -> b) -> v a -> v b
  vZipWith  :: (VecElem v a, VecElem v b, VecElem v c) => (a -> b -> c) -> v a -> v b -> v c
  vZipWith3 :: (VecElem v a, VecElem v b, VecElem v c, VecElem v d) => (a -> b -> c -> d) -> v a -> v b -> v c -> v d
  vZipWith4 :: (VecElem v a, VecElem v b, VecElem v c, VecElem v d, VecElem v e) => (a -> b -> c -> d -> e) -> v a -> v b -> v c -> v d -> v e
  vZipWith5 :: (VecElem v a, VecElem v b, VecElem v c, VecElem v d, VecElem v e, VecElem v f) => (a -> b -> c -> d -> e -> f) -> v a -> v b -> v c -> v d -> v e -> v f
  vAppend   :: (VecElem v a) => v a -> v a -> v a
  vConcat   :: (VecElem v a) => [v a] -> v a
  vFold     :: (VecElem v a) => (a -> a -> a) -> a -> v a -> a
  vSlice    :: (VecElem v a) => Int -> Int -> v a -> v a
  vSum      :: (VecElem v a, Num a) => v a -> a
  vProduct  :: (VecElem v a, Num a) => v a -> a
  vMaximum  :: (VecElem v a, Ord a) => v a -> a
  vMinimum  :: (VecElem v a, Ord a) => v a -> a
  vUpdate   :: (VecElem v a) => v a -> [(Int, a)] -> v a
  vGenerate :: (VecElem v a) => Int -> (Int -> a) -> v a
  vAll      :: (VecElem v a) => (a -> Bool) -> v a -> Bool
  vAny      :: (VecElem v a) => (a -> Bool) -> v a -> Bool

  -- The defaults that follow, of methods above, are for an instance over the
  -- vector package.  Any other instance has to define these methods.
  --
  -- Point-free, like the point-free methods of the instances, for the reason
  -- given at the boxed instance in Data.Array.Internal.Dynamic.
  default vIndex :: (VecElem v a, VG.Vector v a) => v a -> Int -> a
  {-# INLINE vIndex #-}
  vIndex = (VG.!)
  default vLength :: (VecElem v a, VG.Vector v a) => v a -> Int
  {-# INLINE vLength #-}
  vLength = VG.length
  -- Not point-free, because of the bang.  With the bang, on GHC HEAD
  -- 10.1.20260918 (2026-10-16), the specialisation benchmark's boxed and
  -- Unboxed foldrA and traverseA and boxed fold, foldr, traverse and sequenceA
  -- at [3, 3] ran 8 fewer instructions a call, which is 0.3 to 1.6%.  A build
  -- over the indices that reads each element as stored ran the same number on
  -- boxed toList, foldr and fold, on GHC HEAD 10.1.20261019 (2026-10-24).
  default vToList :: (VecElem v a, VG.Vector v a) => v a -> [a]
  {-# INLINE vToList #-}
  vToList !v = VG.toList v
  default vFromList :: (VecElem v a, VG.Vector v a) => [a] -> v a
  {-# INLINE vFromList #-}
  vFromList = VG.fromList
  -- By one foldr, for the reason given at 'genericFromListN'.
  default vFromListN :: (VG.Vector v a) => Int -> [a] -> v a
  {-# INLINE vFromListN #-}
  vFromListN = genericFromListN
  -- vector's replicate forces the element at DoNotUnboxLazy, through elemseq
  -- (https://github.com/haskell/vector/issues/575).
  default vReplicate :: (VecElem v a, VG.Vector v a) => Int -> a -> v a
  {-# INLINE vReplicate #-}
  vReplicate = VG.replicate
  -- The map and the zips are loops over the indices.  They read each element
  -- as stored and write each result as the function returns it.  They replace
  -- vector's streams because -O1 does not run SpecConstr, and without it the
  -- state of a stream stays boxed: an index for each vector and the element
  -- held between them.  No fusion is lost, as explained at the map and the zips
  -- of the Storable instance.
  --
  -- At boxed elements the zips were compared with vector's on views of 200000
  -- Doubles, on GHC HEAD with vector patched as issue 570 proposes.  At
  -- -O1, zipWithA to zipWith5A took 0.44 to 0.82 of the time, and rerank2
  -- of zipWithA took 0.62.  With -fspec-constr they took 0.94 to 1.03,
  -- except zipWith5A.  SpecConstr leaves the stream of zipWith5 boxed
  -- (https://github.com/haskell/vector/issues/579), so zipWith5A took 0.50 to
  -- 0.62 and allocated 120 bytes an element instead of 528.  Compared with
  -- vector's map, on GHC HEAD 10.1.20261019 (2026-10-21), the specialisation
  -- benchmark's forced mapA and fmap ran 58 fewer instructions a call at [3, 3]
  -- and 6 fewer an element at [400, 500], which is 3.7 to 5.3%.
  --
  -- At Unboxed elements, vector's zipWith on Doubles allocates 72 bytes an
  -- element instead of 8, and zipWithA takes 13 to 15 times as long with it.
  -- Its zipWith5 allocates 496 instead of 8 even with -fspec-constr, on GHC
  -- HEAD 10.1.20261019 (2026-10-24).
  --
  -- The elements are read in ST before the function is applied to them.  The
  -- read is strict for the primitive representations and leaves an element of
  -- DoNotUnboxLazy as stored.  An unevaluated result of that type then keeps
  -- alive only the elements that the function reads, and not the vectors they
  -- come from.  When the result was written as 'g i', by a loop or by generate,
  -- it kept the vectors alive (the test lazyElems_2).  Compared with that form,
  -- on GHC HEAD 10.1.20261019 (2026-10-21), the specialisation benchmark's
  -- forced zipWithA ran 24 fewer instructions a call at [3, 3] and 2 fewer
  -- an element at [400, 500], which is 1.5 to 17%.  zipWith5A ran 8 fewer a
  -- call, and mapA, zipWith3A and zipWith4A ran the same number.  Reading the
  -- elements first also saves allocation: the figures at the Storable instance
  -- were measured at Unboxed elements too.
  default vMap :: (VG.Vector v a, VG.Vector v b) => (a -> b) -> v a -> v b
  {-# INLINE vMap #-}
  vMap = genericMap ReadAsStored
  default vZipWith :: (VG.Vector v a, VG.Vector v b, VG.Vector v c)
                   => (a -> b -> c) -> v a -> v b -> v c
  {-# INLINE vZipWith #-}
  vZipWith = genericZipWith ReadAsStored
  default vZipWith3 :: ( VG.Vector v a, VG.Vector v b, VG.Vector v c
                       , VG.Vector v d )
                    => (a -> b -> c -> d) -> v a -> v b -> v c -> v d
  {-# INLINE vZipWith3 #-}
  vZipWith3 = genericZipWith3 ReadAsStored
  default vZipWith4 :: ( VG.Vector v a, VG.Vector v b, VG.Vector v c
                       , VG.Vector v d, VG.Vector v e )
                    => (a -> b -> c -> d -> e)
                    -> v a -> v b -> v c -> v d -> v e
  {-# INLINE vZipWith4 #-}
  vZipWith4 = genericZipWith4 ReadAsStored
  default vZipWith5 :: ( VG.Vector v a, VG.Vector v b, VG.Vector v c
                       , VG.Vector v d, VG.Vector v e, VG.Vector v f )
                    => (a -> b -> c -> d -> e -> f)
                    -> v a -> v b -> v c -> v d -> v e -> v f
  {-# INLINE vZipWith5 #-}
  vZipWith5 = genericZipWith5 ReadAsStored
  default vAppend :: (VecElem v a, VG.Vector v a) => v a -> v a -> v a
  {-# INLINE vAppend #-}
  vAppend = (VG.++)
  -- INLINE: not for fusion; F1 reads no fusion here.  VG.concat passes its list
  -- to vector's fromVectors, which uses the list three times, so it fuses with
  -- no producer.
  default vConcat :: (VecElem v a, VG.Vector v a) => [v a] -> v a
  {-# INLINE vConcat #-}
  vConcat = VG.concat
  default vSlice :: (VecElem v a, VG.Vector v a) => Int -> Int -> v a -> v a
  {-# INLINE vSlice #-}
  vSlice = VG.slice
  -- INLINE: see the header of this module, where these two are measured with
  -- productT, maximumT and minimumT.
  --
  -- The maximum and the minimum are loops over the indices, in the order of
  -- vector's foldl1'.  They replace it because -O1 does not run SpecConstr,
  -- which it needs.  At Unboxed elements, at -O1 on GHC HEAD with vector
  -- patched as issue 570 proposes, minimumA took 0.67 to 0.72 of the time
  -- and maximumA took the same time.  At Storable elements, on GHC HEAD
  -- 10.1.20261019 (2026-10-21), the specialisation benchmark's forced maximumA
  -- and minimumA ran 3 fewer instructions a call at [3, 3] and 1 fewer an
  -- element at [400, 500], which is 10 to 12.5%.
  default vMaximum :: (VG.Vector v a, Ord a) => v a -> a
  {-# INLINE vMaximum #-}
  vMaximum v = genericMaximum v
  default vMinimum :: (VG.Vector v a, Ord a) => v a -> a
  {-# INLINE vMinimum #-}
  vMinimum v = genericMinimum v
  default vUpdate :: (VG.Vector v a) => v a -> [(Int, a)] -> v a
  {-# INLINE vUpdate #-}
  vUpdate = genericUpdate
  -- A loop over the indices with one counter ('genericZipLoop').  vector's
  -- generate fills through the loop of unstream, which has two, the position it
  -- writes and the index of the stream.  They are always equal, but GHC does
  -- not merge them (https://gitlab.haskell.org/ghc/ghc/-/work_items/4470).
  -- Compared with vector's, on GHC HEAD 10.1.20261019 (2026-10-24), the
  -- specialisation benchmark's generate of Unboxed elements ran 38 fewer
  -- instructions a call at [3, 3] and 4 fewer an element at [400, 500], which
  -- is 2.6 and 3.4%, and with -fspec-constr 28 and 3 fewer.  At boxed elements
  -- it ran 21 fewer a call and 2 fewer an element, which is 0.6 to 1.2%, on GHC
  -- HEAD 10.1.20261120 (2026-12-26).
  default vGenerate :: (VG.Vector v a) => Int -> (Int -> a) -> v a
  {-# INLINE vGenerate #-}
  vGenerate n g = genericZipLoop (max 0 n) (\ i -> return (g i))

  -- | A vector of the elements of the list, if the list has exactly the
  -- given number of them, and otherwise how its length differs.  The list is
  -- traversed no further than one element past that number.
  vFromListExactN :: (VecElem v a) => Int -> [a] -> Either LengthMismatch (v a)
  default vFromListExactN :: (VG.Vector v a)
                          => Int -> [a] -> Either LengthMismatch (v a)
  {-# INLINE vFromListExactN #-}
  vFromListExactN = genericFromListExactN

  -- | 'vIndex' at an index that is in bounds.  The instance need not check
  -- that, and the default, for an instance over the vector package, does not.
  vUnsafeIndex :: (VecElem v a) => v a -> Int -> a
  default vUnsafeIndex :: (VG.Vector v a) => v a -> Int -> a
  {-# INLINE vUnsafeIndex #-}
  vUnsafeIndex = VG.unsafeIndex

  -- | 'vSlice' of a slice that is in bounds.  The instance need not check that,
  -- and the default, for an instance over the vector package, does not.
  vUnsafeSlice :: (VecElem v a) => Int -> Int -> v a -> v a
  default vUnsafeSlice :: (VG.Vector v a) => Int -> Int -> v a -> v a
  {-# INLINE vUnsafeSlice #-}
  vUnsafeSlice = VG.unsafeSlice

  -- | Materialize a strided view in row-major order, without checks.  The
  -- arguments and the contract are those of 'fillStrided', which checks it and
  -- says what a call that breaks it does here.  'toVectorT' and 'toVectorListT'
  -- call this method, with the canonical axes of the view ('routeT'), for
  -- everything that they do not return as slices of the source.  It makes them
  -- fast, because the vector instances write all the runs into one mutable
  -- buffer.
  --
  -- The default lists the elements of the view as 'toListT' does ('elemsT') and
  -- builds the result from the list.  The vector-backed instances override it
  -- with 'genericUnsafeFillStrided', which is faster, and each passes it the
  -- run length from which runs are copied whole.  With the default, every view
  -- that is not one slice is filled element by element, even if its runs are
  -- long, and that slows down 'toVectorT' and the operations built on it.  An
  -- instance should therefore override this, by 'genericUnsafeFillStrided' if
  -- its vector type is in 'Data.Vector.Generic.Vector'.
  vUnsafeFillStrided :: (VecElem v a) => Axes -> Int -> Int -> v a -> v a
  {-# INLINABLE vUnsafeFillStrided #-}
  vUnsafeFillStrided axes !ao l !v = vFromListN l (elemsT axes ao v (:) [])

  -- | Concatenate vectors.  The contract is that the count given first, which
  -- every caller already has, is the sum of their lengths.  The default is
  -- 'vConcat', which needs no count.  The vector-backed instances override it
  -- with 'genericUnsafeConcatN', which allocates a buffer of that length and
  -- copies each vector into it as the list yields it.  That function checks the
  -- count only by assertions, which an optimised build drops unless asserts are
  -- kept.  A call that breaks the contract then writes outside the result or
  -- leaves part of it unwritten, which can corrupt memory.
  vUnsafeConcatN :: (VecElem v a) => Int -> [v a] -> v a
  {-# INLINE vUnsafeConcatN #-}
  vUnsafeConcatN _ = vConcat

  -- | Apply a continuation to the element at an index that is in bounds.  The
  -- instance chooses how the element is read, and the list that 'elemsT'
  -- builds from a view contains the elements as they are passed here.  The
  -- default, for an instance over the vector package, passes the element that
  -- 'Data.Vector.Generic.unsafeIndexM' returns.  For a boxed vector and for
  -- DoNotUnboxLazy, that is the stored element, not forced, and for every
  -- primitive representation it is an evaluated one.  The Storable instance
  -- forces the element, so a peek that fails does so here.
  vUnsafeWithElem :: (VecElem v a) => v a -> Int -> (a -> r) -> r
  default vUnsafeWithElem :: (VG.Vector v a) => v a -> Int -> (a -> r) -> r
  {-# INLINE vUnsafeWithElem #-}
  vUnsafeWithElem = genericUnsafeWithElem

  -- | Whether reading an element can evaluate it.  That is so at a boxed
  -- vector, whose elements can be stored unevaluated.  Several operations
  -- choose the forms of their loops by it.  The other instances have the
  -- default, False, even the list instance, although the elements of a list can
  -- be unevaluated too.
  vLazyElems :: v a -> Bool
  {-# INLINE vLazyElems #-}
  vLazyElems _ = False

  -- | Reduce to normal form the n elements from index lo on.  They are in
  -- bounds, and the instance need not check that.  The default is 'rnf' of
  -- 'vUnsafeSlice'.  The boxed vector instance has a separate loop over the
  -- array of the vector, which does not check it either.
  vRnfSlice :: (VecElem v a, NFData a, NFData (v a)) => Int -> Int -> v a -> ()
  {-# INLINE vRnfSlice #-}
  vRnfSlice lo n v = rnf (vUnsafeSlice lo n v)

  -- | A vector of n elements, where element i is g i, evaluated to weak head
  -- normal form before it is stored.  The vector is empty if n is below 0.  The
  -- default, for an instance over the vector package, is 'genericGenerate''.
  vGenerate' :: (VecElem v a) => Int -> (Int -> a) -> v a
  default vGenerate' :: (VG.Vector v a) => Int -> (Int -> a) -> v a
  {-# INLINE vGenerate' #-}
  vGenerate' = genericGenerate'

  -- | The elements of the vector in separate storage.  A slice keeps alive the
  -- vector it was taken from, and the result does not.  A vector that is not
  -- a slice may be copied too.  The default, for an instance over the vector
  -- package, copies by 'genericForce'.
  vForce :: (VecElem v a) => v a -> v a
  default vForce :: (VecElem v a, VG.Vector v a) => v a -> v a
  {-# INLINE vForce #-}
  vForce = genericForce

  -- | The empty vector.  The default is a constant, and the boxed, Storable and
  -- Unboxed vector instances all use it.
  vEmpty :: (VecElem v a) => v a
  default vEmpty :: (VecElem v a, VG.Vector v a) => v a
  {-# INLINE vEmpty #-}
  vEmpty = emptyVector

  -- | Zip views of one shape, each given as a T, into a vector in row-major
  -- order.  The defaults, for an instance over the vector package, walk the
  -- views together, by 'genericZipWithStrided' and its siblings.  They read
  -- each element as stored, and the Storable instance forces it.
  vZipWithStrided :: (VecElem v a, VecElem v b, VecElem v c)
                  => (a -> b -> c) -> ShapeL -> T v a -> T v b -> v c
  default vZipWithStrided
    :: (VG.Vector v a, VG.Vector v b, VG.Vector v c)
    => (a -> b -> c) -> ShapeL -> T v a -> T v b -> v c
  {-# INLINE vZipWithStrided #-}
  vZipWithStrided = genericZipWithStrided ReadAsStored
  vZipWith3Strided :: (VecElem v a, VecElem v b, VecElem v c, VecElem v d)
                   => (a -> b -> c -> d) -> ShapeL -> T v a -> T v b -> T v c
                   -> v d
  default vZipWith3Strided
    :: (VG.Vector v a, VG.Vector v b, VG.Vector v c, VG.Vector v d)
    => (a -> b -> c -> d) -> ShapeL -> T v a -> T v b -> T v c -> v d
  {-# INLINE vZipWith3Strided #-}
  vZipWith3Strided = genericZipWith3Strided ReadAsStored
  vZipWith4Strided :: (VecElem v a, VecElem v b, VecElem v c, VecElem v d,
                       VecElem v e)
                   => (a -> b -> c -> d -> e) -> ShapeL -> T v a -> T v b
                   -> T v c -> T v d -> v e
  default vZipWith4Strided
    :: (VG.Vector v a, VG.Vector v b, VG.Vector v c, VG.Vector v d,
        VG.Vector v e)
    => (a -> b -> c -> d -> e) -> ShapeL -> T v a -> T v b -> T v c -> T v d
    -> v e
  {-# INLINE vZipWith4Strided #-}
  vZipWith4Strided = genericZipWith4Strided ReadAsStored
  vZipWith5Strided :: (VecElem v a, VecElem v b, VecElem v c, VecElem v d,
                       VecElem v e, VecElem v f)
                   => (a -> b -> c -> d -> e -> f) -> ShapeL -> T v a -> T v b
                   -> T v c -> T v d -> T v e -> v f
  default vZipWith5Strided
    :: (VG.Vector v a, VG.Vector v b, VG.Vector v c, VG.Vector v d,
        VG.Vector v e, VG.Vector v f)
    => (a -> b -> c -> d -> e -> f) -> ShapeL -> T v a -> T v b -> T v c
    -> T v d -> T v e -> v f
  {-# INLINE vZipWith5Strided #-}
  vZipWith5Strided = genericZipWith5Strided ReadAsStored

  -- | Concatenate blocks of padding and views.  A Left of k is k copies of
  -- the given element, and a Right is a view, given as its shape and T, in
  -- row-major order.  Their sizes sum to the count given first, and the
  -- contract is that of 'vUnsafeConcatN'.  The default makes each block
  -- by 'vReplicate' and each view by 'toVectorT' and concatenates them.
  -- The vector instances write the blocks and the views into the result by
  -- 'genericConcatPadN'.  A view that is not one slice is filled in place,
  -- except at Unboxed elements when it has no runs long enough to copy whole.
  -- Such a view is filled into a separate vector and copied in.
  vConcatPadN :: (VecElem v a)
              => Int -> a -> [Either Int (ShapeL, T v a)] -> v a
  {-# INLINE vConcatPadN #-}
  vConcatPadN n x =
    vUnsafeConcatN n . map (either (`vReplicate` x) (uncurry toVectorT))

  -- | Map a view, given as its shape and T, into a vector in row-major order.
  -- The default maps the vector that 'toVectorT' returns.  The vector instances
  -- walk the view by 'genericMapStrided', without that intermediate vector.
  vMapStrided :: (VecElem v a, VecElem v b)
              => (a -> b) -> ShapeL -> T v a -> v b
  {-# INLINE vMapStrided #-}
  vMapStrided f sh t = vMap f (toVectorT sh t)

  -- | 'vUpdate' of a vector that has no other reference, so that the instance
  -- may update it in place.  The default, for an instance over the vector
  -- package, does so by 'genericUnsafeUpdateOwned'.  'updateT' passes it
  -- 'vForce' of a slice, so an instance that writes in place must copy in
  -- 'vForce'.
  vUnsafeUpdateOwned :: (VecElem v a) => v a -> [(Int, a)] -> v a
  default vUnsafeUpdateOwned :: (VG.Vector v a) => v a -> [(Int, a)] -> v a
  {-# INLINE vUnsafeUpdateOwned #-}
  vUnsafeUpdateOwned = genericUnsafeUpdateOwned

  -- | Concatenate views in row-major order, each given as its size, shape
  -- and T.  The sizes sum to the count given first, and the contract is that
  -- of 'vUnsafeConcatN'.  The default concatenates what 'toVectorT' returns
  -- for each view.  The vector instances write each view into the result by
  -- 'genericUnsafeConcatViewsN', in the same way as 'vConcatPadN' writes its
  -- views.
  vUnsafeConcatViewsN :: (VecElem v a) => Int -> [(Int, ShapeL, T v a)] -> v a
  {-# INLINE vUnsafeConcatViewsN #-}
  vUnsafeConcatViewsN n =
    vUnsafeConcatN n . map (\ (_, sh, t) -> toVectorT sh t)

class None a
instance None a

-- No pragma throughout: this instance is a reference semantics and is not
-- timed.  Pretty-printing also uses it, for the array of rendered elements.
instance Vector [] where
  type VecElem [] = None
  vIndex = (!!)
  vLength = length
  vToList = id
  vFromList = id
  vFromListN = take
  -- This splits at n because taking n + 1 elements would wrap at maxBound.
  vFromListExactN n xs = case splitAt n xs of
    (ys, rest) | l < n -> Left (TooShort l)
               | null rest -> Right ys
               | otherwise -> Left TooLong
      where !l = length ys
  vUnsafeIndex = (!!)
  vUnsafeWithElem xs i k = k (xs !! i)
  vSingleton = pure
  vReplicate = replicate
  vMap = map
  vZipWith = zipWith
  vZipWith3 = zipWith3
  vZipWith4 = zipWith4
  vZipWith5 = zipWith5
  vZipWithStrided f sh t t' = vZipWith f (toVectorT sh t) (toVectorT sh t')
  vZipWith3Strided f sh t t' t'' =
    vZipWith3 f (toVectorT sh t) (toVectorT sh t') (toVectorT sh t'')
  vZipWith4Strided f sh t t' t'' t''' =
    vZipWith4 f (toVectorT sh t) (toVectorT sh t') (toVectorT sh t'')
                (toVectorT sh t''')
  vZipWith5Strided f sh t t' t'' t''' t'''' =
    vZipWith5 f (toVectorT sh t) (toVectorT sh t') (toVectorT sh t'')
                (toVectorT sh t''') (toVectorT sh t'''')
  vAppend = (++)
  vConcat = concat
  vFold = foldl'
  -- Once the spine of a slice is evaluated, its cells are new ones, which do
  -- not keep the original list alive.
  vForce = id
  vEmpty = []
  -- Fails on a slice out of range, as the vector instances do.  If the list
  -- ends inside the slice, this fails only when the end of the result is
  -- forced.
  vSlice o n xs
    | o < 0 || n < 0 = bad
    | otherwise = let ys = dropN o xs in ys `seq` takeN n ys
    where bad = error $ "vSlice: violated contract: invalid slice " ++ show (o, n, length xs)
          dropN 0 ys = ys
          dropN k (_ : ys) = dropN (k - 1) ys
          dropN _ [] = bad
          takeN 0 _ = []
          takeN k (y : ys) = y : takeN (k - 1) ys
          takeN _ [] = bad
  vUnsafeSlice = vSlice
  vSum = sum
  vProduct = product
  vMaximum = maximum
  vMinimum = minimum
  vUpdate xs us = loop xs (sortOn fst us) 0
    where
      loop [] [] _ = []
      loop [] (_:_) _ = error "vUpdate: violated contract: index out of bounds"
      loop as [] _ = as
      loop (a:as) ias@((i,a'):ias') n =
        case compare i n of
          LT -> error "vUpdate: violated contract: bad index"
          EQ -> loop (a':as) ias' n  -- the last update at n stays, as in (//)
          GT -> a  : loop as ias  (n+1)
  vUnsafeUpdateOwned = vUpdate
  vGenerate n f = map f [0 .. n-1]
  vGenerate' n g = [ x | i <- [0 .. n - 1], let !x = g i ]
  vAll = all
  vAny = any

{-# INLINABLE prettyShowL #-}
prettyShowL :: (Pretty a) => PrettyLevel -> a -> String
prettyShowL l = render . pPrintPrec l 0

-- | The type /T/ is the internal type of arrays.  In general,
-- operations on /T/ do no sanity checking as that should be done
-- at the point of call.
--
-- A @T@ is a view of its vector.  The offset and the strides say where its
-- elements are, so a slice, a transposition or a broadcast of an array is
-- another @T@ over the same vector, without a copy.  Its 'Show', 'Data' and
-- 'Generic' instances show the strides, the offset and the whole vector,
-- including the elements outside the view, so two equal arrays can differ
-- there.
--
-- The comments below use these terms.  A /view/ is a @T@ taken with its shape.
-- A /walk/ is one traversal of a view, of some of its axes or of a list.  An
-- /innermost run/ is what one walk of the innermost axis of a view yields; its
-- elements are consecutive in the result, whatever the stride.  A /run/ is a
-- stretch of elements of a view that are consecutive in the vector, in the
-- order of the view.  An innermost run is a run if the innermost stride is 1.
--
-- To avoid manipulating the data the indexing into the vector containing
-- the data is somewhat complex.  To find where item /i/ of the outermost
-- dimension starts you calculate vector index @offset + i*strides[0]@.
-- To find where item /i,j/ of the two outermost dimensions is you
-- calculate vector index @offset + i*strides[0] + j*strides[1]@, etc.
--
-- __Contract.__  A @T@ does not contain its shape.  The functions here take the
-- shape as a separate argument, and the array types have it in a field or in
-- the type.  Only a @T@ that, with that shape, meets all of the following is
-- permitted:
--
-- * the shape has no negative extent and no more elements than an 'Int' counts;
--
-- * the @T@ has one stride per dimension of the shape;
--
-- * every element lies in the vector: if the shape has any elements, each
--   vector index computed as above is at least 0 and below the length of the
--   vector.
--
-- Any function may rely on this without checking it.  At the vector instances,
-- the operations may read and slice without checks.  Given a @T@ that breaks
-- the contract, they can return a wrong result.  They can also read memory
-- outside the vector or crash, unless vector's unsafe checks are on, as
-- cabal.project.checks sets them.  Code that builds a @T@ by hand, by its
-- constructor or by a generic traversal, has to meet the contract, and
-- 'checkedT' checks it:
-- @checkedT sh (T strides offset vector)@.  An error that names 'checkedT' says
-- that a @T@ breaks the contract, whichever function finds that.
--
-- The functions here have contracts, as the Errors section of the README says.
-- A caller that keeps every contract can still pass an argument for which there
-- is no result.  The operation that takes such an argument checks it before any
-- contract check and before any call that relies on it, and the error names
-- that operation.
type role T representational nominal
data T v a = T
    { strides :: ![Int]   -- length is tensor rank
    , offset  :: !Int     -- offset into vector of values
    , values  :: !(v a)   -- actual values
    }
    deriving (Show, Generic, Data)

-- TODO: rnf forces the whole vector, including the elements outside the view.
-- The instances of the generic arrays do the same, because their contexts lack
-- the Vector v, VecElem v a and NFData a that 'rnfViewT' needs.  The context of
-- the Shaped one also lacks the Shape sh that its shape needs.  The instances
-- of the boxed arrays force only the view, by 'rnfViewT'.
instance NFData (v a) => NFData (T v a)

-- Reduce to normal form the strides and the elements of a view of the given
-- shape, and no element outside it.  'readRangeT' forces all the strides.
-- If the view reads every element of one part of the vector, that part is
-- reduced.  Otherwise the view is walked along 'cellAxesT', which leaves out
-- the dimensions that only repeat elements.  An element outside the view stays
-- as it is and keeps alive what it references, until 'forceT' copies the view
-- out of the vector.
{-# INLINE rnfViewT #-}
rnfViewT :: (Vector v, VecElem v a, NFData a, NFData (v a))
         => ShapeL -> T v a -> ()
rnfViewT sh t@(T _ _ v) = case readRangeT sh t of
  Range lo n -> vRnfSlice lo n v
  -- An empty view has no element to force.
  EmptyRange -> ()
  NoRange -> case cellAxesT sh t of
    -- A long run is reduced as a slice, by the loop of the instance.  A loop
    -- over its elements inside the walk of the runs reloads what the walk
    -- needs, and with it rnf of boxed runs of 500 elements ran 1.5 times the
    -- instructions.  At runs of 2 or 3 elements the call would cost 7 to 13%
    -- (GHC HEAD 10.1.20261120, 2026-12-28).
    (axes@(Axes 1 n (InnerFirst outer)), o)
      | n >= 5 ->
        outerOffsetsT outer o (\ p rest -> vRnfSlice p n v `seq` rest) ()
      | otherwise ->
        runSlicesT axes o v (\ s rest -> foldr elemRnf rest (vToList s)) ()
    (axes, o) -> elemsT axes o v elemRnf ()
  where elemRnf x z = rnf x `seq` z

-- | The shape of an array is a list of its dimensions.
type ShapeL = [Int]

-- Whether a shape has a negative extent, or more elements than an Int counts.
-- After an extent of 0, only a negative extent makes the shape bad.  Once the
-- size passes maxBound, the shape is bad unless a 0 follows and no negative
-- extent does.
--
-- Point-free: naming its argument, with all calls saturated, changed no
-- allocation of the specialisation benchmark and no instruction count by more
-- than 0.5%, on GHC HEAD 10.1.20260918 (2026-10-15).
badShape :: ShapeL -> Bool
badShape = go 1
  where go !_ [] = False
        go !n (s : ss) | s < 0 = True
                       | s == 0 = any (< 0) ss
                       | n > maxBound `quot` s = any (< 0) ss || 0 `notElem` ss
                       | otherwise = go (n * s) ss

-- INLINE: F1, directly fusing: it consumes its list once, by a foldr, which
-- fold/build fuses with a producer's build where it is inlined.
--
-- The sum of non-negative extents, or -1 if it is past 'maxBound' and would
-- wrap.
{-# INLINE sumExtents #-}
sumExtents :: [Int] -> Int
sumExtents ss =
  foldr (\ s k !n -> if n > maxBound - s then -1 else k (n + s)) id ss 0

-- Whether non-negative extents sum past 'maxBound'.
{-# INLINE sumOverflows #-}
sumOverflows :: [Int] -> Bool
sumOverflows ss = sumExtents ss < 0

-- Whether two arrays of the given shapes are equal.  The comparison stops at
-- the first element that differs, and its loops allocate nothing.  Two views
-- of one shape with the same strides have their elements at the same places
-- relative to their offsets.  If they read every element of one part of their
-- vectors ('readRangeT'), the two parts are compared.  Otherwise the views are
-- compared as 'foldPartsT' folds them.
--
-- The parts that two views with the same strides read whole are compared in the
-- order of the vectors, while compare follows the order of the views.  With an
-- undefined element, x == y can therefore fail on it when compare x y returns,
-- and can return False when compare reaches the element first and fails.
--
-- These loops replace '==' of the vectors.  On two Storable vectors of 60000
-- Doubles, on GHC 9.12.4, that '==' took ten times as long at -O2 and allocated
-- 56 bytes an element, or 72 at -O1.  It is 'eqBy' of vector-stream, and
-- 'basicUnsafeIndexM' of Storable passes it each element of the first vector as
-- a thunk, which it then boxes (https://github.com/haskell/vector/issues/570).
-- With -fspec-constr only a quarter of the cost goes, because the thunk
-- remains.  'compare' of the vectors is built the same way and has cost the
-- same since GHC 9.12, so 'compareT' has such loops too.
{-# INLINABLE equalT #-}
equalT :: (Vector v, VecElem v a, Eq a)
       => ShapeL -> ShapeL -> T v a -> T v a -> Bool
equalT s s' x y =
  eqViewsT (\parts range -> shapesRangeT False parts range s s' x y) s x y

-- 'equalT' of two arrays of one shape, which is given once and not compared.
{-# INLINABLE equalShapeT #-}
equalShapeT :: (Vector v, VecElem v a, Eq a)
            => ShapeL -> T v a -> T v a -> Bool
equalShapeT s x y = eqViewsT search s x y
  where search parts range = case stridesRangeT s x y of
          Range lo n -> range lo n
          _ -> parts

-- The code that 'equalT' and 'equalShapeT' share.  search parts range is range
-- of the start and the length of the one part that both views read, or parts if
-- they do not read one.
{-# INLINE eqViewsT #-}
eqViewsT :: (Vector v, VecElem v a, Eq a)
         => (Bool -> (Int -> Int -> Bool) -> Bool)
         -> ShapeL -> T v a -> T v a -> Bool
eqViewsT search s x@(T _ _ vx) y@(T _ _ vy) = search parts range
  where range lo n
          | longRowT n = eqLong vx vy lo q n
          | otherwise = eqShort vx vy lo q n
          where q = lo + offset y - offset x
        parts | l == 0 = True
              | otherwise = foldPartsT (&&) True (==) eqShort eqLong s l x y
        l = product s
        eqLong u w ox oy k =
          eqLongT (vUnsafeSlice ox k u) (vUnsafeSlice oy k w) k 0
        -- k is positive.  The first element is compared before the loop, which
        -- saves a test a part.  Without that, on GHC HEAD 10.1.20261120
        -- (2027-01-01), some of these loops in foldPartsT took 9 instructions
        -- an element of a Storable vector instead of 8, and in 'equalShapeT'
        -- those of a boxed one took 31 to 40 instead of 21 to 25.
        --
        -- The loops here and in 'compareT' index two slices from 0, so that ox
        -- and oy become part of the offsets of the slices.  On GHC HEAD
        -- 10.1.20261120 (2026-12-17), == of views of 200000 boxed Doubles in
        -- runs of 1000 ran 0.56 times the instructions of a loop that indexes u
        -- and w from ox and oy.
        {-# INLINE eqShort #-}
        eqShort u w !ox !oy !k =
          let !u1 = vUnsafeSlice ox k u
              !w1 = vUnsafeSlice oy k w
          in  vUnsafeIndex u1 0 == vUnsafeIndex w1 0 && loop u1 w1 1
          where loop !u' !w' !i = i >= k
                  || (vUnsafeIndex u' i == vUnsafeIndex w' i
                      && loop u' w' (i + 1))

-- Whether the k elements of two vectors are equal from element i on, as
-- 'cmpLongT' compares them.
{-# INLINABLE eqLongT #-}
eqLongT :: (Vector v, VecElem v a, Eq a) => v a -> v a -> Int -> Int -> Bool
eqLongT !u !w !k !i
  | i + 1 < k = vUnsafeIndex u i == vUnsafeIndex w i
                && vUnsafeIndex u (i + 1) == vUnsafeIndex w (i + 1)
                && eqLongT u w k (i + 2)
  | otherwise = i >= k || vUnsafeIndex u i == vUnsafeIndex w i

-- Fold two non-empty arrays of the given shape and count part by part, in the
-- order of their views.  A part is a run, or one element where a walk goes
-- element by element.  Two runs of n elements, in u from p on and in w from q
-- on, give goLong u w p q n if 'longRowT' accepts n and goShort u w p q n if
-- not, and two elements give elemWith of them.  c combines these results, and e
-- ends the fold.  goLong is a call of a function, whose loop shares no
-- registers with the walk of the parts.
--
-- Two views with the same strides have their elements at the same places
-- relative to their offsets.  They are folded along one route ('routeT'),
-- without their broadcast dimensions, which only repeat elements.  If one of
-- two other views is one slice, the parts of the other are folded against it,
-- from its start on.  If neither is, the parts of the first view are folded
-- against a copy of the second, normalized.  No case reads an element outside
-- the views, and only the last one copies elements.  If the slice of x is
-- matched before that of y, each call on views of different strides allocates
-- 24 more bytes (GHC HEAD 10.1.20261120, 2027-01-01).
--
-- The continuations that end a walk against a slice have a bang on the cursor,
-- which keeps it unboxed.  With 'const e' instead, the cursor was boxed, which
-- cost 16 bytes a part.  At -O1, == of views of 200000 Doubles against dense
-- copies then ran 1.7 times the instructions at Storable elements and 1.4 times
-- at Unboxed ones, but 0.96 times at boxed ones.
--
-- INLINE [2] instead of INLINE, so that the first run of the simplifier meets
-- only a call, which saves GHC work.  The code is the same.
{-# INLINE [2] foldPartsT #-}
foldPartsT :: (Vector v, VecElem v a)
           => (r -> r -> r) -> r -> (a -> a -> r)
           -> (v a -> v a -> Int -> Int -> Int -> r)
           -> (v a -> v a -> Int -> Int -> Int -> r)
           -> ShapeL -> Int -> T v a -> T v a -> r
foldPartsT c e elemWith goShort goLong s !l x@(T _ _ vx) y@(T _ _ vy)
  | strides x == strides y =
      if 0 `notElem` strides x
      then parts (routeT s l x)
      else let (_, rs, x') = dropBroadcastT s x
           in  parts (routeT rs (product rs) x')
  | otherwise = case (routeT s l x, routeT s l y) of
      (rx, RSlice oy _) -> against rx vy oy
      (RSlice ox _, ry) ->
        routeLongPartsT ry longRowT
          (\p n rest !q -> goLong vx vy q p n `c` rest (q + n))
          (\p n rest !q -> goShort vx vy q p n `c` rest (q + n))
          (\p rest !q -> elemAt vx vy q p `c` rest (q + 1))
          (\ !_ -> e) ox
      (rx, ry) -> against rx (routeVectorT vy ry) 0
  where
    !d = offset y - offset x
    {-# INLINE parts #-}
    parts route = case route of
      RSlice p n | longRowT n -> goLong vx vy p (p + d) n
                 | otherwise -> goShort vx vy p (p + d) n
      RRuns axes ao n -> walk (RRuns axes) ao n
      RFill axes ao n -> walk (RFill axes) ao n
    -- Both views are read by one index, from slices of their vectors in which
    -- they start at the lesser of the two offsets.  With an index for each, on
    -- GHC HEAD 10.1.20261120 (2027-01-01), == and compare of large views that
    -- are walked element by element ran 8 to 22% more instructions.  Two views
    -- that are one slice do not come here, because slicing the vectors first
    -- cost a call on them up to 30 instructions.
    {-# INLINE walk #-}
    walk route ao n =
      let m = min 0 d
          u = from (- m) vx
          w = from (d - m) vy
      in  routeLongPartsT (route (ao + m) n) longRowT
                          (\p k rest -> goLong u w p p k `c` rest)
                          (\p k rest -> goShort u w p p k `c` rest)
                          (\p rest -> elemAt u w p p `c` rest) e
    from k v = vUnsafeSlice k (vLength v - k) v
    -- One walk of the parts of x, against the slice of y or the normalized y.
    against rx !vz !oz =
      routeLongPartsT rx longRowT
        (\p n rest !q -> goLong vx vz p q n `c` rest (q + n))
        (\p n rest !q -> goShort vx vz p q n `c` rest (q + n))
        (\p rest !q -> elemAt vx vz p q `c` rest (q + 1))
        (\ !_ -> e) oz
    elemAt u w p q = elemWith (vUnsafeIndex u p) (vUnsafeIndex w q)

-- Compare two arrays of the same shape lexicographically in row-major order,
-- as 'foldPartsT' folds them.  Leaving out the broadcast dimensions keeps the
-- order: the first element that differs in the views is also the first that
-- differs in what remains.
-- TODO: on GHC HEAD 10.1.20261120 (2027-01-01), compare of two [3,3] Storable
-- arrays of Doubles of one canonical layout ran 1.3 to 1.5 times the
-- instructions of == on them.  A fast path for views read in vector order
-- should remove that.  'equalT' has one for views that read one part.
--
-- INLINE: on GHC HEAD 10.1.20261120 (2026-12-20), INLINABLE like 'equalT',
-- it ran the comparisons of small and empty Shaped arrays with 4 to 25% more
-- instructions, and most of those of Dynamic and Ranked ones with up to 5%
-- more.
{-# INLINE compareT #-}
compareT :: (Vector v, VecElem v a, Ord a)
            => ShapeL -> T v a -> T v a -> Ordering
compareT s x y
  | l == 0 = EQ
  | otherwise =
      foldPartsT (Prelude.<>) EQ cmpElemT cmpShort cmpLong s l x y
  where !l = product s
        cmpLong u w ox oy k =
          cmpLongT (vUnsafeSlice ox k u) (vUnsafeSlice oy k w) k 0
        -- As eqShort in 'eqViewsT'.
        {-# INLINE cmpShort #-}
        cmpShort u w !ox !oy !k =
          let !u1 = vUnsafeSlice ox k u
              !w1 = vUnsafeSlice oy k w
          in  case cmpElemT (vUnsafeIndex u1 0) (vUnsafeIndex w1 0) of
                EQ -> loop u1 w1 1
                o -> o
          where loop !u' !w' !i
                  | i >= k = EQ
                  | otherwise = case cmpElemT (vUnsafeIndex u' i)
                                              (vUnsafeIndex w' i) of
                      EQ -> loop u' w' (i + 1)
                      o -> o

-- The comparison of two elements, which first tests them by ==, because
-- 'compare' needs two tests to find two Doubles or Ints equal.  If an Ord
-- instance breaks the law @(x == y) == (compare x y == EQ)@, elements that only
-- == finds equal count as equal.  If == of two elements fails, so does this,
-- even where 'compare' of them returns: == of two boxed arrays can fail on an
-- undefined element that 'compare' does not reach ('equalT').
--
-- INLINE [1] instead of INLINE, to save GHC work, as at 'vMapStridedLate'.
{-# INLINE [1] cmpElemT #-}
cmpElemT :: Ord a => a -> a -> Ordering
cmpElemT a b
  | a == b = EQ
  | otherwise = compare a b

-- The comparison of two vectors of k elements from element i on.  It is
-- recursive, instead of a wrapper of a loop, so that GHC does not inline it.
-- It takes two elements a turn.  On GHC HEAD 10.1.20261120 (2027-01-01) two
-- Doubles then cost 14 instructions in Storable vectors, 22 in Unboxed and 35
-- in boxed ones, where one cost 8, 12 and 27.
{-# INLINABLE cmpLongT #-}
cmpLongT :: (Vector v, VecElem v a, Ord a)
         => v a -> v a -> Int -> Int -> Ordering
cmpLongT !u !w !k !i
  | i + 1 < k = case cmpElemT (vUnsafeIndex u i) (vUnsafeIndex w i) of
      EQ -> case cmpElemT (vUnsafeIndex u (i + 1)) (vUnsafeIndex w (i + 1)) of
        EQ -> cmpLongT u w k (i + 2)
        o -> o
      o -> o
  | i < k = cmpElemT (vUnsafeIndex u i) (vUnsafeIndex w i)
  | otherwise = EQ

-- Compare two shapes as base's compare of lists does.  INLINE, because base's
-- is a call.  With base's instead, on GHC HEAD 10.1.20261120 (2026-12-21),
-- compare of Dynamic and Ranked arrays of two different shapes ran 19 more
-- instructions a call at Storable and Unboxed elements and 20 more at boxed
-- ones, and about the same with this loop NOINLINE.
{-# INLINE compareShapesT #-}
compareShapesT :: ShapeL -> ShapeL -> Ordering
compareShapesT = go
  where go (m : ms) (n : ns) = case compare m n of
          EQ -> go ms ns
          o -> o
        go [] [] = EQ
        go [] _ = LT
        go _ [] = GT

-- Given the dimensions, return the stride in the underlying vector
-- for each dimension.  The first element of the list is the total length.
{-# INLINE getStridesT #-}
getStridesT :: ShapeL -> [Int]
getStridesT sh = let (l, st) = sizeStridesT sh in l : st

-- The size of a shape and its strides, the head and the tail of 'getStridesT',
-- as a pair, so that no caller tests for an empty list.  With a lazy pattern
-- on getStridesT's list instead, GHC matched the pattern at every call
-- or, if a client knew the shape, shared it as a constant pair, depending
-- on the client's other code.  With the pair, on GHC HEAD 10.1.20261019
-- (2026-10-26) the specialisation benchmark's fromList, fromVector, reshape and
-- generate.scalar ran up to 4 fewer instructions a call at [3, 3] and of empty
-- arrays, and Dynamic and Ranked append, concatOuter and update ran 17 to 44
-- fewer, but forced Storable and Unboxed append at [3, 3] ran 3 to 14 more.
--
-- INLINE, by a foldr: if a client knows the shape, GHC computes the size and
-- strides as it compiles, at the shape [] by the rule foldr/nil.  A recursive
-- definition is called at run time.  With one, on GHC HEAD 10.1.20261120
-- (2026-12-16), the specialisation benchmark's generate of a rank-0 array ran
-- up to 162 more instructions a call.
{-# INLINE sizeStridesT #-}
sizeStridesT :: ShapeL -> (Int, [Int])
sizeStridesT = foldr step (1, [])
  where step s (m, st) = let !x = s * m in (x, m : st)

-- INLINE: F1, directly fusing: its list is a build, which fold/build fuses
-- with a consumer's foldr where it is inlined.
--
-- Convert an array to a list of its elements in row-major order.
-- The first argument is the array shape.
--
-- Dispatches on 'routeT' as 'toVectorListT' does.  An 'RSlice' lists its
-- slice, and an 'RRuns' lists the slice of each run when 'runSlicesT' reaches
-- it.  An 'RFill' lists its elements one by one ('elemsT'), because a fill
-- followed by 'vToList' would materialize the whole array before the first
-- element.  The list is therefore lazy on every route: a consumer that stops
-- early walks only a prefix.  It is a 'build', which fuses with a consumer
-- where it is inlined.  Listing runs by 'elemsT' too gains little and loses
-- more: on GHC HEAD 10.1.20261120 (2026-12-20), a fused 'sum' of 5000 runs of
-- 2, 3 or 8 Doubles, under one or two outer axes, ran 0.95 to 1.12 times the
-- instructions, and fewer only at Storable runs of 2.
--
-- A slice is taken even of the whole vector.  With 'wholeOrSliceT', a
-- consumer's loop is compiled for each of its two outcomes, and on the same
-- compiler (2026-12-28) toList and foldrA of small arrays ran up to 14 more
-- instructions a call.
--
-- A boxed slice from 0 on has a separate arm.  In Dynamic and Ranked, the sum
-- of the list of another slice runs one more instruction an element, because
-- its loop stores the start of the slice on the stack at each element, and a
-- slice from 0 starts where the vector does, which is on the stack already.
-- When the arm was for the whole vector, the walks of the other views had to
-- keep its length, and lists of small boxed arrays ran 1 to 7 more instructions
-- a call (2027-01-01).
{-# INLINE toListT #-}
toListT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [a]
toListT sh = sizedListT sh (product sh)

-- 'toListT' given the size of the array.  Shaped arrays take it from the type,
-- where it is a literal, here and in 'sumT' and 'productT'.  Computed by
-- 'product', it was a top-level constant that each call read and tested.  On
-- GHC HEAD 10.1.20261120 (2027-01-02), lists, right folds and sums of small
-- Shaped arrays then ran 18 to 28 more instructions a call.
{-# INLINE sizedListT #-}
sizedListT :: (Vector v, VecElem v a) => ShapeL -> Int -> T v a -> [a]
sizedListT sh !l a@(T _ _ v)
  | l == 0 = []
  | otherwise = case routeT sh l a of
      RSlice ao _
        | vLazyElems v, ao == 0 -> vToList (vUnsafeSlice 0 l v)
        | otherwise -> vToList (vUnsafeSlice ao l v)
      RRuns axes ao _ -> build $ \cons nil ->
        runSlicesT axes ao v (\s rest -> foldr cons rest (vToList s)) nil
      RFill axes ao _ -> build $ \cons nil -> elemsT axes ao v cons nil

-- The view with its vector coerced, as where the elements are of a newtype and
-- the result has the elements that it wraps.
{-# INLINE coerceT #-}
coerceT :: Coercible (v a) (v b) => T v a -> T v b
coerceT (T ss o v) = T ss o (coerce v)

-- INLINE: F1, directly fusing: its list is a build, which fold/build fuses
-- with a consumer's foldr where it is inlined.
--
-- The elements of a view of rank 1 and positive extent k.  At stride 1 it is
-- the list of a slice, as in 'toListT', and at any other stride one loop over
-- the axis.  ravel walks its outer array with it.  With 'toListT' instead, the
-- code of 'elemsT' is compiled into ravel, which never runs it on the outer
-- array that unravel returns.  In a client that only calls ravel, on GHC HEAD
-- 10.1.20261120 (2026-12-18), Dynamic and Ranked ravel then allocated 16 more
-- bytes a call for each dimension of the inner arrays, and ravel of [400, 500]
-- Storable Doubles ran 1.3% more instructions.  With the loop at stride 1 too,
-- ravel of large arrays ran up to 8% more.
{-# INLINE toList1T #-}
toList1T :: (Vector v, VecElem v a) => Int -> T v a -> [a]
toList1T k (T ss o v) = case ss of
  1 : _ -> vToList (wholeOrSliceT o k v)
  s : _ -> build $ \cons nil ->
    let go !i !p
          | i > 0 = vUnsafeWithElem v p (`cons` go (i - 1) (p + s))
          | otherwise = nil
    in  go k o
  [] -> error "toList1T: violated contract: rank 0"

-- Unmaterialized: for the reason given at 'Route'.
-- | The start and the length of the contiguous slice of its vector that has
-- exactly the elements a view accesses.  EmptyRange means that the view
-- accesses none.  Each function that returns a Range says in its comment when
-- it returns NoRange.  Only 'rnfViewT' distinguishes EmptyRange from NoRange.
data Range = Range !Int !Int | EmptyRange | NoRange
  deriving (Eq, Show)

-- INLINE: Range, A3: it returns the Range its callers take apart.
--
-- The start and length of the contiguous slice of the vector that has exactly
-- the elements the array accesses, also with broadcasts and overlapping
-- windows.  The result is EmptyRange if the array accesses no element, and
-- NoRange if it skips one.  With the axes sorted innermost first by absolute
-- stride, as 'unorderedRouteT' sorts them, the array accesses one contiguous
-- slice if each stride is at most one more than the reach of the axes inside
-- it.
{-# INLINE readRangeT #-}
readRangeT :: ShapeL -> T v a -> Range
readRangeT [n] (T [s] ao _) = range3T n s 1 1 1 1 ao
readRangeT [n1, n2] (T [s1, s2] ao _) = range3T n1 s1 n2 s2 1 1 ao
readRangeT [n1, n2, n3] (T [s1, s2, s3] ao _) = range3T n1 s1 n2 s2 n3 s3 ao
readRangeT sh (T ats ao _) = case reachAxesAndStartT [] ao ats sh of
  ([], lo) -> Range lo 1
  (Axis _ 0 : _, _) -> EmptyRange
  (a : axs, lo) -> case sortAxesT a [] axs of
    Axes st n (InnerFirst outer) -> go lo 0 st n outer
  where go !lo !hi !st !n axs
          | st > hi + 1 = NoRange
          | otherwise = let !hi' = hi + (n - 1) * st in case axs of
              Axis st' n' : axs' -> go lo hi' st' n' axs'
              [] -> Range lo (hi' + 1)

-- INLINE: A3: its result is that of one of its three continuations.
--
-- Of two views of the given shapes: differ if the shapes differ, range lo n if
-- the second has the first's strides and the first reads the n elements from
-- lo on ('readRangeT'), and none otherwise.  The first extents are compared
-- before the rest of either list is matched.  When all of the shapes and the
-- strides were matched before the shapes were compared, two rank-2 shapes that
-- differ in the first extent took about 140 more instructions on GHC HEAD
-- 10.1.20261120 (2026-12-16).
{-# INLINE shapesRangeT #-}
shapesRangeT :: r -> r -> (Int -> Int -> r) -> ShapeL -> ShapeL -> T v a
             -> T v a -> r
shapesRangeT differ none range sh@(n1 : sh1) (m1 : sh1') x y
  | n1 /= m1 = differ
  | otherwise = case (sh1, sh1') of
      ([], []) | T [s] ao _ <- x, T [t] _ _ <- y ->
        if s == t then fromRange (range3T n1 s 1 1 1 1 ao) else none
      ([n2], [m2])
        | n2 /= m2 -> differ
        | T [s1, s2] ao _ <- x, T [t1, t2] _ _ <- y ->
          if s1 == t1 && s2 == t2
          -- inline, because if this call is inlined only in the last phase,
          -- like the others, == of some small arrays runs 2 or 3 more
          -- instructions.
          then fromRange (inline range3T n1 s1 n2 s2 1 1 ao)
          else none
      _ | sh1 /= sh1' -> differ
        | strides x == strides y -> fromRange (readRangeT sh x)
        | otherwise -> none
  where -- INLINE: with readRangeT's loop as its argument, a call returned the
        -- Range built, which took 24 bytes at rank 5.
        {-# INLINE fromRange #-}
        fromRange (Range lo n) = range lo n
        fromRange _ = none
-- At rank 0 a view reads one element, at its offset.
shapesRangeT _ _ range [] [] x _ = range (offset x) 1
shapesRangeT differ _ _ _ _ _ _ = differ

-- INLINE: Range, A3: it returns the Range its callers take apart.
--
-- readRangeT of the first view if the second, of the same shape, has the same
-- strides, and NoRange if not.
{-# INLINE stridesRangeT #-}
stridesRangeT :: ShapeL -> T v a -> T v a -> Range
stridesRangeT [n] (T [s] ao _) (T [t] _ _) =
  if s == t then range3T n s 1 1 1 1 ao else NoRange
stridesRangeT [n1, n2] (T [s1, s2] ao _) (T [t1, t2] _ _) =
  if s1 == t1 && s2 == t2 then range3T n1 s1 n2 s2 1 1 ao else NoRange
stridesRangeT sh x y | strides x == strides y = readRangeT sh x
                     | otherwise = NoRange

-- INLINE: Range, A3: it returns the Range its callers take apart.
--
-- readRangeT at rank 3, and at ranks 1 and 2 given axes of extent 1 and
-- stride 1.  A view with the canonical strides reads all of one part.  An axis
-- of extent 1 or stride 0 reaches nothing.  The axes read one part if each
-- stride is at most one more than the reach of the axes of smaller strides,
-- where equal strides are ordered by position.
--
-- INLINE [0] instead of INLINE, so that the simplifier meets only a call before
-- the last phase.  With INLINE it simplified the test in each of its runs, and
-- GHC took 12% more instructions to compile this module and a third more to
-- compile Data.Array.Convert (GHC HEAD 10.1.20261120, 2026-12-27).
{-# INLINE [0] range3T #-}
range3T :: Int -> Int -> Int -> Int -> Int -> Int -> Int -> Range
range3T n1 !s1 n2 !s2 n3 !s3 ao
  | n1 == 0 || n2 == 0 || n3 == 0 = EmptyRange
  | s3 == 1 && s2 == n3 && s1 == n2 * n3 = Range ao (n1 * n2 * n3)
  | a1 <= 1 + lt a2 a1 r2 + lt a3 a1 r3 && a2 <= 1 + le a1 a2 r1 + lt a3 a2 r3
    && a3 <= 1 + le a1 a3 r1 + le a2 a3 r2 =
      Range (ao - neg s1 r1 - neg s2 r2 - neg s3 r3) (r1 + r2 + r3 + 1)
  | otherwise = NoRange
  where a1 = if n1 == 1 then 0 else abs s1
        a2 = if n2 == 1 then 0 else abs s2
        a3 = if n3 == 1 then 0 else abs s3
        r1 = (n1 - 1) * a1
        r2 = (n2 - 1) * a2
        r3 = (n3 - 1) * a3
        lt a b r = if a < b then r else 0
        le a b r = if a <= b then r else 0
        neg s r = if s < 0 then r else 0

-- The array without its broadcast dimensions, of stride 0 and positive extent,
-- which repeat one subarray, and without its dimensions of extent 1, whose
-- strides have no effect.  The result says which dimensions those are and has
-- the shape and the view of the rest.
--
-- The rest is kept by a loop instead of comprehensions over zip.  With those,
-- on GHC HEAD 10.1.20261019 (2026-10-24), where the zips fused, the maps, the
-- conversions and compare were among the operations that ran 49 to 218 more
-- instructions a call at the small size, 3.7 to 9.7%, and 45 to 138 fewer of
-- an empty array, 3.6 to 6.2%.  The loop forces the tail of each list before
-- consing onto it.  With lazy lists (2026-10-23), those operations ran up to
-- 1.08 times the instructions at the small size.  The flags are built in the
-- same way.  By zipWith, each flag and each tail was a thunk, and on GHC HEAD
-- 10.1.20261120 (2026-12-10) the maps and conversions of a non-empty view
-- with NoRange ran 80 to 95 more instructions and allocated 64 more bytes a
-- dimension.
{-# INLINE dropBroadcastT #-}
dropBroadcastT :: ShapeL -> T v a -> ([Bool], ShapeL, T v a)
dropBroadcastT sh (T ats ao v) =
  (bs, keep bs sh, T (keep bs ats) ao v)
  where bs = flags sh ats
        flags (s : ss) (t : ts) = let !b = s == 1 || t == 0 && s > 0
                                      !r = flags ss ts
                                  in  b : r
        flags _ _ = []
        keep (b : bs') (x : xs) | b = keep bs' xs
                                | otherwise = let !r = keep bs' xs in x : r
        keep _ _ = []

-- Convert a value to a scalar array.
--
-- Point-free, for the reason given at badShape.
{-# INLINE scalarT #-}
scalarT :: (Vector v, VecElem v a) => a -> T v a
scalarT = T [] 0 . vSingleton

-- Convert a scalar array to the actual value.
{-# INLINE unScalarT #-}
unScalarT :: (Vector v, VecElem v a) => T v a -> a
unScalarT (T _ o v) = vUnsafeIndex v o

-- Make a constant array.
{-# INLINE constantT #-}
constantT :: (Vector v, VecElem v a) => ShapeL -> a -> T v a
constantT sh x = T (zeroStridesT sh) 0 (vSingleton x)

-- A stride of 0 for each dimension, all evaluated.  'map' would leave a thunk
-- after the first.  Like map, foldl' fuses with a literal shape.  With a
-- recursive function, which does not, reshape of a small Dynamic or Ranked view
-- of one repeated element ran 14 more instructions a call on GHC HEAD
-- 10.1.20261120 (2027-01-01).
{-# INLINE zeroStridesT #-}
zeroStridesT :: ShapeL -> [Int]
zeroStridesT = foldl' (\ ss _ -> 0 : ss) []

-- | Materialize a strided view in row-major order, with checks.  The arguments
-- are the axes of the view (a t'Axes', as 'canonicalizeT' returns them), the
-- offset, the count of elements and the source vector.  The contract is that
-- every extent in the axes is positive, that the count is their product, and
-- that every element the axes address from the offset lies in the source
-- vector, which 'checkedT' checks.  A call that breaks it fails here, with
-- an error saying "violated contract".  'vUnsafeFillStrided' has the same
-- contract and does not check it.  Its vector-backed instances assert a
-- positive count, but an optimised build drops the assertion unless asserts
-- are kept.  There such a call can read outside the source or write outside
-- the result, which can corrupt memory.  The operations of the array modules
-- call 'vUnsafeFillStrided' directly, on axes of a view that already keeps the
-- contract.
{-# INLINE fillStrided #-}
fillStrided :: (Vector v, VecElem v a) => Axes -> Int -> Int -> v a -> v a
fillStrided axes@(Axes st n outer) ao l v
  | any ((<= 0) . axisExtent) axs = bad "an extent that is not positive"
  | product (map (toInteger . axisExtent) axs) /= toInteger l =
      bad "a count other than the extents' product"
  | otherwise = checkedT (map axisExtent axs) (T (map axisStride axs) ao v)
                `seq` vUnsafeFillStrided axes ao l v
  where axs = Axis st n : innerFirst outer
        bad what = error $ "fillStrided: violated contract: " ++ what ++ ": "
                           ++ show ([ (axisStride a, axisExtent a) | a <- axs ]
                                   , ao, l, vLength v)

-- | The given @T@, if with the given shape it meets the contract of the
-- type t'T'.  One that breaks it fails here, with an error saying "violated
-- contract" and which part it breaks.  An operation on it could return a wrong
-- result, read outside the vector or crash.  This is for code that builds a @T@
-- by hand: the operations of the array modules rely on the contract and do not
-- call it.
{-# INLINABLE checkedT #-}
checkedT :: (Vector v, VecElem v a) => ShapeL -> T v a -> T v a
checkedT sh t@(T ats ao v)
  | any (< 0) sh = bad "a negative extent"
  | product (map toInteger sh) > toInteger (maxBound :: Int) =
      bad "more elements than an Int counts"
  | length ats /= length sh = bad "not one stride per dimension"
  | 0 `notElem` sh, lowest < 0 || highest >= toInteger (vLength v) =
      bad "an element outside the vector"
  | otherwise = t
  where -- In Integer, so that nothing wraps.
        reach = [ toInteger st * toInteger (n - 1) | (st, n) <- zip ats sh ]
        lowest = toInteger ao + sum (map (min 0) reach)
        highest = toInteger ao + sum (map (max 0) reach)
        bad what = error $ "checkedT: violated contract: " ++ what ++ ": "
                           ++ show (sh, ats, ao, vLength v)

-- A copy of the vector in a new one of its length, which is
-- written once.  vector's 'Data.Vector.Generic.force' fills a new
-- Storable or unboxed vector with zeros before it copies into it
-- (https://github.com/haskell/vector/issues/571), and 'vConcat' would need the
-- vector boxed, in a list.
{-# INLINE genericForce #-}
genericForce :: VG.Vector w a => w a -> w a
genericForce v = VG.create $ do
  out <- VGM.unsafeNew (VG.length v)
  VG.unsafeCopy out v
  return out

-- A vector of n elements, where element i is what the action at i returns.  It
-- is stored as returned: unevaluated, if the vector can store such an element,
-- as a boxed one and vector's DoNotUnboxLazy can.
{-# INLINE genericZipLoop #-}
genericZipLoop :: VG.Vector w a => Int -> (forall s. Int -> ST s a) -> w a
genericZipLoop !n g = VG.create $ do
  mv <- VGM.unsafeNew n
  let go !i | i >= n = return mv
            | otherwise = do
                x <- g i
                VGM.unsafeWrite mv i x
                go (i + 1)
  go 0

-- The map and the zips of the vector instances, by 'genericZipLoop'.  Each
-- element is read by the given mode, and each result is written as the function
-- returns it.  The defaults of 'vMap' and 'vZipWith' and the Storable instance
-- say why.
{-# INLINE genericMap #-}
genericMap :: (VG.Vector w a, VG.Vector w b)
           => ReadMode -> (a -> b) -> w a -> w b
genericMap mode f v =
  genericZipLoop (VG.length v) $ \ i -> f <$> readAtT mode v i

{-# INLINE genericZipWith #-}
genericZipWith :: (VG.Vector w a, VG.Vector w b, VG.Vector w c)
               => ReadMode -> (a -> b -> c) -> w a -> w b -> w c
genericZipWith mode f a b =
  genericZipLoop (VG.length a `min` VG.length b) $ \ i ->
    f <$> readAtT mode a i <*> readAtT mode b i

{-# INLINE genericZipWith3 #-}
genericZipWith3 :: (VG.Vector w a, VG.Vector w b, VG.Vector w c, VG.Vector w d)
                => ReadMode -> (a -> b -> c -> d) -> w a -> w b -> w c -> w d
genericZipWith3 mode f a b c =
  genericZipLoop (VG.length a `min` VG.length b `min` VG.length c) $ \ i ->
    f <$> readAtT mode a i <*> readAtT mode b i <*> readAtT mode c i

{-# INLINE genericZipWith4 #-}
genericZipWith4 :: ( VG.Vector w a, VG.Vector w b, VG.Vector w c, VG.Vector w d
                   , VG.Vector w e )
                => ReadMode -> (a -> b -> c -> d -> e)
                -> w a -> w b -> w c -> w d -> w e
genericZipWith4 mode f a b c d =
  genericZipLoop (VG.length a `min` VG.length b `min` VG.length c
                  `min` VG.length d) $ \ i ->
    f <$> readAtT mode a i <*> readAtT mode b i <*> readAtT mode c i
      <*> readAtT mode d i

{-# INLINE genericZipWith5 #-}
genericZipWith5 :: ( VG.Vector w a, VG.Vector w b, VG.Vector w c, VG.Vector w d
                   , VG.Vector w e, VG.Vector w f )
                => ReadMode -> (a -> b -> c -> d -> e -> f)
                -> w a -> w b -> w c -> w d -> w e -> w f
genericZipWith5 mode f a b c d e =
  genericZipLoop (VG.length a `min` VG.length b `min` VG.length c
                  `min` VG.length d `min` VG.length e) $ \ i ->
    f <$> readAtT mode a i <*> readAtT mode b i <*> readAtT mode c i
      <*> readAtT mode d i <*> readAtT mode e i

-- Passes on the element at an index in bounds as unsafeIndexM returns
-- it.  unsafeIndex would leave a thunk of the read in a list of a view's
-- elements ('elemsT').  The element is not forced, because one of vector's
-- DoNotUnboxLazy can be undefined.
{-# INLINE genericUnsafeWithElem #-}
genericUnsafeWithElem :: VG.Vector w a => w a -> Int -> (a -> r) -> r
genericUnsafeWithElem v i k = case VG.unsafeIndexM v i of Box x -> k x

-- A vector of n elements, where element i is g i, forced before it is written,
-- because vector's write stores a DoNotUnboxLazy element as it is.
{-# INLINE genericGenerate' #-}
genericGenerate' :: VG.Vector w a => Int -> (Int -> a) -> w a
genericGenerate' !n g = genericZipLoop (max 0 n) (\ i -> return $! g i)

-- | How a loop reads the elements of a vector: forced, as at Storable vectors,
-- or as stored.  The zips of the instances give the reasons.
data ReadMode = ReadForced | ReadAsStored

-- An element of a vector, read as the mode says, in the monad of a loop that
-- writes, or in vector's Box, which a case takes apart.
{-# INLINE readAtT #-}
readAtT :: (VG.Vector w x, Monad m) => ReadMode -> w x -> Int -> m x
readAtT ReadForced v i = let !x = VG.unsafeIndex v i in return x
readAtT ReadAsStored v i = VG.unsafeIndexM v i

-- Zip views of one shape, each given as a T, into a vector in row-major order.
-- One walk over the shape reads each view at its strides, so that no view is
-- filled.  It recurses over the outer dimensions and loops over the innermost,
-- with one counter over slices if every view has stride 1 there.  Each element
-- is read by the given mode, and each result is written as the vector stores
-- it.
--
-- The walk takes the extent and the strides of its dimension as Ints, apart
-- from the lists of the dimensions within it, so that writing a row matches
-- on no list.  That is for the zips of many short rows.  The rows are counted
-- down, so that the walk need not keep their number too.
--
-- The second equation leaves out a dimension of extent 1.  Its max changes
-- nothing, but without it the equation would end in a call of the walk.  GHC
-- compiles a function with such a call as a loop, which loads all its arguments
-- at every entry.  On GHC HEAD 10.1.20261120 (2026-12-28) that took 2 more
-- instructions a row at the zips of two views and 17 at those of five, whether
-- or not an extent is 1.
--
-- Only here, the third equation walks the last two dimensions and passes empty
-- lists to the walk of each row.  On GHC 10.1 that saves the zips of two views
-- some instructions a row, while the zips of more views were cheaper without
-- it.  The last equation is for strides that are not one per dimension, which
-- no T has.
{-# INLINE genericZipWithStrided #-}
genericZipWithStrided :: (VG.Vector w a, VG.Vector w b, VG.Vector w c)
                      => ReadMode -> (a -> b -> c) -> ShapeL -> T w a
                      -> T w b -> w c
genericZipWithStrided mode f sh (T ss1 o1 v1) (T ss2 o2 v2) = VG.create $ do
  out <- VGM.unsafeNew (product sh)
  let go [] _ _ !p1 !p2 !pos !n !t1 !t2
        | t1 == 1 && t2 == 1 =
            let !s1 = VG.unsafeSlice p1 n v1
                !s2 = VG.unsafeSlice p2 n v2
                !so = VGM.unsafeSlice pos n out
                unit !k | k >= n = return (pos + n)
                        | otherwise = do
                            x1 <- readAtT mode s1 k
                            x2 <- readAtT mode s2 k
                            VGM.unsafeWrite so k (f x1 x2)
                            unit (k + 1)
            in  unit 0
        | otherwise = inner pos p1 p2
        where !oEnd = pos + n
              inner !o !q1 !q2
                | o >= oEnd = return o
                | otherwise = do
                    x1 <- readAtT mode v1 q1
                    x2 <- readAtT mode v2 q2
                    VGM.unsafeWrite out o (f x1 x2)
                    inner (o + 1) (q1 + t1) (q2 + t2)
      go (1 : ns) (_ : ts1) (_ : ts2) !p1 !p2 !pos !n !t1 !t2 = do
          o <- go ns ts1 ts2 p1 p2 pos n t1 t2
          return $! max pos o
      go [!m] [!u1] [!u2] !p1 !p2 !pos !n !t1 !t2 =
          outer n p1 p2 pos
        where outer !k !q1 !q2 !o
                | k <= 0 = return o
                | otherwise = do
                    o' <- go [] [] [] q1 q2 o m u1 u2
                    outer (k - 1) (q1 + t1) (q2 + t2) o'
      go (!m : ns) (!u1 : ts1) (!u2 : ts2) !p1 !p2 !pos !n !t1 !t2 =
          outer n p1 p2 pos
        where outer !k !q1 !q2 !o
                | k <= 0 = return o
                | otherwise = do
                    o' <- go ns ts1 ts2 q1 q2 o m u1 u2
                    outer (k - 1) (q1 + t1) (q2 + t2) o'
      go _ _ _ _ _ _ _ _ _ =
        error $ "genericZipWithStrided: violated contract: "
                ++ "not one stride per dimension"
  case (sh, ss1, ss2) of
    (!n : ns, !t1 : ts1, !t2 : ts2) ->
      () <$ go ns ts1 ts2 o1 o2 0 n t1 t2
    _ -> () <$ go [] [] [] o1 o2 0 1 0 0
  return out

{-# INLINE genericZipWith3Strided #-}
genericZipWith3Strided :: ( VG.Vector w a, VG.Vector w b, VG.Vector w c
                          , VG.Vector w d )
                       => ReadMode -> (a -> b -> c -> d) -> ShapeL -> T w a
                       -> T w b -> T w c -> w d
genericZipWith3Strided mode f sh (T ss1 o1 v1) (T ss2 o2 v2)
                       (T ss3 o3 v3) = VG.create $ do
  out <- VGM.unsafeNew (product sh)
  let go [] _ _ _ !p1 !p2 !p3 !pos !n !t1 !t2 !t3
        | t1 == 1 && t2 == 1 && t3 == 1 =
            let !s1 = VG.unsafeSlice p1 n v1
                !s2 = VG.unsafeSlice p2 n v2
                !s3 = VG.unsafeSlice p3 n v3
                !so = VGM.unsafeSlice pos n out
                unit !k | k >= n = return (pos + n)
                        | otherwise = do
                            x1 <- readAtT mode s1 k
                            x2 <- readAtT mode s2 k
                            x3 <- readAtT mode s3 k
                            VGM.unsafeWrite so k (f x1 x2 x3)
                            unit (k + 1)
            in  unit 0
        | otherwise = inner pos p1 p2 p3
        where !oEnd = pos + n
              inner !o !q1 !q2 !q3
                | o >= oEnd = return o
                | otherwise = do
                    x1 <- readAtT mode v1 q1
                    x2 <- readAtT mode v2 q2
                    x3 <- readAtT mode v3 q3
                    VGM.unsafeWrite out o (f x1 x2 x3)
                    inner (o + 1) (q1 + t1) (q2 + t2) (q3 + t3)
      go (1 : ns) (_ : ts1) (_ : ts2) (_ : ts3)
         !p1 !p2 !p3 !pos !n !t1 !t2 !t3 = do
          o <- go ns ts1 ts2 ts3 p1 p2 p3 pos n t1 t2 t3
          return $! max pos o
      go (!m : ns) (!u1 : ts1) (!u2 : ts2) (!u3 : ts3)
         !p1 !p2 !p3 !pos !n !t1 !t2 !t3 =
          outer n p1 p2 p3 pos
        where outer !k !q1 !q2 !q3 !o
                | k <= 0 = return o
                | otherwise = do
                    o' <- go ns ts1 ts2 ts3 q1 q2 q3 o m u1 u2 u3
                    outer (k - 1) (q1 + t1) (q2 + t2) (q3 + t3) o'
      go _ _ _ _ _ _ _ _ _ _ _ _ =
        error $ "genericZipWith3Strided: violated contract: "
                ++ "not one stride per dimension"
  case (sh, ss1, ss2, ss3) of
    (!n : ns, !t1 : ts1, !t2 : ts2, !t3 : ts3) ->
      () <$ go ns ts1 ts2 ts3 o1 o2 o3 0 n t1 t2 t3
    _ -> () <$ go [] [] [] [] o1 o2 o3 0 1 0 0 0
  return out

{-# INLINE genericZipWith4Strided #-}
genericZipWith4Strided :: ( VG.Vector w a, VG.Vector w b, VG.Vector w c
                          , VG.Vector w d, VG.Vector w e )
                       => ReadMode -> (a -> b -> c -> d -> e) -> ShapeL
                       -> T w a -> T w b -> T w c -> T w d -> w e
genericZipWith4Strided mode f sh (T ss1 o1 v1) (T ss2 o2 v2) (T ss3 o3 v3)
                       (T ss4 o4 v4) = VG.create $ do
  out <- VGM.unsafeNew (product sh)
  let go [] _ _ _ _ !p1 !p2 !p3 !p4 !pos !n !t1 !t2 !t3 !t4
        | t1 == 1 && t2 == 1 && t3 == 1 && t4 == 1 =
            let !s1 = VG.unsafeSlice p1 n v1
                !s2 = VG.unsafeSlice p2 n v2
                !s3 = VG.unsafeSlice p3 n v3
                !s4 = VG.unsafeSlice p4 n v4
                !so = VGM.unsafeSlice pos n out
                unit !k | k >= n = return (pos + n)
                        | otherwise = do
                            x1 <- readAtT mode s1 k
                            x2 <- readAtT mode s2 k
                            x3 <- readAtT mode s3 k
                            x4 <- readAtT mode s4 k
                            VGM.unsafeWrite so k (f x1 x2 x3 x4)
                            unit (k + 1)
            in  unit 0
        | otherwise = inner pos p1 p2 p3 p4
        where !oEnd = pos + n
              inner !o !q1 !q2 !q3 !q4
                | o >= oEnd = return o
                | otherwise = do
                    x1 <- readAtT mode v1 q1
                    x2 <- readAtT mode v2 q2
                    x3 <- readAtT mode v3 q3
                    x4 <- readAtT mode v4 q4
                    VGM.unsafeWrite out o (f x1 x2 x3 x4)
                    inner (o + 1)
                        (q1 + t1) (q2 + t2) (q3 + t3) (q4 + t4)
      go (1 : ns) (_ : ts1) (_ : ts2) (_ : ts3) (_ : ts4)
         !p1 !p2 !p3 !p4 !pos !n !t1 !t2 !t3 !t4 = do
          o <- go ns ts1 ts2 ts3 ts4 p1 p2 p3 p4 pos n t1 t2 t3 t4
          return $! max pos o
      go (!m : ns) (!u1 : ts1) (!u2 : ts2) (!u3 : ts3) (!u4 : ts4)
         !p1 !p2 !p3 !p4 !pos !n !t1 !t2 !t3 !t4 =
          outer n p1 p2 p3 p4 pos
        where outer !k !q1 !q2 !q3 !q4 !o
                | k <= 0 = return o
                | otherwise = do
                    o' <- go ns ts1 ts2 ts3 ts4 q1 q2 q3 q4 o m u1 u2 u3 u4
                    outer (k - 1) (q1 + t1) (q2 + t2) (q3 + t3) (q4 + t4) o'
      go _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ =
        error $ "genericZipWith4Strided: violated contract: "
                ++ "not one stride per dimension"
  case (sh, ss1, ss2, ss3, ss4) of
    (!n : ns, !t1 : ts1, !t2 : ts2, !t3 : ts3, !t4 : ts4) ->
      () <$ go ns ts1 ts2 ts3 ts4 o1 o2 o3 o4 0 n t1 t2 t3 t4
    _ -> () <$ go [] [] [] [] [] o1 o2 o3 o4 0 1 0 0 0 0
  return out

{-# INLINE genericZipWith5Strided #-}
genericZipWith5Strided :: ( VG.Vector w a, VG.Vector w b, VG.Vector w c
                          , VG.Vector w d, VG.Vector w e, VG.Vector w f )
                       => ReadMode -> (a -> b -> c -> d -> e -> f) -> ShapeL
                       -> T w a -> T w b -> T w c -> T w d -> T w e -> w f
genericZipWith5Strided mode f sh (T ss1 o1 v1) (T ss2 o2 v2) (T ss3 o3 v3)
                       (T ss4 o4 v4) (T ss5 o5 v5) = VG.create $ do
  out <- VGM.unsafeNew (product sh)
  let go [] _ _ _ _ _ !p1 !p2 !p3 !p4 !p5 !pos !n !t1 !t2 !t3 !t4 !t5
        | t1 == 1 && t2 == 1 && t3 == 1 && t4 == 1 && t5 == 1 =
            let !s1 = VG.unsafeSlice p1 n v1
                !s2 = VG.unsafeSlice p2 n v2
                !s3 = VG.unsafeSlice p3 n v3
                !s4 = VG.unsafeSlice p4 n v4
                !s5 = VG.unsafeSlice p5 n v5
                !so = VGM.unsafeSlice pos n out
                unit !k | k >= n = return (pos + n)
                        | otherwise = do
                            x1 <- readAtT mode s1 k
                            x2 <- readAtT mode s2 k
                            x3 <- readAtT mode s3 k
                            x4 <- readAtT mode s4 k
                            x5 <- readAtT mode s5 k
                            VGM.unsafeWrite so k (f x1 x2 x3 x4 x5)
                            unit (k + 1)
            in  unit 0
        | otherwise = inner pos p1 p2 p3 p4 p5
        where !oEnd = pos + n
              inner !o !q1 !q2 !q3 !q4 !q5
                | o >= oEnd = return o
                | otherwise = do
                    x1 <- readAtT mode v1 q1
                    x2 <- readAtT mode v2 q2
                    x3 <- readAtT mode v3 q3
                    x4 <- readAtT mode v4 q4
                    x5 <- readAtT mode v5 q5
                    VGM.unsafeWrite out o (f x1 x2 x3 x4 x5)
                    inner (o + 1)
                        (q1 + t1) (q2 + t2) (q3 + t3) (q4 + t4) (q5 + t5)
      go (1 : ns) (_ : ts1) (_ : ts2) (_ : ts3) (_ : ts4) (_ : ts5)
         !p1 !p2 !p3 !p4 !p5 !pos !n !t1 !t2 !t3 !t4 !t5 = do
          o <- go ns ts1 ts2 ts3 ts4 ts5 p1 p2 p3 p4 p5 pos n t1 t2 t3 t4 t5
          return $! max pos o
      go (!m : ns) (!u1 : ts1) (!u2 : ts2) (!u3 : ts3) (!u4 : ts4) (!u5 : ts5)
         !p1 !p2 !p3 !p4 !p5 !pos !n !t1 !t2 !t3 !t4 !t5 =
          outer n p1 p2 p3 p4 p5 pos
        where outer !k !q1 !q2 !q3 !q4 !q5 !o
                | k <= 0 = return o
                | otherwise = do
                    o' <- go ns ts1 ts2 ts3 ts4 ts5 q1 q2 q3 q4 q5 o
                             m u1 u2 u3 u4 u5
                    outer (k - 1)
                        (q1 + t1) (q2 + t2) (q3 + t3) (q4 + t4) (q5 + t5) o'
      go _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ _ =
        error $ "genericZipWith5Strided: violated contract: "
                ++ "not one stride per dimension"
  case (sh, ss1, ss2, ss3, ss4, ss5) of
    (!n : ns, !t1 : ts1, !t2 : ts2, !t3 : ts3, !t4 : ts4, !t5 : ts5) ->
      () <$ go ns ts1 ts2 ts3 ts4 ts5 o1 o2 o3 o4 o5 0 n t1 t2 t3 t4 t5
    _ -> () <$ go [] [] [] [] [] [] o1 o2 o3 o4 o5 0 1 0 0 0 0 0
  return out

-- Map a view, given as its shape and T, into a vector in row-major order, by
-- one walk like that of 'genericZipWithStrided'.  Both vectors are of the
-- vector package, possibly of two types: 'vMapStrided' and the conversions
-- between the vector types use this.  The read mode is 'ReadForced' only for a
-- view of a Storable vector, and only there does one counter over slices walk a
-- run of stride 1, because the addresses of those slices include their offsets.
-- On GHC HEAD 10.1.20261019 (2026-10-23), on views of [400, 500], that loop
-- took 11% more instructions on runs at Unboxed elements, whose slices keep
-- their offsets apart.  At boxed elements the loop was one more application of
-- f, which kept f out of line everywhere, so that every view took 1 to 7% more,
-- even those that 'vMap' maps; with -fspec-constr too (2026-10-24).  The zips
-- have that loop at every kind of element, because Unboxed zips took up to 1.47
-- times the instructions without it.
--
-- The function rows walks the last two dimensions, whose extents and strides it
-- takes as Ints, so no list is taken apart to write a row.  A single row has an
-- outer extent of 1.  The function blocks walks the dimensions outside them,
-- and a view of one or two dimensions is written without it.  Only rows applies
-- f: when two functions did, GHC no longer inlined f, and boxed maps ran 6 more
-- instructions an element (GHC HEAD 10.1.20261120, 2026-12-30).
--
-- If oneLoop of the extent and the stride of the innermost dimension is
-- True, one loop writes the rows of the last two dimensions, with the
-- element loop inside.  Otherwise each row is a call of rows, which costs
-- 40 to 45 instructions.  If no element is evaluated or allocated, the one
-- loop is faster at rows of any length, except long rows of stride 1 under
-- 'ReadForced', which the walk reads as slices.  If the read of an element
-- or its result is a call or an allocation, the one loop takes 2 to 5 more
-- instructions an element, because GHC then reloads all that the loop keeps,
-- including the rows' variables.  It is then faster only up to some length of
-- the rows, 8 to 22 elements in the maps and conversions of the specialisation
-- benchmark (GHC HEAD 10.1.20261120, 2026-12-30).
--
-- The Storable and Unboxed instances cannot tell a function that GHC does not
-- know, whose every application is such a call, from a known one.  They write
-- rows of 256 or more elements by a call each.  At rows of 500 elements, that
-- saves 5 to 10% of the instructions with an unknown function and costs 1% with
-- a known one.
{-# INLINE genericMapStrided #-}
genericMapStrided :: (VG.Vector v a, VG.Vector w b)
                  => ReadMode -> (Int -> Int -> Bool) -> (a -> b) -> ShapeL
                  -> T v a -> w b
genericMapStrided mode oneLoop f sh (T ss1 o1 v1) = VG.create $ do
  out <- VGM.unsafeNew (product sh)
  let rows !p1 !pos !n !t1 !m !u1
        | ReadForced <- mode, n == 1, u1 == 1 =
            let !s1 = VG.unsafeSlice p1 m v1
                !so = VGM.unsafeSlice pos m out
                unit !k | k >= m = return (pos + m)
                        | otherwise = do
                            x1 <- readAtT mode s1 k
                            VGM.unsafeWrite so k (f x1)
                            unit (k + 1)
            in  unit 0
        | n == 1 =
            let !oEnd = pos + m
                inner !o !q1
                  | o >= oEnd = return o
                  | otherwise = do
                      x1 <- readAtT mode v1 q1
                      VGM.unsafeWrite out o (f x1)
                      inner (o + 1) (q1 + u1)
            in  inner pos p1
        | oneLoop m u1 =
            let !end = pos + n * m
                !back = t1 - m * u1
                stepRows !q !o
                  | o >= end = return o
                  | otherwise = inner (o + m) o q
                inner !oEnd !o !q1
                  | o >= oEnd = stepRows (q1 + back) o
                  | otherwise = do
                      x1 <- readAtT mode v1 q1
                      VGM.unsafeWrite out o (f x1)
                      inner oEnd (o + 1) (q1 + u1)
            in  stepRows p1 pos
        | otherwise = outer n p1 pos
        where outer !k !q1 !o
                | k <= 0 = return o
                | otherwise = do
                    o' <- rows q1 o 1 0 m u1
                    outer (k - 1) (q1 + t1) o'
      blocks [] _ !p1 !pos !n !t1 !m !u1 = rows p1 pos n t1 m u1
      blocks (!m2 : ns) (!u2 : ts1) !p1 !pos !n !t1 !m !u1 = outer n p1 pos
        where outer !k !q1 !o
                | k <= 0 = return o
                | otherwise = do
                    o' <- blocks ns ts1 q1 o m u1 m2 u2
                    outer (k - 1) (q1 + t1) o'
      blocks _ _ _ _ _ _ _ _ = badStrides
      badStrides = error $ "genericMapStrided: violated contract: "
                           ++ "not one stride per dimension"
  _ <- case (sh, ss1) of
    ([], _) -> rows o1 0 1 0 1 0
    ([!m], !u1 : _) -> rows o1 0 1 0 m u1
    ([!n, !m], !t1 : (!u1 : _)) -> rows o1 0 n t1 m u1
    (!n : (!m : ns), !t1 : (!u1 : ts1)) -> blocks ns ts1 o1 0 n t1 m u1
    _ -> badStrides
  return out

-- INLINE: F1, directly fusing: it consumes its list once, by a foldr, which
-- fold/build fuses with a producer's build where it is inlined.
--
-- The concatenation for 'vUnsafeConcatViewsN': 'genericUnsafeConcatN', but with
-- each view written at its place in the result by 'writeViewT'.  The fill given
-- first is the instance's wrapper of 'genericUnsafeFillStridedInto'.
{-# INLINE genericUnsafeConcatViewsN #-}
genericUnsafeConcatViewsN :: (VG.Vector w a)
                          => FillInto w a -> Int -> [(Int, ShapeL, T w a)]
                          -> w a
genericUnsafeConcatViewsN fillInto n vs = VG.create $ do
  out <- VGM.unsafeNew n
  let {-# INLINE step #-}
      step (m, sh, t) k = \ !i -> writeViewT fillInto out n m sh t i >>= k
  foldr step (\ !i -> assert (i == n) $ return ()) vs 0
  return out

-- Fold a function over the elements of a vector from the given index on, by a
-- loop over the indices in the order of vector's foldl'.  Each element is read
-- by the given mode.
{-# INLINE genericFoldlFrom #-}
genericFoldlFrom :: VG.Vector w a
                 => ReadMode -> Int -> (b -> a -> b) -> b -> w a -> b
genericFoldlFrom mode !i0 f z v = go z i0
  where !n = VG.length v
        go !acc !i | i >= n = acc
                   | otherwise = case readAtT mode v i of
                       Box x -> go (f acc x) (i + 1)

-- Fold a function over a non-empty vector from its first element, by a loop
-- over the indices in the order of vector's foldl1'.  Each element is forced.
{-# INLINE genericFoldl1 #-}
genericFoldl1 :: VG.Vector w a => (a -> a -> a) -> w a -> a
genericFoldl1 f v =
  let !x0 = VG.unsafeIndex v 0 in genericFoldlFrom ReadForced 1 f x0 v

-- The fold of 'genericFoldlFrom' over all the elements, each read as stored, by
-- a loop over tails of the vector instead of indices.
{-# INLINE genericFoldlTail #-}
genericFoldlTail :: VG.Vector w a => (b -> a -> b) -> b -> w a -> b
genericFoldlTail f z v0 = go z v0
  where go !acc !v | VG.null v = acc
                   | otherwise = case VG.unsafeIndexM v 0 of
                       Box x -> go (f acc x) (VG.unsafeTail v)

-- The maximum and the minimum by 'genericFoldl1'.  No reduction here passes an
-- empty vector.
{-# INLINE genericMaximum #-}
genericMaximum :: (VG.Vector w a, Ord a) => w a -> a
genericMaximum v | VG.null v =
                     error "vMaximum: violated contract: empty vector"
                 | otherwise = genericFoldl1 max v

{-# INLINE genericMinimum #-}
genericMinimum :: (VG.Vector w a, Ord a) => w a -> a
genericMinimum v | VG.null v =
                     error "vMinimum: violated contract: empty vector"
                 | otherwise = genericFoldl1 min v

-- Whether every element satisfies the predicate, and whether any does, each
-- read by index in the given mode.
{-# INLINE genericAll #-}
genericAll :: VG.Vector w a => ReadMode -> (a -> Bool) -> w a -> Bool
genericAll mode q v = go 0
  where !n = VG.length v
        go !i | i >= n = True
              | otherwise = case readAtT mode v i of
                  Box x -> q x && go (i + 1)

{-# INLINE genericAny #-}
genericAny :: VG.Vector w a => ReadMode -> (a -> Bool) -> w a -> Bool
genericAny mode q v = go 0
  where !n = VG.length v
        go !i | i >= n = False
              | otherwise = case readAtT mode v i of
                  Box x -> q x || go (i + 1)

-- The fastest fill measured for 'vUnsafeFillStrided', written into a buffer
-- from a position, so that 'vConcatPadN' and 'vUnsafeConcatViewsN' can fill a
-- view in place.  It walks the outer dimensions as an odometer, by recursion,
-- and adds a stride to the input offset at each step.  The outer levels are a
-- 'Nest', built innermost first, and its innermost level is a separate loop
-- over the innermost runs.  The loop that fills an innermost run is unrolled by
-- two.  Its bound is on the output cursor, so it is sound for zero and negative
-- strides.  Runs at stride 1 are copied whole if they are at least as long as
-- the instance requires.
--
-- Stride 0 has two special cases, and neither is decided per element.  An
-- innermost run at stride 0 reads its element once and stores it repeatedly,
-- which is decided once a fill.  An outer level of stride 0 fills the block
-- below it once and copies it onto its other positions by doubling, which is
-- decided each time the walk enters the level.  With canonical dimensions
-- ('routeT') the cases apply wherever they can, and with any others the fill is
-- still correct.
--
-- A run at stride 1 of @copyRun@ elements or more is copied whole, by one
-- 'VG.unsafeCopy'.  That is decided in the stride-1 branch below, and not by
-- 'RRuns', so that each instance can pick @copyRun@.  A copy costs about the
-- same at any length up to some hundreds of bytes, while the loop costs the
-- same for each element, whatever its size, so the threshold is a count of
-- elements.  The loop also pays GHC's write barrier for each boxed element:
-- a store to the array's header, a card marked and a test for the nonmoving
-- collector.  The copy pays it once a run, and Storable and Unboxed stores have
-- no barrier.
--
-- Boxed vectors copy runs of 5 elements or more.  On GHC HEAD 10.1.20260918
-- (2026-10-05), on 200000 elements, the copy took the same time as the loop on
-- runs of 4 and was 1.2 times faster on runs of 6 and 3.4 times on runs of 1000
-- or more.
--
-- Storable and Unboxed vectors copy runs of 16 elements or more.  On GHC HEAD
-- 10.1.20261120 (2026-12-17), in views of 200000 elements and of 8 runs, the
-- copy of runs of 16 to 63 elements (16 to 24 at Complex Doubles) took 0.11 to
-- 0.91 of the loop's time.  At 8-byte Storable elements it took 0.85 to 0.99,
-- but the same time on runs of 16 and 20 in views of 200000.  In views of 20000
-- and 200000 Doubles, the copy was faster on runs of 64 to 256 and as fast or
-- up to 37% slower on runs of 384 to 4096, because glibc's memcpy uses `rep
-- movsb` from 2112 bytes on.  On GHC HEAD 10.1.20260918 (2026-10-05), in views
-- of 10000000 to 100000000 Doubles, it was up to 10% slower on runs of 4096 to
-- 1048576 and faster past glibc's non-temporal threshold of 24 MiB.  Measured
-- on Zen 3.
--
-- The count must be positive, as 'genericUnsafeFillStrided' asserts.  An
-- innermost run at stride 0 reads its element, and an outer level at stride 0
-- writes its first block, before the extent is tested, so an extent of 0 would
-- read past the source or write into an empty result.  Every entry point of
-- this module returns the empty vector or list before it routes an empty view
-- here.  An outside caller of 'vUnsafeFillStrided' must do the same, by the
-- contract that 'fillStrided' checks.
--
-- This is written against 'Data.Vector.Generic', because
-- orthotope's 'Vector' class deliberately has no mutable vectors,
-- and each vector-backed instance uses it.  It is ported
-- from the fastest fill of the micro-benchmark preserved at
-- https://github.com/Mikolaj/orthotope/tree/4fa12a2e2e47feb44218f44473c59de6e60966fa/micro-regime3/
-- as of the commit "Read the runs' elements as genericFillStrided does".  The
-- bang patterns are part of what was measured there.  The differences are the
-- copied run and the missing bang on the count of 'genericUnsafeFillStrided',
-- which shrinks the -O1 Core.  One choice made for the NCG, marked at its line,
-- costs -fllvm a little.
--
-- FastReshape.hs of orthotope once had a similar fill for Storable vectors,
-- behind an unsafeCast to Double or Float.  It was never in the cabal file and
-- was removed when this one replaced it.
--
-- INLINABLE, so that a client module specialises the fill at most
-- once per instance of 'Vector' and element type, instead of inlining
-- it at every call.  -fexpose-overloaded-unfoldings can replace the
-- pragma only after two changes.  Clients have to build routinely with
-- -fspecialise-aggressively, because without it they specialise only
-- what is marked INLINABLE.  GHC's exitification has to stop leaving
-- the boxed cursors in the exit of the exposed loop, because a client's
-- specialisation keeps them boxed, a box an element, as seen with GHC HEAD 10.1
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27893).
{-# INLINABLE genericUnsafeFillStridedInto #-}
genericUnsafeFillStridedInto :: forall w a s. (VG.Vector w a)
                             => Int -> Axes -> Int -> w a
                             -> VG.Mutable w s a -> Int -> ST s ()
genericUnsafeFillStridedInto !copyRun (Axes stInner nInner outerAxes) !ao !v
                             !out !start = do
    let -- The stepping run, an innermost run at nonzero stride.  The source
        -- cursor advances by the stride, and the loop is unrolled by two.  The
        -- run bodies are INLINE so that 'walk' inlines them whatever their
        -- size.  Each element is read by 'VG.unsafeIndexM' and then stored,
        -- because 'VG.unsafeIndex' as the store's argument would leave in a
        -- boxed result a thunk that holds the source vector.
        {-# INLINE writeRunStep #-}
        writeRunStep :: Int -> Int -> Int -> ST s ()
        writeRunStep !st !outPos !baseOff =
          let !oEnd = outPos + nInner
              inner :: Int -> Int -> ST s ()
              inner !o !src
                | o + 1 >= oEnd =
                    if o >= oEnd then return ()
                    else VG.unsafeIndexM v src >>= VGM.unsafeWrite out o
                -- FOR THE NCG, AND A REGRESSION UNDER -fllvm.  The cursor
                -- steps twice by st instead of once by a doubled stride.
                -- That is one live value fewer, so the NCG's allocator can
                -- keep the output base in a register instead of reloading it
                -- twice a pair.  It saves 5 to 25% of the fill's instructions
                -- there, most at long innermost runs, and costs 1 to
                -- 8% with -fllvm, which keeps two induction variables.
                -- It works around the NCG's linear register allocator
                -- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27742).
                | otherwise = do
                    VG.unsafeIndexM v src >>= VGM.unsafeWrite out o
                    let !srcNext = src + st
                    VG.unsafeIndexM v srcNext >>= VGM.unsafeWrite out (o + 1)
                    inner (o + 2) (srcNext + st)
          in  inner outPos baseOff
        -- The copied run, a run at stride 1 copied whole.
        {-# INLINE writeRunCopy #-}
        writeRunCopy :: Int -> Int -> ST s ()
        writeRunCopy !outPos !baseOff =
          VG.unsafeCopy (VGM.unsafeSlice outPos nInner out)
                        (VG.unsafeSlice baseOff nInner v)
        -- The broadcast run, the innermost run at stride 0.  Its element is
        -- read once and stored in a loop unrolled by two, like the stepping
        -- run.  Not unrolled, that loop cost 1.20 times as much as the stepping
        -- run does here, at an innermost run of two elements, but unrolled it
        -- is faster.  The read is by 'VG.unsafeIndexM', which keeps a thunk of
        -- it out of a boxed result.
        {-# INLINE writeRunSet #-}
        writeRunSet :: Int -> Int -> ST s ()
        writeRunSet !outPos !baseOff = do
          x <- VG.unsafeIndexM v baseOff
          let !oEnd = outPos + nInner
              inner :: Int -> ST s ()
              inner !o
                | o + 1 >= oEnd =
                    if o >= oEnd then return ()
                    else VGM.unsafeWrite out o x
                | otherwise = do
                    VGM.unsafeWrite out o x
                    VGM.unsafeWrite out (o + 1) x
                    inner (o + 2)
          -- By its documentation, 'VG.elemseq' evaluates x before the stores
          -- as far as storing it would.  An unboxed x is then read into a
          -- register once, and a boxed one stays unforced.  Specialization
          -- should simplify the call to 'seq' or to nothing.  Where it does
          -- not, as in an instance polymorphic in 'Unbox a', it stays a call
          -- through the dictionary, which only the Core of a caller at concrete
          -- arrays shows.
          -- TODO: elemseq of vector-0.13.2.0 for DoNotUnboxLazy is seq, against
          -- its documentation (https://github.com/haskell/vector/issues/575),
          -- so this copy forces such an element, as the Evaluation section
          -- of the README says.  Once vector fixes it, check that the copy
          -- leaves the element unforced, and remove this TODO and the README's
          -- exception for it.
          VG.elemseq v x (inner outPos)
        -- Writes n copies in all of the block of blk elements at src, which
        -- is already written.  An outer level at stride 0 uses it: the level
        -- repeats what is below it, so one block is filled and then copied to
        -- the other n - 1 positions.  If several levels have stride 0, the
        -- topmost copies a block that the others have filled in the same way.
        -- Each pass copies everything written so far onto what follows, so the
        -- length doubles, and the last pass is clipped.  One copy per block
        -- cost 2.3 times as much as filling each block by the stepping run, on
        -- 200000 copies of 24 bytes, but copying by doubling is faster.
        copies :: Int -> Int -> Int -> ST s ()
        copies !n !blk !src = grow blk
          where
            !end = src + n * blk
            grow :: Int -> ST s ()
            grow !have
              | src + have >= end = return ()
              | otherwise = do
                  let !len = min have (end - src - have)
                  VGM.unsafeCopy (VGM.unsafeSlice (src + have) len out)
                                 (VGM.unsafeSlice src len out)
                  grow (have + len)
        -- @n@ blocks of @blk@ elements, each written by @body@ at a base offset
        -- @st@ past the previous one, or at stride 0 copied from the first.
        -- The fused level and every level above it use this.
        {-# INLINE level #-}
        level :: (Int -> Int -> ST s ())
              -> Axis -> Int -> Int -> Int -> ST s ()
        level body (Axis st n) !blk !outPos !baseOff
          | st == 0 = body outPos baseOff >> copies n blk outPos
          | otherwise =
              let go :: Int -> Int -> Int -> ST s ()
                  go !k !op !boff
                    | k <= 0    = return ()
                    | otherwise = body op boff
                                  >> go (k - 1) (op + blk) (boff + st)
              in  go n outPos baseOff
              -- If a client specialises the fill instead of inlining
              -- it, full laziness runs on the specialised copy
              -- before any simplification.  A loop that mentions
              -- nothing bound in 'run' is then floated out of 'run'
              -- and becomes a heap closure, 56 to 80 bytes a call
              -- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27894).  This
              -- one mentions st, from the Axis that 'run' takes out of its
              -- Nest, so it stays in 'run' and becomes a join point.  That is
              -- why Fused has an Axis.  Bounding the loop by an end computed
              -- from outPos works too and is one instruction shorter, but on
              -- Zen 3 it ran slower at innermost runs of two elements.
        -- The nest over the outer axes: at its core the fused level's innermost
        -- runs, and around it, for each level above, a loop of @n@ blocks of
        -- @blk@ elements.  It is data, so that each level is a known call of
        -- 'run', which is faster than closures.  The loop here has a bang on
        -- the block size.  At -O1, which does not run SpecConstr, a 'foldl''
        -- over a pair kept the size boxed, which cost 16 bytes a level and up
        -- to 58 instructions a call.
        buildNest :: Nest -> Int -> InnerFirst -> Nest
        buildNest inner !blk axes = case innerFirst axes of
          [] -> inner
          axis@(Axis _ n) : rest ->
            buildNest (Level axis blk inner) (n * blk) (InnerFirst rest)
        -- The run body is a static argument, so that each use below inlines
        -- this with the body known, and the choice between the bodies is made
        -- once per fill.
        {-# INLINE walk #-}
        walk :: (Int -> Int -> ST s ()) -> ST s ()
        walk writeRun = case innerFirst outerAxes of
          [] -> writeRun start ao
          axis0@(Axis _ n0) : outer ->
            let run :: Nest -> Int -> Int -> ST s ()
                -- The innermost runs' loop has no register to spare, and two
                -- things that nothing enforces keep it from spilling one every
                -- two elements.  It advances by 'nInner', because a field equal
                -- to it would be one more value.  It is in 'run', a function
                -- that the fill calls.  If it were inlined into the fill's
                -- body, the result's buffer and length would stay live across
                -- it (https://gitlab.haskell.org/ghc/ghc/-/work_items/27737).
                -- Variants that broke either ran 6.5 to 22% more instructions
                -- on views that take 'RFill'.
                run (Fused axis) !outPos !baseOff =
                  level writeRun axis nInner outPos baseOff
                run (Level axis blk inner) !outPos !baseOff =
                  level (run inner) axis blk outPos baseOff
            in  run (buildNest (Fused axis0) (n0 * nInner) (InnerFirst outer))
                    start ao
    -- Runs at stride 1 have a separate walk.  A run of @copyRun@ elements or
    -- more is copied whole, and a shorter one is stepped with a stride that
    -- GHC knows to be 1, because of the test @stInner == 1@.  In a client that
    -- specialises the fill instead of inlining it, the known stride saved a
    -- word a call and, at boxed and Unboxed elements, at least an instruction
    -- an element, which is 6 to 10% on large views.  That was measured before
    -- long runs were copied.
    if stInner == 0 then walk writeRunSet
    else if stInner == 1 then
      if nInner >= copyRun then walk writeRunCopy else walk (writeRunStep 1)
    else walk (writeRunStep stInner)

-- The fill into a new vector.  The walk is inlined, so that it writes a
-- buffer known to start at offset 0.  Unboxed and boxed mutable vectors
-- have an offset, and Storable ones do not.  With the walk out of line,
-- force of a large strided view ran 12.55 instructions an element instead of
-- 8.55 at Unboxed and 51.69 instead of 49.69 at boxed elements on GHC HEAD
-- 10.1.20261019 (2026-10-23).  With -fspec-constr (2026-10-24) the differences
-- were the same.  With and without that flag, the walk out of line allocated
-- 8 more bytes a call, but boxed toVector of [400, 500], summed, ran up to 8
-- fewer instructions an element.
{-# INLINABLE genericUnsafeFillStrided #-}
genericUnsafeFillStrided :: (VG.Vector w a)
                         => Int -> Axes -> Int -> Int -> w a -> w a
genericUnsafeFillStrided !copyRun axes !ao l !v =
  assert (l > 0) $ VG.create $ do
    out <- VGM.unsafeNew l
    inline genericUnsafeFillStridedInto copyRun axes ao v out 0
    return out

-- INLINE: F1, directly fusing: it consumes its list once, by a foldr, which
-- fold/build fuses with a producer's build where it is inlined.
--
-- The vector-backed instances' 'vFromListExactN'.  One foldr writes
-- the list into a buffer of n elements and stops at an element past
-- n.  The loop returns the excess of the count over n, or 1 if the list
-- is longer.  If it returned the count, in a Left, the count would stay
-- boxed in the loop, an I# allocated an element, on GHC 9.6.7 to HEAD
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/24203).
{-# INLINE genericFromListExactN #-}
genericFromListExactN :: (VG.Vector w a)
                      => Int -> [a] -> Either LengthMismatch (w a)
genericFromListExactN n xs = case VG.createT (do
    out <- VGM.unsafeNew n
    let {-# INLINE step #-}
        step x k = \ !i -> if i < n then VGM.unsafeWrite out i x >> k (i + 1)
                                    else return (Left 1)
    foldr step (\ !i -> return $ if i == n then Right out else Left (i - n))
                xs 0) of
  Left d | d > 0 -> Left TooLong
         | otherwise -> Left (TooShort (n + d))
  Right v -> Right v

-- INLINE: F1, directly fusing: as genericFromListExactN.
--
-- The vector-backed instances' 'vFromListN'.  One foldr writes at most n
-- elements of the list into a buffer of n.  Like 'take', it reaches no cell
-- past the nth, and it returns only the elements written if the list is
-- shorter.  vector's fromListN takes its list apart by case and fuses with
-- no producer (https://github.com/haskell/vector/issues/578).  Compared with
-- it, on GHC HEAD 10.1.20261019 (2026-10-24), the specialisation benchmark's
-- iterateN at [400, 500] allocated 8 bytes an element instead of 104 at
-- Storable and Unboxed and 48 instead of 104 at boxed elements, and ran 0.07
-- and 0.56 of the instructions, also with -fspec-constr.  traverseA, traverse
-- and sequenceA ran 0.93 to 0.98 of theirs and allocated 64 to 80 fewer bytes a
-- call at [3, 3] and of an empty array.
--
-- The length is tested first, on the evaluated n, so that an n of 0 allocates
-- only an empty buffer.  If the buffer of max 0 n were allocated first, a
-- constant n (a Shaped array's) would leave that max, the allocation's two
-- bound tests and the test of n as top-level constants entered at every call.
-- A test of an unevaluated n is one such constant too.  With this form, on GHC
-- HEAD 10.1.20261120 (2026-12-16), an empty Shaped traverseA at Storable and
-- Unboxed elements ran 12 to 35% fewer instructions, and traverseA, traverse
-- and sequenceA of a small array up to 5% fewer, but traverseA of a small dense
-- Storable Dynamic or Ranked array 6 more (0.45%).
{-# INLINE genericFromListN #-}
genericFromListN :: VG.Vector w a => Int -> [a] -> w a
genericFromListN !n xs = VG.create (
  if n <= 0 then VGM.unsafeNew 0
  else do
    out <- VGM.unsafeNew n
    let {-# INLINE step #-}
        step x k = \ !i -> do
          VGM.unsafeWrite out i x
          if i + 1 < n then k (i + 1) else return out
    foldr step (\ !i -> return (VGM.unsafeSlice 0 i out)) xs 0)

-- INLINE: F1, directly fusing: it consumes its list once, by a foldr, which
-- fold/build fuses with a producer's build where it is inlined.
--
-- The concatenation for 'vUnsafeConcatN'.  One foldr copies each vector into a
-- buffer of the given length as the list yields it, so that a vector dies young
-- and a list that a 'build' produces is never built.  vector's concat walks its
-- list twice, for the length and then to copy, so it fuses with no producer and
-- holds every vector before it copies any.  A single vector is copied too.  An
-- equation that returned it kept every list from fusing.
--
-- Compared with vector's concat, on GHC HEAD 10.1.20261019 (2026-10-24) with
-- vector patched as issues 570, 571 and 575 propose, the specialisation
-- benchmark's rotate at Storable and Unboxed elements allocated up to 56 fewer
-- bytes a call, at -O1 and with -fspec-constr, where it ran from 54 fewer to 49
-- more instructions.  Neither concatenation fuses with a consumer that streams
-- the result: none of vector's fusion rules fired in clients that stream
-- the results of pad, concatOuter or rerank, which used this function then,
-- compiled by GHC HEAD at -O1 or -O2.
{-# INLINE genericUnsafeConcatN #-}
genericUnsafeConcatN :: (VG.Vector w a) => Int -> [w a] -> w a
genericUnsafeConcatN n vs = VG.create $ do
  out <- VGM.unsafeNew n
  let {-# INLINE step #-}
      step x k = \ !i -> do
        let !m = VG.length x
        assert (i + m <= n) $ VG.unsafeCopy (VGM.unsafeSlice i m out) x
        k (i + m)
  foldr step (\ !i -> assert (i == n) $ return ()) vs 0
  return out

-- The fill that each vector instance passes to 'writeViewT'.  It fills a view,
-- given as its axes, offset, count and vector, into a buffer from a position
-- on.
type FillInto w a =
  forall s. Axes -> Int -> Int -> w a -> VG.Mutable w s a -> Int -> ST s ()

-- The fill into a buffer for Unboxed vectors, whose mutable vectors have an
-- offset.  A view of runs of copyRun elements or more is copied run by run
-- into the buffer, and any other is filled into a separate vector and copied
-- in.  When such a view was filled in directly, at an offset, pad of the outer
-- dimension of a large strided view of Unboxed Doubles ran 1.35 times the
-- instructions, and of a broadcast one 1.29 times, on GHC HEAD 10.1.20261019
-- (2026-10-23).
--
-- INLINE [0] instead of INLINE, like 'writeViewT', its only caller.
{-# INLINE [0] genericFillInto #-}
genericFillInto :: (VG.Vector w a) => Int -> FillInto w a
genericFillInto !copyRun axes@(Axes st n _) !ao !l !v out !p
  | st == 1 && n >= copyRun =
      genericUnsafeFillStridedInto copyRun axes ao v out p
  | otherwise = VG.unsafeCopy (VGM.unsafeSlice p l out)
                              (genericUnsafeFillStrided copyRun axes ao l v)

-- Writes a view, given as its size, shape and T, into a buffer of the given
-- count from a position on, and returns the position past it.  One slice is
-- copied, and any other view is filled by the given fill.
--
-- INLINE [0] instead of INLINE, so that the simplifier meets only a call before
-- the last phase.  With INLINE it simplified the route of each view in each of
-- its runs.  GHC HEAD 10.1.20261120 (2026-12-30) then took 1.15 to 1.23 times
-- the instructions to compile the specialisation benchmark's modules of
-- operations cut to the rows of pad or of the concatenations.
--
-- 'genericConcatPadN', 'genericUnsafeConcatViewsN' and 'padCopyT' must not be
-- inlined so late.  When they were inlined from phase 1 on, their lists did not
-- fuse with their folds, and pad of Storable and Unboxed arrays ran up to 3
-- times the instructions.
{-# INLINE [0] writeViewT #-}
writeViewT :: (VG.Vector w a)
           => FillInto w a -> VG.Mutable w s a -> Int -> Int -> ShapeL -> T w a
           -> Int -> ST s Int
writeViewT fillInto out n !m sh t@(T _ _ v) !i
  | m == 0 = return i
  | otherwise = do
    assert (i + m <= n) $ case routeT sh m t of
      RSlice ao _ -> VG.unsafeCopy (VGM.unsafeSlice i m out)
                                   (VG.unsafeSlice ao m v)
      RRuns axes ao _ -> fillInto axes ao m v out i
      RFill axes ao _ -> fillInto axes ao m v out i
    return (i + m)

-- INLINE: F1, directly fusing: it consumes its list once, by a foldr, which
-- fold/build fuses with a producer's build where it is inlined.
--
-- The concatenation for 'vConcatPadN': 'genericUnsafeConcatN', but with the
-- blocks of padding set in the buffer and each view written by 'writeViewT'.
{-# INLINE genericConcatPadN #-}
genericConcatPadN :: (VG.Vector w a)
                  => FillInto w a -> Int -> a -> [Either Int (ShapeL, T w a)]
                  -> w a
genericConcatPadN fillInto n x ps = VG.create $ do
  out <- VGM.unsafeNew n
  let {-# INLINE step #-}
      step (Left m) k = \ !i -> do
        assert (i + m <= n) $ VGM.set (VGM.unsafeSlice i m out) x
        k (i + m)
      step (Right (sh, t)) k = \ !i ->
        writeViewT fillInto out n (product sh) sh t i >>= k
  foldr step (\ !i -> assert (i == n) $ return ()) ps 0
  return out

-- The update for 'vUnsafeUpdateOwned'.  The vector is thawed without a copy
-- and the updates are written in turn, so that the last one at an index stays,
-- as in 'Data.Vector.Generic.//'.  Sound only for a vector that has no other
-- reference.
{-# INLINE genericUnsafeUpdateOwned #-}
genericUnsafeUpdateOwned :: VG.Vector w a => w a -> [(Int, a)] -> w a
genericUnsafeUpdateOwned v us = VG.create $ do
  mv <- VG.unsafeThaw v
  mapM_ (\ (i, x) -> VGM.write mv i x) us
  return mv

-- The default of 'vUpdate': 'genericUnsafeUpdateOwned' on a copy that 'VG.thaw'
-- makes into memory it does not fill first.  'Data.Vector.Generic.//' copies
-- through clone, which fills a new Storable or unboxed vector with zeros before
-- it copies into it (https://github.com/haskell/vector/issues/571).
{-# INLINE genericUpdate #-}
genericUpdate :: VG.Vector w a => w a -> [(Int, a)] -> w a
genericUpdate v us = VG.create $ do
  mv <- VG.thaw v
  mapM_ (\ (i, x) -> VGM.write mv i x) us
  return mv

-- The outer levels of a view as data, as 'genericUnsafeFillStridedInto' walks
-- them: the fused level over the innermost runs, or a level of @n@ blocks of
-- @blk@ elements at stride @st@, where stride 0 copies the first.  Each has
-- its 'Axis' from the list of outer axes, for readability and a word less a
-- level, up to 16 bytes a call, with no other measurable effect.  Unlike in
-- 'Axes', a boxed 'Axis' does no harm here, because the list has built the
-- box before the loop, and 'run' and 'level' only take it apart.  A consumer
-- that had to build one would allocate in the loop.  'Fused' has the innermost
-- level's 'Axis' too, so that the loop over it mentions what 'run' takes apart
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27894).
data Nest = Fused !Axis | Level !Axis !Int !Nest

-- Unmaterialized: each binding that takes or returns one is inlined, so that a
-- consumer takes it apart where it is built.  GHC HEAD 10.1.20260918 returns no
-- sum unboxed, so a call out of line on either side builds it.
-- | The route of a canonicalized non-empty view: what its consumer does with
-- it.  Consumers of a view in this module dispatch on it, some with the axes of
-- the view reordered.  A view of no elements (@product sh == 0@) has no route,
-- and each consumer returns its result before computing one.
--
-- The three constructors are: slice the view, walk its runs as slices, or fill
-- a vector from it.  Each has the offset at which it starts and the count of
-- elements it reads, which is @product sh@, so that a consumer needs only the
-- route and the vector.  'RRuns' is separate for the lists and the comparisons,
-- and 'routeVectorT' fills it as it fills 'RFill'.
--
-- Some patterns of shape and strides have a route, and others are told apart
-- further down, in 'genericUnsafeFillStridedInto'.  It tells runs from strided
-- views by the innermost stride, as 'routeOfT' does, and finds broadcasts,
-- which have no route, in the innermost axis and at each outer level.  The
-- split was made case by case, mostly for speed.  No system with a route for
-- every pattern was ever built and optimized to compare with it, so a better
-- one may exist.
--
-- The constructors are limited by what the vector API can express, and their
-- set changes when that API does (e.g., with a reverse copy, a reversed
-- contiguous view would get a route).  A new pattern of shape and strides
-- (e.g., windows whose runs overlap), typically from a new array operation,
-- needs no new constructor.  Its performance may not be ideal, but its route
-- is correct, because 'routeOfT' computes the route only from the uniform run
-- length, which is unique for every non-empty canonical view.  The note at
-- 'runSlicesT' says what the length is and is not.
data Route
  = RSlice !Int !Int
      -- ^ The canonical strides are the natural ones: one contiguous slice of
      -- the vector, at the start and of the count.  Rank 0 is here too: no
      -- dimensions, no strides, one element.
  | RRuns !Axes !Int !Int
      -- ^ The canonical innermost stride is 1, under other dimensions:
      -- contiguous runs of the innermost extent, one per canonical outer index,
      -- from the start.  A walk does not need the count, and a fill of one
      -- vector does.
  | RFill Axes !Int !Int
      -- ^ Any other canonical view, whose uniform run length is one.  The
      -- conversions to vectors fill one vector of the count from it, and
      -- 'toListT' and the comparisons walk it an element at a time, from the
      -- start.

-- The axes are a strict field in 'RRuns' and a lazy one in 'RFill' by
-- measurement.  Each bang of this module was flipped separately and the -O1
-- Core compared.  The bang on the axes of 'RRuns' improved it, and one on those
-- of 'RFill' did not.

-- | An axis as its stride and extent.
data Axis = Axis { axisStride :: !Int, axisExtent :: !Int }

-- With -fspec-constr, which -O2 turns on, SpecConstr would unbox the axis that
-- 'sortAxesT' and 'insertAxis' also cons, and rebuild a box at each step of
-- the sort.  https://gitlab.haskell.org/ghc/ghc/-/work_items/27628 is that
-- reboxing, and https://gitlab.haskell.org/ghc/ghc/-/work_items/21562 is the
-- boxity analysis that would prevent it.  GHC documents this annotation as
-- deprecated.
{-# ANN type Axis NoSpecConstr #-}

-- | Axes innermost first, the order in which 'routeT', 'unorderedRouteT' and
-- 'cellAxesT' return them and every consumer of a canonical view reads them.
newtype InnerFirst = InnerFirst { innerFirst :: [Axis] }

-- Unmaterialized: a product, which worker/wrapper passes and returns unboxed
-- out of line on GHC HEAD 10.1.20260918.  Only a binding that stores one builds
-- it, as 'RRuns' and 'RFill' do.
-- | The canonical axes of a non-empty view: the innermost stride and extent,
-- then the axes outside it, innermost first.  Of an empty view 'cellAxesT'
-- returns an innermost extent of 0.  With this type, 'canonicalizeT',
-- 'routeOfT' and the walks and fills of a view need not find the innermost axis
-- in a list.
--
-- In effect this is a non-empty t'InnerFirst' with a strict head.  The head
-- is two 'Int' fields, which the type unboxes, while an '!Axis' is unboxed
-- only as long as no consumer keeps its box.  As an '!Axis' it measured the
-- same, because every consumer took it apart.  As the head of the list, with
-- t'InnerFirst' in place of this type, it cost a built t'Axis' and cons a call,
-- 35 to 48 bytes, and more instructions in all but one case.
--
-- The list is strict too, because each consumer evaluated a lazy one again.
-- With the strict list, the specialisation benchmark ran up to 5.5% fewer
-- instructions a call on small arrays, on GHC HEAD 10.1.20261120 (2026-12-17).
data Axes = Axes !Int !Int !InnerFirst

-- INLINE: Route, A3: it returns the Route its callers take apart.
--
-- @routeT sh l a@ is the route of the view of @a@ at shape @sh@.  It requires
-- one stride in @a@ per dimension of @sh@, @l == product sh@ and @l > 0@.  On
-- other arguments it fails or returns a wrong route.
--
-- It canonicalizes the view on the way.  The canonical axes describe, over the
-- same vector and offset, an array with the same elements in row-major order,
-- the order in which 'toVectorT' materializes.  Two rewrites preserve that.
-- The first drops the dimensions of extent 1, which contribute @0 * stride@ to
-- every index, whatever their stride.  The second merges each adjacent pair of
-- dimensions where @st_outer == n_inner * st_inner@, by the distributivity of
-- the index sum, so it holds for negative strides too.  After them no extent is
-- 1 and no adjacent pair satisfies that equation.
--
-- A dense array, whose elements fill a contiguous piece of the vector in
-- row-major order, therefore has the natural strides, whatever rank it was
-- given.  Adjacent broadcast axes, dimensions of stride 0, have become one.
-- The comment at 'runSlicesT' says what the walks of the innermost dimension
-- are, and are not.  All this is one pass of O(rank) list work.
--
-- A view of one element, of rank 0 or with every extent 1, is one slice by
-- its count.  No view therefore reaches the last equation of 'routeT', and
-- 'canonicalizeT' always meets an axis of extent other than 1.
{-# INLINE routeT #-}
routeT :: ShapeL -> Int -> T v a -> Route
routeT _ 1 (T _ ao _) = RSlice ao 1
routeT (n : ns) l (T (st : sts) ao _) =
  routeOfT ao l (canonicalizeT sts ns (Axes st n (InnerFirst [])))
routeT _ _ _ =
  error "routeT: violated contract: l /= product sh, or too few strides"

-- The merge loop of 'routeT', which keeps the order of the view.  Its 'Axes'
-- come last, because with them first, GHC took each axis of extent other than 1
-- apart twice.  The loop goes from the outermost axis in and carries the last
-- axis it kept as a stride and an extent.  If that stride is the product of
-- the stride and the extent of the next axis, it merges the two.  If not, it
-- drops the carried axis if that has extent 1, and otherwise puts it in the
-- list.  The list is innermost first, as 'InnerFirst', so that a consumer gets
-- the innermost axis by a pattern match.  The loop is out of line, so that its
-- code is not copied wherever 'routeT' is inlined.  Its 'Axes' are passed and
-- returned unboxed, by worker/wrapper.  Returning the merged list instead cost
-- a built innermost axis and cons a call, 48 bytes, and a 'Maybe' of the merged
-- axes 63 to 240 bytes.
canonicalizeT :: [Int] -> ShapeL -> Axes -> Axes
canonicalizeT (_ : sts) (1 : ns) !axes = canonicalizeT sts ns axes
canonicalizeT (st : sts) (n : ns) (Axes stHead nHead irest@(InnerFirst rest))
  | stHead == n * st = canonicalizeT sts ns (Axes st (nHead * n) irest)
  | nHead == 1 = canonicalizeT sts ns (Axes st n irest)
  | otherwise =
      canonicalizeT sts ns (Axes st n (InnerFirst (Axis stHead nHead : rest)))
canonicalizeT _ _ axes = axes

-- INLINE: Route, A3: it returns the Route its callers take apart.
--
-- The route of a view given as its canonical axes, at a start offset and
-- with an element count.  'routeT' calls this for the view as it is and
-- 'unorderedRouteT' for the view with its axes reordered, each at the end of
-- its merge loop.  Each returns a view with no canonical axis, which has one
-- element, as one slice without this.
--
-- The route depends only on the canonical axes ('routeT'), and not on the
-- stride of a dimension of extent 1 or on dimensions that a reshape appended.
-- It does not depend on the vector: whether a slice is the whole vector is
-- tested where the vector is returned ('wholeOrSliceT', 'routeSlicesT').
--
-- The uniform run length of a canonical view is the innermost extent if the
-- innermost stride is 1, and one element otherwise.  The route is 'RSlice' if
-- that length is the count, 'RRuns' if it is less, and 'RFill' if it is one
-- element.
--
-- The canonical rank decides whether the canonical strides are the natural
-- ones, so no list of strides is built and compared.  Natural strides at rank
-- 2 or more satisfy the merge equation of 'routeT' at every adjacent pair, and
-- after the merge no pair does.  A canonical view is therefore natural only at
-- rank 0, or at rank 1 with stride 1.
{-# INLINE routeOfT #-}
routeOfT :: Int -> Int -> Axes -> Route
routeOfT start !l (Axes 1 _ (InnerFirst [])) = RSlice start l
routeOfT start l axes@(Axes 1 _ _) = RRuns axes start l
routeOfT start l axes = RFill axes start l

-- The slices of a view of contiguous runs, one per canonical outer index in
-- row-major order, produced on demand.  The arguments are the canonical axes,
-- the innermost at stride 1 with the run length as its extent, the offset of
-- the first run, the vector, and the cons and nil of a 'build'.  A consumer
-- that folds the list therefore fuses with the walk, holds only the part of the
-- list that it has reached, and can stop early.  The walk is 'offsetsT', with
-- the innermost outer axis as its counter.
--
-- Each run here has the uniform run length of the view:
-- the run length of the coarsest partition of the view into equal runs.
-- Each is an innermost run at stride 1, and a walk stops at each carry.  The
-- canonical dimensions and the start offset therefore give the number of runs
-- and the start of each.  Longer blocks of equal runs are not possible, because
-- one of them would contain the first carry.  The runs at that carry are
-- adjacent only if the merge equation holds, which the canonical form excludes.
--
-- These are not the maximal runs.  A maximal run continues through a carry
-- across two or more axes if the runs there are adjacent.  Shape [2,2,2] has
-- such a carry at strides [7,5,1], and at strides [2,0,1], which a stretched
-- unit axis gives.  The maximal runs therefore depend on the values of the
-- strides, and the uniform runs only on the canonical structure.
--
-- To join two adjacent runs, the walk would have to compare the start of each
-- run with the end of the last one, and to hold one slice until it knows
-- that the next run does not extend it.  The flat loop passes each slice to
-- the consumer as soon as it reaches it.  A slice held back is live across
-- iterations, so a join could cost every view of runs, and only such strides
-- would gain.  It was not measured.
--
-- The bang on the vector is there by measurement.  Every use of the vector
-- is under the consumer's cons, so without the bang the walk takes it boxed
-- and enters it at every run for its length and address, which is most of the
-- instructions of a run of two elements.
{-# INLINE runSlicesT #-}
runSlicesT :: forall v a b. (Vector v, VecElem v a)
           => Axes -> Int -> v a -> (v a -> b -> b) -> b -> b
runSlicesT (Axes _ n (InnerFirst outerAxes)) !start !v cons nil =
  outerOffsetsT outerAxes start (\p rest -> cons (vUnsafeSlice p n v) rest) nil

-- The elements of a non-empty canonical view in row-major order, as the cons
-- and nil of a 'build'.  Each element is read by 'vUnsafeWithElem', which
-- leaves it unforced at a boxed vector and forces it where the instance's
-- elements cannot be undefined.  The vector has a bang as in 'runSlicesT'.
--
-- The walk is a loop over rows, each a loop over its elements.  Under two or
-- more outer axes, the odometer of 'offsetsT' is stepped when the innermost
-- of them runs out.  With the innermost axis as the counter of 'offsetsT',
-- the odometer would be stepped at the end of every row, out of line, and
-- would allocate one of its levels each time.  On GHC HEAD 10.1.20261120
-- (2026-12-17), Storable sumA of the specialisation benchmark's large view of
-- rows of 2 elements at stride 2 (sumA.stride2), which used this walk at the
-- time, then ran 30398 instructions a call and allocated 20256 bytes, instead
-- of 10483 and 256.  Storable toList of its large view in windows of two
-- (toList.stride2.rank3), with two outer axes, ran 81960 and allocated 60064,
-- instead of 47171 and 20144 (2026-12-20).
--
-- The arms of one outer axis and of none both call 'rowsUnder', a join
-- point with the one loop.  Bound above the case, the loop was a function
-- allocated at every walk of a consumer that does not return the fold, such as
-- 'reduceT'.  A loop in each arm compiled the walk again in every polymorphic
-- consumer.
--
-- The tail of the list of outer axes is matched before the axis at its head.
-- With the axis first, toList and reduce of small views of one outer axis ran
-- up to 4 more instructions a call, on GHC HEAD 10.1.20261120 (2026-12-20).
--
-- The odometer deliberately has no bang in 'rows'.  With one, allSameA, which
-- used this walk then, ran 3 more instructions an element on one long row of
-- boxed elements, which never steps the odometer.  Without one, a fold that may
-- stop allocates a thunk of 32 bytes a walk for it.
--
-- Four other forms were measured on the same compiler (2026-12-20) and not
-- kept.  One loop for every view sums one long row in up to 1.5 times the
-- instructions.  Without a separate arm for one outer axis, small views of one
-- ran up to 12% more.  With the odometer held by a closure made for each block
-- of rows instead of passed to 'rows', traverseA allocated 72 more bytes a
-- block.  Computing the start of the next row from the cursor at the end of the
-- last one, as 'positionsT' does, leaves one value less live in the loop over
-- elements, but a fold strict in its second argument then no longer folds the
-- later rows first ('foldrT').  With that, foldrA of a transposed [400, 500]
-- Storable array ran 2.2 times the instructions and allocated 16 more bytes an
-- element.
{-# INLINE elemsT #-}
elemsT :: forall v a b. (Vector v, VecElem v a)
       => Axes -> Int -> v a -> (a -> b -> b) -> b -> b
elemsT (Axes t n (InnerFirst outerAxes)) !start !v cons nil =
  case outerAxes of
    [] -> rowsUnder 0 1
    [axis] | Axis so d <- axis -> rowsUnder so d
    axis : above | Axis so d <- axis ->
      let rows !j !o outer
            | j > 0 =
                let go !i !p
                      | i > 0 = vUnsafeWithElem v p (`cons` go (i - 1) (p + t))
                      | otherwise = rows (j - 1) (o + so) outer
                in  go n o
            | otherwise = case stepOdometer outer of
                OdoDone -> nil
                next@(OdoLevel oNext _ _ _) -> rows d oNext next
      in  rows d start (odometerT start above)
  where
    rowsUnder !so !d =
      let rows !s !j !o
            | j > 0 =
                let go !i !p
                      | i > 0 = vUnsafeWithElem v p (`cons` go (i - 1) (p + t))
                      | otherwise = rows s (j - 1) (o + s)
                in  go n o
            | otherwise = nil
      in  rows so d start

-- The positions in its vector of the elements of a non-empty canonical view in
-- row-major order.  The step receives each position as the walk reaches it.
-- This is how 'foldNumT' reads a view that no slice serves.
--
-- It is the walk of 'elemsT' but for the start of a row, which is computed
-- from the position at which the row before it ends.  So the loop over the
-- elements keeps one variable less.  With 'elemsT' instead, sumA of large views
-- of rows of two elements at stride 2 ran 5% more instructions, and sumA and
-- productA of small views up to 6% more, on GHC HEAD 10.1.20261120
-- (2027-01-01).  The step between the rows is computed only for a view that has
-- an outer axis.
--
-- INLINE, where 'foldRows1T' has INLINE [0].  Inlined only in the last phase,
-- the loop returned a function of the accumulator for each element in the
-- build with vector's bounds checks (cabal.project.checks).  There sumA of a
-- large view of stride 5 allocated 112 to 128 bytes an element on GHC HEAD
-- 10.1.20261120 (2027-01-01), instead of none.
{-# INLINE positionsT #-}
positionsT :: Axes -> Int -> (Int -> b -> b) -> b -> b
positionsT (Axes t n (InnerFirst outerAxes)) !start step nil =
  case outerAxes of
    [] -> rowsUnder 0 1
    [Axis so d] -> rowsUnder (so - n * t) d
    Axis so d : above ->
      let !skip = so - n * t
          rows !j !p0 outer =
            let go !i !p
                  | i > 0 = step p (go (i - 1) (p + t))
                  | j > 1 = rows (j - 1) (p + skip) outer
                  | otherwise = case stepOdometer outer of
                      OdoDone -> nil
                      next@(OdoLevel o _ _ _) -> rows d o next
            in  go n p0
      in  rows d start (odometerT start above)
  where
    rowsUnder !skip !d =
      let rows !j !p0 =
            let go !i !p
                  | i > 0 = step p (go (i - 1) (p + t))
                  | j > 1 = rows (j - 1) (p + skip)
                  | otherwise = nil
            in  go n p0
      in  rows (d :: Int) start

-- The offsets of the positions of a counter axis under the axes outside it,
-- in row-major order, each passed to the step when the walk reaches it.  The
-- arguments are the counter axis, the axes outside it innermost first, the
-- start offset, and the step and nil of a 'build'.
--
-- 'go' walks the counter axis with a counter and a cursor.  'block' has the
-- levels above it, an 'Odometer' that is stepped only when the counter runs
-- out.  The counter counts down, so that the extent is not live across the
-- loop and a consumer's fold of a run inlined into it has one more register.
-- Counting up, on GHC HEAD 10.1.20261120 (2026-12-17), the NCG reloaded
-- a spilled value at every element if the run's elements were in general
-- registers, and Storable sumA of 200 runs of 1000 Word8s ran 1.40 times the
-- instructions.
--
-- This is one flat loop instead of a fold per level with the rest of the list
-- passed down as a continuation.  When that form was fused with a consumer's
-- fold, each level called a continuation that GHC did not know, and passed it
-- the accumulator lazily and boxed, a thunk and a box per run.  Here every
-- continuation is 'go', 'block' or nil, all known to GHC, so base's left folds,
-- 'sum' among them, are strict known calls and allocate nothing per run.  With
-- the level form, on GHC HEAD 10.1.20261019 (2026-10-24), at -O1 and with
-- -fspec-constr, the specialisation benchmark's views of [400, 500] allocated
-- up to 144 bytes an element, and sumA, productA and minimumA of a scaled
-- Storable view ran 19 times the instructions.  But boxed allA and anyA of a
-- scaled view, boxed sums of runs and compare of a repeated row ran 0.67 to
-- 0.83 of them, and empty arrays allocated 16 fewer bytes a call.
--
-- The odometer is a value, and each of its levels has an offset and an axis.
-- An earlier carry loop collected the levels it reset, reversed them back on
-- and undid the counter's stride arithmetic.  Compared with it, the value form
-- allocates 26 to 35% less on windows over an array and runs up to 3.3% fewer
-- instructions.  On one compiler it takes two fewer branches a run on views of
-- short runs, because 'go' does not carry the odometer.  Three variants were
-- not kept.  The odometer as an argument of 'go' keeps the carry's run loop on
-- that compiler.  The axes as a second list beside the levels keep one more
-- value live across the run loop and ran 4.5% more instructions than the carry
-- on a 3x3 window over 64 channels.  The initial state by 'foldl'' over the
-- reversed axes ran up to 0.5% fewer instructions, for no known reason, but
-- reverses a list a walk.
--
-- INLINE [2] instead of INLINE for the reason at 'foldPartsT'.  With INLINE [1]
-- or INLINE [0], on GHC HEAD 10.1.20261120 (2027-01-02), compare of small
-- Shaped arrays ran up to 1.9% more instructions.
{-# INLINE [2] offsetsT #-}
offsetsT :: forall b. Axis -> [Axis] -> Int -> (Int -> b -> b) -> b -> b
offsetsT (Axis sk dk) above !start step nil =
  let block :: Int -> Odometer -> b
      block o outer =
        let go :: Int -> Int -> b
            go !c !p
              | c > 0 = step p (go (c - 1) (p + sk))
              | otherwise = case stepOdometer outer of
                  OdoDone -> nil
                  next@(OdoLevel oNext _ _ _) -> block oNext next
        in  go dk o
  in  block start (odometerT start above)

-- The first state of a walk's odometer, with every level at the start.  It is a
-- top-level function so that it takes the start as an argument.  As a 'foldr'
-- in 'offsetsT', it was a closure over the start, allocated before the walk,
-- 16 bytes a walk.  With the strict list of 'Axes', the heap check for it was
-- merged into the dispatch on the route and loaded there what the other routes
-- keep in the stack frame, which cost sumA of a view of one axis 4 instructions
-- a call, on GHC HEAD 10.1.20261120 (2026-12-17).
odometerT :: Int -> [Axis] -> Odometer
odometerT !_ [] = OdoDone
odometerT start (axis@(Axis _ d) : above) =
  OdoLevel start d axis (odometerT start above)

-- The offsets that 'offsetsT' walks under the outer axes, innermost first, or
-- only the start if there is no outer axis.  'RRuns' always has an outer axis,
-- because 'routeOfT' returns 'RSlice' for a view of one run.  But 'foldNumT'
-- removes the axis of a broadcast, which can leave none, and 'foldCellsT'
-- passes only the axes above the innermost outer one.
{-# INLINE outerOffsetsT #-}
outerOffsetsT :: [Axis] -> Int -> (Int -> b -> b) -> b -> b
outerOffsetsT outer start step nil = case outer of
  [] -> step start nil
  axis : above -> offsetsT axis above start step nil

-- The outer levels of a walk's odometer, innermost first.  Each has an
-- offset, the number of indices left and an 'Axis' from the canonical list.
-- Every state of the level shares that 'Axis', so that a step allocates only
-- the level.  With the stride and the extent copied into the level, a step
-- allocated one word more, and windows over an array a fifth more.  This is
-- a strict list in which a level and its cell are one object.  A list cell
-- cannot unpack a strict record, so a list of level records took two objects
-- and one more pointer to follow per level, and windows over an array allocated
-- two fifths more.  The bang on the tail makes 'odometerT' build all of the
-- odometer.  Without it a thunk a level is left, which costs 64 to 121 bytes an
-- iteration on windows and less than 0.1% in instructions.
data Odometer = OdoLevel !Int !Int !Axis !Odometer | OdoDone

-- The next state of the odometer, or 'OdoDone' after the last.
stepOdometer :: Odometer -> Odometer
stepOdometer OdoDone = OdoDone
stepOdometer (OdoLevel o c axis@(Axis s d) outer)
  | c > 1 = OdoLevel (o + s) (c - 1) axis outer
  | otherwise = case stepOdometer outer of
      OdoDone -> OdoDone
      next@(OdoLevel oNext _ _ _) -> OdoLevel oNext d axis next

-- INLINE: F1, directly fusing: its list is a build, which fold/build fuses
-- with a consumer's foldr where it is inlined.
--
-- Convert an array to a list of vectors, which together contain
-- all the elements in the natural order.
--
-- An invariant: the returned list has no empty vectors, and that of an empty
-- array is empty.
--
-- The list is lazy: a consumer folds it slice by slice and holds only what it
-- has reached.  A table of the runs' offsets would do all its work before the
-- first element.  The dispatch is inside one 'build', so that a fold applied to
-- this list fuses with it whichever case the view takes.
{-# INLINE toVectorListT #-}
toVectorListT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [v a]
toVectorListT sh a = build $ \cons nil ->
  if l == 0 then nil
  else case a of T _ _ v -> routeSlicesT v (routeT sh l a) cons nil
  where !l = product sh

-- The slice of the vector at an offset and of a length, or the vector if the
-- slice is all of it, so that the conversion of a dense array allocates no new
-- header.  A slice as long as the vector starts at 0, but with the test of the
-- length alone, normalize and reshape of Dynamic and Ranked arrays ran 4 to 6
-- more instructions a call on GHC HEAD 10.1.20261120 (2027-01-01).
{-# INLINE wholeOrSliceT #-}
wholeOrSliceT :: (Vector v, VecElem v a) => Int -> Int -> v a -> v a
wholeOrSliceT ao l v
  | ao == 0 && vLength v == l = v
  | otherwise = vUnsafeSlice ao l v

-- The slice of the vector that 'toVectorT' returns for the view, if it returns
-- one.  The length given is the size of the view and is above 0.  The slice is
-- taken even where it is the whole vector.  With 'wholeOrSliceT' here, the two
-- cases join before the loop of the zip, and the zips of two to five dense
-- arrays [3, 3] ran 2 to 11% more instructions, on GHC HEAD 10.1.20261120
-- (2027-01-01).
{-# INLINE routeSliceT #-}
routeSliceT :: (Vector v, VecElem v a) => ShapeL -> Int -> T v a -> Maybe (v a)
routeSliceT sh l t@(T _ _ v) = case routeT sh l t of
  RSlice ao n -> Just (vUnsafeSlice ao n v)
  _ -> Nothing

-- INLINE: Route, A3: it takes apart the Route its callers build.
--
-- The slices of a route, as the cons and nil of a 'build': one slice of the
-- vector, one slice per run, or the view filled as one vector if the uniform
-- run length is one element.
--
-- The whole vector has a separate arm, so that the consumer is inlined into
-- both.  With 'wholeOrSliceT' in their place, the two cases would join before
-- the consumer, and toUnorderedVectorListT of a view of one slice allocated 64
-- more bytes a call, on GHC HEAD 10.1.20261120 (2026-12-17).  A slice as long
-- as its vector starts at 0, so the length is enough to recognize it.
{-# INLINE routeSlicesT #-}
routeSlicesT :: (Vector v, VecElem v a)
             => v a -> Route -> (v a -> b -> b) -> b -> b
routeSlicesT v route cons nil = case route of
  RSlice ao l
    | vLength v == l -> cons v nil
    | otherwise -> cons (vUnsafeSlice ao l v) nil
  RRuns axes ao _ -> runSlicesT axes ao v cons nil
  RFill axes ao l ->
    -- No slice can be taken, so 'vUnsafeFillStrided' fills the result.  Its
    -- vector-backed instances write a mutable buffer directly.
    cons (vUnsafeFillStrided axes ao l v) nil

-- INLINE: Route, A3: it takes apart the Route its callers build.
--
-- The parts of the vector that a route reads, in its order, by the steps and
-- nil of a right fold.  Each run, or the one slice of an 'RSlice', goes by
-- its offset and length to stepLong if long accepts the length, and to step
-- otherwise.  All runs have one length, so it is tested once.  stepElem takes
-- the offset of each element of an 'RFill', where the uniform run length is
-- one.
{-# INLINE routeLongPartsT #-}
routeLongPartsT :: Route -> (Int -> Bool)
                -> (Int -> Int -> b -> b) -> (Int -> Int -> b -> b)
                -> (Int -> b -> b) -> b -> b
routeLongPartsT route long stepLong step stepElem nil = case route of
  RSlice ao l
    | long l -> stepLong ao l nil
    | otherwise -> step ao l nil
  RRuns (Axes _ n (InnerFirst outerAxes)) ao _
    | long n -> outerOffsetsT outerAxes ao (\p rest -> stepLong p n rest) nil
    | otherwise -> outerOffsetsT outerAxes ao (\p rest -> step p n rest) nil
  RFill (Axes t n (InnerFirst outerAxes)) ao _ ->
    offsetsT (Axis t n) outerAxes ao stepElem nil

-- Convert an array to one vector holding all the elements in the
-- natural order.  It dispatches as 'toVectorListT' does, except that
-- a view of contiguous runs is filled by 'vUnsafeFillStrided' instead
-- of sliced and concatenated.  In the micro-benchmark preserved at
-- https://github.com/Mikolaj/orthotope/tree/4fa12a2e2e47feb44218f44473c59de6e60966fa/micro-regime3/,
-- on runs of nine elements, the slice list takes the same time as the
-- fill and allocates several times the result in slice headers and list
-- cells.  The fill copies a run whole if it is long enough for the instance
-- ('genericUnsafeFillStrided').  On 200000 boxed Doubles that took 0.36 to 0.46
-- of the slice list's time in runs of 5 to 16, and the same time from runs of
-- 1000 on.
--
-- The T is taken apart after the test for an empty array.  With its pattern in
-- the function's head, a client took the array apart first, and toVector of an
-- empty Shaped array ran 58 more instructions a call on GHC HEAD 10.1.20261120
-- (2027-01-01).  'toUnorderedVectorT' and the functions that return the vectors
-- of an array in a list have the same order.
{-# INLINE toVectorT #-}
toVectorT :: (Vector v, VecElem v a) => ShapeL -> T v a -> v a
toVectorT sh a
  | l == 0 = vEmpty
  | T _ _ v <- a = routeVectorT v (routeT sh l a)
  where !l = product sh

-- 'toVectorT' given the size of the array, which 'normalizeT' computes together
-- with the strides.  toVectorT is not defined by this: when it was, on GHC
-- HEAD 10.1.20261120 (2026-12-16), the specialisation benchmark's Shaped iota
-- of strided boxed arrays, empty and [3, 3], ran 1 to 2.2 more instructions a
-- call.
--
-- The T is taken apart in the function's head, unlike in toVectorT.  With the
-- order of toVectorT, Shaped normalize of small Storable and Unboxed arrays ran
-- 1 or 2 more instructions a call, though 53 fewer if they were empty
-- (2027-01-01).
{-# INLINE sizedVectorT #-}
sizedVectorT :: (Vector v, VecElem v a) => ShapeL -> Int -> T v a -> v a
sizedVectorT sh !l a@(T _ _ v)
  | l == 0 = vEmpty
  | otherwise = routeVectorT v (routeT sh l a)

-- Put the array into a vector of just its elements, in the linearization order.
-- If the elements of a non-empty array already lie in that order one after
-- another in its vector, whatever the strides of its dimensions of extent 1,
-- the result keeps the vector, or a slice of it, which keeps the whole vector
-- alive.  Otherwise the elements are copied into a new one.  'forceT' copies
-- them out of a longer vector too.  The vector is that of 'toVectorT', whose
-- route distinguishes the two cases.  A separate test of the strides before it
-- cost a [2,2] array 1.6 to 2.2 times the instructions.
--
-- 'sizeStridesT' computes the size and the strides in one walk of the shape.
-- With 'product' and 'fromVectorT', a walk each, on GHC HEAD 10.1.20261120
-- (2026-12-16) the specialisation benchmark's normalize of empty and [3, 3]
-- arrays ran 57 to 74 more instructions a call in Dynamic and Ranked and 16 to
-- 22 more in Shaped.
{-# INLINE normalizeT #-}
normalizeT :: (Vector v, VecElem v a) => ShapeL -> T v a -> T v a
normalizeT sh t = let !(l, s) = sizeStridesT sh
                      !v = sizedVectorT sh l t
                  in  T s 0 v

-- The view with k dimensions of stride 0 inserted before its dimension d,
-- sharing the vector.  If their extent is 1, they add no element, and if it is
-- greater, they repeat the view.
{-# INLINE insertUnitsT #-}
insertUnitsT :: Int -> Int -> T v a -> T v a
insertUnitsT d k (T ss o v) = T (take d ss ++ replicate k 0 ++ drop d ss) o v

-- The k rotations, 2 or more, of each subarray of an array of shape sh along
-- its first dimension.  l is the size of the array, ish is the shape of the
-- subarrays and sh' that of the result, which has elements.
--
-- Each rotation is two slices of its subarray, and all the slices are copied
-- once, into the result.  With rerank and ravel of windows instead, a
-- subarray's elements were copied three times along any dimension but the
-- first.  On GHC HEAD 10.1.20261019 (2026-10-21), rotate 1 2 of [400, 500]
-- Doubles then allocated 61 bytes an element, of which the result takes 16, and
-- ran 11.1 to 11.6 instructions an element at Storable and Unboxed elements.
{-# INLINE rotateT #-}
rotateT :: (Vector v, VecElem v a)
        => Int -> ShapeL -> Int -> ShapeL -> ShapeL -> T v a -> T v a
rotateT _ _ _ [] _ _ = error "rotateT: violated contract: subarrays of rank 0"
rotateT !k sh l (h : t) sh' at@(T _ _ v) =
  fromVectorT sh' $ vUnsafeConcatN (k * l) $ slices (l - n) 0 0 []
 where
  -- The bang on m is measured.  In Shaped, where the shape is a constant, m is
  -- one too, and when it was lazy every slice took it apart: rotate 1 2 of
  -- [400, 500] Doubles ran up to 6% more instructions on GHC HEAD
  -- 10.1.20261019 (2026-10-23).
  !m = product t
  !n = h * m
  -- noinline, a workaround for an unidentified issue, keeps the case on the
  -- vector in this path.  Without it, the worker of rotate bound the vector's
  -- fields at its start and kept them across the rank check's call on every
  -- path.  On GHC HEAD 10.1.20261019 (2026-10-22), rotate of an empty array,
  -- and rotate with k = 1, then ran 8 more instructions a call, and rotate
  -- copying [3, 3] Doubles allocated 24 more bytes a call and ran 30 to 75 more
  -- instructions.  Applied to (values at) instead of v, noinline made this path
  -- build the T again to select the vector from it, 32 bytes a call.
  !w = sizedVectorT sh l (at { values = noinline v })
  -- Puts the slices of subarray b's rotations in front of acc, from the last
  -- rotation down to r, and those of every subarray before b in front of them.
  -- The list is built from its end, and each slice is forced as it is consed.
  -- The second slice of a rotation is left out if it is empty, and the first
  -- never is.  Built lazily by a list comprehension, the list cost about 110
  -- to 140 more bytes a slice, and rotate 1 2 of [3, 3] Doubles 984 to 1240
  -- more a call, on GHC HEAD 10.1.20261019 (2026-10-22).  There, leaving each
  -- slice as a thunk cost rotate 1 2 of [400, 3] Doubles 23 to 30% more.  With
  -- -fspec-constr (2026-10-24), the comprehension cost rotate 1 2 of [3, 3]
  -- Doubles 992 to 1080 more bytes a call and 13 to 43% more instructions, as
  -- at -O1.
  --
  -- Rotation r starts at element j of its subarray, and j is n instead of 0
  -- after a whole turn.  It is stepped, which saves a division for each
  -- rotation.
  slices !b !r !j !acc
    | b < 0 = acc
    | r == k = slices (b - n) 0 0 acc
    | j == n = slices b r 0 acc
    | j == 0 = let !s = vUnsafeSlice b n w in slices b (r + 1) m (s : acc)
    | otherwise =
        let !s = vUnsafeSlice (b + j) (n - j) w
            !s' = vUnsafeSlice b j w
        in  slices b (r + 1) (j + m) (s : s' : acc)

-- The array with its elements in a new vector, in the linearization order, so
-- that it keeps no shared vector alive.  If the view reads one part of the
-- vector in that order, 'vForce' copies the part, and otherwise the view is
-- filled as in 'toVectorT'.  The result is built in one place.  Built in each
-- branch, it reached the array of a boxed Ranked or Dynamic force through a
-- join point, and that force's worker returned it boxed.
--
-- The size and the strides come from one walk of the shape, by
-- 'sizeStridesT'.  With 'product' and 'fromVectorT', a walk each, on GHC HEAD
-- 10.1.20261120 (2026-12-16) the specialisation benchmark's forces of empty and
-- small arrays ran 12 to 238 more instructions a call.
--
-- The vector is filled before the strides are forced.  In the other order
-- GHC allocated 1.5% more to compile Data.Array.Internal.Ranked, because its
-- simplifier iterated once more, so force of RankedG has this order.  Those of
-- DynamicG and ShapedG have the other one, built of the same parts: on GHC HEAD
-- 10.1.20261120 (2026-12-17) the specialisation benchmark's Dynamic and Shaped
-- forces ran 2 to 10 fewer instructions a call with it, but Shaped's forced
-- empty ones 1 more.  With the order left to GHC, the forces ran between 8
-- fewer and 6 more.
{-# INLINE forceT #-}
forceT :: (Vector v, VecElem v a) => ShapeL -> T v a -> T v a
forceT sh t = let !(l, s) = sizeStridesT sh
                  !v = forcedVectorT sh l t
              in  T s 0 v

-- The vector of 'forceT', given the shape and the size of the array, which
-- 'updateT' updates in place.  The T is taken apart after the test for an empty
-- array, as in 'toVectorT'.
{-# INLINE forcedVectorT #-}
forcedVectorT :: (Vector v, VecElem v a) => ShapeL -> Int -> T v a -> v a
forcedVectorT sh !l t
  | l == 0 = vEmpty
  | T _ _ v <- t = case routeT sh l t of
      RSlice ao n -> vForce (wholeOrSliceT ao n v)
      route -> routeVectorT v route

-- INLINE: Route, A3: it takes apart the Route its callers build.
--
-- The vector of a route: one slice of the vector, or the view filled as one
-- vector, also if it consists of runs.
{-# INLINE routeVectorT #-}
routeVectorT :: (Vector v, VecElem v a) => v a -> Route -> v a
routeVectorT v route = case route of
  RSlice ao l -> wholeOrSliceT ao l v
  RRuns axes ao l -> vUnsafeFillStrided axes ao l v
  RFill axes ao l -> vUnsafeFillStrided axes ao l v

-- Puts the axes of extent other than 1 onto the given list in reverse, with
-- their strides made absolute, and moves the given offset to the view's lowest
-- address, in one walk over the strides and the shape.  The reversal makes
-- 'sortAxesT' cheap: if the axes of a view come outermost first, they reach
-- it innermost first, and each goes in at the head.  'byStrideRank' leaves
-- open only the order of two axes of one absolute stride and one extent, and
-- 'canonicalizeSortedT' treats those alike.  GHC returns the pair in registers.
-- As a loop inside 'unorderedRouteT' that continues into the sort, this cost
-- 10 to 58 instructions a call.  The account after 'unorderedRouteT' says why
-- there is one walk and why it does each of the three things.
--
-- The stride of a dimension of extent 1 is forced, though it has no effect.
-- 'reachAxesAndStartT' does the same, so that 'readRangeT' forces every stride
-- at rank 4 or more too, as 'rnfViewT' needs.  The stride is forced after the
-- match on the extent.  A bang on it would evaluate every stride before that
-- match, and put the second equation's heap check on the path of a dimension of
-- extent 1 too.
absAxesAndStartT :: [Axis] -> Int -> [Int] -> ShapeL -> ([Axis], Int)
absAxesAndStartT axes !off (st : sts) (1 : ns) =
  st `seq` absAxesAndStartT axes off sts ns
-- -Wredundant-bang-patterns reports the bang on off below, but without
-- it this equation gets a separate match group, which matches both
-- lists again and builds the Axis of a non-negative stride lazily
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27862).
absAxesAndStartT axes !off (st : sts) (n : ns)
  | st < 0 =
      absAxesAndStartT (Axis (negate st) n : axes) (off + (n - 1) * st) sts ns
  | otherwise = absAxesAndStartT (Axis st n : axes) off sts ns
absAxesAndStartT axes off _ _ = (axes, off)

-- 'absAxesAndStartT' for 'readRangeT', which also leaves out the axes of stride
-- 0, because they reach no other elements.  If they were kept, they would go
-- through the sort and the merge: on GHC HEAD 10.1.20261120 (2026-12-16) a
-- boxed scalar view windowed to rank 4 and forced ran 993 instructions a call
-- with them and 514 without.  At an extent of 0 the walk ends and returns only
-- an axis of that extent.  Every stride is forced here too.
reachAxesAndStartT :: [Axis] -> Int -> [Int] -> ShapeL -> ([Axis], Int)
reachAxesAndStartT axes !off (st : sts) (n : ns)
  | n <= 1 = st `seq` if n == 1 then reachAxesAndStartT axes off sts ns
                      else foldr seq ([Axis 0 0], off) sts
  | st > 0 = reachAxesAndStartT (Axis st n : axes) off sts ns
  | st < 0 = reachAxesAndStartT (Axis (negate st) n : axes)
                                (off + (n - 1) * st) sts ns
  | otherwise = reachAxesAndStartT axes off sts ns
reachAxesAndStartT axes off _ _ = (axes, off)

-- INLINE: on GHC HEAD 10.1.20260918 (2026-10-16), with runRank INLINE too,
-- sortAxesT and insertAxis compare in place, also at a tie at stride 1.  With
-- neither INLINE, such a tie called runRank out of line, and with only runRank
-- INLINE, this grew too large to inline and every comparison was a call.  With
-- both, the specialisation benchmark ran allSameA's tiers rows in 5.7 to 7.3%
-- fewer instructions than with neither, and none of the cells that only runRank
-- made slower ran more.
--
-- By absolute stride, descending.  On a tie at stride 1 the length that
-- 'runRank' prefers comes last, so that it is the run, and on any other tie the
-- smaller extent comes first.
{-# INLINE byStrideRank #-}
byStrideRank :: Axis -> Axis -> Ordering
byStrideRank (Axis s1 n1) (Axis s2 n2) = case compare s2 s1 of
  EQ | s1 == 1 -> runRank n2 n1
     | otherwise -> compare n1 n2
  o -> o

-- The corners of the curve of a reducing consumer's cost per element against
-- the run length, measured on one machine: where the plateau begins, where it
-- ends, and where the shelf ends, past which a run costs more than a run of 3.
{-# INLINE runFar #-}
{-# INLINE runHi #-}
{-# INLINE runLo #-}
runLo, runHi, runFar :: Int
runLo = 5
runHi = 32
runFar = 96

-- INLINE: see byStrideRank.
--
-- Which of two run lengths is faster for a reducing consumer, LT if the first
-- is.  The tiers, the fastest first, are the plateau, the shelf above it, runs
-- of 3 and 4, the climb past the shelf, and runs of 2 and 1.  Within a tier,
-- the longer is faster on the plateau and among the short runs, where the cost
-- falls or is flat, and the shorter on the shelf and on the climb, where it
-- rises.
{-# INLINE runRank #-}
runRank :: Int -> Int -> Ordering
runRank !a !b = case compare ta tb of
  EQ | ta == 1 || ta == 3 -> compare a b
     | otherwise -> compare b a
  o -> o
  where
    !ta = tier a
    !tb = tier b
    tier :: Int -> Int
    tier n
      | n <= 2 = 4
      | n < runLo = 2
      | n <= runHi = 0
      | n <= runFar = 1
      | otherwise = 3

-- INLINE: Route, A3: it returns the Route its callers take apart.
--
-- The route of a non-empty view with its axes reordered, from the offset at
-- which the reordered view starts, for a consumer that does not depend on the
-- order.  All such consumers in this module dispatch on it, except those of
-- 'cellAxesT'.  The account below gives the reason for each piece.
{-# INLINE unorderedRouteT #-}
unorderedRouteT :: ShapeL -> Int -> T v a -> Route
unorderedRouteT sh !l (T ats ao _) = case axes of
  a : axs -> routeOfT off l (sortAxesT a [] axs)
  [] -> RSlice off l
  where
    (axes, !off) = absAxesAndStartT [] ao ats sh

-- The canonical axes of a view and its lowest offset, for the consumers
-- that may skip an element they have already read: 'allSameT', 'maximumT',
-- 'minimumT', 'anyT', 'allT' and 'rnfViewT'.  They differ from the axes of
-- 'unorderedRouteT' in two ways.  The axes of stride 0 are left out, because
-- they only repeat what the others reach.  Two axes that overlap, as those
-- of a window do, are made one if the inner stride divides the outer one
-- ('secondAxisT', 'mergeCellsT').  An extent of 0 ends the walk with 'noCells',
-- so that the callers need not compute the product of the shape.
--
-- The first two axes are arguments of one function each, and the result for a
-- view of two axes is returned before a list of them is built.  Any further
-- axes go to the loop of 'sortAxesT'.  Compared with the route that this
-- replaced, on GHC HEAD 10.1.20261120 (2026-12-28), maximumA of a view of one
-- or two axes that merge ran up to 193 fewer instructions a call and allocated
-- 48 to 120 fewer bytes.
{-# INLINE cellAxesT #-}
cellAxesT :: ShapeL -> T v a -> (Axes, Int)
cellAxesT sh (T ats ao _) = firstAxisT ao ats sh

firstAxisT :: Int -> [Int] -> ShapeL -> (Axes, Int)
firstAxisT !off (_ : sts) (1 : ns) = firstAxisT off sts ns
firstAxisT off (st : sts) (n : ns)
  | n == 0 = noCells
  | st > 0 = secondAxisT st n off sts ns
  | st < 0 = secondAxisT (negate st) n (off + (n - 1) * st) sts ns
  | otherwise = firstAxisT off sts ns
firstAxisT off _ _ = (Axes 1 1 (InnerFirst []), off)

-- The arguments are the stride, the extent and the offset so far.  The case
-- matches the end of the shape once.  As a guard of each outcome, that match
-- cost 13 to 18 instructions a call (GHC HEAD 10.1.20261120, 2026-12-28).
secondAxisT :: Int -> Int -> Int -> [Int] -> ShapeL -> (Axes, Int)
secondAxisT !t !m !off (_ : sts) (1 : ns) = secondAxisT t m off sts ns
secondAxisT t m off (st : sts) (n : ns)
  | n == 0 = noCells
  | st > 0 = two st off
  | st < 0 = two (negate st) (off + (n - 1) * st)
  | otherwise = secondAxisT t m off sts ns
  where
    two !s !o = case ns of
      [] | t == n * s -> (Axes s (m * n) (InnerFirst []), o)
         | s == m * t -> (Axes t (m * n) (InnerFirst []), o)
         | s <= t -> pair s n t m
         | otherwise -> pair t m s n
      _ -> furtherAxesT (Axis s n) [Axis t m] o sts ns
      where
        -- The two axes, the inner one first, or one axis if they overlap and
        -- the inner stride divides the outer one.
        pair !si !ni !so !no
          | so < ni * si, (!q, 0) <- so `quotRem` si =
              (Axes si (ni + q * (no - 1)) (InnerFirst []), o)
          | otherwise = (Axes si ni (InnerFirst [Axis so no]), o)
secondAxisT t m off _ _ = (Axes t m (InnerFirst []), off)

furtherAxesT :: Axis -> [Axis] -> Int -> [Int] -> ShapeL -> (Axes, Int)
furtherAxesT !a axes !off (_ : sts) (1 : ns) = furtherAxesT a axes off sts ns
furtherAxesT a axes off (st : sts) (n : ns)
  | n == 0 = noCells
  | st > 0 = furtherAxesT (Axis st n) (a : axes) off sts ns
  | st < 0 =
      furtherAxesT (Axis (negate st) n) (a : axes) (off + (n - 1) * st) sts ns
  | otherwise = furtherAxesT a axes off sts ns
furtherAxesT a axes off _ _ = (sorted, off)
  where !sorted = sortAxesWith mergeCellsT a [] axes

-- What 'cellAxesT' returns for a view of no elements, and only for such a view:
-- an innermost extent of 0.
noCells :: (Axes, Int)
noCells = (Axes 1 0 (InnerFirst []), 0)

-- The sort of a view's axes into the order of 'byStrideRank', by insertion.
-- The outermost axis so far is an argument beside the list of the others.  If
-- the list to sort is already in reverse order, each axis takes one comparison.
-- At the end the merge loop starts with the outermost axis as its first,
-- so the sorted axes are never one list.  Both loops are out of line, as
-- 'canonicalizeT' is, and return 'Axes', which worker/wrapper returns unboxed.
--
-- Compared with 'sortBy', a merge sort that calls the comparator through a
-- closure, and a merge loop local to the route, this ran 22 to 1250 fewer
-- instructions a call on every view measured and allocated up to 856 fewer
-- bytes.  Returning the sorted list for the route to take apart cost 40 to 249
-- instructions and 22 to 97 bytes on every view.  Inserting during the walk,
-- which meets the axes outermost first and puts each at the end, ran 111 to 697
-- more instructions than 'sortBy' on views of rank 5 to 7.
sortAxesT :: Axis -> [Axis] -> [Axis] -> Axes
sortAxesT h rest xs = sortAxesWith canonicalizeSortedT h rest xs

-- 'sortAxesT' with a given merge loop at the end.  INLINE, so that each merge
-- loop gets a copy of this one.
{-# INLINE sortAxesWith #-}
sortAxesWith :: ([Axis] -> Axes -> Axes) -> Axis -> [Axis] -> [Axis] -> Axes
sortAxesWith merge = go
  where go h !rest (x : xs)
          | GT <- byStrideRank x h = go h (insertAxis x rest) xs
          | otherwise = go x (h : rest) xs
        go (Axis st n) rest [] = merge rest (Axes st n (InnerFirst []))

insertAxis :: Axis -> [Axis] -> [Axis]
insertAxis x (y : ys)
  | GT <- byStrideRank x y = let !r = insertAxis x ys in y : r
insertAxis x ys = x : ys

-- The merge loop of 'sortAxesT', in the sorted order, with its 'Axes' last as
-- in 'canonicalizeT'.  It may reorder the axes at its end, because the result
-- has to keep only the multiset of the elements: it moves an innermost axis
-- of stride 0 just outside the axis of stride 1 next to it.  With the move
-- in the route, after the loop, views with a zero stride ran 6 to 10 fewer
-- instructions a call and views without one 3 to 9 more.
canonicalizeSortedT :: [Axis] -> Axes -> Axes
canonicalizeSortedT (Axis st n : ps)
                    (Axes stHead nHead irest@(InnerFirst rest))
  | stHead == n * st = canonicalizeSortedT ps (Axes st (nHead * n) irest)
  | otherwise =
      canonicalizeSortedT ps (Axes st n (InnerFirst (Axis stHead nHead : rest)))
canonicalizeSortedT [] (Axes 0 nHead (InnerFirst (Axis 1 n1 : outer))) =
  Axes 1 n1 (InnerFirst (Axis 0 nHead : outer))
canonicalizeSortedT [] axes = axes

-- The merge loop of 'cellAxesT', whose strides are above 0.  It also makes one
-- axis of two that overlap, if the outer stride is a multiple of the inner one,
-- so that each element the two reach is reached once.  Two axes overlap if the
-- outer stride is less than the stride of the inner axis times its extent.  The
-- new axis reaches further than the inner one did, so it is tried again against
-- the axis outside it.
mergeCellsT :: [Axis] -> Axes -> Axes
mergeCellsT (Axis t n : ps) (Axes s m (InnerFirst outer))
  | s == n * t = mergeCellsT ps (Axes t (n * m) (InnerFirst outer))
  | s < n * t, (!q, 0) <- s `quotRem` t, !l <- n + q * (m - 1) = case outer of
      Axis u k : rest ->
        mergeCellsT (Axis t l : ps) (Axes u k (InnerFirst rest))
      [] -> mergeCellsT ps (Axes t l (InnerFirst []))
  | otherwise = mergeCellsT ps (Axes t n (InnerFirst (Axis s m : outer)))
mergeCellsT [] axes = axes

-- The dispatch of 'unorderedRouteT', piece by piece.
--
-- Overview.  A consumer that folds with a commutative and associative operation
-- needs the view's elements as a multiset, in any order.  The axes may then be
-- reordered, a reversed axis may be walked forwards, and the only question is
-- which slices of the vector together have each element as often as the view
-- has it.  The answer is to sort the axes by stride, merge the axes that are
-- walked as one, move a broadcast axis outside the run, and get the route from
-- the result: one slice, runs, or a fill.  The passes are ordered so that each
-- handles as few axes as it can, and they are described in that order.
--
-- Why one walk first.  Three things come from the shape and the strides
-- as given: which axes have extent 1, the absolute value of each stride,
-- and the start offset (below).  Each is a pass over the two lists, and
-- 'absAxesAndStartT' makes all three in one.  It returns the axes that matter,
-- their strides made absolute, and the start offset.
--
-- Why drop the axes of extent 1 before the sort.  Such an axis has only
-- one index, so its stride says nothing about which elements are read, and
-- canonicalization drops it whatever its stride.  Dropping it before the sort
-- leaves fewer axes to sort.  It also avoids a tie if such an axis has the
-- stride of another one, as the channel axis of a one-channel convolution patch
-- has the stride of the output axis.  'sortBy', used before 'sortAxesT', took
-- several hundred instructions to reorder five axes at such a tie.  A zero
-- stride on such an axis goes too, so no later test has to consider it.
--
-- Why abs.  A negative stride walks the same elements backwards that a positive
-- one walks forwards.  The order does not matter here, so only the magnitude
-- says which elements are read.  The sign is used once, in the same walk, to
-- find the lowest address.
--
-- Why start.  The slices, or the fill, must begin at the lowest address of
-- the block.  The offset ao is the address of index (0, ..., 0), which is the
-- lowest only if no stride is negative.  An axis with a negative stride has
-- its lowest address at its last index and contributes (extent - 1) * stride,
-- a negative amount.  The start is therefore ao plus those amounts, one per
-- reversed axis.  The walk adds each when it makes the stride absolute, because
-- the sign is not available later.
--
-- Why sort, then merge.  Reordering the axes does not change which elements
-- the view reads, so the axes are sorted into the order of 'byStrideRank',
-- outermost first.  The merge loop then merges each adjacent pair whose outer
-- stride is the inner stride times the inner extent.  One block of the vector
-- therefore merges to a single axis of stride 1, whatever the order of its axes
-- was, and 'routeOfT' returns one slice for it without a list of strides.  The
-- innermost axis left is the run, and 'runRank' chooses it only on a tie at
-- stride 1.
--
-- If a view reads some element twice, another order can merge a pair
-- that the sort keeps apart or merge an axis with another neighbour.  Of
-- two axes tied at the stride that the run has reached, the longer joins
-- it, even in a k x 1 or a channels-last window, where 'runRank' prefers
-- the other.  Why no other order is tried, and the tie that stays open:
-- https://github.com/Mikolaj/orthotope/blob/4fa12a2e2e47feb44218f44473c59de6e60966fa/micro-regime3/README.md#dead-ideas
--
-- Why the zero-stride axis moves just outside the run, and why after the merge.
-- A broadcast axis, of stride 0, reads the same elements at every index.  The
-- sort puts it innermost, and there it makes the route a fill, which copies
-- each element as many times as the broadcast repeats it.  Moved outside an
-- axis of stride 1, it makes the route runs.  The walk of the runs then repeats
-- one slice as many times and copies nothing, and the fill writes the run once
-- and copies it by doubling.  After the merge, the move only has to look at the
-- two innermost axes.  A zero stride merges only with another zero stride, so
-- there is at most one such axis, and it is the innermost.  The axis of stride
-- 1 that it moves over, if there is one, is the next.  The merge loop does this
-- at its end.
--
-- 'foldNumT' finds the axis just outside the run and folds each run once,
-- however often the broadcast repeats it.  For the walks that repeat it,
-- neither that place nor the outermost one is always better.  A cons just
-- outside the run saves the append, 26 to 36 instructions a call if the move
-- passes no axis.  It also makes the extent of the broadcast the one after
-- which the odometer turns over.  At a broadcast of 2 that took 1.58 times the
-- instructions and 30 KB a call more, and at a broadcast of 52 it took 0.46
-- times and 62 KB less, both on views of 4992 elements.  Placing the axis there
-- only if its extent exceeds that of the axis it displaces would combine the
-- two; this is untried.

-- INLINE: F1, directly fusing: its list is a build, which fold/build fuses
-- with a consumer's foldr where it is inlined.
--
-- Convert to a list of vectors containing altogether the right elements,
-- but not necessarily in the right order.
-- It suits a reduction by a commutative and associative operation, but the
-- reductions of this module walk the view instead.
--
-- This is over-optimized: the dispatch is long, the order of its passes is
-- tuned, and it has three constants measured on one machine.  The two milder
-- versions in the commit history, a one-block test with a fall-back and then
-- the sorted axes with a guarded move, were already hard to follow and needed
-- long notes too.  The account at 'unorderedRouteT' gives the reason for each
-- piece.
--
-- An invariant: the returned list has no empty vectors, and that of an empty
-- array is empty.  The list is lazy, like that of 'toVectorListT'.  On 'RFill'
-- its one vector is the whole view filled, which the reductions here avoid by
-- walking the view.
{-# INLINE toUnorderedVectorListT #-}
toUnorderedVectorListT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [v a]
toUnorderedVectorListT sh a = build $ \cons nil ->
  -- Under one 'build' with the dispatch inside it, for the same reason as
  -- 'toVectorListT'.
  if l == 0 then nil
  else case a of T _ _ v -> routeSlicesT v (unorderedRouteT sh l a) cons nil
  where !l = product sh

-- Convert to one vector holding all the elements, not necessarily in the right
-- order.  It dispatches as 'toUnorderedVectorListT' does and builds the vector
-- as 'toVectorT' does.  A view of runs is filled, a repeated block once and
-- then copied by doubling, while the list would pass one slice per repeat to a
-- concatenation.
{-# INLINE toUnorderedVectorT #-}
toUnorderedVectorT :: (Vector v, VecElem v a) => ShapeL -> T v a -> v a
toUnorderedVectorT sh a
  | l == 0 = vEmpty
  | T _ _ v <- a = routeVectorT v (unorderedRouteT sh l a)
  where !l = product sh

-- Convert from a vector.
--
-- The vector is evaluated before the strides are computed.  In the other order
-- the strides are live across the loop that fills the vector.  On GHC HEAD
-- 10.1.20261120 (2026-12-29), on arrays of 200000 Storable or Unboxed elements
-- in the specialisation benchmark, traverseA of Dynamic and Ranked arrays then
-- ran one more instruction an element, zipWith3A of a dense Unboxed Shaped
-- one two more, and rotate.inner of each kind up to 9% more in all.  The
-- constant strides of a Shaped client are taken out of a pair at each call, by
-- 3 instructions.
{-# INLINE fromVectorT #-}
fromVectorT :: ShapeL -> v a -> T v a
fromVectorT sh v = v `seq` T (snd $ sizeStridesT sh) 0 v

-- The array of a shape with an extent of 0, which has no elements.
{-# INLINE emptyT #-}
emptyT :: (Vector v, VecElem v a) => ShapeL -> T v a
emptyT sh = fromVectorT sh vEmpty

-- NOINLINE: this is the default of the method 'vEmpty', and an instance
-- with the default has to get a constant, not VG.empty inlined.  Inlined,
-- even under INLINABLE, VG.empty was built inside the runRW# that
-- also took the caller's continuation, and so again at every call
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/28016).  On GHC HEAD
-- 10.1.20261019 the specialisation benchmark's boxed zipWithA to zipWith5A
-- of empty arrays then allocated 24 bytes a call for each array they zip
-- (2026-10-22).  With Shaped's pad under INLINE, summed Storable toVector and
-- mapA of an empty array allocated 48 bytes a call instead of 16 (2026-10-24).
-- With no pragma here, summed convert of an empty array at Storable and
-- Unboxed elements, and many boxed operations, allocated 24 more bytes a call
-- (2026-10-24).
{-# NOINLINE emptyVector #-}
emptyVector :: VG.Vector v a => v a
emptyVector = VG.empty

-- INLINE: F1, directly fusing: its list goes to vFromListN, which the vector
-- instances write by one foldr ('genericFromListN').
--
-- Convert from a list
{-# INLINE fromListT #-}
fromListT :: (Vector v, VecElem v a) => [Int] -> [a] -> T v a
fromListT sh = fromVectorT sh . vFromListN (product sh)

-- Index into the outermost dimension of an array.
{-# INLINE indexT #-}
indexT :: T v a -> Int -> T v a
indexT (T (s : ss) o v) i = T ss (o + i * s) v
indexT _ _ = error "indexT: violated contract: rank 0"

-- Stretch the given dimensions to have arbitrary size.
-- The stretched dimensions must have size 1, and stretching is
-- done by setting the stride to 0.
--
-- By zipWith, which fuses here.  A loop like that of dropBroadcastT ran 2 more
-- instructions a call in Shaped stretch, summed at the small size, on GHC HEAD
-- 10.1.20260918 (2026-10-14).
{-# INLINE stretchT #-}
stretchT :: [Bool] -> T v a -> T v a
stretchT bs (T ss o v) = T (zipWith (\ b s -> if b then 0 else s) bs ss) o v

-- The view with its outermost strides multiplied by the given numbers, in
-- order, and the rest unchanged.
{-# INLINE strideT #-}
strideT :: [Int] -> T v a -> T v a
strideT ts (T ss o v) = T (go ts ss) o v
  where go (t : ts') (s : ss') = let !x = t * s in x : go ts' ss'
        go _ ss' = ss'

-- The view of rank 1 or more stretched along its outermost dimension, of extent
-- 1, by setting its stride to 0.
{-# INLINE stretchOuterT #-}
stretchOuterT :: T v a -> T v a
stretchOuterT (T ss o v) = T (0 : drop 1 ss) o v

-- Map over the array elements.  A view that skips elements is mapped
-- without its broadcast dimensions, which then repeat the result.
-- Future TODO: a view that skips elements and reads others more than once, as
-- a window over a stride does, is built whole, so f runs once per element of
-- the view instead of once per element read.  The plan is to merge, in the view
-- without its broadcast dimensions, every two axes of one stride, of extents n
-- and k, into one of extent n + k - 1.  That does not change the footprint, the
-- elements that the view reads.  If the merged view reads each of them once,
-- build it with toVectorT, map f over that, and give the result the view's axes
-- at offset 0, each with the stride that its footprint axis has in the new
-- vector.  Otherwise build the view whole, as now.
{-# INLINE mapT #-}
mapT :: (Vector v, VecElem v a, VecElem v b) => ShapeL -> (a -> b) -> T v a -> T v b
mapT sh f t = convertT sh (vMap f) (vMapStrided f) t

-- 'vMapStrided' inlined from GHC's phase 1 on, for the two maps of 'zipWithT',
-- beside its zip.  With 'mapT' there, GHC HEAD 10.1.20261120 (2026-12-28)
-- allocated 0.5 to 2.2% more to compile each module of arrays of one boxing.
-- When this and 'walkT' of Data.Array.Convert were inlined in the last phase,
-- 0, GHC allocated 7% more to compile the specialisation benchmark's rows of
-- Dynamic and Ranked arrays, in its Called Arity analysis.
--
-- Not for a map whose function may be a literal, as that of mapA.  GHC floats
-- the literal to the top level while the walk is still a call, and each
-- element of a boxed result is then a thunk that calls it, which ran 6 more
-- instructions an element in the specialisation benchmark's fmap.  'convertT'
-- must not be inlined so late either: what a Shaped array's static shape
-- determines is then computed at every call, up to 67 instructions a call in
-- the benchmark's conversions.
{-# INLINE [1] vMapStridedLate #-}
vMapStridedLate :: (Vector v, VecElem v a, VecElem v b)
                => (a -> b) -> ShapeL -> T v a -> v b
vMapStridedLate = vMapStrided

-- Convert the vector of an array.  If the view has a range ('readRangeT'),
-- the first given function converts only that part of the vector.  For
-- any other non-empty view, the second one walks the view without its
-- broadcast dimensions.  'mapT' is this with 'vMap' and 'vMapStrided', and the
-- conversions between the boxings of the vector package use it too.  The future
-- TODO at 'mapT' is about every use: a view that skips elements and reads
-- others more than once is built whole here.
{-# INLINE convertT #-}
convertT :: (Vector v, VecElem v a, Vector w, VecElem w b)
         => ShapeL -> (v a -> w b) -> (ShapeL -> T v a -> w b) -> T v a -> T w b
convertT sh g _ t@(T ss o v) | Range lo n <- readRangeT sh t =
  T ss (o - lo) (g (vUnsafeSlice lo n v))
convertT sh _ _ _ | 0 `elem` sh = emptyT sh
convertT sh _ gs t = broadcastT bs $ fromVectorT rsh $ gs rsh r
  where (bs, rsh, r) = dropBroadcastT sh t

-- Zip two arrays with a function.
-- Two of the branches map over one array.  They read the one element of the
-- other array by 'vUnsafeWithElem' before the map, because a map that got a
-- thunk of the read ran four to six times the instructions at Storable and
-- Unboxed elements.  Like the branch for two vectors of one element, they skip
-- an empty view, whose element is outside it.  Each branch returns the empty
-- array directly instead of falling through to the last one, because on a
-- Shaped array each test on the way is a top-level constant entered at every
-- call.  On GHC HEAD 10.1.20261120 (2026-12-16) an empty Shaped zipWithA of one
-- broadcast element ran 5 to 23% fewer instructions with that, but zipWithA and
-- rerank2 of some small arrays up to 15 (0.5%) more.
-- TODO: two views of the same strides that each read every element of one part
-- could zip those parts and keep the strides, as 'convertT' maps a view.  On
-- 60000 Doubles, that pays only if they broadcast, with 1.9 us instead of 550
-- us.  It gains nothing on transpositions and costs 14% on dense arrays.  A
-- guard that allows only parts smaller than the view would complicate this
-- function and slow down every call.
--
-- The strides are computed before the vector is filled, here and in zipWith4T
-- and zipWith5T, but after it in zipWith3T, by 'fromVectorT'.  In the
-- specialisation benchmark, on GHC HEAD 10.1.20261120 (2026-12-29), the zips
-- of two, four and five [3, 3] arrays ran up to 5% more instructions with the
-- strides after the fill, and zipWith3A of large dense Unboxed arrays up to 14%
-- more with them before it.
{-# INLINE zipWithT #-}
zipWithT :: (Vector v, VecElem v a, VecElem v b, VecElem v c) =>
            ShapeL -> (a -> b -> c) -> T v a -> T v b -> T v c
zipWithT sh f t@(T ss _ v) t'@(T _ _ v') =
  case (vLength v, vLength v') of
    (1, 1) | 0 `notElem` sh ->
      -- If both vectors have length 1, then it's a degenerate case and it's
      -- better to operate on the single element directly, unless the view is
      -- empty and the element lies outside it.  Each element is read as in the
      -- (1,_) case, so that the result holds no read of a vector.
      vUnsafeWithElem v 0 $ \ x -> vUnsafeWithElem v' 0 $ \ y ->
        T ss 0 $ vSingleton $ f x y
           | otherwise -> emptyT sh
    (1, _) | 0 `notElem` sh ->
      -- First vector has length 1, so use a map instead.
      vUnsafeWithElem v 0 $ \ x ->
        let g = (x `f`) in convertT sh (vMap g) (vMapStridedLate g) t'
           | otherwise -> emptyT sh
    (_, 1) | 0 `notElem` sh ->
      -- Second vector has length 1, so use a map instead.
      vUnsafeWithElem v' 0 $ \ y ->
        let g = (`f` y) in convertT sh (vMap g) (vMapStridedLate g) t
           | otherwise -> emptyT sh
    (_, _)
      | l <= 0 -> emptyT sh
      | Just cv <- routeSliceT sh l t, Just cv' <- routeSliceT sh l t' ->
          T (snd $ sizeStridesT sh) 0 $ vZipWith f cv cv'
      | otherwise -> T (snd $ sizeStridesT sh) 0 $ vZipWithStrided f sh t t'
  where l = product sh

-- Zip three arrays with a function.
{-# INLINE zipWith3T #-}
zipWith3T :: (Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d) =>
             ShapeL -> (a -> b -> c -> d) -> T v a -> T v b -> T v c -> T v d
zipWith3T sh f (T ss _ v) (T _ _ v') (T _ _ v'') |
  -- If all vectors have length 1, then it's a degenerate case and it's better
  -- to operate on the single element directly, unless the view is empty and
  -- the element lies outside it.
  vLength v == 1, vLength v' == 1, vLength v'' == 1, 0 `notElem` sh =
    vUnsafeWithElem v 0 $ \ x -> vUnsafeWithElem v' 0 $ \ y ->
      vUnsafeWithElem v'' 0 $ \ z -> T ss 0 $ vSingleton $ f x y z
zipWith3T sh f t t' t''
  | l > 0, Just v <- routeSliceT sh l t
  , Just v' <- routeSliceT sh l t'
  , Just v'' <- routeSliceT sh l t'' =
      fromVectorT sh $ vZipWith3 f v v' v''
  | l > 0 = fromVectorT sh $ vZipWith3Strided f sh t t' t''
  | otherwise = emptyT sh
  where l = product sh

-- Zip four arrays with a function.
{-# INLINE zipWith4T #-}
zipWith4T :: (Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d,
              VecElem v e) =>
             ShapeL -> (a -> b -> c -> d -> e)
             -> T v a -> T v b -> T v c -> T v d -> T v e
zipWith4T sh f t t' t'' t'''
  | l > 0, Just v <- routeSliceT sh l t
  , Just v' <- routeSliceT sh l t'
  , Just v'' <- routeSliceT sh l t''
  , Just v''' <- routeSliceT sh l t''' =
      T (snd $ sizeStridesT sh) 0 $ vZipWith4 f v v' v'' v'''
  | l > 0 = T (snd $ sizeStridesT sh) 0 $ vZipWith4Strided f sh t t' t'' t'''
  | otherwise = emptyT sh
  where l = product sh

-- Zip five arrays with a function.
{-# INLINE zipWith5T #-}
zipWith5T :: (Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d,
              VecElem v e, VecElem v f) =>
             ShapeL -> (a -> b -> c -> d -> e -> f)
             -> T v a -> T v b -> T v c -> T v d -> T v e -> T v f
zipWith5T sh f t t' t'' t''' t''''
  | l > 0, Just v <- routeSliceT sh l t
  , Just v' <- routeSliceT sh l t'
  , Just v'' <- routeSliceT sh l t''
  , Just v''' <- routeSliceT sh l t'''
  , Just v'''' <- routeSliceT sh l t'''' =
      T (snd $ sizeStridesT sh) 0 $ vZipWith5 f v v' v'' v''' v''''
  | l > 0 =
      T (snd $ sizeStridesT sh) 0 $ vZipWith5Strided f sh t t' t'' t''' t''''
  | otherwise = emptyT sh
  where l = product sh

-- Do an arbitrary transposition.  The first argument should be
-- a permutation of the dimension, i.e., the numbers [0..r-1] in some order
-- (where r is the rank of the array).
{-# INLINE transposeT #-}
transposeT :: [Int] -> T v a -> T v a
transposeT is (T ss o v) = T (permute is ss) o v

-- INLINE: F1, directly fusing: its list is a build, which fold/build fuses
-- with a consumer's foldr where it is inlined.
--
-- Return all subarrays n dimensions down.  The shape argument should be a
-- prefix of the array shape.  They are in row-major order, in one 'build'
-- walked by 'offsetsT', so that a consumer that folds the list fuses with the
-- walk.  If an outer dimension is empty, there are none.
--
-- The bang on the inner strides forces them once, before the walk.  Without
-- it, rerank2 of [400, 500] arrays allocated 40 more bytes a subarray, on GHC
-- HEAD 10.1.20261120 (2027-01-01).
{-# INLINE subArraysT #-}
subArraysT :: ShapeL -> T v a -> [T v a]
subArraysT sh (T ts o v) = build $ \ cons nil ->
  if 0 `elem` sh then nil
  else case outerAxesT [] sh ts of
    (axes, !its) ->
      outerOffsetsT axes o (\ p rest -> cons (T its p v) rest) nil

-- The axes of the outer dimensions of a view, innermost first, and the strides
-- of its other dimensions.  The arguments are the axes already taken, the
-- extents of the outer dimensions and all the strides.  One walk does both.
-- With reverse, zipWith and splitAt instead, rerank of [3, 3] arrays ran 4 to
-- 10% more instructions a call and allocated 80 more bytes, on GHC HEAD
-- 10.1.20261120 (2027-01-01).
outerAxesT :: [Axis] -> ShapeL -> [Int] -> ([Axis], [Int])
outerAxesT axes (d : ds) (t : ts) = outerAxesT (Axis t d : axes) ds ts
outerAxesT axes _ ts = (axes, ts)

-- The only subarray n dimensions down of an array whose outer n dimensions all
-- have extent 1.  'subArraysT' would return it too, but by a walk that builds
-- the axes, their reverse and a lazy list.  Callers bind it with a bang.  Bound
-- lazily, it leaves the caller lazy in the array, and the caller's worker then
-- takes the array boxed and takes it apart in its other branch.
{-# INLINE oneSubArrayT #-}
oneSubArrayT :: Int -> T v a -> T v a
oneSubArrayT n (T ts o v) = T (drop n ts) o v

-- Reverse the given dimensions.
{-# INLINE reverseT #-}
reverseT :: [Int] -> ShapeL -> T v a -> T v a
reverseT rs sh (T ats ao v) = T rts ro v
  where (ro, rts) = rev 0 sh ats
        -- The second bang, which -Wredundant-bang-patterns reports, keeps
        -- the two equations in one match group, as at 'absAxesAndStartT'.
        rev !_ [] [] = (ao, [])
        rev !r (m:ms) (t:ts) = case rev (r+1) ms ts of
          (!o, ts') | r `elem` rs -> let !o' = o + (m-1)*t; !t' = -t
                                     in  (o', t' : ts')
                    | otherwise   -> (o, t : ts')
        rev _ _ _ =
          error "checkedT: violated contract: not one stride per dimension"

-- Reduction of all array elements, in row-major order, which the function may
-- need.  If 'toVectorListT' would have to fill the view into one vector, its
-- elements are folded directly, by a loop chosen by its rows.  The figures
-- below compare the instructions of a call with those of 'elemsT' at every such
-- view, on GHC HEAD 10.1.20261120 (2026-12-27), over rows of 2 to 400 Doubles.
--
-- A long row ('longRowT') is folded by a separate function, out of line.  A
-- loop inside the walk of the rows has the state of that walk live too, and a
-- call of a function that GHC does not know saves it at every element.  Out of
-- line, such a function gains 6 to 14%, and a known one up to 8% at a boxed
-- vector.  At evaluated elements a known function gains nothing and pays about
-- 15 instructions a row for the call, up to 7% at rows of 32.  'row' therefore
-- takes the function as an argument and leaves the choice to GHC.  GHC counts
-- the body as smaller for a known argument, inlines it there, and calls it
-- for an unknown one.  Without the pragma it inlined both.  If GHC chooses
-- otherwise, as it may in deeply nested code, the result is the same and one of
-- these gains is lost.
--
-- A slice and long runs are folded in the same way, at a boxed vector as rows
-- of stride 1 and at another by 'run', which like 'row' is inlined only at a
-- known function.  As rows of stride 1, runs of Unboxed Ints ran up to 16%
-- more instructions with a known function.  With an unknown one, runs of 500
-- elements run 7 to 9% fewer by 'run' and 'longRow' than folded in the walk
-- of the runs.  One boxed slice of 16 elements or more gains up to a third by
-- 'longRow' with a known function, and pays 19 instructions a call with an
-- unknown one (2026-12-28).  'longRow' runs to the offset at which the row
-- ends, so it needs a test for a row of stride 0.
--
-- 'elemsT' folds short rows under one outer axis.  Under more, a function out
-- of line folds each block of them, and the odometer has one level less to step
-- and to allocate, which saves 23% on the specialisation benchmark's large
-- windows of rows of two.  With that loop inside the walk of the blocks, a
-- known function on boxed elements ran up to 23% more.
--
-- 'rows' and 'blocks' are called only in tail position, as join points, and
-- 'longRow' and 'block' are bound inside them.  Bound beside @e@, those were
-- allocated on the other routes too, 4 to 8 instructions a call on small
-- arrays.  The arguments of the functions are in the order measured best, which
-- ends with arguments that no element changes.  With the stride moved to the
-- end too, 'row' gained 6.8% instead of 8.6%.
--
-- The element of the result is evaluated with the array.  A boxed array would
-- otherwise hold the unevaluated fold, and with it the vector of the array
-- reduced.  At a boxed vector ('vLazyElems') the fold is evaluated first,
-- through 'lazy'.  With only @scalarT $!@, GHC makes the array in the exit of
-- the fold's loops, which then take the accumulator boxed, with up to twice
-- the instructions and 16 bytes an element.  At any other vector the fold
-- goes without 'lazy', with which it ran up to 1.8 times the instructions at
-- Storable and Unboxed elements (GHC HEAD 10.1.20261120, 2026-12-24).
--
-- The constructor of the array is applied in each case.  If z is a constant,
-- GHC then makes the array for no elements once, as a constant.
{-# INLINE reduceT #-}
reduceT :: forall v a r. (Vector v, VecElem v a) =>
           (T v a -> r) -> ShapeL -> (a -> a -> a) -> a -> T v a -> r
reduceT array sh f !z a@(T _ _ v)
  | l == 0 = array (scalarT z)
  | otherwise = array $ scalarT $! (if vLazyElems v then lazy e else e)
  where !l = product sh
        e = case routeT sh l a of
          RFill (Axes t n (InnerFirst outer)) ao _ ->
            case outer of
              [] | vLazyElems v -> rows t n [] ao
                 | otherwise -> row z t n ao v f
              [axis]
                | not (longRowT n) ->
                  foldl' f z (build $ \cons nil ->
                    elemsT (Axes t n (InnerFirst [axis])) ao v cons nil)
                | not (vLazyElems v), Axis s d <- axis ->
                  let rowsIn !j !o !acc
                        | j > (0 :: Int) =
                            rowsIn (j - 1) (o + s) (row acc t n o v f)
                        | otherwise = acc
                  in  rowsIn d ao z
              axis@(Axis s d) : above
                | longRowT n, vLazyElems v -> rows t n outer ao
                | longRowT n ->
                  offsetsT axis above ao
                           (\o k !acc -> k (row acc t n o v f)) id z
                | otherwise ->
                  let {-# NOINLINE blocks #-}
                      blocks :: Int -> a
                      blocks !start =
                        outerOffsetsT above start
                          (\o k !acc -> k (block acc o d t v s n)) id z
                      {-# NOINLINE block #-}
                      block :: a -> Int -> Int -> Int -> v a -> Int -> Int -> a
                      block !acc0 !start !d' !t' !v' !s' !n' =
                        next d' start acc0
                        where
                          next !j !o0 !acc
                            | j > (0 :: Int) = go n' o0 acc
                            | otherwise = acc
                            where
                              go !i !o !x
                                | i > 0 = vUnsafeWithElem v' o
                                            (go (i - 1) (o + t') . f x)
                                | otherwise = next (j - 1) (o0 + s') x
                  in  blocks ao
          RSlice o n
            | not (vLazyElems v) -> run z n o v f
            | n >= 16 -> rows 1 n [] o
            | otherwise -> slices (RSlice o n)
          RRuns axes@(Axes _ n (InnerFirst outer)) o l'
            | not (longRowT n) -> slices (RRuns axes o l')
            | vLazyElems v -> rows 1 n outer o
            | otherwise ->
              outerOffsetsT outer o (\p k !acc -> k (run acc n p v f)) id z
        {-# INLINE slices #-}
        slices :: Route -> a
        slices route =
          routeSlicesT v route (\u k !acc -> k (vFold f acc u)) id z
        {-# INLINABLE row #-}
        row :: a -> Int -> Int -> Int -> v a -> (a -> a -> a) -> a
        row !acc !t !n !start !v' g = go n start acc
          where
            go !i !o !x
              | i > 0 = vUnsafeWithElem v' o (go (i - 1) (o + t) . g x)
              | otherwise = x
        {-# INLINABLE run #-}
        run :: a -> Int -> Int -> v a -> (a -> a -> a) -> a
        run !acc !n !start !v' g = go start acc
          where
            !end = start + n
            go !o !x
              | o < end = vUnsafeWithElem v' o (go (o + 1) . g x)
              | otherwise = x
        rows :: Int -> Int -> [Axis] -> Int -> a
        rows !t !n outer !start =
          outerOffsetsT outer start (\o k !acc -> k (longRow acc t n o v)) id z
          where
            {-# NOINLINE longRow #-}
            longRow :: a -> Int -> Int -> Int -> v a -> a
            longRow !acc !t' !n' !start' !v'
              | t' == 0 = row acc t' n' start' v' f
              | otherwise = go start' acc
              where
                !end = start' + n' * t'
                go !o !x
                  | o /= end = vUnsafeWithElem v' o (go (o + t') . f x)
                  | otherwise = x

-- Right fold via toListT.  If f is strict in its second argument, as (+) is,
-- the stack grows by a frame an element on an 'RSlice' and on an 'RFill' with
-- no outer axis.  On 'RRuns' and on an 'RFill' with outer axes, the last runs
-- and rows are folded first, so the stack grows by a frame a run or a row plus
-- a frame for each element of one.  On GHC HEAD 10.1.20261120 (2026-12-20),
-- foldr (+) 0 of [400, 500] Storable Doubles allocated 16.5 bytes an element on
-- a dense view and 0.08 on a view of runs and on a transposed one.  Since foldr
-- f z (xs ++ ys) == foldr f (foldr f z ys) xs, the slice and the one row could
-- be cut into blocks and the last block folded first, which would bound the
-- stack as on 'RRuns'.  That is left out to limit complication, until the depth
-- becomes a bottleneck for anybody.
{-# INLINE foldrT #-}
foldrT
  :: (Vector v, VecElem v a) => ShapeL -> (a -> b -> b) -> b -> T v a -> b
foldrT sh f z a = foldr f z (toListT sh a)

-- Traversal via toListT/fromListT.
{-# INLINE traverseT #-}
traverseT
  :: (Vector v, VecElem v a, VecElem v b, Applicative f)
  => ShapeL -> (a -> f b) -> T v a -> f (T v b)
traverseT sh f a = fmap (fromListT sh) (traverse f (toListT sh a))

-- Fast check if all elements are equal, agreeing with allSame.  If there are
-- two or more elements, the first is compared with all of them, including
-- itself.  That gives allSame's result as long as an element unequal to itself,
-- such as NaN, is unequal to all others.
{-# INLINABLE allSameT #-}
allSameT :: (Vector v, VecElem v a, Eq a) => ShapeL -> T v a -> Bool
allSameT sh t@(T _ ao v)
  -- A broadcast compares its element with itself, as allSame of its list does,
  -- which is False for a NaN.  The fold gives the same result more slowly:
  -- without this arm, on GHC HEAD 10.1.20261120 (2026-12-28), allSameA of a
  -- scalar broadcast to [3, 3] ran 641 instructions a call instead of 539.
  | vLength v == 1 = product sh <= 1 || vUnsafeWithElem v 0 (\ x -> x == x)
  -- One element is not compared and so not evaluated.
  | all (== 1) sh = True
  | otherwise = case cellAxesT sh t of
      (Axes _ 0 _, _) -> True
      -- The element compared with all is the one at index zero, which is at the
      -- offset.  If elements are stored unevaluated, only == evaluates them,
      -- and each function of the fold compares the element with itself before
      -- it loops over the elements.  The element is then evaluated before that
      -- loop, and the result is the same, because an element unequal to itself
      -- makes it False.  Without that, on GHC HEAD 10.1.20261120 (2026-12-15),
      -- allSameA of [400, 500] equal boxed Doubles ran 20 instructions an
      -- element instead of 15, and on a view of runs 24 instead of 14.
      --
      -- At the other vectors each function of the fold reads that element
      -- again.  When it was passed to them, Unboxed Bools ran up to 3 times the
      -- instructions, because its tag was read from the heap at every element.
      -- Reading it again at boxed vectors cost Doubles and Int16s up to 8 and
      -- 10% more and saved rows of Bools 4%.  These figures are on the same
      -- compiler (2026-12-28).
      cells
        | vLazyElems v -> vUnsafeWithElem v ao $ \ x ->
            foldCellsT (&&) vAll True (\ _ y k -> y == y && k y) (==) x v cells
        | otherwise ->
          foldCellsT (&&) vAll True vUnsafeWithElem (==) ao v cells

newtype Rect = Rect { unRect :: [String] }  -- A rectangle of text

{-# INLINE toRect #-}
toRect :: String -> Rect
toRect = Rect . lines

{-# INLINE fromRect #-}
fromRect :: Rect -> String
fromRect (Rect ls) = unlines ls

-- Make each Rect be of size h * w.  Its lines are padded on the right to one
-- width and only then on the left, so that they stay aligned with one another.
rectPad :: Int -> Int -> Rect -> Rect
rectPad h w r@(Rect ls) = Rect $ map padL ls ++ replicate (h - length ls) mt
  where mt = replicate w ' '
        wr = rectWidth r
        padL s = replicate (w - wr) ' ' ++ s ++ replicate (wr - length s) ' '

-- Horizontal catenation.  Assumes input rectangle are padded.
-- Adds empty space between Rects.
hcatRect :: Rect -> Rect -> Rect
hcatRect (Rect xs) (Rect ys) = Rect $ zipWith (\ x y -> x ++ " " ++ y) xs ys

-- Vertical catenation.  Assumes input rectangle are padded.
-- Adds no space between Rects.
{-# INLINE vcatRect #-}
vcatRect :: Rect -> Rect -> Rect
vcatRect (Rect xs) (Rect ys) = Rect $ xs ++ ys

{-# INLINE rectHeight #-}
rectHeight :: Rect -> Int
rectHeight = length . unRect

-- Widest line
rectWidth :: Rect -> Int
rectWidth = maximum . (0:) . map length . unRect

-- Pretty-print an array as its elements in rows according to its shape, which
-- is not shown: arrays of shapes [3] and [1,3] print alike.  An array with no
-- elements has no rows, so every such array prints as the same empty box, or
-- below prettyNormal as nothing, which is "()" at a precedence above 10.
{-# INLINABLE ppT #-}
ppT
  :: (Vector v, VecElem v a, Pretty a)
  => PrettyLevel -> Rational -> ShapeL -> T v a -> Doc
ppT l p sh = maybeParens (p > 10) . vcat . map text . unRect . box boxMode
  . ppT_ (prettyShowL l) sh
  where boxMode | l >= prettyNormal = BoxMode True True True
                | otherwise = prettyBoxMode

{-# INLINE ppT_ #-}
ppT_
  :: (Vector v, VecElem v a)
  => (a -> String) -> ShapeL -> T v a -> Rect
ppT_ show_ sh t = showsT sh t'
  where ss = map (toRect . show_) $ toListT sh t
        maxH = maximum $ map rectHeight ss
        maxW = maximum $ map rectWidth ss
        ss' = map (rectPad maxH maxW) ss
        t' :: T [] Rect
        t' = fromVectorT sh ss'

-- In linear time: the subarrays are split off one list and joined by a right
-- fold.  Reading each through 'indexT' would walk the list from its head.
showsT :: [Int] -> T [] Rect -> Rect
showsT s      _ | 0 `elem` s = Rect []  -- no elements, no rows
showsT []     t = unScalarT t
showsT s@(n:ns) t = foldr1 (if null ns then hcatRect else vcat') rs
  where vcat' x y = vcatRect x (vcatRect spc y)
        spc = Rect $ replicate (length ns - 1)
                               (replicate (rectWidth (head rs)) ' ')
        rs = map (showsT ns . fromVectorT ns) $ take n $
             unfoldr (Just . splitAt (product ns)) (toListT s t)

data BoxMode = BoxMode { _bmBars, _bmUnicode, _bmHeader :: Bool }

{-# INLINE prettyBoxMode #-}
prettyBoxMode :: BoxMode
prettyBoxMode = BoxMode False False False

-- Possibly draw a box around a (padded) rectangle.
box :: BoxMode -> Rect -> Rect
box BoxMode{..} (Rect ls) =
  let bar | _bmUnicode = '\x2502'
          | otherwise = '|'
      dash | _bmUnicode = '\x2500'
           | otherwise = '-'
      ls' | _bmBars = map (\ l -> if null l then l else [bar] ++ l ++ [bar]) ls
          | otherwise = ls
      h = replicate (rectWidth (Rect ls)) dash
      t | _bmUnicode = "\x250c" ++ h ++ "\x2510"
        | otherwise = "+" ++ h ++ "+"
      b | _bmUnicode = "\x2514" ++ h ++ "\x2518"
        | otherwise = t
      ls'' | _bmHeader = [t] ++ ls' ++ [b]
           | otherwise = ls'
  in  Rect ls''

zipWithLong2 :: (a -> b -> b) -> [a] -> [b] -> [b]
zipWithLong2 f (a:as) (b:bs) = f a b : zipWithLong2 f as bs
zipWithLong2 _     _     bs  = bs

-- Only the padded array, without its shape.  A shape returned beside it and
-- forced for a caller's checks built the array before them.
{-# INLINE padT #-}
padT :: forall v a . (Vector v, VecElem v a)
     => a -> [(Int, Int)] -> ShapeL -> T v a -> T v a
padT v aps ash at
  | all (== (0, 0)) aps = at  -- no padding: the array itself
  | otherwise =
      padCopyT v aps (zipWithLong2 (\ (l, h) s -> l + s + h) aps ash) ash at

-- padT past its test for no padding.  pad of the generic modules makes that
-- test before it calls this, so the padding list is not empty here.  This also
-- takes the padded shape, which pad has computed for its checks.  With the test
-- only in padT, inlined into pad, the test became a loop over the padding,
-- run at every call (https://gitlab.haskell.org/ghc/ghc/-/work_items/28016),
-- while a test of a constant padding in pad is a constant.  pad of no padding
-- then ran 27 to 105 more instructions a call, up to 20.7%, on GHC HEAD
-- 10.1.20261019 (2026-10-22), although summed boxed Shaped pad.outer allocated
-- 32 fewer bytes a call, because its result was returned unboxed.
{-# INLINE padCopyT #-}
padCopyT :: forall v a . (Vector v, VecElem v a)
         => a -> [(Int, Int)] -> ShapeL -> ShapeL -> T v a -> T v a
padCopyT v aps sh' ash at =
  fromVectorT sh' $ vConcatPadN len v $ pad' aps ash st at
  where pad' :: [(Int, Int)] -> ShapeL -> [Int] -> T v a
             -> [Either Int (ShapeL, T v a)]
        -- The block of the last padded dimension is one view, which vConcatPadN
        -- writes into its place in the result.  Recursing into it made each
        -- core a subarray of that dimension, a scalar if the innermost
        -- dimension is padded, and so took a slice and an indexT per element.
        -- On views of about 200000 Doubles with the innermost dimension padded,
        -- one block, at that time as the list of toVectorListT, took 0.01 to
        -- 0.32 of the time.  The block is not a vector filled by toVectorT,
        -- because vConcatPadN would copy that again.  An empty padding list,
        -- which no caller passes, has no equation here or in padS, because here
        -- that would be one more copy of the code that writes a view.
        pad' [(l,h)] (s:sh) (!n:_) t =
          [Left (n*l), Right (s:sh, t), Left (n*h)]
        -- These indices are walked even if the result is empty, so a huge
        -- extent there keeps pad from returning in reasonable time.  Three ways
        -- to test for that were tried: len first, no parts if len is 0, and no
        -- index if the inside is empty.  Each cost pads of arrays with elements
        -- up to 4.2% to 5.1% more instructions on GHC HEAD 10.1.20261120
        -- (2026-12-23).
        pad' ((l,h):ps) (s:sh) (!n:ns) t =
          Left (n*l) : concatMap (parts ps sh ns t) [0..s-1]
            ++ [Left (n*h)]
        pad' _ _ _ _ = badPadding aps ash
        -- The parts of core i of an outer padded dimension of t.  If one padded
        -- dimension is left, the parts are written out, so that the loop that
        -- vConcatPadN makes of them takes them without a list.  This stands in
        -- for the SpecConstr that -O1 leaves off.
        {-# INLINE parts #-}
        parts :: [(Int, Int)] -> ShapeL -> [Int] -> T v a -> Int
              -> [Either Int (ShapeL, T v a)]
        parts [(l,h)] (s:sh) (!n:_) t =
          \ i -> [Left (n*l), Right (s:sh, indexT t i), Left (n*h)]
        parts ps sh ns t = padS ps sh ns . indexT t
        -- Like parts, for padS, whose list of parts is built.  The core is
        -- evaluated first, because each part would otherwise hold a thunk of
        -- it.  In pad' too, that cost small Dynamic and Ranked pad 5 to 6%
        -- more instructions, all of them spills, on GHC HEAD 10.1.20261120
        -- (2026-12-28).
        {-# INLINE partsS #-}
        partsS :: [(Int, Int)] -> ShapeL -> [Int] -> T v a
               -> [Either Int (ShapeL, T v a)]
        partsS [(l,h)] (s:sh) (!n:_) =
          \ !t -> [Left (n*l), Right (s:sh, t), Left (n*h)]
        partsS ps sh ns = padS ps sh ns
        -- pad' strict in the subarray, so that the recursion passes the T's
        -- fields instead of the T.  pad' stays lazy in its array, because a
        -- strict one would take the array apart and build it again.  There is
        -- no equation for one padded dimension, because parts and partsS handle
        -- the last one.
        padS :: [(Int, Int)] -> ShapeL -> [Int] -> T v a
             -> [Either Int (ShapeL, T v a)]
        padS ((l,h):ps) (s:sh) (!n:ns) !t =
          Left (n*l) : concatMap (partsS ps sh ns . indexT t) [0..s-1]
            ++ [Left (n*h)]
        padS _ _ _ _ = badPadding aps ash
        (len, st) = sizeStridesT sh'

-- The failure of padCopyT, at the top level.  One local binding for it, shared
-- by pad' and padS, cost Shaped pad 96 bytes a call at [3, 3] and 0.06 to 0.07
-- an element at [400, 500] on GHC HEAD 10.1.20261019 (2026-10-21).
{-# NOINLINE badPadding #-}
badPadding :: [(Int, Int)] -> ShapeL -> a
badPadding aps ash = error $
  "padCopyT: violated contract: padding list empty or past the rank "
    ++ show (length aps, length ash)

-- The view of the first given shape and the given strides, reshaped from a view
-- of the second given shape, which has the same size.  It shares the vector
-- if that has one element, if 'simpleReshape' succeeds or if the view is one
-- slice, and copies otherwise.
{-# INLINE reshapeT #-}
reshapeT :: (Vector v, VecElem v a)
         => ShapeL -> [Int] -> ShapeL -> T v a -> T v a
reshapeT sh st sh' t@(T ost oo v)
  | vLength v == 1 = T (zeroStridesT sh) 0 v  -- a singleton vector
  | Just nst <- simpleReshape ost sh' sh = T nst oo v
  | otherwise = T st 0 $ toVectorT sh' t

-- Check if a reshape is just adding/removing some dimensions of
-- size 1, in which case it can be done by just manipulating
-- the strides.  Given the old strides, the old shapes, and the
-- new shape it will return the possible new strides, 0 for each
-- new dimension of size 1.
simpleReshape :: [Int] -> ShapeL -> ShapeL -> Maybe [Int]
simpleReshape (_:osts) (1:os) ns = simpleReshape osts os ns
simpleReshape osts os (1:ns) = (0 :) <$> simpleReshape osts os ns
simpleReshape (st:osts) (o:os) (n:ns)
  | o == n = (st :) <$> simpleReshape osts os ns
simpleReshape _ [] [] = Just []
simpleReshape _ _ _ = Nothing

-- f applied n times, with each result forced.
{-# INLINE applyN #-}
applyN :: Int -> (b -> b) -> b -> b
applyN n f = go n
  where go !j !x | j <= 0 = x
                 | otherwise = go (j - 1) (f x)

-- Whether a run of a view of runs is folded out of line in the order-free
-- reductions, by a local NOINLINE function: @foldSlice@ in 'foldNumT',
-- @foldRun@ in 'extremumT' and @slice@ in 'foldCellsT'.  In 'foldNumT' it also
-- decides for a view that is one slice of its vector but not all of it, while
-- 'foldCellsT' folds such a view by @slice@ at any length.
--
-- Inline, the element loop of a boxed run shares registers with the walk of
-- the runs and spills.  Out of line, on GHC HEAD 10.1.20261120 (2026-12-17),
-- as for all figures here, sumA and productA of large boxed views of runs ran
-- 8.7 to 8.9% fewer instructions a call, anyA 7.9 to 8.0%, allA 7.3 to 7.4% and
-- allSameA 14%.  A Storable or Unboxed run loses out of line, by 0.5% at long
-- runs and by 46 instructions a call at [3, 3] in a separate test program, so
-- 'vLazyElems' is tested.  Short runs stay inline, because a call a run cost
-- small boxed views of runs 4 to 8% more instructions.  The test costs them two
-- instructions a call.  A fold that stops in its first run pays for the call:
-- allSameA of a view of seven windows ran 15 more instructions.
--
-- The local function captures no vector, so that it floats to the top level
-- specialised and allocates nothing.  One that captured the vector was a
-- closure allocated at each call, and boxed sumA of a view of runs allocated
-- 280 bytes a call instead of 256.  Its signature names the @v@ and @a@ of the
-- enclosing function, because this module is Haskell2010, where a generalised
-- local function abstracts over the dictionaries and floats out unspecialised.
{-# INLINE runOutOfLineT #-}
runOutOfLineT :: Vector v => v a -> Int -> Bool
runOutOfLineT v n = vLazyElems v && longRowT n

-- Whether a run or a row is long enough for a call of a function that folds it
-- to pay.  On GHC HEAD 10.1.20261120 (2026-12-27), at boxed Doubles, a call a
-- row cost reduce of a function GHC knows up to 1.5% at rows of 24 elements and
-- gained at every length measured from 32 to 400.  A call a run gained from 24
-- up in sumA, productA, anyA, allA and allSameA.
{-# INLINE longRowT #-}
longRowT :: Int -> Bool
longRowT n = n >= 32

-- Note: assumes + is commutative&associative.  A strict left fold from 0 over
-- the parts, like 'sum' of their list: the sum of each slice, and on 'RFill'
-- each element.  A broadcast can repeat a run in a row, by an axis of stride 0
-- that the merge leaves just outside the run.  Such a run is summed once and
-- its sum added once a copy, with the same additions in the same order as a
-- walk of every copy.
--
-- The size of the array is an argument, for the reason given at 'sizedListT'.
--
-- 'foldNumT' matches that case in a separate arm, and each other route in an
-- arm with the fold inlined.  With a function that returned the copies beside
-- the route, sumA and productA allocated 24 to 64 more bytes a call on small
-- arrays, on GHC HEAD 10.1.20261019 (2026-10-21).  With the other routes in
-- one default arm, that compiler gave them the same Core (2026-10-24).  But on
-- GHC 9.12.4 they then built the route, 24 to 64 bytes a call at every size,
-- and ran 12 to 32 more instructions a call on small arrays and, on the dense,
-- reversed and strided views, 2 more an element at boxed [400, 500].
{-# INLINE sumT #-}
sumT :: (Vector v, VecElem v a, Num a) => ShapeL -> Int -> T v a -> a
sumT = foldNumT (+) vSum 0

-- Note: assumes * is commutative&associative.  Folded as 'sumT' folds.
{-# INLINE productT #-}
productT :: (Vector v, VecElem v a, Num a) => ShapeL -> Int -> T v a -> a
productT = foldNumT (*) vProduct 1

-- The fold of 'sumT' and 'productT', given the function, its reduction of a
-- vector and its result for no elements.
{-# INLINE foldNumT #-}
foldNumT :: forall v a. (Vector v, VecElem v a) =>
            (a -> a -> a) -> (v a -> a) -> a -> ShapeL -> Int -> T v a -> a
foldNumT op vop z sh !l t@(T _ _ v)
  | l == 0 = z
  | otherwise = case unorderedRouteT sh l t of
      RRuns (Axes 1 m (InnerFirst (Axis 0 n : outer))) o _ ->
        runSlicesT (Axes 1 m (InnerFirst outer)) o v
          (\ s k !acc -> let !y = vop s in k (applyN n (`op` y) acc)) id z
      RRuns axes@(Axes _ n _) o _
        | runOutOfLineT v n ->
          runSlicesT axes o v (\ s k !acc -> k (foldSlice acc s)) id z
        | otherwise ->
          runSlicesT axes o v (\ s k !acc -> k (acc `op` vop s)) id z
      RSlice o l'
        -- A slice has a separate arm, as in 'routeSlicesT'.  Inline, the
        -- loop over a boxed slice of 32 to 150 elements ran 5 to 13% more
        -- instructions than out of line, and that of productA over one of
        -- Word8s up to 25% more (GHC HEAD 10.1.20261120, 2026-12-28).
        --
        -- Only a boxed vector has an arm for the whole of it.  Without that
        -- arm, the walk of the runs in Dynamic and Ranked sumA had a larger
        -- stack frame, and small boxed views of short runs ran up to 1.7% more
        -- instructions.  At other vectors the test cost up to 9 instructions a
        -- call (GHC HEAD 10.1.20261120, 2027-01-01).
        | vLazyElems v, o == 0 && vLength v == l' -> vop v
        | runOutOfLineT v l' -> foldSlice z (vUnsafeSlice o l' v)
        | otherwise -> vop (vUnsafeSlice o l' v)
      RFill axes o _ ->
        positionsT axes o
                   (\ p k !acc -> vUnsafeWithElem v p (\ x -> k (acc `op` x)))
                   id z
  where
        -- Out of line, for the reason given at 'runOutOfLineT'.
        {-# NOINLINE foldSlice #-}
        foldSlice :: a -> v a -> a
        foldSlice !acc s = acc `op` vop s

-- Note: assumes max is commutative&associative.  A view that is not one slice
-- is folded by max from its first element, which starts the accumulator, a
-- view of runs run by run by 'vFold' and any other element by element.  A view
-- that is one slice is folded by 'vMaximum', because on a dense array of boxed
-- Doubles the fold for runs ran 12% more instructions.
--
-- The fold has no flag for whether an element has been taken, because -O1
-- leaves off the SpecConstr that would remove it.  On GHC HEAD 10.1.20261019
-- (2026-10-24) the flag cost the specialisation benchmark's maximumA and
-- minimumA of a scaled view 27 to 30 instructions an element at Storable and
-- Unboxed [400, 500] and 10 to 11 at boxed.  With -fspec-constr it cost none at
-- Storable and Unboxed [400, 500] and 18 to 20 a call at [3, 3], and saved 1 an
-- element at boxed.
--
-- Two forms were not kept for views of runs, on GHC HEAD 10.1.20261120
-- (2026-12-19).  Folding each run's 'vMaximum' under that flag took 1.1 to 1.7
-- times the time at 500 runs of 2 Doubles lying 400 apart.  For Storable and
-- Unboxed runs of 2 to 4, walking the elements along the outer axis took 0.6 to
-- 1.1 times the time there but 1.1 to 2.1 times at 20000 runs, past the cache,
-- where it loads each line again for every element of a run.  With such a walk,
-- anyA took 13 to 17 times as long to find the second element of 500 runs.
{-# INLINE maximumT #-}
maximumT :: (Vector v, VecElem v a, Ord a) => ShapeL -> T v a -> a
maximumT sh t = extremumT "maximumT" max vMaximum sh t

-- Note: assumes min is commutative&associative.  Folded as 'maximumT' folds.
{-# INLINE minimumT #-}
minimumT :: (Vector v, VecElem v a, Ord a) => ShapeL -> T v a -> a
minimumT sh t = extremumT "minimumT" min vMinimum sh t

-- The fold of 'maximumT' and 'minimumT', given the function, its reduction
-- of a vector and the name for the error.  The first element starts the
-- fold, which continues from the second.  The first is not compared with
-- itself, because that can fail where comparing it with the others does
-- not, as max of the pair (1, undefined) and itself does.  An element that
-- 'cellAxesT' leaves to be read again is still compared with itself.  The start
-- is read forced, because Storable's read is a thunk that holds the vector
-- (https://github.com/haskell/vector/issues/570).
--
-- A slice is reduced as a slice even if it is the whole vector.  A test for
-- that cost 4 to 9 instructions a call, on GHC HEAD 10.1.20261120 (2027-01-01).
--
-- Each long boxed run is folded out of line, as 'runOutOfLineT' says.
-- Inline, maximumA and minimumA of large boxed views of runs ran 7 to
-- 8% more instructions.  Long boxed runs have a separate walk.  With
-- the choice made in one walk for all runs, GHC no longer returned the
-- result unboxed, and maximumA of large boxed slices ran 1.4 times the
-- instructions, because their loop then checked the heap at every element
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/25642).  The figures are on
-- GHC HEAD 10.1.20261120 (2026-12-30).
{-# INLINE extremumT #-}
extremumT :: forall v a. (Vector v, VecElem v a) =>
             String -> (a -> a -> a) -> (v a -> a) -> ShapeL -> T v a -> a
extremumT name op vop sh t@(T _ _ v) = case cellAxesT sh t of
  (Axes _ 0 _, _) -> error $ name ++ ": violated contract: empty view"
  (Axes 1 n (InnerFirst []), o) -> vop (vUnsafeSlice o n v)
  (axes@(Axes 1 n _), o)
    | runOutOfLineT v n ->
      foldRows1T (\ !i !p !acc k ->
                    let !r = foldRun acc (vUnsafeSlice p i v) in k (p + i) r)
                 axes o (vUnsafeIndex v o)
    | otherwise ->
      foldRows1T (\ !i !p !acc k ->
                    let !r = vFold op acc (vUnsafeSlice p i v) in k (p + i) r)
                 axes o (vUnsafeIndex v o)
  (axes@(Axes st _ _), o) ->
    foldRows1T (\ i0 p0 acc0 k ->
                  let go !i !p !acc
                        | i > 0 = vUnsafeWithElem v p $ \ x ->
                            go (i - 1) (p + st) (op acc x)
                        | otherwise = k p acc
                  in  go i0 p0 acc0)
               axes o (vUnsafeIndex v o)
  where -- Out of line, for the reasons given at 'runOutOfLineT'.
        {-# NOINLINE foldRun #-}
        foldRun :: a -> v a -> a
        foldRun !acc s = vFold op acc s

-- The fold of a non-empty canonical view row by row after its first element,
-- which starts the accumulator.  The row function folds a count of elements
-- from an offset into the accumulator and passes on the offset at which it
-- ends.  The first row, without the first element, is folded before the loop,
-- so that all rows of the loop have one length.  Under one outer axis the
-- start of the next row is computed from the start of the last one, by one
-- addition.  Computing it from the end takes two, and on GHC HEAD 10.1.20261120
-- (2026-12-27) ran runs of 2 elements with 7 to 8% more instructions.  Under
-- more outer axes it is computed from the end, because from the start a large
-- boxed view of rank 3 ran 18% more.
--
-- The stride between the rows under one outer axis is an argument of their
-- loop, though no row changes it.  Captured, it cost maximumA of 40 boxed runs
-- of 2 Int16s 1.6% more instructions (GHC HEAD 10.1.20261120, 2026-12-28).
--
-- INLINE [0] instead of INLINE, so that the simplifier meets only a call before
-- the last phase.  With INLINE it simplified the walk in each of its runs, and
-- GHC allocated 1 to 2% more to compile this module, DynamicG and ShapedG.
{-# INLINE [0] foldRows1T #-}
foldRows1T :: (Int -> Int -> a -> (Int -> a -> a) -> a)
           -> Axes -> Int -> a -> a
foldRows1T row (Axes t n (InnerFirst outerAxes)) !start !x0 =
  case outerAxes of
    [] -> rowsUnder 0 1
    [axis] | Axis so d <- axis -> rowsUnder so d
    axis : above | Axis so d <- axis ->
      let !skip = so - n * t
          rows !j !p0 outer !acc0 = row n p0 acc0 (after j outer)
          after !j outer !p !acc
            | j > 1 = rows (j - 1) (p + skip) outer acc
            | otherwise = case stepOdometer outer of
                OdoDone -> acc
                next@(OdoLevel oNext _ _ _) -> rows d oNext next acc
      in  row (n - 1) (start + t) x0 (after d (odometerT start above))
  where
    rowsUnder !so !d =
      let rows !s !j !p !acc0
            | j > (1 :: Int) = row n p acc0 $ \ _ acc ->
                rows s (j - 1) (p + s) acc
            | otherwise = acc0
      in  row (n - 1) (start + t) x0 $ \ _ acc -> rows so d (start + so) acc

-- The fold of 'anyT', 'allT' and 'allSameT' over the axes of 'cellAxesT', which
-- stops at the first element that decides.  The arguments are || or &&, its
-- fold of a slice, vAny or vAll, and the result for no elements.  An element is
-- tested by @test@ against what @with@ makes of the vector and @e@.
--
-- The loops are in three functions out of line.  @slice@ folds a view of
-- one slice and each long boxed run ('runOutOfLineT').  @runs@ and @block@
-- fold the runs and the rows of elements under the innermost outer axis, and
-- 'outerOffsetsT' gives the offsets of the axes further out.  Inlined beside
-- the walk of the axes, the loops ran anyA and allA of large views with up to
-- 17% more instructions, and once 38%, than beside the route they used before.
-- In @block@ each element advances only an offset, which is compared with the
-- end of the row.  With a counter too, rows took up to 16% more instructions.
-- @block@ also folds runs of up to 8 elements.  As slices, those of 2 took up
-- to 10% more and those of 8 up to 8%, though at some views up to 2% fewer.
-- The figures are on GHC HEAD 10.1.20261120 (2026-12-28).
--
-- INLINE [1] instead of INLINE for the reason at 'foldRows1T'.  With
-- INLINE [0], GHC HEAD 10.1.20261120 (2027-01-02) allocated up to 7% more to
-- compile the specialisation benchmark's rows of Shaped arrays, most of it in
-- its Called Arity analysis.
{-# INLINE [1] foldCellsT #-}
foldCellsT :: forall v a b e. (Vector v, VecElem v a)
           => (Bool -> Bool -> Bool) -> ((a -> Bool) -> v a -> Bool) -> Bool
           -> (v a -> e -> (b -> Bool) -> Bool) -> (b -> a -> Bool)
           -> e -> v a -> (Axes, Int) -> Bool
foldCellsT op vop z with test e v cells = case cells of
  (Axes _ 0 _, _) -> z
  (Axes st n (InnerFirst outer), o) -> case outer of
    [] | st == 1 -> slice v e o n
       | otherwise -> block v e st n 0 1 o
    Axis so d : above
      | st == 1, n > 8 ->
        outerOffsetsT above o (\ p r -> runs v e n so d p `op` r) z
      | otherwise ->
        outerOffsetsT above o (\ p r -> block v e st n so d p `op` r) z
  where
    {-# NOINLINE slice #-}
    slice :: v a -> e -> Int -> Int -> Bool
    slice !u c !p !n = with u c $ \ y -> vop (test y) (vUnsafeSlice p n u)
    {-# NOINLINE runs #-}
    runs :: v a -> e -> Int -> Int -> Int -> Int -> Bool
    runs !u c !n !so !d !p0
      | runOutOfLineT u n =
        let go !j !p
              | j > 0 = slice u c p n `op` go (j - 1) (p + so)
              | otherwise = z
        in  go d p0
      | otherwise = with u c $ \ y ->
        let go !j !p
              | j > 0 = vop (test y) (vUnsafeSlice p n u)
                          `op` go (j - 1) (p + so)
              | otherwise = z
        in  go d p0
    {-# NOINLINE block #-}
    block :: v a -> e -> Int -> Int -> Int -> Int -> Int -> Bool
    block !u c !st !n !so !d !p0 = with u c $ \ y ->
      let !len = n * st
          !skip = so - len
          rows !j !end = go
            where go !p
                    | p < end = vUnsafeWithElem u p $ \ x ->
                        test y x `op` go (p + st)
                    | j > 1 = rows (j - 1) (end + so) (p + skip)
                    | otherwise = z
      in  rows d (p0 + len) p0

-- Note: assumes || is commutative, which is false if the predicate fails.
{-# INLINE anyT #-}
anyT :: (Vector v, VecElem v a) => ShapeL -> (a -> Bool) -> T v a -> Bool
anyT sh p t@(T _ _ v) =
  foldCellsT (||) vAny False (\ _ c k -> k c) (const p) () v (cellAxesT sh t)

-- Note: assumes && is commutative, as 'anyT' assumes of ||.  Folded as 'anyT'
-- folds.
{-# INLINE allT #-}
allT :: (Vector v, VecElem v a) => ShapeL -> (a -> Bool) -> T v a -> Bool
allT sh p t@(T _ _ v) =
  foldCellsT (&&) vAll True (\ _ c k -> k c) (const p) () v (cellAxesT sh t)

-- INLINE: F1, directly fusing: it consumes its list once, by a map, which
-- fold/build fuses with a producer's build where it is inlined.
--
-- At the vector instances, vForce copies a view that is one slice, because the
-- vector is the caller's, and any other view is filled, both by 'forcedVectorT'
-- as in 'forceT'.  vUnsafeUpdateOwned then updates either in place, without a
-- second copy.  With vUpdate for the slice and vUnsafeUpdateOwned for the fill,
-- which names the list twice, dense views ran up to 1.43 times the instructions
-- and allocated about 220 more bytes an update on GHC HEAD 10.1.20261019
-- (2026-10-23).
--
-- The T is matched here, before 'forcedVectorT' tests for an empty array.
-- Without the pattern, 2000 updates of a large Shaped array ran one more
-- instruction an update on GHC HEAD 10.1.20261120 (2027-01-01).
{-# INLINE updateT #-}
updateT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [([Int], a)] -> T v a
updateT sh t@(T _ _ _) us = T ss 0 $ vUnsafeUpdateOwned v $ map ix us
  where -- With the size and strides left lazy, on GHC HEAD 10.1.20261120
        -- (2026-12-30) the specialisation benchmark's update of one element of
        -- a small Shaped array ran 11 to 22% more instructions a call.
        !(l, ss) = sizeStridesT sh
        !v = forcedVectorT sh l t
        ix (is, a) = (sum $ zipWith (*) is ss, a)

-- The view broadcast, at stride 0, along the dimensions flagged True.  Each
-- other dimension takes the next of the array's strides, in order.
{-# INLINE broadcastT #-}
broadcastT :: [Bool] -> T v a -> T v a
broadcastT bc (T ats o v) = T (go bc ats) o v
  where go (True : bs) ss = 0 : go bs ss
        go (False : bs) (s : ss) = s : go bs ss
        go [] _ = []
        go (False : _) [] =
          error $
            "broadcastT: violated contract: fewer strides than dimensions "
              ++ "not broadcast " ++ show (bc, ats)

-- Each index list is under a 'build', and each component is computed when the
-- list is consumed, so that the list fuses with a function that consumes it
-- where it is inlined, such as sum.  Every equation of go has a bang on the
-- index, which keeps it unboxed.  With the first one lazy, generate of 200000
-- Doubles at -O1 allocated 56 bytes an element instead of 8 at Storable and
-- Unboxed elements, with 1.3 times the instructions, and 72 instead of 24 at
-- boxed ones, with 2.2 times.  The innermost stride is 1, so the last index is
-- the remainder.
--
-- The vector is evaluated before the strides.  With @T ss 0 $ vGenerate s g@,
-- GHC HEAD 10.1.20261120 (2027-01-01) ran one more iteration of its simplifier
-- over DynamicG and RankedG, where the T of an array is unpacked, and allocated
-- 2% more to compile them.
{-# INLINE generateT #-}
generateT :: (Vector v, VecElem v a) => ShapeL -> ([Int] -> a) -> T v a
generateT sh f = T ss 0 v
  where (s, ss) = sizeStridesT sh
        !v = vGenerate s g
        g i = f (build $ \cons nil ->
                   let go [] !_ = nil
                       go [_] !j = j `cons` nil
                       go (n : ns) !j = case quotRem j n of
                         (q, r) -> q `cons` go ns r
                   in  go ss i)

-- The strides of a rank-1 array are [1] whatever its extent.  They are written
-- out here, in iotaT and in the unravelWith of DynamicG, RankedG and ShapedG.
-- fromListT and fromVectorT took them from getStridesT while it was recursive,
-- by a call or, at a constant extent, from a constant.  With those, on GHC HEAD
-- 10.1.20261120 (2026-12-16), the specialisation benchmark's iota and iterateN
-- of an empty array ran up to 110 and 162 more instructions a call, and unravel
-- and unravel.one up to 123 more.
{-# INLINE iterateNT #-}
iterateNT :: (Vector v, VecElem v a) => Int -> (a -> a) -> a -> T v a
iterateNT n f x = T [1] 0 $ vFromListN n $ take n $ iterate f x

{-# INLINE iotaT #-}
iotaT :: (Vector v, VecElem v a, Num a) => Int -> T v a
-- evaluated, as a boxed vGenerate would not
iotaT n = T [1] 0 $ vGenerate' n fromIntegral

-------

-- | Permute the elements of a list, the first argument is indices into the
-- original list.  The result is strict in its spine and in every element it
-- selects, which every caller here can afford, because all permute 'Int's.
{-# INLINE permute #-}
permute :: [Int] -> [a] -> [a]
permute is xs = go is
  where go [] = []
        go (i : is') = let !y = ix xs i; !r = go is' in y : r
        ix (y : _) 0 = y
        ix (_ : ys) k = ix ys (k - 1)
        ix [] _ = error "permute: violated contract: index out of range"

-- | Whether the list has each number from 0 to its length less 1, so that it is
-- a permutation of them.
{-# NOINLINE isPermutation #-}
isPermutation :: [Int] -> Bool
isPermutation is = all (`elem` is) [0 .. length is - 1]

-- | Whether no element occurs twice in the list.
{-# NOINLINE allDistinct #-}
allDistinct :: [Int] -> Bool
allDistinct (i : is) = i `notElem` is && allDistinct is
allDistinct [] = True

-- | Whether each element of the list is less than the next.
strictlyAscending :: [Int] -> Bool
strictlyAscending (x : xs@(y : _)) = x < y && strictlyAscending xs
strictlyAscending _ = True

-- | A shape and how the length of a list differs from its size n, as
-- 'vFromListExactN' returns it, for an error of fromList.  For a longer list it
-- says "more than n".
{-# INLINE showShapeLength #-}
showShapeLength :: ShapeL -> Int -> LengthMismatch -> String
showShapeLength sh n TooLong = "(" ++ show sh ++ ",more than " ++ show n ++ ")"
showShapeLength sh _ (TooShort l) = show (sh, l)

-- | A random shape of the given rank.  At a rank above 0 about one in ten has
-- an extent of 0, and the others have at most 9999 elements, fewer at small
-- sizes.
--
-- Each extent is drawn within what the ones before it leave of that bound.  The
-- later ones therefore tend to be smaller, so the extents are shuffled.  If the
-- extents were drawn independently and the shapes past the bound dropped, most
-- shapes of a high rank would have an extent of 0 and the products of others
-- would wrap.
arbitraryShape :: Int -> Gen ShapeL
arbitraryShape r = sized $ \ n -> do
  let draw :: Int -> Int -> Gen ShapeL
      draw 0 _ = return []
      draw k left = do
        m <- choose (1, max 1 (min n left))
        s <- choose (1, m)
        (s :) <$> draw (k - 1) (left `quot` s)
  sh <- shuffle =<< draw r (min 9999 (min 100 n * min 100 n))
  i <- choose (0, 10 * r)
  return [ if j == i then 0 else s | (j, s) <- zip [0 ..] sh ]

{-# INLINABLE allSame #-}
allSame :: (Eq a) => [a] -> Bool
allSame [] = True
allSame (x : xs) = all (x ==) xs

-- | Get the value of a type level Nat.
-- Use with explicit type application, i.e., @valueOf \@42@
{-# INLINE valueOf #-}
valueOf :: forall n i . (KnownNat n, Num i) => i
valueOf = fromInteger $ natVal (Proxy :: Proxy n)

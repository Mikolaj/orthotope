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
-- INLINE throughout, but where a definition carries another pragma or
-- none: on GHC HEAD 10.1.20260918 (2026-10-15), this module's functions
-- INLINABLE, as their types give them, cost the specialisation benchmark up
-- to 1960 bytes a call (the conversions), 624 (liftA2), 560 (concatOuter)
-- and 384 (pad); productT, maximumT and minimumT INLINABLE, with
-- vMaximum and vMinimum of the Unboxed vectors, ran productA,
-- maximumA and minimumA in up to 1.6 times the instructions, though in up to
-- 3% fewer at boxed Dynamic and Ranked arrays, and permute without a pragma
-- ran Ranked transpose in up to 1.08 times.  Those it leaves out keep the
-- pragma their types give them, but emptyVector, NOINLINE for the reason at
-- it, and isPermutation and allDistinct, NOINLINE as isPermutation measured
-- on GHC HEAD 10.1.20260918 on 2026-10-13: inlined into transpose, the
-- check of a literal permutation was computed once in a library built at
-- -funfolding-creation-threshold=30, and in every call in one built at the
-- default thresholds with Dynamic's transpose INLINE; out of line, a call of
-- it on a literal is a constant, computed once at any threshold.  F1 reads no
-- fusion in allSame: it matches its list before all consumes the tail, so it
-- fuses with no producer.
module Data.Array.Internal(module Data.Array.Internal) where
import Control.DeepSeq
import Control.Exception (assert)
import Control.Monad.ST (ST)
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
import GHC.Exts (Constraint, SpecConstrAnnotation(..), build, inline, lazy)
import GHC.Generics (Generic)
import GHC.TypeLits (KnownNat, natVal)
import Test.QuickCheck (Gen, choose, shuffle, sized)
import Text.PrettyPrint
import Text.PrettyPrint.HughesPJClass

{- HLINT ignore "Reduce duplication" -}

-- | How a list's length differs from the number of elements
-- 'vFromListExactN' was given.
data LengthMismatch = TooShort Int  -- ^ The list is shorter, of this length.
                    | TooLong  -- ^ The list is longer.
  deriving (Eq, Show)

-- | The interface to the underlying storage of the arrays, whose operations
-- an instance writes by the vector type's own or by loops over its elements.
-- 'VecElem' is the constraint the vector type needs on its elements, such as
-- unboxed vectors' 'Unbox', or a class every type has where it needs none.
-- 'vConcat' of the empty list has to be the empty vector: concatOuter, ravel,
-- rerank and rerank2 of Shaped arrays may concatenate no vectors where an
-- outer extent is 0.  'vIndex' and 'vUnsafeIndex' should take constant time:
-- operations such as '==' read every element by them.  'vFold' has to be a
-- strict left fold from the first element, for reduce to be one.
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
  -- Point-free, as are the point-free methods of the instances, for the reason
  -- at the boxed one in Data.Array.Internal.Dynamic.
  default vIndex :: (VecElem v a, VG.Vector v a) => v a -> Int -> a
  {-# INLINE vIndex #-}
  vIndex = (VG.!)
  default vLength :: (VecElem v a, VG.Vector v a) => v a -> Int
  {-# INLINE vLength #-}
  vLength = VG.length
  -- Named, for the bang: on GHC HEAD 10.1.20260918 (2026-10-16) the
  -- specialisation benchmark's boxed and Unboxed foldrA and traverseA and boxed
  -- fold, foldr, traverse and sequenceA at [3, 3] ran 8 instructions a call
  -- fewer with it, 0.3 to 1.6%.  A build over the indices, each element read
  -- as stored, ran as many instructions on boxed toList, foldr and fold on GHC
  -- HEAD 10.1.20261019 (2026-10-24).
  default vToList :: (VecElem v a, VG.Vector v a) => v a -> [a]
  {-# INLINE vToList #-}
  vToList !v = VG.toList v
  default vFromList :: (VecElem v a, VG.Vector v a) => [a] -> v a
  {-# INLINE vFromList #-}
  vFromList = VG.fromList
  -- By one foldr, for the reason at 'genericFromListN'.
  default vFromListN :: (VG.Vector v a) => Int -> [a] -> v a
  {-# INLINE vFromListN #-}
  vFromListN = genericFromListN
  -- vector's replicate, whose elemseq forces an element at vector's
  -- DoNotUnboxLazy (https://github.com/haskell/vector/issues/575).
  default vReplicate :: (VecElem v a, VG.Vector v a) => Int -> a -> v a
  {-# INLINE vReplicate #-}
  vReplicate = VG.replicate
  -- The map and the zips write each result over the indices, as the function
  -- gives it, each element read as stored.  This stands in for the SpecConstr
  -- that -O1 leaves off, without which the state of vector's own streams, an
  -- index for each vector and the element held between them, stays boxed.  No
  -- fusion is given up, as at the Storable instance's map and zips.
  --
  -- At boxed elements, on GHC HEAD with vector patched as issue 570 proposes,
  -- on views of 200000 Doubles, zipWithA to zipWith5A took 0.44 to 0.82 of
  -- their time at -O1 and rerank2 of zipWithA 0.62; with -fspec-constr,
  -- 0.94 to 1.03, but zipWith5A, whose stream SpecConstr leaves boxed
  -- (https://github.com/haskell/vector/issues/579), 0.50 to 0.62, allocating
  -- 120 bytes an element where 528.  Against vector's map, on GHC HEAD
  -- 10.1.20261019 (2026-10-21) the specialisation benchmark's forced mapA and
  -- fmap ran 58 instructions a call fewer at [3, 3] and 6 an element fewer at
  -- [400, 500], 3.7 to 5.3%.
  --
  -- At Unboxed elements vector's zipWith on Doubles allocates 72 bytes an
  -- element against 8, taking through zipWithA 13 to 15 times as long; and its
  -- zipWith5 allocates so with -fspec-constr too, 496 bytes an element against
  -- 8, on GHC HEAD 10.1.20261019 (2026-10-24).  An element is read in ST before
  -- the function takes it, strictly for the primitive representations and as
  -- stored for vector's DoNotUnboxLazy, so that such a result holds, until
  -- forced, the elements its function reads and not the vectors they come from:
  -- written as 'g i', by a loop of their own or by generate, it held those (the
  -- test lazyElems_2).  Against that, on GHC HEAD 10.1.20261019 (2026-10-21),
  -- the specialisation benchmark's forced zipWithA ran 24 instructions a call
  -- fewer at [3, 3] and 2 an element fewer at [400, 500], 1.5 to 17%, and
  -- zipWith5A 8 a call fewer, mapA, zipWith3A and zipWith4A as many.  Reading
  -- each element before the function takes it saves allocation, as at the
  -- Storable instance, whose figures were measured at both kinds.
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
  -- INLINE: not for fusion; F1 reads no fusion here: VG.concat hands its list
  -- to vector's fromVectors, which refers to it three times, so it fuses with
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
  -- The maximum and the minimum fold over the indices, in the order of vector's
  -- foldl1', which stands in for the SpecConstr that -O1 leaves off.  At
  -- Unboxed elements, on GHC HEAD with vector patched as issue 570 proposes,
  -- minimumA took 0.67 to 0.72 of its time at -O1 and maximumA as long as with
  -- vector's own, and with -fspec-constr, on a view of runs, 0.71 and 0.85
  -- of it, elsewhere as long, vFold folding the runs now.  At Storable ones,
  -- on GHC HEAD 10.1.20261019 (2026-10-21), the specialisation benchmark's
  -- forced maximumA and minimumA ran 3 instructions a call fewer at [3, 3] and
  -- 1 an element fewer at [400, 500], 10 to 12.5%, than through vector's own;
  -- with vector patched as issues 570, 571 and 575 propose and -fspec-constr
  -- (2026-10-24) they ran as many but on views of runs and windows, whose
  -- runs they then folded, 55 to 61 a call more at [3, 3] and 0.06 to 0.07 an
  -- element more at [400, 500].
  default vMaximum :: (VG.Vector v a, Ord a) => v a -> a
  {-# INLINE vMaximum #-}
  vMaximum v = genericMaximum v
  default vMinimum :: (VG.Vector v a, Ord a) => v a -> a
  {-# INLINE vMinimum #-}
  vMinimum v = genericMinimum v
  default vUpdate :: (VG.Vector v a) => v a -> [(Int, a)] -> v a
  {-# INLINE vUpdate #-}
  vUpdate = genericUpdate
  -- Written over the indices ('genericZipLoop'), each element as its
  -- function gives it, by one counter, where vector's generate fills
  -- through unstream's loop, which keeps the position it writes beside
  -- the stream's index, two counters always equal that GHC does not merge
  -- (https://gitlab.haskell.org/ghc/ghc/-/work_items/4470).  Against vector's
  -- generate the specialisation benchmark's generate of Unboxed elements ran 38
  -- instructions a call fewer at [3, 3] and 4 an element fewer at [400, 500],
  -- 2.6 and 3.4%, and with -fspec-constr 28 and 3 fewer, on GHC HEAD
  -- 10.1.20261019 (2026-10-24), and of boxed ones 21 a call and 2 an element
  -- fewer, 0.6 to 1.2%, on GHC HEAD 10.1.20261120 (2026-12-26).
  default vGenerate :: (VG.Vector v a) => Int -> (Int -> a) -> v a
  {-# INLINE vGenerate #-}
  vGenerate n g = genericZipLoop (max 0 n) (\ i -> return (g i))

  -- | The list's elements in a vector where the list has exactly the given
  -- number of them, and otherwise how its length differs, the list walked
  -- no further than one element past that number.
  vFromListExactN :: (VecElem v a) => Int -> [a] -> Either LengthMismatch (v a)
  default vFromListExactN :: (VG.Vector v a)
                          => Int -> [a] -> Either LengthMismatch (v a)
  {-# INLINE vFromListExactN #-}
  vFromListExactN = genericFromListExactN

  -- | 'vIndex' at an index in bounds, which the instance need not check.
  -- The default, for an instance over the vector package, reads without
  -- the check.
  vUnsafeIndex :: (VecElem v a) => v a -> Int -> a
  default vUnsafeIndex :: (VG.Vector v a) => v a -> Int -> a
  {-# INLINE vUnsafeIndex #-}
  vUnsafeIndex = VG.unsafeIndex

  -- | 'vSlice' of a slice in bounds, which the instance need not check.
  -- The default, for an instance over the vector package, slices without
  -- the check.
  vUnsafeSlice :: (VecElem v a) => Int -> Int -> v a -> v a
  default vUnsafeSlice :: (VG.Vector v a) => Int -> Int -> v a -> v a
  {-# INLINE vUnsafeSlice #-}
  vUnsafeSlice = VG.unsafeSlice

  -- | Materialize a strided view in row-major order, unchecked: the
  -- arguments and the contract are those of 'fillStrided', which checks the
  -- contract and says what breaking it does here.  It makes 'toVectorT' and
  -- 'toVectorListT' fast: what they do not hand out as slices of the source
  -- they fill through it, over the view's canonical axes ('routeT'), and the
  -- vector instances write a mutable buffer across runs, which no other method
  -- can ('vGenerate' is stateless).
  --
  -- The default lists the view's elements as 'toListT' does ('elemsT') and
  -- builds its result from that list.  The vector-backed instances override it
  -- with a faster mutable fill, 'genericUnsafeFillStrided', each passing the
  -- run length from which it copies runs whole.  An instance that keeps the
  -- default fills element by element every view that is not one slice, runs of
  -- a contiguous view included, which 'toVectorT' and the operations built on
  -- it then pay: override it, with 'genericUnsafeFillStrided' where the vector
  -- type is an instance of 'Data.Vector.Generic.Vector', or risk their slowness
  -- on such views.
  vUnsafeFillStrided :: (VecElem v a) => Axes -> Int -> Int -> v a -> v a
  {-# INLINABLE vUnsafeFillStrided #-}
  vUnsafeFillStrided axes !ao l !v = vFromListN l (elemsT True axes ao v (:) [])

  -- | Concatenate vectors whose lengths sum to the count given first, which
  -- every caller already has.  The contract: the count is the sum of their
  -- lengths.  The default returns a lone vector of that length as it is and
  -- otherwise is 'vConcat', reading the count for nothing else.  The Storable
  -- and Unboxed instances override it with 'genericUnsafeConcatN', which copies
  -- each vector as the list yields it into a buffer of the count's length and
  -- checks the count only by assertions that an optimised build drops unless
  -- asserts are kept, so a call that breaks the contract writes outside the
  -- result or leaves part of it unwritten, which can corrupt memory; the boxed
  -- one keeps the default and says why.
  vUnsafeConcatN :: (VecElem v a) => Int -> [v a] -> v a
  {-# INLINABLE vUnsafeConcatN #-}
  vUnsafeConcatN n [v] | vLength v == n = v
  vUnsafeConcatN _ vs = vConcat vs

  -- | Hand the element at an index in bounds to a continuation, read as the
  -- instance chooses.  The list of a view's elements that 'elemsT' builds holds
  -- what it is handed.  The default, for an instance over the vector package,
  -- hands on the element as 'Data.Vector.Generic.unsafeIndexM' reads it, which
  -- is the element stored, unforced, for a boxed vector and for vector's
  -- DoNotUnboxLazy and an evaluated one for every primitive representation;
  -- the Storable instance hands on the element read and forced, which fails
  -- here for a type whose peek can fail.
  vUnsafeWithElem :: (VecElem v a) => v a -> Int -> (a -> r) -> r
  default vUnsafeWithElem :: (VG.Vector v a) => v a -> Int -> (a -> r) -> r
  {-# INLINE vUnsafeWithElem #-}
  vUnsafeWithElem = genericUnsafeWithElem

  -- | Whether reading an element can evaluate it, as at a boxed vector, whose
  -- elements are stored unevaluated: the order-free reductions then fold each
  -- run of a view of long runs out of line ('runOutOfLineT'), 'compareT' tests
  -- whether a part is one element, and 'toListT' lists a whole vector unsliced.
  -- The default, False, serves the other instances.
  vLazyElems :: v a -> Bool
  {-# INLINE vLazyElems #-}
  vLazyElems _ = False

  -- | The n elements from lo reduced to normal form, a slice in bounds, which
  -- the instance need not check, for a view that one slice of the vector
  -- serves: the default is the 'rnf' of 'vUnsafeSlice', and the boxed vector
  -- instance walks the vector's array by a loop of its own, without the check.
  vRnfSlice :: (VecElem v a, NFData a, NFData (v a)) => Int -> Int -> v a -> ()
  {-# INLINE vRnfSlice #-}
  vRnfSlice lo n v = rnf (vUnsafeSlice lo n v)

  -- | A vector of n elements, the ith g i, each evaluated to weak head
  -- normal form as it is stored, and an empty one for an n below 0.
  -- The default, for an instance over the vector package, writes them
  -- by 'genericGenerate''.
  vGenerate' :: (VecElem v a) => Int -> (Int -> a) -> v a
  default vGenerate' :: (VG.Vector v a) => Int -> (Int -> a) -> v a
  {-# INLINE vGenerate' #-}
  vGenerate' = genericGenerate'

  -- | The vector with its elements in storage of its own, so that it keeps
  -- alive no longer vector, as a slice of one does.  It can copy a vector that
  -- is no slice too.  The default, for an instance over the vector package,
  -- copies by 'genericForce'.
  vForce :: (VecElem v a) => v a -> v a
  default vForce :: (VecElem v a, VG.Vector v a) => v a -> v a
  {-# INLINE vForce #-}
  vForce = genericForce

  -- | The vector of no elements.  The default, a constant, serves the boxed,
  -- Storable and Unboxed vector instances alike.
  vEmpty :: (VecElem v a) => v a
  default vEmpty :: (VecElem v a, VG.Vector v a) => v a
  {-# INLINE vEmpty #-}
  vEmpty = emptyVector

  -- | The zips of views of one shape, each given as a T, into a vector
  -- in row-major order.  The defaults, for an instance over the vector
  -- package, walk the views at once by 'genericZipWithStrided' and its
  -- siblings, each element read as stored; the Storable instance reads
  -- it forced.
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

  -- | Concatenate runs of padding and views, each view given as its shape
  -- and T and in row-major order, whose sizes sum to the count given first:
  -- a Left of k is k copies of the element given, a Right a view.  The
  -- contract is 'vUnsafeConcatN''s.  The default replicates each run and
  -- concatenates the views' 'toVectorT'; the vector instances write the
  -- padding and the views into the result by 'genericConcatPadN', each view
  -- that no slice serves by their fill into a buffer: in place, but at boxed
  -- and Unboxed elements a view without runs long enough to copy whole, which
  -- is filled apart and copied in.
  vConcatPadN :: (VecElem v a)
              => Int -> a -> [Either Int (ShapeL, T v a)] -> v a
  {-# INLINE vConcatPadN #-}
  vConcatPadN n x =
    vUnsafeConcatN n . map (either (`vReplicate` x) (uncurry toVectorT))

  -- | The map of a view, given as its shape and T, into a vector in row-major
  -- order.  The default fills the view by 'toVectorT' and maps the vector; the
  -- vector instances walk the view by 'genericMapStrided', filling nothing.
  vMapStrided :: (VecElem v a, VecElem v b)
              => (a -> b) -> ShapeL -> T v a -> v b
  {-# INLINE vMapStrided #-}
  vMapStrided f sh t = vMap f (toVectorT sh t)

  -- | 'vUpdate' of a vector that nothing else holds, which the instance may
  -- update in place, as the default does, for an instance over the vector
  -- package, by 'genericUnsafeUpdateOwned'.  'updateT' gives it 'vForce'
  -- of a slice, so an instance that writes in place must copy in 'vForce'.
  vUnsafeUpdateOwned :: (VecElem v a) => v a -> [(Int, a)] -> v a
  default vUnsafeUpdateOwned :: (VG.Vector v a) => v a -> [(Int, a)] -> v a
  {-# INLINE vUnsafeUpdateOwned #-}
  vUnsafeUpdateOwned = genericUnsafeUpdateOwned

  -- | Concatenate views, each given as its size, shape and T, whose sizes sum
  -- to the count given first, each in row-major order.  The contract is
  -- 'vUnsafeConcatN''s.  The default concatenates the views' 'toVectorT'; the
  -- vector instances write each view into the result by
  -- 'genericUnsafeConcatViewsN', as 'vConcatPadN' writes its views.
  vUnsafeConcatViewsN :: (VecElem v a) => Int -> [(Int, ShapeL, T v a)] -> v a
  {-# INLINE vUnsafeConcatViewsN #-}
  vUnsafeConcatViewsN n =
    vUnsafeConcatN n . map (\ (_, sh, t) -> toVectorT sh t)

class None a
instance None a

-- No pragma throughout: a reference semantics, not timed.
-- This instance serves as a reference semantics.  Pretty-printing also uses it,
-- for the array of rendered elements.
instance Vector [] where
  type VecElem [] = None
  vIndex = (!!)
  vLength = length
  vToList = id
  vFromList = id
  vFromListN = take
  -- Split at n, not taken to n + 1, which wraps at maxBound.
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
  -- A slice of a list, once its spine is evaluated, is cells of its own,
  -- which keep alive no longer list.
  vForce = id
  vEmpty = []
  -- Fails on a slice out of range, as the vector instances do; on one the
  -- list runs out in, only where its end is forced.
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
-- A @T@ is a view of its vector: it reads the vector through the offset
-- and the strides and copies nothing, so a slice, a transposition or
-- a broadcast of an array is another @T@ view over the same vector.
-- Its 'Show', 'Data' and 'Generic' instances show the strides, the offset and
-- the whole vector, elements outside the view included: two equal arrays can
-- differ there.
-- The comments below say /view/ for a @T@ taken with its shape; /walk/
-- for one traversal of a view, of some of its axes or of a list;
-- /innermost run/ for what one walk of a view's innermost axis yields,
-- consecutive in the result whatever its stride; and /run/ for a stretch
-- of a view's elements that lie in the vector consecutively and in the
-- view's order, which an innermost run is at innermost stride 1.
--
-- To avoid manipulating the data the indexing into the vector containing
-- the data is somewhat complex.  To find where item /i/ of the outermost
-- dimension starts you calculate vector index @offset + i*strides[0]@.
-- To find where item /i,j/ of the two outermost dimensions is you
-- calculate vector index @offset + i*strides[0] + j*strides[1]@, etc.
--
-- __Contract.__  A @T@ does not hold its shape, which the functions here take
-- beside it, and the array types hold or have in the type.  Only a @T@ that
-- meets, with that shape, all of the following is permitted:
--
-- * the shape has no negative extent and no more elements than an 'Int' counts;
--
-- * the @T@ has one stride per dimension of the shape;
--
-- * every element lies in the vector: where the shape has any, each vector
--   index computed as above is at least 0 and below the vector's length.
--
-- Any function may rely on this without checking it.  At the vector instances
-- the operations may read and slice unchecked, so given a @T@ that breaks
-- the contract they can return a wrong result or, unless vector's unsafe
-- checks are on, as cabal.project.checks sets them, read whatever memory lies
-- outside the vector, or crash.  Code that builds a @T@ by hand, by its
-- constructor or by a generic traversal, has to meet the contract, and can
-- have it checked by 'checkedT':
-- @checkedT sh (T strides offset vector)@.  An error naming 'checkedT' says
-- that a @T@ breaks the contract, whichever function finds that.
--
-- The functions here have contracts, as README's Errors section says.  An
-- argument a caller keeping every contract can pass, and that has no result,
-- is checked in the operation that takes it, before any contract check and
-- before any call that relies on it, and the error names that operation.
type role T representational nominal
data T v a = T
    { strides :: ![Int]   -- length is tensor rank
    , offset  :: !Int     -- offset into vector of values
    , values  :: !(v a)   -- actual values
    }
    deriving (Show, Generic, Data)

-- TODO: rnf forces the whole vector, elements outside the view included,
-- and so do the generic arrays' instances, whose contexts lack the
-- Vector v and VecElem v a that 'rnfViewT' needs, and the Shaped one's
-- also the Shape sh its shape needs.  The boxed arrays' force only the
-- view, by 'rnfViewT'.
instance NFData (v a) => NFData (T v a)

-- The strides of the view, all of which 'readRangeT' forces, and its elements,
-- of the shape given, reduced to normal form, and no element outside it: the
-- part of the vector it reads where it reads every element of one part, and
-- otherwise its elements without its broadcast dimensions, which repeat what
-- the rest holds.  An element outside the view stays as it is, keeping alive
-- what it references until 'forceT' copies the view out of the vector.
{-# INLINE rnfViewT #-}
rnfViewT :: (Vector v, VecElem v a, NFData a, NFData (v a))
         => ShapeL -> T v a -> ()
rnfViewT sh t@(T _ _ v) = case readRangeT sh t of
  Range lo n -> vRnfSlice lo n v
  -- An empty view has no element to force; without EmptyRange it would build
  -- the shape and strides without its broadcast dimensions first.  A test of
  -- the shape here, for the empty views readRangeT finds no slice of, cost
  -- every other view it finds none of the walk: on GHC HEAD 10.1.20261120
  -- (2026-12-17) the specialisation benchmark's forced boxed Dynamic and Ranked
  -- arrays ran up to 124 instructions a call more with it, their empty ones up
  -- to 51 more, and Shaped's small ones up to 16 more.
  EmptyRange -> ()
  NoRange ->
    let (_, rsh, r) = dropBroadcastT sh t
        elemRnf x z = rnf x `seq` z
    in  case routeT rsh (product rsh) r of
          RSlice o n -> vRnfSlice o n v
          -- A long run by the instance's own loop, as a slice: in the walk of
          -- the runs, a loop over the elements reloads what the walk needs, and
          -- rnf of boxed runs of 500 elements ran 1.5 times the instructions.
          -- The call costs runs of 2 or 3 elements 7 to 13% (GHC HEAD
          -- 10.1.20261120, 2026-12-28).
          RRuns axes@(Axes _ n (InnerFirst outer)) o _
            | n >= 5 ->
              outerOffsetsT outer o (\ p rest -> vRnfSlice p n v `seq` rest) ()
            | otherwise ->
              runSlicesT axes o v (\ s rest -> foldr elemRnf rest (vToList s))
                         ()
          RFill axes o _ -> elemsT False axes o v elemRnf ()

-- | The shape of an array is a list of its dimensions.
type ShapeL = [Int]

-- A shape with a negative extent, or with more elements than an Int counts.
-- After an extent of 0 only a negative one makes the shape bad,
-- and after the size passes maxBound so does the lack of a 0 to follow.
--
-- Point-free: naming its argument changed no byte of the specialisation
-- benchmark, its calls saturated, and no instruction count past 0.5%, on GHC
-- HEAD 10.1.20260918, 2026-10-15.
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
-- The sum of non-negative extents, or -1 where it is past 'maxBound', where
-- an extent made by adding them would wrap.
{-# INLINE sumExtents #-}
sumExtents :: [Int] -> Int
sumExtents ss =
  foldr (\ s k !n -> if n > maxBound - s then -1 else k (n + s)) id ss 0

-- Whether non-negative extents sum past 'maxBound'.
{-# INLINE sumOverflows #-}
sumOverflows :: [Int] -> Bool
sumOverflows ss = sumExtents ss < 0

-- Compare two arrays of the shapes given, element by element, stopping at
-- the first element that differs.  Two views of one shape and the same strides
-- read their vectors alike, from offsets that may differ: where they read every
-- element of one part of their vectors ('readRangeT') they compare the two
-- parts, and otherwise they compare as 'foldPartsT' folds them.  The index
-- loops allocate nothing.
--
-- The parts that two views of the same strides read whole are compared
-- in the order of the vectors, not of the views, so where they hold an
-- undefined element, x == y can fail on it where compare x y, which
-- follows the views, returns, and can return False where compare meets
-- it first and fails.
--
-- The loops are written out rather than taken from the vectors'
-- own '==', which on two Storable vectors of 60000 Doubles, on GHC
-- 9.12.4, took ten times the index loop's time at -O2 and allocated 56
-- bytes an element, 72 at -O1.  That '==' is vector-stream's 'eqBy'
-- (vector-stream-0.1.0.1 under vector-0.13.2.0), and Storable's
-- 'basicUnsafeIndexM' leaves the element read unevaluated, so the inner
-- step of 'eqBy' receives every element of the first vector as a thunk
-- and then boxes it (https://github.com/haskell/vector/issues/570); a
-- copy of 'eqBy' with that argument banged took twice the index loop's
-- time at -O2 and allocated nothing.  The 16 bytes an element it kept
-- at -O1 are the first vector's index, passed boxed between the two
-- steps, which 'eqBy''s SPEC arguments leave to SpecConstr to unbox, a
-- pass -O1 does not run; and 'eqBy', an unfolding, is compiled where
-- it is used, at this package's -O1, whatever vector itself is built
-- with.  So -fspec-constr would take only a quarter off the vectors'
-- '==', the thunk remaining.  'compare' is vector-stream's 'cmpBy', of
-- the same shape and, from GHC 9.12 on, the same cost, hence the loop
-- in 'compareT'.
{-# INLINABLE equalT #-}
equalT :: (Vector v, VecElem v a, Eq a)
       => ShapeL -> ShapeL -> T v a -> T v a -> Bool
equalT s s' x@(T _ _ vx) y@(T _ _ vy) =
  shapesRangeT False
               (foldPartsT (&&) True (==) eqWithT (\_ _ -> False) eqWithT s x y)
               (\lo n -> eqWithT vx vy lo (lo + offset y - offset x) n)
               s s' x y

-- 'equalT' of two arrays of the one shape given, which it does not compare.
{-# INLINABLE equalShapeT #-}
equalShapeT :: (Vector v, VecElem v a, Eq a)
            => ShapeL -> T v a -> T v a -> Bool
equalShapeT s x@(T _ _ vx) y@(T _ _ vy)
  | Range lo n <- stridesRangeT s x y =
      eqWithT vx vy lo (lo + offset y - offset x) n
  | otherwise = foldPartsT (&&) True (==) eqWithT (\_ _ -> False) eqWithT s x y

-- Whether k elements of u from ox and of w from oy are equal.  The loops
-- here and in 'compareT' read two slices from 0, which fold ox and oy into
-- the vectors' own offsets, and 'foldPartsT' compares the parts of one
-- element, each part of a walk element by element, without a loop.  On GHC
-- HEAD 10.1.20261120 (2026-12-17), against a loop reading u and w from ox and
-- oy for every part, == of views of 200000 boxed Doubles ran 0.56 times the
-- instructions in runs of 1000 and 0.43 times element by element, transposed.
{-# INLINE eqWithT #-}
eqWithT :: (Vector v, VecElem v a, Eq a)
        => v a -> v a -> Int -> Int -> Int -> Bool
eqWithT u w !ox !oy !k = loop (vUnsafeSlice ox k u) (vUnsafeSlice oy k w) 0
  where loop !u' !w' !i = i >= k
          || (vUnsafeIndex u' i == vUnsafeIndex w' i
              && loop u' w' (i + 1))

-- Fold two arrays of the shape given part by part, in the order of their views:
-- c combines what goWith u w p q n makes of each pair of parts, n elements of u
-- from p and of w from q, or elemWith of the two elements where a part is one
-- element, e being the result where there are none.  Two views
-- of the same strides read their vectors alike, from offsets that may differ,
-- and fold without the broadcast dimensions, if any, which repeat what the rest
-- holds, part by part along the route ('routePartsT'), a part being a run or,
-- where the uniform run length is one element, an element.  Otherwise two views
-- that are one slice each fold as the slices, a view and a slice as the view's
-- parts against the slice from its start on, and any other pair as the first
-- view's parts against the second normalized, a slice of its own.  No case
-- reads an element outside the views or materializes one but the last, which
-- copies the second.  The continuations ending a walk against a slice bang the
-- cursor they are handed, which keeps it unboxed: with 'const e' it was boxed,
-- 16 bytes a part, and == of views of 200000 Doubles against dense copies at
-- -O1 ran 1.7 times the instructions at Storable elements and 1.4 times at
-- Unboxed ones, though 0.96 times at boxed ones.
--
-- In place of goWith, goLong takes the runs of two views of the same strides,
-- none of them 0, where long accepts the length of the runs.
{-# INLINE foldPartsT #-}
foldPartsT :: (Vector v, VecElem v a)
           => (r -> r -> r) -> r -> (a -> a -> r)
           -> (v a -> v a -> Int -> Int -> Int -> r)
           -> (v a -> Int -> Bool) -> (v a -> v a -> Int -> Int -> Int -> r)
           -> ShapeL -> T v a -> T v a -> r
foldPartsT c e elemWith goWith long goLong s x@(T _ _ vx) y@(T _ _ vy)
  | l == 0 = e
  | strides x == strides y =
      if 0 `notElem` strides x
      then routeLongPartsT (routeT s l x) (long vx) partLong part elemPart e
      else let (_, rs, x') = dropBroadcastT s x
           in  routePartsT (routeT rs (product rs) x') part elemPart e
  | otherwise = case (routeT s l x, routeT s l y) of
      (RSlice ox _, RSlice oy _) -> go ox oy l
      (RSlice ox _, ry) ->
        routePartsT ry (\p n rest !q -> go q p n `c` rest (q + n))
                    (\p rest !q -> elemAt vx vy q p `c` rest (q + 1))
                    (\ !_ -> e) ox
      (rx, ry) ->
        -- One walk of x's parts, against y's slice or y normalized.
        let against !vz !oz =
              routePartsT rx
                          (\p n rest !q -> goWith vx vz p q n `c` rest (q + n))
                          (\p rest !q -> elemAt vx vz p q `c` rest (q + 1))
                          (\ !_ -> e) oz
        in  case ry of
              RSlice oy _ -> against vy oy
              _ -> against (routeVectorT vy ry) 0
  where
    !l = product s
    !d = offset y - offset x
    go = goWith vx vy
    part p n rest = go p (p + d) n `c` rest
    partLong p n rest = goLong vx vy p (p + d) n `c` rest
    elemPart p rest = elemAt vx vy p (p + d) `c` rest
    elemAt u w p q = elemWith (vUnsafeIndex u p) (vUnsafeIndex w q)

-- INLINE: on GHC HEAD 10.1.20261120 (2026-12-20), made INLINABLE as 'equalT'
-- is, it ran the comparisons of small and empty Shaped arrays 4 to 25% more
-- instructions, and most of those of Dynamic and Ranked ones up to 5% more.
-- Compare two arrays of the same shape lexicographically in row-major order,
-- as 'foldPartsT' folds them.  Without the broadcast dimensions the order is
-- kept: the first element that differs in the views is the first one that
-- differs in what remains.
-- TODO: on GHC HEAD 10.1.20261120 (2026-12-11), compare of two [3,3] Storable
-- arrays of Doubles of one canonical layout ran 1.2 to 1.5 times the
-- instructions of == on them; a fast path for views read in vector order, as
-- 'equalT' has one for views that read one part, is to remove that.
--
-- Long runs go to 'cmpLongT', out of line, where the loop shares no registers
-- with the walk of the runs: on GHC HEAD 10.1.20261120 (2026-12-28), compare of
-- 40 runs of 500 elements ran 11 to 31% fewer instructions so.  Not at a boxed
-- vector, where it ran up to 25% more, and not against a slice, where Storable
-- Doubles ran 22 more a run.
--
-- Point-free, for the reason at badShape.
{-# INLINE compareT #-}
compareT :: (Vector v, VecElem v a, Ord a)
            => ShapeL -> T v a -> T v a -> Ordering
compareT = foldPartsT (Prelude.<>) EQ cmpElemT cmpLazyOr long goLong
  where long u k = not (vLazyElems u) && longRowT k
        goLong u w ox oy k =
          cmpLongT (vUnsafeSlice ox k u) (vUnsafeSlice oy k w) k 0
        cmpLazyOr u | vLazyElems u = cmpLazy u
                    | otherwise = cmpWith u
        -- At a boxed vector, cmpLazy tests whether a part is one element.  On
        -- GHC HEAD 10.1.20261120 (2026-12-18), the test takes compare of views
        -- of 200000 boxed Doubles to 0.63 times the instructions of cmpWith
        -- alone in runs of 1000 and to 0.81 times in runs of 2.  At Storable
        -- and Unboxed vectors it costs compare 10 to 13% more instructions in
        -- runs of 2, and in eqWithT it costs boxed == 8% more there.
        {-# INLINE cmpLazy #-}
        cmpLazy u w !ox !oy !k
          | k == 1 = cmpElemT (vUnsafeIndex u ox) (vUnsafeIndex w oy)
          | otherwise = cmpWith u w ox oy k
        cmpWith u w !ox !oy !k =
          loop (vUnsafeSlice ox k u) (vUnsafeSlice oy k w) 0
          where loop !u' !w' !i
                  | i >= k = EQ
                  | otherwise =
                      case cmpElemT (vUnsafeIndex u' i)
                                   (vUnsafeIndex w' i) of
                        EQ -> loop u' w' (i + 1)
                        o -> o

-- The comparison of two elements, equal ones found by ==: of two Doubles or
-- Ints 'compare' makes two tests to find them equal.  An Ord instance that
-- breaks the law @(x == y) == (compare x y == EQ)@ has elements that are equal
-- by == alone taken for equal.
--
-- INLINE [1], and not INLINE, for GHC's cost, as at 'vMapStridedLate'.
{-# INLINE [1] cmpElemT #-}
cmpElemT :: Ord a => a -> a -> Ordering
cmpElemT a b
  | a == b = EQ
  | otherwise = compare a b

-- The comparison of two vectors of k elements from their ith elements on.
-- Recursive, and not a loop inside, so that GHC does not inline it.
{-# INLINABLE cmpLongT #-}
cmpLongT :: (Vector v, VecElem v a, Ord a)
         => v a -> v a -> Int -> Int -> Ordering
cmpLongT !u !w !k !i
  | i >= k = EQ
  | otherwise = case cmpElemT (vUnsafeIndex u i) (vUnsafeIndex w i) of
      EQ -> cmpLongT u w k (i + 1)
      o -> o

-- Compare two shapes as base's compare of lists does.  INLINE, where that
-- compare is a call: with it, compare of Dynamic and Ranked arrays of two
-- different shapes ran 19 instructions a call more at Storable and Unboxed
-- elements and 20 more at boxed ones on GHC HEAD 10.1.20261120 (2026-12-21),
-- and about as many with this loop NOINLINE.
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
--
-- INLINE, by a foldr, as sizeStridesT is: where a client knows the shape,
-- GHC computes the strides as it compiles, where it entered a constant built
-- by a call of the recursive definition.  A trade, on GHC HEAD 10.1.20261120
-- (2026-12-16), in the specialisation benchmark: Shaped rerank of empty and
-- [3, 3] arrays ran up to 24 instructions a call fewer, and Shaped rerank2
-- and rerank2.one at [3, 3] up to 66 fewer, Storable in every view but scalar
-- and Unboxed and boxed in the views bcast, flip, scaled and strided; but
-- Unboxed and boxed rerank2 and rerank2.one at [3, 3] in the views dense, runs,
-- bcastmid and window ran 12 and 4 more, their worker's Core otherwise the same
-- and its assembly reloading more values from the stack, and Unboxed rerank.one
-- ran 1 more.
{-# INLINE getStridesT #-}
getStridesT :: ShapeL -> [Int]
getStridesT = foldr step [1]
  where step s r = case r of
          m : _ -> let !x = s * m in x : r
          [] -> []

-- The size of a shape and its strides, the head and the tail of 'getStridesT',
-- as a pair, so that no caller tests for an empty list.  In place of a lazy
-- pattern on getStridesT's list, which GHC matched at every call or, where a
-- client knows the shape, shared as a constant pair, as the client's other
-- code decided, on GHC HEAD 10.1.20261019 (2026-10-26) the specialisation
-- benchmark's fromList, fromVector, reshape and generate.scalar ran up to 4
-- instructions a call fewer at [3, 3] and of empty arrays, Dynamic and Ranked
-- append, concatOuter and update 17 to 44 fewer, and forced Storable and
-- Unboxed append at [3, 3] 3 to 14 more.
--
-- INLINE, by a foldr: where a client knows the shape, GHC computes the size and
-- strides as it compiles, at the shape [] by the rule foldr/nil.  A recursive
-- definition is called at run time: with one, on GHC HEAD 10.1.20261120
-- (2026-12-16), the specialisation benchmark's generate of a rank-0 array ran
-- up to 162 instructions a call more.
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
-- Dispatches on 'routeT' as 'toVectorListT' does: an 'RSlice' lists its slice,
-- an 'RRuns' each run's slice as 'runSlicesT' reaches it, and an 'RFill' its
-- elements one by one over the canonical axes ('elemsT'), where a fill followed
-- by 'vToList' would materialize the whole array before the first element.  So
-- the list is lazy on every route: a consumer that stops early walks only a
-- prefix, and the 'build' form fuses with a consumer that sees it inlined.  The
-- run slices stay because the element walk gains little and loses more: on GHC
-- HEAD 10.1.20261120 (2026-12-20), a fused 'sum' of 5000 runs of 2, 3 or 8
-- Doubles ran 0.95 to 1.12 times the instructions by it, under one outer axis
-- and under two alike, and fewer at Storable runs of 2 alone.
--
-- A slice is taken even of the whole vector: by 'wholeOrSliceT', a consumer's
-- loop is compiled for each of its outcomes, and on the same compiler
-- (2026-12-28) toList and foldrA of small arrays ran up to 14 instructions
-- a call more.  A whole boxed vector has an arm of its own: sliced, the sum
-- of its list ran one instruction an element more.
{-# INLINE toListT #-}
toListT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [a]
toListT sh a@(T _ _ v)
  | l == 0 = []
  | otherwise = case routeT sh l a of
      RSlice ao _
        | vLazyElems v, vLength v == l -> vToList v
        | otherwise -> vToList (vUnsafeSlice ao l v)
      RRuns axes ao _ -> build $ \cons nil ->
        runSlicesT axes ao v (\s rest -> foldr cons rest (vToList s)) nil
      RFill axes ao _ -> build $ \cons nil -> elemsT True axes ao v cons nil
  where !l = product sh

-- INLINE: F1, directly fusing: its list is a build, which fold/build fuses
-- with a consumer's foldr where it is inlined.
--
-- The elements of a view of rank 1 and extent k: at stride 1 its slice's list,
-- as 'toListT' on 'RSlice', and at any other stride one loop of its axis.  It
-- is ravel's walk of its outer array.  Through 'toListT', ravel gets 'elemsT''s
-- code compiled into it, which it never runs on unravel's outer array: in
-- a client of ravel alone on GHC HEAD 10.1.20261120 (2026-12-18), Dynamic
-- and Ranked ravel through 'toListT' allocated 16 bytes a call more for each
-- dimension of the inner arrays, and ravel of [400, 500] Storable Doubles ran
-- 1.3% more instructions.  The loop at stride 1 too, in place of the slice's
-- list, ran ravel of large arrays up to 8% more.  The empty view is the empty
-- list, as in 'toListT', which leaves Shaped ravel of an outer extent of 0 no
-- walk: without the guard, ravel of the specialisation benchmark's empty Shaped
-- arrays ran 14 to 19% more instructions a call, on the same compiler and date.
{-# INLINE toList1T #-}
toList1T :: (Vector v, VecElem v a) => Int -> T v a -> [a]
toList1T k (T ss o v)
  | k == 0 = []
  | otherwise = case ss of
      1 : _ -> vToList (wholeOrSliceT o k v)
      s : _ -> build $ \cons nil ->
        let go !i !p
              | i > 0 = vUnsafeWithElem v p (`cons` go (i - 1) (p + s))
              | otherwise = nil
        in  go k o
      [] -> error "toList1T: violated contract: rank 0"

-- Unmaterialized: as 'Route' is.
-- | The contiguous slice of its vector holding exactly the elements a view
-- accesses: its start and its length, EmptyRange where it found it accesses
-- none, or NoRange; each function returning one says in its comment when it
-- returns NoRange.  EmptyRange is told apart for 'rnfViewT' alone, every other
-- client taking it as NoRange: the functions returning one meet an extent of 0
-- in tests they make anyway.
data Range = Range !Int !Int | EmptyRange | NoRange
  deriving (Eq, Show)

-- INLINE: Range, A3: it returns the Range its callers take apart.
--
-- The start and length of the contiguous slice of the vector holding exactly
-- the elements the array accesses, broadcasts and overlapping windows included,
-- EmptyRange if it accesses no element, and NoRange if it skips one.  Over the
-- axes sorted as 'unorderedRouteT' sorts them, innermost first by absolute
-- stride, the array accesses one contiguous slice if each stride is at most one
-- more than the reach of the axes inside it.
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

-- INLINE: A3: its result is what one of its three continuations makes.
--
-- Of two views of the shapes given: differ where the shapes differ, else
-- range lo n where the second has the first's strides and the first reads
-- the n elements from lo ('readRangeT'), else none.  The first extents are
-- compared before the rest of either list is matched: matching the shapes
-- and the strides whole and then comparing the shapes again cost two rank-2
-- shapes differing there about 140 instructions more on GHC HEAD 10.1.20261120
-- (2026-12-16).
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
          -- inline: called here as elsewhere, inlined in the last phase
          -- alone, == of some small arrays runs 2 or 3 instructions more.
          then fromRange (inline range3T n1 s1 n2 s2 1 1 ao)
          else none
      _ | sh1 /= sh1' -> differ
        | strides x == strides y -> fromRange (readRangeT sh x)
        | otherwise -> none
  where -- INLINE: with readRangeT's loop as its argument, a call returned
        -- the Range built, 24 bytes at rank 5.
        {-# INLINE fromRange #-}
        fromRange (Range lo n) = range lo n
        fromRange _ = none
shapesRangeT differ none range sh sh' x y
  | sh /= sh' = differ
  | strides x == strides y = case readRangeT sh x of
      Range lo n -> range lo n
      _ -> none
  | otherwise = none

-- INLINE: Range, A3: it returns the Range its callers take apart.
--
-- readRangeT of the first view where the second, of the same shape, has its
-- strides, and NoRange where it has not.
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
-- stride 1: a view of the canonical strides reads all of one part, an axis of
-- extent 1 or stride 0 reaches nothing, and the axes read one part if each
-- stride is at most one more than the reach of the axes of smaller strides,
-- equal strides ordered by position.
--
-- INLINE [0], and not INLINE, so that the simplifier meets a call in its runs
-- before the last phase: with INLINE it simplified the test in each of them,
-- and GHC took 12% more instructions compiling this module and a third more
-- compiling Data.Array.Convert (GHC HEAD 10.1.20261120, 2026-12-27).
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
-- strides no walk steps by: which dimensions those are, and the shape and the
-- view of the rest.
--
-- The rest is kept by a loop, not by comprehensions over zip: with those,
-- on GHC HEAD 10.1.20261019 (2026-10-24), where the zips fused, the maps,
-- the conversions, compare, and the boxed rnf and unravel ran 49 to 218
-- instructions a call more at the small size where they moved, 3.7 to 9.7%,
-- and 45 to 138 fewer of an empty array, 3.6 to 6.2%, unravel 2 more.  The
-- loop builds each list whole, forcing its tail before consing onto it: with
-- the lists built lazily, on GHC HEAD 10.1.20261019 (2026-10-23), those took
-- up to 1.08 times the instructions at the small size, and the boxed rnf of
-- an empty array 0.94 to 0.95 times.  The flags are built so too, each forced
-- as it is consed: by zipWith, each flag and each tail a thunk, on GHC HEAD
-- 10.1.20261120 (2026-12-10) the boxed rnf of a view no range serves, an empty
-- one included, and the maps and conversions of a non-empty one ran 80 to 95
-- instructions and allocated 64 bytes a dimension more.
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
-- Point-free, for the reason at badShape.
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
constantT sh x = T (map (const 0) sh) 0 (vSingleton x)

-- | Materialize a strided view in row-major order, checked.  The arguments
-- are the view's axes (as t'Axes', as 'canonicalizeT' gives them), the
-- offset, the total element count and the source vector.  The contract, which
-- 'vUnsafeFillStrided' relies on and this function checks before calling
-- it: every extent in the axes is positive, the count is their product, and
-- every element the axes address from the offset lies in the source vector,
-- which 'checkedT' checks.  A call that breaks it fails here with an error
-- saying "violated contract", where 'vUnsafeFillStrided', whose vector-backed
-- instances check none of it but for an assertion of a positive count that an
-- optimised build drops unless asserts are kept, would read outside the source
-- or write outside the result, which can corrupt memory.  The operations of the
-- array modules call 'vUnsafeFillStrided' directly, on axes taken from a view
-- that keeps the contract already.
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

-- | The @T@ given, if with the shape given it meets the contract of the type
-- t'T'.  One that breaks it fails here, with an error saying "violated
-- contract" and which part it breaks, where an operation on it could return
-- a wrong result, read outside the vector or crash.  This is for code that
-- builds a @T@ by hand: the operations of the array modules rely on
-- the contract and do not call it.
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

-- The vector in a new one of its length, copied into once: vector's
-- 'Data.Vector.Generic.force' fills a new Storable or unboxed vector with zeros
-- before it copies into it (https://github.com/haskell/vector/issues/571), and
-- 'vConcat' of the one vector takes it boxed, in a list.
{-# INLINE genericForce #-}
genericForce :: VG.Vector w a => w a -> w a
genericForce v = VG.create $ do
  out <- VGM.unsafeNew (VG.length v)
  VG.unsafeCopy out v
  return out

-- A vector of n elements, the ith what the action at i returns, written as the
-- action returns it: unevaluated where the vector stores an element so, as a
-- boxed vector and vector's DoNotUnboxLazy do.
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

-- The map and the zips of the vector instances: each element read by the
-- mode given first, and each result written as the function gives it, by
-- 'genericZipLoop'; the defaults of 'vMap' and 'vZipWith' and the Storable
-- instance say why.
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

-- The element at an index in bounds, handed on as unsafeIndexM reads it,
-- without the thunk of the read that unsafeIndex would leave in a list
-- of a view's elements ('elemsT').  Not forced: an element of vector's
-- DoNotUnboxLazy can be undefined.
{-# INLINE genericUnsafeWithElem #-}
genericUnsafeWithElem :: VG.Vector w a => w a -> Int -> (a -> r) -> r
genericUnsafeWithElem v i k = case VG.unsafeIndexM v i of Box x -> k x

-- A vector of n elements, the ith g i, each forced before it is written:
-- vector's write stores a DoNotUnboxLazy element as it is given.
{-# INLINE genericGenerate' #-}
genericGenerate' :: VG.Vector w a => Int -> (Int -> a) -> w a
genericGenerate' !n g = genericZipLoop (max 0 n) (\ i -> return $! g i)

-- | How the walks over views read their vectors' elements, as the instances'
-- zips read them, for the reasons at them: forced, at Storable vectors,
-- or as stored.
data ReadMode = ReadForced | ReadAsStored

-- An element of a vector, read as the mode says, in the monad of a loop that
-- writes, or in vector's Box, which a case takes apart.
{-# INLINE readAtT #-}
readAtT :: (VG.Vector w x, Monad m) => ReadMode -> w x -> Int -> m x
readAtT ReadForced v i = let !x = VG.unsafeIndex v i in return x
readAtT ReadAsStored v i = VG.unsafeIndexM v i

-- The zips of views of one shape, each given as a T, into a vector in row-major
-- order by one walk over the shape that reads each view at its own strides, so
-- that no view is filled: the outer dimensions by recursion, the innermost by
-- a loop, one counter over slices where every view's stride there is 1.  Each
-- element is read by the mode given first, as the instance's zips read it,
-- and each result written as the vector stores it.
--
-- The walk takes the extent and the strides of the dimension it walks as Ints,
-- apart from the lists of the dimensions within it, so that writing a row takes
-- no list apart, for the zips of many short rows.  The rows are counted down,
-- so that the walk need not keep their number too.
--
-- The second equation leaves out a dimension of extent 1, the one outside it
-- taking its place.  Its max changes nothing, but without it the equation would
-- end in a call of the walk, and GHC compiles a function with such a call as
-- a loop, which loads all its arguments at every entry: on GHC HEAD
-- 10.1.20261120 (2026-12-28), 2 instructions a row more at the zips of two
-- views and 17 at those of five, whether or not an extent is 1.
--
-- Here alone, the third equation walks the last two dimensions, passing
-- the walk of each row empty lists, which on GHC 10.1 saves the zips of two
-- views some instructions a row; the zips of more views were cheaper without
-- it.  The last equation is for strides not one per dimension, which no T has.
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
        error "genericZipWithStrided: not one stride per dimension"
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
        error "genericZipWith3Strided: not one stride per dimension"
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
        error "genericZipWith4Strided: not one stride per dimension"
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
        error "genericZipWith5Strided: not one stride per dimension"
  case (sh, ss1, ss2, ss3, ss4, ss5) of
    (!n : ns, !t1 : ts1, !t2 : ts2, !t3 : ts3, !t4 : ts4, !t5 : ts5) ->
      () <$ go ns ts1 ts2 ts3 ts4 ts5 o1 o2 o3 o4 o5 0 n t1 t2 t3 t4 t5
    _ -> () <$ go [] [] [] [] [] [] o1 o2 o3 o4 o5 0 1 0 0 0 0 0
  return out

-- The map of a view, given as its shape and T, into a vector of a type of
-- the vector package's, possibly another, in row-major order by one walk as
-- 'genericZipWithStrided' walks, filling nothing: for 'vMapStrided' and for the
-- conversions between the vector types.  Its first argument, the read mode,
-- is 'ReadForced' for a Storable vector's view alone, and only there is a run
-- of stride 1 walked by one counter over slices, whose
-- addresses hold their offsets: on GHC HEAD 10.1.20261019 (2026-10-23) that
-- loop took 11% more instructions at Unboxed on runs of [400, 500], whose
-- slices keep their offsets apart, and at boxed its own application of f kept
-- f out of line, 1 to 7% more at every view of [400, 500], those 'vMap' takes
-- included, and with -fspec-constr as much on 2026-10-24; the zips take it at
-- every kind, where without it Unboxed zips took up to 1.47 times
-- the instructions.
--
-- The walk takes the extent and the stride of its dimension as Ints, as that
-- of 'genericZipWithStrided' does, and counts the rows down.
--
-- Where its second argument, given the extent and the stride of the innermost
-- dimension, is True, the rows of the last two dimensions are written by one
-- loop, the element loop inside, instead of by a call of the walk a row, which
-- costs some 35 instructions.  Between vectors that evaluate and allocate no
-- element, the one loop is ahead at rows of any length, but for long rows
-- of stride 1 under 'ReadForced', which the walk reads as slices.  Where an
-- element's read or its result is a call or an allocation, the one loop takes 2
-- to 7 instructions more an element, GHC reloading after it all that the loop
-- keeps, the rows' variables too, and each kind of vector has a length up to
-- which it is ahead (GHC HEAD 10.1.20261120, 2026-12-28).
--
-- The Storable and Unboxed instances pay that under a function GHC does not
-- know, which they cannot tell from one it does: rows of 150 elements written
-- each by a call took 0.79 of the instructions under such a function, but 1.04
-- under a known one, and 1.14 on rows of 32.
{-# INLINE genericMapStrided #-}
genericMapStrided :: (VG.Vector v a, VG.Vector w b)
                  => ReadMode -> (Int -> Int -> Bool) -> (a -> b) -> ShapeL
                  -> T v a -> w b
genericMapStrided mode oneLoop f sh (T ss1 o1 v1) = VG.create $ do
  out <- VGM.unsafeNew (product sh)
  let go [] _ !p1 !pos !n !t1
        | ReadForced <- mode, t1 == 1 =
            let !s1 = VG.unsafeSlice p1 n v1
                !so = VGM.unsafeSlice pos n out
                unit !k | k >= n = return (pos + n)
                        | otherwise = do
                            x1 <- readAtT mode s1 k
                            VGM.unsafeWrite so k (f x1)
                            unit (k + 1)
            in  unit 0
        | otherwise = inner pos p1
        where !oEnd = pos + n
              inner !o !q1
                | o >= oEnd = return o
                | otherwise = do
                    x1 <- readAtT mode v1 q1
                    VGM.unsafeWrite out o (f x1)
                    inner (o + 1) (q1 + t1)
      go [!n2] [!t2] !p1 !pos !n !t1
        | oneLoop n2 t2, n > 0 = stepRows p1 pos
        where !end = pos + n * n2
              !back = t1 - n2 * t2
              stepRows !q !o
                | o >= end = return o
                | otherwise = inner (o + n2) o q
              inner !oEnd !o !q1
                | o >= oEnd = stepRows (q1 + back) o
                | otherwise = do
                    x1 <- readAtT mode v1 q1
                    VGM.unsafeWrite out o (f x1)
                    inner oEnd (o + 1) (q1 + t2)
      go (!m : ns) (!u1 : ts1) !p1 !pos !n !t1 = outer n p1 pos
        where outer !k !q1 !o
                | k <= 0 = return o
                | otherwise = do
                    o' <- go ns ts1 q1 o m u1
                    outer (k - 1) (q1 + t1) o'
      go _ _ _ _ _ _ =
        error "genericMapStrided: not one stride per dimension"
  case (sh, ss1) of
    (!n : ns, !t1 : ts1) -> () <$ go ns ts1 o1 0 n t1
    _ -> () <$ go [] [] o1 0 1 0
  return out

-- INLINE: F1, directly fusing: it consumes its list once, by a foldr, which
-- fold/build fuses with a producer's build where it is inlined.
--
-- The concatenation for 'vUnsafeConcatViewsN': 'genericUnsafeConcatN' with each
-- view written at its place in the result by 'writeViewT', by the fill given
-- first, the instance's wrapper of 'genericUnsafeFillStridedInto'.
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

-- The function folded over a vector's elements from the index given on, from
-- the value given, over the indices in the order of vector's foldl', each
-- element read by the mode given first.
{-# INLINE genericFoldlFrom #-}
genericFoldlFrom :: VG.Vector w a
                 => ReadMode -> Int -> (b -> a -> b) -> b -> w a -> b
genericFoldlFrom mode !i0 f z v = go z i0
  where !n = VG.length v
        go !acc !i | i >= n = acc
                   | otherwise = case readAtT mode v i of
                       Box x -> go (f acc x) (i + 1)

-- The function folded over a non-empty vector from its first element, over the
-- indices in the order of vector's foldl1', each element read forced.
{-# INLINE genericFoldl1 #-}
genericFoldl1 :: VG.Vector w a => (a -> a -> a) -> w a -> a
genericFoldl1 f v =
  let !x0 = VG.unsafeIndex v 0 in genericFoldlFrom ReadForced 1 f x0 v

-- The left fold of 'genericFoldlFrom' over all the elements, each read
-- as stored, walking the vector's tail rather than an index.
{-# INLINE genericFoldlTail #-}
genericFoldlTail :: VG.Vector w a => (b -> a -> b) -> b -> w a -> b
genericFoldlTail f z v0 = go z v0
  where go !acc !v | VG.null v = acc
                   | otherwise = case VG.unsafeIndexM v 0 of
                       Box x -> go (f acc x) (VG.unsafeTail v)

-- The maximum and the minimum by 'genericFoldl1'.  No reduction here passes an
-- empty vector; another caller's fails as vector's maximum and minimum do.
{-# INLINE genericMaximum #-}
genericMaximum :: (VG.Vector w a, Ord a) => w a -> a
genericMaximum v | VG.null v = VG.maximum v
                 | otherwise = genericFoldl1 max v

{-# INLINE genericMinimum #-}
genericMinimum :: (VG.Vector w a, Ord a) => w a -> a
genericMinimum v | VG.null v = VG.minimum v
                 | otherwise = genericFoldl1 min v

-- Whether every element, and whether any, satisfies the predicate, each read
-- by index, by the mode given first.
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

-- The measured-fastest fill for 'vUnsafeFillStrided', written into a buffer
-- from a position, so that 'vConcatPadN' and 'vUnsafeConcatViewsN' can fill a
-- view in place: an odometer recursion over the outer dimensions with the input
-- offset stepped additively, the innermost outer level fused into a dedicated
-- loop over the innermost runs, and the innermost-run fill unrolled by two
-- with its bound on the output cursor, so it is sound for zero and negative
-- strides, or, from a run length the instance picks, each run at stride 1
-- copied whole. The recursion walks the outer levels as a 'Nest' built over
-- them innermost first, each level holding its 'Axis'.
--
-- Two zero-stride conditions sit inside it, neither decided per element:
-- an innermost run at stride 0, decided once a fill, reads its one element
-- once and stores it, and an outer level of stride 0, decided per level of
-- the odometer, fills the block below it once and copies it onto the level's
-- remaining positions by doubling.  Given canonical dimensions ('routeT') the
-- conditions fire wherever they can; given any other dimensions the fill is
-- still correct.
--
-- A run at stride 1 of @copyRun@ elements or more is copied whole, by one
-- 'VG.unsafeCopy' a run.  The copy rides on the stride-1 branch below, which
-- already re-derives 'RRuns' from the axes; that hack is what lets each
-- instance pick @copyRun@ and tune the copy per kind of vector.  A copy is
-- a call that moves a run's bytes many at a time, so it costs about as much
-- a run at any length up to some hundreds of bytes, and a step moves one
-- element of whatever size, so it costs by the element: the cut is a count
-- of elements.  A boxed element's store pays GHC's write barrier besides, a
-- store to the array's header, a card marked and a test for the nonmoving
-- collector, which the copy pays once a run; Storable and Unboxed stores pay
-- no barrier.  Boxed vectors copy runs of 5 elements or more: on GHC HEAD
-- 10.1.20260918 (2026-10-05), on 200000 elements, the copy was 1.2 times faster
-- than the stepping loop on runs of 6 and 3.4 times on runs of 1000 or more,
-- and level with it on runs of 4.  Storable and Unboxed vectors copy runs of 16
-- elements or more: on GHC HEAD 10.1.20261120 (2026-12-17), in views of 200000
-- elements and of 8 runs, a copy of every run of 16 to 63 elements (16 to 24
-- at Complex Doubles) took 0.11 to 0.91 of the stepping loop's time, and at
-- 8-byte Storable elements 0.85 to 0.99 of it, but as long on runs of 16 and
-- 20 in views of 200000.  On longer runs of Doubles on the same compiler, in
-- views of 20000 and 200000, a copy of every run was faster than the loop on
-- runs of 64 to 256 and as fast or up to 37% slower on runs of 384 to 4096, the
-- loss being glibc's `rep movsb`, which its memcpy uses from 2112 bytes; on GHC
-- HEAD 10.1.20260918 (2026-10-05), in views of 10000000 to 100000000 Doubles,
-- it was up to 10% slower on runs of 4096 to 1048576 and faster past glibc's
-- non-temporal threshold of 24 MiB.  Measured on Zen 3.
--
-- The count must be positive, as 'genericUnsafeFillStrided' asserts: a
-- zero-stride innermost run reads its one element, and a zero-stride level
-- writes its innermost run or block, before reading the extent, so a zero
-- extent would read past the source or write into an empty result.  Every entry
-- point of this module returns the empty vector or list before routing an empty
-- view here, and a caller of 'vUnsafeFillStrided' from outside owes the same,
-- as part of the contract 'fillStrided' checks.
--
-- Written once against 'Data.Vector.Generic', which supplies
-- the mutable machinery orthotope's own 'Vector' class deliberately does
-- not; each vector-backed instance reuses it verbatim.  Ported
-- bang-for-bang from the fastest fill of the micro-benchmark preserved
-- at https://github.com/Mikolaj/orthotope/tree/4fa12a2e2e47feb44218f44473c59de6e60966fa/micro-regime3/
-- as of the commit "Read the runs' elements as genericFillStrided does" (the
-- bang patterns are part of what was measured), but for the count's bang, whose
-- removal shrinks the -O1 Core, and for the copied run; one choice made for the
-- NCG, marked at the line it is on, costs -fllvm a little.
--
-- The implementation is similar to what once was in orthotope file
-- FastReshape.hs (a Storable-only odometer flatten behind an unsafeCast to
-- Double or Float, never in the cabal file, removed once subsumed by this).
--
-- INLINABLE, so that a client module specialises the fill at most once per
-- instance of 'Vector' and element type instead of inlining it at
-- every call.  Exposing it instead by -fexpose-overloaded-unfoldings,
-- with no pragma, waits until clients routinely build with
-- -fspecialise-aggressively, without which they specialise only what is
-- marked INLINABLE, and until GHC's exitification in this module stops
-- leaving the exposed loop's exit holding the boxed cursors, which a
-- client's specialisation then keeps boxed: a box an element, as seen with
-- GHC HEAD 10.1 (https://gitlab.haskell.org/ghc/ghc/-/work_items/27893).
{-# INLINABLE genericUnsafeFillStridedInto #-}
genericUnsafeFillStridedInto :: forall w a s. (VG.Vector w a)
                             => Int -> Axes -> Int -> w a
                             -> VG.Mutable w s a -> Int -> ST s ()
genericUnsafeFillStridedInto !copyRun (Axes stInner nInner outerAxes) !ao !v
                             !out !start = do
    let -- The stepping run, an innermost run at nonzero stride: the
        -- source cursor advances by the stride, the fill unrolled
        -- by two.  The run bodies are INLINE so that inlining at their
        -- sites in 'walk' is the source's property and not a size
        -- threshold's.  Each element is read by 'VG.unsafeIndexM' and
        -- then stored: 'VG.unsafeIndex' as the store's argument would
        -- leave in a boxed result a thunk holding the source vector.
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
                -- steps twice by st instead of once by a doubled stride: one
                -- live value fewer, which is what lets the NCG's allocator
                -- keep the output base in a register instead of reloading it
                -- twice a pair.  Worth 5 to 25% of the fill's instructions
                -- there, most at long innermost runs; -fllvm needs neither,
                -- keeps two induction variables and loses 1 to 8%.  A
                -- workaround for the NCG's linear register allocator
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
        -- The broadcast run, the innermost run at stride 0: its one
        -- element read once, then the stores, unrolled by two as
        -- the stepping run is.  Without the unroll, a store and a
        -- compare per element read 1.20 of the stepping run serving
        -- the broadcast, a read and a store per element unrolled by
        -- two, at an innermost run of two elements; unrolled, the
        -- hoisted read wins.  The read is by 'VG.unsafeIndexM', which
        -- also keeps such a thunk out of a boxed result.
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
          -- 'VG.elemseq' evaluates x before the stores as far as storing it
          -- would, by its documentation, so that an unboxed x is read into
          -- a register once, and leaves a boxed one unforced.
          -- Specialization should simplify it to 'seq' or to
          -- nothing; where it does not, as in an instance polymorphic in
          -- 'Unbox a', it stays a call through the dictionary, which only the
          -- Core of a caller's own call at its concrete arrays shows.
          -- TODO: vector-0.13.2.0's elemseq for DoNotUnboxLazy is seq, against
          -- its documentation (https://github.com/haskell/vector/issues/575),
          -- so this copy forces such an element, as
          -- README's Evaluation section says.  Once vector fixes it, check
          -- that the copy leaves the element unforced, and remove this TODO
          -- and README's exception for it.
          VG.elemseq v x (inner outPos)
        -- A zero-stride outer level: everything below it repeats
        -- verbatim, so the block below is filled once and copied to
        -- the level's remaining n - 1 positions.  Zero levels compose,
        -- the topmost firing and the ones below it falling inside the
        -- one block it fills.  The block at src, already written, to n
        -- copies in all: each pass copies everything written so far
        -- onto what follows, so the length doubles and the last pass
        -- is clipped.  One copy per block read 2.3 of the stepping run
        -- refilling the level on 200000 copies of 24 bytes; by
        -- doubling, the copy wins.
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
        -- @n@ blocks of @blk@ elements, each written by @body@ at a
        -- base offset @st@ on from the last, or at stride 0 the first
        -- copied: the fused level's innermost runs and every level
        -- above them.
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
              -- Where a client specialises the fill rather than
              -- inlining it, the specialised copy meets full laziness
              -- before any simplification, and a loop that mentions
              -- nothing 'run' binds is floated out of 'run' and becomes a
              -- heap closure, 56 to 80 bytes a call
              -- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27894).
              -- This one mentions st, of the Axis that 'run' takes out of
              -- its Nest, which is why Fused holds the innermost
              -- level's, so it stays in 'run' and becomes a join point.
              -- Bounding it by an end computed from outPos does the
              -- same with a loop one instruction shorter, which on Zen 3
              -- ran slower where the innermost runs are two elements
              -- long.
        -- The nest built over the outer axes, innermost first: the fused
        -- level's innermost runs at its core and each level above a loop of @n@
        -- blocks of @blk@ elements around the nest below it, as data so that
        -- each level is a known call of 'run', where closures lose.  A loop
        -- of its own with the block size banged, where at -O1, which leaves
        -- SpecConstr off, a 'foldl'' over a pair carried it boxed, an 'I#' a
        -- level: 16 bytes a level and up to 58 instructions a call less.
        buildNest :: Nest -> Int -> InnerFirst -> Nest
        buildNest inner !blk axes = case innerFirst axes of
          [] -> inner
          axis@(Axis _ n) : rest ->
            buildNest (Level axis blk inner) (n * blk) (InnerFirst rest)
        -- The run body a static argument, so that each use below
        -- inlines it with the body known, and the choice between the
        -- bodies is made once per fill, never per innermost run.
        {-# INLINE walk #-}
        walk :: (Int -> Int -> ST s ()) -> ST s ()
        walk writeRun = case innerFirst outerAxes of
          [] -> writeRun start ao
          axis0@(Axis _ n0) : outer ->
            let run :: Nest -> Int -> Int -> ST s ()
                -- The innermost runs' loop has no register to spare, and two
                -- things nothing enforces keep it from spilling one every two
                -- elements: it advances by 'nInner' itself, where a field
                -- equal to it is one value more, and it sits in 'run', a
                -- function the fill calls, where inlined into the fill's
                -- body the result's buffer and length stay live across it
                -- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27737).
                -- Each broke in a variant, 6.5 to 22% more instructions on
                -- views that take 'RFill'.
                run (Fused axis) !outPos !baseOff =
                  level writeRun axis nInner outPos baseOff
                run (Level axis blk inner) !outPos !baseOff =
                  level (run inner) axis blk outPos baseOff
            in  run (buildNest (Fused axis0) (n0 * nInner) (InnerFirst outer))
                    start ao
    -- Contiguous runs, at stride 1, get a walk of their own: copied whole
    -- from the instance's @copyRun@ on, and below it stepped with the stride
    -- known to be 1 there and not a value 'run' holds, which, where a client
    -- specialises the fill rather than inlining it, measured a word a call less
    -- and, at boxed and Unboxed elements, an instruction or more an element,
    -- on large views 6 to 10%, before the copy took the longer runs.  The test
    -- @stInner == 1@ makes it known, not the literal: with 'stInner' in its
    -- place, a client compiled the same code on GHC HEAD.
    if stInner == 0 then walk writeRunSet
    else if stInner == 1 then
      if nInner >= copyRun then walk writeRunCopy else walk (writeRunStep 1)
    else walk (writeRunStep stInner)

-- The fill into a vector of its own, with a copy of the walk of its own,
-- inlined, so that it writes a buffer it knows to start at offset 0: out of
-- line, writing a buffer at an offset given, which Unboxed and boxed mutable
-- vectors carry and Storable ones do not, force of a large strided view ran
-- 12.55 instructions an element where 8.55 at Unboxed and 51.69 where 49.69
-- boxed on GHC HEAD 10.1.20261019 (2026-10-23).  With -fspec-constr too:
-- on 2026-10-24 it ran 12.55 where 8.55 at Unboxed and 48.05 where 46.04
-- boxed, as at -O1, allocating 8 bytes a call more at both, though at both
-- boxed toVector of [400, 500], summed, ran up to 8 an element fewer out
-- of line.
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
-- The vector-backed instances' 'vFromListExactN': one foldr writes the list
-- into a buffer of n elements and stops at an element past n.  The loop
-- returns the count's excess over n, or 1 where the list is longer, not
-- the count: returned in a Left as it is, the count stays boxed in the loop,
-- an I# allocated an element, on GHC 9.6.7 to HEAD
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
-- The vector-backed instances' 'vFromListN': one foldr writes at most n
-- elements of the list into a buffer of n, reaching no cell past the nth,
-- as 'take' reaches none, and keeps the elements written where the list is
-- shorter.  Against vector's fromListN, which takes its list apart by case and
-- so fuses with no producer (https://github.com/haskell/vector/issues/578), on
-- GHC HEAD 10.1.20261019 (2026-10-24) the specialisation benchmark's iterateN
-- allocated 8 bytes an element where 104 at Storable and Unboxed, and 48 where
-- 104 at boxed, at [400, 500], and ran 0.07 and 0.56 of its instructions there,
-- with -fspec-constr as well; traverseA, traverse and sequenceA ran 0.93 to
-- 0.98 of their instructions and allocated 64 to 80 bytes a call less at [3, 3]
-- and of an empty array.
--
-- The length is tested first, on the evaluated n, so that an empty list
-- allocates an empty buffer and nothing else.  With the buffer of max 0 n
-- allocated first, a constant n (a Shaped array's) leaves that max, the
-- allocation's two bound tests and the test of n as top-level constants entered
-- at every call; a test of an unevaluated n is one such constant too.  On GHC
-- HEAD 10.1.20261120 (2026-12-16) this form ran an empty Shaped traverseA at
-- Storable and Unboxed 12 to 35% fewer instructions, and traverseA, traverse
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
-- The concatenation for 'vUnsafeConcatN': one buffer of the length given,
-- each vector copied into it as the list yields it, by one 'foldr', so that a
-- vector dies young and a list a 'build' produces is never built.  The vector
-- package's concat walks its list twice, for the length and then to copy, so
-- it holds the list and every vector before it copies any and fuses with no
-- producer.  A lone vector is copied too: the equation that returned it kept
-- every list from fusing, and the operations that would hand one over, such as
-- concatOuter of one array, return it uncopied instead.  Without that equation,
-- on GHC HEAD at -O1 on 200000 Doubles at Storable and Unboxed elements,
-- ravel of rows of 8 ran 0.77 to 0.79 of the instructions and allocated 13
-- bytes an element where 24, and rerank over them 0.86 to 0.88, allocating
-- 11 fewer.  With it, on GHC HEAD with loop heads aligned, on 200000 Doubles
-- at Storable and Unboxed elements, at allocation areas of 32 MB and then of
-- 4 MB, pad and rerank both took 0.38 to 0.68 and 0.40 to 0.49 of their time
-- with vector's concat on rows of 2 to 8 elements, rerank allocating 99 to 356
-- bytes an element where it had allocated 110 to 400; on rows of 500 pad and
-- rerank, and pad on a transposed view, took 0.79 to 1.00 and 0.81 to 0.94;
-- and concatOuter took 0.87 to 1.10 and 0.90 to 0.93 on four transposed views,
-- running as many instructions.  Against vector's concat on GHC HEAD
-- 10.1.20261019 (2026-10-24), with vector patched as issues 570, 571 and 575
-- propose, the specialisation benchmark's rotate at Storable and Unboxed
-- elements allocated up to 56 bytes a call less at -O1 and with -fspec-constr
-- alike, running with -fspec-constr from 54 fewer to 49 more instructions, and
-- append, concatOuter and ravel allocated and ran as many.  Neither
-- concatenation fuses with a consumer that streams the result: none of vector's
-- fusion rules fired in clients streaming what pad, concatOuter or rerank
-- return, compiled by GHC HEAD at -O1 or -O2.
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

-- A fill of a view, given as its axes, offset, count and vector, into
-- a buffer from a position: the vector instances' own, for 'writeViewT'.
type FillInto w a =
  forall s. Axes -> Int -> Int -> w a -> VG.Mutable w s a -> Int -> ST s ()

-- The fill into a buffer of the vectors whose mutable vectors carry an
-- offset, boxed and Unboxed ones: a view of runs of copyRun elements or more
-- copied run by run straight into the buffer, and any other filled apart by
-- the allocating fill and copied in.  Filled straight in, at an offset the walk
-- is given, pad of the outer dimension of a large strided view of Unboxed
-- Doubles ran 1.35 times the instructions of filling apart and copying, and of
-- a broadcast one 1.29, on GHC HEAD 10.1.20261019 (2026-10-23).
{-# INLINE genericFillInto #-}
genericFillInto :: (VG.Vector w a) => Int -> FillInto w a
genericFillInto !copyRun axes@(Axes st n _) !ao !l !v out !p
  | st == 1 && n >= copyRun =
      genericUnsafeFillStridedInto copyRun axes ao v out p
  | otherwise = VG.unsafeCopy (VGM.unsafeSlice p l out)
                              (genericUnsafeFillStrided copyRun axes ao l v)

-- A view, given as its size, shape and T, written into a buffer of the count
-- given from a position, one slice copied and any other view filled by the fill
-- given, and the position past it.
{-# INLINE writeViewT #-}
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
-- The concatenation for 'vConcatPadN': 'genericUnsafeConcatN' with the runs
-- of padding set in the buffer and each view written by 'writeViewT'.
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

-- The update for 'vUnsafeUpdateOwned': the vector thawed without a copy and
-- each update written in turn, so that the last of a repeated index stays, as
-- in 'Data.Vector.Generic.//'.  Sound only for a vector nothing else holds.
{-# INLINE genericUnsafeUpdateOwned #-}
genericUnsafeUpdateOwned :: VG.Vector w a => w a -> [(Int, a)] -> w a
genericUnsafeUpdateOwned v us = VG.create $ do
  mv <- VG.unsafeThaw v
  mapM_ (\ (i, x) -> VGM.write mv i x) us
  return mv

-- The default of 'vUpdate': as 'genericUnsafeUpdateOwned' on a copy
-- that 'VG.thaw' makes into memory it does not fill first, where
-- 'Data.Vector.Generic.//' copies through clone, which fills a new
-- Storable or unboxed vector with zeros before it copies into it
-- (https://github.com/haskell/vector/issues/571).
{-# INLINE genericUpdate #-}
genericUpdate :: VG.Vector w a => w a -> [(Int, a)] -> w a
genericUpdate v us = VG.create $ do
  mv <- VG.thaw v
  mapM_ (\ (i, x) -> VGM.write mv i x) us
  return mv

-- The outer levels of a view as 'genericUnsafeFillStrided' walks them: the
-- fused level's innermost runs, or a level of @n@ blocks of @blk@
-- elements at stride @st@, stride 0 copying the first, @st@ and @n@
-- the outer axes list's own 'Axis'.  A hand-rolled strict list, the
-- loop nest as data, holding the 'Axis' for readability and a word less
-- a level: up to 16 bytes a call, and nothing else measurably.  The
-- fragility 'Axes' records does not bite here: the box is the list's
-- own, built before the loop, and 'run' and 'level' only take it apart;
-- a consumer that had to build one would bring the allocation back into
-- the loop.  'Fused' holds the innermost outer level's 'Axis' too, so
-- that the loop over it mentions what 'run' takes apart
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27894).
data Nest = Fused !Axis | Level !Axis !Int !Nest

-- Unmaterialized: built where a consumer takes it apart, each binding that
-- takes or returns one inlined: GHC HEAD 10.1.20260918 returns no sum
-- unboxed, so a call out of line on either side builds it.
-- | The route a non-empty view takes once canonicalized: what its consumer does
-- with it, which is what every consumer of a view in this module dispatches on,
-- some on the view with its axes reordered.  A view of no elements
-- (@product sh == 0@) has no route: each consumer answers it before
-- computing one.
--
-- Three constructors: slice the view, walk its runs as slices, or fill a
-- vector from it.  Every route carries the offset it starts at and the count
-- of elements it reads, which is @product sh@, in every caller's hand, so that
-- a consumer takes the route and the vector and nothing beside them; each
-- constructor carries what its way takes and no more, and 'RRuns' serves the
-- lists and the comparisons, 'routeVectorT' filling it as it fills 'RFill'.
--
-- The system is mixed: some patterns of shape and strides are told apart
-- here, as routes, and others, or the same ones again, further down, where
-- 'genericUnsafeFillStrided' tells runs from strided views by the innermost
-- stride, as 'routeOfT' does, and finds broadcasts, which no route names, in
-- the innermost axis and at each outer level.  The split was made case by case,
-- mostly for speed; no system expressing every pattern as a route was ever
-- built and optimized to compare with it, so nothing shows this one cannot
-- be bettered.  The constructors are limited throughout by what the vector
-- API underneath can express, and their set changes when that API does (e.g.,
-- a reverse copy would give a reversed contiguous view a route of its own).
-- The set does not need to change when a new pattern of shape and strides
-- arrives (e.g., windows whose runs overlap), typically one a newly added
-- array operation produces.  The performance for such new patterns may not be
-- ideal, but the routes are correct, because the uniform run length is uniquely
-- determined for every non-empty canonical view and 'routeOfT' reads the route
-- off it alone; the note at 'runSlicesT' says what the length is and is not.
data Route
  = RSlice !Int !Int
      -- ^ the canonical strides are the natural ones: one contiguous
      -- slice of the vector, at the start and of the count.  Rank 0
      -- lands here: no dimensions, no strides, one element
  | RRuns !Axes !Int !Int
      -- ^ canonical innermost stride 1 under other dimensions:
      -- contiguous runs of the innermost extent, one per canonical
      -- outer index, from the start; the count is not needed to walk
      -- them, and is what they are filled by where one vector is asked
  | RFill Axes !Int !Int
      -- ^ any other canonical view, its uniform run length one: the
      -- conversions to vectors fill it as one vector of the count, from
      -- the start, and 'toListT' and the comparisons walk it an element
      -- at a time

-- The axes are a strict field in 'RRuns' and a lazy one in 'RFill' by
-- measurement: each bang of this module was flipped alone and the -O1
-- Core compared, and the one on the axes of 'RRuns' improved it, where
-- one on those of 'RFill' did not.

-- | An axis as its stride and extent.
data Axis = Axis { axisStride :: !Int, axisExtent :: !Int }

-- SpecConstr leaves 'Axis' alone: under -fspec-constr, which -O2
-- turns on, it would unbox the axis 'sortAxesT' and 'insertAxis'
-- also cons whole, and rebuild a box at each step of the sort.  GHC
-- https://gitlab.haskell.org/ghc/ghc/-/work_items/27628 is that reboxing and
-- https://gitlab.haskell.org/ghc/ghc/-/work_items/21562 the boxity analysis
-- that would prevent it; the annotation is one GHC documents as deprecated.
{-# ANN type Axis NoSpecConstr #-}

-- | Axes innermost first: the orientation 'routeT' and
-- 'unorderedRouteT' write and every consumer of a canonical view reads.
newtype InnerFirst = InnerFirst { innerFirst :: [Axis] }

-- Unmaterialized: a product, which worker/wrapper passes and returns unboxed
-- out of line on GHC HEAD 10.1.20260918, so that only a binding storing one
-- builds it, as 'RRuns' and 'RFill' do.
-- | The canonical axes of a non-empty view: the innermost stride
-- and extent, then the axes outside it, innermost first.  What
-- 'canonicalizeT' takes and returns and 'routeOfT', 'vUnsafeFillStrided',
-- 'elemsT' and the runs walker take, so that none of them has to find the
-- innermost axis in a list.
--
-- In effect a non-empty t'InnerFirst' with a strict head, and the head
-- is two 'Int' fields, unboxed by the type, where an '!Axis' is unboxed
-- only while no consumer keeps its box: as one it measured the same,
-- every consumer taking it apart, and as the head of the list itself,
-- t'InnerFirst' in place of this type, it cost a built t'Axis' and cons a
-- call, 35 to 48 bytes, and more instructions in all but one case.
--
-- The list is strict too, so that every consumer takes it evaluated: lazy,
-- each one evaluated it again, and strict, the specialisation benchmark ran up
-- to 5.5% fewer instructions a call on small arrays, on GHC HEAD 10.1.20261120
-- (2026-12-17).
data Axes = Axes !Int !Int !InnerFirst

-- INLINE: Route, A3: it returns the Route its callers take apart.
--
-- @routeT sh l a@, the route of the view of @a@ at shape @sh@ as it is,
-- requires one stride in @a@ per dimension of @sh@, @l == product sh@
-- and @l > 0@; on other arguments it fails or returns a wrong route.
--
-- It canonicalizes the view on the way.  The invariant, holding
-- before and after: for an array of shape @sh@ and strides @ats@ over
-- a vector at some offset, the canonical axes describe, over the same
-- vector and offset, an array with the same row-major element sequence
-- --- the array's elements listed with the last index varying fastest,
-- the order 'toVectorT' materializes.  Two rewrites keep it: drop the
-- dimensions of extent 1, which contribute @0 * stride@ to every index
-- whatever their stride; then merge each adjacent pair of dimensions
-- where @st_outer == n_inner * st_inner@, the index sum's own
-- distributivity, so it holds for negative strides too.  After it no
-- extent is 1 and no adjacent pair satisfies that equation.
--
-- So a dense array (its elements filling a contiguous piece of the
-- vector in row-major order) has the natural strides at whatever rank
-- it was given, and a broadcast axis (a dimension of stride 0, all its
-- indices reading one element) adjacent to another has become one with
-- it; what the walks of the innermost dimension are, and are not, is
-- said at 'runSlicesT'.  One pass of O(rank) list work.
--
-- 'routeT' answers a view of one element, rank 0 or every extent 1, as
-- one slice from that count, so no view reaches its last equation and
-- 'canonicalizeT' always meets an axis of extent other than 1.
{-# INLINE routeT #-}
routeT :: ShapeL -> Int -> T v a -> Route
routeT _ 1 (T _ ao _) = RSlice ao 1
routeT (n : ns) l (T (st : sts) ao _) =
  routeOfT ao l (canonicalizeT sts ns (Axes st n (InnerFirst [])))
routeT _ _ _ =
  error "routeT: violated contract: l /= product sh, or too few strides"

-- The merge loop of 'routeT', in the view's order, which the ordered
-- result must keep, its 'Axes' last: first, GHC took each axis of
-- extent other than 1 apart twice.  From the outermost axis on, it merges
-- each kept axis into the one just outside it, carried as its stride and
-- extent, where that one's stride is this one's stride times its extent,
-- drops that one where the merge fails and it is of extent 1, and otherwise
-- puts the kept axis inside it.  The axes are kept innermost first, as
-- 'InnerFirst', so that the innermost axis and the axes outside it are a
-- pattern match wherever a consumer takes them apart.  The loop is out of
-- line, so that its code is not copied wherever 'routeT' is inlined, and
-- takes and returns 'Axes', which worker/wrapper passes and returns unboxed;
-- returning the merged list instead cost a built innermost axis and cons a
-- call, 48 bytes, and a 'Maybe' of the merged axes, 63 to 240 bytes.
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
-- The route of a view given as its canonical axes, at a start offset
-- and of an element count, the innermost axis as its stride and
-- extent and the axes outside it innermost first: 'routeT' reads it
-- for the view as it is and 'unorderedRouteT' for the view with its
-- axes reordered, each where its merge loop ends, and each answers a
-- view with no canonical axis, one element, as one slice itself.
--
-- Decided on the canonical axes alone ('routeT'), so a unit
-- dimension's arbitrary stride and a reshape's appended dimensions do
-- not decide it, and the underlying vector never does: whether a slice
-- is the whole vector is seen where the vector is handed out
-- ('wholeOrSliceT', 'routeSlicesT').
--
-- The uniform run length of a canonical view is the innermost extent
-- where the innermost stride is 1, and one element otherwise, and the
-- route is that length against the count: all of it, 'RSlice'; less
-- than it, 'RRuns'; one element, 'RFill'.
--
-- Whether the canonical strides are the natural ones is decided by
-- the canonical rank alone, so no stride list is built and compared:
-- natural strides at rank 2 or more are the merge equation of
-- 'routeT' holding at every adjacent pair, and after it no pair
-- satisfies that equation, so a canonical view is natural only at rank
-- 0, or at rank 1 with stride 1.
{-# INLINE routeOfT #-}
routeOfT :: Int -> Int -> Axes -> Route
routeOfT start !l (Axes 1 _ (InnerFirst [])) = RSlice start l
routeOfT start l axes@(Axes 1 _ _) = RRuns axes start l
routeOfT start l axes = RFill axes start l

-- The slices of a view of contiguous runs, one per canonical outer
-- index in row-major order, produced on demand.  The arguments are the
-- canonical axes, the innermost at stride 1 and its extent the run
-- length, the offset of the first run and the vector, then the cons
-- and nil of the 'build' the list entry points are written under, so
-- that a consumer folding the list fuses with the walk, holds no more
-- of the list than it has reached and, stopping early, does no more of
-- the walk.  The walk is 'offsetsT' with the innermost outer axis as
-- its counter, a slice a position.
--
-- Each run that this function gives has the view's uniform run length:
-- the run length of the coarsest partition of the view into equal runs.
-- Each run is an innermost run at stride 1, and a walk stops at each
-- carry.  Thus the canonical dimensions and the start offset give the
-- number of runs and the start of each run.  A longer block of equal
-- runs is not possible, because it contains the first carry.  That one
-- is adjacent only when the merge equation holds, which the canonical
-- form does not permit.
--
-- These runs are not the maximal runs.  A maximal run continues through
-- a carry across two or more axes when that carry is adjacent.  Shape
-- [2,2,2] has such a carry at strides [7,5,1], and at strides [2,0,1],
-- which a stretched unit axis gives.  Thus the maximal runs are a
-- property of the stride values, and the uniform runs are a property of
-- the canonical structure.
--
-- To join two adjacent runs, the walk must compare the start of each
-- run with the end of the run before it.  The walk must also hold one
-- slice until the next run does not extend it.  The flat loop gives
-- each slice to the consumer as soon as the walk reaches it and holds
-- no slice back.  A slice held back is live across iterations, so a
-- join can change the measured cost of the loop.  The join has a cost
-- for each view of runs and a gain only for such strides, so it is not
-- measured.
--
-- The bang on the vector is measured, not style: every use of it sits
-- under the consumer's cons, so without the bang the walk is lazy in
-- it, takes it boxed and re-enters it on every run for its length and
-- address, most of the instructions a run of two elements costs.
{-# INLINE runSlicesT #-}
runSlicesT :: forall v a b. (Vector v, VecElem v a)
           => Axes -> Int -> v a -> (v a -> b -> b) -> b -> b
runSlicesT (Axes _ n (InnerFirst outerAxes)) !start !v cons nil =
  outerOffsetsT outerAxes start (\p rest -> cons (vUnsafeSlice p n v) rest) nil

-- The elements of a non-empty canonical view in row-major order, as the cons
-- and nil of a 'build', an element a position of the axes.  Each element is
-- read by 'vUnsafeWithElem', which leaves forcing it to the consumer at a boxed
-- vector and forces it where the instance's elements cannot be undefined.  The
-- vector is banged as in 'runSlicesT'.
--
-- The walk is a loop of rows, each a loop of its elements, and under two outer
-- axes or more the odometer of 'offsetsT' is stepped once the innermost of
-- them runs out.  With the innermost axis as the counter of 'offsetsT', it
-- is stepped at the end of every row, out of line, and allocates a level of
-- itself for every row.  On GHC HEAD 10.1.20261120 (2026-12-17), Storable sumA
-- of the specialisation benchmark's large view of rows of 2 elements at stride
-- 2 (sumA.stride2) ran 30398 instructions a call that way and allocated 20256
-- bytes, and by the loop of rows 10483 and 256; of its large view in windows of
-- two (toList.stride2.rank3), with two outer axes, Storable toList ran 81960
-- and allocated 60064, and runs 47171 and allocates 20144 (2026-12-20).
--
-- The arms of one outer axis and of none both call 'rowsUnder', a join point
-- holding the one loop: bound above the case, the loop was a function allocated
-- at every walk of a consumer that does not return the fold, as 'reduceT' does
-- not, and a loop in each arm compiled the walk again in every polymorphic
-- consumer.
--
-- The flag, a constant at every caller, says whether the tail of the list
-- of outer axes is matched before the axis at its head.  All callers but
-- 'routeFoldT' have it so: with the axis first, toList and reduce of small
-- views of one outer axis ran up to 4 instructions a call more, on GHC HEAD
-- 10.1.20261120 (2026-12-20).  'routeFoldT' has the axis first: with the tail
-- first, productA of one long row of boxed elements ran 3 instructions an
-- element more.  The flag is tested before the tail is matched, so that the
-- tail is evaluated ahead of the axis only where the flag asks.
--
-- The odometer is left without a bang in 'rows' on purpose: with one, allSameA,
-- which took this walk then, ran 3 instructions more an element on one long row
-- of boxed elements, which never steps it, on the same compiler.  Without one,
-- a fold that may stop allocates a thunk of 32 bytes a walk for it.
--
-- Not kept, on the same compiler (2026-12-20): one loop for every view, which
-- sums one long row in up to 1.5 times the instructions; the arm of one outer
-- axis folded into the last, up to 12% more on small views of one; the odometer
-- held by a closure made for each block of rows and not passed to 'rows', 72
-- bytes a block more in traverseA; and the next row's start reckoned from
-- the cursor the row ends at, which leaves one value less live in the loop
-- of elements, but with which a fold strict in its second argument no longer
-- folds the later rows first ('foldrT'), so that foldrA of a transposed [400,
-- 500] Storable array ran 2.2 times the instructions and allocated 16 bytes an
-- element more.
{-# INLINE elemsT #-}
elemsT :: forall v a b. (Vector v, VecElem v a)
       => Bool -> Axes -> Int -> v a -> (a -> b -> b) -> b -> b
elemsT tailFirst (Axes t n (InnerFirst outerAxes)) !start !v cons nil =
  case outerAxes of
    [] -> rowsUnder 0 1
    axis : above | tailFirst, [] <- above, Axis so d <- axis -> rowsUnder so d
    [Axis so d] -> rowsUnder so d
    Axis so d : above ->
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

-- The offsets of a counter axis's positions under the axes outside it, in
-- row-major order, each handed to the step as the walk reaches it: the loop of
-- 'runSlicesT', 'routePartsT' and 'subArraysT'.  The arguments are the counter
-- axis, the axes outside it innermost first, the start offset, and the step and
-- nil of the 'build' fold the walk is written under.
--
-- 'go' walks the counter axis with a counter and a cursor, and 'block'
-- holds the levels above it, an 'Odometer' stepped only when the
-- counter runs out.  The counter counts down, so that the extent is not live
-- across the loop and a consumer's fold of a run inlined into it has one
-- register more: counting up, on GHC HEAD 10.1.20261120 (2026-12-17), the NCG
-- spilled a value and reloaded it at every element where the run's elements sit
-- in general registers, and Storable sumA of 200 runs of 1000 Word8s ran 1.40
-- times the instructions.  One flat loop, and not a fold per level with
-- the rest of the list passed down as a continuation: fused with a
-- consumer's fold, the level form met at every level's exit a
-- continuation it could not see and passed the accumulator to it lazily
-- and boxed, a thunk and a box per run; here every continuation is
-- 'go', 'block' or nil, all known to the compiler, so base's own left
-- folds, 'sum' among them, see a strict known call and allocate nothing
-- per run.  With -fspec-constr too: on GHC HEAD 10.1.20261019 (2026-10-24)
-- the level form allocated up to 144 bytes an element on the specialisation
-- benchmark's views of [400, 500] and ran sumA, productA and minimumA
-- of a scaled Storable view in 19 times the instructions, as at -O1, though
-- at both it ran boxed allA and anyA of a scaled view, boxed sums of runs
-- and compare of a repeated row in 0.67 to 0.83 of them, and allocated 16
-- bytes a call less on empty arrays.
--
-- The odometer is a value, each level holding its own offset and its axis.  A
-- carry loop before it collected the levels it reset, reversed them back on and
-- undid the counter's stride arithmetic; against it the value form allocates 26
-- to 35% less on windows over an array, retires up to 3.3% fewer instructions,
-- and on one compiler executes two fewer taken branches a run on views of
-- short runs, 'go' no longer carrying the odometer.  Not kept: the odometer an
-- argument of 'go', which keeps the carry's run loop on that compiler; the axes
-- as a second list beside the levels, one more value live across the run loop
-- and 4.5% more instructions than the carry on a 3x3 window over 64 channels;
-- and the initial state by 'foldl'' over the reversed axes, up to 0.5% fewer
-- instructions, not attributed, for a reverse a walk.
{-# INLINE offsetsT #-}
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

-- The first state of the odometer of 'offsetsT' and 'elemsT', every level
-- at the start.  Top-level, so that it takes the start as an argument: as
-- a 'foldr' in 'offsetsT', it was a closure of the start, allocated before
-- the walk, and with the strict list of 'Axes' its heap check, merged into
-- the route's dispatch, loaded there what the other routes keep in the stack
-- frame: 4 instructions a call more on sumA of a view of one axis, and 16 bytes
-- a walk, on GHC HEAD 10.1.20261120 (2026-12-17).
odometerT :: Int -> [Axis] -> Odometer
odometerT !_ [] = OdoDone
odometerT start (axis@(Axis _ d) : above) =
  OdoLevel start d axis (odometerT start above)

-- The offsets 'offsetsT' walks under the outer axes, innermost first, the
-- start alone where there is no outer axis: the walk of 'runSlicesT', of
-- 'routePartsT' on 'RRuns' and of 'subArraysT'.  On 'RRuns' there is always an
-- outer axis: 'routeOfT' sends a view of one run to 'RSlice', where it is the
-- vector or one slice of it.
{-# INLINE outerOffsetsT #-}
outerOffsetsT :: [Axis] -> Int -> (Int -> b -> b) -> b -> b
outerOffsetsT outer start step nil = case outer of
  [] -> step start nil
  axis : above -> offsetsT axis above start step nil

-- The outer levels of the odometer of 'offsetsT' and 'elemsT', innermost first,
-- each at an offset, with indices left, of an 'Axis', the canonical list's own,
-- shared by every state of the level, so that a step allocates the level and
-- nothing else: copied into the level, the stride and the extent cost a word a
-- step and a fifth more allocation on windows over an array.  A strict list,
-- hand-rolled so that a level and its cell are one object: a list cell cannot
-- unpack a strict record, so a list of level records took two objects and a
-- pointer hop a level, and two fifths more allocation on windows over an array.
-- The tail's bang makes 'odometerT' build the odometer whole; without it that
-- leaves a thunk a level, 64 to 121 bytes an iteration on windows and under a
-- tenth of a percent in instructions.
data Odometer = OdoLevel !Int !Int !Axis !Odometer | OdoDone

-- The odometer one step on, 'OdoDone' once it has gone round.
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
-- An invariant: the returned list has no empty vectors, an empty
-- array yielding the empty list.
--
-- The list is produced lazily: a consumer folds it slice by slice,
-- holding no more of it than it has reached, where a table of the
-- runs' offsets would do all its work before the consumer sees an
-- element.  Written under one 'build' with the dispatch inside
-- it, so that a fold applied to this list fuses with it whichever case
-- the view takes.
{-# INLINE toVectorListT #-}
toVectorListT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [v a]
toVectorListT sh a@(T _ _ v) = build $ \cons nil ->
  if l == 0 then nil else routeSlicesT v (routeT sh l a) cons nil
  where !l = product sh

-- The slice of the vector an 'RSlice' route stands for, at an offset
-- and of a length: the vector itself where the slice is all of it, so
-- that a dense array's conversion hands back no new header.
{-# INLINE wholeOrSliceT #-}
wholeOrSliceT :: (Vector v, VecElem v a) => Int -> Int -> v a -> v a
wholeOrSliceT ao l v
  | ao == 0 && vLength v == l = v
  | otherwise = vUnsafeSlice ao l v

-- The view as the slice of its vector that 'toVectorT' hands out, where it
-- hands out one, the length given being the view's, above 0.
{-# INLINE sliceOfT #-}
sliceOfT :: (Vector v, VecElem v a) => ShapeL -> Int -> T v a -> Maybe (v a)
sliceOfT sh l t@(T _ _ v) = case routeT sh l t of
  RSlice ao n -> Just (wholeOrSliceT ao n v)
  _ -> Nothing

-- INLINE: Route, A3: it takes apart the Route its callers build.
--
-- The slices a route stands for, as the cons and nil of a 'build': one
-- slice of the vector, one slice per run, or the view filled as one
-- vector where the uniform run length is one element.
--
-- The whole vector has an arm of its own, the consumer being inlined into
-- each arm.  'wholeOrSliceT' would meet both outcomes in one join point
-- before the consumer, whose loop then reads the vector's fields as that join
-- point's parameters, and a boxed element's evaluation stores them into the
-- stack frame at every element: on GHC HEAD 10.1.20261120 (2026-12-17),
-- allSameA of [400, 500] equal boxed Doubles, which took its slices from here
-- then, ran 15 instructions an element that way where 12 with the arm, and
-- toUnorderedVectorListT of a view of one slice allocated 64 bytes a call more.
{-# INLINE routeSlicesT #-}
routeSlicesT :: (Vector v, VecElem v a)
             => v a -> Route -> (v a -> b -> b) -> b -> b
routeSlicesT v route cons nil = case route of
  RSlice ao l
    | ao == 0 && vLength v == l -> cons v nil
    | otherwise -> cons (vUnsafeSlice ao l v) nil
  RRuns axes ao _ -> runSlicesT axes ao v cons nil
  RFill axes ao l ->
    -- No slice can be taken.  Fill the result through 'vUnsafeFillStrided',
    -- whose vector-backed instances write a mutable buffer directly.
    cons (vUnsafeFillStrided axes ao l v) nil

-- INLINE: Route, A3: it takes apart the Route its callers build.
--
-- The parts of the vector a route reads, in the route's order, by the steps and
-- nil of a right fold: its runs, which on 'RSlice' are the one slice, by step
-- with the offset and the length of each, and on 'RFill', where the uniform run
-- length is one element, its elements, by stepElem with the offset of each.
{-# INLINE routePartsT #-}
routePartsT :: Route -> (Int -> Int -> b -> b) -> (Int -> b -> b) -> b -> b
routePartsT route step stepElem nil =
  routeLongPartsT route (const False) step step stepElem nil

-- INLINE: Route, A3: it takes apart the Route its callers build.
--
-- 'routePartsT' with a step, stepLong, for the runs whose length long accepts.
{-# INLINE routeLongPartsT #-}
routeLongPartsT :: Route -> (Int -> Bool)
                -> (Int -> Int -> b -> b) -> (Int -> Int -> b -> b)
                -> (Int -> b -> b) -> b -> b
routeLongPartsT route long stepLong step stepElem nil = case route of
  RSlice ao l -> step ao l nil
  RRuns (Axes _ n (InnerFirst outerAxes)) ao _
    | long n -> outerOffsetsT outerAxes ao (\p rest -> stepLong p n rest) nil
    | otherwise -> outerOffsetsT outerAxes ao (\p rest -> step p n rest) nil
  RFill (Axes t n (InnerFirst outerAxes)) ao _ ->
    offsetsT (Axis t n) outerAxes ao stepElem nil

-- Convert an array to one vector holding all the elements in the
-- natural order.  Dispatches as 'toVectorListT' does, except that a
-- view of contiguous runs is filled through 'vUnsafeFillStrided' rather than
-- sliced and concatenated: in the micro-benchmark preserved at
-- https://github.com/Mikolaj/orthotope/tree/4fa12a2e2e47feb44218f44473c59de6e60966fa/micro-regime3/,
-- on runs of nine elements, the slice list ties the fill on time
-- and allocates several times the result in slice headers and list
-- cells.  Where its instance asks, the fill copies each run whole into its one
-- buffer ('genericUnsafeFillStrided'): on 200000 boxed Doubles in runs of 5 to
-- 16 that took 0.36 to 0.46 of the slice list's time, and the same from runs of
-- 1000.
{-# INLINE toVectorT #-}
toVectorT :: (Vector v, VecElem v a) => ShapeL -> T v a -> v a
toVectorT sh a@(T _ _ v)
  | l == 0 = vEmpty
  | otherwise = routeVectorT v (routeT sh l a)
  where !l = product sh

-- 'toVectorT' given the array's size, which 'normalizeT' takes from the walk
-- that gives it the strides.  Not the body of toVectorT: with toVectorT
-- defined by it, on GHC HEAD 10.1.20261120 (2026-12-16) the specialisation
-- benchmark's Shaped iota of strided boxed arrays, empty and [3, 3], ran 1 to
-- 2.2 instructions a call more.
{-# INLINE sizedVectorT #-}
sizedVectorT :: (Vector v, VecElem v a) => ShapeL -> Int -> T v a -> v a
sizedVectorT sh !l a@(T _ _ v)
  | l == 0 = vEmpty
  | otherwise = routeVectorT v (routeT sh l a)

-- Put the array into a vector of just its elements, in the linearization
-- order.  A non-empty array whose elements lie one after another in that
-- order in its vector, whatever the strides of its dimensions of extent 1,
-- keeps the vector, or the slice of it they fill, which keeps the whole
-- vector alive, and otherwise has them copied into a new one; 'forceT'
-- copies them out of a longer vector.  That is the vector 'toVectorT' returns,
-- whose route tells the two cases apart: a test of the strides of its own
-- before it cost a [2,2] array 1.6 to 2.2 times the instructions.
--
-- The size and the strides come from one walk of the shape, 'sizeStridesT''s:
-- by 'product' and 'fromVectorT', a walk each, on GHC HEAD 10.1.20261120
-- (2026-12-16) the specialisation benchmark's normalize of empty and [3, 3]
-- arrays ran 57 to 74 instructions a call more in Dynamic and Ranked and 16 to
-- 22 more in Shaped.
{-# INLINE normalizeT #-}
normalizeT :: (Vector v, VecElem v a) => ShapeL -> T v a -> T v a
normalizeT sh t = let !(l, s) = sizeStridesT sh
                      !v = sizedVectorT sh l t
                  in  T s 0 v

-- The view with k dimensions of stride 0 inserted before its dimension d,
-- sharing the vector: of extent 1 they add no element, and of a greater one
-- they repeat the view along them.
{-# INLINE insertUnitsT #-}
insertUnitsT :: Int -> Int -> T v a -> T v a
insertUnitsT d k (T ss o v) = T (take d ss ++ replicate k 0 ++ drop d ss) o v

-- The array with its elements in a vector of their own, in the linearization
-- order, which keeps alive no vector the array shares: the part of the vector
-- that a view reads in that order is copied by 'vForce', and any other view
-- is filled into a new vector, as 'toVectorT' fills it.  The result is built
-- in one place: built in each branch, it reached the array of a boxed Ranked
-- or Dynamic force through a join point, and that force's worker returned
-- it boxed.  The size and the strides come from one walk of the shape,
-- 'sizeStridesT''s, and the vector is filled before the strides are forced.
-- By 'product' and 'fromVectorT', a walk each, on GHC HEAD 10.1.20261120
-- (2026-12-16) the specialisation benchmark's forces of empty and small arrays
-- ran 12 to 238 instructions a call more.  With the strides forced before the
-- fill, GHC allocated 1.5% more compiling Data.Array.Internal.Ranked, its
-- simplifier iterating once more, so RankedG's force takes this form, and
-- DynamicG's and ShapedG's that one, built of this one's parts: on GHC HEAD
-- 10.1.20261120 (2026-12-17) the specialisation benchmark's Dynamic and Shaped
-- forces ran 2 to 10 instructions a call fewer by it, but Shaped's forced empty
-- ones 1 more.  With the order left to GHC, the forces ran up to 8 fewer and up
-- to 6 more.
{-# INLINE forceT #-}
forceT :: (Vector v, VecElem v a) => ShapeL -> T v a -> T v a
forceT sh t = let !(l, s) = sizeStridesT sh
                  !v = forcedVectorT sh l t
              in  T s 0 v

-- The vector of 'forceT', of the array's shape and size, which 'updateT'
-- updates in place.
{-# INLINE forcedVectorT #-}
forcedVectorT :: (Vector v, VecElem v a) => ShapeL -> Int -> T v a -> v a
forcedVectorT sh !l t@(T _ _ v)
  | l == 0 = vEmpty
  | otherwise = case routeT sh l t of
      RSlice ao n -> vForce (wholeOrSliceT ao n v)
      route -> routeVectorT v route

-- INLINE: Route, A3: it takes apart the Route its callers build.
--
-- The vector a route stands for: one slice of the vector, or the view
-- filled as one vector, runs included.  'toVectorT' and
-- 'toUnorderedVectorT' both take it.
{-# INLINE routeVectorT #-}
routeVectorT :: (Vector v, VecElem v a) => v a -> Route -> v a
routeVectorT v route = case route of
  RSlice ao l -> wholeOrSliceT ao l v
  RRuns axes ao l -> vUnsafeFillStrided axes ao l v
  RFill axes ao l -> vUnsafeFillStrided axes ao l v

-- The axes of extent other than 1, their strides made absolute, onto the list
-- given in reverse of the order given, and the offset given moved to the view's
-- lowest address, in one walk over the strides and the shape.  The reversal is
-- what makes 'sortAxesT' cheap: a view whose axes come outermost first reaches
-- it innermost first, and each axis goes in at the head.  Which of two axes of
-- one absolute stride and one extent comes first, the only order 'byStrideRank'
-- leaves open, 'canonicalizeSortedT' treats alike.  A function returning the
-- pair, which GHC returns in registers: as a loop inside 'unorderedRouteT',
-- going on into the sort, it cost 10 to 58 instructions a call.  The account
-- after 'unorderedRouteT' says why one walk and why each of the three.
--
-- The stride of a dimension of extent 1 is forced, though no walk steps by it,
-- as in 'reachAxesAndStartT', where 'readRangeT' so forces every stride at rank
-- 4 or more too, as 'rnfViewT' needs.  It is forced after the match on the
-- extent: a bang on it would evaluate every stride before that match, and put
-- the second equation's heap check on the path of a dimension of extent 1 too.
absAxesAndStartT :: [Axis] -> Int -> [Int] -> ShapeL -> ([Axis], Int)
absAxesAndStartT axes !off (st : sts) (1 : ns) =
  st `seq` absAxesAndStartT axes off sts ns
-- -Wredundant-bang-patterns reports the bang on off below, but without it
-- this equation falls into a match group of its own, which matches both
-- lists again and builds the Axis of a non-negative stride lazily
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27862).
absAxesAndStartT axes !off (st : sts) (n : ns)
  | st < 0 =
      absAxesAndStartT (Axis (negate st) n : axes) (off + (n - 1) * st) sts ns
  | otherwise = absAxesAndStartT (Axis st n : axes) off sts ns
absAxesAndStartT axes off _ _ = (axes, off)

-- 'absAxesAndStartT' for 'readRangeT', which also leaves out an axis of stride
-- 0: it reaches no element the others do not, so the range is the same without
-- it.  Kept, such axes go through the sort and the merge: on GHC HEAD
-- 10.1.20261120 (2026-12-16) a boxed scalar view windowed to rank 4 and forced
-- ran 993 instructions a call with them and 514 without.  At an extent of 0 the
-- walk ends, and an axis of that extent is all it returns.  Every stride is
-- forced, as there.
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
-- sortAxesT and insertAxis compare in place and rank a stride-1 tie in place;
-- with neither, the tie called runRank out of line, and with runRank alone
-- INLINE, this grew too large to inline and every comparison was a call.  With
-- both, the specialisation benchmark ran allSameA's tiers rows in 5.7 to 7.3%
-- fewer instructions than with neither, and none of the cells where runRank
-- alone cost more ran more.
--
-- Absolute stride descending; on a tie at stride 1 the length 'runRank'
-- prefers last, so that it is the run, and on any other tie the extent
-- ascending.
{-# INLINE byStrideRank #-}
byStrideRank :: Axis -> Axis -> Ordering
byStrideRank (Axis s1 n1) (Axis s2 n2) = case compare s2 s1 of
  EQ | s1 == 1 -> runRank n2 n1
     | otherwise -> compare n1 n2
  o -> o

-- The corners of the curve of a reducing consumer's cost per element
-- against the run length, measured on one machine: where the plateau
-- begins, where it ends, and the shelf's end, past which a run loses
-- to a run of 3.
{-# INLINE runFar #-}
{-# INLINE runHi #-}
{-# INLINE runLo #-}
runLo, runHi, runFar :: Int
runLo = 5
runHi = 32
runFar = 96

-- INLINE: see byStrideRank.
--
-- Which of two run lengths a reducing consumer prefers, LT the faster:
-- by tier, the plateau, the shelf above it, runs of 3 and 4, the climb
-- past the shelf, then 2 and 1; and within a tier the longer on the
-- plateau and among the short runs, where the rate falls or is flat,
-- and the shorter on the shelf, which rises across its width, and on
-- the climb.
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
-- The route of a non-empty view with its axes reordered for a consumer that
-- owes no order, from the offset the reordered view starts at: what every such
-- consumer in this module dispatches on, but for those of 'cellAxesT'.  The
-- account below says why each piece.
{-# INLINE unorderedRouteT #-}
unorderedRouteT :: ShapeL -> Int -> T v a -> Route
unorderedRouteT sh !l (T ats ao _) = case axes of
  a : axs -> routeOfT off l (sortAxesT a [] axs)
  [] -> RSlice off l
  where
    (axes, !off) = absAxesAndStartT [] ao ats sh

-- The canonical axes of a view and its lowest offset, for a consumer to which
-- an element read again adds nothing, as 'allSameT', 'maximumT', 'minimumT',
-- 'anyT' and 'allT' are.  They are 'unorderedRouteT''s without the axes of
-- stride 0, which only repeat what the others reach.  An extent of 0 ends the
-- walk with 'noCells', which spares the callers the product of the shape.
--
-- The first two axes are held as arguments, by a function each, and a view of
-- two axes that merge is answered before a list of them is built; the rest go
-- to 'sortAxesT'.  On GHC HEAD 10.1.20261120 (2026-12-28) maximumA of a view of
-- one or two axes that merge ran 81 to 193 instructions a call fewer that way
-- than from the route of 'unorderedRouteT', and allocated 48 to 120 bytes less.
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

-- The arguments are the stride, the extent and the offset so far.  The end of
-- the shape is matched once, by the case: as a guard of each outcome, it cost
-- 13 to 18 instructions a call (GHC HEAD 10.1.20261120, 2026-12-28).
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
         | !sorted <- sortAxesT (Axis s n) [] [Axis t m] -> (sorted, o)
      _ -> furtherAxesT (Axis s n) [Axis t m] o sts ns
secondAxisT t m off _ _ = (Axes t m (InnerFirst []), off)

furtherAxesT :: Axis -> [Axis] -> Int -> [Int] -> ShapeL -> (Axes, Int)
furtherAxesT !a axes !off (_ : sts) (1 : ns) = furtherAxesT a axes off sts ns
furtherAxesT a axes off (st : sts) (n : ns)
  | n == 0 = noCells
  | st > 0 = furtherAxesT (Axis st n) (a : axes) off sts ns
  | st < 0 =
      furtherAxesT (Axis (negate st) n) (a : axes) (off + (n - 1) * st) sts ns
  | otherwise = furtherAxesT a axes off sts ns
furtherAxesT a axes off _ _ = let !sorted = sortAxesT a [] axes in (sorted, off)

-- What 'cellAxesT' returns for a view of no elements, and for no other: an
-- innermost extent of 0.
noCells :: (Axes, Int)
noCells = (Axes 1 0 (InnerFirst []), 0)

-- The sort of 'unorderedRouteT', into 'byStrideRank''s order: an
-- insertion over the walk's list, the outermost axis so far held apart
-- from the rest, each axis after every axis it ranks after, so one
-- comparison an axis where the walk's list is already in reverse order;
-- at the end it enters the merge loop with the held axis as the merge's
-- first, so the sorted axes are never one list.  Both loops are out of
-- line, as 'canonicalizeT' is, and return 'Axes', which worker/wrapper
-- returns unboxed.  As measured against 'sortBy', which compiles to a
-- merge sort calling the comparator through a closure, into a merge loop
-- local to the route: 22 to 1250 instructions a call fewer on every view
-- measured, and up to 856 bytes fewer, none more.  Returning the sorted
-- list for the route to take apart cost 40 to 249 instructions and 22 to
-- 97 bytes more on every view, and inserting during the walk, which meets
-- the axes outermost first and so put each at the end, 111 to 697
-- instructions more than 'sortBy' on views of rank 5 to 7.
sortAxesT :: Axis -> [Axis] -> [Axis] -> Axes
sortAxesT h !rest (x : xs)
  | GT <- byStrideRank x h = sortAxesT h (insertAxis x rest) xs
  | otherwise = sortAxesT x (h : rest) xs
sortAxesT (Axis st n) rest [] =
  canonicalizeSortedT rest (Axes st n (InnerFirst []))

insertAxis :: Axis -> [Axis] -> [Axis]
insertAxis x (y : ys)
  | GT <- byStrideRank x y = let !r = insertAxis x ys in y : r
insertAxis x ys = x : ys

-- The merge loop of 'unorderedRouteT', entered from the end of
-- 'sortAxesT', in the sorted order, its 'Axes' last as 'canonicalizeT'
-- has it, and free to reorder at its exit, the result need keep only the
-- multiset: a zero-stride head moves there just outside the unit-stride
-- axis next to it.  Moved after the loop, into the route, the move read
-- 6 to 10 instructions a call fewer on views with a zero stride and 3 to
-- 9 more on views without one, wherever the count resolves.
canonicalizeSortedT :: [Axis] -> Axes -> Axes
canonicalizeSortedT (Axis st n : ps)
                    (Axes stHead nHead irest@(InnerFirst rest))
  | stHead == n * st = canonicalizeSortedT ps (Axes st (nHead * n) irest)
  | otherwise =
      canonicalizeSortedT ps (Axes st n (InnerFirst (Axis stHead nHead : rest)))
canonicalizeSortedT [] (Axes 0 nHead (InnerFirst (Axis 1 n1 : outer))) =
  Axes 1 n1 (InnerFirst (Axis 0 nHead : outer))
canonicalizeSortedT [] axes = axes

-- The dispatch of 'unorderedRouteT', piece by piece.
--
-- Overview.  A consumer that folds with a commutative and associative
-- operation needs the view's elements as a multiset, not in order.
-- So the axes may be reordered freely, a reversed axis may be walked
-- forwards, and the question is only which slices of the vector, taken
-- together, hold each element as often as the view holds it.  The
-- answer: sort the axes by stride, merge the axes that are walked as
-- one, move a broadcast axis outside the run, and read the route off
-- what is left, one slice, runs, or a fill.  The passes over the axes
-- are ordered so that each sees as few axes as it can, and the account
-- below takes them in the order they run.
--
-- Why one walk first.  Three things are read off the shape and the
-- strides as given: which axes have extent 1, the absolute value of
-- each stride, and the start offset (below).  Each is a pass over the
-- two lists, and 'absAxesAndStartT' takes all three in one, returning
-- the axes that matter, their strides made absolute, with the start
-- offset beside them.
--
-- Why drop the axes of extent 1 before the sort.  An axis of extent 1
-- selects one index and is walked no distance, so its stride says
-- nothing about which cells are touched, and canonicalization drops it
-- whatever its stride.  Dropped before the sort, it leaves the sort
-- fewer axes to order, and on a view where such an axis shares a stride
-- with another --- the channel axis of a one-channel convolution patch,
-- extent 1 at the output axis's stride --- the sort meets no tie and
-- has no order to undo, where 'sortBy', the sort before 'sortAxesT',
-- paid several hundred instructions to reorder five axes on meeting
-- one.  A zero stride on such an axis goes with it, so no later test
-- has to see past it.
--
-- Why abs.  A negative stride walks an axis backwards over the same
-- cells a positive one walks forwards.  Order is not asked for here, so
-- only the magnitude says which cells are touched; the sign is used
-- once, in the same walk, to find where the lowest address is.
--
-- Why start.  The slices, or the fill, must begin at the block's
-- lowest address, and the offset ao is not it: ao is where index
-- (0, ..., 0) sits, which is the lowest address only when no stride
-- is negative.  An axis with a negative stride has its lowest address
-- at its last index, and contributes (extent - 1) * stride, a negative
-- amount.  So start is ao plus those amounts, one per reversed axis,
-- and the walk adds each as it takes the stride's absolute value, the
-- sign being in hand there and nowhere later.
--
-- Why sort, then merge.  Reordering the axes changes no cell the view
-- reads, so the axes are sorted into 'byStrideRank''s order, outermost
-- first, and the merge loop merges each adjacent pair whose outer
-- stride is the inner stride times the inner extent; one block of the
-- vector so merges to a single axis of stride 1 whatever order its
-- axes came in, and 'routeOfT' reads one slice off it with no stride
-- list built.  The innermost axis left is the run, chosen by 'runRank'
-- only on a tie at stride 1.  In a view that reads some element twice,
-- another order can merge a pair the sort keeps apart or give an axis
-- to another neighbour, and of two axes tied at the stride the run
-- has reached the longer joins it, also in a k x 1 or a channels-last
-- window, where 'runRank' prefers the other.  Why no other order is
-- tried, and the tie that stays open:
-- https://github.com/Mikolaj/orthotope/blob/4fa12a2e2e47feb44218f44473c59de6e60966fa/micro-regime3/README.md#dead-ideas
--
-- Why the zero-stride axis moves just outside the run, and why after
-- the merge.  A broadcast axis, stride 0, reads the same cells at every
-- index.  Sorted by stride it lands innermost, and there it makes the
-- route a fill, each element copied as many times as the broadcast
-- repeats it.  Moved over a unit-stride axis it makes the route runs:
-- the runs walk repeats one slice as many times, the same multiset
-- with nothing copied, and the fill writes the run once and copies it
-- by doubling.  Decided after the merge, the move is one look at the
-- first two merged axes, innermost first: a zero stride merges with
-- nothing but another zero stride, so there is at most one such axis,
-- and it sorts after every other stride, so it is innermost, the head;
-- and a unit-stride axis worth moving it over is the one after it.
-- The merge loop does the look and the move at its exit.
--
-- Just outside the run rather than outermost is a choice neither
-- placement wins.  A cons there saves the append, 26 to 36
-- instructions a call where the move passes no axis, and makes the
-- broadcast's extent the one the odometer turns over on, which read
-- 1.58 times the instructions and 30 KB a call more at a broadcast of
-- 2, and 0.46 times and 62 KB a call less at a broadcast of 52, both on
-- views of 4992 elements.  Placing it just outside the run only where
-- its extent exceeds that of the axis it would displace would take the
-- better of both; untried.

-- INLINE: F1, directly fusing: its list is a build, which fold/build fuses
-- with a consumer's foldr where it is inlined.
--
-- Convert to a list of vectors containing altogether the right elements,
-- but not necessarily in the right order.
-- It suits a reduction by a commutative and associative operation; this
-- module's reductions walk the view instead.
--
-- This is over-optimized: the dispatch is long, its order of passes is
-- tuned, and it carries three magic constants read off one machine.
-- The two milder versions in the commit history --- a one-block test
-- with a fall-back, then the sorted axes with a guarded move --- were
-- already hard to follow and needed a battery of implementation notes
-- each, so this one is at least really sharp, and the account at
-- 'unorderedRouteT' says why each piece.
--
-- An invariant: the returned list has no empty vectors, an empty
-- array yielding the empty list.  The list is produced lazily, as
-- 'toVectorListT''s is; on 'RFill' its one vector is the whole view filled,
-- which the reductions here avoid by walking it.
{-# INLINE toUnorderedVectorListT #-}
toUnorderedVectorListT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [v a]
toUnorderedVectorListT sh a@(T _ _ v) = build $ \cons nil ->
  -- Under one 'build' with the dispatch inside it, as 'toVectorListT'
  -- is and for the same reason.
  if l == 0 then nil else routeSlicesT v (unorderedRouteT sh l a) cons nil
  where !l = product sh

-- INLINE: Route, A3: it takes apart the Route its callers build.
--
-- The parts of the vector a route reads, folded right by a cons for a slice
-- and a cons for an element: the slices where the route hands slices out,
-- and on 'RFill' the elements one by one, walked ('elemsT') and not filled,
-- so that the view is not allocated.  The folds of 'sumT' and 'productT' take
-- it, as those of 'anyT', 'allT' and 'allSameT' once did: on stride 2 of 200000
-- Doubles, on GHC HEAD, all then ran in 0.48 to 0.63 of the fill's time.
-- 'toListT', 'reduceT' and 'rnfViewT' keep their own dispatch: through it the
-- first two took the same time and 64 and 40 bytes a call more, and 'rnfViewT'
-- 1.10 of its time.
{-# INLINE routeFoldT #-}
routeFoldT :: (Vector v, VecElem v a)
           => v a -> Route -> (v a -> b -> b) -> (a -> b -> b) -> b -> b
routeFoldT v route onSlice onElem nil = case route of
  RFill axes ao _ -> elemsT False axes ao v onElem nil
  _ -> routeSlicesT v route onSlice nil

-- Convert to one vector holding all the elements, not necessarily in
-- the right order.  Dispatches as 'toUnorderedVectorListT' does and
-- takes the vector as 'toVectorT' does: a view of runs is filled, a
-- repeated block once and then copied by doubling, where the list would
-- hand one slice per repeat to a concatenation.
{-# INLINE toUnorderedVectorT #-}
toUnorderedVectorT :: (Vector v, VecElem v a) => ShapeL -> T v a -> v a
toUnorderedVectorT sh a@(T _ _ v)
  | l == 0 = vEmpty
  | otherwise = routeVectorT v (unorderedRouteT sh l a)
  where !l = product sh

-- Convert from a vector.
--
-- Point-free in the vector, as the next definition is in the list: so T is
-- applied in part, and its argument tail (getStridesT sh) is let-bound and
-- floated out of a Shaped client as a constant, while with either named, T,
-- strict in that field, is applied in full, its field evaluated by a case
-- at each call and kept live across the client's fill loop; on GHC HEAD
-- 10.1.20260918, 2026-10-14, Shaped traverse with its result forced then took
-- 13 instructions a call more and one an element, the same on 2026-10-15 with
-- the benchmark's calls saturated, and the same again with neither named and
-- traverseT's call of fromListT saturated.  The strides' tail by tail and not
-- drop 1: with drop 1, on GHC HEAD 10.1.20260918, 2026-10-13, its callers
-- allocated up to 104 bytes more a call.  And by getStridesT, not
-- sizeStridesT: with sizeStridesT, on GHC HEAD 10.1.20261019, 2026-10-26,
-- Shaped convert of an empty array computed the strides of its
-- constant shape at each call, 40 bytes a dimension more, the call of
-- sizeStridesT's worker, whose result is an unboxed pair, not floated out
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/20269); see also padCopyT's.
{-# INLINE fromVectorT #-}
fromVectorT :: ShapeL -> v a -> T v a
fromVectorT sh = T (tail $ getStridesT sh) 0

-- The array of a shape with an extent 0, which has no elements.
{-# INLINE emptyT #-}
emptyT :: (Vector v, VecElem v a) => ShapeL -> T v a
emptyT sh = fromVectorT sh vEmpty

-- NOINLINE: the vector of no elements that the class default 'vEmpty' is, so
-- that an instance taking the default takes a constant rather than VG.empty
-- inlined.  Inlined, even under INLINABLE, VG.empty was built inside the
-- runRW# that also took the caller's continuation, so anew at every call
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/28016): on GHC HEAD
-- 10.1.20261019 the specialisation benchmark's boxed zipWithA to zipWith5A of
-- empty arrays allocated 24 bytes a call for each array they zip (2026-10-22),
-- and with Shaped's pad under INLINE, summed Storable toVector and mapA of an
-- empty array 48 bytes a call where 16 (2026-10-24).  With no pragma here,
-- summed convert at Storable and Unboxed elements, and many boxed operations,
-- of an empty array allocated 24 bytes a call more (2026-10-24).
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
-- By zipWith, which fuses here, and not by a loop as dropBroadcastT's, which on
-- GHC HEAD 10.1.20260918, 2026-10-14, took 2 instructions a call more of Shaped
-- stretch summed at the small size.
{-# INLINE stretchT #-}
stretchT :: [Bool] -> T v a -> T v a
stretchT bs (T ss o v) = T (zipWith (\ b s -> if b then 0 else s) bs ss) o v

-- The view with its outermost strides multiplied by those given, in order, the
-- rest shared.
{-# INLINE strideT #-}
strideT :: [Int] -> T v a -> T v a
strideT ts (T ss o v) = T (go ts ss) o v
  where go (t : ts') (s : ss') = let !x = t * s in x : go ts' ss'
        go _ ss' = ss'

-- The view of rank 1 or more stretched along its outermost dimension, of
-- extent 1, by its stride set to 0.
{-# INLINE stretchOuterT #-}
stretchOuterT :: T v a -> T v a
stretchOuterT (T ss o v) = T (0 : drop 1 ss) o v

-- Map over the array elements.  A view that skips elements is mapped
-- without its broadcast dimensions, which then repeat the result.
-- Future TODO: a view that skips elements and reads others more than
-- once, as a window over a stride does, is built whole, so f runs once
-- per element of the view, not once per element it reads.  The plan: in
-- the view without its broadcast dimensions, merge every two axes of one
-- stride, of extents n and k, into one of extent n + k - 1, which leaves
-- the footprint, the elements the view reads; where the footprint reads
-- each of them once, build it with toVectorT, map f over that, and give the
-- result the view's axes at offset 0, each with the stride its footprint
-- axis has in the new vector; otherwise build the view whole, as now.
{-# INLINE mapT #-}
mapT :: (Vector v, VecElem v a, VecElem v b) => ShapeL -> (a -> b) -> T v a -> T v b
mapT sh f t = convertT sh (vMap f) (vMapStrided f) t

-- 'vMapStrided' inlined from GHC's phase 1 on, for the two maps of 'zipWithT',
-- beside its zip: with 'mapT' there, GHC HEAD 10.1.20261120 (2026-12-28)
-- allocated 0.5 to 2.2% more compiling each module of arrays of one boxing.
-- Not in the last phase, 0: inlined there, it and 'walkT' of Data.Array.Convert
-- had GHC allocate 7% more compiling the specialisation benchmark's rows of
-- Dynamic and Ranked arrays, in its Called Arity analysis.
--
-- Not for a map whose function may be a literal, as mapA's: GHC floats
-- the literal to the top level while the walk is still a call, and each element
-- of a boxed result is then a thunk that calls it, 6 instructions more
-- an element in the specialisation benchmark's fmap.  Nor may 'convertT' itself
-- come so late: what a Shaped array's static shape determines is then computed
-- at every call, up to 67 instructions a call in the benchmark's conversions.
{-# INLINE [1] vMapStridedLate #-}
vMapStridedLate :: (Vector v, VecElem v a, VecElem v b)
                => (a -> b) -> ShapeL -> T v a -> v b
vMapStridedLate = vMapStrided

-- Convert the vector of an array by the first function given, which takes only
-- the part of the vector the view reads, or, where no range serves the view,
-- by the second, which walks the view without its broadcast dimensions, whose
-- elements no slice holds either: 'mapT' is this at 'vMap' and 'vMapStrided',
-- and the conversions between the boxings of the vector package take it too.
-- The future TODO at 'mapT' holds of every use: a view that skips elements and
-- reads others more than once is built whole here.
{-# INLINE convertT #-}
convertT :: (Vector v, VecElem v a, Vector w, VecElem w b)
         => ShapeL -> (v a -> w b) -> (ShapeL -> T v a -> w b) -> T v a -> T w b
convertT sh g _ t@(T ss o v) | Range lo n <- readRangeT sh t =
  T ss (o - lo) (g (vUnsafeSlice lo n v))
convertT sh _ _ _ | 0 `elem` sh = emptyT sh
convertT sh _ gs t = broadcastT bs $ fromVectorT rsh $ gs rsh r
  where (bs, rsh, r) = dropBroadcastT sh t

-- Zip two arrays with a function.
-- The two branches that map over one array read the other array's one
-- element through 'vUnsafeWithElem', as the instance reads it, before the map
-- takes it, rather than hand the map a thunk of the read, which cost it at
-- Storable and Unboxed four to six times its instructions.  Like the branch for
-- two such vectors, they skip an empty view, whose element lies outside it,
-- and each returns the empty array itself rather than fall through to the
-- next branch, whose tests fail too: on a Shaped array each is a top-level
-- constant entered at every call.  On GHC HEAD 10.1.20261120 (2026-12-16)
-- returning it ran an empty Shaped zipWithA of one broadcast element 5 to 23%
-- fewer instructions, but zipWithA and rerank2 of some small arrays up to 15
-- (0.5%) more.
-- TODO: two views of the same strides that each read every element of one
-- part could zip those parts and keep the strides, as 'convertT' maps a view.
-- Measured on 60000 Doubles, that pays only where they broadcast, from 550
-- us to 1.9 us, gains nothing on transpositions and costs 14% on dense arrays;
-- a guard confining it to parts smaller than the view would complicate this
-- function and slow down every call.
{-# INLINE zipWithT #-}
zipWithT :: (Vector v, VecElem v a, VecElem v b, VecElem v c) =>
            ShapeL -> (a -> b -> c) -> T v a -> T v b -> T v c
zipWithT sh f t@(T ss _ v) t'@(T _ _ v') =
  case (vLength v, vLength v') of
    (1, 1) | 0 `notElem` sh ->
      -- If both vectors have length 1, then it's a degenerate case and it's better
      -- to operate on the single element directly, unless the view is empty and
      -- the element lies outside it.  Each element read as the (1,_) case
      -- reads it, so that the result holds no read of a vector.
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
      | Just cv <- sliceOfT sh l t, Just cv' <- sliceOfT sh l t' ->
          fromVectorT sh $ vZipWith f cv cv'
      | otherwise -> fromVectorT sh $ vZipWithStrided f sh t t'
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
  | l > 0, Just v <- sliceOfT sh l t
  , Just v' <- sliceOfT sh l t'
  , Just v'' <- sliceOfT sh l t'' =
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
  | l > 0, Just v <- sliceOfT sh l t
  , Just v' <- sliceOfT sh l t'
  , Just v'' <- sliceOfT sh l t''
  , Just v''' <- sliceOfT sh l t''' =
      fromVectorT sh $ vZipWith4 f v v' v'' v'''
  | l > 0 = fromVectorT sh $ vZipWith4Strided f sh t t' t'' t'''
  | otherwise = emptyT sh
  where l = product sh

-- Zip five arrays with a function.
{-# INLINE zipWith5T #-}
zipWith5T :: (Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d,
              VecElem v e, VecElem v f) =>
             ShapeL -> (a -> b -> c -> d -> e -> f)
             -> T v a -> T v b -> T v c -> T v d -> T v e -> T v f
zipWith5T sh f t t' t'' t''' t''''
  | l > 0, Just v <- sliceOfT sh l t
  , Just v' <- sliceOfT sh l t'
  , Just v'' <- sliceOfT sh l t''
  , Just v''' <- sliceOfT sh l t'''
  , Just v'''' <- sliceOfT sh l t'''' =
      fromVectorT sh $ vZipWith5 f v v' v'' v''' v''''
  | l > 0 = fromVectorT sh $ vZipWith5Strided f sh t t' t'' t''' t''''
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
-- prefix of the array shape.  In row-major order, under one 'build' walked by
-- 'offsetsT', so that a consumer folding the list fuses with the walk; an empty
-- outer dimension leaves none.
{-# INLINE subArraysT #-}
subArraysT :: ShapeL -> T v a -> [T v a]
subArraysT sh (T ts o v) = build $ \ cons nil ->
  if 0 `elem` sh then nil
  else outerOffsetsT (reverse (zipWith Axis ots sh)) o
                     (\ p rest -> cons (T its p v) rest) nil
  where (ots, its) = splitAt (length sh) ts

-- The only subarray n dimensions down of an array whose outer n dimensions all
-- have extent 1, the one 'subArraysT' returns, without that function's walk,
-- which builds the axes, their reverse and a lazy list.  Callers bind it with a
-- bang: bound lazily, it leaves the caller lazy in the array, and the caller's
-- worker then takes the array boxed and takes it apart in its other branch.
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
-- need.  A view that no slice serves, which 'toVectorListT' would fill into
-- one vector, is folded over its elements instead, by the loop that its rows
-- call for.  The figures are instructions a call against 'elemsT' at every such
-- view, on GHC HEAD 10.1.20261120 (2026-12-27), over rows of 2 to 400 elements
-- at Doubles.
--
-- A long row ('longRowT') is folded by a function of its own, out of line:
-- a loop inside the walk of the rows has the state of that walk live too, which
-- a call of a function GHC does not know saves at every element.  That gains 6
-- to 14% with such a function, and at a boxed vector up to 8% with a known one.
-- A known function at evaluated elements gains nothing by it and pays
-- for the call, about 15 instructions a row, up to 7% at rows of 32.  Hence
-- 'row', which takes the function as an argument and has GHC choose: GHC counts
-- the body smaller for a known argument, inlines it at one, and calls it at
-- an unknown one.  Without the pragma it was inlined at both.  Where GHC
-- chooses otherwise, as it may in deeply nested code, the result is the same
-- and one of these figures is lost.
--
-- A slice and long runs are folded likewise, at a boxed vector as rows of
-- stride 1 and at another by 'run', inlined at a known function alone as 'row'
-- is: as rows of stride 1, runs of Unboxed Ints ran up to 16% more instructions
-- with a known function.  With an unknown one, runs of 500 elements run 7 to 9%
-- fewer by 'run' and 'longRow' than folded in the walk of the runs.  One boxed
-- slice of 16 elements or more gains up to a third by 'longRow' with a known
-- function, and pays 19 instructions a call with an unknown one (2026-12-28).
-- 'longRow' runs to the offset where the row ends, hence its test for a row of
-- stride 0.
--
-- Short rows under one outer axis are left to 'elemsT'.  Under more, each block
-- of them is folded by a function, out of line, and the odometer has a level
-- less to step and to allocate: 23% on the specialisation benchmark's large
-- windows of rows of two.  With that loop inside the walk of the blocks,
-- a known function on boxed elements ran up to 23% more.
--
-- 'rows' and 'blocks' are called in tail position alone, as join points, and
-- 'longRow' and 'block' bound inside them: beside @e@, those were allocated
-- on the other routes too, 4 to 8 instructions a call on small arrays.  The
-- arguments of the functions are in the order measured best, the last ones
-- being those that no element changes: with the stride moved to the end, 'row'
-- gained 6.8% where it gains 8.6%.
--
-- The result's element is evaluated with the array: a boxed array would hold
-- the fold unevaluated and with it the vector of the array reduced.  At a boxed
-- vector ('vLazyElems') the fold is evaluated first, through 'lazy': under
-- @scalarT $!@ alone GHC makes the array in the exit of the fold's loops, which
-- then take the accumulator boxed, up to twice the instructions and 16 bytes
-- an element.  At any other vector it goes without 'lazy', which ran up to 1.8
-- times the instructions at Storable and Unboxed (GHC HEAD 10.1.20261120,
-- 2026-12-24).
{-# INLINE reduceT #-}
reduceT :: forall v a. (Vector v, VecElem v a) =>
           ShapeL -> (a -> a -> a) -> a -> T v a -> T v a
reduceT sh f !z a@(T _ _ v)
  | l == 0 = scalarT z
  | otherwise = scalarT $! (if vLazyElems v then lazy e else e)
  where !l = product sh
        e = case routeT sh l a of
          RFill (Axes t n (InnerFirst outer)) ao _ ->
            case outer of
              [] | vLazyElems v -> rows t n [] ao
                 | otherwise -> row z t n ao v f
              [axis]
                | not (longRowT n) ->
                  foldl' f z (build $ \cons nil ->
                    elemsT True (Axes t n (InnerFirst [axis])) ao v cons nil)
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

-- Right fold via toListT.  With an f strict in its second argument, as (+) is,
-- the stack grows a frame an element on an 'RSlice' and on an 'RFill' of no
-- outer axis; on 'RRuns' and on an 'RFill' of outer axes, whose runs and rows
-- are folded last first, a frame a run or a row plus the length of one: on GHC
-- HEAD 10.1.20261120 (2026-12-20), foldr (+) 0 of [400, 500] Storable Doubles
-- allocated 16.5 bytes an element on a dense view and 0.08 on a view of runs
-- and on a transposed one.  Since foldr f z (xs ++ ys) == foldr f (foldr f z
-- ys) xs, cutting the slice and the one row into blocks folded last first would
-- keep the fold's meaning and bound the stack as on 'RRuns'; left, to limit
-- complication, until the depth becomes a bottleneck for anybody.
{-# INLINE foldrT #-}
foldrT
  :: (Vector v, VecElem v a) => ShapeL -> (a -> b -> b) -> b -> T v a -> b
foldrT sh f z a = foldr f z (toListT sh a)

-- Traversal via toListT/fromListT, the latter applied in part for the reason at
-- fromVectorT: saturated, it applies T in full, at the cost given there.
{-# INLINE traverseT #-}
traverseT
  :: (Vector v, VecElem v a, VecElem v b, Applicative f)
  => ShapeL -> (a -> f b) -> T v a -> f (T v b)
traverseT sh f a = fmap (fromListT sh) (traverse f (toListT sh a))

-- Fast check if all elements are equal, agreeing with allSame.  Of two or
-- more elements, the first is compared with all, itself included, which
-- gives allSame's answer as long as an element unequal to itself, as NaN
-- is, is unequal to all others.
{-# INLINABLE allSameT #-}
allSameT :: (Vector v, VecElem v a, Eq a) => ShapeL -> T v a -> Bool
allSameT sh t@(T _ ao v)
  -- A broadcast compares its element with itself, as allSame of its list
  -- does, which a NaN fails.  The fold gives the same answer, at a cost:
  -- without this arm, on GHC HEAD 10.1.20261120 (2026-12-28), allSameA of a
  -- scalar broadcast to [3, 3] ran 641 instructions a call where 539.
  | vLength v == 1 = product sh <= 1 || vUnsafeWithElem v 0 (\ x -> x == x)
  -- One element is not compared, so not evaluated.
  | all (== 1) sh = True
  | otherwise = case cellAxesT sh t of
      (Axes _ 0 _, _) -> True
      -- The element compared with all is the one at index zero, which sits
      -- at the offset.  Elements stored unevaluated are left for == alone to
      -- evaluate, and there it is compared with itself first: it is evaluated
      -- once, before the fold, and the answer is the same, since an element
      -- unequal to itself makes it False.  Without, allSameA of [400, 500]
      -- equal boxed Doubles ran 20 instructions an element where 15, and on a
      -- view of runs 24 where 14, on GHC HEAD 10.1.20261120 (2026-12-15).
      --
      -- At the other vectors each function of the fold reads the element
      -- for itself: handed over, it cost Unboxed Bools up to 3 times the
      -- instructions, its tag read from the heap at every element.  Read so at
      -- boxed vectors, it cost Doubles and Int16s up to 8 and 10% more and
      -- spared rows of Bools 4%.  These figures are on the same compiler
      -- (2026-12-28).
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

-- Make each Rect be of size h * w, its lines padded on the right to one width
-- and only then on the left, so that they keep their places to one another.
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

-- Pretty-print an array as its elements laid out in rows by its shape,
-- which is not shown otherwise: arrays of shapes [3] and [1,3] print alike,
-- and every array with no elements has no rows, so prints as the same empty
-- box, or as nothing below prettyNormal, "()" at a precedence above 10.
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

-- In linear time: the subarrays split off one list, which reading each through
-- 'indexT' would walk from its head, and joined by a right fold.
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

-- The padded array alone, its callers computing its shape: a shape returned
-- beside it, forced for their checks, built the array before them.
{-# INLINE padT #-}
padT :: forall v a . (Vector v, VecElem v a)
     => a -> [(Int, Int)] -> ShapeL -> T v a -> T v a
padT v aps ash at
  | all (== (0, 0)) aps = at  -- no padding: the array itself
  | otherwise = padCopyT v aps ash at

-- padT past its test for no padding, which pad of the generic modules makes
-- itself before calling this: the padding list is not empty here.  With the
-- test in padT alone, inlined into pad, it became a loop over the padding run
-- at every call (https://gitlab.haskell.org/ghc/ghc/-/work_items/28016), where
-- pad's own test of a constant padding is a constant: pad of no padding ran
-- 27 to 105 instructions a call more, up to 20.7%, on GHC HEAD 10.1.20261019
-- (2026-10-22), though summed boxed Shaped pad.outer allocated 32 bytes a call
-- less, its result returned unboxed.
{-# INLINE padCopyT #-}
padCopyT :: forall v a . (Vector v, VecElem v a)
         => a -> [(Int, Int)] -> ShapeL -> T v a -> T v a
padCopyT v aps ash at =
  fromVectorT ss $ vConcatPadN len v $ pad' aps ash st at
  where pad' :: [(Int, Int)] -> ShapeL -> [Int] -> T v a
             -> [Either Int (ShapeL, T v a)]
        -- The last padded dimension's block is taken whole, as its view, which
        -- vConcatPadN writes into its place in the result, and not recursed
        -- into: recursing made each core a subarray of that dimension, a scalar
        -- where the innermost dimension is padded, and so a slice and an indexT
        -- per element; on views of about 200000 Doubles with the innermost
        -- dimension padded, the block taken whole, then as toVectorListT's
        -- list, took 0.01 to 0.32 of the time.  Not as a vector toVectorT
        -- fills, which vConcatPadN would copy again.  An empty padding list,
        -- which no caller gives, has no equation here or in padS: here it would
        -- be one more copy of the code that writes a view.
        pad' [(l,h)] (s:sh) (!n:_) t =
          [Left (n*l), Right (s:sh, t), Left (n*h)]
        -- These indices are walked where the result is empty too, so there a
        -- huge extent keeps pad from returning in reasonable time.  Of three
        -- ways to test for it, len first, no parts where len is 0 and no index
        -- where the inside is empty, each cost pads of arrays with elements
        -- up to 4.2% to 5.1% more instructions on GHC HEAD 10.1.20261120
        -- (2026-12-23).
        pad' ((l,h):ps) (s:sh) (!n:ns) t =
          Left (n*l) : concatMap (parts ps sh ns t) [0..s-1]
            ++ [Left (n*h)]
        -- The message written out at each equation: one local binding for it,
        -- which pad', padS and padded shared, cost Shaped pad 96 bytes a call
        -- at [3, 3] and 0.06 to 0.07 an element at [400, 500] on GHC HEAD
        -- 10.1.20261019 (2026-10-21).
        pad' _ _ _ _ = error $
          "padCopyT: violated contract: padding list empty or past the rank "
            ++ show (length aps, length ash)
        -- The parts of core i of an outer padded dimension of t.  Where one
        -- padded dimension is left they are written out, so that the loop
        -- vConcatPadN makes of the parts takes these as they are, and no list
        -- of them is built for it.  Stands in for the SpecConstr that -O1
        -- leaves off.
        {-# INLINE parts #-}
        parts :: [(Int, Int)] -> ShapeL -> [Int] -> T v a -> Int
              -> [Either Int (ShapeL, T v a)]
        parts [(l,h)] (s:sh) (!n:_) t =
          \ i -> [Left (n*l), Right (s:sh, indexT t i), Left (n*h)]
        parts ps sh ns t = padS ps sh ns . indexT t
        -- As parts, for padS, whose list of parts is built: given the core
        -- evaluated, or each would hold a thunk of it.  In pad' too, it cost
        -- small Dynamic and Ranked pad 5 to 6% more instructions, all of them
        -- spills, on GHC HEAD 10.1.20261120 (2026-12-28).
        {-# INLINE partsS #-}
        partsS :: [(Int, Int)] -> ShapeL -> [Int] -> T v a
               -> [Either Int (ShapeL, T v a)]
        partsS [(l,h)] (s:sh) (!n:_) =
          \ !t -> [Left (n*l), Right (s:sh, t), Left (n*h)]
        partsS ps sh ns = padS ps sh ns
        -- pad' strict in the subarray, so that the T's fields pass through
        -- the recursion, not the T; pad' itself stays lazy in the array it is
        -- given, which a strict one would take apart and build again.  With no
        -- equation for one padded dimension: parts and partsS take the last
        -- one.
        padS :: [(Int, Int)] -> ShapeL -> [Int] -> T v a
             -> [Either Int (ShapeL, T v a)]
        padS ((l,h):ps) (s:sh) (!n:ns) !t =
          Left (n*l) : concatMap (partsS ps sh ns . indexT t) [0..s-1]
            ++ [Left (n*h)]
        padS _ _ _ _ = error $
          "padCopyT: violated contract: padding list empty or past the rank "
            ++ show (length aps, length ash)
        -- By getStridesT, as fromVectorT's strides are: with either of the two
        -- alone by sizeStridesT, Dynamic and Ranked pad allocated 40 bytes a
        -- dimension more on GHC HEAD 10.1.20261019 (2026-10-26), and with this
        -- one ran up to 160 instructions a call more.
        len : st = getStridesT ss
        -- The padded shape, which fails on more pairs than dimensions even
        -- where an empty dimension stops pad' or padS before the surplus
        -- pair.  Each extent and the rest of the shape built evaluated: lazy,
        -- at -O1 on GHC HEAD 10.1.20261019 (2026-10-26) the specialisation
        -- benchmark's Dynamic and Ranked pad allocated 80 bytes and ran about
        -- 61 instructions a call more for each pair of the padding.
        ss = padded aps ash
        padded ((l,h):ps) (s:sh) = let !x = l+s+h; !r = padded ps sh in x : r
        padded [] sh = sh
        padded _ [] = error $
          "padCopyT: violated contract: padding list longer than the rank "
            ++ show (length aps, length ash)

-- The view of the first shape given, of strides the second, reshaped from the
-- view of the third shape of the same size, sharing its vector where its
-- vector is one element or 'simpleReshape' serves, and copied otherwise.
{-# INLINE reshapeT #-}
reshapeT :: (Vector v, VecElem v a)
         => ShapeL -> [Int] -> ShapeL -> T v a -> T v a
reshapeT sh st sh' t@(T ost oo v)
  | vLength v == 1 = T (map (const 0) sh) 0 v  -- a singleton vector
  | Just nst <- simpleReshape ost sh' sh = T nst oo v
  | otherwise = T st 0 $ toVectorT sh' t

-- Check if a reshape is just adding/removing some dimensions of
-- size 1, in which case it can be done by just manipulating
-- the strides.  Given the old strides, the old shapes, and the
-- new shape it will return the possible new strides.
simpleReshape :: [Int] -> ShapeL -> ShapeL -> Maybe [Int]
simpleReshape osts os ns
  | filter (1 /=) os == filter (1 /=) ns = Just $ loop ns sts'
    -- Old and new dimensions agree where they are not 1.
    where
      -- Get old strides for non-1 dimensions
      sts' = [ st | (st, s) <- zip osts os, s /= 1 ]
      -- Insert stride 0 for all 1 dimensions in new shape.
      loop [] [] = []
      loop (1:ss)     sts  = 0  : loop ss sts
      loop (_:ss) (st:sts) = st : loop ss sts
      loop _ _ = error $
        "checkedT: violated contract: not one stride per dimension "
          ++ show (osts, os, ns)
simpleReshape _ _ _ = Nothing

-- f applied n times, each result forced.
{-# INLINE applyN #-}
applyN :: Int -> (b -> b) -> b -> b
applyN n f = go n
  where go !j !x | j <= 0 = x
                 | otherwise = go (j - 1) (f x)

-- Whether the order-free reductions fold each run of a view of runs, and the
-- one slice of a view that is a part of its vector, out of line, by a local
-- NOINLINE function (@foldSlice@ in 'foldNumT', @slice@ in 'foldCellsT').
-- It captures no vector, so that it floats to the top level specialised and
-- allocates nothing: one capturing the vector is a closure allocated at
-- each call, and boxed sumA of a view of runs allocated 280 bytes a call
-- where 256.  Its signature names the enclosing function's @v@ and @a@: this
-- module is Haskell2010, and a generalised local function abstracts over the
-- dictionaries and floats out unspecialised.  The figures here are on GHC HEAD
-- 10.1.20261120, 2026-12-17.  Folded inline, the element loop of a boxed run
-- shares registers with the walk of the runs and spills; out of line, sumA and
-- productA of large boxed views of runs ran 8.7 to 8.9% fewer instructions a
-- call, anyA 7.9 to 8.0%, allA 7.3 to 7.4% and allSameA 14%.  A Storable or
-- Unboxed run loses out of line, by 0.5% at long runs and 46 instructions a
-- call at [3, 3] in a lab, hence 'vLazyElems'.  Short runs stay inline, where a
-- call a run cost small boxed views of runs 4 to 8% more instructions; the test
-- costs them two instructions a call, and a fold that stops in its first run
-- pays for the call, allSameA of a view of seven windows 15 instructions a call
-- more.
{-# INLINE runOutOfLineT #-}
runOutOfLineT :: Vector v => v a -> Int -> Bool
runOutOfLineT v n = vLazyElems v && longRowT n

-- Whether a run or a row has the elements for which a call of a function that
-- folds it pays.  On GHC HEAD 10.1.20261120 (2026-12-27), at boxed Doubles,
-- a call a row cost reduce of a function GHC knows up to 1.5% at rows of 24
-- elements and gained at every length measured from 32 up, to 400; a call a run
-- gained from 24 up in sumA, productA, anyA, allA and allSameA.
{-# INLINE longRowT #-}
longRowT :: Int -> Bool
longRowT n = n >= 32

-- Note: assumes + is commutative&associative.  A strict left fold from 0 over
-- the parts, as 'sum' of their list folds: each slice's sum, and on 'RFill'
-- each element.  A run a broadcast repeats in a row, by the axis of stride 0
-- the merge can leave just outside it, is summed once and its sum added once
-- a copy, the additions a walk of every copy makes, in its order.  That arm
-- is matched in 'foldNumT', each other route in an alternative of its own
-- with the fold inlined there: with the copies returned beside the route by a
-- function, sumA and productA allocated 24 to 64 bytes a call more on small
-- arrays, on GHC HEAD 10.1.20261019 (2026-10-21).  With the other routes in one
-- default alternative, that compiler gave sumA and productA the same Core on
-- 2026-10-24, but on GHC 9.12.4 they built the route, 24 to 64 bytes a call at
-- every size, and ran 12 to 32 instructions a call more on small arrays and, on
-- the dense, reversed and strided views, 2 an element more at boxed [400, 500].
{-# INLINE sumT #-}
sumT :: (Vector v, VecElem v a, Num a) => ShapeL -> T v a -> a
sumT sh t = foldNumT (+) vSum 0 sh t

-- Note: assumes * is commutative&associative.  Folded as 'sumT' folds.
{-# INLINE productT #-}
productT :: (Vector v, VecElem v a, Num a) => ShapeL -> T v a -> a
productT sh t = foldNumT (*) vProduct 1 sh t

-- The fold of 'sumT' and 'productT', by the function, its reduction of
-- a vector and its value on no elements.
{-# INLINE foldNumT #-}
foldNumT :: forall v a. (Vector v, VecElem v a) =>
            (a -> a -> a) -> (v a -> a) -> a -> ShapeL -> T v a -> a
foldNumT op vop z sh t@(T _ _ v)
  | l == 0 = z
  | otherwise = case unorderedRouteT sh l t of
      RRuns (Axes 1 m (InnerFirst (Axis 0 n : outer))) o _ ->
        runSlicesT (Axes 1 m (InnerFirst outer)) o v
          (\ s k !acc -> let !y = vop s in k (applyN n (`op` y) acc)) id z
      RRuns axes@(Axes _ n _) o l'
        | runOutOfLineT v n ->
          runSlicesT axes o v (\ s k !acc -> k (foldSlice acc s)) id z
        | otherwise -> fold (RRuns axes o l')
      RSlice o l'
        -- The slice is an arm of its own, as in 'routeSlicesT'.  Inline, the
        -- loop over a boxed slice of 32 to 150 elements ran 5 to 13%, over one
        -- of Word8s multiplied up to 25%, more instructions than out of line
        -- (GHC HEAD 10.1.20261120, 2026-12-28).
        | o == 0 && vLength v == l' -> vop v
        | runOutOfLineT v l' -> foldSlice z (vUnsafeSlice o l' v)
        | otherwise -> vop (vUnsafeSlice o l' v)
      RFill axes o l' -> fold (RFill axes o l')
  where !l = product sh
        -- Out of line, as 'runOutOfLineT' says.
        {-# NOINLINE foldSlice #-}
        foldSlice :: a -> v a -> a
        foldSlice !acc s = acc `op` vop s
        {-# INLINE fold #-}
        fold route = routeFoldT v route
          (\ s k !acc -> k (acc `op` vop s)) (\ x k !acc -> k (acc `op` x)) id z

-- Note: assumes max is commutative&associative.  Any view but one slice folds
-- max over its elements after the first of them, which starts the accumulator,
-- a view of runs run by run by 'vFold' and an 'RFill'
-- view walked and not filled, so that the fold carries the accumulator alone:
-- carrying a flag too, whether an element has been taken, an 'RFill' view of
-- Storable Doubles took 2.8 times the time of the fill and 'vMaximum'.  That
-- stands in for the SpecConstr that -O1 leaves off: on GHC HEAD 10.1.20261019
-- (2026-10-24) the flag cost the specialisation benchmark's maximumA and
-- minimumA of a scaled view 27 to 30 instructions an element at Storable and
-- Unboxed [400, 500] and 10 to 11 at boxed, and with -fspec-constr none at
-- Storable and Unboxed [400, 500] and 18 to 20 a call there at [3, 3], while
-- at boxed it saved 1 an element.  Not kept for views of runs, on GHC HEAD
-- 10.1.20261120 (2026-12-19): each run's 'vMaximum', folded under that flag,
-- which at 500 runs of 2 Doubles lying 400 apart took 1.1 to 1.7 times the
-- time; and, for Storable and Unboxed runs of 2 to 4, a walk of the elements
-- along the outer axis, which took 0.6 to 1.1 times this fold's time there but
-- 1.1 to 2.1 times at 20000 runs, past the cache, where it loads each line
-- again for every element of a run.  Walking so, anyA took 13 to 17 times as
-- long to find the second element of 500 runs.  A view that is one slice takes
-- its maximum as it is: folded as runs are, on a dense array of boxed Doubles
-- it ran 12% more instructions.
{-# INLINE maximumT #-}
maximumT :: (Vector v, VecElem v a, Ord a) => ShapeL -> T v a -> a
maximumT sh t = extremumT "maximumT" max vMaximum sh t

-- Note: assumes min is commutative&associative.  Folded as 'maximumT' folds.
{-# INLINE minimumT #-}
minimumT :: (Vector v, VecElem v a, Ord a) => ShapeL -> T v a -> a
minimumT sh t = extremumT "minimumT" min vMinimum sh t

-- The fold of 'maximumT' and 'minimumT', by the function and its reduction of
-- a vector, the name the error's.  The fold compares no element with itself,
-- which can fail where comparing it with the others does not: max of the pair
-- (1, undefined) and itself does.  The fold's start is read forced, where
-- Storable's read is a thunk holding the vector
-- (https://github.com/haskell/vector/issues/570).
{-# INLINE extremumT #-}
extremumT :: (Vector v, VecElem v a) =>
             String -> (a -> a -> a) -> (v a -> a) -> ShapeL -> T v a -> a
extremumT name op vop sh t@(T _ _ v) = case cellAxesT sh t of
  (Axes _ 0 _, _) -> error $ name ++ ": violated contract: empty view"
  (Axes 1 n (InnerFirst []), o) -> vop (wholeOrSliceT o n v)
  (axes@(Axes 1 _ _), o) ->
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

-- The fold of a non-empty canonical view row by row after its first element,
-- which starts the accumulator.  The row function folds a count of elements from
-- an offset into the accumulator and hands on the offset where it ends.  The
-- first row, which lacks the first element, is folded before the loop, so that
-- the loop's rows are all of one length.  Under one outer axis the next row is
-- found from the start of the last, one addition, and not from its end, two:
-- on GHC HEAD 10.1.20261120 (2026-12-27) the second costs runs of 2 elements 7
-- to 8% more instructions.  Under more outer axes it is found from the end: from
-- the start, a large boxed view of rank 3 ran 18% more.
--
-- The stride between those rows is an argument of their loop, though no row
-- changes it: captured, it cost maximumA of 40 boxed runs of 2 Int16s 1.6% more
-- instructions (GHC HEAD 10.1.20261120, 2026-12-28).
--
-- INLINE [0], and not INLINE, so that the simplifier meets a call in its runs
-- before the last phase: with INLINE it simplified the walk in each of them,
-- and GHC allocated 1 to 2% more compiling this module, DynamicG and ShapedG.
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

-- The fold of 'anyT', 'allT' and 'allSameT' over the axes of 'cellAxesT',
-- stopping at the first element that decides: by || or &&, by vAny or vAll,
-- which folds a slice so, and from the value on no elements.  An element is
-- tested by @test@ against what @with@ makes of the vector and of @e@.
--
-- The loops are in three functions out of line: @slice@ for a view of one slice
-- and for each long boxed run ('runOutOfLineT'), and @runs@ and @block@ for the
-- runs and for the rows of elements under the innermost of the outer axes, the
-- offsets of those further out coming from 'outerOffsetsT'.  Inlined beside
-- the walk of the axes, the loops cost anyA and allA of large views up to 17%
-- more instructions, and once 38%, than beside the route they took before
-- it.  An element of @block@ steps its offset alone, to the end of the row:
-- counted as well, rows took up to 16% more instructions.  Runs of up to 8
-- elements are left to @block@: as slices, those of 2 took up to 10% more and
-- those of 8 up to 8%, though at some views up to 2% fewer.  The figures are
-- on GHC HEAD 10.1.20261120 (2026-12-28).
{-# INLINE foldCellsT #-}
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

-- Note: assumes || is commutative, which it is not where the predicate fails.
{-# INLINE anyT #-}
anyT :: (Vector v, VecElem v a) => ShapeL -> (a -> Bool) -> T v a -> Bool
anyT sh p t@(T _ _ v) =
  foldCellsT (||) vAny False (\ _ c k -> k c) (const p) () v (cellAxesT sh t)

-- Note: assumes && is commutative, as 'anyT' assumes || is.  Folded as 'anyT'
-- folds.
{-# INLINE allT #-}
allT :: (Vector v, VecElem v a) => ShapeL -> (a -> Bool) -> T v a -> Bool
allT sh p t@(T _ _ v) =
  foldCellsT (&&) vAll True (\ _ c k -> k c) (const p) () v (cellAxesT sh t)

-- INLINE: F1, directly fusing: it consumes its list once, by a map, which
-- fold/build fuses with a producer's build where it is inlined.
--
-- A view that is one slice of its vector is copied by vForce, the vector being
-- the caller's, and any other filled, by 'forcedVectorT' as 'forceT' does;
-- vUnsafeUpdateOwned updates either in place, rather than copying it a second
-- time.  Taking vUpdate for the slice, beside vUnsafeUpdateOwned for the fill,
-- which names the list twice, took on GHC HEAD 10.1.20261019 (2026-10-23) up to
-- 1.43 times this form's instructions at dense views and about 220 bytes more
-- an update.
{-# INLINE updateT #-}
updateT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [([Int], a)] -> T v a
updateT sh t us = T ss 0 $ vUnsafeUpdateOwned v $ map ix us
  where (l, ss) = sizeStridesT sh
        !v = forcedVectorT sh l t
        ix (is, a) = (sum $ zipWith (*) is ss, a)

-- The view broadcast along the dimensions flagged True, at stride 0, each other
-- dimension taking the next of the array's strides in order.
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

-- Each index list is built under 'build', each component computed as the list
-- is consumed, so that a function that consumes it where it is inlined, as sum
-- does, fuses with it.  Every equation of go bangs the index, which keeps it
-- unboxed: with the first lazy, generate of 200000 Doubles at -O1 allocated
-- 56 bytes an element where 8 at Storable and Unboxed elements, running 1.3
-- times the instructions, and 72 where 24 at boxed ones, running 2.2 times.
-- The innermost stride, the last that 'sizeStridesT' gives, is 1, so the last
-- index is the remainder itself.
{-# INLINE generateT #-}
generateT :: (Vector v, VecElem v a) => ShapeL -> ([Int] -> a) -> T v a
generateT sh f = T ss 0 $ vGenerate s g
  where (s, ss) = sizeStridesT sh
        g i = f (build $ \cons nil ->
                   let go [] !_ = nil
                       go [_] !j = j `cons` nil
                       go (n : ns) !j = case quotRem j n of
                         (q, r) -> q `cons` go ns r
                   in  go ss i)

-- The strides of a rank-1 array are [1] whatever its extent: written out
-- here, in iotaT and in the unravelWith of DynamicG, RankedG and ShapedG, as
-- fromListT and fromVectorT took them from getStridesT while it was recursive,
-- called at each call or, at a constant extent, entered as a constant.  Through
-- those, on GHC HEAD 10.1.20261120 (2026-12-16), the specialisation benchmark's
-- iota and iterateN of an empty array ran up to 110 and 162 instructions a call
-- more, and unravel and unravel.one up to 123 more.
{-# INLINE iterateNT #-}
iterateNT :: (Vector v, VecElem v a) => Int -> (a -> a) -> a -> T v a
iterateNT n f x = T [1] 0 $ vFromListN n $ take n $ iterate f x

{-# INLINE iotaT #-}
iotaT :: (Vector v, VecElem v a, Num a) => Int -> T v a
-- evaluated, as a boxed vGenerate would not
iotaT n = T [1] 0 $ vGenerate' n fromIntegral

-------

-- | Permute the elements of a list, the first argument is indices into the original list.
-- Strict in the result's spine and in every element it selects, which every
-- caller here can afford, all permuting 'Int's.
{-# INLINE permute #-}
permute :: [Int] -> [a] -> [a]
permute is xs = go is
  where go [] = []
        go (i : is') = let !y = ix xs i; !r = go is' in y : r
        ix (y : _) 0 = y
        ix (_ : ys) k = ix ys (k - 1)
        ix [] _ = error "permute: violated contract: index out of range"

-- | Whether the list holds each of 0 to its length less 1, so that it is a
-- permutation of them.
{-# NOINLINE isPermutation #-}
isPermutation :: [Int] -> Bool
isPermutation is = all (`elem` is) [0 .. length is - 1]

-- | Whether no element of the list occurs in it twice.
{-# NOINLINE allDistinct #-}
allDistinct :: [Int] -> Bool
allDistinct (i : is) = i `notElem` is && allDistinct is
allDistinct [] = True

-- | Whether each element of the list is less than the next.
strictlyAscending :: [Int] -> Bool
strictlyAscending (x : xs@(y : _)) = x < y && strictlyAscending xs
strictlyAscending _ = True

-- | A shape and how a list's length differs from the shape's size of n,
-- as 'vFromListExactN' gives it, for an error of fromList: a longer list
-- reads "more than n".
{-# INLINE showShapeLength #-}
showShapeLength :: ShapeL -> Int -> LengthMismatch -> String
showShapeLength sh n TooLong = "(" ++ show sh ++ ",more than " ++ show n ++ ")"
showShapeLength sh _ (TooShort l) = show (sh, l)

-- | A random shape of the given rank: at a rank above 0 about one in ten has an
-- extent of 0, and the others have at most 9999 elements, fewer at small sizes.
--
-- Each extent is drawn within what the ones before it leave of that bound,
-- so that the later ones tend to be smaller, hence the shuffle.  Were
-- the extents drawn apart and the shapes past the bound dropped, most shapes
-- of a high rank would have an extent of 0 and the products of others would
-- wrap.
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

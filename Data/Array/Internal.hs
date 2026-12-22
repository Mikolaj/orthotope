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
module Data.Array.Internal(module Data.Array.Internal) where
import Control.DeepSeq
import Control.Exception (assert)
import Control.Monad.ST (ST)
import Data.Data (Data)
import Data.Kind (Type)
#if !MIN_VERSION_base(4,20,0)
import Data.List (foldl')
#endif
import Data.List (foldl1', sortOn, zipWith4, zipWith5)
import Data.Proxy
import qualified Data.Vector.Generic as VG
import qualified Data.Vector.Generic.Mutable as VGM
import GHC.Exts (Constraint, SpecConstrAnnotation(..), build)
import GHC.Generics (Generic)
import GHC.TypeLits (KnownNat, natVal)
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

  vFromListN n = vFromList . take n

  -- | The list's elements in a vector where the list has exactly the given
  -- number of them, and otherwise how its length differs, the list walked
  -- no further than one element past that number.
  vFromListExactN :: (VecElem v a) => Int -> [a] -> Either LengthMismatch (v a)
  -- Split at n, not taken to n + 1, which wraps at maxBound.
  vFromListExactN n xs = case splitAt n xs of
    (ys, rest) | l < n -> Left (TooShort l)
               | null rest -> Right (vFromListN n ys)
               | otherwise -> Left TooLong
      where !l = length ys

  -- | 'vIndex' at an index in bounds, which the instance need not check: the
  -- default is 'vIndex', and the vector instances read without the check.
  vUnsafeIndex :: (VecElem v a) => v a -> Int -> a
  vUnsafeIndex = vIndex

  -- | 'vSlice' of a slice in bounds, which the instance need not check: the
  -- default is 'vSlice', and the vector instances slice without the check.
  vUnsafeSlice :: (VecElem v a) => Int -> Int -> v a -> v a
  vUnsafeSlice = vSlice

  -- | Materialize a strided view in row-major order, unchecked.  The arguments
  -- are the view's axes (as t'Axes'), the offset, the total element count and
  -- the source vector.  The contract: every extent in the axes is positive,
  -- the count is their product, and every element the axes address from the
  -- offset lies in the source vector.  The vector-backed instances check none
  -- of it, but for an assertion of a positive count that an optimised build
  -- drops unless asserts are kept, and read and write unchecked, so a call that
  -- breaks it reads outside the source or writes outside the result, which can
  -- corrupt memory.  It makes 'toVectorT' and 'toVectorListT' fast: what they
  -- do not hand out as slices of the source they fill through it, over the
  -- view's canonical axes ('routeT'), and the vector instances write a mutable
  -- buffer across runs, which no other method can ('vGenerate' is stateless).
  --
  -- The default lists the view's elements by 'elemsT', as 'toListT' can, and
  -- builds its result from that list.  The vector-backed instances override it
  -- with the faster mutable fill 'genericUnsafeFillStrided', each passing the
  -- run length from which it copies runs whole.  An instance that keeps the
  -- default fills element by element every view that is not one slice, runs
  -- of a contiguous view included, which 'toVectorT' and the operations built
  -- on it then pay: override it, with 'genericUnsafeFillStrided' where the
  -- vector type is an instance of 'Data.Vector.Generic.Vector', or risk their
  -- slowness on such views.
  vUnsafeFillStrided :: (VecElem v a) => Axes -> Int -> Int -> v a -> v a
  vUnsafeFillStrided axes !ao l !v = vFromListN l (elemsT axes ao v (:) [])

  -- | The vector with its elements in storage of its own, so that it keeps
  -- alive no longer vector, as a slice of one does.  It can copy a vector that
  -- is no slice too.  The vector instances copy by the vector package's force.
  vForce :: (VecElem v a) => v a -> v a

  -- | The vector of no elements.  The default, 'emptyVector', serves the boxed,
  -- Storable and Unboxed vector instances alike.
  vEmpty :: (VecElem v a) => v a
  default vEmpty :: (VecElem v a, VG.Vector v a) => v a
  vEmpty = emptyVector

class None a
instance None a

-- This instance serves as a reference semantics.  Pretty-printing also uses it,
-- for the array of rendered elements.
instance Vector [] where
  type VecElem [] = None
  vIndex = (!!)
  vLength = length
  vToList = id
  vFromList = id
  vFromListN = take
  vSingleton = pure
  vReplicate = replicate
  vMap = map
  vZipWith = zipWith
  vZipWith3 = zipWith3
  vZipWith4 = zipWith4
  vZipWith5 = zipWith5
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
  vGenerate n f = map f [0 .. n-1]
  vAll = all
  vAny = any

prettyShowL :: (Pretty a) => PrettyLevel -> a -> String
prettyShowL l = render . pPrintPrec l 0

-- | The type /T/ is the internal type of arrays.  In general,
-- operations on /T/ do no sanity checking as that should be done
-- at the point of call.
--
-- A @T@ is a view of its vector: it reads the vector through the offset
-- and the strides and copies nothing, so a slice, a transposition or
-- a broadcast of an array is another @T@ view over the same vector.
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

-- The strides of the view and its elements, of the shape given, reduced
-- to normal form, and no element outside it: the part of the vector it reads
-- where it reads every element of one part, and otherwise its elements without
-- its broadcast dimensions, which repeat what the rest holds.
{-# INLINE rnfViewT #-}
rnfViewT :: (Vector v, VecElem v a, NFData (v a)) => ShapeL -> T v a -> ()
rnfViewT sh t@(T ss _ v) = rnf ss `seq` case readRangeT sh t of
  Range lo n -> rnf (vSlice lo n v)
  NoRange | 0 `elem` sh -> ()
          | otherwise -> let (_, rsh, r) = dropBroadcastT sh t
                         in  rnf (toVectorListT rsh r)

-- | The shape of an array is a list of its dimensions.
type ShapeL = [Int]

-- A shape with a negative extent, or with more elements than an Int counts.
-- After an extent of 0 only a negative one makes the shape bad,
-- and after the size passes maxBound so does the lack of a 0 to follow.
badShape :: ShapeL -> Bool
badShape = go 1
  where go !_ [] = False
        go !n (s : ss) | s < 0 = True
                       | s == 0 = any (< 0) ss
                       | n > maxBound `quot` s = any (< 0) ss || 0 `notElem` ss
                       | otherwise = go (n * s) ss

-- The sum of non-negative extents, or -1 where it is past 'maxBound', where
-- an extent made by adding them would wrap.
sumExtents :: [Int] -> Int
sumExtents ss =
  foldr (\ s k !n -> if n > maxBound - s then -1 else k (n + s)) id ss 0

-- Whether non-negative extents sum past 'maxBound'.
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
-- The loops, here and in 'compareT', are written out rather than taken
-- from the vectors' own '==' and 'compare', whose inner step receives
-- every element of the first Storable vector as a thunk and then boxes it
-- (https://github.com/haskell/vector/issues/570): on two Storable vectors
-- of 60000 Doubles, at -O1 on GHC HEAD 10.1.20261120 (2026-12-12), '==' ran
-- 3.6 times the instructions of the loop and allocated 72 bytes an element.
-- They read two slices from 0, which folds the offsets of the parts into the
-- vectors' own.
{-# INLINABLE equalT #-}
equalT :: (Vector v, VecElem v a, Eq a)
       => ShapeL -> ShapeL -> T v a -> T v a -> Bool
equalT s s' x@(T _ _ vx) y@(T _ _ vy)
  | Range lo n <- sameRangeT s s' x y =
      eqWith vx vy lo (lo + offset y - offset x) n
  | s /= s' = False
  | 0 `elem` s = True
  | otherwise = foldPartsT (&&) True (==) eqWith s (product s) x y
  where eqWith u w !ox !oy !k =
          loop (vUnsafeSlice ox k u) (vUnsafeSlice oy k w) 0
          where loop !u' !w' !i = i >= k
                  || (vIndex u' i == vIndex w' i && loop u' w' (i + 1))

-- Fold two non-empty arrays of the shape and the count given part by part, in
-- the order of their views: c combines what goWith u w p q n makes of each pair
-- of parts, n elements of u from p and of w from q, or elemWith of the two
-- elements where a walk goes element by element, and e ends the fold.  Two views
-- of the same strides read their vectors alike, from offsets that may differ,
-- and fold without the broadcast dimensions, if any, which repeat what the rest
-- holds, part by part along the route ('routePartsT').  Otherwise a view and
-- a slice fold as the view's parts against the slice from its start on, and any
-- other pair as the first view's parts against the second normalized, a slice
-- of its own.  No case reads an element outside the views or materializes one
-- but the last, which copies the second.
--
-- The continuations ending a walk against a slice bang the cursor they are
-- handed, which keeps it unboxed.  On GHC HEAD 10.1.20261120 (2026-12-20),
-- with goWith in place of elemWith, == and compare of two views of 200000
-- Doubles that skip every second element, and of a transposed view and a dense
-- one, ran 1.9 to 4.1 times the instructions.  The callers tell the empty
-- arrays: told here, they took compare 1.2 times the instructions.
{-# INLINE foldPartsT #-}
foldPartsT :: (Vector v, VecElem v a)
           => (r -> r -> r) -> r -> (a -> a -> r)
           -> (v a -> v a -> Int -> Int -> Int -> r)
           -> ShapeL -> Int -> T v a -> T v a -> r
foldPartsT c e elemWith goWith s !l x@(T _ _ vx) y@(T _ _ vy)
  | strides x == strides y =
      let route = case routeT s l x of
            -- One slice repeats nothing, so its strides need no search.
            rx@(RSlice _ _) -> rx
            rx | 0 `notElem` strides x -> rx
               | otherwise -> routeDropBroadcastT s x
      in  routePartsT route (\p n rest -> go p (p + d) n `c` rest)
                      (\p rest -> elemAt vx vy p (p + d) `c` rest) e
  | otherwise = case (routeT s l x, routeT s l y) of
      (rx, RSlice oy _) -> against rx vy oy
      (RSlice ox _, ry) ->
        routePartsT ry (\p n rest !q -> go q p n `c` rest (q + n))
                    (\p rest !q -> elemAt vx vy q p `c` rest (q + 1))
                    (\ !_ -> e) ox
      (rx, ry) -> against rx (routeVectorT vy ry) 0
  where
    !d = offset y - offset x
    go = goWith vx vy
    -- One walk of x's parts, against y's slice or y normalized.
    against rx !vz !oz =
      routePartsT rx (\p n rest !q -> goWith vx vz p q n `c` rest (q + n))
                  (\p rest !q -> elemAt vx vz p q `c` rest (q + 1))
                  (\ !_ -> e) oz
    -- Both reads are in bounds, but x's keeps its check: unchecked too, on GHC
    -- HEAD 10.1.20261120 (2026-12-22), it took == of two views in runs of two
    -- Storable Doubles 4% more instructions, a register spilled at every run.
    elemAt u w p q = elemWith (vIndex u p) (vUnsafeIndex w q)

-- Compare two arrays of the same shape lexicographically in row-major order, as
-- 'foldPartsT' folds them.  Without the broadcast dimensions the order is kept:
-- the first element that differs in the views is the first one that differs in
-- what remains.
{-# INLINABLE compareT #-}
compareT :: (Vector v, VecElem v a, Ord a)
            => ShapeL -> T v a -> T v a -> Ordering
compareT s x y
  | l == 0 = EQ
  | otherwise = foldPartsT (Prelude.<>) EQ compare cmpWith s l x y
  where !l = product s
        cmpWith u w !ox !oy !k =
          loop (vUnsafeSlice ox k u) (vUnsafeSlice oy k w) 0
          where loop !u' !w' !i
                  | i >= k = EQ
                  | otherwise = case compare (vIndex u' i) (vIndex w' i) of
                      EQ -> loop u' w' (i + 1)
                      o -> o

-- Given the dimensions, return the stride in the underlying vector
-- for each dimension.  The first element of the list is the total length.
{-# INLINE getStridesT #-}
getStridesT :: ShapeL -> [Int]
getStridesT = scanr (*) 1

-- Convert an array to a list of its elements in row-major order.
-- The first argument is the array shape.
--
-- Dispatches on 'routeT' as 'toVectorListT' does: an 'RSlice' lists its
-- slice, an 'RRuns' each run's slice as 'runSlicesT' reaches it, and an
-- 'RFill' its elements one by one over the canonical axes ('elemsT'),
-- where a fill followed by 'vToList' would materialize the whole array
-- before the first element.  So the list is lazy on every route: a
-- consumer that stops early walks only a prefix, and the 'build' form
-- fuses with a consumer that sees it inlined.  The run slices stay
-- because the element walk costs more: on GHC HEAD 10.1.20261120
-- (2026-12-20), a fused 'sum' over runs of 2 to 8 Doubles ran 1.1 to 1.4
-- times the instructions.  An 'RSlice' is sliced even where the slice is the
-- whole vector, as in 'nonEmptyVectorT': by 'wholeOrSliceT', a fused
-- consumer's loop is compiled once for each of the two outcomes, and on
-- the same compiler Shaped's boxed foldr of [3, 3] ran 9 instructions
-- a call more, though the sum of a large boxed list 1 an element fewer,
-- in as many cycles.
{-# INLINE toListT #-}
toListT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [a]
toListT sh a@(T _ _ v)
  | l == 0 = []
  | otherwise = case routeT sh l a of
      RSlice ao _ -> vToList (vUnsafeSlice ao l v)
      RRuns axes ao _ -> build $ \cons nil ->
        runSlicesT axes ao v (\s rest -> foldr cons rest (vToList s)) nil
      RFill axes ao _ -> build $ \cons nil -> elemsT axes ao v cons nil
  where !l = product sh

-- | The contiguous slice of its vector holding exactly the elements a view
-- accesses: its start and its length, or NoRange; each function returning one
-- says in its comment when it returns NoRange.
data Range = Range !Int !Int | NoRange
  deriving (Eq, Show)

-- The start and length of the contiguous slice of the vector holding exactly
-- the elements the array accesses, broadcasts and overlapping windows included,
-- and NoRange if it accesses no element or skips one.  Over the axes sorted
-- by absolute stride, less those of stride 0 or extent 1, the array accesses
-- one contiguous slice if each stride is at most one more than the reach
-- of the axes before it.
{-# INLINE readRangeT #-}
readRangeT :: ShapeL -> T v a -> Range
readRangeT [n] (T [s] ao _) = range3T n s 1 1 1 1 ao
readRangeT [n1, n2] (T [s1, s2] ao _) = range3T n1 s1 n2 s2 1 1 ao
readRangeT [n1, n2, n3] (T [s1, s2, s3] ao _) = range3T n1 s1 n2 s2 n3 s3 ao
readRangeT sh (T ats ao _)
  | 0 `elem` sh = NoRange
  | otherwise = go 0 $ sortOn fst [ (abs t, s) | (t, s) <- axs ]
  where axs = [ (t, s) | (t, s) <- zip ats sh, t /= 0, s /= 1 ]
        -- the lowest index the array accesses
        lo = ao + sum [ (s - 1) * t | (t, s) <- axs, t < 0 ]
        go !hi [] = Range lo (hi + 1)
        go hi ((t, s) : sts) | t <= hi + 1 = go (hi + (s - 1) * t) sts
                             | otherwise = NoRange

-- readRangeT of the first view where the second has its shape and strides,
-- and NoRange where it has not.
{-# INLINE sameRangeT #-}
sameRangeT :: ShapeL -> ShapeL -> T v a -> T v a -> Range
sameRangeT [n] [m] (T [s] ao _) (T [t] _ _) =
  if n == m && s == t then range3T n s 1 1 1 1 ao else NoRange
sameRangeT [n1, n2] [m1, m2] (T [s1, s2] ao _) (T [t1, t2] _ _) =
  if n1 == m1 && n2 == m2 && s1 == t1 && s2 == t2
  then range3T n1 s1 n2 s2 1 1 ao
  else NoRange
sameRangeT sh sh' x y | sh == sh' && strides x == strides y = readRangeT sh x
                      | otherwise = NoRange

-- readRangeT at rank 3, and at ranks 1 and 2 given axes of extent 1 and
-- stride 1: a view of the canonical strides reads all of one part, an axis of
-- extent 1 or stride 0 reaches nothing, and the axes read one part if each
-- stride is at most one more than the reach of the axes of smaller strides,
-- equal strides ordered by position.
{-# INLINE range3T #-}
range3T :: Int -> Int -> Int -> Int -> Int -> Int -> Int -> Range
range3T n1 !s1 n2 !s2 n3 !s3 ao
  | n1 == 0 || n2 == 0 || n3 == 0 = NoRange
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
{-# INLINE scalarT #-}
scalarT :: (Vector v, VecElem v a) => a -> T v a
scalarT = T [] 0 . vSingleton

-- Convert a scalar array to the actual value.
{-# INLINE unScalarT #-}
unScalarT :: (Vector v, VecElem v a) => T v a -> a
unScalarT (T _ o v) = vIndex v o

-- Make a constant array.
{-# INLINE constantT #-}
constantT :: (Vector v, VecElem v a) => ShapeL -> a -> T v a
constantT sh x = T (map (const 0) sh) 0 (vSingleton x)

-- The measured-fastest fill for 'vUnsafeFillStrided': an allocate-once mutable
-- result, an odometer recursion over the outer dimensions with the input offset
-- stepped additively, the innermost outer level fused into a dedicated loop
-- over the innermost runs, and the innermost-run fill unrolled by two with its
-- bound on the output cursor, so it is sound for zero and negative strides, or,
-- from a run length the instance picks, each run at stride 1 copied whole.  The
-- recursion walks the outer levels as a 'Nest' built over them innermost first,
-- each level holding its 'Axis'.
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
-- as part of the method's contract.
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
{-# INLINABLE genericUnsafeFillStrided #-}
genericUnsafeFillStrided :: forall w a. (VG.Vector w a)
                         => Int -> Axes -> Int -> Int -> w a -> w a
genericUnsafeFillStrided !copyRun (Axes stInner nInner outerAxes) !ao l !v =
  assert (l > 0) $ VG.create fill
 where
  fill :: forall s. ST s (VG.Mutable w s a)
  fill = do
    out <- VGM.unsafeNew l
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
          -- 'VG.elemseq' forces x for unboxed elements and leaves a boxed
          -- one unforced.  Specialization should simplify it to 'seq' or to
          -- nothing; where it does not, as in an instance polymorphic in
          -- 'Unbox a', it stays a call through the dictionary, which only the
          -- Core of a caller's own call at its concrete arrays shows.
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
          [] -> writeRun 0 ao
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
                    0 ao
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
    return out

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

-- A vector of n elements, the ith what the action at i returns, written as the
-- action returns it: unevaluated where the vector stores an element so, as
-- vector's DoNotUnboxLazy does.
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

-- The map and the zips of the Unboxed instance: each element read as stored,
-- by unsafeIndexM, and each result written unevaluated, by 'genericZipLoop';
-- the instance says why.
{-# INLINE genericMap #-}
genericMap :: (VG.Vector w a, VG.Vector w b) => (a -> b) -> w a -> w b
genericMap f v = genericZipLoop (VG.length v) $ \ i -> f <$> VG.unsafeIndexM v i

{-# INLINE genericZipWith #-}
genericZipWith :: (VG.Vector w a, VG.Vector w b, VG.Vector w c)
               => (a -> b -> c) -> w a -> w b -> w c
genericZipWith f a b = genericZipLoop (VG.length a `min` VG.length b) $ \ i ->
  f <$> VG.unsafeIndexM a i <*> VG.unsafeIndexM b i

{-# INLINE genericZipWith3 #-}
genericZipWith3 :: (VG.Vector w a, VG.Vector w b, VG.Vector w c, VG.Vector w d)
                => (a -> b -> c -> d) -> w a -> w b -> w c -> w d
genericZipWith3 f a b c =
  genericZipLoop (VG.length a `min` VG.length b `min` VG.length c) $ \ i ->
    f <$> VG.unsafeIndexM a i <*> VG.unsafeIndexM b i <*> VG.unsafeIndexM c i

{-# INLINE genericZipWith4 #-}
genericZipWith4 :: ( VG.Vector w a, VG.Vector w b, VG.Vector w c, VG.Vector w d
                   , VG.Vector w e )
                => (a -> b -> c -> d -> e) -> w a -> w b -> w c -> w d -> w e
genericZipWith4 f a b c d =
  genericZipLoop (VG.length a `min` VG.length b `min` VG.length c
                  `min` VG.length d) $ \ i ->
    f <$> VG.unsafeIndexM a i <*> VG.unsafeIndexM b i <*> VG.unsafeIndexM c i
      <*> VG.unsafeIndexM d i

{-# INLINE genericZipWith5 #-}
genericZipWith5 :: ( VG.Vector w a, VG.Vector w b, VG.Vector w c, VG.Vector w d
                   , VG.Vector w e, VG.Vector w f )
                => (a -> b -> c -> d -> e -> f)
                -> w a -> w b -> w c -> w d -> w e -> w f
genericZipWith5 f a b c d e =
  genericZipLoop (VG.length a `min` VG.length b `min` VG.length c
                  `min` VG.length d `min` VG.length e) $ \ i ->
    f <$> VG.unsafeIndexM a i <*> VG.unsafeIndexM b i <*> VG.unsafeIndexM c i
      <*> VG.unsafeIndexM d i <*> VG.unsafeIndexM e i

-- | The route a non-empty view takes once canonicalized: what its consumer does
-- with it, which is what 'toVectorListT', 'toVectorT', 'toListT' and
-- 'foldPartsT' and, on the view with its axes reordered,
-- 'toUnorderedVectorListT', 'toUnorderedVectorT', 'unorderedPartsT',
-- 'unorderedFoldT' and 'extremumT' dispatch on.  A view of no elements
-- (@product sh == 0@) has no route: each answers it before computing one.
--
-- Three constructors: slice the view, walk its runs as slices, or fill a vector
-- from it.  Every route carries the offset it starts at and the count of
-- elements it reads, which is @product sh@, in every caller's hand, so that a
-- consumer takes the route and the vector and nothing beside them.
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
-- measurement, on the specialisation benchmark's small arrays with GHC HEAD
-- 10.1.20261120 (2026-12-20): the bang in 'RRuns' saves 5 instructions a call
-- of anyA and allA and 8 of allSameA on views of runs, where one in 'RFill'
-- would save at most 4 on a view it routes and cost boxed allSameA 1 on
-- a view that is one slice.

-- | An axis as its stride and extent.
data Axis = Axis { axisStride :: !Int, axisExtent :: !Int }

-- At -O2 this library needs workarounds that -O1 does not, and the
-- annotation below is one: it keeps SpecConstr, which -O2 turns on, off
-- 'Axis'.  SpecConstr would unbox the axis that 'sortAxesT' and 'insertAxis'
-- also cons whole, and build a new box where they cons it.  GHC
-- https://gitlab.haskell.org/ghc/ghc/-/work_items/27628 is that reboxing and
-- https://gitlab.haskell.org/ghc/ghc/-/work_items/21562 the boxity analysis
-- that would prevent it; GHC documents the annotation as deprecated.
{-# ANN type Axis NoSpecConstr #-}

-- | Axes innermost first: the orientation 'routeT' and
-- 'unorderedRouteT' write and every consumer of a canonical view reads.
newtype InnerFirst = InnerFirst { innerFirst :: [Axis] }

-- | The axes of a non-empty view: the innermost stride
-- and extent, then the axes outside it, innermost first.  What
-- 'vUnsafeFillStrided' takes, so that it does not have to find the
-- innermost axis in a list.
--
-- In effect a non-empty t'InnerFirst' with a strict head, and the head
-- is two 'Int' fields, unboxed by the type, where an '!Axis' is unboxed
-- only while no consumer keeps its box: as one it measured the same,
-- every consumer taking it apart, and as the head of the list itself,
-- t'InnerFirst' in place of this type, it cost a built t'Axis' and cons a
-- call, 35 to 48 bytes, and more instructions in all but one case.
data Axes = Axes !Int !Int !InnerFirst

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
-- consed unevaluated, so a boxed vector's elements are forced by the consumer
-- alone.  The vector is banged as in 'runSlicesT', every use of it likewise
-- under the consumer's cons.
--
-- The walk is a loop of rows, each a loop of its elements, and under two
-- outer axes or more the odometer is stepped when the innermost of them runs
-- out.  With the innermost axis as the counter of 'offsetsT', the odometer is
-- stepped at the end of every row, out of line, and allocates a level of itself
-- for every row.  On GHC HEAD 10.1.20261120 (2026-12-20), the specialisation
-- benchmark's Storable toList of a small transposed array ran 601 instructions
-- a call that way and allocated 256 bytes, and by the loop of rows 442 and 136;
-- of a large view in windows of two, two outer axes (toList.stride2.rank3),
-- 86930 and 60064, and 50169 and 20144.
--
-- The arms of one outer axis and of none both call 'rowsUnder', a join point
-- holding the one loop: bound above the case, the loop was a function, which
-- foldrA and traverseA of small views of two outer axes allocated without
-- calling it, and a loop in each arm took GHC 2% more instructions to compile
-- Data.Array.Internal.Dynamic, and toList of small views of one row up to 34%
-- more to run.  The arms match the list of outer axes before the axis at its
-- head: with the axis's fields matched first, small views of one outer axis or
-- none ran up to 5 instructions a call more.
--
-- The odometer is left without a bang in 'rows' on purpose, so that a consumer
-- that stops in the first block of rows leaves it unevaluated: with the bang,
-- 'null' of small boxed views of two or three outer axes ran 11 to 18% more
-- instructions.  A lazy consumer, as 'traverseT' is, allocates a thunk of 32
-- bytes a walk for it.
--
-- Not kept, on the same compiler: one loop for every view, the odometer
-- 'OdoDone' under one outer axis or none, which ran up to 25% more instructions
-- in toList of small views of one row; the arm of one outer axis folded into
-- the last, up to 37% more there; the odometer held by a closure made for each
-- block of rows and not passed to 'rows', up to 8% more in foldrA of small
-- views of two or three outer axes; and loops that test the next index in place
-- of their own, no extent being 0, which allocated up to 33 bytes an element
-- more in foldrA of a large transposed array, or ran up to 8% more instructions
-- there.
{-# INLINE elemsT #-}
elemsT :: forall v a b. (Vector v, VecElem v a)
       => Axes -> Int -> v a -> (a -> b -> b) -> b -> b
elemsT (Axes t n (InnerFirst outerAxes)) !start !v cons nil =
  -- TODO: 'vIndex' bounds-checks every element, as an unchecked index
  -- in the 'Vector' class would not.
  case outerAxes of
    [] -> rowsUnder 0 1
    [axis] | Axis so d <- axis -> rowsUnder so d
    axis : above | Axis so d <- axis ->
      let rows !j !o outer
            | j > 0 =
                let go !i !p
                      | i > 0 = cons (vIndex v p) (go (i - 1) (p + t))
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
                      | i > 0 = cons (vIndex v p) (go (i - 1) (p + t))
                      | otherwise = rows s (j - 1) (o + s)
                in  go n o
            | otherwise = nil
      in  rows so d start

-- The offsets of a counter axis's positions under the axes outside it,
-- in row-major order, each handed to the step as the walk reaches it: the loop
-- of 'runSlicesT', of 'routePartsT' and of the runs of 'unorderedPartsT'.  The
-- arguments are the counter axis, the axes outside it innermost first, the
-- start offset, and the step and nil of the 'build' fold the walk is written
-- under.
--
-- 'go' walks the counter axis with a counter and a cursor, and 'block'
-- holds the levels above it, an 'Odometer' stepped only when the
-- counter runs out.  The counter counts down, so that the extent is not live
-- across the loop: counting up, on GHC HEAD 10.1.20261120 (2026-12-19), the
-- specialisation benchmark's reductions of small views of runs ran up to 5
-- instructions a call more and allocated up to 24 bytes more.  One flat loop,
-- and not a fold per level with
-- the rest of the list passed down as a continuation: fused with a
-- consumer's fold, the level form met at every level's exit a
-- continuation it could not see and passed the accumulator to it lazily
-- and boxed, a thunk and a box per run; here every continuation is
-- 'go', 'block' or nil, all known to the compiler, so base's own left
-- folds, 'sum' among them, see a strict known call and allocate nothing
-- per run.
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
  in  block start
            (odometerT start above)

odometerT :: Int -> [Axis] -> Odometer
odometerT !_ [] = OdoDone
odometerT start (axis@(Axis _ d) : above) =
  OdoLevel start d axis (odometerT start above)

-- The offsets 'offsetsT' walks under the outer axes, innermost first, the
-- start alone where there is no outer axis: the walk of 'runSlicesT', of
-- 'routePartsT' on 'RRuns' and of the runs of 'unorderedPartsT'.  On
-- 'RRuns' there is always an outer axis: 'routeOfT' sends a view of one run
-- to 'RSlice', where it is the vector or one slice of it.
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
  | otherwise = vSlice ao l v

-- The view as a slice of its vector, where its elements lie one after another
-- in the linearization order there.
{-# INLINE sliceOfT #-}
sliceOfT :: (Vector v, VecElem v a) => ShapeL -> T v a -> Maybe (v a)
sliceOfT sh (T ats ao v)
  | l < 0 = Nothing
  | vLength v == l = Just v
  | otherwise = Just $ vSlice ao l v
  where !l = denseSize sh ats
        -- The size of a view of the shape and the strides, whatever the strides
        -- of its dimensions of extent 1, where its elements lie one after
        -- another in the linearization order, and otherwise -1.
        denseSize :: ShapeL -> [Int] -> Int
        denseSize (s:ss) (t:ts)
          | s == 1 = n
          | n < 0 || t /= n = -1
          | otherwise = t * s
          where !n = denseSize ss ts
        denseSize _ _ = 1

-- The slices a route stands for, as the cons and nil of a 'build': one
-- slice of the vector, one slice per run, or the view filled as one
-- vector where the uniform run length is one element.
--
-- The whole vector has an arm of its own, the consumer being inlined into
-- each arm.  'wholeOrSliceT' would meet both outcomes in one join point
-- before the consumer, whose loop then reads the vector's fields as that join
-- point's parameters, and a boxed element's evaluation stores them into the
-- stack frame at every element; and a list built of it holds a thunk
-- selecting the vector.
{-# INLINE routeSlicesT #-}
routeSlicesT :: (Vector v, VecElem v a)
             => v a -> Route -> (v a -> b -> b) -> b -> b
routeSlicesT v route cons nil = case route of
  RSlice ao l
    | ao == 0 && vLength v == l -> cons v nil
    | otherwise -> cons (vSlice ao l v) nil
  RRuns axes ao _ -> runSlicesT axes ao v cons nil
  RFill axes ao l ->
    -- No slice can be taken.  Fill the result through 'vUnsafeFillStrided',
    -- whose vector-backed instances write a mutable buffer directly.
    cons (vUnsafeFillStrided axes ao l v) nil

-- The parts of the vector a route reads, in the route's order, by the steps
-- and nil of a right fold: the one slice or a run at a time by step, with
-- the offset and the length of each, or, where the uniform run length is one
-- element, an element at a time by stepElem, with the offset of each.
{-# INLINE routePartsT #-}
routePartsT :: Route -> (Int -> Int -> b -> b) -> (Int -> b -> b) -> b -> b
routePartsT route step stepElem nil = case route of
  RSlice ao l -> step ao l nil
  RRuns (Axes _ n (InnerFirst outerAxes)) ao _ ->
    outerOffsetsT outerAxes ao (\p rest -> step p n rest) nil
  RFill (Axes t n (InnerFirst outerAxes)) ao _ ->
    offsetsT (Axis t n) outerAxes ao stepElem nil

-- The route of a non-empty view without its broadcast dimensions.  Not INLINE:
-- in 'foldPartsT' that took GHC HEAD 10.1.20261120 (2026-12-20) 1% more
-- instructions to compile this module.
routeDropBroadcastT :: ShapeL -> T v a -> Route
routeDropBroadcastT sh a = routeT sh' (product sh') a'
  where (_, sh', a') = dropBroadcastT sh a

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

-- 'toVectorT' given the size.
{-# INLINE sizedVectorT #-}
sizedVectorT :: (Vector v, VecElem v a) => ShapeL -> Int -> T v a -> v a
sizedVectorT sh !l a@(T _ _ v)
  | l == 0 = vEmpty
  | otherwise = routeVectorT v (routeT sh l a)

-- The size of a shape, out of line: inlined where the size goes to 'routeT',
-- the product's loop evaluates the shape's cells and elements there, and
-- across those evaluations GHC saves the vector's three fields in place of
-- the vector (5 instructions an array more in append, on GHC HEAD
-- 10.1.20261120 (2026-12-17)).
{-# NOINLINE shapeSizeT #-}
shapeSizeT :: ShapeL -> Int
shapeSizeT = product

-- 'toVectorT' of an array that is not empty, given its size, for a caller
-- that tests the size once for all the arrays it converts, as the zips do,
-- or converts only an array it knows to be non-empty.  A slice is taken even
-- of the whole vector, not through 'wholeOrSliceT': through it, the zip's
-- loop sits in the join of the two outcomes, and its output buffer, saved once
-- before the loop where there is one outcome, is stored and reloaded at every
-- element (on large dense Storable zipWith3A, 5 instructions an element, 2%
-- of the call, on GHC HEAD 10.1.20261120 (2026-12-17)).
{-# INLINE nonEmptyVectorT #-}
nonEmptyVectorT :: (Vector v, VecElem v a) => ShapeL -> Int -> T v a -> v a
nonEmptyVectorT sh !l a@(T _ _ v) = case routeT sh l a of
  RSlice ao n -> vUnsafeSlice ao n v
  RRuns axes ao n -> vUnsafeFillStrided axes ao n v
  RFill axes ao n -> vUnsafeFillStrided axes ao n v

-- Put the array into a vector of just its elements, in the linearization
-- order.  An array whose elements lie one after another in that order in its
-- vector, whatever the strides of its dimensions of extent 1, keeps the vector,
-- or the slice of it they fill, which keeps the whole vector alive, and
-- otherwise has them copied into a new one; 'forceT' copies them out of
-- a longer vector.
{-# INLINE normalizeT #-}
normalizeT :: (Vector v, VecElem v a) => ShapeL -> T v a -> T v a
normalizeT sh t = fromVectorT sh $ case sliceOfT sh t of
  Just v -> v
  Nothing -> sizedVectorT sh (shapeSizeT sh) t

-- The view with k dimensions of stride 0 inserted before its dimension d,
-- sharing the vector: of extent 1 they add no element, and of a greater one
-- they repeat the view along them.
{-# INLINE insertUnitsT #-}
insertUnitsT :: Int -> Int -> T v a -> T v a
insertUnitsT d k (T ss o v) = T (take d ss ++ replicate k 0 ++ drop d ss) o v

-- The array with its elements in a vector of their own, in the linearization
-- order, which keeps alive no vector the array shares: the part of the vector
-- that a view reads in that order is copied by 'vForce', and any other view
-- is put into a new vector by 'toVectorT'.
{-# INLINE forceT #-}
forceT :: (Vector v, VecElem v a) => ShapeL -> T v a -> T v a
forceT sh t = fromVectorT sh $ case sliceOfT sh t of
  Just v -> vForce v
  Nothing -> sizedVectorT sh (shapeSizeT sh) t

-- The vector a route stands for: one slice of the vector, or the view
-- filled as one vector, runs included.
{-# INLINE routeVectorT #-}
routeVectorT :: (Vector v, VecElem v a) => v a -> Route -> v a
routeVectorT v route = case route of
  RSlice ao l -> wholeOrSliceT ao l v
  RRuns axes ao l -> vUnsafeFillStrided axes ao l v
  RFill axes ao l -> vUnsafeFillStrided axes ao l v

-- The axes of extent above 1, their strides made absolute, onto the
-- list given in reverse of the order given, and the offset given moved
-- to the view's lowest address, in one walk over the strides and the
-- shape; the view is non-empty, which the caller has checked, so no
-- extent is 0.  The reversal is what makes 'sortAxesT' cheap: a view
-- whose axes come outermost first reaches it innermost first, and
-- each axis goes in at the head.  Which of two axes of one absolute
-- stride and one extent comes first, the only order 'byStrideRank'
-- leaves open, 'canonicalizeSortedT' treats alike.  A function
-- returning the pair, which GHC returns in registers: as a loop
-- inside 'unorderedRouteT', going on into the sort, it cost 10 to 58
-- instructions a call.  The account after 'unorderedRouteT' says why
-- one walk and why each of the three.
absAxesAndStartT :: [Axis] -> Int -> [Int] -> ShapeL -> ([Axis], Int)
absAxesAndStartT axes !off (_ : sts) (1 : ns) =
  absAxesAndStartT axes off sts ns
-- -Wredundant-bang-patterns reports the bang on off below, but without it
-- this equation falls into a match group of its own, which matches both
-- lists again and builds the Axis of a non-negative stride lazily
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27862).
absAxesAndStartT axes !off (st : sts) (n : ns)
  | st < 0 =
      absAxesAndStartT (Axis (negate st) n : axes) (off + (n - 1) * st) sts ns
  | otherwise = absAxesAndStartT (Axis st n : axes) off sts ns
absAxesAndStartT axes off _ _ = (axes, off)

-- Absolute stride descending; on a tie at stride 1 the length 'runRank'
-- prefers last, so that it is the run, and on any other tie the extent
-- ascending.
byStrideRank :: Axis -> Axis -> Ordering
byStrideRank (Axis s1 n1) (Axis s2 n2) = case compare s2 s1 of
  EQ | s1 == 1 -> runRank n2 n1
     | otherwise -> compare n1 n2
  o -> o

-- The corners of the curve of a reducing consumer's cost per element
-- against the run length, measured on one machine: where the plateau
-- begins, where it ends, and the shelf's end, past which a run loses
-- to a run of 3.
runLo, runHi, runFar :: Int
runLo = 5
runHi = 32
runFar = 96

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

-- The route of a non-empty view with its axes reordered for a consumer
-- that owes no order, from the offset the reordered view starts at:
-- what 'toUnorderedVectorListT', 'toUnorderedVectorT', 'unorderedPartsT',
-- 'unorderedFoldT' and 'extremumT' dispatch on.  The account below says why
-- each piece.
{-# INLINE unorderedRouteT #-}
unorderedRouteT :: ShapeL -> Int -> T v a -> Route
unorderedRouteT sh !l (T ats ao _) = case axes of
  a : axs -> routeOfT off l (sortAxesT a [] axs)
  [] -> RSlice off l
  where
    (axes, !off) = absAxesAndStartT [] ao ats sh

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
-- multiset: a zero-stride head moves there just outside the axis next to
-- it.  Moved after the loop, into the route, the move read
-- 6 to 10 instructions a call fewer on views with a zero stride and 3 to
-- 9 more on views without one, wherever the count resolves.
canonicalizeSortedT :: [Axis] -> Axes -> Axes
canonicalizeSortedT (Axis st n : ps)
                    (Axes stHead nHead irest@(InnerFirst rest))
  | stHead == n * st = canonicalizeSortedT ps (Axes st (nHead * n) irest)
  | otherwise =
      canonicalizeSortedT ps (Axes st n (InnerFirst (Axis stHead nHead : rest)))
canonicalizeSortedT [] (Axes 0 nHead (InnerFirst (Axis st1 n1 : outer))) =
  Axes st1 n1 (InnerFirst (Axis 0 nHead : outer))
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
-- with nothing copied.  Moved over an axis of another stride it leaves the
-- route a fill, which then fills that axis once and copies it whole, where
-- innermost it wrote each element at every repeat: on GHC HEAD 10.1.20261120
-- (2026-12-17), maximumA of a scaled view broadcast to rank 5 ran 1.5 to 1.6
-- times the instructions with the broadcast innermost.  Decided after the
-- merge, the move is one look at the
-- first two merged axes, innermost first: a zero stride merges with
-- nothing but another zero stride, so there is at most one such axis,
-- and it sorts after every other stride, so it is innermost, the head;
-- and the axis to move it over is the one after it.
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

-- Convert to a list of vectors containing altogether the right elements,
-- but not necessarily in the right order.
-- This is used for reduction with commutative&associative operations.
--
-- This is over-optimized: the dispatch is long, its order of passes is
-- tuned, and it carries three magic constants read off one machine.
-- A milder version, the sorted axes with a guarded move, was already
-- hard to follow and needed a battery of implementation notes, so this
-- one is at least really sharp, and the account at 'unorderedRouteT'
-- says why each piece.
--
-- An invariant: the returned list has no empty vectors, an empty
-- array yielding the empty list.  The list is produced lazily,
-- as 'toVectorListT''s is.
{-# INLINE toUnorderedVectorListT #-}
toUnorderedVectorListT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [v a]
toUnorderedVectorListT sh a@(T _ _ v) = build $ \cons nil ->
  -- Under one 'build' with the dispatch inside it, as 'toVectorListT'
  -- is and for the same reason.
  if l == 0 then nil else routeSlicesT v (unorderedRouteT sh l a) cons nil
  where !l = product sh

-- Whether a reduction folds each run of a view of runs in a function kept out
-- of line, as 'unorderedPartsT' says, or in the walk of the runs.  Short runs
-- are folded in the walk, where a call for every run costs more than it saves:
-- on GHC HEAD 10.1.20261120 (2026-12-19), with one, anyA of 500 runs of 2
-- Storable elements ran 1.7 times the instructions.  The threshold is not
-- measured between runs of 3 and of 500.
{-# INLINE runOutOfLineT #-}
runOutOfLineT :: Axes -> Bool
runOutOfLineT (Axes _ n _) = n >= 32

-- The left fold by f from z of the parts of the vector a view's unordered route
-- reads: the one slice, each run, or the view filled as one vector.  Each
-- part but a short run ('runOutOfLineT') is folded in a function kept out
-- of line, as 'reduceT''s slices are: fused into the walk of the runs, the
-- loop over a part's elements had the walk's variables live across it, and
-- fused into a caller's loop, as in rerank's rows, it returned a boxed result
-- from an exit whose heap check GHC places at the loop's head, run at every
-- element (https://gitlab.haskell.org/ghc/ghc/-/work_items/25642).  On GHC HEAD
-- 10.1.20261120 (2026-12-19), sumA of large boxed views of runs ran up to 68%
-- more instructions that way, and rerank of large Unboxed views up to 59% more.
-- The functions take a part by its offset, or the view by its axes, and capture
-- the vector: one that captured nothing but dictionaries was floated out of
-- its caller unspecialised, and sumA of large arrays ran 2.7 to 36 times the
-- instructions.
{-# INLINE unorderedPartsT #-}
unorderedPartsT :: (Vector v, VecElem v a)
                => (b -> v a -> b) -> b -> ShapeL -> T v a -> b
unorderedPartsT f !z sh a@(T _ _ v)
  | l == 0 = z
  | otherwise = case unorderedRouteT sh l a of
      RSlice ao n -> part z ao n
      RRuns axes@(Axes _ n (InnerFirst outer)) ao _
        | runOutOfLineT axes ->
          foldl' (\ acc p -> part acc p n) z (build (outerOffsetsT outer ao))
        | otherwise -> foldl' (\ acc p -> f acc (vUnsafeSlice p n v)) z
                              (build (outerOffsetsT outer ao))
      RFill axes ao n -> fill z axes ao n
  where !l = product sh
        {-# NOINLINE part #-}
        part acc o n = f acc (vUnsafeSlice o n v)
        {-# NOINLINE fill #-}
        fill acc axes o n = f acc (vUnsafeFillStrided axes o n v)

-- The right fold from nil of the slices 'toUnorderedVectorListT' lists, by
-- two steps that compute the same: inWalk, inlined in the walk, at the runs
-- 'runOutOfLineT' leaves there, and outOfLine, which hands the slice to a
-- function kept out of line, at every other slice.  Lazy in the rest, so
-- 'anyT', 'allT' and 'allSameT' stop at the first slice that decides.
{-# INLINE unorderedFoldT #-}
unorderedFoldT :: (Vector v, VecElem v a)
               => (v a -> b -> b) -> (v a -> b -> b) -> b -> ShapeL -> T v a
               -> b
unorderedFoldT inWalk outOfLine nil sh a@(T _ _ v)
  | l == 0 = nil
  | otherwise = case unorderedRouteT sh l a of
      RRuns axes ao _
        | not (runOutOfLineT axes) -> runSlicesT axes ao v inWalk nil
      route -> routeSlicesT v route outOfLine nil
  where !l = product sh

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
{-# INLINE fromVectorT #-}
fromVectorT :: ShapeL -> v a -> T v a
fromVectorT sh = T (tail $ getStridesT sh) 0

-- The array of a shape with an extent 0, which has no elements.
{-# INLINE emptyT #-}
emptyT :: (Vector v, VecElem v a) => ShapeL -> T v a
emptyT sh = fromVectorT sh vEmpty

-- The vector of no elements that the class default 'vEmpty' is.
emptyVector :: VG.Vector v a => v a
emptyVector = VG.empty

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
{-# INLINE stretchT #-}
stretchT :: [Bool] -> T v a -> T v a
stretchT bs (T ss o v) = T (zipWith (\ b s -> if b then 0 else s) bs ss) o v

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
mapT sh f t = convertT sh (vMap f) (\ rsh r -> vMap f (toVectorT rsh r)) t

-- Convert the vector of an array by the first function given, which takes only
-- the part of the vector the view reads, or, where no range serves the view, by
-- the second, which takes the view without its broadcast dimensions: 'mapT' is
-- this at 'vMap' and at 'vMap' after 'toVectorT', and the conversions between
-- the boxings of the vector package take it too.  The future TODO at 'mapT'
-- holds of every use: a view that skips elements and reads others more than
-- once is built whole here.
{-# INLINE convertT #-}
convertT :: (Vector v, VecElem v a, Vector w, VecElem w b)
         => ShapeL -> (v a -> w b) -> (ShapeL -> T v a -> w b) -> T v a -> T w b
convertT sh g _ t@(T ss o v) | Range lo n <- readRangeT sh t =
  T ss (o - lo) (g (vSlice lo n v))
convertT sh _ _ _ | 0 `elem` sh = emptyT sh
convertT sh _ gs t = broadcastT bs $ fromVectorT rsh $ gs rsh r
  where (bs, rsh, r) = dropBroadcastT sh t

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

-- | A shape and how a list's length differs from the shape's size of n,
-- as 'vFromListExactN' gives it, for an error of fromList: a longer list
-- reads "more than n".
showShapeLength :: ShapeL -> Int -> LengthMismatch -> String
showShapeLength sh n TooLong = "(" ++ show sh ++ ",more than " ++ show n ++ ")"
showShapeLength sh _ (TooShort l) = show (sh, l)

-- | Whether no element of the list occurs in it twice.
allDistinct :: [Int] -> Bool
allDistinct (i : is) = i `notElem` is && allDistinct is
allDistinct [] = True

-- | Whether each element of the list is less than the next.
strictlyAscending :: [Int] -> Bool
strictlyAscending (x : xs@(y : _)) = x < y && strictlyAscending xs
strictlyAscending _ = True

-- Zip two arrays with a function.
{-# INLINE zipWithT #-}
zipWithT :: (Vector v, VecElem v a, VecElem v b, VecElem v c) =>
            ShapeL -> (a -> b -> c) -> T v a -> T v b -> T v c
zipWithT sh f t@(T ss _ v) t'@(T _ _ v') =
  case (vLength v, vLength v') of
    (1, 1) | 0 `notElem` sh ->
      -- If both vectors have length 1, then it's a degenerate case and it's better
      -- to operate on the single element directly, unless the view is empty and
      -- the element lies outside it.
      T ss 0 $ vSingleton $ f (vIndex v 0) (vIndex v' 0)
    (1, _) ->
      -- First vector has length 1, so use a map instead.
      mapT sh (vIndex v 0 `f` ) t'
    (_, 1) ->
      -- Second vector has length 1, so use a map instead.
      mapT sh (`f` vIndex v' 0) t
    (_, _) ->
      let !l  = product sh
          cv  = nonEmptyVectorT sh l t
          cv' = nonEmptyVectorT sh l t'
      in  fromVectorT sh $ if l == 0 then vEmpty else vZipWith f cv cv'

-- Zip three arrays with a function.
{-# INLINE zipWith3T #-}
zipWith3T :: (Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d) =>
             ShapeL -> (a -> b -> c -> d) -> T v a -> T v b -> T v c -> T v d
zipWith3T sh f (T ss _ v) (T _ _ v') (T _ _ v'') |
  -- If all vectors have length 1, then it's a degenerate case and it's better
  -- to operate on the single element directly, unless the view is empty and
  -- the element lies outside it.
  vLength v == 1, vLength v' == 1, vLength v'' == 1, 0 `notElem` sh =
    T ss 0 $ vSingleton $ f (vIndex v 0) (vIndex v' 0) (vIndex v'' 0)
zipWith3T sh f t t' t'' = fromVectorT sh $
  if l == 0 then vEmpty else vZipWith3 f v v' v''
  where !l  = product sh
        v   = nonEmptyVectorT sh l t
        v'  = nonEmptyVectorT sh l t'
        v'' = nonEmptyVectorT sh l t''

-- Zip four arrays with a function.
{-# INLINE zipWith4T #-}
zipWith4T :: (Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d, VecElem v e) => ShapeL -> (a -> b -> c -> d -> e) -> T v a -> T v b -> T v c -> T v d -> T v e
zipWith4T sh f t t' t'' t''' = fromVectorT sh $
  if l == 0 then vEmpty else vZipWith4 f v v' v'' v'''
  where !l  = product sh
        v   = nonEmptyVectorT sh l t
        v'  = nonEmptyVectorT sh l t'
        v'' = nonEmptyVectorT sh l t''
        v'''= nonEmptyVectorT sh l t'''

-- Zip five arrays with a function.
{-# INLINE zipWith5T #-}
zipWith5T :: (Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d, VecElem v e, VecElem v f) => ShapeL -> (a -> b -> c -> d -> e -> f) -> T v a -> T v b -> T v c -> T v d -> T v e -> T v f
zipWith5T sh f t t' t'' t''' t'''' = fromVectorT sh $
  if l == 0 then vEmpty else vZipWith5 f v v' v'' v''' v''''
  where !l  = product sh
        v   = nonEmptyVectorT sh l t
        v'  = nonEmptyVectorT sh l t'
        v'' = nonEmptyVectorT sh l t''
        v'''= nonEmptyVectorT sh l t'''
        v''''= nonEmptyVectorT sh l t''''

-- Do an arbitrary transposition.  The first argument should be
-- a permutation of the dimension, i.e., the numbers [0..r-1] in some order
-- (where r is the rank of the array).
{-# INLINE transposeT #-}
transposeT :: [Int] -> T v a -> T v a
transposeT is (T ss o v) = T (permute is ss) o v

-- Return all subarrays n dimensions down.
-- The shape argument should be a prefix of the array shape.
{-# INLINE subArraysT #-}
subArraysT :: ShapeL -> T v a -> [T v a]
subArraysT sh ten = sub sh ten []
  where sub [] t = (t :)
        sub (n:ns) t = foldr (.) id [sub ns (indexT t i) | i <- [0..n-1]]

-- Reverse the given dimensions.
{-# INLINE reverseT #-}
reverseT :: [Int] -> ShapeL -> T v a -> T v a
reverseT rs sh (T ats ao v) = T rts ro v
  where (ro, rts) = rev 0 sh ats
        -- The second bang, which -Wredundant-bang-patterns reports, keeps
        -- the two equations in one match group, as at 'absAxesAndStartT'.
        rev !_ [] [] = (ao, [])
        rev !r (m:ms) (t:ts) | r `elem` rs = (o + (m-1)*t, -t : ts')
                             | otherwise   = (o,            t : ts')
          where (o, ts') = rev (r+1) ms ts
        rev _ _ _ =
          error "reverseT: violated contract: not one stride per dimension"

-- Reduction of all array elements.
{-# INLINE reduceT #-}
reduceT :: (Vector v, VecElem v a) =>
           ShapeL -> (a -> a -> a) -> a -> T v a -> T v a
reduceT sh f z = scalarT . foldl' foldSlice z . toVectorListT sh
  where -- Out of line, so that the loop over a slice's elements, which calls
        -- f, is not inside the walk of 'toVectorListT''s runs, the walk's
        -- variables live across every call.  With the fold in line in each
        -- of the routes' arms, the specialisation benchmark's reduce runs up
        -- to 16% more instructions on large arrays, though up to 37 fewer
        -- a call on empty and most small ones, and allocates 16 bytes less,
        -- on GHC HEAD 10.1.20261120 (2026-12-19).
        {-# NOINLINE foldSlice #-}
        foldSlice acc x = vFold f acc x

-- Right fold via toListT.  With an f strict in its second argument, as (+) is,
-- the stack grows a frame an element on an 'RSlice' and on an 'RFill' with no
-- outer axis; on 'RRuns' and on an 'RFill' with outer axes, whose runs and
-- rows are folded last first, a frame a run or a row plus the length of one:
-- on GHC HEAD 10.1.20261120 (2026-12-20), foldr (+) 0 of [400, 500] Doubles
-- allocated 16.5 bytes an element on a dense view, 0.08 on a view of runs and
-- 0.1 on a transposed one.  Since foldr f z (xs ++ ys) == foldr f (foldr f z
-- ys) xs, cutting the slice and the one row into blocks folded last first would
-- keep the fold's meaning and bound the stack as on 'RRuns'; left, to limit
-- complication, until the depth becomes a bottleneck for anybody.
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

-- Fast check if all elements are equal, agreeing with allSame.  Of two or
-- more elements, the first is compared with all, itself included, which
-- gives allSame's answer as long as an element unequal to itself, as NaN
-- is, is unequal to all others.
{-# INLINABLE allSameT #-}
allSameT :: (Vector v, VecElem v a, Eq a) => ShapeL -> T v a -> Bool
allSameT sh t@(T _ ao v)
  | product sh <= 1 = True
  -- A broadcast compares its element with itself, as allSame of its list
  -- does, which a NaN fails.
  | vLength v == 1 = x == x
  | otherwise =
    -- Order does not matter, so the unordered list, which is one slice
    -- for a dense view under any transposition.  The element at index
    -- zero sits at the offset, so no slice is held for it.  Only == evaluates
    -- it, and comparing it with itself first evaluates it before the fold:
    -- without that, allSameA of a dense array of 60000 equal Doubles ran 2 to
    -- 4 times the instructions, at -O1 on GHC HEAD 10.1.20261120 (2026-12-12),
    -- the element being unboxed again at every comparison.
    x == x && unorderedFoldT (\ s r -> vAll (x ==) s && r)
                             (\ s r -> sameSlice s && r) True sh t
  where x = vIndex v ao
        -- Out of line, as the parts of 'unorderedPartsT' are and for their
        -- reason.
        {-# NOINLINE sameSlice #-}
        sameSlice s = vAll (x ==) s

newtype Rect = Rect { unRect :: [String] }  -- A rectangle of text

toRect :: String -> Rect
toRect = Rect . lines

fromRect :: Rect -> String
fromRect (Rect ls) = unlines ls

-- Make each Rect be of size h * w
rectPad :: Int -> Int -> Rect -> Rect
rectPad h w (Rect ls) = Rect $ map padL ls ++ replicate (h - length ls) mt
  where mt = replicate w ' '
        padL s = replicate (w - length s) ' ' ++ s

-- Horizontal catenation.  Assumes input rectangle are padded.
-- Adds empty space between Rects.
hcatRect :: Rect -> Rect -> Rect
hcatRect (Rect xs) (Rect ys) = Rect $ zipWith (\ x y -> x ++ " " ++ y) xs ys

-- Vertical catenation.  Assumes input rectangle are padded.
-- Adds no space between Rects.
vcatRect :: Rect -> Rect -> Rect
vcatRect (Rect xs) (Rect ys) = Rect $ xs ++ ys

rectHeight :: Rect -> Int
rectHeight = length . unRect

-- Widest line
rectWidth :: Rect -> Int
rectWidth = maximum . (0:) . map length . unRect

-- Pretty-print an array as its elements laid out in rows by its shape,
-- which is not shown otherwise: arrays of shapes [3] and [1,3] print alike,
-- and every array with no elements has no rows, so prints as the same empty
-- box, or as nothing below prettyNormal, "()" at a precedence above 10.
ppT
  :: (Vector v, VecElem v a, Pretty a)
  => PrettyLevel -> Rational -> ShapeL -> T v a -> Doc
ppT l p sh = maybeParens (p > 10) . vcat' . map text . unRect . box boxMode . ppT_ (prettyShowL l) sh
  where boxMode | l >= prettyNormal = BoxMode True True True
                | otherwise = BoxMode False False False
        vcat' = foldl' ($+$) empty

ppT_
  :: (Vector v, VecElem v a)
  => (a -> String) -> ShapeL -> T v a -> Rect
ppT_ show_ sh t = showsT sh t'
  where ss = map (toRect . show_) $ toListT sh t
        maxH = maximum $ map rectHeight ss
        maxW = maximum $ map rectWidth ss
        ss' = map (rectPad maxH maxW) ss
        t' :: T [] Rect
        t' = T (tail (getStridesT sh)) 0 ss'

showsT :: [Int] -> T [] Rect -> Rect
showsT s      _ | 0 `elem` s = Rect []  -- no elements, no rows
showsT []     t = unScalarT t
showsT s@[_]  t = foldl1' hcatRect $ toListT s t
showsT (n:ns) t = foldl1' vcat' rs
  where vcat' x y = vcatRect x (vcatRect spc y)
        spc = Rect $ replicate (length ns - 1) (replicate (rectWidth (head rs)) ' ')
        rs = [ showsT ns (indexT t i) | i <- [0..n-1] ]

data BoxMode = BoxMode { _bmBars, _bmUnicode, _bmHeader :: Bool }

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

-- The padded array alone, without its shape, which each caller computes or
-- takes from its type.
{-# INLINABLE padT #-}
padT :: forall v a . (Vector v, VecElem v a)
     => a -> [(Int, Int)] -> ShapeL -> T v a -> T v a
padT v aps ash at
  | all (== (0, 0)) aps = at  -- no padding: the array itself
  | otherwise = fromVectorT ss $ vConcat $ pad' aps ash st at
  where pad' :: [(Int, Int)] -> ShapeL -> [Int] -> T v a -> [v a]
        -- The last padded dimension's block is taken whole: recursing into it
        -- would take a subarray for each index, and so a slice and an indexT
        -- for each element where the innermost dimension is padded.  It is
        -- taken as toVectorListT's list: vConcat copies every part once, so
        -- a block filled by toVectorT would be copied twice, where a view of
        -- runs gives slices copied once that cost only their headers.  The list
        -- is written out here, with n*s for the size that toVectorListT would
        -- multiply from the extents.  The pad list is not empty here, as padT
        -- returns its array for an empty one.
        pad' [(l,h)] (s:sh) (!n:_) t =
          [vReplicate (n*l) v] ++ block ++ [vReplicate (n*h) v]
          where block = build $ \cons nil ->
                  if n*s == 0 then nil
                  else routeSlicesT (values t) (routeT (s:sh) (n*s) t) cons nil
        pad' ((l,h):ps) (s:sh) (!n:ns) t =
          [vReplicate (n*l) v] ++ concatMap (pad' ps sh ns . indexT t) [0..s-1] ++ [vReplicate (n*h) v]
        pad' _ _ _ _ = error $
          "padT: violated contract: padding list longer than the rank "
          ++ show (length aps, length ash)
        _ : st = getStridesT ss
        -- The padded shape, which fails on more pairs than dimensions even
        -- where an empty dimension stops pad' before the surplus pair.
        ss = padded aps ash
        padded ((l,h):ps) (s:sh) = let !x = l+s+h; !r = padded ps sh in x : r
        padded [] sh = sh
        padded _ [] = error $
          "padT: violated contract: padding list longer than the rank "
          ++ show (length aps, length ash)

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
        "simpleReshape: violated contract: not one stride per dimension "
        ++ show (osts, os, ns)
simpleReshape _ _ _ = Nothing

-- Note: assumes + is commutative&associative.
{-# INLINE sumT #-}
sumT :: (Vector v, VecElem v a, Num a) => ShapeL -> T v a -> a
sumT = unorderedPartsT (\ acc x -> acc + vSum x) 0

-- Note: assumes * is commutative&associative.
{-# INLINE productT #-}
productT :: (Vector v, VecElem v a, Num a) => ShapeL -> T v a -> a
productT = unorderedPartsT (\ acc x -> acc * vProduct x) 1

-- Note: assumes max is commutative&associative.  A view of runs folds the
-- runs' maxima in the order 'maximum' folds their list, the walk's own cons
-- carrying whether one has been taken, so that no list is built; the element
-- at the offset only starts the accumulator, which the first maximum replaces,
-- evaluated but never compared.  Through the list, on GHC HEAD 10.1.20261120
-- (2026-12-19), maximumA of 500 runs of 2 Storable elements ran 3.3 times
-- the instructions.  A view that is one vector, a slice or a fill, takes its
-- maximum as it is.
{-# INLINE maximumT #-}
maximumT :: (Vector v, VecElem v a, Ord a) => ShapeL -> T v a -> a
maximumT sh t = extremumT "maximumT" max vMaximum sh t

-- Note: assumes min is commutative&associative.  Folded as 'maximumT' folds.
{-# INLINE minimumT #-}
minimumT :: (Vector v, VecElem v a, Ord a) => ShapeL -> T v a -> a
minimumT sh t = extremumT "minimumT" min vMinimum sh t

-- The fold of 'maximumT' and 'minimumT', by the function and its reduction of
-- a vector, the name the error's.
{-# INLINE extremumT #-}
extremumT :: (Vector v, VecElem v a) =>
             String -> (a -> a -> a) -> (v a -> a) -> ShapeL -> T v a -> a
extremumT name op vop sh t@(T _ _ v)
  | l == 0 = error $ name ++ ": violated contract: empty view"
  | otherwise = case unorderedRouteT sh l t of
      RSlice o n -> vop (wholeOrSliceT o n v)
      RFill axes o n -> vop (vUnsafeFillStrided axes o n v)
      RRuns axes o _ -> let !x0 = vIndex v o
                        in  runSlicesT axes o v step (\ _ acc -> acc) False x0
  where !l = product sh
        {-# INLINE step #-}
        step s k = \ started !acc -> let !m = vop s
                                     in  k True
                                           (if started then op acc m else m)

{-# INLINE anyT #-}
anyT :: (Vector v, VecElem v a) => ShapeL -> (a -> Bool) -> T v a -> Bool
anyT sh p = unorderedFoldT (\ s r -> vAny p s || r)
                           (\ s r -> anySlice s || r) False sh
  where -- Out of line, as the parts of 'unorderedPartsT' are and for their
        -- reason.
        {-# NOINLINE anySlice #-}
        anySlice x = vAny p x

{-# INLINE allT #-}
allT :: (Vector v, VecElem v a) => ShapeL -> (a -> Bool) -> T v a -> Bool
allT sh p = unorderedFoldT (\ s r -> vAll p s && r)
                           (\ s r -> allSlice s && r) True sh
  where -- Out of line, as the parts of 'unorderedPartsT' are and for their
        -- reason.
        {-# NOINLINE allSlice #-}
        allSlice x = vAll p x

{-# INLINE updateT #-}
updateT :: (Vector v, VecElem v a) => ShapeL -> T v a -> [([Int], a)] -> T v a
updateT sh t us = T ss 0 $ vUpdate (sizedVectorT sh (shapeSizeT sh) t) $ map ix us
  where _ : ss = getStridesT sh
        ix (is, a) = (sum $ zipWith (*) is ss, a)

{-# INLINE generateT #-}
generateT :: (Vector v, VecElem v a) => ShapeL -> ([Int] -> a) -> T v a
generateT sh f = T ss 0 $ vGenerate s g
  where s : ss = getStridesT sh
        g i = f (toIx ss i)
        toIx [] _ = []
        toIx (n:ns) i = q : toIx ns r where (q, r) = quotRem i n

{-# INLINE iterateNT #-}
iterateNT :: (Vector v, VecElem v a) => Int -> (a -> a) -> a -> T v a
iterateNT n f x = fromListT [n] $ take n $ iterate f x

{-# INLINE iotaT #-}
iotaT :: (Vector v, VecElem v a, Num a) => Int -> T v a
-- evaluated, as a boxed vGenerate would not
iotaT n = fromVectorT [n] $
  vFromListN n [ x | i <- [0 .. n - 1], let !x = fromIntegral i ]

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

{-# INLINABLE allSame #-}
allSame :: (Eq a) => [a] -> Bool
allSame [] = True
allSame (x : xs) = all (x ==) xs

-- | Get the value of a type level Nat.
-- Use with explicit type application, i.e., @valueOf \@42@
{-# INLINE valueOf #-}
valueOf :: forall n i . (KnownNat n, Num i) => i
valueOf = fromInteger $ natVal (Proxy :: Proxy n)

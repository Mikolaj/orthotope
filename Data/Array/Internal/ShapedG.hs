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
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE DeriveDataTypeable #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE RoleAnnotations #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE UndecidableInstances #-}
-- INLINE throughout but showsPrec, readsPrec, (==), compare, pPrintPrec, index,
-- reshape', window and slice.  The types of the generic modules' functions
-- suggest INLINABLE, but on GHC HEAD 10.1.20260918 (2026-10-15) that cost the
-- specialisation benchmark up to 1160 bytes a call in append, 472 in transpose
-- and 456 in iota.  The other functions have the pragma that their types
-- suggest.  F1 is explained at the top of Data.Array.Internal.
-- | Arrays of static size.  The arrays are polymorphic in the underlying
-- linear data structure used to store the actual values.
module Data.Array.Internal.ShapedG(
  Array(..), Shape(..), Size, Rank, Vector, ShapeL, VecElem,
  Window, Stride, Permute, Permutation, ValidDims,
  Broadcast,
  size, shapeL, rank,
  toList, fromList, toVector, fromVector,
  normalize, force,
  scalar, unScalar, constant,
  reshape, stretch, stretchOuter, transpose,
  index, pad,
  mapA, coerceA, zipWithA, zipWith3A, zipWith4A, zipWith5A,
  append, concatOuter,
  ravel, unravel, unravelWith,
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
import Data.Coerce (Coercible)
import Data.Data (Data)
import Data.Proxy (Proxy(..))
import GHC.Exts (build)
import GHC.Generics (Generic)
import GHC.Stack (HasCallStack)
import GHC.TypeLits (KnownNat, Nat, type (+), type (<=))
import Test.QuickCheck hiding (generate)
import Text.PrettyPrint.HughesPJClass

import Data.Array.Internal
import qualified Data.Array.Internal.DynamicG as DG
import Data.Array.Internal.Shape

-- | Arrays stored in a /v/ with values of type /a/.
--
-- __Contract.__  Only an array whose t'T', taken with the shape that 'shapeP'
-- gives for /sh/, meets the contract of the type t'T' is permitted, and any
-- function may rely on that.  Code that applies @A@ by hand has to meet it,
-- and can have it checked by 'checkedT':
-- @A (checkedT (shapeP (Proxy :: Proxy sh)) t)@.
type role Array nominal representational nominal
newtype Array (sh :: [Nat]) v a = A (T v a)
  deriving (Generic, Data)

instance (Vector v, Show a, VecElem v a, Shape sh) => Show (Array sh v a) where
  {-# INLINABLE showsPrec #-}
  showsPrec p a@(A _) = showParen (p > 10) $
    showString "fromList @" . showsPrec 11 (shapeL a) . showString " "
      . showsPrec 11 (toList a)

instance (Shape sh, Vector v, Read a, VecElem v a) => Read (Array sh v a) where
  {-# INLINABLE readsPrec #-}
  readsPrec p = readParen (p > 10) $ \ r1 ->
    [(fromList xs, r4)
    | ("fromList", r2) <- lex r1, ("@", r2') <- lex r2
    , (s, r3) <- readsPrec 11 r2', (xs, r4) <- readsPrec 11 r3
    , s == shapeT @sh, product s == length xs]

instance (Vector v, Eq a, VecElem v a, Shape sh)
         => Eq (Array sh v a) where
  {-# INLINABLE (==) #-}
  a@(A v) == (A v') = equalShapeT (shapeL a) v v'

-- Only compare is defined: see DynamicG's Ord instance.
instance (Vector v, Ord a, VecElem v a, Shape sh)
         => Ord (Array sh v a) where
  -- INLINABLE: see DynamicG.
  {-# INLINABLE compare #-}
  a@(A v) `compare` (A v') = compareT (shapeL a) v v'

instance (Vector v, Pretty a, VecElem v a, Shape sh) => Pretty (Array sh v a) where
  {-# INLINABLE pPrintPrec #-}
  pPrintPrec l p a@(A t) = ppT l p (shapeL a) t

-- | rnf evaluates the fields of the array, and the vector by the rnf of its
-- type.  For Data.Vector that evaluates every element, also those outside the
-- view, while rnf of the boxed modules evaluates only those of the view.
instance (NFData (v a)) => NFData (Array sh v a) where
  -- INLINE, with the argument left of the equals sign and with T's fields
  -- forced here instead of by T's generic rnf.  With that rnf, on GHC HEAD
  -- 10.1.20261120 (2026-12-16), Shaped convert.g, forced, ran 27 to 31 more
  -- instructions a call and boxed convertE.g 11 more.  With rnf a lambda, only
  -- convert.g gained, and Storable and Unboxed convertE.g ran 7 more.
  {-# INLINE rnf #-}
  rnf (A (T ss o v)) = rnf ss `seq` rnf o `seq` rnf v

-- | The number of elements in the array.
{-# INLINE size #-}
size :: forall sh v a . (Shape sh) => Array sh v a -> Int
size _ = sizeT @sh

-- | The shape of an array, i.e., a list of the sizes of its dimensions.
-- In the linearization of the array the outermost (i.e. first list element)
-- varies most slowly.
-- O(1) time.
{-# INLINE shapeL #-}
shapeL :: forall sh v a . (Shape sh) => Array sh v a -> ShapeL
shapeL _ = shapeT @sh

-- | The rank of an array, i.e., the number of dimensions it has.
-- O(1) time.
{-# INLINE rank #-}
rank :: forall sh v a . KnownNat (Rank sh) => Array sh v a -> Int
rank _ = valueOf @(Rank sh)

-- | Index into an array.  Fails if the index is out of bounds.
-- O(1) time.
{-# INLINABLE index #-}
index :: forall s sh v a . (HasCallStack, KnownNat s) =>
         Array (s:sh) v a -> Int -> Array sh v a
index (A t) i | i < 0 || i >= s = error $ "index: out of bounds " ++ show (i, s)
              | otherwise = A $ indexT t i
  where s = natT @s
        -- The error shows only the outer extent, because index has no Shape
        -- constraint to show the rest by.
  -- The check does not need the array, but index is strict in it, so GHC may
  -- force the array first and show its error instead, as it does with index
  -- INLINABLE: see natT.

-- | Convert to a list with the elements in the linearization order.
-- O(n) time.
{-# INLINE toList #-}
toList :: forall sh v a . (Vector v, VecElem v a, Shape sh) =>
          Array sh v a -> [a]
toList a@(A t) = sizedListT (shapeL a) (size a) t

-- | Convert to a vector with the elements in the linearization order.
-- O(n) or O(1) time (the latter if the vector is already in the linearization order).
-- The O(1) result can be a slice of a larger vector, which it keeps alive;
-- 'force' the array first to get a vector of just its elements.
{-# INLINE toVector #-}
toVector :: forall sh v a . (Vector v, VecElem v a, Shape sh) =>
            Array sh v a -> v a
toVector a@(A t) = toVectorT (shapeL a) t

-- INLINE: F1, directly fusing: its list goes to vFromListExactN, whose vector
-- instances take it by one foldr, which fold/build fuses with a producer's
-- build where it is inlined.
-- | Convert from a list with the elements given in the linearization order.
-- Fails if the given shape does not have the same number of elements as the list.
-- O(n) time.
{-# INLINE fromList #-}
fromList :: forall sh v a . (HasCallStack, Vector v, VecElem v a, Shape sh) =>
            [a] -> Array sh v a
fromList vs = case vFromListExactN n vs of
                Right v -> A $ T st 0 v
                Left m -> error $ "fromList: size mismatch "
                            ++ showShapeLength ss n m
  where (n, st) = sizeStridesT ss
        ss = shapeT @sh

-- | Convert from a vector with the elements given in the linearization order.
-- Fails if the given shape does not have the same number of elements as the
-- vector.
-- O(1) time.
{-# INLINE fromVector #-}
fromVector :: forall sh v a . (HasCallStack, Vector v, VecElem v a, Shape sh) =>
              v a -> Array sh v a
fromVector v | n /= l = error $ "fromVector: size mismatch " ++ show (ss, l)
             | otherwise = A $ T st 0 v
  where (n, st) = sizeStridesT ss
        l = vLength v
        ss = shapeT @sh

-- | Make sure the underlying vector is in the linearization order.
-- If the elements already lie in that order in one part of the vector, the
-- result shares that part and keeps the whole vector alive; 'force' copies them
-- out.
-- This is semantically an identity function, but can have big performance
-- implications.
-- O(n) or O(1) time.
{-# INLINE normalize #-}
normalize :: forall sh v a . (Vector v, VecElem v a, Shape sh) =>
             Array sh v a -> Array sh v a
normalize a@(A t) = A $ normalizeT (shapeL a) t

-- | Copy the elements of the array into a new vector, in the linearization
-- order.  The result shares no storage with another array.  This is especially
-- useful for a view of a large array, such as @'index' a 0@, which keeps all
-- of the vector of @a@ alive.  Forcing it copies only the elements of the view
-- and allows the large vector to be garbage collected, if nothing else refers
-- to it.  But the 'vForce' of the list instance is the identity: a whole list
-- is not copied, and a lazy result keeps alive what its unevaluated parts refer
-- to.
-- O(n) time.
{-# INLINE force #-}
force :: forall sh v a . (Vector v, VecElem v a, Shape sh) =>
         Array sh v a -> Array sh v a
force a@(A t) = A $
  -- 'forceT' with the strides forced before the fill, for the reason given
  -- there.
  case sizeStridesT sh of (l, !s) -> T s 0 (forcedVectorT sh l t)
  where sh = shapeL a

-- | Change the shape of an array.  Type error if the arrays have different number of elements.
-- O(n) or O(1) time.
{-# INLINE reshape #-}
reshape :: forall sh' sh v a .
           (Vector v, VecElem v a, Shape sh, Shape sh', Size sh ~ Size sh') =>
           Array sh v a -> Array sh' v a
reshape a = reshape' (shapeT @sh') (shapeL a) a

{-# INLINABLE reshape' #-}
reshape' :: (Vector v, VecElem v a) =>
            ShapeL -> ShapeL -> Array sh v a -> Array sh' v a
reshape' sh sh' (A t) = A $ reshapeT sh (snd (sizeStridesT sh)) sh' t

-- | Change the size of dimensions with size 1.  These dimensions can be changed
-- to any size.
-- All other dimensions remain the same, which the types check.  If one of these
-- other dimensions is a type variable, the caller's context needs @ValidStretch
-- sh sh'@, a class of "Data.Array.Shape".
-- O(1) time.
{-# INLINE stretch #-}
stretch :: forall sh' sh v a . (Shape sh', ValidStretch sh sh') =>
           Array sh v a -> Array sh' v a
stretch (A vs) = sizeT @sh' `seq`  -- the result's size checked now; see natT
                 A (stretchT (stretching (Proxy :: Proxy sh)
                                         (Proxy :: Proxy sh')) vs)

-- | Change the size of the outermost dimension by replication.
{-# INLINE stretchOuter #-}
stretchOuter :: forall s sh v a . (KnownNat s, Shape sh) =>
                Array (1 : sh) v a -> Array (s : sh) v a
-- the result's size checked now; see natT
stretchOuter (A vs) = sizeT @(s : sh) `seq`
                      A $ stretchOuterT vs

-- Point-free, like the point-free definitions below, for the reason given at
-- Data.Array.Internal.DynamicG's size.
--
-- | Convert a value to a scalar (rank 0) array.
-- O(1) time.
{-# INLINE scalar #-}
scalar :: (Vector v, VecElem v a) => a -> Array '[] v a
scalar = A . scalarT

-- | Convert a scalar (rank 0) array to a value.
-- O(1) time.
{-# INLINE unScalar #-}
unScalar :: (Vector v, VecElem v a) => Array '[] v a -> a
unScalar (A t) = unScalarT t

-- | Make an array with all elements having the same value.
-- O(1) time.
{-# INLINE constant #-}
constant :: forall sh v a . (Vector v, VecElem v a, Shape sh) =>
            a -> Array sh v a
constant = A . constantT (shapeT @sh)

-- | Map over the array elements.
-- O(n) time.
{-# INLINE mapA #-}
mapA :: forall sh v a b . (Vector v, VecElem v a, VecElem v b, Shape sh) =>
        (a -> b) -> Array sh v a -> Array sh v b
mapA f a@(A t) = A $ mapT (shapeL a) f t

-- 'coerceT' for an array: see DynamicG.
{-# INLINE coerceA #-}
coerceA :: Coercible (v a) (v b) => Array sh v a -> Array sh v b
coerceA (A t) = A (coerceT t)

-- | Combine the elements of two arrays.
-- O(n) time.
{-# INLINE zipWithA #-}
zipWithA :: forall sh v a b c .
            (Vector v, VecElem v a, VecElem v b, VecElem v c, Shape sh) =>
            (a -> b -> c) -> Array sh v a -> Array sh v b -> Array sh v c
zipWithA f a@(A t) (A t') = A $ zipWithT (shapeL a) f t t'

-- | Combine the elements of three arrays.
-- O(n) time.
{-# INLINE zipWith3A #-}
zipWith3A :: forall sh v a b c d .
             (Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d,
              Shape sh) =>
             (a -> b -> c -> d) -> Array sh v a -> Array sh v b -> Array sh v c -> Array sh v d
zipWith3A f a@(A t) (A t') (A t'') = A $ zipWith3T (shapeL a) f t t' t''

-- | Combine the elements of four arrays.
-- O(n) time.
{-# INLINE zipWith4A #-}
zipWith4A :: forall sh v a b c d e .
             (Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d,
              VecElem v e, Shape sh) =>
             (a -> b -> c -> d -> e) -> Array sh v a -> Array sh v b
             -> Array sh v c -> Array sh v d -> Array sh v e
zipWith4A f a@(A t) (A t') (A t'') (A t''') =
  A $ zipWith4T (shapeL a) f t t' t'' t'''

-- | Combine the elements of five arrays.
-- O(n) time.
{-# INLINE zipWith5A #-}
zipWith5A :: forall sh v a b c d e f .
             (Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d,
              VecElem v e, VecElem v f, Shape sh) =>
             (a -> b -> c -> d -> e -> f) -> Array sh v a -> Array sh v b
             -> Array sh v c -> Array sh v d -> Array sh v e -> Array sh v f
zipWith5A f a@(A t) (A t') (A t'') (A t''') (A t'''') =
  A $ zipWith5T (shapeL a) f t t' t'' t''' t''''

-- INLINE: compared with INLINABLE, on GHC HEAD 10.1.20261019 (2026-10-24), the
-- specialisation benchmark's summed pad, pad.outer and pad.rank3 ran up to 8.6%
-- fewer instructions and allocated up to 64 fewer bytes a call, and forced pad
-- ran up to 2.7% fewer at [400, 500].  But forced, of an empty array, pad and
-- pad.rank3 at Storable and Unboxed and pad.outer at Unboxed ran 6 to 36 more
-- instructions a call, up to 3.6%, and at [3, 3] the three at Unboxed up to
-- 2.0% more.  INLINE makes ShapedS's Core 9% larger and ShapedU's 6%.
-- | Pad each dimension on the low and high side with the given value.
-- O(n) time.
-- With no padding, the result is the array itself and shares its vector;
-- 'force' copies it out.
{-# INLINE pad #-}
pad :: forall ps sh' sh v a .
       (HasCallStack, Vector v, VecElem v a, Padded ps sh sh', Shape sh) =>
       a -> Array sh v a -> Array sh' v a
pad v a@(A at) -- No padding.  This can come before the checks below, because a
               -- padding of zeros cannot fail them.  The types decide it where
               -- they are known, so that a call that pads nothing drops the
               -- copy's branch.  With only the last test, such a call returns
               -- the array's fields in a new T.
               | unpadded (Proxy :: Proxy ps) (Proxy :: Proxy sh) = A at
               | or (zipWith (\ (l, h) s -> sumOverflows [l, s, h]) aps ash) =
                   error $ "pad: padding past maxBound " ++ show (aps, ash)
               | not (validShape sh) = error $ "pad: bad shape " ++ show sh
               -- The copy below is built after the checks and not bound above
               -- them: see natT.  The guard before it is redundant after the
               -- first, which GHC does not see, but keeps the copy's vector
               -- boxed in the result.  Without it GHC returns the vector's
               -- fields and builds its PlainPtr twice:
               -- on GHC HEAD 10.1.20261120 (2026-12-16), 16 more bytes a call
               -- in forced Shaped pad and pad.rank3 at Storable.
               | all (== (0, 0)) aps = A at  -- no padding: the array itself
               | otherwise = A (padCopyT v aps sh ash at)
  where ash = shapeL a
        aps = padded (Proxy :: Proxy ps) (Proxy :: Proxy sh)
        sh = zipWithLong2 (\ (l, h) s -> l + s + h) aps ash

-- | Do an arbitrary array transposition.
-- The transposition argument is a permutation of the numbers [0..l-1], where l
-- is at most the rank of the array, which the types check.  It permutes the l
-- outermost dimensions.
-- O(1) time.
{-# INLINE transpose #-}
transpose :: forall is sh v a .
             (HasCallStack, Permutation is, Rank is <= Rank sh, Shape sh,
              Shape is, KnownNat (Rank sh)) =>
             Array sh v a -> Array (Permute is sh) v a
transpose a@(A t) | not (validShape sh') =
                      error $ "transpose: bad shape " ++ show sh'
                  | otherwise = A (transposeT is' t)
  where sh' = permute is' (shapeL a)
        l = length is
        n = valueOf @(Rank sh)
        is' = is ++ [l .. n-1]
        is = listP (Proxy :: Proxy is)

-- | Append two arrays along the outermost dimension.
-- All dimensions but the outermost are the same, which the types check.
-- O(n) time.
-- If the outer extent of one array is 0, the result is the other one and shares
-- its vector; 'force' copies it out.
{-# INLINE append #-}
append :: forall sh m n v a .
          (Vector v, VecElem v a, Shape sh, KnownNat m, KnownNat n,
           KnownNat (m+n)) =>
          Array (m ': sh) v a -> Array (n ': sh) v a -> Array (m+n ': sh) v a
append a@(A ta) b@(A tb)
  | natT @m == 0 = A tb  -- nothing to append to: the other array itself
  | natT @n == 0 = A ta
  | otherwise =
    unsafeFromVector (vUnsafeConcatViewsN (sizeT @(m+n ': sh))
                                          [viewOfA a, viewOfA b])

-- INLINE: because of the measurement in the module's header, not for fusion:
-- the one-array check and the concatenation both use its list, so it fuses with
-- no producer.
-- | Concatenate a number of arrays into a single array.
-- Fails if the outer extents of the arrays do not sum to that of the result.
-- O(n) time.
-- With one array, the result is that array and shares its vector; 'force'
-- copies it out.
{-# INLINE concatOuter #-}
concatOuter :: forall m n sh v a .
               (HasCallStack, Vector v, VecElem v a, KnownNat m, KnownNat n,
                Shape sh) =>
               [Array (n ': sh) v a] -> Array (m ': sh) v a
concatOuter as | [A t] <- as, n == s = A t  -- one array: the array itself
               | n > 0, (k, 0) <- s `quotRem` n =
                 -- The vector instances raise the error of a wrong count as
                 -- they build the vector, and the list instance when the
                 -- vector's length is forced.
                 let v = vUnsafeConcatViewsN (sizeT @(m ': sh)) $ counted k as
                 in  vLength v `seq` unsafeFromVector v
               -- fromVector, because GHC floats it out here as a constant,
               -- while unsafeFromVector's T was built at each call, 32 bytes at
               -- the empty size on GHC HEAD 10.1.20261019 (2026-10-23).
               | n == 0, s == 0 = fromVector vEmpty  -- empty for any count
               | otherwise =  -- no number fits, so count at most one too many
                 case splitAt (1 + if n > 0 then s `quot` n else 0) as of
                   (front, rest) -> mismatch (length front) (not (null rest))
  where n = natT @n
        s = natT @m
        -- Shows the extents of c arrays, and "..." if more were not counted.
        mismatch :: Int -> Bool -> b
        mismatch c more = error $ "concatOuter: outer extent mismatch ("
          ++ (if more then init (show (replicate c n)) ++ ",...]"
              else show (replicate c n)) ++ "," ++ show s ++ ")"
        -- The k arrays that the extents need, counted as the concatenation
        -- takes them, under 'build', so that the count fuses with the
        -- concatenation's foldr.  A walk of the list before the concatenation
        -- kept it all in memory.
        counted k xs = build $ \ cons nil ->
          let go !i (x : rest) | i < k = viewOfA x `cons` go (i + 1) rest
                               | otherwise = mismatch (i + 1) (not (null rest))
              go i [] | i == k = nil
                      | otherwise = mismatch i False
          in  go 0 xs

-- 'fromVector' without the check, for a vector that the caller built with the
-- type's size.
{-# INLINE unsafeFromVector #-}
unsafeFromVector :: forall sh v a . Shape sh => v a -> Array sh v a
unsafeFromVector = A . fromVectorT (shapeT @sh)

-- An array as its size, shape and T, for 'vUnsafeConcatViewsN'.
{-# INLINE viewOfA #-}
viewOfA :: forall sh v a . Shape sh => Array sh v a -> (Int, ShapeL, T v a)
viewOfA (A t) = (sizeT @sh, shapeT @sh, t)

-- | Turn a rank-1 array of arrays into a single array by making the outer array
-- into the outermost dimension of the result array.  All the arrays have the
-- same shape, which the types check.
-- O(n) time.
-- With one array, the result is a view of it and shares its vector; 'force'
-- copies it out.
{-# INLINE ravel #-}
ravel :: forall sh s v v' a .
         (Vector v, Vector v', VecElem v a, VecElem v' (Array sh v a)
         , Shape sh, KnownNat s) =>
         Array '[s] v' (Array sh v a) -> Array (s:sh) v a
ravel (A ta)
  | natT @s == 1, A t <- unScalarT ta =
    A (insertUnitsT 0 1 t)  -- one array: a view of it
  -- No elements.  The type decides this, and GHC floats the array out as a
  -- constant, as in concatOuter.
  | sizeT @(s:sh) == 0 = ta `seq` fromVector vEmpty
  | otherwise = unsafeFromVector $ vUnsafeConcatViewsN (sizeT @(s:sh)) $
                map viewOfA $ toList1T (natT @s) ta

-- | Turn an array into a nested array, this is the inverse of 'ravel'.
-- I.e., @ravel . unravel == id@.
{-# INLINE unravel #-}
unravel :: forall sh s v v' a . (Vector v', VecElem v' (Array sh v a)
           , Shape sh, KnownNat s) =>
           Array (s:sh) v a -> Array '[s] v' (Array sh v a)
unravel = unravelWith id

-- 'unravel' with a function applied to each subarray.  The boxed, Storable and
-- Unboxed modules pass their constructor, so that their unravel builds only one
-- vector and stores each subarray, a view of the array's vector, as it is made.
{-# INLINE unravelWith #-}
unravelWith :: forall sh s v v' a b . (Vector v', VecElem v' b, KnownNat s) =>
               (Array sh v a -> b) -> Array (s:sh) v a -> Array '[s] v' b
unravelWith w (A t) =
  -- The strides of a rank-1 array, written out: see iterateNT.
  A $ T [1] 0 $ vGenerate' k (\ i -> w (A (indexT t i)))
  where k = natT @s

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
{-# INLINABLE window #-}
window :: forall ws sh' sh v a .
          (Window ws sh sh', KnownNat (Rank ws), Shape sh') =>
          Array sh v a -> Array sh' v a
-- the result's size checked now; see natT
window (A (T ss o v)) = sizeT @sh' `seq`
                        A (T (ss' ++ ss) o v)
  where ss' = take (valueOf @(Rank ws)) ss

-- | Stride the outermost dimensions.
-- E.g., if the array shape is @[10,12,8]@ and the strides are
-- @[2,2]@ then the resulting shape will be @[5,6,8]@.
-- O(1) time.
{-# INLINE stride #-}
stride :: forall ts sh' sh v a .
          (Stride ts sh sh', Shape ts) =>
          Array sh v a -> Array sh' v a
stride (A t) =
  foldr seq () ats `seq`  -- check now
  A (strideT ats t)
  where ats = listP (Proxy :: Proxy ts)

-- | Rotate the array k times along the d'th dimension.
-- E.g., if the array shape is @[2, 3, 2]@, d is 1, and k is 4,
-- the resulting shape will be @[2, 4, 3, 2]@.
-- May fail if the result has more than half of 'maxBound' elements.
-- With k = 1, or if the array is broadcast along that dimension, the result is
-- a view of the array and shares its vector; 'force' copies it out.
{-# INLINE rotate #-}
rotate :: forall d k sh v a .
          (HasCallStack, KnownNat d, KnownNat k,
           Vector v, VecElem v a, Shape sh,
           d + 1 <= Rank sh, Shape (Take d sh ++ (k ': Drop d sh))) =>
          Array sh v a -> Array (Take d sh ++ (k ': Drop d sh)) v a
-- This repeats the guards of DynamicG's rotate that the types do not decide.
-- When it called that rotate instead, rotate of a small Shaped array ran 38 to
-- 47 more instructions a call on GHC HEAD 10.1.20261120 (2027-01-02).
rotate (A at)
  -- No elements.  This test also checks the size of the result; see natT.
  | sizeT @(Take d sh ++ (k ': Drop d sh)) == 0 = at `seq` fromVector vEmpty
  | k == 1 = A (insertUnitsT d 1 at)  -- one rotation: a view of the array
  -- Along a dimension of stride 0 every rotation equals the array, so the
  -- result is a view, as with k = 1.
  | 0 : _ <- drop d (strides at) = A (insertUnitsT d 1 at)
  | tooMany = error $ "rotate: count too large " ++ show (d, k, sh)
  | otherwise = A $
      rotateT k sh (sizeT @sh) ish (shapeT @(Take d sh ++ (k ': Drop d sh))) at
 where
  d = natT @d
  k = natT @k
  sh = shapeT @sh
  -- splitAt instead of drop, because GHC evaluates it as it compiles if the
  -- shape is known and d is at most 1.  With drop, small rotations along the
  -- inner dimension ran up to 8% more instructions (2027-01-02).
  (_, ish) = splitAt d sh
  -- The limit of DynamicG's rotate; see there.
  tooMany = let h = head ish
                n = product ish
                q = (k - 2) `quot` h
            in  k > maxBound - 1 - q || k + 1 + q > maxBound `quot` n

-- | Extract a slice of an array.
-- The first type argument is a list of (offset, length) pairs.
-- It is no longer than the rank of the array, and the extracted slice falls
-- within the array dimensions, which the types check.
-- E.g. @slice \@'[ '(1,2)] (fromList \@'[4] [1,2,3,4]) == fromList \@'[2]
-- [2,3]@.
-- O(1) time.
{-# INLINABLE slice #-}
slice :: forall sl sh' sh v a .
         (Slice sl sh sh') =>
         Array sh v a -> Array sh' v a
slice (A (T ts o v)) = A (T ts (o+i) v)
  where i = sum $ zipWith (*) ts $ sliceOffsets (Proxy :: Proxy sl) (Proxy :: Proxy sh)

-- | Apply a function to the subarrays /n/ levels down and make
-- the results into an array with the same /n/ outermost dimensions.
-- The /n/ is at most the rank of the array, which the types check.
-- O(n) time.
-- If the /n/ outermost dimensions all have size 1, the result is a view of the
-- function's result and shares its vector; 'force' copies it out.
{-# INLINE rerank #-}
rerank :: forall n i o sh v v' a b .
          (Vector v', VecElem v' b,
           Drop n sh ~ i, Shape sh, KnownNat n, Shape o, Shape (Take n sh ++ o)) =>
          (Array i v a -> Array o v' b) -> Array sh v a -> Array (Take n sh ++ o) v' b
rerank f a@(A t)
  | all (== 1) osh, !s <- oneSubArrayT (length osh) t =
    case f (A s) of  -- one subarray: a view of f's result
      A rt -> A (insertUnitsT 0 (length osh) rt)
  -- No subarray, because the result is empty and those of f would not be, which
  -- the types decide.  If the results of f are empty, f is still applied,
  -- because it may fail.  With fromVector, GHC would float the array out as a
  -- constant, as in ravel.  But it then ran 1.4% more instructions to compile
  -- this module, instead of 0.7% (GHC HEAD 10.1.20261120, 2027-01-02).
  | sizeT @(Take n sh ++ o) == 0, sizeT @o /= 0 =
      t `seq` unsafeFromVector vEmpty
  | otherwise =
  unsafeFromVector $
  vUnsafeConcatViewsN (sizeT @(Take n sh ++ o)) $
  map (viewOfA . f . A) $
  subArraysT osh t
  where osh = take (valueOf @n) (shapeL a)

-- | Apply a two-argument function to the subarrays /n/ levels down and make
-- the results into an array with the same /n/ outermost dimensions.
-- The /n/ is at most the rank of each array, which the types check.
-- O(n) time.
-- If the /n/ outermost dimensions all have size 1, the result is a view of the
-- function's result and shares its vector; 'force' copies it out.
{-# INLINE rerank2 #-}
rerank2 :: forall n i1 i2 o sh1 sh2 r v a b c .
           (Vector v, VecElem v c,
            Drop n sh1 ~ i1, Drop n sh2 ~ i2, Shape sh1,
            Take n sh1 ~ r, Take n sh2 ~ r,
            KnownNat n, Shape o, Shape (r ++ o)) =>
           (Array i1 v a -> Array i2 v b -> Array o v c) -> Array sh1 v a -> Array sh2 v b -> Array (r ++ o) v c
rerank2 f aa@(A ta) (A tb)
  | all (== 1) osh, !sa <- oneSubArrayT (length osh) ta,
                    !sb <- oneSubArrayT (length osh) tb =
    case f (A sa) (A sb) of  -- one subarray each: a view of f's result
      A rt -> A (insertUnitsT 0 (length osh) rt)
  -- No subarrays: see rerank.
  | sizeT @(r ++ o) == 0, sizeT @o /= 0 =
      ta `seq` tb `seq` unsafeFromVector vEmpty
  -- fromVector, because with rerank's unsafeFromVector rerank2 ran 1 to 12
  -- more instructions a call at [3, 3] and at the empty size on GHC HEAD
  -- 10.1.20261019 (2026-10-23).
  | otherwise =
  fromVector $
  vUnsafeConcatViewsN (sizeT @(r ++ o)) $
  zipWith (\ a b -> viewOfA $ f (A a) (A b))
          (subArraysT osh ta)
          (subArraysT osh tb)
  where osh = take (valueOf @n) (shapeL aa)

-- | Reverse the given dimensions, with the outermost being dimension 0.
-- Fails if a dimension is given twice.
-- O(1) time.
{-# INLINE rev #-}
rev :: forall rs sh v a .
       (HasCallStack, ValidDims rs sh, Shape rs, Shape sh) =>
       Array sh v a -> Array sh v a
rev a@(A t) | allDistinct rs = A (reverseT rs sh t)
            | otherwise = error $ "rev: bad reverse dimension " ++ show (rs, sh)
  where rs = listP (Proxy :: Proxy rs)
        sh = shapeL a

-- | Reduce all elements of an array into a rank 0 array.
-- The element of @reduce f z a@ is @foldl' f z (toList a)@.  Forcing the result
-- evaluates this strict left fold, so it fails if @f@ fails.
-- To reduce parts use 'rerank' and 'transpose' together with 'reduce'.
-- O(n) time.
{-# INLINE reduce #-}
reduce :: forall sh v a . (Vector v, VecElem v a, Shape sh) =>
          (a -> a -> a) -> a -> Array sh v a -> Array '[] v a
reduce f z a@(A t) = reduceT A (shapeL a) f z t

-- | Right fold across all elements of an array.
{-# INLINE foldrA #-}
foldrA
  :: forall sh v a b . (Vector v, VecElem v a, Shape sh)
  => (a -> b -> b) -> b -> Array sh v a -> b
-- 'foldrT' and, below, 'traverseT', but with the size from the type.
foldrA f z a = foldr f z (toList a)

-- | Constrained version of 'traverse' for 'Array's.
{-# INLINE traverseA #-}
traverseA
  :: forall sh v a b f .
     (Vector v, VecElem v a, VecElem v b, Applicative f, Shape sh)
  => (a -> f b) -> Array sh v a -> f (Array sh v b)
traverseA f a = A . fromListT (shapeL a) <$> traverse f (toList a)

-- | Check if all elements of the array are equal.
{-# INLINE allSameA #-}
allSameA :: (Shape sh, Vector v, VecElem v a, Eq a) => Array sh v a -> Bool
allSameA a@(A t) = allSameT (shapeL a) t

instance (Shape sh, Vector v, VecElem v a, Arbitrary a) => Arbitrary (Array sh v a) where
  {-# INLINE arbitrary #-}
  arbitrary = fromList <$> vector (sizeT @sh)

-- | Sum of all elements.
{-# INLINE sumA #-}
sumA :: forall sh v a . (Vector v, VecElem v a, Num a, Shape sh) =>
        Array sh v a -> a
sumA a@(A t) = sumT (shapeL a) (size a) t

-- | Product of all elements.
{-# INLINE productA #-}
productA :: forall sh v a . (Vector v, VecElem v a, Num a, Shape sh) =>
            Array sh v a -> a
productA a@(A t) = productT (shapeL a) (size a) t

-- | Maximum of all elements.
-- The layout of the array decides which of several equal elements, such as
-- @0.0@ and @-0.0@, is returned, and which pairs of elements are compared.  An
-- element may be compared with itself.
{-# INLINE maximumA #-}
maximumA :: forall sh v a .
            (Vector v, VecElem v a, Ord a, Shape sh, 1 <= Size sh) =>
            Array sh v a -> a
maximumA a@(A t) = maximumT (shapeL a) t

-- | Minimum of all elements.
-- The layout of the array decides which of several equal elements, such as
-- @0.0@ and @-0.0@, is returned, and which pairs of elements are compared.  An
-- element may be compared with itself.
{-# INLINE minimumA #-}
minimumA :: forall sh v a .
            (Vector v, VecElem v a, Ord a, Shape sh, 1 <= Size sh) =>
            Array sh v a -> a
minimumA a@(A t) = minimumT (shapeL a) t

-- | Test if the predicate holds for any element.
-- The elements are tested in no particular order, so if the predicate fails on
-- one of them, the layout of the array decides whether @anyA@ fails.
{-# INLINE anyA #-}
anyA :: forall sh v a . (Vector v, VecElem v a, Shape sh) =>
        (a -> Bool) -> Array sh v a -> Bool
anyA p a@(A t) = anyT (shapeL a) p t

-- | Test if the predicate holds for all elements.
-- The elements are tested in no particular order, so if the predicate fails on
-- one of them, the layout of the array decides whether @allA@ fails.
{-# INLINE allA #-}
allA :: forall sh v a . (Vector v, VecElem v a, Shape sh) =>
        (a -> Bool) -> Array sh v a -> Bool
allA p a@(A t) = allT (shapeL a) p t

-- | Put the dimensions of the argument into the specified dimensions,
-- and just replicate the data along all other dimensions.
-- The list of dimension indices is as long as the argument array's rank and
-- strictly ascending, which the types check.
{-# INLINE broadcast #-}
broadcast :: forall ds sh' sh v a .
             (Shape sh, Shape sh',
              Broadcast ds sh sh',
              Vector v, VecElem v a) =>
             Array sh v a -> Array sh' v a
broadcast (A t) = sizeT @sh' `seq`  -- the result's size checked now; see natT
                 A (broadcastT (broadcasting @ds @sh @sh') t)

-- | Update the array at the specified indices to the associated value.
-- Fails if an index is out of bounds or does not have the array's rank.  With
-- no updates, the result is the array itself and shares its vector; 'force'
-- copies it out.
{-# INLINE update #-}
update :: forall sh v a . (HasCallStack, Vector v, VecElem v a, Shape sh) =>
          Array sh v a -> [([Int], a)] -> Array sh v a
-- Like RankedG's, this does not call DynamicG's update.  With that, on GHC HEAD
-- 10.1.20261019 (2026-10-21), the specialisation benchmark's forced update at
-- [3, 3] ran 441 to 449 more instructions a call at Storable and Unboxed, 41 to
-- 67%, and allocated 144 more bytes, and it ran 18 to 20 more at boxed, up to
-- 1.4%.  Only update2000 of boxed elements ran fewer, 10 a call, 0.3%.
update a@(A t) us | null us = a  -- no update: the array itself
                  | otherwise = A $ updateT sh t (DG.checkedUpdatesT sh us)
  where sh = shapeL a

-- | Generate an array with a function that computes the value for each index.
{-# INLINE generate #-}
generate :: forall sh v a .
            (Vector v, VecElem v a, Shape sh) =>
            ([Int] -> a) -> Array sh v a
generate = A . generateT (shapeT @sh)

-- | Iterate a function n times.
{-# INLINE iterateN #-}
iterateN :: forall n v a .
            (Vector v, VecElem v a, KnownNat n) =>
            (a -> a) -> a -> Array '[n] v a
iterateN f = A . iterateNT (natT @n) f

-- | Generate a vector from 0 to n-1.
-- Each element is evaluated to weak head normal form as it is stored.
{-# INLINE iota #-}
iota :: forall n v a .
        (Vector v, VecElem v a, KnownNat n, Num a) =>
        Array '[n] v a
iota = A $ iotaT (natT @n)

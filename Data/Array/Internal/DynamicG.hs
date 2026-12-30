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
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE CPP #-}
{-# LANGUAGE DeriveDataTypeable #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE RoleAnnotations #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE UndecidableInstances #-}
-- INLINE throughout but showsPrec, readsPrec, (==), compare, size, window,
-- arbitrary and sumA.  The types of the generic modules' functions suggest
-- INLINABLE, but on GHC HEAD 10.1.20260918 (2026-10-15) that cost the
-- specialisation benchmark up to 1160 bytes a call in append, 472 in transpose
-- and 456 in iota.  Their view operations, whose types have no class, cost
-- with no pragma up to 136 bytes in broadcast, 96 in slice and 88 in stride.
-- With INLINE, rev allocates 32 more bytes a call where forced, at the small
-- and empty sizes, and 8 fewer where summed.  Inlined into a client, it gets a
-- local worker, which returns the strides, offset and vector untagged, and GHC
-- builds the strict-field T over them as a thunk, which it forces at once.
--
-- The other functions have the pragma that their types suggest.  sumA is
-- INLINABLE for the reason given at Data.Array.Internal.Dynamic's sumA.  F1 is
-- explained at the top of Data.Array.Internal.
-- | Arrays of dynamic size.  The arrays are polymorphic in the underlying
-- linear data structure used to store the actual values.
module Data.Array.Internal.DynamicG(
  Array(..), Vector, ShapeL, VecElem,
  size, shapeL, rank,
  toList, fromList, toVector, fromVector,
  normalize, force,
  scalar, unScalar, constant,
  reshape, stretch, stretchOuter, transpose,
  index, pad,
  mapA, zipWithA, zipWith3A, zipWith4A, zipWith5A,
  append, concatOuter,
  ravel, ravelWith, unravel, unravelWith,
  window, stride, rotate,
  slice, rerank, rerank2, rev,
  reduce, foldrA, traverseA,
  allSameA,
  sumA, productA, maximumA, minimumA,
  anyA, allA,
  broadcast,
  update, checkedUpdatesT,
  generate, iterateN, iota,
  ) where
import Control.DeepSeq hiding (force)
import Data.Data (Data)
#if MIN_VERSION_base(4,15,0)
import GHC.Exts (noinline)
#else
import GHC.Base (noinline)
#endif
import GHC.Exts (build)
import GHC.Generics (Generic)
import GHC.Stack
import Test.QuickCheck hiding (generate)
import Text.PrettyPrint.HughesPJClass hiding ((<>))

import Data.Array.Internal

-- | Arrays stored in a /v/ with values of type /a/.
--
-- __Contract.__  Only an array whose shape and t'T' meet the contract
-- of the type t'T' is permitted, and any function may rely on that.  Code that
-- applies @A@ by hand has to meet it, and can have it checked by 'checkedT':
-- @A sh (checkedT sh t)@.
type role Array representational nominal
data Array v a = A !ShapeL {-# UNPACK #-} !(T v a)
  deriving (Generic, Data)

instance (Vector v, Show a, VecElem v a) => Show (Array v a) where
  {-# INLINABLE showsPrec #-}
  showsPrec p a@(A s _) = showParen (p > 10) $
    showString "fromList " . showsPrec 11 s . showString " " . showsPrec 11 (toList a)

instance (Vector v, Read a, VecElem v a) => Read (Array v a) where
  {-# INLINABLE readsPrec #-}
  readsPrec p = readParen (p > 10) $ \ r1 ->
    [(fromList s xs, r4) | ("fromList", r2) <- lex r1, (s, r3) <- readsPrec 11 r2,
                    (xs, r4) <- readsPrec 11 r3, not (badShape s),
                    product s == length xs]

instance (Vector v, Eq a, VecElem v a) => Eq (Array v a) where
  {-# INLINABLE (==) #-}
  (A s v) == (A s' v') = equalT s s' v v'

-- Only compare is defined, so that the other methods are the defaults of the
-- class, as in the instances of the arrays that wrap these, and agree with
-- those where elements cannot be ordered.  Since base 4.18 the default x < y
-- is not (y <= x), which is True of [NaN] and [1], where compare x y == LT is
-- False.
instance (Vector v, Ord a, VecElem v a) => Ord (Array v a) where
  -- INLINABLE: with compare INLINE, a client calls the default <= unspecialised
  -- (GHC HEAD 10.1.20261120, 2026-12-20), and < of two [400, 500] views of
  -- Doubles allocated 832 bytes an element at Storable, 208 at Unboxed and
  -- 144 at boxed elements (GHC HEAD 10.1.20260918, 2026-10-12).  On the
  -- latter GHC (2026-10-19), INLINABLE cut the time to build the tests and
  -- the specialisation benchmark by 25% and changed no allocation figure.
  -- It raised the benchmark's times by at most 2.9% at [3, 3] and cut them
  -- by up to 13.6% at [400, 500].  Only summed boxed min and max of strided
  -- [400, 500] views took 21% longer, in the benchmark's summing loop
  -- (https://gitlab.haskell.org/ghc/ghc/-/work_items/25349).
  {-# INLINABLE compare #-}
  -- noinline id s is a call before the walk of the elements.  With no call
  -- there, the walk's element loop reloaded its bound from the stack at every
  -- element, and compare of the [400, 500] views runs, window and bcastmid ran
  -- 10.0% more instructions at Storable elements and 6.3% more at Unboxed ones
  -- on GHC HEAD 10.1.20261120 (2026-12-21), but not with -fregs-graph.
  (A s v) `compare` (A s' v') =
    compareShapesT s s' <> compareT (noinline id s) v v'

instance (Vector v, Pretty a, VecElem v a) => Pretty (Array v a) where
  {-# INLINE pPrintPrec #-}
  pPrintPrec l p (A sh t) = ppT l p sh t

-- | rnf evaluates the fields of the array, and the vector by the rnf of its
-- type.  For Data.Vector that evaluates every element, also those outside the
-- view, while rnf of the boxed modules evaluates only those of the view.
instance (NFData (v a)) => NFData (Array v a) where
  -- INLINE, with the argument left of the equals sign and with T's fields
  -- forced here instead of by T's generic rnf, so that GHC inlines a saturated
  -- call, such as the one in the rnf of an Either.  With INLINABLE and T's rnf,
  -- on GHC HEAD 10.1.20261120 (2026-12-16), Dynamic and Ranked convertE.g,
  -- forced, ran 6 to 7 more instructions a call and convert.g 3 to 8 more.  But
  -- boxed max.g and min.g at [3, 3] run 41 more, because the rnf of their pair
  -- calls a worker over both arrays' fields.
  {-# INLINE rnf #-}
  rnf (A sh (T ss o v)) = rnf sh `seq` rnf ss `seq` rnf o `seq` rnf v

-- Point-free, like the point-free definitions below: naming their arguments,
-- with all calls saturated, changed no allocation of the specialisation
-- benchmark and no instruction count by more than 0.5%, on GHC HEAD
-- 10.1.20260918 (2026-10-15).
--
-- | The number of elements in the array.
size :: Array v a -> Int
size = product . shapeL

-- | The shape of an array, i.e., a list of the sizes of its dimensions.
-- In the linearization of the array the outermost (i.e. first list element)
-- varies most slowly.
-- O(1) time.
{-# INLINE shapeL #-}
shapeL :: Array v a -> ShapeL
shapeL (A s _) = s

-- | The rank of an array, i.e., the number of dimensions it has.
-- O(1) time.
{-# INLINE rank #-}
rank :: Array v a -> Int
rank (A s _) = length s

-- | Index into an array.  Fails if the array has rank 0 or if the index is out of bounds.
-- O(1) time.
{-# INLINE index #-}
index :: HasCallStack => Array v a -> Int -> Array v a
index (A (s:ss) t) i | i < 0 || i >= s =
                         error $ "index: out of bounds " ++ show (i, s:ss)
                     | otherwise = A ss $ indexT t i
index (A [] _) _ = error "index: scalar"

-- | Convert to a list with the elements in the linearization order.
-- O(n) time.
{-# INLINE toList #-}
toList :: (Vector v, VecElem v a) => Array v a -> [a]
toList (A sh t) = toListT sh t

-- | Convert to a vector with the elements in the linearization order.
-- O(n) or O(1) time (the latter if the vector is already in the linearization order).
-- The O(1) result can be a slice of a larger vector, which it keeps alive;
-- 'force' the array first to get a vector of just its elements.
{-# INLINE toVector #-}
toVector :: (Vector v, VecElem v a) => Array v a -> v a
toVector (A sh t) = toVectorT sh t

-- INLINE: F1, directly fusing: its list goes to vFromListExactN, whose vector
-- instances take it by one foldr, which fold/build fuses with a producer's
-- build where it is inlined.
--
-- In this and the other array modules, HasCallStack is on exactly the functions
-- that check an argument and call error when it is bad, like fromList, and on
-- the functions of the same name that wrap one in another module.  The error
-- then shows the line from which the operation was called.  A contract check,
-- whose error says "violated contract", adds no HasCallStack, and neither does
-- an assert, because both guard against a bug in the library or in code that
-- calls Data.Array.Internal directly.  Class methods have none, because it
-- would bind every instance.
-- | Convert from a list with the elements given in the linearization order.
-- Fails if the given shape does not have the same number of elements as the list.
-- O(n) time.
{-# INLINE fromList #-}
fromList :: (HasCallStack, Vector v, VecElem v a) => ShapeL -> [a] -> Array v a
fromList ss vs | badShape ss = error $ "fromList: bad shape " ++ show ss
               | otherwise = case vFromListExactN n vs of
                   Right v -> A ss $ T st 0 v
                   Left m -> error $ "fromList: size mismatch "
                               ++ showShapeLength ss n m
  where (n, st) = sizeStridesT ss

-- | Convert from a vector with the elements given in the linearization order.
-- Fails if the given shape does not have the same number of elements as the
-- vector.
-- O(1) time.
{-# INLINE fromVector #-}
fromVector :: (HasCallStack, Vector v, VecElem v a) => ShapeL -> v a -> Array v a
fromVector ss v | badShape ss = error $ "fromVector: bad shape " ++ show ss
                | n /= l = error $ "fromVector: size mismatch " ++ show (ss, l)
                | otherwise = A ss $ T st 0 v
  where (n, st) = sizeStridesT ss
        l = vLength v

-- | Make sure the underlying vector is in the linearization order.
-- If the elements already lie in that order in one part of the vector, the
-- result shares that part and keeps the whole vector alive; 'force' copies them
-- out.
-- This is semantically an identity function, but can have big performance
-- implications.
-- O(n) or O(1) time.
{-# INLINE normalize #-}
normalize :: (Vector v, VecElem v a) => Array v a -> Array v a
normalize (A sh t) = A sh $ normalizeT sh t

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
force :: (Vector v, VecElem v a) => Array v a -> Array v a
force (A sh t) = A sh $
  -- 'forceT' with the strides forced before the fill, for the reason given
  -- there.
  case sizeStridesT sh of (l, !s) -> T s 0 (forcedVectorT sh l t)

-- | Change the shape of an array.  Fails if the arrays have different number of elements.
-- O(n) or O(1) time.
{-# INLINE reshape #-}
reshape :: (HasCallStack, Vector v, VecElem v a) => ShapeL -> Array v a -> Array v a
reshape sh (A sh' t)
  | badShape sh = error $ "reshape: bad shape " ++ show sh
  | n /= n' = error $ "reshape: size mismatch " ++ show (sh, sh')
  | otherwise = A sh $ reshapeT sh st sh' t
  where (n, st) = sizeStridesT sh
        n' = product sh'

-- | Change the size of dimensions with size 1.  These dimensions can be changed
-- to any size.
-- All other dimensions must remain the same.
-- O(1) time.
{-# INLINE stretch #-}
stretch :: (HasCallStack) => ShapeL -> Array v a -> Array v a
stretch sh _ | badShape sh = error $ "stretch: bad shape " ++ show sh
stretch sh (A sh' vs) | Just bs <- str sh sh' = A sh $ stretchT bs vs
                      | otherwise = error $ "stretch: incompatible " ++ show (sh, sh')
  where str [] [] = Just []
        str (x:xs) (y:ys) | x == y = (False :) <$> str xs ys
                          | y == 1 = (True  :) <$> str xs ys
        str _ _ = Nothing

-- | Change the size of the outermost dimension by replication.
-- Fails if the outermost dimension is not 1 or the size is negative.
{-# INLINE stretchOuter #-}
stretchOuter :: (HasCallStack) => Int -> Array v a -> Array v a
stretchOuter s (A (1:sh) vs)
  | badShape (s:sh) = error $ "stretchOuter: bad shape " ++ show (s:sh)
  | otherwise = A (s:sh) $ stretchOuterT vs
stretchOuter _ (A sh _) =
  error $ "stretchOuter: needs outermost dimension of size 1 " ++ show sh

-- | Convert a value to a scalar (rank 0) array.
-- O(1) time.
{-# INLINE scalar #-}
scalar :: (Vector v, VecElem v a) => a -> Array v a
scalar = A [] . scalarT

-- | Convert a scalar (rank 0) array to a value.
-- Fails if the array is not a scalar.
-- O(1) time.
{-# INLINE unScalar #-}
unScalar :: (HasCallStack, Vector v, VecElem v a) => Array v a -> a
unScalar (A [] t) = unScalarT t
unScalar (A sh _) = error $ "unScalar: not a scalar " ++ show sh

-- | Make an array with all elements having the same value.
-- O(1) time.
{-# INLINE constant #-}
constant :: (HasCallStack, Vector v, VecElem v a) => ShapeL -> a -> Array v a
constant sh | badShape sh = error $ "constant: bad shape " ++ show sh
            | otherwise   = A sh . constantT sh

-- | Map over the array elements.
-- O(n) time.
{-# INLINE mapA #-}
mapA :: (Vector v, VecElem v a, VecElem v b) => (a -> b) -> Array v a -> Array v b
mapA f (A s t) = A s (mapT s f t)

-- | Combine the elements of two arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWithA #-}
zipWithA :: (HasCallStack, Vector v, VecElem v a, VecElem v b, VecElem v c) =>
            (a -> b -> c) -> Array v a -> Array v b -> Array v c
zipWithA f (A s t) (A s' t') | s == s' = A s (zipWithT s f t t')
                             | otherwise =
  error $ "zipWithA: shape mismatch " ++ show (s, s')

-- | Combine the elements of three arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWith3A #-}
zipWith3A :: (HasCallStack, Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d) =>
             (a -> b -> c -> d) -> Array v a -> Array v b -> Array v c -> Array v d
zipWith3A f (A s t) (A s' t') (A s'' t'') | s == s' && s == s'' = A s (zipWith3T s f t t' t'')
                                          | otherwise =
  error $ "zipWith3A: shape mismatch " ++ show (s, s', s'')

-- | Combine the elements of four arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWith4A #-}
zipWith4A :: (HasCallStack, Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d, VecElem v e) =>
             (a -> b -> c -> d -> e) -> Array v a -> Array v b -> Array v c -> Array v d -> Array v e
zipWith4A f (A s t) (A s' t') (A s'' t'') (A s''' t''') | s == s' && s == s'' && s == s''' = A s (zipWith4T s f t t' t'' t''')
                                                        | otherwise =
  error $ "zipWith4A: shape mismatch " ++ show (s, s', s'', s''')

-- | Combine the elements of five arrays.
-- Fails if the shapes differ.
-- O(n) time.
{-# INLINE zipWith5A #-}
zipWith5A :: (HasCallStack, Vector v, VecElem v a, VecElem v b, VecElem v c, VecElem v d, VecElem v e, VecElem v f) =>
             (a -> b -> c -> d -> e -> f) -> Array v a -> Array v b -> Array v c -> Array v d -> Array v e -> Array v f
zipWith5A f (A s t) (A s' t') (A s'' t'') (A s''' t''') (A s'''' t'''') | s == s' && s == s'' && s == s''' && s == s'''' = A s (zipWith5T s f t t' t'' t''' t'''')
                                                                        | otherwise =
  error $ "zipWith5A: shape mismatch " ++ show (s, s', s'', s''', s'''')

-- | Pad each dimension on the low and high side with the given value.
-- Fails if the padding list is longer than the rank or a padding is negative.
-- O(n) time.
-- With no padding, the result is the array itself and shares its vector;
-- 'force' copies it out.
{-# INLINE pad #-}
pad :: forall v a . (HasCallStack, Vector v, VecElem v a) =>
       [(Int, Int)] -> a -> Array v a -> Array v a
pad aps v a@(A ash at) | length aps > length ash =
                           error $ "pad: rank mismatch " ++ show (aps, ash)
                       -- No padding: the array itself.  This can come before
                       -- the checks below, because a padding of zeros cannot
                       -- fail them.
                       | all (== (0, 0)) aps = a
                       | any (\ (l, h) -> l < 0 || h < 0) aps =
                           error $ "pad: negative padding " ++ show aps
                       | or (zipWith (\ (l, h) s -> sumOverflows [l, s, h])
                                     aps ash) =
                           error $ "pad: padding past maxBound "
                             ++ show (aps, ash)
                       | badShape sh = error $ "pad: bad shape " ++ show sh
                       -- Built here, after the checks, and not bound above
                       -- them: see natT.
                       | otherwise = A sh (padCopyT v aps sh ash at)
  where sh = zipWithLong2 (\ (l, h) s -> l + s + h) aps ash

-- | Do an arbitrary array transposition.
-- Fails if the transposition argument is not a permutation of the numbers
-- [0..l-1], where l is at most the rank of the array.  It permutes the l
-- outermost dimensions.
-- O(1) time.
{-# INLINE transpose #-}
transpose :: (HasCallStack) => [Int] -> Array v a -> Array v a
transpose is (A sh t) | l > n = error $ "transpose: rank exceeded " ++ show (is, sh)
                      | not (isPermutation is) =
                          error $ "transpose: not a permutation: " ++ show is
                      | otherwise = A (permute is' sh) (transposeT is' t)
  where l = length is
        n = length sh
        is' = is ++ [l .. n-1]

-- | Append two arrays along the outermost dimension.
-- All dimensions, except the outermost, must be the same.
-- Fails if either array has rank 0.
-- O(n) time.
-- If the outer extent of one array is 0, the result is the other one and shares
-- its vector; 'force' copies it out.
{-# INLINE append #-}
append :: (HasCallStack, Vector v, VecElem v a) => Array v a -> Array v a -> Array v a
append a@(A (sa:sh) ta) b@(A (sb:sh') tb)
  | sh == sh', sa == 0 = b  -- nothing to append to: the other array itself
  | sh == sh', sb == 0 = a
  -- An outer extent that sums past maxBound is negative, and badShape rejects
  -- it.  The sum is forced here, after the empty cases.  Lazy, it was a thunk
  -- in the shape, 32 bytes a call at [3, 3].  With a bang in a where clause, it
  -- was forced before the empty cases too, which ran up to 9 more instructions
  -- a call, on GHC HEAD 10.1.20261019 (2026-10-23).
  | sh == sh', !sab <- sa + sb, let rsh = sab : sh, not (badShape rsh)
  , (l, st@(m : _)) <- sizeStridesT rsh =  -- m: the size of an inner array
    A rsh $ T st 0 $
      vUnsafeConcatViewsN l [(sa * m, sa:sh, ta), (sb * m, sb:sh', tb)]
append a b = error $ "append: bad shape " ++ show (shapeL a, shapeL b)

-- INLINE: because of the measurement in the module's header, not for fusion:
-- the checks and the concatenation both use its list, so it fuses with no
-- producer.
-- | Concatenate a number of arrays into a single array.
-- Fails if the list is empty, an array has rank 0 or any but the outer
-- dimensions differ.
-- O(n) time.
-- With one array, the result is that array and shares its vector; 'force'
-- copies it out.
{-# INLINE concatOuter #-}
concatOuter :: (HasCallStack, Vector v, VecElem v a) => [Array v a] -> Array v a
concatOuter [] = error "concatOuter: empty list"
concatOuter as | any null shs = error $ "concatOuter: rank 0 array " ++ show shs
               | [a] <- as = a  -- one array: the array itself
               | not $ allSame $ map tail shs =
                 error $ "concatOuter: non-conforming inner dimensions: " ++ show shs
               | n < 0 =
                 error $ "concatOuter: outer extents summing past maxBound: "
                   ++ show (map head shs)
               | badShape sh' = error $ "concatOuter: bad shape " ++ show sh'
               | otherwise = A sh' $ T st 0 $
                   -- The head of the strides is the size of an inner array.
                   vUnsafeConcatViewsN l $
                     map (\ (A s t) -> (head s * head st, s, t)) as
  where shs@(sh:_) = map shapeL as
        n = sumExtents (map head shs)
        sh' = n : tail sh
        (l, st) = sizeStridesT sh'

-- | Turn a rank-1 array of arrays into a single array by making the outer array into the outermost
-- dimension of the result array.  All the arrays must have the same shape,
-- and there must be at least one.
-- Fails if the outer array does not have rank 1.
-- O(n) time.
-- With one array, the result is a view of it and shares its vector; 'force'
-- copies it out.
{-# INLINE ravel #-}
ravel :: (HasCallStack, Vector v, Vector v', VecElem v a, VecElem v' (Array v a)) =>
         Array v' (Array v a) -> Array v a
ravel = ravelWith id

-- 'ravel' with a function applied to each element of the outer array.  The
-- boxed, Storable and Unboxed modules pass their unA, so that their ravel
-- builds no array of generic arrays.
{-# INLINE ravelWith #-}
ravelWith :: (HasCallStack, Vector v, Vector v', VecElem v a, VecElem v' b) =>
             (b -> Array v a) -> Array v' b -> Array v a
ravelWith w aa@(A _ ta) = case shapeL aa of
  [1] -> case w (unScalarT ta) of  -- one array: a view of it
    A sh t -> A (1 : sh) (insertUnitsT 0 1 t)
  [k] | k > 0 -> ravelOuterOf "ravel" [k] (shapeL (w (unScalarT ta))) w
                                (toList1T k ta)
      | otherwise -> error "ravel: empty array"
  sh -> error $ "ravel: outermost array does not have rank 1 " ++ show sh

-- | Turn an array into a nested array, this is the inverse of 'ravel'.
-- I.e., @ravel . unravel == id@ where the outermost dimension is not empty.
-- Fails if the array has rank 0.
{-# INLINE unravel #-}
unravel :: forall v v' a . (HasCallStack, Vector v', VecElem v' (Array v a)) =>
           Array v a -> Array v' (Array v a)
unravel = unravelWith id

-- 'unravel' with a function applied to each subarray.  The boxed, Storable and
-- Unboxed modules pass their constructor, so that their unravel builds only one
-- vector and stores each subarray, a view of the array's vector, as it is made.
{-# INLINE unravelWith #-}
unravelWith :: forall v v' a b . (HasCallStack, Vector v', VecElem v' b) =>
               (Array v a -> b) -> Array v a -> Array v' b
unravelWith _ (A [] _) = error "unravel: rank 0 array"
unravelWith w (A (k : ish) t) =
  -- The strides of a rank-1 array, written out: see iterateNT.
  A [k] $ T [1] 0 $ vGenerate' k (\ i -> w (A ish (indexT t i)))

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
window :: HasCallStack => [Int] -> Array v a -> Array v a
-- The window list is checked before the shape is built, so that the shape in a
-- message contains no error.  A window of 0 over an extent of maxBound makes an
-- extent past it, which the message shows as an Integer.
window aws (A ash (T ss o v))
  | length aws > length ash =
      error $ "window: rank mismatch " ++ show (aws, ash)
  | any (\ (w, s) -> w < 0 || w > s) (zip aws ash) =
      error $ "window: bad window size " ++ show (aws, ash)
  | badShape rsh =
      error $ "window: bad shape " ++ show rshI
  | otherwise = A rsh (T (ss' ++ ss) o v)
  where rsh = zipWith (\ w s -> s - w + 1) aws ash
              ++ aws ++ drop (length aws) ash
        rshI = zipWith (\ w s -> toInteger s - toInteger w + 1) aws ash
               ++ map toInteger (aws ++ drop (length aws) ash)
        ss' = zipWith const ss aws

-- The shape is only forced here.  Unlike window's, it needs no 'badShape' test,
-- because each extent is s / t rounded up, at most the array's.
-- | Stride the outermost dimensions.
-- E.g., if the array shape is @[10,12,8]@ and the strides are
-- @[2,2]@ then the resulting shape will be @[5,6,8]@.
-- Fails if the stride list is longer than the rank or a stride is not
-- positive.
-- O(1) time.
{-# INLINE stride #-}
stride :: HasCallStack => [Int] -> Array v a -> Array v a
stride ats (A ash at) = length rsh `seq` A rsh (strideT ats at)  -- check now
  where rsh = str ats ash
        str (t:ts) (s:sh) | t <= 0 =
                              error $ "stride: non-positive stride " ++ show ats
                          | otherwise =
                              -- s / t rounded up, without overflow
                              let !e = negate (negate s `div` t)
                              in  e : str ts sh
        str [] sh = sh
        str _ _ = error $ "stride: rank mismatch " ++ show (ats, ash)

-- INLINE: with INLINABLE, on GHC HEAD 10.1.20261019 (2026-10-22), the
-- specialisation benchmark's Shaped rotate of small and empty arrays and of
-- broadcast views ran up to 2.5 times the instructions, and Dynamic and Ranked
-- rotate of small and empty arrays up to 1.15 times, with a median of about
-- 1.04.  INLINE adds 1.6% to the Core of the library and the benchmark, 1.7% to
-- that of the test suite and 5% to that of RankedGTest.
-- | Rotate the array k times along the d'th dimension.
-- E.g., if the array shape is @[2, 3, 2]@, d is 1, and k is 4,
-- the resulting shape will be @[2, 4, 3, 2]@.
-- Fails if d is not a dimension of the array or k is negative, and may fail
-- if the result has more than half of 'maxBound' elements.
-- With k = 1, or if the array is broadcast along that dimension, the result is
-- a view of the array and shares its vector; 'force' copies it out.
{-# INLINE rotate #-}
rotate :: (HasCallStack, Vector v, VecElem v a) => Int -> Int -> Array v a -> Array v a
rotate d k a@(A sh at@T{values = v})
  | d < 0 || d >= rank a =
      error $ "rotate: dimension out of range " ++ show (d, sh)
  | badShape sh' = error $ "rotate: bad shape " ++ show sh'
  | 0 `elem` sh' = A sh' $ emptyT sh'  -- no elements
  | k == 1 = A sh' (insertUnitsT d 1 at)  -- one rotation: a view of the array
  -- Along a dimension of stride 0 every rotation equals the array, so the
  -- result is a view, as with k = 1.  When it was copied, rotate 0 2 of a
  -- scalar broadcast to 200000 Doubles ran about 3000 times the instructions,
  -- on GHC HEAD 10.1.20261019 (2026-10-22).
  | 0 : _ <- drop d (strides at) = A sh' (insertUnitsT d 1 at)
  | tooMany = error $ "rotate: count too large " ++ show (d, k, sh)
  -- Each rotation is two slices of its subarray, and all the slices are
  -- copied once, into the result.  With rerank and ravel of windows instead,
  -- a subarray's elements were copied three times along any dimension but the
  -- first.  On GHC HEAD 10.1.20261019 (2026-10-21), rotate 1 2 of [400, 500]
  -- Doubles then allocated 61 bytes an element, of which the result takes
  -- 16, and ran 11.1 to 11.6 instructions an element at Storable and Unboxed
  -- elements.
  --
  -- m is forced first.  In Shaped, where the shape is a constant, m is
  -- one too, and without the seq every slice took it apart: rotate 1 2 of
  -- [400, 500] Doubles ran up to 6% more instructions on GHC HEAD 10.1.20261019
  -- (2026-10-23).
  | otherwise = m `seq` A sh' (fromVectorT sh' $ vUnsafeConcatN (product sh') $
      slices (product sh - n) 0 [])
 where
  -- sh', h and m share one split.  With take d sh and drop d sh instead, the
  -- call built a thunk of drop d sh and the cons of k before it checked sh',
  -- and rotate 0 2 of an empty array allocated 32 more bytes a call on GHC HEAD
  -- 10.1.20261019 (2026-10-22).
  (osh, ish) = splitAt d sh
  sh' = osh ++ k : ish
  h = case ish of
        e : _ -> e
        [] -> error "rotate: violated contract: d past the rank"
  m = product (drop 1 ish)
  n = h * m
  -- noinline, a workaround for an unidentified issue, keeps the case on the
  -- vector in the path that copies.  Without it, the worker bound the vector's
  -- fields at its start and kept them across the rank check's call on every
  -- path.  On GHC HEAD 10.1.20261019 (2026-10-22), rotate of an empty array,
  -- and rotate with k = 1, then ran 8 more instructions a call, and rotate
  -- copying [3, 3] Doubles allocated 24 more bytes a call and ran 30 to 75 more
  -- instructions.  Applied to (values at) instead of v, noinline made the path
  -- that copies build the T again to select the vector from it, 32 bytes a
  -- call.
  w = toVectorT sh (at { values = noinline v })
  -- Whether (k + (k + h - 2) `quot` h) * n is past maxBound.  An earlier
  -- version of rotate copied a subarray until it had that many elements, and
  -- with the same limit rotate still fails where that version did.  The number
  -- is less than twice k * n, the size of a subarray's rotations, so it is past
  -- maxBound only if that is more than half of maxBound, as the documentation
  -- says.  The test cannot overflow: here k >= 2 and h, n >= 1, so (k + h - 2)
  -- `quot` h is (k - 2) `quot` h + 1.
  tooMany = let q = (k - 2) `quot` h
            in  k > maxBound - 1 - q || k + 1 + q > maxBound `quot` n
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
  slices !b !r !acc
    | b < 0 = acc
    | r == k = slices (b - n) 0 acc
    | otherwise =
        let !j = (r `rem` h) * m
            !s = vUnsafeSlice (b + j) (n - j) w
        in  if j == 0 then slices b (r + 1) (s : acc)
            else let !s' = vUnsafeSlice b j w in slices b (r + 1) (s : s' : acc)

-- | Extract a slice of an array.
-- The first argument is a list of (offset, length) pairs.
-- The length of the slicing argument must not exceed the rank of the array.
-- The extracted slice must fall within the array dimensions.
-- E.g. @slice [(1,2)] (fromList [4] [1,2,3,4]) == fromList [2] [2,3]@.
-- O(1) time.
{-# INLINE slice #-}
slice :: (HasCallStack) => [(Int, Int)] -> Array v a -> Array v a
slice asl (A ash (T ats ao v)) = A (slc asl ash) (T ats (ao + i) v)
  where i = sum $ zipWith (\ (k, _) t -> k * t) asl ats
        slc ((k,n):sl) (s:sh) | k < 0 || n < 0 || n > s - k =
                                  error $ "slice: out of bounds "
                                    ++ show (asl, ash)
                              | otherwise = let !ns = slc sl sh in n : ns
        slc (_:_) [] =
          error $ "slice: slice list too long " ++ show (asl, ash)
        slc [] sh = sh

-- | Apply a function to the subarrays /n/ levels down and make
-- the results into an array with the same /n/ outermost dimensions.
-- The /n/ must be from 0 to the rank of the array, none of those /n/ dimensions
-- may be empty, and the function's results must have the same shape.
-- O(n) time.
-- If the /n/ outermost dimensions all have size 1, the result is a view of the
-- function's result and shares its vector; 'force' copies it out.
{-# INLINE rerank #-}
rerank :: forall v v' a b . (HasCallStack, Vector v', VecElem v' b) =>
          Int -> (Array v a -> Array v' b) -> Array v a -> Array v' b
rerank n f (A sh t) | n < 0 || n > length sh =
                      error $ "rerank: rank exceeded " ++ show (n, sh)
                    | all (== 1) osh, !s <- oneSubArrayT (length osh) t =
                      case f (A ish s) of  -- one subarray: a view of f's result
                        A rsh rt -> A (osh ++ rsh)
                          (insertUnitsT 0 (length osh) rt)
                    | otherwise =
  ravelOuter "rerank" osh $
  map (f . A ish) $
  subArraysT osh t
  where (osh, ish) = splitAt n sh

-- The list has an array for each index of @osh@.  The shape of each is compared
-- with that of the first when the array is copied.  Comparing them all before
-- the copy would compute all the arrays, because their fields are strict, and
-- keep them in memory.  If an outer dimension is empty, there is no array to
-- take the inner shape from.  The errors name the given operation, which calls
-- this.
{-# INLINE ravelOuter #-}
ravelOuter :: (HasCallStack, Vector v, VecElem v a) =>
              String -> ShapeL -> [Array v a] -> Array v a
ravelOuter name osh [] = error $ name ++ ": empty outer dimension " ++ show osh
ravelOuter name osh as@(a : _) = ravelOuterOf name osh (shapeL a) id as

-- INLINE: F1, directly fusing: it consumes its list once, by a map, which
-- fold/build fuses with a producer's build where it is inlined.
--
-- 'ravelOuter' given the shape that every array must have and a function from
-- each element of the list to its array.  'ravel' gets the shape without taking
-- the head of the list, so that the list fuses with the copy.  The function is
-- applied here, because mapping ravelWith's unA over the list from toList left
-- that list built.  That cost ravel 144 bytes a call at [3, 3] and 45 to 50 a
-- subarray at [400, 500], on GHC HEAD 10.1.20261019 (2026-10-23), and 200 and
-- 56 with -fspec-constr (2026-10-24).
{-# INLINE ravelOuterOf #-}
ravelOuterOf :: (HasCallStack, Vector v, VecElem v a) =>
                String -> ShapeL -> ShapeL -> (b -> Array v a) -> [b]
                -> Array v a
ravelOuterOf name osh sh w as
  | badShape sh' = error $ name ++ ": bad shape " ++ show sh'
  -- The vector instances raise the error of an array of another shape as they
  -- build the vector, and the list instance when the vector's length is forced.
  -- fromVector is not used, because its shape test repeats the guard's and its
  -- size test cannot fail: the sizes of the views sum to the given size.  With
  -- it and product, each of which walks the shape, on GHC HEAD 10.1.20261120
  -- (2026-12-16) the specialisation benchmark's Dynamic and Ranked ravel,
  -- rerank and rerank2 of [3, 3] arrays ran 49 to 209 more instructions a call.
  | otherwise = let !m = product sh
                    v = vUnsafeConcatViewsN l $ map (vec m) as
                in  vLength v `seq` A sh' (T st 0 v)
  where sh' = osh ++ sh
        (l, st) = sizeStridesT sh'
        vec m x = case w x of
          A s t | s == sh -> (m, sh, t)
                | otherwise ->
                    error $ name ++ ": non-conforming inner dimensions: "
                      ++ show [sh, s]

-- | Apply a two-argument function to the subarrays /n/ levels down and make
-- the results into an array with the same /n/ outermost dimensions.
-- The /n/ must be from 0 to the rank of each array, none of those /n/
-- dimensions may be empty, and the function's results must have the same shape.
-- Fails if the arrays differ in those /n/ outermost dimensions.
-- O(n) time.
-- If the /n/ outermost dimensions all have size 1, the result is a view of the
-- function's result and shares its vector; 'force' copies it out.
{-# INLINE rerank2 #-}
rerank2 :: forall v a b c . (HasCallStack, Vector v, VecElem v c) =>
           Int -> (Array v a -> Array v b -> Array v c) -> Array v a -> Array v b -> Array v c
rerank2 n f (A sha ta) (A shb tb) | n < 0 || n > length sha || n > length shb =
                                    error $ "rerank2: rank exceeded "
                                      ++ show (n, sha, shb)
                                  | osh /= osh' =
                                    error $ "rerank2: shape mismatch "
                                      ++ show (osh, osh')
                                  | all (== 1) osh,
                                    !sa <- oneSubArrayT (length osh) ta,
                                    !sb <- oneSubArrayT (length osh) tb =
                                    -- one subarray each: a view of f's result
                                    case f (A isha sa) (A ishb sb) of
                                      A rsh rt -> A (osh ++ rsh)
                                        (insertUnitsT 0 (length osh) rt)
                                  | otherwise =
  ravelOuter "rerank2" osh $
  zipWith (\ a b -> f (A isha a) (A ishb b))
          (subArraysT osh ta)
          (subArraysT osh tb)
  where (osh, isha) = splitAt n sha
        (osh', ishb) = splitAt n shb

-- | Reverse the given dimensions, with the outermost being dimension 0.
-- Fails if one is not a dimension of the array or is given twice.
-- O(1) time.
{-# INLINE rev #-}
rev :: (HasCallStack) => [Int] -> Array v a -> Array v a
rev rs (A sh t) | all (\ r -> r >= 0 && r < n) rs, allDistinct rs =
                    A sh (reverseT rs sh t)
                | otherwise =
                    error $ "rev: bad reverse dimension " ++ show (rs, sh)
  -- The bang keeps n out of the heap.  Lazy, it is a thunk that every call
  -- allocates and every index enters, which took 40 bytes and up to 54
  -- instructions a call on GHC HEAD (2026-12-15).
  where !n = length sh

-- | Reduce all elements of an array into a rank 0 array.
-- The element of @reduce f z a@ is @foldl' f z (toList a)@.  Forcing the result
-- evaluates this strict left fold, so it fails if @f@ fails.
-- To reduce parts use 'rerank' and 'transpose' together with 'reduce'.
-- O(n) time.
{-# INLINE reduce #-}
reduce :: (Vector v, VecElem v a) =>
          (a -> a -> a) -> a -> Array v a -> Array v a
reduce f z (A sh t) = A [] $ reduceT sh f z t

-- | Right fold across all elements of an array.
{-# INLINE foldrA #-}
foldrA :: (Vector v, VecElem v a) => (a -> b -> b) -> b -> Array v a -> b
foldrA f z (A sh t) = foldrT sh f z t

-- | Constrained version of 'traverse' for 'Array's.
{-# INLINE traverseA #-}
traverseA
  :: (Vector v, VecElem v a, VecElem v b, Applicative f)
  => (a -> f b) -> Array v a -> f (Array v b)
traverseA f (A sh t) = A sh <$> traverseT sh f t

-- | Check if all elements of the array are equal.
{-# INLINE allSameA #-}
allSameA :: (Vector v, VecElem v a, Eq a) => Array v a -> Bool
allSameA (A sh t) = allSameT sh t

instance (Vector v, VecElem v a, Arbitrary a) => Arbitrary (Array v a) where
  {-# INLINABLE arbitrary #-}
  arbitrary = do
    r <- choose (0, 5)  -- Don't generate huge ranks
    ss <- arbitraryShape r
    fromList ss <$> vector (product ss)

-- | Sum of all elements.
{-# INLINABLE sumA #-}
sumA :: (Vector v, VecElem v a, Num a) => Array v a -> a
sumA (A sh t) = sumT sh t

-- | Product of all elements.
{-# INLINE productA #-}
productA :: (Vector v, VecElem v a, Num a) => Array v a -> a
productA (A sh t) = productT sh t

-- | Maximum of all elements.
-- The layout of the array decides which of several equal elements, such as
-- @0.0@ and @-0.0@, is returned, and which pairs of elements are compared.  An
-- element may be compared with itself.
-- Fails if the array is empty.
{-# INLINE maximumA #-}
maximumA :: (HasCallStack, Vector v, VecElem v a, Ord a) => Array v a -> a
maximumA a@(A sh t) | size a > 0 = maximumT sh t
                    | otherwise  = error $ "maximumA: empty array " ++ show sh

-- | Minimum of all elements.
-- The layout of the array decides which of several equal elements, such as
-- @0.0@ and @-0.0@, is returned, and which pairs of elements are compared.  An
-- element may be compared with itself.
-- Fails if the array is empty.
{-# INLINE minimumA #-}
minimumA :: (HasCallStack, Vector v, VecElem v a, Ord a) => Array v a -> a
minimumA a@(A sh t) | size a > 0 = minimumT sh t
                    | otherwise  = error $ "minimumA: empty array " ++ show sh

-- | Test if the predicate holds for any element.
-- The elements are tested in no particular order, so if the predicate fails on
-- one of them, the layout of the array decides whether @anyA@ fails.
{-# INLINE anyA #-}
anyA :: (Vector v, VecElem v a) => (a -> Bool) -> Array v a -> Bool
anyA p (A sh t) = anyT sh p t

-- | Test if the predicate holds for all elements.
-- The elements are tested in no particular order, so if the predicate fails on
-- one of them, the layout of the array decides whether @allA@ fails.
{-# INLINE allA #-}
allA :: (Vector v, VecElem v a) => (a -> Bool) -> Array v a -> Bool
allA p (A sh t) = allT sh p t

-- | Put the dimensions of the argument into the specified dimensions,
-- and just replicate the data along all other dimensions.
-- The list of dimension indices must have the same rank as the argument array
-- and it must be strictly ascending.
-- Fails if an index is not a dimension of the result or if the dimensions of
-- the argument differ from those of the result at these indices.
{-# INLINE broadcast #-}
broadcast :: HasCallStack =>
             [Int] -> ShapeL -> Array v a -> Array v a
broadcast ds sh (A ash t) | any (\ d -> d < 0 || d >= r) ds =
                              error $ "broadcast: bad dimension index "
                                ++ show (ash, ds, sh)
                          | not (strictlyAscending ds) =
                              error $ "broadcast: unordered dimensions "
                                ++ show (ash, ds, sh)
                          | badShape sh =
                              error $ "broadcast: bad shape " ++ show sh
                          | permute ds sh /= ash =
                              error $ "broadcast: shape mismatch "
                                ++ show (ash, ds, sh)
                          | otherwise =
                              A sh $ broadcastT [ i `notElem` ds
                                                | i <- [0 .. r - 1] ] t
  where r = length sh

-- INLINE: because of the measurement in the module's header, not for fusion:
-- null and updateT both use its list, so it fuses with no producer, except a
-- list written out in the call.
-- | Update the array at the specified indices to the associated value.
-- Fails if an index is out of bounds or does not have the array's rank.  With
-- no updates, the result is the array itself and shares its vector; 'force'
-- copies it out.
{-# INLINE update #-}
update :: (HasCallStack, Vector v, VecElem v a) =>
          Array v a -> [([Int], a)] -> Array v a
update a@(A sh t) us | null us = a  -- no update: the array itself
                     | otherwise = A sh $ updateT sh t (checkedUpdatesT sh us)

-- The updates, with each index checked against the shape when 'updateT' reaches
-- it.  A 'foldr' under 'build', so that the check fuses with updateT's map
-- and with a list that the caller writes out.  GHC can then check a constant
-- index against a shape it knows once, instead of at every call.  The list is
-- walked once and never kept whole in memory.  'bad' collects the indices out
-- of bounds, last first, for the error at the end of the list, which names them
-- all.  An update after a bad one is still written, to a vector that the error
-- drops.  The error names update, because the update of each generic module
-- calls this.
{-# INLINE checkedUpdatesT #-}
checkedUpdatesT :: HasCallStack => ShapeL -> [([Int], a)] -> [([Int], a)]
checkedUpdatesT sh us = build $ \ cons nil ->
  let step u@(is, _) k = \ bad -> if ok is then u `cons` k bad else k (is : bad)
      end bad | null bad = nil
              | otherwise = error $ "update: index out of bounds: "
                                    ++ show (reverse bad, sh)
  in  foldr step end us []
  where ok = inBounds sh
        inBounds (s : ss) (i : is) = 0 <= i && i < s && inBounds ss is
        inBounds ss is = null ss && null is

-- | Generate an array with a function that computes the value for each index.
{-# INLINE generate #-}
generate :: (HasCallStack, Vector v, VecElem v a) =>
            ShapeL -> ([Int] -> a) -> Array v a
generate sh | badShape sh = error $ "generate: bad shape " ++ show sh
            | otherwise = A sh . generateT sh

-- | Iterate a function n times.
-- Fails if n is negative.
{-# INLINE iterateN #-}
iterateN :: forall v a .
            (HasCallStack, Vector v, VecElem v a) =>
            Int -> (a -> a) -> a -> Array v a
iterateN n f | n < 0 = error $ "iterateN: negative size " ++ show n
             | otherwise = A [n] . iterateNT n f

-- | Generate a vector from 0 to n-1.
-- Each element is evaluated to weak head normal form as it is stored.
-- Fails if n is negative.
{-# INLINE iota #-}
iota :: forall v a .
        (HasCallStack, Vector v, VecElem v a, Num a) =>
        Int -> Array v a
iota n | n < 0 = error $ "iota: negative size " ++ show n
       | otherwise = A [n] $ iotaT n

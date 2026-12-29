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
-- arbitrary and sumA: on GHC HEAD 10.1.20260918 (2026-10-15), the generic
-- modules' functions INLINABLE, as their types give them, cost the
-- specialisation benchmark up to 1160 bytes a call (append), 472 (transpose)
-- and 456 (iota), and their view operations, whose types carry no class,
-- without a pragma up to 136 (broadcast), 96 (slice) and 88 (stride).  Under
-- it, rev allocates 32 bytes a call more forced at the small and empty sizes
-- and 8 fewer summed: inlined into a client, rev gets a local worker there,
-- which returns the strides, offset and vector untagged, and GHC builds the
-- strict-field T over them as a thunk, which it forces at once.  Those it
-- leaves out keep the pragma their types give them; sumA is INLINABLE for the
-- reason at Data.Array.Internal.Dynamic's sumA.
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

-- compare alone is defined, so that the other methods are the class's
-- defaults, as in the instances of the arrays that wrap these, and agree with
-- theirs where elements cannot be ordered: since base 4.18 the default < is
-- not (y <= x), True of [NaN] and [1], where compare x y == LT is False.
instance (Vector v, Ord a, VecElem v a) => Ord (Array v a) where
  -- INLINABLE: with compare INLINE, a client calls the default <=
  -- unspecialised (GHC HEAD 10.1.20261120, 2026-12-20), and < of two
  -- [400, 500] views of Doubles allocated 832 bytes an element at Storable,
  -- 208 at Unboxed and 144 boxed (GHC HEAD 10.1.20260918, 2026-10-12).  On the
  -- latter GHC (2026-10-19), INLINABLE cut the time to build the tests and the
  -- specialisation benchmark by 25%, kept every allocation figure of the
  -- benchmark, raised its times by at most 2.9% at [3, 3] and cut them by up
  -- to 13.6% at [400, 500], except those of boxed min and max of strided
  -- [400, 500] views summed, raised by 21% in the benchmark's own summing loop
  -- (https://gitlab.haskell.org/ghc/ghc/-/work_items/25349).
  {-# INLINABLE compare #-}
  -- noinline id s, a call before the walk of the elements, as base's compare
  -- of the shapes was one: with compareShapesT and no call, the element loop
  -- of the walk reloaded its bound from the stack at every element, and
  -- compare of the [400, 500] views runs, window and bcastmid ran 10.0% more
  -- instructions at Storable elements and 6.3% more at Unboxed ones on GHC
  -- HEAD 10.1.20261120 (2026-12-21), though not with -fregs-graph.
  (A s v) `compare` (A s' v') =
    compareShapesT s s' <> compareT (noinline id s) v v'

instance (Vector v, Pretty a, VecElem v a) => Pretty (Array v a) where
  {-# INLINE pPrintPrec #-}
  pPrintPrec l p (A sh t) = ppT l p sh t

-- | rnf evaluates the array's fields, the vector by the vector's own rnf: at
-- Data.Vector every element, those outside the view included, where the boxed
-- modules' rnf evaluates the elements of the view alone.
instance (NFData (v a)) => NFData (Array v a) where
  -- INLINE, the argument left of the equals sign, and T's fields forced here
  -- rather than by T's generic rnf, so that a saturated call, as an Either's
  -- rnf makes, inlines it: under INLINABLE, forwarding to T's rnf, on GHC HEAD
  -- 10.1.20261120 (2026-12-16), Dynamic and Ranked convertE.g, forced, ran 6 to
  -- 7 instructions a call more and convert.g 3 to 8 more.  The cost: boxed
  -- max.g and min.g at [3, 3] run 41 more, their pair's rnf calling a worker
  -- over both arrays' fields.
  {-# INLINE rnf #-}
  rnf (A sh (T ss o v)) = rnf sh `seq` rnf ss `seq` rnf o `seq` rnf v

-- Point-free, as are the point-free definitions below: naming their arguments
-- changed no byte of the specialisation benchmark, its calls saturated, and no
-- instruction count past 0.5%, on GHC HEAD 10.1.20260918, 2026-10-15.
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
-- HasCallStack, here and in the other array modules, goes on exactly the
-- functions that check an argument, calling error when it is bad, as
-- fromList does, and on the functions of the same name that pass their
-- arguments on to one, as the wrappers in the other modules do, so that the
-- error shows the line the operation was called from.  A contract check,
-- whose error says "violated contract", adds none, nor does an assert, both
-- guarding against a bug in the library or in code that calls
-- Data.Array.Internal directly, and class methods take none, as a stack on one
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
-- Where the elements already lie in that order in one part of the vector,
-- the result keeps that part without copying it, and so keeps the whole
-- vector alive; 'force' copies them out.
-- This is semantically an identity function, but can have big performance
-- implications.
-- O(n) or O(1) time.
{-# INLINE normalize #-}
normalize :: (Vector v, VecElem v a) => Array v a -> Array v a
normalize (A sh t) = A sh $ normalizeT sh t

-- | Copy the elements of the array into a vector of their own, in the
-- linearization order, sharing no storage with another array.  At the list
-- instance, whose 'vForce' is the identity, a whole list is not copied, and
-- a lazy result keeps alive what its unevaluated parts refer to.  This is
-- especially useful for a view of a large array, such as @'index' a 0@, which
-- keeps the whole vector of @a@ alive, the elements it does not show included:
-- forcing it copies just its own elements and allows the large vector to be
-- garbage collected, if nothing else refers to it.
-- O(n) time.
{-# INLINE force #-}
force :: (Vector v, VecElem v a) => Array v a -> Array v a
force (A sh t) = A sh $
  -- 'forceT' with the strides forced before the fill, as its comment says.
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
-- With no padding, the result is the array itself, sharing its vector; 'force'
-- copies it out.
{-# INLINE pad #-}
pad :: forall v a . (HasCallStack, Vector v, VecElem v a) =>
       [(Int, Int)] -> a -> Array v a -> Array v a
pad aps v a@(A ash at) | length aps > length ash =
                           error $ "pad: rank mismatch " ++ show (aps, ash)
                       -- No padding: the array itself.  Before the checks
                       -- below, none of which a padding of zeros can fail.
                       | all (== (0, 0)) aps = a
                       | any (\ (l, h) -> l < 0 || h < 0) aps =
                           error $ "pad: negative padding " ++ show aps
                       | or (zipWith (\ (l, h) s -> sumOverflows [l, s, h])
                                     aps ash) =
                           error $ "pad: padding past maxBound "
                             ++ show (aps, ash)
                       | badShape sh = error $ "pad: bad shape " ++ show sh
                       -- Built past the checks, not bound above them: see natT.
                       | otherwise = A sh (padCopyT v aps sh ash at)
  where sh = zipWithLong2 (\ (l, h) s -> l + s + h) aps ash

-- | Do an arbitrary array transposition.
-- Fails if the transposition argument is not a permutation of the numbers
-- [0..l-1] for an l no greater than the rank of the array, whose l outermost
-- dimensions it permutes.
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
-- Where one array's outer extent is 0, the result is the other itself, sharing
-- its vector; 'force' copies it out.
{-# INLINE append #-}
append :: (HasCallStack, Vector v, VecElem v a) => Array v a -> Array v a -> Array v a
append a@(A (sa:sh) ta) b@(A (sb:sh') tb)
  | sh == sh', sa == 0 = b  -- nothing to append to: the other array itself
  | sh == sh', sb == 0 = a
  -- An outer extent summing past maxBound is negative, which badShape sees.
  -- The sum forced here, past the empty cases: lazy, it was a thunk in the
  -- shape, 32 bytes a call at [3, 3]; banged in a where clause, it was forced
  -- before the empty cases too, which ran up to 9 instructions a call more, on
  -- GHC HEAD 10.1.20261019 (2026-10-23).
  | sh == sh', !sab <- sa + sb, let rsh = sab : sh, not (badShape rsh)
  , (l, st@(m : _)) <- sizeStridesT rsh =  -- m: the size of an inner array
    A rsh $ T st 0 $
      vUnsafeConcatViewsN l [(sa * m, sa:sh, ta), (sb * m, sb:sh', tb)]
append a b = error $ "append: bad shape " ++ show (shapeL a, shapeL b)

-- INLINE: by the measurement in the module's header, not for fusion: its list
-- goes to its checks and to the concatenation, so it fuses with no producer.
-- | Concatenate a number of arrays into a single array.
-- Fails if the list is empty, an array has rank 0 or any but the outer
-- dimensions differ.
-- O(n) time.
-- Of one array, the result is that array itself, sharing its vector; 'force'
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
-- Of one array, the result is a view of it, sharing its vector; 'force' copies
-- it out.
{-# INLINE ravel #-}
ravel :: (HasCallStack, Vector v, Vector v', VecElem v a, VecElem v' (Array v a)) =>
         Array v' (Array v a) -> Array v a
ravel = ravelWith id

-- 'ravel' with a function applied to each element of the outer array, which
-- the boxed, Storable and Unboxed modules give their unA, so that their ravel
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

-- 'unravel' with a function applied to each subarray, which the boxed,
-- Storable and Unboxed modules give their constructor, so that their unravel
-- builds one vector, each subarray a view of the array's vector stored as it
-- is made.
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
-- The window list is checked before the shape is built, so that the shape a
-- message shows holds no error of its own; a window of 0 over an extent of
-- maxBound makes one past it, which the message shows as an Integer.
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

-- The shape is forced here, not checked with 'badShape' as window's is:
-- its extents, each s / t rounded up, never pass the array's.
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

-- INLINE: on GHC HEAD 10.1.20261019 (2026-10-22), INLINABLE, it ran the
-- specialisation benchmark's Shaped rotate of small and empty arrays and of
-- broadcast views in up to 2.5 times the instructions, and Dynamic's and
-- Ranked's small and empty ones in up to 1.15 times, about 1.04 in the median;
-- INLINE adds 1.6% to the Core of the library and the benchmark, and 1.7% to
-- the test suite's, 5% to RankedGTest's.
-- | Rotate the array k times along the d'th dimension.
-- E.g., if the array shape is @[2, 3, 2]@, d is 1, and k is 4,
-- the resulting shape will be @[2, 4, 3, 2]@.
-- Fails if d is not a dimension of the array or k is negative, and may fail
-- if the result has more than half of 'maxBound' elements.
-- With k = 1, or along a dimension the array broadcasts, the result is a view
-- of the array, sharing its vector; 'force' copies it out.
{-# INLINE rotate #-}
rotate :: (HasCallStack, Vector v, VecElem v a) => Int -> Int -> Array v a -> Array v a
rotate d k a@(A sh at@T{values = v})
  | d < 0 || d >= rank a =
      error $ "rotate: dimension out of range " ++ show (d, sh)
  | badShape sh' = error $ "rotate: bad shape " ++ show sh'
  | 0 `elem` sh' = A sh' $ emptyT sh'  -- no elements
  | k == 1 = A sh' (insertUnitsT d 1 at)  -- one rotation: a view of the array
  -- Along a dimension of stride 0 every rotation equals the array, so the
  -- result is a view, as with k = 1: copied, rotate 0 2 of a scalar broadcast
  -- to 200000 Doubles ran about 3000 times the instructions of the view, on GHC
  -- HEAD 10.1.20261019 (2026-10-22).
  | 0 : _ <- drop d (strides at) = A sh' (insertUnitsT d 1 at)
  | tooMany = error $ "rotate: count too large " ++ show (d, k, sh)
  -- Each rotation as two slices of its subarray, every subarray's rotations
  -- the last first, all copied once into the result.  Stretched into windows
  -- that rerank ravelled, a subarray's elements were copied three times along
  -- any dimension but the first: rotate 1 2 of [400, 500] Doubles allocated 61
  -- bytes an element against the result's 16, and ran 11.1 to 11.6 instructions
  -- an element at Storable and Unboxed elements, on GHC HEAD 10.1.20261019
  -- (2026-10-21).
  -- m forced first: in Shaped, its shape a constant, m is one too, and slices
  -- took it apart at every slice, rotate 1 2 of [400, 500] Doubles running up
  -- to 6% more instructions on GHC HEAD 10.1.20261019 (2026-10-23).
  | otherwise = m `seq` A sh' (fromVectorT sh' $ vUnsafeConcatN (product sh') $
      slices (product sh - n) 0 [])
 where
  -- One split shared by sh', h and m: with take d sh and drop d sh apart, the
  -- call built a thunk of drop d sh and k's cons before checking sh', and
  -- rotate 0 2 of an empty array allocated 32 bytes a call more on GHC HEAD
  -- 10.1.20261019 (2026-10-22).
  (osh, ish) = splitAt d sh
  sh' = osh ++ k : ish
  h = case ish of
        e : _ -> e
        [] -> error "rotate: violated contract: d past the rank"
  m = product (drop 1 ish)
  n = h * m
  -- noinline, a workaround for an unidentified issue, so that the copying
  -- path's case on the vector stays in that path.  Without it the worker's
  -- head bound the vector's fields and kept them across the rank check's call
  -- on every path: rotate of an empty array, and rotate with k = 1, ran 8
  -- instructions a call more on GHC HEAD 10.1.20261019 (2026-10-22), and rotate
  -- copying [3, 3] Doubles allocated 24 bytes a call more and ran 30 to 75
  -- instructions more.  It is applied to v, the vector the argument's pattern
  -- binds: applied to values at, it left the copying path building the T again
  -- to select the vector from it, 32 bytes a call.
  w = toVectorT sh (at { values = noinline v })
  -- The limit the documentation gives, fewer than twice the k * n elements of
  -- a subarray's rotations, so past maxBound only where those pass half of it:
  -- the size of the copies of a subarray the rotations were once windows into,
  -- kept so that rotate fails where it did.  Those copies number
  -- (k + (k + h - 2) `quot` h) * n, tested without overflow: at the guard
  -- k >= 2 and h, n >= 1, so (k + h - 2) `quot` h is (k - 2) `quot` h + 1.
  tooMany = let q = (k - 2) `quot` h
            in  k > maxBound - 1 - q || k + 1 + q > maxBound `quot` n
  -- Onto acc, the slices of subarray b's rotations from the last down to r,
  -- and before them those of every subarray before b: the list built from its
  -- end, each slice forced as it is consed, and a rotation's second slice left
  -- out where it is empty, the first never being so.  Built lazily by a list
  -- comprehension, the list cost about 110 to 140 bytes a slice more, and
  -- rotate 1 2 of [3, 3] Doubles 984 to 1240 bytes a call more, on GHC HEAD
  -- 10.1.20261019 (2026-10-22); there, a slice left a thunk cost rotate 1 2 of
  -- [400, 3] Doubles 23 to 30% more.  With -fspec-constr too: on 2026-10-24
  -- the comprehension cost rotate 1 2 of [3, 3] Doubles 992 to 1080 bytes
  -- a call more and 13 to 43% more instructions, as at -O1.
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
-- may be empty, and the function's results must all have one shape.
-- O(n) time.
-- Over one outer index, the result is a view of the function's result,
-- sharing its vector; 'force' copies it out.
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

-- The caller computes the arrays, one for each index of @osh@, and each one's
-- shape is checked against the first's as it is copied, not all before the
-- copy, which, the fields of an array being strict, would compute every array
-- and hold them all.  Over an empty outer dimension there is none to take the
-- inner shape from.  The errors name the operation given first, which calls it.
{-# INLINE ravelOuter #-}
ravelOuter :: (HasCallStack, Vector v, VecElem v a) =>
              String -> ShapeL -> [Array v a] -> Array v a
ravelOuter name osh [] = error $ name ++ ": empty outer dimension " ++ show osh
ravelOuter name osh as@(a : _) = ravelOuterOf name osh (shapeL a) id as

-- INLINE: F1, directly fusing: it consumes its list once, by a map, which
-- fold/build fuses with a producer's build where it is inlined.
--
-- 'ravelOuter' given the shape every array must have, which 'ravel' reads off
-- its first array without taking the list's head, so that the list fuses with
-- the copy, and a function from each element of the list to its array, applied
-- here rather than mapped over the list: ravelWith's unA mapped over toList's
-- list left the list built and cost ravel 144 bytes a call at [3, 3], and at
-- [400, 500] 45 to 50 a subarray, on GHC HEAD 10.1.20261019 (2026-10-23).
-- With -fspec-constr too: on 2026-10-24 it cost 200 bytes a call at [3, 3]
-- and 56 a subarray at [400, 500], as at -O1.
{-# INLINE ravelOuterOf #-}
ravelOuterOf :: (HasCallStack, Vector v, VecElem v a) =>
                String -> ShapeL -> ShapeL -> (b -> Array v a) -> [b]
                -> Array v a
ravelOuterOf name osh sh w as
  | badShape sh' = error $ name ++ ": bad shape " ++ show sh'
  -- The vector's length forced raises, at the list instance, the error of an
  -- array of another shape, which the vector instances raise as the vector
  -- is built.  Not by fromVector: its shape test repeats the guard's, its
  -- size test cannot fail, the views' sizes summing to the size given, and
  -- with it and product, a walk of the shape each, on GHC HEAD 10.1.20261120
  -- (2026-12-16) the specialisation benchmark's Dynamic and Ranked ravel,
  -- rerank and rerank2 of [3, 3] arrays ran 49 to 209 instructions a call more.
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
-- dimensions may be empty, and the function's results must all have one shape.
-- Fails if the arrays differ in those /n/ outermost dimensions.
-- O(n) time.
-- Over one outer index, the result is a view of the function's result,
-- sharing its vector; 'force' copies it out.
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
-- Fails if a given dimension is not one of the array's, or is given twice.
-- O(1) time.
{-# INLINE rev #-}
rev :: (HasCallStack) => [Int] -> Array v a -> Array v a
rev rs (A sh t) | all (\ r -> r >= 0 && r < n) rs, allDistinct rs =
                    A sh (reverseT rs sh t)
                | otherwise =
                    error $ "rev: bad reverse dimension " ++ show (rs, sh)
  -- The bang keeps n out of the heap: lazy, it is a thunk allocated at every
  -- call and entered at every index, 40 bytes and up to 54 instructions
  -- a call on GHC HEAD (2026-12-15).
  where !n = length sh

-- | Reduce all elements of an array into a rank 0 array.
-- The element of @reduce f z a@ is @foldl' f z (toList a)@, a strict left fold,
-- which forcing the result evaluates, so that it fails if @f@ fails.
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
-- Of elements that compare equal, as @0.0@ and @-0.0@ do, the one returned
-- depends on the array's layout, and so does which pairs of elements it
-- compares, an element with itself among them.
-- Fails if the array is empty.
{-# INLINE maximumA #-}
maximumA :: (HasCallStack, Vector v, VecElem v a, Ord a) => Array v a -> a
maximumA a@(A sh t) | size a > 0 = maximumT sh t
                    | otherwise  = error $ "maximumA: empty array " ++ show sh

-- | Minimum of all elements.
-- Of elements that compare equal, as @0.0@ and @-0.0@ do, the one returned
-- depends on the array's layout, and so does which pairs of elements it
-- compares, an element with itself among them.
-- Fails if the array is empty.
{-# INLINE minimumA #-}
minimumA :: (HasCallStack, Vector v, VecElem v a, Ord a) => Array v a -> a
minimumA a@(A sh t) | size a > 0 = minimumT sh t
                    | otherwise  = error $ "minimumA: empty array " ++ show sh

-- | Test if the predicate holds for any element.
-- The elements are tested in no particular order, so where the predicate fails
-- on one of them, whether @anyA@ fails depends on the array's layout.
{-# INLINE anyA #-}
anyA :: (Vector v, VecElem v a) => (a -> Bool) -> Array v a -> Bool
anyA p (A sh t) = anyT sh p t

-- | Test if the predicate holds for all elements.
-- The elements are tested in no particular order, so where the predicate fails
-- on one of them, whether @allA@ fails depends on the array's layout.
{-# INLINE allA #-}
allA :: (Vector v, VecElem v a) => (a -> Bool) -> Array v a -> Bool
allA p (A sh t) = allT sh p t

-- | Put the dimensions of the argument into the specified dimensions,
-- and just replicate the data along all other dimensions.
-- The list of dimension indices must have the same rank as the argument array
-- and it must be strictly ascending.
-- Fails if an index is not a dimension of the result or the argument's
-- dimensions differ from the result's at those indices.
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

-- INLINE: by the measurement in the module's header, not for fusion: its list
-- goes to null and, checked as it is taken, to updateT, so it fuses with no
-- producer but a list written out in the call.
-- | Update the array at the specified indices to the associated value.
-- Fails if an index is out of bounds or not of the array's rank.
-- With no updates, the result is the array itself, sharing its vector; 'force'
-- copies it out.
{-# INLINE update #-}
update :: (HasCallStack, Vector v, VecElem v a) =>
          Array v a -> [([Int], a)] -> Array v a
update a@(A sh t) us | null us = a  -- no update: the array itself
                     | otherwise = A sh $ updateT sh t (checkedUpdatesT sh us)

-- The updates, each index checked against the shape as 'updateT' takes it,
-- by a 'foldr' under 'build', so that the check fuses with updateT's map and
-- with a list that the caller writes out: GHC can then check a constant index
-- against a shape it knows once, and not at every call.  The list is walked
-- once, neither copied nor held whole.  'bad' gathers the indices out
-- of bounds, the last first, for the error at the list's end, which names
-- them all; an update after a bad one is still written, to a vector that
-- the error drops.  The error is update's: each generic module's update calls
-- this.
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

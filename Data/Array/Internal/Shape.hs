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
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE FunctionalDependencies #-}
{-# LANGUAGE GADTs #-}
{-# LANGUAGE NoStarIsType #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeApplications #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeOperators #-}
{-# LANGUAGE UndecidableInstances #-}
module Data.Array.Internal.Shape(module Data.Array.Internal.Shape) where
import Data.Proxy
import GHC.Stack (HasCallStack)
import GHC.TypeLits
import Type.Reflection

import Data.Array.Internal (valueOf)

type DivRoundUp  n m = Div (n+m-1) m

-----------------
-- Type level properties.

-- | Compute the rank, i.e., length of a type level shape.
type family Rank (s :: [Nat]) :: Nat where
  Rank '[] = 0
  Rank (n : ns) = 1 + Rank ns

-- | Compute the size, i.e., total number of elements of a type level shape.
type Size (s :: [Nat]) = Size' 1 s
type family Size' (a :: Nat) (s :: [Nat]) :: Nat where
  Size' a '[] = a
  Size' a (n : ns) = Size' (a * n) ns
-- Using an accumulating parameter generates fewer constraints.

----------------------------------
-- Type level shape operations

type family (++) (xs :: [Nat]) (ys :: [Nat]) :: [Nat] where
  (++) '[] ys = ys
  (++) (x ': xs) ys = x ': (xs ++ ys)

type family Take (n :: Nat) (xs :: [Nat]) :: [Nat] where
    Take 0 xs = '[]
    Take n (x ': xs) = x ': Take (n-1) xs

type family Drop (n :: Nat) (xs :: [Nat]) :: [Nat] where
    Drop 0 xs = xs
    Drop n (x ': xs) = Drop (n-1) xs

type family Last (xs :: [Nat]) where
  Last '[x] = x
  Last (x ': xs) = Last xs

type family Init (xs :: [Nat]) where
  Init '[x] = '[]
  Init (x ': xs) = x ': Init xs

-----------------

class ValidStretch (from :: [Nat]) (to :: [Nat]) where
  stretching :: Proxy from -> Proxy to -> [Bool]
instance ValidStretch '[] '[] where
  {-# INLINE stretching #-}
  stretching _ _ = []
instance (BoolVal (Stretch s m), ValidStretch ss ms) => ValidStretch (s ': ss) (m ': ms) where
  {-# INLINABLE stretching #-}
  stretching _ _ = boolVal (Proxy :: Proxy (Stretch s m)) :
    stretching (Proxy :: Proxy ss) (Proxy :: Proxy ms)
type family Stretch (s::Nat) (m::Nat) :: Bool where
  Stretch 1 m = 'True
  Stretch m m = 'False
  Stretch s m = TypeError ('Text "Cannot stretch " ':<>: 'ShowType s ':<>: 'Text " to " ':<>: 'ShowType m)

class BoolVal (b :: Bool) where
  boolVal :: Proxy b -> Bool
instance BoolVal 'False where
  {-# INLINE boolVal #-}
  boolVal _ = False
instance BoolVal 'True where
  {-# INLINE boolVal #-}
  boolVal _ = True

-----------------

class Padded (ps :: [(Nat, Nat)]) (sh :: [Nat]) (sh' :: [Nat]) | ps sh -> sh' where
  padded :: Proxy ps -> Proxy sh -> [(Int, Int)]
  -- | Whether every padding is (0, 0).  A method that the instances unroll, so
  -- that GHC decides it if ps is known.  It cannot decide 'all' over the list
  -- of 'padded', which is a loop.
  unpadded :: Proxy ps -> Proxy sh -> Bool
instance Padded '[] sh sh where
  {-# INLINE padded #-}
  padded _ _ = []
  {-# INLINE unpadded #-}
  unpadded _ _ = True
instance (KnownNat l, KnownNat h, (l+s+h) ~ s', Padded ps sh sh') =>
         Padded ('(l,h) ': ps) (s ': sh) (s' ': sh') where
  {-# INLINE padded #-}
  padded _ _ =
    (natT @l, natT @h) : padded (Proxy :: Proxy ps) (Proxy :: Proxy sh)
  {-# INLINE unpadded #-}
  unpadded _ _ = natT @l == 0 && natT @h == 0
                 && unpadded (Proxy :: Proxy ps) (Proxy :: Proxy sh)

-----------------

class Permutation (is :: [Nat])
instance (AllElem is (Count 0 is), AllElem (Count 0 is) is) => Permutation is

type family Count (i :: Nat) (xs :: [Nat]) :: [Nat] where
  Count i '[] = '[]
  Count i (x ': xs) = i ': Count (i+1) xs

class AllElem (is :: [Nat]) (ns :: [Nat])
instance AllElem '[] ns
instance (Elem i ns, AllElem is ns) => AllElem (i ': is) ns
class Elem (i :: Nat) (ns :: [Nat])
instance (Elem' (CmpNat i n) i ns) => Elem i (n : ns)
class Elem' (e :: Ordering) (i :: Nat) (ns :: [Nat])
instance Elem' 'EQ i ns
instance (Elem i ns) => Elem' 'LT i ns
instance (Elem i ns) => Elem' 'GT i ns

type Permute (is :: [Nat]) (xs :: [Nat]) = Permute' is (Take (Rank is) xs) ++ Drop (Rank is) xs

type family Permute' (is :: [Nat]) (xs :: [Nat]) where
  Permute' '[] xs = '[]
  Permute' (i ': is) xs = Index xs i ': Permute' is xs

type family Index (xs :: [Nat]) (i :: Nat) where
  Index (x : xs) 0 = x
  Index (x : xs) i = Index xs (i-1)

class ValidDims (rs :: [Nat]) (sh :: [Nat])
instance (AllElem rs (Count 0 sh)) => ValidDims rs sh

-----------------

class Window (ws :: [Nat]) (ss :: [Nat]) (rs :: [Nat]) | ws ss -> rs
instance (Window' ws ws ss rs) => Window ws ss rs

class Window' (ows :: [Nat]) (ws :: [Nat]) (ss :: [Nat]) (rs :: [Nat]) | ows ws ss -> rs
instance ((ows ++ ss) ~ rs) => Window' ows '[] ss rs
instance (Window' ows ws ss rs, w <= s, ((s+1)-w) ~ r) => Window' ows (w ': ws) (s ': ss) (r ': rs)

-----------------

class Stride (ts :: [Nat]) (ss :: [Nat]) (rs :: [Nat]) | ts ss -> rs
instance Stride '[] ss ss
instance (Stride ts ss rs, DivRoundUp s t ~ r) => Stride (t ': ts) (s ': ss) (r ': rs)

-----------------

class Slice (ls :: [(Nat,Nat)]) (ss :: [Nat]) (rs :: [Nat]) | ls ss -> rs where
  sliceOffsets :: Proxy ls -> Proxy ss -> [Int]
instance Slice '[] ss ss where
  {-# INLINE sliceOffsets #-}
  sliceOffsets _ _ = []
instance (Slice ls ss rs, (o+n) <= s, KnownNat o) => Slice ('(o,n) ': ls) (s ': ss) (n ': rs) where
  {-# INLINE sliceOffsets #-}
  sliceOffsets _ _ =
    natT @o : sliceOffsets (Proxy :: Proxy ls) (Proxy :: Proxy ss)


-----------------
-- Shape extraction

-- | The extents and the size of a shape, as 'Int's, and the numbers of a
-- type-level list that is not a shape.  A shape fails where it is first read if
-- any inner part of it, the dimensions from some one inward, has an extent or
-- a size past 'maxBound'.  It does so even if an outer extent of 0 leaves the
-- shape no elements: @'[0, 4611686018427387904, 4]@ fails for its rows of shape
-- @'[4611686018427387904, 4]@, but @'[4611686018427387904, 4, 0]@ does not.
-- The Dynamic and Ranked operations reject only a shape with a negative extent
-- or a size past 'maxBound', so they accept the first of these.  'validShape'
-- tests whether a shape passes, and 'validP' whether the type's does.
class (Typeable s) => Shape (s :: [Nat]) where
  shapeP :: Proxy s -> [Int]
  sizeP  :: Proxy s -> Int
  -- | The numbers of the list as they are, without a check.
  natsP  :: Proxy s -> [Integer]
  -- | Whether the shape passes the check of 'shapeP'.  It does not fail.
  validP :: Proxy s -> Bool
  -- | Whether some extent is 0.  It does not fail.  A method that the instances
  -- unroll, so that GHC decides it if the shape is known.  It cannot decide
  -- 'elem' over the list of 'shapeP', which is a loop.
  emptyP :: Proxy s -> Bool

instance Shape '[] where
  {-# INLINE shapeP #-}
  shapeP _ = []
  {-# INLINE sizeP #-}
  sizeP  _ = 1
  {-# INLINE natsP #-}
  natsP  _ = []
  {-# INLINE validP #-}
  validP _ = True
  {-# INLINE emptyP #-}
  emptyP _ = False

-- INLINE: shapeP and natsP, because on GHC HEAD 10.1.20260918 (2026-10-11)
-- INLINABLE grew the specialisation benchmark's Shaped client by 4% in Core,
-- with 53 specialised copies of the Shaped arrays' rnf instead of 25, and ran
-- its Shaped rows no faster.  The methods but 'emptyP' are bound outside the
-- lambda over the proxy, so that a dictionary computes its checked shape, size
-- and validity once.
instance forall n s . (Shape s, KnownNat n) => Shape (n ': s) where
  {-# INLINE shapeP #-}
  shapeP = const sh
    where sh = sizeP (Proxy :: Proxy (n ': s))
            `seq` valueOf @n : shapeP (Proxy :: Proxy s)
  -- INLINE: compared with NOINLINE on GHC HEAD 10.1.20261019 (2026-10-25),
  -- the specialisation benchmark's Shaped operations ran up to 841 fewer
  -- instructions a call at [3, 3] and of empty arrays, among them rerank2,
  -- rotate, convert and force of rank 5 and pad of rank 3, but pad of no
  -- padding ran 27 more at Storable and Unboxed elements.  Only one path here
  -- does not fail, because the overflow test is one comparison of Integers and
  -- the failure is a call of sizeError with the inner shape's proxy.  With
  -- the message inlined, GHC ran out of simplifier ticks when it compiled the
  -- benchmark's OpsShaped.  With the test by mulOverflows, which leaves two
  -- such paths, and shapeP in sizeError's argument, it did so in the test
  -- suite's ShapedTest.
  {-# INLINE sizeP #-}
  sizeP = const sz
    where sz | n > toInteger (maxBound :: Int)
               || n * toInteger m > toInteger (maxBound :: Int) =
                 sizeError n (Proxy :: Proxy s)
             | otherwise = i * m
          n = natVal (Proxy :: Proxy n)
          i = fromInteger n :: Int
          m = sizeP (Proxy :: Proxy s)
  {-# INLINE natsP #-}
  natsP = const ns
    where ns = natVal (Proxy :: Proxy n) : natsP (Proxy :: Proxy s)
  -- sizeP's check, made only if the inner shape passes, so that the inner sizeP
  -- does not fail.
  {-# INLINABLE validP #-}
  validP = const ok
    where ok = validP (Proxy :: Proxy s) && n <= toInteger (maxBound :: Int)
               && not (mulOverflows (fromInteger n) m)
          n = natVal (Proxy :: Proxy n)
          m = sizeP (Proxy :: Proxy s)
  {-# INLINE emptyP #-}
  emptyP _ = natVal (Proxy :: Proxy n) == 0 || emptyP (Proxy :: Proxy s)

-- NOINLINE: the failure of sizeP, out of line; see sizeP's INLINE.
{-# NOINLINE sizeError #-}
sizeError :: Shape s => Integer -> Proxy s -> Int
sizeError n p = error $ "Shape: a shape ending in "
                        ++ show (n : natsP p)
                        ++ " has an extent or a size past maxBound"

-- | Whether a shape passes the check of 'shapeP': the size of every inner part
-- of it, the dimensions from some one inward, fits in an 'Int'.
validShape :: [Int] -> Bool
validShape = (>= 0) . foldr step 1
  where step _ (-1) = -1
        step n m | n < 0 || mulOverflows n m = -1
                 | otherwise = n * m

-- Whether an extent n times a size m, both not negative, is past 'maxBound'.
mulOverflows :: Int -> Int -> Bool
mulOverflows n m = m /= 0 && n > maxBound `quot` m

-- | The numbers of a type-level list that is not a shape, such as a
-- permutation, strides or dimension indices, as 'Int's.  Each fails past
-- 'maxBound'.  Unlike a shape's, their products are not checked, because they
-- mean nothing here.
{-# INLINABLE listP #-}
listP :: (Shape s) => Proxy s -> [Int]
listP p = map toInt (natsP p)
  where toInt n | n > toInteger (maxBound :: Int) =
                    error $ "Shape: a number past maxBound in "
                      ++ show (natsP p)
                | otherwise = fromInteger n

-- INLINE: on GHC HEAD 10.1.20260918 (2026-10-15), INLINABLE, which its type
-- suggests, cost Shaped iota 16 bytes a call in both of the specialisation
-- benchmark's readings.
--
-- natT, shapeP, sizeP and listP read only types, so a check made with them
-- does not need the arrays of its function.  But if the function is strict
-- in an array, GHC may force the array before the check and show the array's
-- error instead.  A guard or a seq does not prevent that, because it orders
-- nothing.  So an array that GHC may force before a check must fail with an
-- error as friendly, as every array the API makes does.  Work that could
-- fail otherwise or be expensive, such as building a result, goes in the
-- branch after the checks and not in a binding above them.  Ruled out on
-- 2026-10-11: GHC.Exts.lazy on the array, or pseq, which fix the order but
-- block simplification (see the specialisation benchmark's indexIndex row), and
-- lazy around only the error call, as too complex.
-- | A type-level number as an 'Int'.  It fails past 'maxBound'.
{-# INLINE natT #-}
natT :: forall n . (KnownNat n) => Int
natT | n > toInteger (maxBound :: Int) =
         error $ "Shape: a number past maxBound: " ++ show n
     | otherwise = fromInteger n
  where n = natVal (Proxy :: Proxy n)

{-# INLINE shapeT #-}
shapeT :: forall sh . (Shape sh) => [Int]
shapeT = shapeP (Proxy :: Proxy sh)

{-# INLINE sizeT #-}
sizeT :: forall sh . (Shape sh) => Int
sizeT = sizeP (Proxy :: Proxy sh)

-- | Turn a dynamic shape back into a type level shape.
-- For a shape @sh@ that 'validShape' accepts, @withShapeP sh shapeP == sh@.
{-# INLINE withShapeP #-}
withShapeP :: (HasCallStack) =>
              [Int] -> (forall sh . (Shape sh) => Proxy sh -> r) -> r
withShapeP sh0 f0 = go sh0 f0
  where go :: [Int] -> (forall sh . (Shape sh) => Proxy sh -> r') -> r'
        go [] f = f (Proxy :: Proxy ('[] :: [Nat]))
        go (n:ns) f =
          case someNatVal (toInteger n) of
            Just (SomeNat (_ :: Proxy n)) ->
              go ns (\ (_ :: Proxy ns) -> f (Proxy :: Proxy (n ': ns)))
            _ -> error $ "withShapeP: bad size: " ++ show n

-- | As 'withShapeP', but the function takes the shape only as its type
-- argument.  Since GHC 9.10 a lambda can bind it with @TypeAbstractions@, as in
-- @withShape [2, 3] (\\ \@sh -> f \@sh)@.  For older GHCs use 'withShapeP'.
withShape :: (HasCallStack) => [Int] -> (forall sh . (Shape sh) => r) -> r
withShape sh f | n : _ <- filter (< 0) sh =
                   error $ "withShape: bad size: " ++ show n
               | otherwise = withShapeP sh (\ (_ :: Proxy sh) -> f @sh)

-----------------

-- | Using the dimension indices /ds/, can /sh/ be broadcast into shape /sh'/?
class Broadcast (ds :: [Nat]) (sh :: [Nat]) (sh' :: [Nat]) where
  broadcasting :: [Bool]
instance (Broadcast' 0 ds sh sh') => Broadcast ds sh sh' where
  {-# INLINE broadcasting #-}
  broadcasting = broadcasting' @0 @ds @sh @sh'

class Broadcast' (i :: Nat) (ds :: [Nat]) (sh :: [Nat]) (sh' :: [Nat]) where
  broadcasting' :: [Bool]
instance Broadcast' i '[] '[] '[] where
  {-# INLINE broadcasting' #-}
  broadcasting' = []
instance (Broadcast' i '[] '[] sh') => Broadcast' i '[] '[] (s : sh') where
  {-# INLINE broadcasting' #-}
  broadcasting' = True : broadcasting' @i @'[] @'[] @sh'
instance (TypeError ('Text "Too few dimension indices")) => Broadcast' i '[] (s ': sh) sh' where
  broadcasting' = undefined
instance (TypeError ('Text "Too many dimension indices")) =>
         Broadcast' i (d ': ds) '[] sh' where
  broadcasting' = undefined
instance (TypeError ('Text "Too few result dimensions")) => Broadcast' i (d ': ds) (s ': sh) '[] where
  broadcasting' = undefined
instance (Broadcast'' (CmpNat i d) i d ds (s ': sh) (s' ': sh')) => Broadcast' i (d ': ds) (s ': sh) (s' ': sh') where
  {-# INLINE broadcasting' #-}
  broadcasting' = broadcasting'' @(CmpNat i d) @i @d @ds @(s ': sh) @(s' ': sh')

class Broadcast'' (o :: Ordering) (i :: Nat) (d :: Nat) (ds :: [Nat]) (sh :: [Nat]) (sh' :: [Nat]) where
  broadcasting'' :: [Bool]
instance (Broadcast' (i+1)       ds  sh rsh) => Broadcast'' 'EQ i d ds (s ': sh) (s ': rsh) where
  {-# INLINE broadcasting'' #-}
  broadcasting'' = False : broadcasting' @(i+1) @ds @sh @rsh
instance (Broadcast' (i+1) (d ': ds) sh rsh) => Broadcast'' 'LT i d ds sh (s' ': rsh) where
  {-# INLINE broadcasting'' #-}
  broadcasting'' = True : broadcasting' @(i+1) @(d ': ds) @sh @rsh
instance (TypeError ('Text "unordered dimensions")) => Broadcast'' 'GT i d ds sh rsh where
  broadcasting'' = undefined

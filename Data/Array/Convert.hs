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

{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE FlexibleInstances #-}
{-# LANGUAGE MultiParamTypeClasses #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TypeFamilies #-}
{-# LANGUAGE TypeOperators #-}
module Data.Array.Convert(Convert(..)) where
import Data.Proxy
import qualified Data.Vector as V
import qualified Data.Vector.Generic as VG
import qualified Data.Vector.Storable as VS
import qualified Data.Vector.Unboxed as VU
import GHC.TypeLits (KnownNat, natVal)

import qualified Data.Array.Internal as I
import qualified Data.Array.Internal.Dynamic as D
import qualified Data.Array.Internal.DynamicG as DG
import qualified Data.Array.Internal.DynamicS as DS
import qualified Data.Array.Internal.DynamicU as DU
import qualified Data.Array.Internal.Ranked as R
import qualified Data.Array.Internal.RankedG as RG
import qualified Data.Array.Internal.RankedS as RS
import qualified Data.Array.Internal.RankedU as RU
import Data.Array.Internal.Shape (Shape(..))
import qualified Data.Array.Internal.Shaped as S
import qualified Data.Array.Internal.ShapedG as SG
import qualified Data.Array.Internal.ShapedS as SS
import qualified Data.Array.Internal.ShapedU as SU

-- INLINE: with INLINABLE, on GHC HEAD (2026-10-10), a client's specialised
-- convert still called its worker with the Storable dictionary and ran 3.5
-- times the instructions, because the instance's a ~ b casts that dictionary
-- (https://gitlab.haskell.org/ghc/ghc/-/work_items/27920).
--
-- Copy a Storable vector into a boxed or an Unboxed one, reading each element
-- before it is stored.  vector's convert stores the read as a thunk that
-- holds the Storable vector (https://github.com/haskell/vector/issues/570),
-- in an Unboxed vector only if the element type's instance stores it so, as
-- DoNotUnboxLazy's does.  On GHC HEAD, converting a view of 200000 Doubles to
-- a boxed array took 0.28 of the time at -O1 and allocated 72 bytes an element
-- instead of 120.  With vector patched as the issue proposes and -fspec-constr,
-- it took 0.93 to 0.95 of the time.
{-# INLINE fromStorable #-}
fromStorable :: (VS.Storable a, VG.Vector w a) => VS.Vector a -> w a
fromStorable v =
  I.genericZipLoop (VS.length v) (\ i -> return $! VS.unsafeIndex v i)

-- The walk of a view that has no range, inlined from GHC's phase 1 on, like
-- 'I.vMapStridedLate', for the same reasons.  Inlined from the first phase on,
-- it made GHC HEAD 10.1.20261120 (2026-12-28) allocate 1.2 times as much to
-- compile this module.
{-# INLINE [1] walkT #-}
walkT :: (VG.Vector v a, VG.Vector w b)
      => I.ReadMode -> (Int -> Int -> Bool) -> (a -> b) -> [Int] -> I.T v a
      -> w b
walkT = I.genericMapStrided

-- INLINE: with INLINABLE, on GHC HEAD 10.1.20261019 (2026-10-24), the
-- specialisation benchmark's Core was the same.  The pragma stays, because that
-- depends on GHC's thresholds.
--
-- Convert a view between the boxings of the vector package, reading its
-- elements as stored.  A view that has a range goes through vector's convert,
-- and any other is walked.  One loop writes the rows short enough for it to be
-- faster: of up to 6 elements from a boxed vector and up to 16 from an Unboxed
-- one into a boxed one.  From an Unboxed one into a Storable one it is faster
-- at every length, but the limit stays 16 for simplicity.
{-# INLINE boxingT #-}
boxingT :: (VG.Vector v a, VG.Vector w a, I.Vector v, I.VecElem v a,
            I.Vector w, I.VecElem w a)
        => [Int] -> I.T v a -> I.T w a
boxingT sh t@(I.T _ _ v) =
  I.convertT sh V.convert (walkT I.ReadAsStored short id) t
  where short n _ = n <= (if I.vLazyElems v then 6 else 16)

-- INLINE: with INLINABLE, on GHC HEAD 10.1.20261019 (2026-10-24), the
-- specialisation benchmark's Storable convert, convertE and convert.rank5
-- allocated 32 to 200 more bytes a call at [3, 3] and of an empty array.
--
-- Convert a Storable view to a boxed or an Unboxed one, reading each element
-- before it is stored, as 'fromStorable' does.  One loop writes the rows of up
-- to 16 elements, as it does from an Unboxed vector.
{-# INLINE fromStorableT #-}
fromStorableT :: (VS.Storable a, VG.Vector w a, I.Vector w, I.VecElem w a)
              => [Int] -> I.T VS.Vector a -> I.T w a
fromStorableT sh =
  I.convertT sh fromStorable (walkT I.ReadForced (\ n _ -> n <= 16) id)

class Convert a b where
  -- | Convert between two array types.
  -- If both arrays have the same flavor of boxing this is a O(1)
  -- operation. Conversion between different boxing is a O(n) operation.
  -- Fails if 'convertE' returns an error message, as when the rank or the shape
  -- is not that of the result type.
  convert  :: a -> b
  -- | Convert between two array types if possible, or return error message.
  convertE :: a -> Either String b
  {-# INLINABLE convert #-}
  convert = either error id . convertE
  -- Lazy in the result of convert.  The instances below define convertE
  -- strictly where building no thunk under Right saved bytes.  Strict here, on
  -- GHC HEAD 10.1.20260918 (2026-10-15), a boxed array converted to a Storable
  -- one allocated 8 to 16 more bytes a call where forced, and a boxed Dynamic
  -- or Ranked one converted to an Unboxed one 40 more where summed and 24 fewer
  -- where forced.  The forced cost, where looked into, was a thunk of GHC's
  -- tag inference (https://gitlab.haskell.org/ghc/ghc/-/work_items/27841).
  -- The summed one was a call of a method of the benchmark's summing
  -- dictionary, out of line by design because it is used once
  -- (https://gitlab.haskell.org/ghc/ghc/-/work_items/26571).
  {-# INLINE convertE #-}
  convertE = Right . convert
  {-# MINIMAL convert | convertE #-}

-- Whether a shape is the one the type gives.  Monomorphic, so that no client
-- calls base's list equality with Integer's dictionary.
sameShape :: [Int] -> [Integer] -> Bool
sameShape (x : xs) (y : ys) = toInteger x == y && sameShape xs ys
sameShape [] [] = True
sameShape _ _ = False

-- As 'sameShape', for two shapes of Ints.
sameInts :: [Int] -> [Int] -> Bool
sameInts (x : xs) (y : ys) = x == y && sameInts xs ys
sameInts [] [] = True
sameInts _ _ = False

-- INLINE: with INLINABLE, on GHC HEAD 10.1.20261019 (2026-10-22), it stayed out
-- of line and returned the Either built, which its caller takes apart.  The
-- specialisation benchmark's convert of a small or empty array to a Shaped one
-- then allocated 16 more bytes a call, 48 if summed, and convertE to one of
-- another shape 32 more, 72 if summed from a Ranked array.
--
-- The checks of a conversion to a Shaped array: the check of 'shapeP' of the
-- type's shape, made once for each dictionary, and the array's shape against
-- that of the type.  They are compared as Ints, and by 'sameShape' only if the
-- type's shape is bad, because 'shapeP' fails for it.
{-# INLINE shapedE #-}
shapedE :: Shape sh => Proxy sh -> [Int] -> r -> Either String r
shapedE p sh r
  | validP p, sameInts sh (shapeP p) = Right r
  | validP p || not (sameShape sh ns) =
      Left $ "convert: shape mismatch " ++ show (sh, ns)
  | otherwise = Left $ "convert: bad shape " ++ show ns
  where ns = natsP p

-- INLINE: see shapedE.
--
-- The check of a conversion to a Ranked array: the rank against that of the
-- type.  The dimensions are counted by a local loop, which GHC compiles in
-- place.  A call of 'length' would have the fields of the array stored on the
-- stack and loaded again for the result.
{-# INLINE rankedE #-}
rankedE :: KnownNat n => Proxy n -> [Int] -> r -> Either String r
rankedE p sh0 r = count 0 sh0
  where count !k (_ : sh) = count (k + 1) sh
        count k [] | toInteger (k :: Int) == n = Right r
                   | otherwise = Left $ "convert: rank mismatch "
                                        ++ show (sh0, n)
        n = natVal p

-- We write these instances like "instance (a ~ b) => Convert (X a) (Y b)" so
-- that instance resolution will commit to them as soon as it knows the array
-- types, and then introduce an equality constraint on the element types.  This
-- way, if you call 'convert' on an array, type inference can propagate the
-- element type across the conversion.  If we wrote them like  "instance
-- Convert (X a) (Y a)" instead, they'd not be selected until the element types
-- of both arrays are determined to be the same by other means, which would
-- lead to unnecessary ambiguity errors.
--
-- The conversions between boxings are INLINE, as thin wrappers, so that a
-- client specialises them at its element type.  Their worker, with 'I.convertT'
-- inlined into it, is too big to have an unfolding.  Called with the element's
-- dictionary on a dense array of 200000 Doubles, it ran 2.3 to 7.0 times the
-- instructions and allocated up to 12 times as much.

-----

instance (a ~ b, DU.Unbox a) => Convert (D.Array a) (DU.Array b) where
  {-# INLINE convert #-}
  convert (D.A (DG.A sh t)) = DU.A (DG.A sh (boxingT sh t))

instance (a ~ b, DU.Unbox a) => Convert (DU.Array a) (D.Array b) where
  {-# INLINE convert #-}
  convert (DU.A (DG.A sh t)) = D.A (DG.A sh (boxingT sh t))
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

-----

instance (a ~ b, DS.Unbox a) => Convert (D.Array a) (DS.Array b) where
  {-# INLINE convert #-}
  convert (D.A (DG.A sh t)) = DS.A (DG.A sh (boxingT sh t))

instance (a ~ b, DS.Unbox a) => Convert (DS.Array a) (D.Array b) where
  {-# INLINE convert #-}
  convert (DS.A (DG.A sh t)) = D.A (DG.A sh (fromStorableT sh t))
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

-----

instance (a ~ b, DS.Unbox a, DU.Unbox a)
         => Convert (DS.Array a) (DU.Array b) where
  {-# INLINE convert #-}
  convert (DS.A (DG.A sh t)) = DU.A (DG.A sh (fromStorableT sh t))
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

instance (a ~ b, DS.Unbox a, DU.Unbox a)
         => Convert (DU.Array a) (DS.Array b) where
  {-# INLINE convert #-}
  convert (DU.A (DG.A sh t)) = DS.A (DG.A sh (boxingT sh t))
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

-----

-- As above with the element types, we arrange to select the Convert instance
-- before the ranks are known to be equal, then constrain them to be equal.

instance (a ~ b, n ~ m, RU.Unbox a) => Convert (R.Array n a) (RU.Array m b) where
  {-# INLINE convert #-}
  convert (R.A (RG.A sh t)) = RU.A (RG.A sh (boxingT sh t))

instance (a ~ b, n ~ m, RU.Unbox a) => Convert (RU.Array n a) (R.Array m b) where
  {-# INLINE convert #-}
  convert (RU.A (RG.A sh t)) = R.A (RG.A sh (boxingT sh t))
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

-----

instance (a ~ b, n ~ m, RS.Unbox a) => Convert (R.Array n a) (RS.Array m b) where
  {-# INLINE convert #-}
  convert (R.A (RG.A sh t)) = RS.A (RG.A sh (boxingT sh t))

instance (a ~ b, n ~ m, RS.Unbox a) => Convert (RS.Array n a) (R.Array m b) where
  {-# INLINE convert #-}
  convert (RS.A (RG.A sh t)) = R.A (RG.A sh (fromStorableT sh t))
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

-----

instance (a ~ b, n ~ m, RS.Unbox a, RU.Unbox a)
         => Convert (RS.Array n a) (RU.Array m b) where
  {-# INLINE convert #-}
  convert (RS.A (RG.A sh t)) = RU.A (RG.A sh (fromStorableT sh t))
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

instance (a ~ b, n ~ m, RS.Unbox a, RU.Unbox a)
         => Convert (RU.Array n a) (RS.Array m b) where
  {-# INLINE convert #-}
  convert (RU.A (RG.A sh t)) = RS.A (RG.A sh (boxingT sh t))
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

-- Convert a Shaped view by the given function, or return the empty view if
-- the given Bool says that its type has an extent of 0.  The function walks a
-- view of rank 4 or more before it finds it empty.  On GHC HEAD 10.1.20261120
-- (2026-12-16) the specialisation benchmark's Shaped convert of an empty
-- rank-5 view runs 258 to 260 instructions a call with the test and 585 to
-- 1104 without it.  The view is forced in both cases of the test, because the
-- function forces it.  The test is passed in, because with a helper that takes
-- the Shaped array, convert's worker took the instance's n ~ m unboxed, and
-- converting a boxed array that is not empty by convertE, which calls convert
-- under Right, ran 5 more instructions a call.
{-# INLINE emptyOrT #-}
emptyOrT :: (I.Vector w, I.VecElem w b)
         => Bool -> ([Int] -> I.T v a -> I.T w b) -> [Int] -> I.T v a
         -> I.T w b
emptyOrT e f sh t | e = t `seq` I.emptyT sh
                  | otherwise = f sh t

-----

instance (a ~ b, n ~ m, SU.Unbox a, S.Shape n)
         => Convert (S.Array n a) (SU.Array m b) where
  -- INLINE: for uniformity with the Dynamic and Ranked conversions, which are
  -- thin wrappers.  With INLINABLE, on GHC HEAD 10.1.20261120 (2026-12-23),
  -- converting a small array and summing the result allocated 32 more bytes a
  -- call.
  {-# INLINE convert #-}
  convert (S.A g@(SG.A t)) =
    SU.A (SG.A (emptyOrT (emptyP (Proxy :: Proxy n)) boxingT (SG.shapeL g) t))
  -- INLINE: with INLINABLE, on GHC HEAD 10.1.20261120 (2026-12-24), converting
  -- a small boxed array to an Unboxed one by convertE and summing the result
  -- allocated 64 more bytes a call, because convertE's worker, with convert
  -- inlined into it, returned the array built.
  {-# INLINE convertE #-}
  convertE x = Right $! convert x

instance (a ~ b, n ~ m, SU.Unbox a, S.Shape n)
         => Convert (SU.Array n a) (S.Array m b) where
  -- INLINE: for uniformity, see convert from S.Array to SU.Array above.
  {-# INLINE convert #-}
  convert (SU.A g@(SG.A t)) =
    S.A (SG.A (emptyOrT (emptyP (Proxy :: Proxy n)) boxingT (SG.shapeL g) t))
  -- INLINE: for uniformity, see convertE from S.Array to SU.Array above.
  {-# INLINE convertE #-}
  convertE x = Right $! convert x

-----

instance (a ~ b, n ~ m, SS.Unbox a, S.Shape n)
         => Convert (S.Array n a) (SS.Array m b) where
  -- INLINE: for uniformity, see convert from S.Array to SU.Array above.
  {-# INLINE convert #-}
  convert (S.A g@(SG.A t)) =
    SS.A (SG.A (emptyOrT (emptyP (Proxy :: Proxy n)) boxingT (SG.shapeL g) t))

instance (a ~ b, n ~ m, SS.Unbox a, S.Shape n)
         => Convert (SS.Array n a) (S.Array m b) where
  -- INLINE: for uniformity, see convert from S.Array to SU.Array above.
  {-# INLINE convert #-}
  convert (SS.A g@(SG.A t)) =
    S.A (SG.A (emptyOrT (emptyP (Proxy :: Proxy n)) fromStorableT
                        (SG.shapeL g) t))
  -- INLINE: for uniformity, see convertE from S.Array to SU.Array above.
  {-# INLINE convertE #-}
  convertE x = Right $! convert x

-----

instance (a ~ b, n ~ m, SS.Unbox a, SU.Unbox a, S.Shape n)
         => Convert (SS.Array n a) (SU.Array m b) where
  -- INLINE: for uniformity, see convert from S.Array to SU.Array above.
  {-# INLINE convert #-}
  convert (SS.A g@(SG.A t)) =
    SU.A (SG.A (emptyOrT (emptyP (Proxy :: Proxy n)) fromStorableT
                         (SG.shapeL g) t))
  -- INLINE: for uniformity, see convertE from S.Array to SU.Array above.
  {-# INLINE convertE #-}
  convertE x = Right $! convert x

instance (a ~ b, n ~ m, SS.Unbox a, SU.Unbox a, S.Shape n)
         => Convert (SU.Array n a) (SS.Array m b) where
  -- INLINE: for uniformity, see convert from S.Array to SU.Array above.
  {-# INLINE convert #-}
  convert (SU.A g@(SG.A t)) =
    SS.A (SG.A (emptyOrT (emptyP (Proxy :: Proxy n)) boxingT (SG.shapeL g) t))
  -- INLINE: for uniformity, see convertE from S.Array to SU.Array above.
  {-# INLINE convertE #-}
  convertE x = Right $! convert x

-----

instance (a ~ b) => Convert (R.Array n a) (D.Array b) where
  {-# INLINE convert #-}
  convert (R.A (RG.A sh t)) = D.A (DG.A sh t)
  convertE x = Right $! convert x

instance (a ~ b, KnownNat n) => Convert (D.Array a) (R.Array n b) where
  -- INLINE: the contexts of the convertE methods that check a rank or a shape
  -- suggest INLINABLE.  On GHC HEAD 10.1.20260918 (2026-10-15), that cost the
  -- specialisation benchmark's summed conversions to Shaped arrays 16 to 40
  -- bytes a call and saved 16 where forced.
  {-# INLINE convertE #-}
  convertE (D.A (DG.A sh t)) = rankedE (Proxy :: Proxy n) sh $ R.A (RG.A sh t)

instance (a ~ b, S.Shape sh) => Convert (S.Array sh a) (D.Array b) where
  {-# INLINE convert #-}
  convert (S.A a@(SG.A t)) = D.A (DG.A (SG.shapeL a) t)
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

instance (a ~ b, S.Rank sh ~ n, S.Shape sh) => Convert (S.Array sh a) (R.Array n b) where
  {-# INLINE convert #-}
  convert (S.A a@(SG.A t)) = R.A (RG.A (SG.shapeL a) t)
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

instance (a ~ b, S.Shape sh) => Convert (D.Array a) (S.Array sh b) where
  -- INLINE: see convertE from D.Array to R.Array above.
  {-# INLINE convertE #-}
  convertE (D.A (DG.A sh t)) = shapedE (Proxy :: Proxy sh) sh $ S.A (SG.A t)

instance (a ~ b, S.Rank sh ~ n, S.Shape sh) => Convert (R.Array n a) (S.Array sh b) where
  -- INLINE: see convertE from D.Array to R.Array above.
  {-# INLINE convertE #-}
  convertE (R.A (RG.A sh t)) = shapedE (Proxy :: Proxy sh) sh $ S.A (SG.A t)

------

instance (a ~ b) => Convert (RS.Array n a) (DS.Array b) where
  {-# INLINE convert #-}
  convert (RS.A (RG.A sh t)) = DS.A (DG.A sh t)
  convertE x = Right $! convert x

instance (a ~ b, KnownNat n) => Convert (DS.Array a) (RS.Array n b) where
  -- INLINE: see convertE from D.Array to R.Array above.
  {-# INLINE convertE #-}
  convertE (DS.A (DG.A sh t)) = rankedE (Proxy :: Proxy n) sh $ RS.A (RG.A sh t)

instance (a ~ b, SS.Shape sh) => Convert (SS.Array sh a) (DS.Array b) where
  {-# INLINE convert #-}
  convert (SS.A a@(SG.A t)) = DS.A (DG.A (SG.shapeL a) t)
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

instance (a ~ b, SS.Rank sh ~ n, SS.Shape sh)
         => Convert (SS.Array sh a) (RS.Array n b) where
  {-# INLINE convert #-}
  convert (SS.A a@(SG.A t)) = RS.A (RG.A (SG.shapeL a) t)
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

instance (a ~ b, SS.Shape sh) => Convert (DS.Array a) (SS.Array sh b) where
  -- INLINE: see convertE from D.Array to R.Array above.
  {-# INLINE convertE #-}
  convertE (DS.A (DG.A sh t)) = shapedE (Proxy :: Proxy sh) sh $ SS.A (SG.A t)

instance (a ~ b, SS.Rank sh ~ n, SS.Shape sh)
         => Convert (RS.Array n a) (SS.Array sh b) where
  -- INLINE: see convertE from D.Array to R.Array above.
  {-# INLINE convertE #-}
  convertE (RS.A (RG.A sh t)) = shapedE (Proxy :: Proxy sh) sh $ SS.A (SG.A t)

------

instance (a ~ b) => Convert (RU.Array n a) (DU.Array b) where
  {-# INLINE convert #-}
  convert (RU.A (RG.A sh t)) = DU.A (DG.A sh t)
  convertE x = Right $! convert x

instance (a ~ b, KnownNat n) => Convert (DU.Array a) (RU.Array n b) where
  -- INLINE: see convertE from D.Array to R.Array above.
  {-# INLINE convertE #-}
  convertE (DU.A (DG.A sh t)) = rankedE (Proxy :: Proxy n) sh $ RU.A (RG.A sh t)

instance (a ~ b, SU.Shape sh) => Convert (SU.Array sh a) (DU.Array b) where
  {-# INLINE convert #-}
  convert (SU.A a@(SG.A t)) = DU.A (DG.A (SG.shapeL a) t)
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

instance (a ~ b, SU.Rank sh ~ n, SU.Shape sh)
         => Convert (SU.Array sh a) (RU.Array n b) where
  {-# INLINE convert #-}
  convert (SU.A a@(SG.A t)) = RU.A (RG.A (SG.shapeL a) t)
  {-# INLINABLE convertE #-}
  convertE x = Right $! convert x

instance (a ~ b, SU.Shape sh) => Convert (DU.Array a) (SU.Array sh b) where
  -- INLINE: see convertE from D.Array to R.Array above.
  {-# INLINE convertE #-}
  convertE (DU.A (DG.A sh t)) = shapedE (Proxy :: Proxy sh) sh $ SU.A (SG.A t)

instance (a ~ b, SU.Rank sh ~ n, SU.Shape sh)
         => Convert (RU.Array n a) (SU.Array sh b) where
  -- INLINE: see convertE from D.Array to R.Array above.
  {-# INLINE convertE #-}
  convertE (RU.A (RG.A sh t)) = shapedE (Proxy :: Proxy sh) sh $ SU.A (SG.A t)

------

instance (a ~ b) => Convert (D.Array a) (DG.Array V.Vector b) where
  {-# INLINE convert #-}
  convert (D.A a) = a

instance (a ~ b) => Convert (DU.Array a) (DG.Array VU.Vector b) where
  {-# INLINE convert #-}
  convert (DU.A a) = a

instance (a ~ b) => Convert (DS.Array a) (DG.Array VS.Vector b) where
  {-# INLINE convert #-}
  convert (DS.A a) = a

------

instance (a ~ b, n ~ m) => Convert (R.Array n a) (RG.Array m V.Vector b) where
  {-# INLINE convert #-}
  convert (R.A a) = a

instance (a ~ b, n ~ m) => Convert (RU.Array n a) (RG.Array m VU.Vector b) where
  {-# INLINE convert #-}
  convert (RU.A a) = a

instance (a ~ b, n ~ m) => Convert (RS.Array n a) (RG.Array m VS.Vector b) where
  {-# INLINE convert #-}
  convert (RS.A a) = a

------

instance (a ~ b, s ~ t) => Convert (S.Array s a) (SG.Array t V.Vector b) where
  {-# INLINE convert #-}
  convert (S.A a) = a

instance (a ~ b, s ~ t) => Convert (SU.Array s a) (SG.Array t VU.Vector b) where
  {-# INLINE convert #-}
  convert (SU.A a) = a

instance (a ~ b, s ~ t) => Convert (SS.Array s a) (SG.Array t VS.Vector b) where
  {-# INLINE convert #-}
  convert (SS.A a) = a

------

-- XXX need more conversions.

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

-- An operation applied to its input, the views that the calls share, and the
-- count of the bytes that a call allocates, for the specialisation benchmark
-- and its tests.
{-# LANGUAGE ExistentialQuantification #-}
module Call ( Call (..), call, callOnce, Opaque (..), Form (..)
            , View (..), views, viewName, n, elemsLarge, elemsFrom, whole, axes
            , Size (..), sizeLarge, sizeSmall, sizeEmpty
            , allocatedSecond ) where

import Control.DeepSeq (NFData(..))
import Control.Exception (evaluate)
import Data.Array.Internal (Axes(..), Axis(..), InnerFirst(..))
import Data.Char (toLower)
import Data.Int (Int64)
import Data.Typeable (Typeable)
import GHC.Conc (getAllocationCounter, setAllocationCounter)
import GHC.Exts (inline)
import System.Mem (performMajorGC)

import Summed (Summed(..))

-- | An operation: its name, the function, its input, the function with its
-- result summed, and whether it runs on one view only.  Its result can be
-- compared to that of another call.
data Call = forall a b. (NFData a, NFData b, Eq b, Show b, Typeable b)
                     => Call String (a -> b) a (a -> Double) Bool

-- | A call, also with its result summed at its site, compiled like @summed (f
-- x)@ in a client.  'inline' unfolds @f@, the expression of the row, into the
-- sum, and GHC inlines the operation there as it would for a client.  Writing
-- the expression out twice compiles the same.  'inline' on the name of the
-- operation, in the row, would inline more, except for a class method such as
-- @convert@.
{-# INLINE call #-}
call :: (NFData a, NFData b, Eq b, Show b, Typeable b, Summed b)
     => String -> (a -> b) -> a -> Call
call nm f x = Call nm f x (\ y -> summed (inline f y)) False

-- | A call that runs only on the view 'Strided', for one of these reasons.  Its
-- input is no view, or is cut out of an array that fromList builds and so lies
-- the same on every view.  Its arm accesses none of the input, or only an outer
-- array that lies the same on every view.  Another row takes its arms on every
-- view, as the row of < takes those of <=, >, >=, max and min.  Its input lies
-- in its vector as the name of the row says on that view, but not on every
-- other.
{-# INLINE callOnce #-}
callOnce :: (NFData a, NFData b, Eq b, Show b, Typeable b, Summed b)
         => String -> (a -> b) -> a -> Call
callOnce nm f x = Call nm f x (\ y -> summed (inline f y)) True

-- | A function that an .opaque row takes as part of its input, so that GHC
-- compiles the operation against an unknown function.  It takes each element
-- boxed, so that an element passed to it as a thunk of its read shows in the
-- bytes.  That of generate takes each index as a list, which is then built.
newtype Opaque a b = Opaque (a -> b)

instance NFData (Opaque a b) where
  rnf (Opaque f) = f `seq` ()

-- | Whether a call's input is the view or the normalized view.  Every other
-- input is derived from either in the same way.
data Form = Viewed | Normalized
  deriving Show

-- | How the view of a shape lies in its vector.  Each has different strides.
--
-- 'Dense' has the natural strides: one slice of the vector, in order or
-- not.  'Strided' has the inner dimension at the stride of the outer's extent:
-- filled element by element in order, and one slice out of order.  'Runs' has
-- rows cut out of wider ones: runs in order or not, and no one slice.  'Scaled'
-- has every other element of each row: filled in order or not.  'Bcastmid' has
-- one row repeated at stride 0: runs in order, and one slice to a consumer that
-- visits a repeated element once.  'Flip' has each row reversed, at stride -1:
-- filled element by element in order, and one slice out of order.  'Window' has
-- each row one element on from the one before: overlapping runs in order, and
-- one slice to such a consumer.  'Bcast' has one column repeated at stride 0:
-- filled by setting runs in order, and one slice to such a consumer.  'Scalar'
-- has one element at stride 0 throughout: filled by setting one run in order,
-- and one slice of one element to such a consumer.
data View = Dense | Strided | Runs | Scaled | Bcastmid
          | Flip | Window | Bcast | Scalar
  deriving (Eq, Show, Enum, Bounded)

-- | Every view.
views :: [View]
views = [minBound .. maxBound]

-- | The view's name, in lower case.
viewName :: View -> String
viewName v = case show v of
  c : cs -> toLower c : cs
  [] -> []

-- | The element count of the large shape, [400, 500].
n :: Int
n = 200000

-- | The elements of the large shape.
elemsLarge :: [Double]
elemsLarge = take n elemsFrom

-- | Elements without end, spread over [0, 1).
elemsFrom :: [Double]
elemsFrom = [ fromIntegral ((i * 2654435761) `mod` 1000003) / 1000003
            | i <- [0 :: Int ..] ]

-- | The elements as whole numbers, spread over [0, 200).
whole :: Integral a => [Double] -> [a]
whole = map (truncate . (* 200))

-- | The axes of the large shape's 'Strided' view, [500, 400] transposed:
-- the inner dimension at stride 400, the outer at stride 1.
axes :: Axes
axes = Axes 400 500 (InnerFirst [Axis 1 400])

-- | The values of a size, except its rows, which the preprocessor's conditions
-- read and which therefore stay a macro.  irow is a row, ielem the index of an
-- element, sliceRows the rows that a slice keeps, and perPair the elements per
-- pair that update2000 builds.  runW, runB and runZ are the lengths of rows cut
-- out of wider ones: runW at elements of one or two bytes, at equal Bools and
-- at Doubles two apart, runB at Bools that differ and at adjacent Doubles, and
-- runZ at Complex Doubles.  twn elements are the input of six windows, of which
-- tw4, tw5 and tw6 are the lengths that differ between sizes.
data Size = Size { cols, irow :: Int, ielem :: [Int], sliceRows, perPair
                 , runW, runB, runZ, twn, tw4, tw5, tw6 :: Int }

-- | The large size, [400, 500], the small, [3, 3], and the empty, [0, 3].  The
-- empty has the values of the small, of which its calls read only the columns
-- and perPair.
sizeLarge, sizeSmall, sizeEmpty :: Size
sizeLarge = Size { cols = 500, irow = 7, ielem = [3, 4], sliceRows = 398
                 , perPair = 100, runW = 250, runB = 48, runZ = 24
                 , twn = 628, tw4 = 32, tw5 = 96, tw6 = 97 }
sizeSmall = Size { cols = 3, irow = 1, ielem = [1, 1], sliceRows = 1
                 , perPair = 2, runW = 2, runB = 2, runZ = 2
                 , twn = 172, tw4 = 5, tw5 = 33, tw6 = 34 }
sizeEmpty = sizeSmall

-- The bytes the thread allocates evaluating @f x@ to WHNF.
{-# NOINLINE allocated #-}
allocated :: (a -> b) -> a -> IO Int64
allocated f x = do
  setAllocationCounter maxBound
  _ <- evaluate (f x)
  c <- getAllocationCounter
  return (maxBound - c)

-- | The bytes that the second of two calls allocates, which is the figure
-- of the specialisation benchmark and what its tests bound.  The first call
-- evaluates the part of the input that the calls use, and a major collection
-- follows it.  Without the collection, the calls followed the indirections that
-- evaluating the input left, and boxed ravel of a large dense view took twice
-- its time.
{-# NOINLINE allocatedSecond #-}
allocatedSecond :: (a -> b) -> a -> IO Int64
allocatedSecond f x = do
  _ <- allocated f x
  performMajorGC
  allocated f x

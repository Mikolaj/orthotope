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

-- Shows whether a client's call builds a value of a type that the library marks
-- as never to be built, Route, Range or Axes.  A3 is explained at the top of
-- Data.Array.Internal.
--
-- A probe calls a binding that returns or takes such a value, as a client does,
-- and takes the value apart at once.  It runs on each view of the small size,
-- at Storable and at Unboxed, whose instances of the vector class differ.
-- Its bytes are counted as compiled and with the value passed to 'built', a
-- function out of line, which builds it.  If the call as compiled did not build
-- the value, the two differ by its size: 24 bytes for a Range or an RSlice, 32
-- for an Axes, and 64 for an RRuns or an RFill with its Axes.  If they agree,
-- it built the value too, or the value is a NoRange or an EmptyRange, which are
-- static.  The large size gives the same differences, so it is not probed.
{-# LANGUAGE FlexibleContexts #-}
module Materialize (Probe (..), probes, probesU) where

import qualified Data.Array.DynamicS as S
import qualified Data.Array.DynamicU as U
import qualified Data.Array.Internal as I
import qualified Data.Array.Internal.DynamicG as DG
import qualified Data.Array.Internal.DynamicS as DS
import qualified Data.Array.Internal.DynamicU as DU
import qualified Data.Vector.Generic as VG

import Call (View(..), elemsFrom, viewName, views)

-- | A probe: its row, the call as compiled, the call that builds the value, and
-- the view it is called on.
data Probe a = Probe String (a -> Int) (a -> Int) a

-- | Each probe on each view of the small size at Storable.
probes :: [Probe (S.Array Double)]
probes =
  [ Probe (ty ++ "/" ++ name ++ "/" ++ viewName view) f g (DS.A (viewOf view))
  | (ty, name, f, g) <- calls DS.unA, view <- views ]

-- | Each probe on each view of the small size at Unboxed.
probesU :: [Probe (U.Array Double)]
probesU =
  [ Probe (ty ++ "/" ++ name ++ "/" ++ viewName view) f g (DU.A (viewOf view))
  | (ty, name, f, g) <- calls DU.unA, view <- views ]

-- INLINE: A3: the calls of each kind are compiled at its vector type, as in a
-- client.  Each binding is applied in full, in the composition with the array's
-- unwrapping, so that it is inlined.  One overloaded in the vector type, if
-- given unapplied as the probe's function, is called through a specialised copy
-- out of line, which takes 'built' or the identity as an argument and so builds
-- the value either way.
--
-- Bindings that take or return such a value, each as compiled and with the
-- value built.
{-# INLINE calls #-}
calls :: (I.Vector v, I.VecElem v Double, VG.Vector v Double)
      => (a -> DG.Array v Double) -> [(String, String, a -> Int, a -> Int)]
calls unwrap =
  [ (ty, name, f . unwrap, g . unwrap) | (ty, name, f, g) <- calls' ]
 where
  calls' =
    [ ("Route", "routeT", route I.routeT fields id, route I.routeT fields built)
    , ("Route", "unorderedRouteT", route I.unorderedRouteT fields id
                                 , route I.unorderedRouteT fields built)
    , ("Route", "routeOfT", routeOf id, routeOf built)
    , ("Route", "routeVectorT", route I.routeT vector id
                              , route I.routeT vector built)
    , ("Route", "routeSlicesT", route I.routeT slices id
                              , route I.routeT slices built)
    , ("Route", "routeLongPartsT", route I.routeT parts id
                                 , route I.routeT parts built)
    , ("Range", "readRangeT", readRange id, readRange built)
    , ("Range", "stridesRangeT", sameStrides id, sameStrides built)
    , ("Range", "range3T", range3 id, range3 built)
    , ("Axes", "canonicalizeT", canonicalize id, canonicalize built)
    , ("Axes", "sortAxesT", sortAxes id, sortAxes built)
    , ("Axes", "cellAxesT", cellAxes id, cellAxes built)
    , ("Axes", "canonicalizeSortedT", canonicalizeSorted id
                                    , canonicalizeSorted built)
    , ("Axes", "routeOfT", axesRouteOf id, axesRouteOf built)
    , ("Axes", "runSlicesT", runSlices id, runSlices built)
    , ("Axes", "elemsT", elems id, elems built)
    , ("Axes", "positionsT", positions id, positions built)
    , ("Axes", "fillStrided", fill I.fillStrided id
                            , fill I.fillStrided built)
    , ("Axes", "vUnsafeFillStrided", fill I.vUnsafeFillStrided id
                                   , fill I.vUnsafeFillStrided built)
    , ("Axes", "genericUnsafeFillStrided"
              , fill (I.genericUnsafeFillStrided 64) id
              , fill (I.genericUnsafeFillStrided 64) built) ]

-- INLINE: Route, A3: the value of each call goes to the given function, the
-- identity or 'built', so that each call site knows which, and then to the
-- given consumer.
{-# INLINE route #-}
route :: (I.ShapeL -> Int -> I.T v Double -> I.Route)
      -> (v Double -> I.Route -> Int)
      -> (I.Route -> I.Route) -> DG.Array v Double -> Int
route f k b (DG.A sh t@(I.T _ _ v)) = k v (b $! f sh (product sh) t)

-- INLINE: Route, A3: see route.
{-# INLINE routeOf #-}
routeOf :: (I.Route -> I.Route) -> DG.Array v Double -> Int
routeOf b (DG.A sh t@(I.T _ o _)) =
  routeSum (b $! I.routeOfT o (product sh) (axesOf sh t))

-- INLINE: Route, A3: see route.
--
-- The consumers of a route that are passed to 'route': its fields, and bindings
-- that take one.
{-# INLINE fields #-}
fields :: v Double -> I.Route -> Int
fields _ = routeSum

-- INLINE: Route, A3: see route.
{-# INLINE vector #-}
vector :: (I.Vector v, I.VecElem v Double) => v Double -> I.Route -> Int
vector v r = I.vLength (I.routeVectorT v r)

-- INLINE: Route, A3: see route.
{-# INLINE slices #-}
slices :: (I.Vector v, I.VecElem v Double) => v Double -> I.Route -> Int
slices v r = I.routeSlicesT v r (\ s k -> I.vLength s + k) 0

-- INLINE: Route, A3: see route.
{-# INLINE parts #-}
parts :: v Double -> I.Route -> Int
parts _ r = I.routeLongPartsT r I.longRowT (\ o l k -> o * l + k)
                              (\ o l k -> o + l + k) (\ o k -> o + 1 + k) 0

-- INLINE: Range, A3: see route.
{-# INLINE readRange #-}
readRange :: (I.Range -> I.Range) -> DG.Array v Double -> Int
readRange b (DG.A sh t) = rangeSum (b $! I.readRangeT sh t)

-- INLINE: Range, A3: see route.
{-# INLINE sameStrides #-}
sameStrides :: (I.Range -> I.Range) -> DG.Array v Double -> Int
sameStrides b (DG.A sh t) = rangeSum (b $! I.stridesRangeT sh t t)

-- INLINE: Range, A3: see route.
{-# INLINE range3 #-}
range3 :: (I.Range -> I.Range) -> DG.Array v Double -> Int
range3 b (DG.A [n1, n2] (I.T [s1, s2] o _)) =
  rangeSum (b $! I.range3T n1 s1 n2 s2 1 1 o)
range3 _ _ = 0

-- INLINE: Axes, A3: see route.
--
-- The canonical axes of the view, as 'I.routeT' makes them: the first axis is
-- an 'I.Axes', and the merge loop gets the rest.
{-# INLINE canonicalize #-}
canonicalize :: (I.Axes -> I.Axes) -> DG.Array v Double -> Int
canonicalize b (DG.A sh t) = axesSum (b $! axesOf sh t)

-- INLINE: Axes, A3: see route.
--
-- The axes sorted, as 'I.unorderedRouteT' sorts them.
{-# INLINE sortAxes #-}
sortAxes :: (I.Axes -> I.Axes) -> DG.Array v Double -> Int
sortAxes b (DG.A sh (I.T ats ao _)) = case I.absAxesAndStartT [] ao ats sh of
  (a : axs, _) -> axesSum (b $! I.sortAxesT a [] axs)
  ([], _) -> 0

-- INLINE: Axes, A3: see route.
--
-- The axes of the elements that the view reads, as in the reductions that a
-- repeated element cannot change.
{-# INLINE cellAxes #-}
cellAxes :: (I.Axes -> I.Axes) -> DG.Array v Double -> Int
cellAxes b (DG.A sh t) = case I.cellAxesT sh t of
  (axes, _) -> axesSum (b $! axes)

-- INLINE: Axes, A3: see route.
--
-- The view's axes, unsorted, merged as if sorted, the first an 'I.Axes'.
{-# INLINE canonicalizeSorted #-}
canonicalizeSorted :: (I.Axes -> I.Axes) -> DG.Array v Double -> Int
canonicalizeSorted b (DG.A sh (I.T ats ao _)) =
  case I.absAxesAndStartT [] ao ats sh of
    (I.Axis st n : rest, _) ->
      axesSum (b $! I.canonicalizeSortedT rest (I.Axes st n (I.InnerFirst [])))
    ([], _) -> 0

-- INLINE: Axes, A3: it builds the Axes that its callers pass on.
--
-- The canonical axes passed to the bindings that take them.
{-# INLINE axesOf #-}
axesOf :: I.ShapeL -> I.T v Double -> I.Axes
axesOf (n : ns) (I.T (st : sts) _ _) =
  I.canonicalizeT sts ns (I.Axes st n (I.InnerFirst []))
axesOf _ _ = I.Axes 1 1 (I.InnerFirst [])

-- INLINE: Axes, A3: see route.
{-# INLINE axesRouteOf #-}
axesRouteOf :: (I.Axes -> I.Axes) -> DG.Array v Double -> Int
axesRouteOf b (DG.A sh t@(I.T _ o _)) =
  routeSum (I.routeOfT o (product sh) (b $! axesOf sh t))

-- INLINE: Axes, A3: see route.
{-# INLINE runSlices #-}
runSlices :: (I.Vector v, I.VecElem v Double)
          => (I.Axes -> I.Axes) -> DG.Array v Double -> Int
runSlices b (DG.A sh t@(I.T _ o v)) =
  I.runSlicesT (b $! axesOf sh t) o v (\ s k -> I.vLength s + k) 0

-- INLINE: Axes, A3: see route.
{-# INLINE elems #-}
elems :: (I.Vector v, I.VecElem v Double)
      => (I.Axes -> I.Axes) -> DG.Array v Double -> Int
elems b (DG.A sh t@(I.T _ o v)) =
  I.elemsT (b $! axesOf sh t) o v (\ _ k -> k + 1) 0

-- INLINE: Axes, A3: see route.
{-# INLINE positions #-}
positions :: (I.Axes -> I.Axes) -> DG.Array v Double -> Int
positions b (DG.A sh t@(I.T _ o _)) =
  I.positionsT (b $! axesOf sh t) o (\ p k -> p + k) 0

-- INLINE: Axes, A3: see route.
{-# INLINE fill #-}
fill :: (I.Vector v, I.VecElem v Double)
     => (I.Axes -> Int -> Int -> v Double -> v Double)
     -> (I.Axes -> I.Axes) -> DG.Array v Double -> Int
fill f b (DG.A sh t@(I.T _ o v)) =
  I.vLength (f (b $! axesOf sh t) o (product sh) v)

-- NOINLINE: A3: a value passed to a function out of line is built.
{-# NOINLINE built #-}
built :: a -> a
built x = x

-- INLINE: Route, A3: it takes apart the Route its callers build.
--
-- The sum of all fields of a route.
{-# INLINE routeSum #-}
routeSum :: I.Route -> Int
routeSum r = case r of
  I.RSlice o l -> o + l
  I.RRuns axes o l -> axesSum axes + o + l
  I.RFill axes o l -> axesSum axes + o + l

-- INLINE: Range, A3: it takes apart the Range its callers build.
--
-- The sum of all fields of a range.
{-# INLINE rangeSum #-}
rangeSum :: I.Range -> Int
rangeSum r = case r of
  I.Range o l -> o + l
  I.EmptyRange -> 0
  I.NoRange -> 0

-- INLINE: Axes, A3: it takes apart the Axes its callers build.
--
-- The sum of the fields of axes, with the outer ones counted.
{-# INLINE axesSum #-}
axesSum :: I.Axes -> Int
axesSum (I.Axes s n (I.InnerFirst outer)) = s + n + length outer

-- The views of the small size, built as in the Dynamic lists.
viewOf :: (I.Vector v, I.VecElem v Double) => View -> DG.Array v Double
viewOf view = case view of
  Dense -> DG.fromList [3, 3] (take 9 elemsFrom)
  Strided -> DG.transpose [1, 0] (DG.fromList [3, 3] (take 9 elemsFrom))
  Runs -> DG.slice [(0, 3), (1, 3)] (DG.fromList [3, 5] (take 15 elemsFrom))
  Scaled -> DG.stride [1, 2] (DG.fromList [3, 6] (take 18 elemsFrom))
  Bcastmid -> DG.stretch [3, 3] (DG.fromList [1, 3] (take 3 elemsFrom))
  Flip -> DG.rev [1] (DG.fromList [3, 3] (take 9 elemsFrom))
  Window -> DG.window [3] (DG.fromList [5] (take 5 elemsFrom))
  Bcast -> DG.stretch [3, 3] (DG.fromList [3, 1] (take 3 elemsFrom))
  Scalar -> DG.constant [3, 3] (sum (take 1 elemsFrom))

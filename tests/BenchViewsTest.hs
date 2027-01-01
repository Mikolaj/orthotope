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

-- The views measured by the micro-benchmark of toVector preserved at
-- https://github.com/Mikolaj/orthotope/tree/4fa12a2e2e47feb44218f44473c59de6e60966fa/micro-regime3/,
-- with the shapes, strides and offsets it gave them, over random Storable
-- elements.  The tests check what it checked of them: the values that toVector,
-- toList, the two lists of vectors and sumA return, what toVector and sumA
-- allocate, what building the head of a list of vectors allocates, and what the
-- lists have for an empty view.  They also check what == and mapA allocate on a
-- broadcast of a view that skips elements and on an empty view, and what toList
-- allocates on an empty view.
--
-- And they check that a client specialises every operation that the boxed and
-- the Storable array modules share, at Double and, on some rows, at other
-- elements.  This is read off what the calls of the specialisation benchmark
-- allocate.  'specialised' bounds that at Storable and Unboxed over boxed,
-- whose vectors take no dictionary of the element, and at boxed over the
-- smaller of the two, with some rows exempt.  A call that passes its element
-- dictionary at run time allocated 48 to 648 more bytes an element than
-- boxed on GHC HEAD, on the operations where it allocated more at all.  The
-- control from Unspecialised is such a call at Unboxed.  On GHC 9.12.4 a boxed
-- operation that missed the copies that -fpolymorphic-specialisation makes
-- allocated 48 more bytes for each element it wrote.  The boxed bound holds
-- from GHC 9.6.3 on, the first with that flag.  It has no control here: boxed
-- pad called from Unspecialised, at Double or polymorphic in the element,
-- allocated like the specialised call.  But boxed modules built without the
-- flag failed the bound on 9.12.4.
--
-- Some calls go unchecked: the bitcasts, which only Storable has, the methods
-- of Functor, Foldable, Traversable and Applicative, which only boxed has, and
-- the rows convert.storable and convertE.storable, which only Unboxed has.  The
-- rows convert.unboxed and convertE.unboxed, which Unboxed lacks, are checked
-- only at boxed and Storable.  A check of the calls of one name fails if it
-- selects none.  The bounds are per element of the large view, so they check
-- nothing of a call that touches few of its elements, such as that of size,
-- scalar or index, and little of one whose input is a small part of the view,
-- such as sumA.short.
--
-- fillStrided, which clients outside the array modules call, is checked to
-- allocate under the bound of 'fillUnder' at each kind.  At Unboxed, a call
-- like the control from Unspecialised, through a copy compiled for any vector
-- type, allocated 72 bytes an element on GHC HEAD.  The walks of reduce,
-- traverseA, generate, iota and zipWith5A are checked to allocate under the
-- bounds of 'walkBounds', which the forms they replaced exceeded, and traverseA
-- at Storable under that of 'storableAsUnboxed' over Unboxed.  'optimisedGroup'
-- says in which builds the bounds hold.
{-# LANGUAGE CPP #-}
module BenchViewsTest(test) where

import Control.DeepSeq (rnf)
import Control.Exception (evaluate)
import Data.Array.DynamicS (mapA, sumA, toList, toVector)
import qualified Data.Array.Internal as I
import qualified Data.Array.Internal.DynamicG as DG
import qualified Data.Array.Internal.DynamicS as DS
import Data.Bits (shiftR, xor)
import Data.Int (Int64)
import Data.List (intercalate, isSuffixOf)
import Data.Maybe (listToMaybe)
import qualified Data.Vector as V
import qualified Data.Vector.Storable as VS
import qualified Data.Vector.Unboxed as VU
import Test.Framework (Test, TestOptions'(..), plusTestOptions, testGroup)
import Test.Framework.Providers.HUnit (testCase)
import Test.Framework.Providers.QuickCheck2 (testProperty)
import Test.HUnit (Assertion, assertBool)
import Test.QuickCheck (Property, choose, counterexample, forAll, (.&&.), (===))

import Call (Call(..), Form(Viewed), View(Strided), allocatedSecond)
import qualified Call
import qualified OpsDynamic as OD
import qualified OpsRanked as OR
import qualified OpsShaped as OS
import Unspecialised (unspecialisedFillU, unspecialisedPadU)

-- A view's shape, strides and offset, and the length of the vector
-- under it.
type Layout = ([Int], [Int], Int, Int)

test :: Test
test = testGroup "BenchViews"
  [ testGroup "values"
      [ testOnce n (prop_values l) | (n, l) <- mainViews ++ otherViews ]
  , optimisedGroup "toVector allocation"
      $  [ testCase n (allocUnder (scaled toVectorFactor l)
                                  (\ a -> toVector a) l)
         | (n, l) <- mainViews ++ otherViews ]
      ++ [ testCase "transposed runs, element by element"
             (allocOver (scaled toVectorFactor transposedBlock)
                        (headOf elementwise) transposedBlock) ]
  , optimisedGroup "sumA allocation"
      $  [ testCase n (allocUnder 16384 (\ a -> sumA a) l)
         | (n, l) <- mainViews ]
      ++ [ testCase (n ++ ", element by element")
             (allocOver 16384 (headOf elementwise) l)
         | (n, l) <- mainViews, n == "cnn-L2-24x24-c32" ]
      ++ [ testCase n (allocUnder (scaled sumAFactor l) (\ a -> sumA a) l)
         | (n, l) <- otherViews ]
      ++ [ testCase (n ++ ", long runs")
             (allocUnder (scaled runsSumAFactor l) (\ a -> sumA a) l)
         | (n, l) <- otherViews, longRuns l ]
      ++ [ testCase "transposed runs, element by element"
             (allocOver (scaled sumAFactor transposedBlock)
                        (headOf elementwise) transposedBlock) ]
    -- The lists are lazy, so the head of a list of vectors of a view of runs is
    -- one run, built in under 32768 bytes.  The control builds every vector of
    -- the list and allocates more than that.  The same holds of the unordered
    -- list of these runs transposed.  The head of the ordered list of those
    -- is bounded by orderedHeadFactor, and its control lists them element by
    -- element.
  , optimisedGroup "list heads"
      [ testCase "ordered, runs"
          (allocUnder 32768 (headOf (\ s v -> I.toVectorListT s v)) runsBlock)
      , testCase "ordered, runs, every vector built"
          (allocOver 32768 (headOf (everyBuilt (\ s v -> I.toVectorListT s v)))
                     runsBlock)
      , testCase "unordered, runs"
          (allocUnder 32768 (headOf (\ s v -> I.toUnorderedVectorListT s v))
                      runsBlock)
      , testCase "unordered, runs, every vector built"
          (allocOver 32768
                     (headOf (everyBuilt
                                (\ s v -> I.toUnorderedVectorListT s v)))
                     runsBlock)
      , testCase "ordered, transposed runs"
          (allocUnder (scaled orderedHeadFactor transposedBlock)
                      (headOf (\ s v -> I.toVectorListT s v)) transposedBlock)
      , testCase "ordered, transposed runs, element by element"
          (allocOver (scaled orderedHeadFactor transposedBlock)
                     (headOf elementwise) transposedBlock)
      , testCase "unordered, transposed runs"
          (allocUnder 32768 (headOf (\ s v -> I.toUnorderedVectorListT s v))
                      transposedBlock)
      , testCase "unordered, transposed runs, every vector built"
          (allocOver 32768
                     (headOf (everyBuilt
                                (\ s v -> I.toUnorderedVectorListT s v)))
                     transposedBlock) ]
    -- == and mapA read a broadcast of a view that skips elements without its
    -- broadcast dimensions, and an empty view at once, in under 32768 bytes.
    -- The controls compare or map every element of the broadcast and allocate
    -- more than that.
  , testGroup "== allocation"
      [ testCase "bcastmid of a scaled row"
          (allocUnder 32768 (\ x -> x == x) scaledBcastmid)
      , testCase "bcastmid of a scaled row, its vectors compared"
          (allocOver 32768 (\ x -> toVector x == toVector x) scaledBcastmid)
      , testCase "empty view" (allocUnder 32768 (\ x -> x == x) emptyView) ]
  , testGroup "mapA allocation"
      [ testCase "bcastmid of a scaled row"
          (allocUnder 32768 (\ a -> mapA (+ 1) a) scaledBcastmid)
      , testCase "bcastmid of a scaled row, its vector mapped"
          (allocOver 32768 (\ a -> VS.map (+ 1) (toVector a)) scaledBcastmid)
      , testCase "empty view"
          (allocUnder 32768 (\ a -> mapA (+ 1) a) emptyView) ]
    -- toList of an empty view returns at once too, while walking its outer
    -- dimension allocates over 32768 bytes.
  , testGroup "toList allocation"
      [ testCase "empty view"
          (allocUnder 32768 (\ a -> length (toList a)) emptyView) ]
    -- The lists of vectors of an empty view hold no vector.
  , testGroup "empty lists"
      [ testCase (vn ++ ", " ++ n) (assertBool "a vector" (null (f sh t)))
      | (vn, l@(sh, _, _, _)) <-
          [ (n, mkStrided s) | (n, s) <- degenerateShapes ]
      , let t = fst (mkArray 1 l)
      , (n, f) <- [ ("ordered", \ s v -> I.toVectorListT s v)
                  , ("unordered", \ s v -> I.toUnorderedVectorListT s v) ] ]
  , optimisedGroup "specialisation"
      $  [ testCase row (specialised row b s u) | (row, b, s, u) <- callRows ]
      ++ [ testCase "Dynamic/pad at Unboxed, not specialised"
             (unspecialisedOver (theCall "pad" (OD.opsBLarge Viewed Strided))
                                unspecialisedPadU) ]
  , optimisedGroup "fillStrided"
      $  [ testCase kind (fillUnder c) | (kind, c) <- fillCalls ]
      ++ [ testCase "Unboxed, not specialised" (fillOver unspecialisedFillU) ]
  , optimisedGroup "walks"
      $  [ testCase (family ++ "/" ++ name) (walked name bounds bs ss us)
         | (family, bs, ss, us) <- families
         , (name, bounds) <- walkBounds ]
      ++ [ testCase (family ++ "/traverseA, Storable as Unboxed")
             (storableAsUnboxed "traverseA" ss us)
         | (family, _, ss, us) <- families ]
  ]

-- The bounds on the bytes an element that an operation's calls allocate at
-- boxed, Storable and Unboxed.  Each is between what they allocate on GHC
-- HEAD, with or without -fspec-constr, and what the form that they replaced
-- allocated: a fill for reduce, the thunk that elemsT consed for traverseA,
-- lazy index lists for generate, a list for iota, and for zipWith5A vector's
-- zipWith5 at boxed, and at Storable and Unboxed the zip of the vectors that
-- toVectorT made of its arguments.
walkBounds :: [(String, (Double, Double, Double))]
walkBounds =
  [ ("reduce", (4, 4, 4)), ("traverseA", (128, 120, 120))
  , ("generate", (200, 200, 200)), ("iota", (56, 56, 56))
  , ("zipWith5A", (300, 16, 16)) ]

-- The calls of the named operation allocate under its bound at each kind.
walked :: String -> (Double, Double, Double) -> [Call] -> [Call] -> [Call]
       -> Assertion
walked name (b, s, u) bs ss us = do
  let sel = [ (kind, bound, callsNamed name cs)
            | (kind, bound, cs) <- [('B', b, bs), ('S', s, ss), ('U', u, us)] ]
  assertBool ("no call of " ++ name ++ " at " ++ [ k | (k, _, []) <- sel ])
             (all (\ (_, _, cs) -> not (null cs)) sel)
  over <- sequence
    [ (\ a -> (kind, bound, perElem a)) <$> callAlloc c
    | (kind, bound, cs) <- sel, c <- cs ]
  let bad = [ [kind] ++ " " ++ show a ++ " bytes an element, not under "
              ++ show bound
            | (kind, bound, a) <- over, a >= bound ]
  assertBool (intercalate ", " bad) (null bad)

-- The Storable call of the operation allocates at most 8 bytes an element more
-- than the Unboxed one, because Storable's reads are forced like Unboxed's.
storableAsUnboxed :: String -> [Call] -> [Call] -> Assertion
storableAsUnboxed name ss us = do
  assertBool ("no Storable or no Unboxed call of " ++ name)
             (not (null (callsNamed name ss) || null (callsNamed name us)))
  aS <- sum <$> mapM callAlloc (callsNamed name ss)
  aU <- sum <$> mapM callAlloc (callsNamed name us)
  let o = perElem (aS - aU)
  assertBool (show o ++ " bytes an element over Unboxed") (o <= 8)

-- The families of the specialisation benchmark, each with its boxed,
-- Storable and Unboxed calls of the large strided view.
families :: [(String, [Call], [Call], [Call])]
families =
  [ (family, b Viewed Strided, s Viewed Strided, u Viewed Strided)
  | (family, b, s, u) <-
      [ ("Dynamic", OD.opsBLarge, OD.opsSLarge, OD.opsULarge)
      , ("Ranked", OR.opsBLarge, OR.opsSLarge, OR.opsULarge)
      , ("Shaped", OS.opsBLarge, OS.opsSLarge, OS.opsULarge) ] ]

-- The calls of the specialisation benchmark's large strided view, a row a name
-- with its boxed and Storable calls and its Unboxed one, which the conversions
-- to Unboxed lack.
callRows :: [(String, Call, Call, Maybe Call)]
callRows =
  [ (family ++ "/" ++ name, b, s, listToMaybe (callsNamed name us))
  | (family, bs, ss, us) <- families
  , b@(Call name _ _ _ _) <- bs
  , s <- callsNamed name ss ]

-- The calls of the named operation.
callsNamed :: String -> [Call] -> [Call]
callsNamed name cs = [ c | c@(Call m _ _ _ _) <- cs, m == name ]

-- The one call of the named operation.  Fails if there is none or more than
-- one.
theCall :: String -> [Call] -> Call
theCall name cs = case callsNamed name cs of
  [c] -> c
  cs' -> error $ show (length cs') ++ " calls named " ++ name

-- Storable and Unboxed allocate at most 32 bytes an element more than boxed,
-- and boxed at most 16 more than the smaller of the two.  'boxedExempt' names
-- the operations and rows exempt from the second bound, and 'unboxedTailRows'
-- those where Unboxed is exempt from the first, if 'unboxedTailAllocates'
-- holds.
specialised :: String -> Call -> Call -> Maybe Call -> Assertion
specialised row b s mu = do
  aB <- callAlloc b
  aS <- callAlloc s
  aU <- traverse callAlloc mu
  let kinds = ("Storable", aS) : [ ("Unboxed", a) | Just a <- [aU] ]
      bad = [ kind ++ " " ++ show o ++ " bytes an element over boxed"
            | (kind, a) <- kinds
            , not (kind == "Unboxed" && unboxedTailAllocates
                   && dropWhile (/= '/') row `elem` unboxedTailRows)
            , let o = perElem (a - aB), o > 32 ]
         ++ [ "boxed " ++ show o
              ++ " bytes an element over Storable and Unboxed"
            | boxedSpecialised
            , not (any (\ e -> e `isSuffixOf` takeWhile (/= '.') row
                               || e `isSuffixOf` row)
                       boxedExempt)
            , let o = perElem (aB - minimum (map snd kinds)), o > 16 ]
  assertBool (intercalate ", " bad) (null bad)

-- The operations that compute their elements, rerank2 among them with the zip
-- it applies, and unravel.  Boxed, they exceed the bound even when specialised,
-- at each of their arms.  So does the row fromList.map, whose elements are
-- stored as the thunks of the map, while plain fromList stays bounded.  On
-- these rows the bound on Storable and Unboxed, 32 bytes an element over boxed,
-- is looser by what boxed allocates past them, up to 72 bytes an element at
-- the large strided view on GHC HEAD 10.1.20261019 (2026-10-25).  A lost
-- specialisation of 48 bytes an element, the least that the header records,
-- passes on most of them.
boxedExempt :: [String]
boxedExempt = [ "/mapA", "/traverseA", "/zipWithA", "/zipWith3A", "/zipWith4A"
              , "/zipWith5A", "/generate", "/iota", "/iterateN", "/rerank2"
              , "/unravel", "/fromList.map" ]

-- Whether the boxed modules make the copies that specialise them.
-- GHCs before 9.6.3 lack the flag that makes them.
boxedSpecialised :: Bool
#if MIN_VERSION_GLASGOW_HASKELL(9,6,3,0)
boxedSpecialised = True
#else
boxedSpecialised = False
#endif

-- The rows whose Unboxed call walks the tail of the vector, by vSum of
-- DynamicU.  They are exempt from the bound on Unboxed over boxed if
-- 'unboxedTailAllocates' holds.  On GHC 9.12.4 (2026-12-18) sumA allocated 64
-- bytes an element over boxed, sumA.word8 60.08 at Dynamic and Ranked and 40.08
-- at Shaped, and sumA.int16 40.08.  This regression was accepted for the gain
-- of the walk on later compilers.
unboxedTailRows :: [String]
unboxedTailRows = ["/sumA", "/sumA.word8", "/sumA.int16"]

-- Whether the walk of the tail allocates past the bound.  It did on GHC 9.12.4,
-- and did not on 9.14.2 or GHC HEAD 10.1.20261120.  That it does on the GHCs
-- before 9.12 is assumed, without a run.
unboxedTailAllocates :: Bool
#if MIN_VERSION_GLASGOW_HASKELL(9,14,0,0)
unboxedTailAllocates = False
#else
unboxedTailAllocates = True
#endif

-- The control, at Unboxed, allocates more than 32 bytes an element over the
-- boxed call, so the bound detects an unspecialised call.
unspecialisedOver :: Call -> Call -> Assertion
unspecialisedOver b c = do
  ab <- callAlloc b
  ac <- callAlloc c
  within False " bytes an element over boxed" 32 (perElem (ac - ab))

-- fillStrided on the large strided view of the specialisation benchmark, at
-- each kind.
fillCalls :: [(String, Call)]
fillCalls =
  [ ("boxed", Call.call "fillStrided"
                        (\ v -> I.fillStrided Call.axes 0 Call.n v)
                        (V.fromList Call.elemsLarge))
  , ("Storable", Call.call "fillStrided"
                           (\ v -> I.fillStrided Call.axes 0 Call.n v)
                           (VS.fromList Call.elemsLarge))
  , ("Unboxed", Call.call "fillStrided"
                          (\ v -> I.fillStrided Call.axes 0 Call.n v)
                          (VU.fromList Call.elemsLarge)) ]

-- The call allocates at most 16 bytes an element: 8 for the result, and none
-- for boxed elements.
fillUnder :: Call -> Assertion
fillUnder c = perElem <$> callAlloc c >>= within True " bytes an element" 16

-- The control, at Unboxed, allocates more than 16 bytes an element, so the
-- bound detects an unspecialised call.
fillOver :: Call -> Assertion
fillOver c = perElem <$> callAlloc c >>= within False " bytes an element" 16

-- The bytes per element of the calls' view.
perElem :: Int64 -> Double
perElem a = fromIntegral a / fromIntegral Call.n

-- The measure, in the named unit, is at most the bound, or, given False, over
-- it.  The latter is for a control, which shows that the bound can fail.
within :: (Ord b, Show b) => Bool -> String -> b -> b -> Assertion
within under unit bound x =
  assertBool (show x ++ unit ++ (if under then ", over " else ", not over ")
              ++ show bound)
             ((x <= bound) == under)

-- What forcing the result of the call to normal form allocates the second time,
-- as 'allocatedSecond' measures it.
callAlloc :: Call -> IO Int64
callAlloc (Call _ f x _ _) = allocatedSecond (rnf . f) x

-- The bounds on toVector, sumA, the list heads, specialisation, fillStrided
-- and the walks hold in an optimised build without profiling or coverage.
-- Other builds allocate more for each element.  An unoptimised build runs
-- these groups empty, named as not run, so that the test log shows if a GHC's
-- optimisation left the rule below unfired.  A profiled or coverage build runs
-- them and may fail them.
optimisedGroup :: String -> [Test] -> Test
optimisedGroup n ts
  | optimised = testGroup n ts
  | otherwise = testGroup (n ++ " (not run: unoptimised build)") []

-- Whether this module was optimised: the rule fires only when optimising.
optimised :: Bool
optimised = False
{-# NOINLINE optimised #-}
{-# RULES "optimised" optimised = True #-}

-- The bound on what toVector allocates, over the size of the view.  The result
-- takes 1.0 if it is not a slice of the vector.  The control, which lists the
-- transposed runs element by element, exceeds it.
toVectorFactor :: Double
toVectorFactor = 2

-- The bound on what sumA allocates, over the size of the view, if the unordered
-- list does not take the view as one block.  On these views it allocates up
-- to 2.  The control, which lists the transposed runs element by element,
-- exceeds it.  The transposed dense arrays of mainViews are taken as one block,
-- and on them sumA allocates under 16384 bytes, which listing one of them
-- element by element exceeds.
sumAFactor :: Double
sumAFactor = 4

-- The bound on what building the head of the ordered list of a transposed view
-- of runs allocates, over the size of the view.  Filling all of the view takes
-- 1.0.  The control, which lists it element by element, exceeds it.
orderedHeadFactor :: Double
orderedHeadFactor = 4

-- A bound on what sumA allocates, over the view's size, on a view of runs
-- that 'longRuns' selects.  The control, which lists the transposed runs
-- element by element, exceeds the bound.  So would sumA if it boxed each
-- element, except on the two views smaller than the bytes that 'scaled' adds.
runsSumAFactor :: Double
runsSumAFactor = 1

-- Whether the view's innermost dimension has stride 1 and an extent of 64
-- or more.  sumA builds no list of vectors but folds each run when its walk
-- reaches it.  On such a view it allocates little for each run, compared with
-- the size of the run.
longRuns :: Layout -> Bool
longRuns (sh, ts, _, _) =
  not (null ts) && last ts == 1 && last sh >= 64

-- A factor times the size of a view of Doubles, plus 32768 bytes for the
-- costs of a call, which a small view's size does not cover.
scaled :: Double -> Layout -> Int64
scaled factor (sh, _, _, _) =
  round (factor * 8 * fromIntegral (product sh)) + 32768

-- The mkStrided views of the shapes of convolutions, of the extremes and
-- of the empty views.
mainViews :: [(String, Layout)]
mainViews =
  [ (n, mkStrided s)
  | (n, s) <- convShapes ++ stretchShapes ++ degenerateShapes ]

-- The views of the stride classes, and a unit dimension of stride 0 beside
-- one of stride 1 at a non-zero offset.
otherViews :: [(String, Layout)]
otherViews =
  classViews ++ [ ("reshape1-slice-off7", ([50, 1], [1, 0], 7, 100)) ]

-- 200000 runs of 20 with a gap of 12 between them, and the same
-- transposed.
runsBlock, transposedBlock :: Layout
runsBlock = mkBlock [200000, 20] [200000, 32] 0
transposedBlock = mkCompose [20, 200000] [1, 32] 0

-- A row of 2 elements 2 apart, broadcast to 100000 rows.
scaledBcastmid :: Layout
scaledBcastmid = ([100000, 2], [0, 2], 0, 3)

-- An empty view whose outer dimension has 10^7 indices.
emptyView :: Layout
emptyView = ([10000000, 0, 1], [1, 10000000, 1], 0, 0)

-- A property checked on only one case, because each case is a view of up to
-- about two million elements.  The seed of the case is random.
testOnce :: String -> (Int -> Property) -> Test
testOnce n =
  plusTestOptions mempty { topt_maximum_generated_tests = Just 1 }
  . testProperty n
  . forAll (choose (0, maxBound))

-- The view over random elements drawn from the seed.
mkArray :: Int -> Layout -> (I.T VS.Vector Double, DS.Array Double)
mkArray seed (sh, ts, o, n) =
  let t = I.T ts o (randomVector seed n)
  in  (t, DS.A (DG.A sh t))

-- n pseudo-random integers below a million, as Doubles, so that any sum
-- of two million of them is exact whatever the order of summation.
randomVector :: Int -> Int -> VS.Vector Double
randomVector seed n =
  VS.generate n
    (\ i -> fromIntegral (mix (fromIntegral (seed + i)) `mod` 1000000))
  where mix :: Word -> Word
        mix z0 = let z1 = (z0 `xor` (z0 `shiftR` 30)) * 0xbf58476d1ce4e5b9
                     z2 = (z1 `xor` (z1 `shiftR` 27)) * 0x94d049bb133111eb
                 in  z2 `xor` (z2 `shiftR` 31)

-- The elements of the view in row-major order, each read by the strides and the
-- offset.  The offsets are listed with the outermost dimension first, and those
-- of the dimensions inside it once and shared.
reference :: Layout -> VS.Vector Double -> VS.Vector Double
reference (sh, ts, o, _) v = VS.fromListN (product sh) (map (v VS.!) offsets)
  where offsets = foldr (\ (s, t) inner -> [ i * t + j | i <- [0 .. s - 1]
                                                       , j <- inner ])
                        [o] (zip sh ts)

-- toVector, toList and the ordered list of vectors return the elements of the
-- view in order.  The unordered list has as many elements as the view and their
-- sum, which sumA returns too.  Neither list has an empty vector if the view is
-- not empty.
prop_values :: Layout -> Int -> Property
prop_values l@(sh, _, _, _) seed =
  let (t, x) = mkArray seed l
      r = reference l (I.values t)
      ordered = I.toVectorListT sh t
      unordered = I.toUnorderedVectorListT sh t
      nonEmpty vs = product sh == 0 || not (any VS.null vs)
  in  agree "toVector" (toVector x) r
      .&&. agree "toList" (VS.fromList (toList x)) r
      .&&. agree "ordered" (VS.concat ordered) r .&&. nonEmpty ordered
      .&&. sum (map VS.length unordered) === VS.length r
      .&&. sum (map VS.sum unordered) === VS.sum r .&&. nonEmpty unordered
      .&&. sumA x === VS.sum r

-- The vectors are equal.  If not, the first difference is reported, because the
-- vectors are too long to show.
agree :: String -> VS.Vector Double -> VS.Vector Double -> Property
agree what u r = counterexample (what ++ ": " ++ firstDiff) (u == r)
  where firstDiff
          | VS.length u /= VS.length r =
            "length " ++ show (VS.length u) ++ ", not " ++ show (VS.length r)
          | otherwise =
            case [ i | i <- [0 .. VS.length u - 1], u VS.! i /= r VS.! i ] of
              i : _ -> "at " ++ show i ++ ", " ++ show (u VS.! i) ++ ", not "
                ++ show (r VS.! i)
              [] -> "equal"

-- Evaluating f of the view to WHNF a second time allocates at most the bound,
-- in bytes.  The view is built and forced beforehand.  The first time can also
-- allocate a new chunk of the thread's stack.
allocUnder :: Int64 -> (DS.Array Double -> b) -> Layout -> Assertion
allocUnder bound f l = secondAlloc f l >>= within True " bytes allocated" bound

-- The same allocates more than the bound.  This is for a control, which shows
-- that the bound can fail.
allocOver :: Int64 -> (DS.Array Double -> b) -> Layout -> Assertion
allocOver bound f l = secondAlloc f l >>= within False " bytes allocated" bound

-- What evaluating f of the view to WHNF allocates the second time, as
-- 'allocatedSecond' measures it.
secondAlloc :: (DS.Array Double -> b) -> Layout -> IO Int64
secondAlloc f l@(sh, ts, _, _) = do
  let (t, x) = mkArray 1 l
  _ <- evaluate (sum sh + sum ts + VS.length (I.values t))
  _ <- evaluate x
  allocatedSecond f x

-- The listing that a fill replaced: the elements one by one into a vector, with
-- the spine of their list forced first.
elementwise :: [Int] -> I.T VS.Vector Double -> [VS.Vector Double]
elementwise sh t =
  let xs = I.toListT sh t in length xs `seq` [I.vFromListN (length xs) xs]

-- The list with every vector in it built before it is returned, as if it were
-- not lazy.
everyBuilt :: ([Int] -> I.T VS.Vector Double -> [VS.Vector Double])
           -> [Int] -> I.T VS.Vector Double -> [VS.Vector Double]
everyBuilt f sh t = let vs = f sh t in foldr seq () vs `seq` vs

-- The head of a list of vectors of the array.
headOf :: ([Int] -> I.T VS.Vector Double -> [VS.Vector Double])
       -> DS.Array Double -> VS.Vector Double
headOf f (DS.A (DG.A sh t)) = case f sh t of
  v : _ -> v
  [] -> error "headOf: an empty list"

-- The natural strides of a dense array of the given shape.
natural :: [Int] -> [Int]
natural sh = drop 1 (I.getStridesT sh)

swapLast2 :: [a] -> [a]
swapLast2 xs = case reverse xs of
  a : b : r -> reverse (b : a : r)
  _ -> xs

-- A dense array with its two innermost dimensions transposed, as the
-- gather of a convolution merges them in; the shape listed is the dense
-- one.
mkStrided :: [Int] -> Layout
mkStrided sh = (swapLast2 sh, swapLast2 (natural sh), 0, product sh)

-- The dims rs of a view at offset 0 with non-negative strides ts
-- reversed: those strides negated, and the offset where the reversed
-- index map starts.
reverseDims :: [Int] -> [Int] -> [Int] -> ([Int], Int)
reverseDims rs sh ts =
  ( [ if r `elem` rs then negate t else t | (r, t) <- zip [0 ..] ts ]
  , sum [ (n - 1) * t
        | (r, (n, t)) <- zip [0 :: Int ..] (zip sh ts), r `elem` rs ] )

-- mkStrided's view with the dimensions rs reversed, so that the strides have
-- mixed signs, or are all negative if rs are all the dimensions.
mkRevSome :: [Int] -> [Int] -> Layout
mkRevSome rs dsh = let (sh, ts, _, n) = mkStrided dsh
                       (ts', o) = reverseDims rs sh ts
                   in  (sh, ts', o, n)

mkRev :: [Int] -> Layout
mkRev dsh = mkRevSome [0 .. length dsh - 1] dsh

-- The given shape with its innermost dimension broadcast, at stride 0,
-- over a dense source of the outer dimensions.
mkBcast :: [Int] -> Layout
mkBcast sh = (sh, natural (init sh) ++ [0], 0, product (init sh))

-- mkStrided's view with a dimension of extent b at stride 0 inserted
-- after the outermost.
mkBcastmid :: Int -> [Int] -> Layout
mkBcastmid b dsh = case mkStrided dsh of
  (s0 : srest, t0 : trest, _, n) -> (s0 : b : srest, t0 : 0 : trest, 0, n)
  _ -> error "mkBcastmid: a scalar"

-- A dense array reshaped with a unit innermost dimension appended, which
-- gets stride 0.
mkReshape1 :: [Int] -> Layout
mkReshape1 dsh = mkBcast (dsh ++ [1])

-- The same over mkStrided's view.
mkReshape1Strided :: [Int] -> Layout
mkReshape1Strided dsh = let (sh, ts, o, n) = mkStrided dsh
                        in  (sh ++ [1], ts ++ [0], o, n)

-- mkStrided's view cut out of an enclosing dense array two larger in
-- every dimension, at offset 1 in each.
mkSliced :: [Int] -> Layout
mkSliced dsh = let es = natural (map (+ 2) dsh)
               in  (swapLast2 dsh, swapLast2 es, sum es,
                    product (map (+ 2) dsh))

-- The patches of a dense [h, w] image, [oh, ow, kw, kh], for a window
-- stride s and a kernel dilation d, 1 unless listed: the strides repeat
-- the image's, so the view reads elements more than once.
mkWindow :: [Int] -> Layout
mkWindow [h, w, kh, kw] = mkWindow [h, w, kh, kw, 1, 1]
mkWindow [h, w, kh, kw, s, d] =
  let spanOf k = (k - 1) * d + 1
  in  ( [(h - spanOf kh) `div` s + 1, (w - spanOf kw) `div` s + 1, kw, kh]
      , [s * w, s, d, d * w], 0, h * w )
mkWindow sh = error ("mkWindow: " ++ show sh)

-- mkWindow over an image of c channels, the channel axis after the output
-- positions.
mkWindowChannels :: [Int] -> Layout
mkWindowChannels [h, w, c, kh, kw] =
  ([h - kh + 1, w - kw + 1, c, kw, kh], [w, 1, h * w, 1, w], 0, c * h * w)
mkWindowChannels sh = error ("mkWindowChannels: " ++ show sh)

-- Rows with a gap of one element between them, each a contiguous run over the
-- other dimensions.
mkRuns :: [Int] -> Layout
mkRuns sh@(rows : inner) = let run = product inner
                           in  (sh, (run + 1) : natural inner, 0,
                                rows * (run + 1))
mkRuns sh = error ("mkRuns: " ++ show sh)

-- A dense array of shape esh cut to shape sh at offset o.
mkBlock :: [Int] -> [Int] -> Int -> Layout
mkBlock sh esh o = (sh, natural esh, o, product esh)

-- mkBlock at offset 0 with the dims rs reversed.
mkFlipIn :: [Int] -> [Int] -> [Int] -> Layout
mkFlipIn rs sh esh = let (ts, o) = reverseDims rs sh (natural esh)
                     in  (sh, ts, o, product esh)

mkFlip :: [Int] -> [Int] -> Layout
mkFlip rs sh = mkFlipIn rs sh sh

-- The given strides at offset o over the shortest vector they fit.
mkCompose :: [Int] -> [Int] -> Int -> Layout
mkCompose sh ts o =
  (sh, ts, o, o + sum [ (s - 1) * t | (s, t) <- zip sh ts, t > 0 ] + 1)

-- Shapes for mkStrided: the patch tensors of convolutions, [outH, outW, Cin,
-- KH, KW], the patches of one position, [Cin, KH, KW], and two shapes of rank
-- 4.
convShapes :: [(String, [Int])]
convShapes =
  [ ("cnn-L1-6x6-c1",       [6, 6, 1, 3, 3])
  , ("cnn-L1-12x12-c1",     [12, 12, 1, 3, 3])
  , ("cnn-L1-24x24-c1",     [24, 24, 1, 3, 3])
  , ("cnn-L2-24x24-c32",    [24, 24, 32, 3, 3])
  , ("cnn-slice-c32",       [32, 3, 3])
  , ("lenet-L1-28-c1-k5",   [28, 28, 1, 5, 5])
  , ("lenet-slice-c6-k5",   [6, 5, 5])
  , ("cifar-L2-16-c64-k3",  [16, 16, 64, 3, 3])
  , ("vgg-14-c512-k3",      [14, 14, 512, 3, 3])
  , ("alexnet-L1-55-c3-k11",[55, 55, 3, 11, 11])
  , ("alexnet-L2-27-c48-k5",[27, 27, 48, 5, 5])
  , ("gather48-src-50",     [50, 3, 3, 50])
  , ("conv1d-24",           [24, 3, 3, 24])
  ]

-- Shapes for mkStrided at the extremes of rank, aspect and extent.
stretchShapes :: [(String, [Int])]
stretchShapes =
  [ ("stretch-rank10",      [3,3,3,3,3,3,3,3,3,3])
  , ("stretch-wide-2xM",    [2, 900000])
  , ("stretch-primes",      [97, 89, 29])
  , ("stretch-bigstride",   [3, 3, 200000])
  , ("stretch-square-1341", [1341, 1341])
  , ("stretch-r5-8x432",    [8, 8, 8, 8, 432])
  , ("stretch-inner1",      [1, 500000])
  , ("stretch-tall-Mx2",    [900000, 2])
  , ("stretch-coprime-r7",  [2, 3, 5, 7, 11, 13, 2])
  , ("stretch-rank12",      [2,2,2,2,2,2,2,2,2,2,2,2])
  , ("stretch-tab7MB",      [900, 2, 1000])
  , ("stretch-pow2stride",  [54, 64, 512])
  , ("stretch-inner256",    [7, 256, 977])
  ]

-- Shapes for mkStrided whose views are empty: [0, 100000] and [100000, 0].
degenerateShapes :: [(String, [Int])]
degenerateShapes =
  [ ("degenerate-m0",      [100000, 0])
  , ("degenerate-sinner0", [0, 100000])
  ]

-- The views of the stride classes, by the generators above.
classViews :: [(String, Layout)]
classViews =
  [ (n, mkRev s)
  | (n, s) <- [ ("rev-cnn-L1-24x24-c1", [24, 24, 1, 3, 3])
              , ("rev-gather48-src-50", [50, 3, 3, 50])
              , ("rev-primes",          [97, 89, 29]) ] ]
  ++ [ (n, mkRevSome rs s)
     | (n, rs, s) <- [ ("revsome-inner-primes", [2],    [97, 89, 29])
                     , ("revsome-outer-g48",    [0],    [50, 3, 3, 50])
                     , ("revsome-mid-cnn-L2",   [1, 2], [24, 24, 32, 3, 3]) ] ]
  ++ [ (n, mkBcast s)
     | (n, s) <- [ ("bcast-inner8",   [64, 100, 8])
                 , ("bcast-inner900", [50, 40, 900])
                 , ("bcast-tall-Mx2", [900000, 2])
                 , ("bcast-src8",     [8, 225000])
                 , ("bcast-src64",    [64, 28125])
                 , ("bcast-src512",   [512, 3515]) ] ]
  ++ [ (n, mkBcastmid b s)
     | (n, b, s) <- [ ("bcastmid-c32-cnn", 32, [24, 24, 3, 3])
                    , ("bcastmid-primes",  89, [97, 29])
                    , ("bcastmid-b200k",   200000, [3, 3])
                    , ("bcastmid-block150k", 4, [3, 300, 500])
                    , ("edge-bcastmid-b0", 0, [3, 3])
                    , ("edge-bcastmid-b0-deep", 0, [2, 3, 3])
                    , ("edge-bcastmid-b2", 2, [3, 3])
                    , ("edge-bcastmid-b3", 3, [3, 3])
                    , ("edge-bcastmid-b5", 5, [3, 3]) ] ]
  ++ [ (n, mkReshape1 s)
     | (n, s) <- [ ("reshape1-500k", [500000])
                 , ("reshape1-r3",   [100, 50, 36])
                 , ("reshape1-rank10", [3,3,3,3,3,3,3,3,3,3]) ] ]
  ++ [ ("reshape1-strided-r3", mkReshape1Strided [100, 50, 36]) ]
  ++ [ (n, mkSliced s)
     | (n, s) <- [ ("slice-cnn-L2-24x24-c32", [24, 24, 32, 3, 3])
                 , ("slice-primes",           [97, 89, 29])
                 , ("slice-coprime-r7",       [2, 3, 5, 7, 11, 13, 2]) ] ]
  ++ [ (n, mkWindow s)
     | (n, s) <- [ ("window-28x28-k5",      [28, 28, 5, 5])
                 , ("window-224x224-k3",    [224, 224, 3, 3])
                 , ("window-64x64-k1x9",    [64, 64, 1, 9])
                 , ("window-128x128-k7",    [128, 128, 7, 7])
                 , ("window-224x224-k3-s2", [224, 224, 3, 3, 2, 1])
                 , ("window-224x224-k3-d2", [224, 224, 3, 3, 1, 2]) ] ]
  ++ [ (n, mkWindowChannels s)
     | (n, s) <- [ ("window-64x64-c16-k3", [64, 64, 16, 3, 3])
                 , ("window-32x32-c64-k3", [32, 32, 64, 3, 3]) ] ]
  ++ [ (n, mkCompose s ts 0)
     | (n, s, ts) <- [ ("scaled-super-r3", [40, 50, 30], [4547, 91, 3])
                     , ("scaled-rank1-m1", [300000], [5])
                     , ("scaled-r5", [3,5,7,11,13], [14245,2849,407,37,3]) ] ]
  -- One run length for each route of the fill at Storable Doubles: stepped at
  -- an even length and at an odd one, and copied whole, from the fill's copy
  -- threshold on.  A longer run of each kind takes the same route.  Then runs
  -- of two dimensions.
  ++ [ (n, mkRuns s)
     | (n, s) <- [ ("runs-2",        [900000, 2])
                 , ("runs-3",        [600000, 3])
                 , ("runs-64",       [28125, 64])
                 , ("runs-r3-48x30", [1250, 48, 30]) ] ]
  ++ [ (n, mkFlip rs s)
     | (n, rs, s) <- [ ("flip-whole-square", [0, 1], [1341, 1341])
                     , ("flip-last-c32",     [4],    [24, 24, 32, 3, 3])
                     , ("flip-last-rows",    [1],    [18750, 96]) ] ]
  ++ [ (n, mkFlipIn rs s e)
     | (n, rs, s, e) <- [ ("flip-inner-gap64", [1], [2048, 64], [2048, 128])
                        , ("flip-outer-gap64", [0], [2048, 64], [2048, 128]) ] ]
  ++ [ (n, mkBlock s e o)
     | (n, s, e, o) <- [ ("block-run64-gap1",  [2048, 64],   [2048, 65],   0)
                       , ("block-run64-gap64", [2048, 64],   [2048, 128],  0)
                       , ("block-run64-page",  [2048, 64],   [2048, 512],  0)
                       , ("block-run64-off7",  [2048, 64],   [2048, 128],  7)
                       , ("block-r3-vol64",    [64, 64, 64], [72, 72, 72], 0)
                       ] ]
  ++ [ (n, mkCompose s ts 0)
     | (n, s, ts) <- [ ("small-row96",    [4, 96],    [97, 1])
                     , ("small-patch-k5", [6, 5, 5],  [25, 1, 5])
                     , ("small-bcast32",  [8, 32],    [1, 0])
                     , ("small-flat64",   [4, 1, 64], [64, 0, 1])
                     , ("small-patch-r5", [2, 2, 4, 4, 4], [20, 4, 1, 20, 4])
                     ] ]
  ++ [ (n, mkCompose s ts o)
     | (n, s, ts, o) <-
         [ ("compose-rev-bcast",   [64, 100, 8],   [-100, -1, 0], 6399)
         , ("compose-slice-bcast", [64, 100, 8],   [100, 1, 0],   7)
         , ("compose-zero-mid",    [200, 90, 100], [0, 1, 0],     0)
         , ("compose-scalar",      [1200, 1500],   [0, 0],        0)
         , ("compose-bcast-nest",  [25, 25, 48, 10, 6],
            [39233, -1268, 17, 1, 0], 30432)
         , ("compose-bcast-wide",  [4, 5, 5, 5, 5, 6, 120],
            [7564, -1466, 287, 55, 10, 1, 0], 5864) ] ]

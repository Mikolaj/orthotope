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

-- pad and fillStrided on the specialisation benchmark's large strided view at
-- Unboxed, from a module the specialiser does not run in.  pad's call passes
-- its element dictionary at run time.  fillStrided's goes through a copy
-- compiled for any vector and element type, as a client's call reached the
-- library's own before fillStrided had a pragma, and passes both dictionaries.
-- They are the controls of BenchViewsTest's bounds on what Storable and Unboxed
-- calls allocate over boxed ones and on what fillStrided allocates.
{-# OPTIONS_GHC -fno-specialise #-}
module Unspecialised (unspecialisedPadU, unspecialisedFillU) where

import qualified Data.Array.DynamicU as DU
import qualified Data.Array.Internal as I
import qualified Data.Vector.Unboxed as VU

import Call (Call(..))
import qualified Call

unspecialisedPadU :: Call
unspecialisedPadU =
  Call.call "pad" (\ a -> DU.pad [(0, 1), (1, 1)] 0 a)
            (DU.transpose [1, 0] (DU.fromList [500, 400] Call.elemsLarge))

unspecialisedFillU :: Call
unspecialisedFillU =
  Call.call "fillStrided" polymorphicFill (VU.fromList Call.elemsLarge)

{-# NOINLINE polymorphicFill #-}
polymorphicFill :: (I.Vector v, I.VecElem v a) => v a -> v a
polymorphicFill v = I.fillStrided Call.axes 0 Call.n v

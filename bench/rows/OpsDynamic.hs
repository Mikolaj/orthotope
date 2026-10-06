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

-- The operations of the three Dynamic modules on a view, as one list for each
-- vector kind and size.  The sizes are the large, the shape [400, 500]; the
-- small, [3, 3], the least at which window keeps every dimension of more than
-- one element; and the empty, [0, 3].
{-# LANGUAGE CPP #-}
{-# LANGUAGE DataKinds #-}
{-# LANGUAGE KindSignatures #-}
{-# LANGUAGE RecordWildCards #-}
module OpsDynamic ( opsBLarge, opsSLarge, opsULarge
                  , opsBSmall, opsSSmall, opsUSmall
                  , opsBEmpty, opsSEmpty, opsUEmpty ) where

import Data.Complex (Complex (..))
import Data.Foldable (fold)
import Data.Functor.Identity (Identity (..))
import Data.Int (Int16, Int64)
import Data.Monoid (Sum (..))
import Data.Word (Word8)
import GHC.TypeLits (Nat)

import qualified Data.Array.Dynamic as B
import qualified Data.Array.DynamicS as S
import qualified Data.Array.DynamicU as U

import Data.Array.Convert (convert, convertE)
import qualified Data.Array.Internal as I
import qualified Data.Array.Ranked as RB
import qualified Data.Array.RankedS as RS
import qualified Data.Array.RankedU as RU
import qualified Data.Array.Shaped as SB
import qualified Data.Array.ShapedS as SS
import qualified Data.Array.ShapedU as SU
import qualified Data.Array.Internal.Dynamic as IB
import qualified Data.Array.Internal.DynamicG as DG
import qualified Data.Array.Internal.DynamicS as IS
import qualified Data.Array.Internal.DynamicU as IU

import Call ( Call (..), Form (..), Opaque (..), Size (..), View (..), call
            , callOnce, elemsFrom, sizeEmpty, sizeLarge, sizeSmall, whole )

-- The shapes of the Shaped arrays that the lists convert to: that of the view,
-- with the size's rows and columns, and one of a single row of the size's
-- elements.  They are named here because the C preprocessor must not see them
-- after an apostrophe.
type ShD (r :: Nat) (c :: Nat) = '[r, c]
type FlatD (n :: Nat) = '[n]

#define FAMILY_OPS "dynamic-ops.inc"

#define SHD (ShD ROWS COLS)

#define ROWS 400
#define COLS 500
#define FLATD (FlatD 200000)
#define SIZE sizeLarge

#define OPSB opsBLarge
#define OPSS opsSLarge
#define OPSU opsULarge
#include "kinds.inc"

#undef SIZE
#undef FLATD
#undef COLS
#undef ROWS
#define ROWS 3
#define COLS 3
#define FLATD (FlatD 9)
#define SIZE sizeSmall

#define OPSB opsBSmall
#define OPSS opsSSmall
#define OPSU opsUSmall
#include "kinds.inc"

#undef SIZE
#undef FLATD
#undef COLS
#undef ROWS
#define ROWS 0
#define COLS 3
#define FLATD (FlatD 0)
#define SIZE sizeEmpty

#define OPSB opsBEmpty
#define OPSS opsSEmpty
#define OPSU opsUEmpty
#include "kinds.inc"

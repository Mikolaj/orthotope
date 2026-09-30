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

{-# LANGUAGE CPP #-}
-- Helpers of the test modules.
module Views(testPropertyN, assertThrowsIn, assertCalledFrom, genShape) where

import Control.DeepSeq (NFData, deepseq)
import Control.Exception (ErrorCall (..), catch, evaluate)
#if MIN_VERSION_base(4,21,0)
import Control.Exception (ExceptionWithContext (..), tryWithContext)
import Control.Exception.Context (displayExceptionContext)
#else
import Control.Exception (try)
#endif
import Test.Framework (Test, TestOptions' (..), plusTestOptions)
import Test.Framework.Providers.QuickCheck2 (testProperty)
import Test.HUnit (Assertion, assertEqual, assertFailure)
import Test.QuickCheck (Gen, Testable, choose, vectorOf)

-- A property checked on a thousand cases rather than the default hundred.
-- The count is fixed here, so --maximum-generated-tests does not raise it.
testPropertyN :: Testable p => String -> p -> Test
testPropertyN name =
  plusTestOptions mempty { topt_maximum_generated_tests = Just 1000 }
    . testProperty name

-- Evaluating the value to WHNF fails with an error whose message has the name
-- before its first colon.  s is the label of the assertion.  All of the message
-- is evaluated, so that an error in its text fails the assertion.
assertWhnfThrowsIn :: String -> String -> a -> Assertion
assertWhnfThrowsIn s f a = catch (evaluate a >> assertFailure s)
                                 (\ (ErrorCall e) ->
                                   length e `seq` assertEqual s f (nameIn e))

-- Forcing the value to normal form fails as in assertWhnfThrowsIn.
assertThrowsIn :: (NFData a) => String -> String -> a -> Assertion
assertThrowsIn s f a = assertWhnfThrowsIn s f (a `deepseq` a)

-- Forcing the value to normal form fails with an error whose outermost
-- call-stack frame is a call of the function f from the module m.
assertCalledFrom :: (NFData a) => String -> String -> a -> Assertion
assertCalledFrom m f a = do
  s <- stackOf (evaluate (a `deepseq` ()))
  assertEqual f [(f, m)] (take 1 (reverse (calls s)))
  where
    -- A frame's line: "  index, called at FILE:LINE:COLUMN in PACKAGE:MODULE".
    calls s = [ (g, drop 1 (dropWhile (/= ':') (last (words at))))
              | l <- lines s, (g, at) <- [break (== ',') (dropWhile (== ' ') l)]
              , take 11 at == ", called at" ]

-- The call stack of the error the action fails with, as text: in the
-- exception's context from base 4.21 on, and in the error before that.
stackOf :: IO () -> IO String
#if MIN_VERSION_base(4,21,0)
stackOf act = either stack (const "no error") <$> tryWithContext act
  where stack (ExceptionWithContext c (ErrorCall _)) = displayExceptionContext c
#else
stackOf act = either stack (const "no error") <$> try act
  where stack (ErrorCallWithLocation _ loc) = loc
#endif

-- The part of an error message before its first colon: the name of the
-- function that failed.
nameIn :: String -> String
nameIn = takeWhile (/= ':')

genShape :: Int -> Gen [Int]
genShape r = do
  r' <- choose (0, r)
  vectorOf r' (choose (0, 4))

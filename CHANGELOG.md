## Changes

#### 0.1.0.0

- Initial version

#### 0.1.0.1

- Relax base library constraints

#### 0.1.1.0

- Remove toArrayG function and add some documentation

#### 0.1.8.0

- Various bugfixes, speedups and the new internal operations toVectorListT and toUnorderedVectorListT

#### 0.2.0.0

- These changes break the API:
  - A Shape constraint on the NFData instance of Shaped arrays, on the Convert instances between Shaped arrays and on the result of Shaped window
  - A KnownNat constraint on the extent ShapedG's stretchOuter stretches to
  - The constraint 1 <= p on Ranked rotate
  - The shape or rank before the vector and element types among the type variables of the Ranked and Shaped operations, as issue 11 (https://github.com/augustss/orthotope/issues/11) asked
  - Among the type variables, the output rank first in RankedG, RankedS and RankedU reshape and every Ranked window, the functor of the boxed traverseA after the element types and the vector type of RankedG rerank2, and of pad in the generic modules, before them
  - rerank2 of Shaped, ShapedS and ShapedU for two arrays that need agree only in the n outer dimensions, as ShapedG has it: its type variables are n i1 i2 o sh1 sh2 r a b c, and the shape of the second array no longer follows from that of the first
  - A boxed outer array in RankedU and ShapedU ravel and unravel
  - In Data.Array.Internal, isCanonicalT and revDropWhile removed and a second shape for equalT
  - In Data.Array.Internal, padT returning the padded T alone, and its argument when it pads nothing; and toVectorListT of an empty array returning []
  - In Data.Array.Internal, the new Vector methods vEmpty and vForce, and the list instance of Vector keeping the class's contracts in vFromListN, vSlice and vUpdate
- Many bugfixes; stricter checks of arguments, with documented failures, uniformly worded errors that name the operation and the shapes they reject, and HasCallStack on the operations that check; fewer constraints on some operations and instances; defaults of most older Vector methods, for an instance over the vector package; and many helper operations added and exposed in Data.Array.Internal
- convertE's Left messages name convert; allSameA of a broadcast NaN is False, and of a boxed broadcast of an undefined element fails, as allSame of its list does; and iota converts each index to the element type rather than counting in that type, so for Word8 past 255 it gives as many elements as its shape, wrapped, and for Float past 2^24 the nearest value to each index, and it stores each element evaluated
- fromList and Shaped concatOuter fail on a list longer than they need, an infinite one included, and Shaped concatOuter returns the empty array of any number of arrays of outer extent 0
- mapA applies its function only to the elements of the array, where it mapped the whole vector whenever that was no longer than the array; so it is faster on broadcasts and on overlapping windows of part of a longer vector, and slower on some views that, broadcast dimensions aside, have more elements than their vector, as a window over a stride can; and its result on a view that reads one part of a longer vector whole, as a transposed slice can, keeps the layout of the view, where it had the linearization order, so that toVector copies it and sumA can round differently
- Operations and exported names some array modules had are added to their siblings that lacked them, save the generic modules' VecElem, the Storable and Unboxed modules' Unbox, and the Storable modules' Storable and bitcast; and so are conversions from RankedS to DynamicS, from ShapedS to RankedS, between DynamicU, RankedU and ShapedU, and between the Storable and the Unboxed arrays of each type variant
- Folds and == in the order of the vector:
  - sumA, productA, maximumA, minimumA, anyA, allA and allSameA fold more views, reversed and broadcast ones among them, in the order of their vector, which can change the rounding and overflow of a sum or a product
  - Folding in the order of the vector can change a maximum or a minimum where an element is NaN or elements compare equal, as 0.0 and -0.0 do, and which elements it compares with an Ord that can fail
  - Folding in the order of the vector can change whether anyA, allA and allSameA of a boxed array throw on an undefined element, so allSameA can disagree with allSame of its list on a transposed or reversed view
  - == of two views of the same strides compares the parts they read whole in the order of their vectors, so on a boxed array or at DoNotUnboxLazy it can throw on an undefined element where compare returns, and return False where compare and 0.1.8.0's == throw
- rnf of an array of the boxed modules Dynamic, Ranked and Shaped forces only the elements of the view, and convert converts only the part of the vector a view reads
- The Arbitrary instances of the Dynamic and Ranked arrays generate empty arrays too, about one in ten, and no longer fail at high ranks, where the product of the extents could wrap
- These operations return their argument, a view of a part of it or a view of their function's result uncopied: normalize where one part of the vector has the elements in the linearization order, pad with no padding, append with an array of outer extent 0, update with no updates, concatOuter and ravel of one array, rerank and rerank2 over one outer index, and rotate with k = 1 or along a dimension the array broadcasts; the new force copies an array out of the vectors it shares, and it clashes with the force of Control.DeepSeq where both are imported unqualified
- On arrays of differing shapes, the errors of ravel, rerank and rerank2 name the first array's shape and the first that differs
- rev fails on a dimension given twice, which it reversed once
- broadcast fails where an extent of the array is not that of the dimension it is put into, where it checked only that the numbers of elements agree
- prettyShow keeps the lines of an element in their places to one another, where it moved the shorter ones to the right
- What operations hand on for an element:
  - reduce, sumA, productA, maximumA, minimumA, anyA, allA, toList, foldrA, traverseA, convert to boxed, mapA and the zips of Storable arrays hand on each element read and forced to weak head normal form rather than a thunk holding the vector
  - mapA and the zips of Unboxed arrays, and their toList, foldrA and traverseA on a view that no slice serves, hand on the element evaluated for a primitive representation and as stored for DoNotUnboxLazy rather than a thunk holding the vector
  - On a view that no slice serves, toList, foldrA and traverseA of boxed arrays hand on the element stored rather than a thunk of the read
  - reduce stores the element of its result evaluated, at boxed arrays too, so where the function fails, forcing the array does, and the array does not keep the vector it was reduced from alive
  - So a Storable type whose peek can fail fails at the reads above and at some copies, as README's Evaluation section says
  - A copy of an Unboxed view broadcast along its innermost dimension forces a DoNotUnboxLazy element
- Many speedups
- Vector methods and fillStrided:
  - The new Vector methods vUnsafeIndex, vUnsafeSlice, vUnsafeFillStrided, vUnsafeConcatN, vUnsafeConcatViewsN, vConcatPadN, vUnsafeWithElem, vRnfSlice, vUnsafeUpdateOwned, vFromListExactN, vMapStrided, vZipWithStrided, vZipWith3Strided, vZipWith4Strided, vZipWith5Strided and vGenerate', with defaults, some of them only for an instance over the vector package
  - The new function fillStrided, which checks the contract of vUnsafeFillStrided before calling it
  - The new function checkedT, which checks a view built by hand against the contract of the type T
  - The vector instances of vUnsafeIndex, vUnsafeSlice, vUnsafeFillStrided, vUnsafeConcatViewsN, vConcatPadN, vUnsafeWithElem, vRnfSlice, vMapStrided and the four zips of views, and the Storable and Unboxed ones of vUnsafeConcatN, do not check bounds and the operations use them, so a call that breaks a method's contract, or a view built by hand or by a generic traversal that reaches outside its vector, can corrupt memory unless vector's unsafe checks are on
- The new Shape method emptyP and Padded method unpadded, with defaults, which Data.Array.Internal.Shape exports and Data.Array.Shape does not
- The library depends on primitive, and on vector from 0.13.0.0
- permute, of Data.Array.Internal, is strict in the spine of its result and in every element it selects, where it was map (xs !!)
- Checks of shapes and ranks:
  - The Shape class rejects the shapes its documentation describes, some with an extent of 0 among them, where it computed sizes modulo 2^64
  - The Dynamic and Ranked operations fail on a shape whose size is past maxBound
  - transpose, stride and rev of Shaped arrays no longer apply the Shape class's check to their type-level permutation, strides or dimensions, while transpose, pad, rotate, stretchOuter and window of Shaped arrays apply it to the shape they make
  - convertE to a Shaped array of a shape the Shape class rejects returns a Left rather than throwing, and to one of another shape a Left showing both shapes
  - The new Shape method natsP and function listP return the numbers of a type-level list without the Shape class's check, and the new Shape method validP and function validShape whether a shape passes it
  - The Shaped operations fail on a type-level number past maxBound and the Ranked operations on a rank past maxBound, which iota, iterateN, index, concatOuter, pad, rotate and slice of Shaped arrays, and the Ranked operations, took modulo 2^64
  - convertE to a rank past maxBound returns Left

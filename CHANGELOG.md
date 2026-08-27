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
  - A Shape constraint is added to the NFData instance of boxed Shaped arrays, to the Convert instances that change the kind of vector of a Shaped array and to the result of Shaped window
  - A KnownNat constraint is added to the extent that ShapedG's stretchOuter stretches to
  - The constraint 1 <= p is added to Ranked rotate
  - The shape or rank comes before the vector and element types among the type variables of the Ranked and Shaped operations, as issue 11 (https://github.com/augustss/orthotope/issues/11) asked
  - Among the type variables, the output rank comes first in RankedG, RankedS and RankedU reshape and in every Ranked window, the functor of the boxed traverseA comes after the element types, and the vector type of RankedG rerank2, and of pad in the generic modules, comes before the element types
  - rerank2 of Shaped, ShapedS and ShapedU takes two arrays that need agree only in the n outer dimensions, as ShapedG's does: its type variables are n i1 i2 o sh1 sh2 r a b c, and the shape of the second array no longer follows from that of the first
  - In RankedU and ShapedU, ravel takes and unravel returns a boxed outer array
  - In Data.Array.Internal, isCanonicalT and revDropWhile are removed, equalT takes a second shape, padT returns the padded array alone, and its argument where it pads nothing, and toVectorListT and toUnorderedVectorListT return no vector for an empty array
  - The Vector class, in Data.Array.Internal, has the new methods vEmpty and vForce, and its list instance keeps the class's contracts in vFromListN, vSlice and vUpdate
- Stricter checks:
  - Arguments are checked more strictly: the failures are documented, the errors are uniformly worded and name the operation and the shapes rejected, and the operations that check have HasCallStack
  - fromList fails on an infinite list, where it did not return
  - rev fails on a dimension given twice, where it reversed the dimension once
  - broadcast fails where an extent of the array is not that of the dimension it is put into, where it checked only that the numbers of elements agree
  - The Shape class rejects a shape with an extent or a size past maxBound, and some shapes with an extent of 0, as '[0,2^62,4]; the Shaped operations fail on a shape it rejects and on any type-level number past maxBound, the Dynamic and Ranked operations on a shape whose size is past maxBound, and the Ranked ones on a rank past maxBound; such numbers were taken modulo 2^64
  - convertE returns a Left on conversion to a Shaped array of a shape the Shape class rejects or to a rank past maxBound
- Other changes of behaviour:
  - iota converts each index to the element type, where it counted in that type; so a Word8 iota past 255 has as many elements as its shape, the values wrapped, and a Float iota past 2^24 has the nearest value to each index; it also stores each element evaluated
  - mapA applies its function only to the elements of the array, where it mapped the whole vector whenever the vector was no longer than the array; so it is faster on broadcasts and on overlapping windows of part of a longer vector, and slower on some views that, broadcast dimensions aside, have more elements than their vector, as a window over a stride can; and its result on a view that reads one part of a longer vector whole, as a transposed slice can, keeps the layout of the view, where it had the linearization order, so that toVector copies it and sumA can round differently
  - toList, foldrA, traverseA and convert to boxed of a Storable array, and the zips of one whose vector holds one element, hand on each element read and forced to weak head normal form rather than a thunk holding the vector, so on a type whose peek can fail they can fail where they did not
  - rnf of an array of the boxed modules Dynamic, Ranked and Shaped forces only the elements of the view
  - convert converts only the elements of the view
  - rnf of a boxed array, convert and == can build in full a view that skips elements and reads others more than once, as a window over a stride does, and so take memory for all its elements where they did not
  - reduce stores the element of its result evaluated, at boxed arrays too, so where the function fails, forcing the array does, and the array does not keep the vector it was reduced from alive
  - prettyShow keeps the lines of an element in their places to one another, where it moved the shorter ones to the right
  - permute, of Data.Array.Internal, is strict in the spine of its result and in every element it selects, where it was map (xs !!)
  - The Arbitrary instances of the Dynamic and Ranked arrays generate empty arrays too, about one in ten, and no longer fail at high ranks, where the product of the extents could wrap
  - allSameA of a broadcast NaN is False, and of a boxed broadcast of an undefined element it fails, as allSame of its list does
  - allSameA compares the elements of a transposed dense array in the order of their vector, so on a boxed array with an undefined element it can disagree with allSame of its list
  - Where two views of the same strides access every element of one part of their vectors, == compares the two parts in the order of the vectors, so on an undefined element it can throw where compare returns, and return False where compare and the == of 0.1.8.0 throw
  - pad, append, update, concatOuter, ravel, rerank, rerank2 and rotate return, in some cases, their argument, a view of it or a view of their function's result, uncopied, and toVector and normalize share the vector of the array in more cases
- Additions:
  - force, which copies an array out of the vectors it shares, and which clashes with the force of Control.DeepSeq where both are imported unqualified
  - Operations and exported names that some array modules had and their siblings lacked are added to those siblings, except the generic modules' VecElem, the Storable and Unboxed modules' Unbox, and the Storable modules' Storable and bitcast
  - Conversions from RankedS to DynamicS, from ShapedS to RankedS, between DynamicU, RankedU and ShapedU, and between the Storable and the Unboxed arrays of each type variant
  - The Shape methods natsP and validP, the functions natT and listP, and the function validShape, which returns whether a shape passes the Shape class's check
  - A default for vFromListN, and the Vector methods vFromListExactN and vUnsafeWithElem, with defaults
  - The function checkedT, in Data.Array.Internal, which checks a view built by hand against the contract of the type T
  - Helper operations added and exposed in Data.Array.Internal
- The library depends on vector from 0.13.0.0
- Many bugfixes, some speedups, and fewer constraints on some operations and instances

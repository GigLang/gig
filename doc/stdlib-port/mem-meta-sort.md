# Port notes: slices, reflection and algorithms (`mem`, `meta`, `sort`, `enums`, `bit_set`, `simd`)

Batch `mem-meta-sort`. Conventions are those of [../stdlib-porting.md](../stdlib-porting.md). Tests live next to
the code (like Zig's) and run with
`gig test --test-filter <module> --zig-lib-dir lib --cache-dir "$(mktemp -d)" lib/std/std.gig`, with one
`test/gig/stdlib/<module>.gig` (`// MODE: test-std <module>`) per module. `gig test lib/std/std.gig` runs them all.

## Ported

| Gig file | Zig original | Covered | Deviations from Zig | Tests |
|---|---|---|---|---|
| `lib/std/mem.gig` (searching) | `mem.zig` | `findDiff`, `allEqual`, `trim`/`trimStart`/`trimEnd`, `findScalar`(`Last`/`Pos`), `findAny`(`Pos`/`Last`), `findNone`(`Pos`/`Last`), `find`/`findPos`/`findLast`(`Linear`), `count`, `countScalar`, `containsAtLeast`(`Scalar`), `cutPrefix`/`cutSuffix`/`cut`/`cutLast`/`cutScalar`/`cutScalarLast`, `lessThan`, and the deprecated `indexOf*`/`lastIndexOf*` aliases | Every search is linear: no Boyer-Moore-Horspool (its skip table is a mutable array) and no vector paths. `[]const T` is `[]T` | all the Zig tests of these, plus the edge cases they lack |
| `lib/std/mem.gig` (iterators) | `mem.zig` | `tokenizeScalar/Any/Sequence`, `splitScalar/Any/Sequence`, `splitBackwardsScalar/Any/Sequence`, `window`, `reverseIterator` and their types | The iterators are values: `next(self)` returns `.{ iterator, ?item }`; `first`, `peek`, `rest`, `reset` (returns the iterator at the start) follow. `reverseIterator` has no `nextPtr` | Zig's tests, rewritten over a sequence helper, incl. the `(reset)` ones |
| `lib/std/mem.gig` (ints) | `mem.zig` | `readInt`, `readVarInt`, `writeInt`, `littleToNative`, `bigToNative`, `toNative`, `nativeTo*`, `Endian`, `native_endian` | `readInt` takes `&[N]u8` (a slice of known length converts: `readInt(u32, buf[0..4], .little)`); `writeInt(T, value, endian)` **returns** `[N]u8` instead of filling a buffer | Zig's `readInt`/`readVarInt` tests (also at comptime), `writeInt` round trips |
| `lib/std/mem.gig` (alignment) | `mem.zig` | `Alignment`, `alignForward`, `alignBackward`, `alignForwardLog2`, `alignForwardAnyAlign`, `alignBackwardAnyAlign`, `isAligned`, `isAlignedLog2`, `isAlignedGeneric`, `isAlignedAnyAlign`, `isValidAlign`, `isValidAlignGeneric` | none | Zig's `alignForward`/`isAligned` tests plus new ones |
| `lib/std/mem.gig` (bytes) | `mem.zig` | `asBytes` (`&T` to `&[N]u8`), `toBytes`, `bytesAsValue` (safe types only), `bytesToValue` (`unsafe`), `sliceAsBytes`, `bytesAsSlice`, `len`, `span`, `findSentinel`, `sliceTo`, `absorbSentinel`, `zeroes` | `bytesAsValue`/`bytesToValue` copy (Zig returns a pointer). `bytesAsValue` rejects types in which a byte pattern can be invalid at compile time. `sliceTo` takes slices and array references, not many-item pointers. `zeroes` covers ints, floats, bool, enums, optionals, arrays, vectors and structs of those, not pointers | new tests for every function |
| `lib/std/mem.gig` (extremes) | `mem.zig` | `min`, `max`, `minMax`, `findMin`, `findMax`, `findMinMax`, `indexOfMin/Max/MinMax` | none | Zig's tests |
| `lib/std/mem.gig` (owned slices) | `mem.zig`, `mem/Allocator.zig` | `swap`, `reverse`, `rotate`, `replaceScalar`, `copyForwards`, `copyBackwards`, `collapseRepeatsLen`, `replacementSize`, `replace`, `replaceOwned`, `concat`, `join`, `sort`, `sortUnstable`, `sortContext`, `sortUnstableContext`, `Allocator.dupe`, `Allocator.allocUninit` (`unsafe`), `OwnedSlice.swap` | Writers take and return `unique OwnedSlice(T)`; `replace` and `collapseRepeatsLen` also return the count. `swap(T, items, i, j)` replaces the two-pointer form. `copyForwards` and `copyBackwards` differ only in order because a `unique` buffer cannot overlap its source. `collapseRepeats` is `collapseRepeatsLen` (a shorter owned slice cannot be freed). `join` is spelled `@"join"` (keyword); `join` and `concat` return owned `u8`/`T` buffers | Zig's tests, ported |
| `lib/std/meta.gig` | `meta.zig` | `stringToEnum`, `alignment`, `Child`, `Elem`, `sentinel`, `Sentinel`, `containerLayout`, `declarations`, `fieldInfo`, `fieldNames`, `fieldTypes`, `tags`, `FieldEnum`, `DeclEnum`, `BareUnion`, `BackingInt`, `Tag`, `activeTag`, `eql`, `fieldIndex`, `Float`, `ArgsTuple`, `isError`, `hasFn`, `hasMethod`, `hasUniqueRepresentation`, `Slice`, `AbsorbSentinel`; new (they are gone from Zig 0.17 but the batch asked for them): `Int`, `intToEnum`, `TagPayload`, `FieldType`; `Ref` (see limitations) | `[]const [:0]const u8` is `[][:0]u8`; `tags` returns the array, not a pointer; `stringToEnum` is a linear scan, not `StaticStringMap`; `Sentinel`/`Slice`/`AbsorbSentinel` write the type out instead of calling `@Pointer` (compiler abort, below) and drop pointer attributes; `Tag(E)` for an enum is its integer type, as in Zig 0.17 (the ad-hoc `meta` in `std.gig` returned the enum itself; nothing used it) | Zig's tests, with `Ref(T)` for reference types |
| `lib/std/sort.gig`, `sort/block.gig`, `sort/pdq.gig` | `sort.zig`, `sort/block.zig`, `sort/pdq.zig` | `Mode`, `insertion`, `insertionContext`, `heap`, `heapContext`, `block`, `blockContext`, `pdq`, `pdqContext`, `asc`, `desc`, `binarySearch`, `lowerBound`, `upperBound`, `partitionPoint`, `equalRange`, `argMin`, `min`, `argMax`, `max`, `isSorted`; new: `SliceContext`, `sortedArray` | The sorts take and return `unique OwnedSlice(T)`. `block` is a merge sort with in-place SymMerge merges (stable, O(1) memory, O(n log n) comparisons, O(n log^2 n) moves), not WikiSort. `pdq` is an introsort (median of three, Hoare partition, heapsort fallback), not pattern-defeating. The `*Context` variants are Zig's (`swap`/`lessThan` by index; the context's `swap` writes through a raw pointer). `sortedArray(T, N, array, context, lessThan)` sorts a small array by value, stably, using only `mem.arrayGenerateCtx` (O(N^2)) | Zig's tests (stable sort, sort, descending, context in the middle of a slice, fuzz with an xorshift PRNG for `std.Random`, every search function) |
| `lib/std/bit_set.gig` | `bit_set.zig` | `Integer`, `Array`, `Static`, `Dynamic`, `IteratorOptions`, `Range` and the `*BitSet` aliases | Values. Every `*Self` mutator takes the set and returns it (`const t = s.set(3)`); `toggleFirstSet` returns `.{ set, ?index }`; iterators are values (`next` returns `.{ it, ?index }`) and borrow the masks (`Array`, `Dynamic`) or hold the integer (`Integer`). `Dynamic` is the managed flavour only (it stores its allocator, is `unique`, frees itself) and its `resize` consumes the set, so a failed allocation releases it. `toggleSet(a, a)` is `unsetAll` for `Dynamic`. `Integer` is a plain struct, not `packed struct(MaskInt)` | The Zig sequence of `testBitSet` rewritten over values for `Integer(0..127)`, `Array(u8..u128, 0..500 and 3000 bits)` and `Dynamic(0..3000 bits)`, `Static`, plus `Dynamic` resize/clone |
| `lib/std/enums.gig` | `enums.zig` | `fromInt`, `EnumFieldStruct`, `values`, `valuesFromFields`, `tagName`, `nameCast` (from older Zig), `directEnumArrayLen`, `directEnumArray`, `directEnumArrayDefault`, `EnumIndexer`, `EnumSet`, `EnumMap`, `EnumArray` | `EnumSet`/`EnumMap`/`EnumArray` are values (updates return the new value; iterators return `.{ it, ?item }`). `EnumMap` stores `[len]?Value` instead of a bit set beside `undefined` values and has no `getPtr*`; `get` copies. `values(E)` returns the array. `EnumIndexer` for sparse enums counts the lower values instead of sorting them at comptime. `directEnumArray` fills the unused slots with the first field's value. Error messages drop `comptimePrint` | Zig's tests for all of these, plus map/array/iterator tests; the `large dense unsorted` test is not ported (it builds 500 names with `comptimePrint`) |
| `lib/std/simd.gig` | `simd.zig` | `suggestVectorLength`, `VectorIndex`, `VectorCount`, `iota`, `repeat`, `join` (`@"join"`), `interlace`, `deinterlace`, `extract`, `mergeShift`, `shiftElements{Left,Right}`, `rotateElements{Left,Right}`, `reverseOrder`, `firstTrue`, `lastTrue`, `countTrues`, `firstIndexOfValue`, `lastIndexOfValue`, `countElementsWithValue`, `prefixScan`, `prefixScanWithFunc` | `suggestVectorLength` decides from `builtin.cpu.arch` only (128-bit on x86, ARM, AArch64); `@shuffle` gets the first vector instead of `undefined` as its second operand; `prefixScan` has no float case (`std.math.inf` is not ported) | Zig's tests, with vector results compared as arrays (`expectEqual` does not take vectors) |

`std.gig` exports `sort`, `bit_set`, `enums`, `simd` and `meta` (the ad-hoc `meta` struct is gone).

## Not ported

| Module or function | Size of original | Reason | Category |
|---|---|---|---|
| `meta.TrailerFlags` (`meta/trailer_flags.zig`) | 160 lines | stores and addresses optional fields through computed byte offsets and mutable pointers | WALL-LANGUAGE |
| `mem.readPackedInt`, `writePackedInt`, `readVarPackedInt`, `writeVarPackedInt` | 350 lines | mutate a byte buffer at bit offsets; the `unique OwnedSlice(u8)` shape is straightforward but not done | EFFORT |
| `mem.byteSwap`, `byteSwapAligned`, `byteSwapAllFields`, `byteSwapAllElements` | 190 lines | mutate a struct through a pointer; a by-value version needs a scratch copy | EFFORT |
| `mem.copySentinel`, `copySentinelInclusive`, `orderZ`, `lessThanZ`, `boundedOrderZ` | 70 lines | many-item sentinel pointers exist only as `[*:s]raw T` | WALL-LANGUAGE |
| `mem.zeroInit` | 150 lines | builds a struct from a partial initializer by mutation | EFFORT |
| `mem.alignPointer`, `alignPointerOffset`, `alignInBytes`, `alignInSlice` | 50 lines | compute with pointer values | WALL-LANGUAGE |
| `mem.doNotOptimizeAway` | 80 lines | needs inline assembly constraints per type | EFFORT |
| `mem.ValidationAllocator`, `validationWrap` | 100 lines | wraps the allocator vtable of Zig, which Gig's `Allocator` is not | DEPENDS (`heap` batch) |
| `mem.joinZ`, `concatWithSentinel`, `concatMaybeSentinel`, `Allocator.dupeZ`, `allocSentinel` | 60 lines | no sentinel-terminated `OwnedSlice` | WALL-DESIGN |
| `mem.print`, `printSentinel` | 40 lines | need `std.fmt` | DEPENDS (fmt) |
| `mem.bytesAsValue`/`bytesAsSlice` returning mutable views | | Gig views are read-only | WALL-LANGUAGE |
| `mem.findPos`/`findLast` Boyer-Moore-Horspool and the vector paths of `findScalarPos`, `countScalar`, `findSentinel`, `reverse` | 250 lines | need a mutable skip table / the `std.simd` CPU feature test | EFFORT |
| `mem.Allocator` `alignedAlloc`, `resize`, `remap`, `allocSentinel` and the rest of `mem/Allocator.zig` | 600 lines | not part of this batch; `Allocator` here is the ownership-based one | DEPENDS (`heap` batch) |
| `enums.EnumMultiset`, `BoundedEnumMultiset` | 400 lines | a counter array over `EnumArray`; nothing blocks it | EFFORT |
| `enums.EnumMap.getPtr*`, `putUninitialized`, `EnumMap.Entry.value` as a pointer | 60 lines | Gig has no mutable pointers into a value | WALL-LANGUAGE |
| `bit_set.DynamicBitSetUnmanaged` (`Dynamic` of Zig) | 400 lines | only the managed flavour is ported: a destructor cannot take the allocator as an argument | WALL-DESIGN |
| `simd.suggestVectorLengthForCpu` and feature-based sizes | 80 lines | needs `std.Target.Cpu.has` and the feature tables | DEPENDS (`Target` batch) |
| `std.Random`-based fuzz tests of `sort` | | `std.Random` is not ported; the tests use a local xorshift | DEPENDS (`Random`) |

## Verified limitations and compiler findings

Each was hit while porting. "Minimal repro" is a complete test file (`gig test file.gig`).

1. **`@Pointer(...)` aborts the compiler** (`WALL-COMPILER`). Any call, even with default attributes, ends in
   `thread panic: std.lang is corrupt` from `Sema.girReifyPointer` / `Value.interpret`
   (`ty.structFieldCount != @"struct".field_names.len` for `std.lang.Type.Pointer.Attributes`).
   `meta.Sentinel`, `meta.Slice` and `meta.AbsorbSentinel` write the result type out instead.
   ```gig
   const std = @import("std");
   test "x" {
       const attrs: std.lang.Type.Pointer.Attributes = .{};
       _ = @Pointer(.slice, attrs, u8, null);
   }
   ```
2. **A self `tail return` with a zero-size argument crashes the x86_64 backend** (`WALL-COMPILER`), not only with a
   `void` argument (the porting guide has that): any zero-size struct, array or `u0` struct field panics with
   `reached unreachable code` in `genConstMemcpy` / `store: (none)`. It bites generic code that threads a value of
   a parameter type through a tail call (`Integer(0)`, `Array(u8, 0)`, a `void` sort context). The library guards
   the zero-size case before the call or recurses without `tail`.
   ```gig
   const std = @import("std");
   const Zero = struct { mask: u0 };
   fn countDown(set: anytype, i: usize) @TypeOf(set) {
       if (i == 0) return set;
       tail return countDown(set, i - 1);
   }
   test "x" {
       _ = countDown(Zero{ .mask = 0 }, 3);
   }
   ```
3. **`**` (array repetition) does not parse**: `binary operator '*' has whitespace on one side, but not the other`
   (`WALL-COMPILER`; Zig allows `[_]u8{1} ** 3`). `@splat` and `++` replace it.
   ```gig
   test "x" {
       const a = [_]u8{1} ** 3;
       _ = a;
   }
   ```
4. **`std.lang.Endian.native` does not compile**: `no field or member function named 'endian' in 'Target.Cpu.Arch'`
   (`DEPENDS`, `Target` batch). `mem.native_endian` decides from `builtin.cpu.arch` instead.
   ```gig
   const std = @import("std");
   test "x" {
       try std.testing.expect(std.lang.Endian.native == .little);
   }
   ```
5. **A reference type cannot be written in expression position**: `&T` there is address-of
   (`expected type 'type', found pointer`). A type function that returns a reference type spells it through a
   function type: `@typeInfo(fn (&T) void).@"fn".param_types[0].?` (`meta.Ref`). (`WALL-LANGUAGE`.)
6. **No comptime array building through raw pointers**: `mem.arrayGenerate` at comptime fails with `unable to
   evaluate comptime expression ... operation is runtime due to this operand`. Comptime arrays are built by
   recursion with `++` (`meta.tags`, `enums.values`, `simd.iota`). (`WALL-LANGUAGE`.)
7. **A function call in a condition is not comptime**: `if (!anyBitPatternIsValid(T)) @compileError(...)` fires
   even when the call is `true`; write `if (comptime !anyBitPatternIsValid(T))` (Zig has the same rule).
8. **A `unique` value moved on one branch needs an explicit `move`**: `const x = if (c) a.set(1) else move a;` is
   rejected ("moved on some control-flow paths but not on others, and one of its moves is not an explicit
   'move'"); write `Dynamic.set(move a, 1)`.
9. **Shadowing**: a parameter or inner declaration named like a file-level declaration is an error here
   (`function parameter shadows declaration of 'len'`, `ambiguous reference`); `mem.len` and `mem.count` forced
   renames of `Allocator.alloc`'s parameters, and `enums` renames helper functions inside generated types.
10. **`join` is a keyword**: `std.mem.@"join"`, `std.simd.@"join"`.
11. **`std.testing.expectEqual` does not take vectors** (`testing.gig`, another batch): the simd tests compare
    vectors as arrays.
12. **Local mutable state in unsafe cores**: where a loop needs a counter, recursion with parameters and
    `tail return` is used (constant stack); loops over `0..n` with side effects through raw pointers use `for`.
    No algorithm needed the "const cell written through a raw pointer" idiom of the guide.

## Idioms worth reusing

* Search with early exit: `for (slice, start..) |item, i| if (...) return i;` (a `for` over `a, 0..` works).
* A fold: self `tail return` with the accumulator as a parameter (`mem.countScalar`, `mem.min`).
* A value-in/value-out iterator: `pub fn next(self: Self) struct { Self, ?Item }`; tests thread it through a helper
  that checks a whole sequence (`expectItems` in `mem.gig`).
* A value that is built from comptime data: an array through `++` recursion on a comptime index, a struct type with
  defaults through `@Struct(.auto, null, names, &@splat(T), &@splat(.{ .default_value_ptr = ptr }))`
  (`enums.EnumFieldStruct`), an enum through `@Enum`.
* Updating a field of a plain value: `.{ .masks = mem.arrayWith(..) }`; whole-array maps: `mem.arrayGenerateCtx`.

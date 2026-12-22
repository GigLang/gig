# Port notes: Sema helpers (`RangeSet`, `mutable_value`, `Sema/arith`)

Batch: `src/RangeSet.gig`, `src/mutable_value.gig`, and `src/Sema/arith.gig`. Guide: [`../compiler-porting.md`](../compiler-porting.md).

Verify formatting and unit tests (with `-Werror` and leak-checking `std.testing.allocator`):

```sh
GIG=./zig-out/bin/gig0
$GIG fmt --check src/RangeSet.gig src/mutable_value.gig src/Sema/arith.gig
$GIG test -Werror --zig-lib-dir lib --cache-dir "$(mktemp -d)" src/RangeSet.gig
$GIG test -Werror --zig-lib-dir lib --cache-dir "$(mktemp -d)" src/mutable_value.gig
```

Note: `src/RangeSet.gig` includes `std.testing.refAllDecls(@import("Sema/arith.gig"))` in its `test` block so running `gig0 test` on `src/RangeSet.gig` compiles and executes all `Sema/arith.gig` unit tests alongside `RangeSet.gig`.

## Ported

| Gig file | Zig original | Covered | Deviations | Tests |
|---|---|---|---|---|
| `src/RangeSet.gig` | `src/RangeSet.zig` (115 lines) | `RangeSet`, `Bound` (`big_int.Owned`), `ConstBound` (`big_int.Const`), `Range` (`first`, `last`, `src: u32`), `init`, `initCapacity`, `ensureUnusedCapacity`, `clearRetainingCapacity`, `count`, `items`, `sortedIndices`, `add`, `addPoint`, `addU64`, `addI64`, `spans`, `spansU64`, `spansI64` | Decoupled from `Zcu`/`Value`/`Type`; stores endpoints as `unique big_int.Owned` with an append-only `ranges` list + `sorted_indices: ArrayList(usize)`; `add` returns `!(unique RangeSet, ?u32)` | 5 (`refAllDecls` + 4 suites: overlaps, `u8` `[0..255]`, `i8` `[-128..127]`, `u128`/`i256` `big_int` spans) |
| `src/mutable_value.gig` | `src/mutable_value.zig` (587 lines) | `NodeId`, `BigIntId`, `InternIndex`, `Span`, `Repeated`, `Slice`, `Ptr`, `UnionVal`, `OptionalState`, `ErrorUnionState`, `Node` / `MutableValue` (`undef`, `interned`, `bool_val`, `int_u64`, `int_i64`, `big_int`, `float`, `bytes`, `aggregate`, `repeated`, `slice`, `ptr`, `union_val`, `opt_null`, `opt_payload`, `eu_err`, `eu_payload`), `MutableValuePool` / `ValuePool` (`init`, `get`, `typeOf`, `setType`, `setNode`, `add*`, `read*`, `readElem`, `readField`, `elemSlot`, `fieldSlot`, `sliceElemSlot`, `subslice`, `write*`, `writeElem`, `writeField`, `writeUnion`, `cloneNode`, `eqlTrivial`, `unpackOptional`, `unpackErrorUnion`) | Flat index-based `MutableValuePool` (`NodeId = u32`) with zero recursive `unique` heap boxing, lazy `repeated`/`bytes` expansion on interior mutation, and `cloneNode` deep value copying | 2 (nested `a.pts[1].x += 10` & deep cloning; `repeated` splat expansion, slices/subslices, unions, `bytes`, 256-bit `big_int`, optionals, error unions) |
| `src/Sema/arith.gig` | `src/Sema/arith.zig` (2,443 lines, scalar engine) | `IntInfo`, `ArithResult`, `OverflowResult`, `ShlOverflowResult`, `fits`, `minInt`, `maxInt`, `intCast`, `truncate`, `saturate`, checked (`add`, `sub`, `mul`, `negate`), wrapping (`addWrap`, `subWrap`, `mulWrap`, `negateWrap`, `shlWrap`), saturating (`addSat`, `subSat`, `mulSat`, `shlSat`), overflow-bit (`addWithOverflow`, `subWithOverflow`, `mulWithOverflow`, `shlWithOverflow`), division/remainder (`comptimeDivRemTrunc`, `divTrunc`, `divFloor`, `divCeil`, `divExact`, `rem`, `mod`), shifts (`shl`, `shlExact`, `shr`, `shrExact`, `comptimeShl`, `comptimeShr`), bitwise (`bitAnd`, `bitOr`, `bitXor`, `bitNot`, `comptimeBitAnd`, `comptimeBitOr`, `comptimeBitXor`, `comptimeBitNot`), bit inspection/permutation (`clz`, `ctz`, `popCount`, `byteSwap`, `bitReverse`), `intOrder`/`intCompare`, and `f32`/`f64` comptime ops (`floatAdd`, `floatSub`, `floatMul`, `floatDiv`, `floatNeg`, `floatDivTrunc`, `floatDivFloor`, `floatDivCeil`, `floatDivExact`, `floatRem`, `floatMod`, `floatOrder`, `floatCompare`, `floatBitEql`, `floatCast`, `intToFloat`, `floatToInt`) | Decoupled from `*Sema`/`*Zcu` diagnostics into pure value-returning `ArithResult` / `OverflowResult` functions over `big_int.Const`; zero `unsafe` and zero `undefined` | 6 (`u0`/`i0`/`u1`/`i1`/`u3`/`i7`/`u29`, signed/unsigned division & mod/rem, shifts & bitwise on negatives + `clz`/`ctz`/`popCount`/`byteSwap`/`bitReverse`, `u128`/`i256` multi-limb division & permutations, `f32`/`f64` + `NaN`/`-0.0`/`floatToInt`, `i64` `minInt` & `65535`-bit `truncate`) |

## Deviations

1. **Decoupled pure-value interfaces (`RangeSet.gig`, `Sema/arith.gig`):**
   * Stage-0 `RangeSet.zig` and `Sema/arith.zig` coupled every operation to `*Sema`, `*Zcu`, `InternPool`, `Value`, and `LazySrcLoc`.
   * `RangeSet.gig` operates directly on `big_int.Const` / `unique big_int.Owned` bounds with `src: u32` AST node/item indices, returning `Allocator.Error!(unique RangeSet, ?u32)` from `add` so duplicate-prong conflicts preserve `RangeSet` ownership without side-channel mutation.
   * `Sema/arith.gig` expresses fixed-width integer metadata via `IntInfo = struct { signedness: Signedness, bits: u16 }` and reports domain errors explicitly via `ArithResult` (`.val`, `.overflow`, `.div_by_zero`, `.exact_div_rem`, `.shift_amt_overflow`) so both `Sema.gig` (which will map variants to `Sema` diagnostics and vector lane loops) and standalone tests call the exact same engine.
2. **Append-only affine storage with companion `sorted_indices` (`RangeSet.gig`):**
   * Rather than shifting affine `Range` structs in memory on out-of-order switch prong insertion, `RangeSet` appends `Range` items to `ranges: ArrayList(Range)` and maintains sorted disjoint order in `sorted_indices: ArrayList(usize)`. Binary search runs in O(log n), index insertion shifts plain `usize` scalars, and `spans` verifies contiguous coverage in O(n) without sorting allocations.
3. **Flat index-based `MutableValuePool` (`mutable_value.gig`):**
   * Stage-0 `mutable_value.zig` relied on arena-allocated recursive `*MutableValue` interior pointers (`SubValue`, `Slice`, `Union`, `[]MutableValue`).
   * `mutable_value.gig` stores copyable `Node` descriptors in a flat `MutableValuePool` (`ValuePool`) backed by owned `ArrayList`s (`nodes`, `types`, `elems`, `bytes`, `big_ints`). Sub-places (`&a.pts[1].x`, union payloads, slice elements/subslices) resolve to `NodeId = u32` handles in O(1), `repeated` and `bytes` aggregates expand lazily on interior mutation, `cloneNode` performs deep value copies while keeping `.ptr` targets intact, and scope exit cleans up all allocations automatically.
4. **Zero-allocation O(1) two's-complement limb projection & sign-aware `shlSat` (`Sema/arith.gig`):**
   * Negative sign-magnitude `big_int.Const` operands are projected to their infinite two's-complement limbs on the fly via `twosCompLimb` (`0` below the lowest non-zero limb, `-%mag` at the lowest non-zero limb, `~mag` above it). This allows `clz`, `ctz`, and `popCount` to run with zero heap allocations for any `u0..u65535` / `i0..i65535`, and simplifies `bitAnd`/`bitOr`/`bitXor`/`bitNot`, `byteSwap`, `bitReverse`, and `truncate`.
   * Stage-0 `Sema/arith.zig` line 1954 saturated negative `lhs <<| huge_rhs` (`rhs > maxInt(usize)`) to `maxIntScalar` instead of `minIntScalar`; `Sema/arith.gig`'s `shlSat` consistently saturates negative `lhs` to `minInt(info)` and positive `lhs` to `maxInt(info)` for all `rhs >= info.bits`.

## Findings

1. **`ArrayList(T).insert`, `swap`, and `orderedRemove` in `lib/std/RawList.gig` reject affine `unique` elements (`WALL-STDLIB`):**
   `RawList.reallocate` moves elements via `dst[i] = move src[i]`, so `ArrayList.append` and `ArrayList.set` work on affine structs, but `RawList.insert` shifts elements with `p[i + 1] = p[i]` (without `move`):
   ```gig
   const S = struct { buf: unique std.mem.OwnedSlice(u8) };
   var list = std.ArrayList(S).init(gpa);
   list = try list.insert(0, .{ .buf = try gpa.dupe(u8, "a") });
   // lib/std/RawList.gig:191:29: error: use of moved unique value of type 'S'
   ```
   Appending affine elements to `ArrayList(Range)` and maintaining a companion `ArrayList(usize)` permutation avoids element shifting completely.
2. **Wrapping `unique`-qualified leaf types in a composite struct for `ArrayList`:**
   Because `big_int.Owned.fromConst` returns `unique big_int.Owned`, instantiating `std.ArrayList(big_int.Owned)` rejects `append(move owned)` with `expected type 'Owned', found 'unique Owned'`. Defining `const BigIntSlot = struct { val: unique big_int.Owned };` and storing `std.ArrayList(BigIntSlot)` matches `append(.{ .val = move owned })` and `set(...)` while retaining automatic recursive drop on `ArrayList.deinit`.
3. **`region(self)` vs `region(self.*)` on `&Self` accessors and `region(gpa)` on `Allocator` functions:**
   On methods taking `self: &Self` that return slices borrowed from an owned field (`self.bytes.items()`), `region(self)` is required rather than `region(self.*)` (`returned borrow borrows parameter directly, not just inner borrows of 'param.*'`). Conversely, standalone functions taking `(gpa: Allocator, ..., x: big_int.Const)` and returning `unique big_int.Owned` / `ArithResult` need `region(gpa)` so `Allocator`'s `&VTable` region is not intersected with `x.limbs`.
4. **Owned union temporaries must be bound to a `const` before `switch`:**
   Writing `switch (try divExact(...)) { .val => |q| move q, else => ... }` directly on an rvalue of affine union type `ArithResult` triggers `error: an owned temporary of type 'ArithResult' is only borrowed and would never be destroyed; bind it to a 'const'`. Binding `const res = try divExact(...);` before `switch (res)` satisfies definite cleanup across all arms.

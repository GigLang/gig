# Proposed fixes for the memory safety audit of 16 December 2026

This document proposes a fix for each problem in `2026-12-16-memory-safety.md`. The problem numbers are the
same as in that report.

Line numbers in `src/` refer to the current working tree, which contains uncommitted changes. Line numbers in
`lib/` match commit `86c3501f`.

## Work already in progress

The working tree contains uncommitted compiler changes that were not part of the audit. I did not write them and
have not built or tested them. They already go in the direction proposed here:

- Struct, union, tuple and array literals, and `with`, require `unsafe` when the type has a raw pointer field
  (`gigRequireSafeContainerInit` in `src/Sema.zig`). A type can also declare `pub const unsafe_init = true;`,
  which makes every literal of that type require `unsafe`. This is the basis for fixes 5, 6, 14, 16, 20, 24 and
  28 below.
- Task handles are tracked separately from other lifetimes (`TaskScopeOrigin` in `src/Gig/Check.zig`). This is
  the fix proposed for problem 13.
- `spawn` checks whether each argument may be sent to or shared with another thread (`gigValidateSend` and
  `gigValidateSync`). Types can opt in with `pub unsafe fn unsafeSend()` and `pub unsafe fn unsafeSync()`. Fix 15
  builds on this.

Once these changes build, run the 74 new tests to see which problems they already solve.

## Overview

Five general changes cover most of the problems. The remaining problems need individual fixes.

| Change | Problems |
|---|---|
| A. Keep safety checks in every build mode | 1 |
| B. Never copy a single-owner (`unique`) value out of a place the code does not own | 2, 3, 4, 21 |
| C. Allow only `unsafe` code to construct types that have internal rules | 5, 6, 14, 16, 20, 24, 28 |
| D. Let types that hold raw pointers say what they depend on | 11, 17, 18, 19, 24 |
| E. Do not share types that change through a shared reference between threads | 15 |
| Individual fixes in the compiler | 7, 8, 9, 10, 12, 13 |
| Individual fixes in the library | 22, 23, 25, 26, 27, 29, 30, 31, 32 |

## A. Keep safety checks in every build mode (problem 1)

**Change.** `Block.wantSafety` and `Block.wantSafeTypes` in `src/Sema.zig` (lines 566–583) turn safety checks
off when the optimize mode is `ReleaseFast` or `ReleaseSmall`. Change both to
`return block.want_safety orelse true;`, so that only an explicit `@setRuntimeSafety(false)` turns the checks
off. `@setRuntimeSafety(false)` already requires `unsafe` (`src/Sema.zig`, line 5838). This means only code
marked as unsafe can remove checks, for example in a hot loop.

The optimize mode still controls optimization; it just no longer removes checks.

**Also check:**

- The x86_64 backend must not remove checks in release modes by itself. The eight `release_*` tests show
  whether it does.
- `std.debug.assert` and `unreachable` become checked panics in all modes. No library code branches on the
  build mode to skip checks; a search for `runtime_safety` and `.ReleaseFast` in `lib/std` found nothing.
- Update `doc/zig-keywords.md`, which currently describes the old behaviour as expected.

**Cost.** Optimized programs keep bounds checks and similar checks. In most code this costs a few percent.
Programs that need the old behaviour can use `@setRuntimeSafety(false)` inside `unsafe`. A build flag that
removes all checks could be added, but it should have a name that makes clear the program is no longer safe.

**Tests:** `memory_safety/release_*.gig`, `memory_safety/release_small_slice_index_oob.gig`.

## B. Never copy a `unique` value out of a place the code does not own (problems 2, 3, 4, 21)

### Problem 2: copying through a shared reference

**Change.** In `src/Gig/Check.zig`, the `.load` case (line 2118) accepts any load of a `unique` value and marks
the result as a new owned value. Add a check at the start of the `isAffine` branch. (`isAffine` is the compiler's
name for "has a single owner".) The load is allowed only if one of these holds:

- the pointer leads to a local variable of the current function (`c.localSlotRoot(ptr_idx) != null`, after
  following field, optional and error-union pointers);
- the pointer is a raw pointer, which is only possible inside `unsafe`;
- the pointer is itself a `unique` pointer, and the load consumes it.

In all other cases report an error in the same style as the existing rule for indexing (line 2606): "cannot move
or copy unique value of type 'T' through a shared reference; borrow it with '&' instead".

All six reported forms go through this load: `return h.b`, `return h.*`, `return s[0]` on a slice, `move p.buf`,
`consume(p.*)` and `const copy = p.*;`.

**Tests:** `compile_errors/unique_copy_out_of_shared_field.gig`, `unique_copy_out_of_shared_deref.gig`,
`unique_copy_out_of_shared_slice.gig`, `unique_move_field_through_shared_ref.gig`,
`unique_consume_deref_through_shared_ref.gig`, `unique_copy_through_shared_ref_dropped.gig`.

### Problem 3: `@splat`

**Change.** In `zirSplat` (`src/Sema.zig`, line 23570), after `scalar_ty` is known, report an error if the type
has a single owner: "cannot '@splat' a value of unique type 'T'".

**Test:** `compile_errors/unique_splat_duplicates.gig`.

### Problem 4: `frozen T` to `T`

**Change.** In the coercion from `frozen T` to `T` (in `src/Sema.zig`, around line 29578 at commit `e41822e0`),
reject the coercion when `T` contains `unique` parts. Coercing to a shared reference (`&T`) stays allowed. Plain
data without `unique` parts can still be copied out of a frozen value.

**Test:** `compile_errors/frozen_coerce_to_plain_duplicates_owner.gig`.

### Problem 21: containers of `unique` elements

**Change.** `ArrayList.clone` (through `RawList`, line 327), `MultiArrayList.clone` (line 338) and
`SinglyLinkedList.get` (line 121) copy elements. They must not accept `unique` element types. There is currently
no way to ask at compile time whether a type is `unique` (`std.lang.Type.Pointer.Attributes.is_unique` covers
only pointers). Add a builtin `@isUnique(T)` that returns `Type.isAffine`. Then:

- `clone` reports a compile error for `unique` elements (or moves each element into the new container where
  that makes sense);
- `SinglyLinkedList.get` returns `&T` for `unique` elements instead of a copy.

Search the other containers for the same pattern: any function that returns `T` by value from storage the
caller does not give up.

**Tests:** `memory_safety/array_list_of_unique_clone_duplicates.gig`,
`singly_linked_list_of_unique_get_duplicates.gig`, `multi_array_list_of_unique_clone_duplicates.gig`.

## C. Allow only `unsafe` code to construct types that have internal rules (problems 5, 6, 14, 16, 20, 24, 28)

Gig has no private fields, so any code can build a value of any struct type and choose every field. This breaks
types whose `unsafe` code relies on a rule between fields, for example "`len` matches the allocation" in
`OwnedSlice`. The in-progress change described above solves this without adding private fields:

- types with raw pointer fields can only be built in `unsafe` code (this covers `OwnedSlice`, `Region`, the
  raw containers and the list nodes);
- other types can opt in with `pub const unsafe_init = true;`.

Reading fields stays allowed.

### What is still missing in the compiler

1. **`@bitCast` into an `unsafe_init` type** must require `unsafe`, in the same place where `@bitCast` with
   pointers is already checked.
2. **`mem.bytesAsValue`** accepts extern structs whose fields allow any bit pattern. `anyBitPatternIsValid`
   (`lib/std/mem.gig`, line 1945) must return `false` for `unsafe_init` types. This needs a way to read the
   marker at compile time, for example `@hasDecl(T, "unsafe_init")`.
3. **`mem.zeroes(T)`** builds its result with a struct literal inside the library, so it will fail to compile
   for these types. That is the correct outcome, but the error message should say why.

### Library types that need the change

| Problem | Type | Change |
|---|---|---|
| 5, 6 | `mem.OwnedSlice` | Covered by the raw pointer field rule. Check that all library places that build an `OwnedSlice` are inside `unsafe`. |
| 14 | `Io.Writer`, `Io.Reader`, `Io` | See fix 14 below. |
| 16 | `Io.fiber.ClaimSlot`, `Io.fiber.Context` | Add `unsafe_init`. See fix 16 below. |
| 20 | `RawList`, `RawHashMap` | Covered by the raw pointer field rule for literals. Their methods also need to become `unsafe fn` (fix 20). |
| 24 | `std.lang.Region` | Covered by the raw pointer field rule. See fix 24 below. |
| 28 | `Sha256`, `Sha1`, `Md5`, `Blake2*`, `Blake3`, `Poly1305`, `Keccak`, `process.Args`, `fs.Dir`, `fs.File`, `process.Child` | Add `unsafe_init`. |

For problem 28, also replace the unchecked writes that use a field as an index (for example in `Sha256.peek`,
`lib/std/crypto/internal.gig` line 185) with ordinary checked indexing. Then a wrong field value causes a panic
instead of a write past the buffer.

**Rule for library code from now on:** if the `unsafe` code in a type's methods is correct only when the type's
fields satisfy some rule, the type must be marked `unsafe_init` or have a raw pointer field. A review of all
`unsafe` blocks in `lib/std` should check every type against this rule. The list for problem 28 comes from a
search; only `Sha256` was confirmed by running a program.

**Tests:** `memory_safety/with_rewrites_owned_slice_len.gig`, `with_huge_owned_slice_len_read.gig`,
`safe_callback_forges_owned_slice.gig`, `struct_literal_forges_hasher_state.gig`.

## D. Let types that hold raw pointers say what they depend on (problems 11, 17, 18, 19, 24)

Several library types point into memory owned by something else: list cursors, `MultiArrayList.Slice`,
`MemoryPool` boxes and the region handle. Their only pointer is a raw pointer. The checker ignores raw pointers
when it tracks lifetimes, so a `region(self)` annotation on the function that returns them has no effect. The
annotation is applied only when the returned type contains a reference.

The library already has a way to say "this type holds a reference": `OwnedSlice` has a zero-size field
`_alloc_marker: [0]&Allocator.VTable`, and `containsBorrow` (`src/Type.zig`, line 337) counts it as a reference.
The fix uses the same method.

### General change

1. Add a zero-size marker field of reference type to each of these types, for example `_owner: [0]&List`.
2. Annotate the function that creates them with `region(self)`.
3. The checker then ties the value to the container. Freeing or resetting the container while the value is still
   used becomes a compile error ("cannot drop unique value while a shared borrow is still active").

Add a compiler error that catches this mistake in the future: a function with a `region(...)` annotation whose
return type contains no reference. The annotation has no effect there, and the error should say so.

### Problem 11: region handle passed through a function or struct

The checker recognises the region handle only by the instruction that created it (`activeRegionForHandle`,
`src/Gig/Check.zig`, line 365). A copy of the handle loses this connection.

**Change:**

1. Add a zero-size reference field to `std.lang.Region` (`lib/std/lang.gig`, line 1404).
2. When the `region` block creates the handle, the checker stores the origin
   `.named_region = .{ .region_id, .depth }` for the handle in `state.origins`.

The normal rules then carry the region's lifetime through copies, function calls and struct fields. `alloc`,
`dupe` and `create` already have `region(self)`, so their results are tied to the region. `activeRegionForHandle`
can stay as an extra check.

**Tests:** `compile_errors/region_handle_through_fn_escapes.gig`, `region_handle_through_struct_escapes.gig`,
`task_handle_masks_region_escape.gig`.

### Problem 17: list and treap cursors

**Change:**

1. Give the cursor types of `SinglyLinkedList`, `DoublyLinkedList` and `Treap` a reference marker field, and
   annotate the functions that return cursors with `region(self)`. This handles cursors that outlive their
   container.
2. For a cursor from a different container, the version check does not help, because every container starts
   counting at zero. Store the container's identity in the cursor and compare it in every operation that takes a
   cursor. The identity can be the address of the container's internal state, or a number taken from a global
   counter when the container is created.

**Tests:** `memory_safety/singly_linked_list_cursor_outlives_list.gig`,
`doubly_linked_list_cursor_outlives_list.gig`, `treap_cursor_outlives_treap.gig`,
`treap_cursor_from_other_treap.gig`.

### Problem 18: `MultiArrayList.slice()`

**Change.** Add a reference marker field to the returned `Slice` type, and `region(self)` to `slice()`
(`lib/std/multi_array_list.gig`, lines 354 and 369).

**Test:** `memory_safety/multi_array_list_slice_outlives_list.gig`.

### Problem 19: `MemoryPool`

**Change:**

1. Give `Box` a reference marker field. The existing `region(self, value)` on `create` (line 82) then ties each
   box to the pool, so `deinit` is rejected while boxes are alive.
2. `reset` changes the pool through a shared reference. Shared references can coexist, so the checker cannot see
   the conflict with live boxes. Change `reset` to take the pool by value (`self: unique Self`) and return it.
   Moving the pool is then rejected while a box still refers to it.
3. In `destroy` (line 100), check that the box came from this pool before writing to it. The box can store the
   pool's identity, or `destroy` can check that the address lies inside one of the pool's chunks.

**Tests:** `memory_safety/memory_pool_deinit_with_live_box.gig`, `memory_pool_reset_with_live_box.gig`,
`memory_pool_destroy_foreign_box.gig`.

### Problem 24: `std.lang.Region`

**Change:**

1. Make `Region.init` and `Region.deinit` (lines 1435 and 1464) `pub unsafe fn`. Safe code can then no longer
   end a region early. Generated code is not affected: for a `region` block, `src/Gig/Lower.zig` (lines 74 and 81)
   inserts calls to `initInline`, which is already unsafe, and `deinit`. It does this after the safety checks,
   so it does not need an `unsafe` block.
2. Together with fix 11, memory from the region cannot be used after the block ends.
3. `alloc` (line 1506) returns memory that has not been written. Add a fill value as the last parameter, as
   `Allocator.alloc` already does (`alloc(T, count, fill)`), or clear the memory before returning it.

**Tests:** `memory_safety/region_handle_deinit_then_use.gig`, `region_handle_alloc_after_deinit.gig`,
`region_alloc_uninitialized.gig`.

## E. Do not share types that change through a shared reference between threads (problem 15)

The in-progress `spawn` checks (`gigValidateSend` and `gigValidateSync`) reject raw pointers unless a type opts
in. After fix 14, a `Writer` handle holds a raw pointer, so it can no longer be passed to `spawn`. This solves
the second test.

The first test passes `&Writer.Fixed` to several threads. `Writer.Fixed` has only plain fields (`buf` and `end`),
so the new rules will treat it as safe to share. In fact `Fixed` changes `end` through a shared reference, using
`@constCast` inside `unsafe` (`reset` at line 188, `fixedWrite` at line 197). The checker cannot know this.

**Change.** Add a wrapper type `std.lang.Cell(T)` as the only supported way to change memory through a shared
reference:

1. `Cell` is never safe to share between threads; `gigValidateSync` rejects it.
2. `Writer.Fixed` and every other library type that writes through a shared reference keep the changing fields
   in a `Cell`. A search finds 56 uses of `@constCast` in 29 files of `lib/std`; each needs to be checked.
3. To keep the rule from being forgotten, allow `@constCast` on a shared reference only when the target is inside
   a `Cell`. This applies even inside `unsafe`; code that needs more can use raw pointers.

As a quicker temporary fix, `Writer.Fixed` can declare itself unsafe to share, but forgetting such a marker on a
new type would bring the problem back.

**Tests:** `memory_safety/writer_shared_across_threads_race.gig`,
`memory_safety/writer_handle_shared_across_threads_race.gig`.

## Individual fixes in the compiler

### Problem 7: reading an `extern const`

**Change.** In `analyzeNavRefInner` (`src/Sema.zig`, line 31448), when the declaration is `extern` and the
block is not in an unsafe context, call `requireUnsafe(..., "reading an extern variable or constant")`. Library
code that reads extern symbols must be wrapped in `unsafe` blocks.

**Tests:** `compile_errors/extern_const_slice_read_requires_unsafe.gig`,
`compile_errors/extern_const_array_read_requires_unsafe.gig`.

### Problem 8: `continue :label` in a labeled switch

The first pass of the checker, which computes which values are still used later, already handles
`.switch_dispatch` (line 782). The second pass, which follows moves and references, does not:

- it handles `.loop_switch_br` together with an ordinary switch (line 2882);
- it has no case for `.switch_dispatch`.

**Change:**

1. Give `.loop_switch_br` its own case, built like `.loop` (line 2909): register a loop target, check all
   branches, and if any branch reached a `continue`, check all branches again with the state at that
   `continue`.
2. Add a `.switch_dispatch` case built like `.repeat` (line 2933): merge the current state into the target's
   `repeat_state`. The target branch of a `continue` is usually not known when checking, so all branches must be
   checked with that state.

`.loop` currently checks the body exactly twice. It is safer to repeat until the state stops changing, both for
loops and for labeled switches. This costs little, because the state can only move in one direction (values get
moved, loans get added).

**Tests:** `compile_errors/labeled_switch_continue_use_after_free.gig`,
`labeled_switch_continue_double_consume.gig`, `labeled_switch_continue_borrow_then_free.gig`.

### Problem 9: vectors of references

**Change.** Add a `.vector_type` case to `containsBorrowImpl` and `containsDataBorrowImpl` (`src/Type.zig`,
lines 337 and 398), and to the other functions in `Type.zig` that walk through types. The in-progress
`containsTaskHandleImpl` already has this case.

As an additional step, reject reference element types in `@Vector` outside `unsafe`. They have little practical
use, and rejecting them removes this kind of mistake completely.

**Tests:** `compile_errors/vector_of_borrows_use_after_free.gig`, `vector_of_borrows_stack_escape.gig`.

### Problem 10: `unique &T` and `unique []T` accept shared references

**Change.** In the pointer coercion in `src/Sema.zig`, reject any coercion that adds `unique` to a pointer or
slice type, unless the source is a raw pointer inside `unsafe`. Error message: "cannot convert a shared
reference to a 'unique' reference". `unique` pointers are created by allocators, which already use `unsafe`.

**Tests:** `compile_errors/unique_slice_from_shared_slice.gig`, `unique_ref_to_local_escapes.gig`,
`unique_slice_to_local_escapes.gig`.

### Problem 12: a wrapper function hides that an allocation depends on an arena

A special rule applies to calls that return a `unique` value whose only reference is the allocator's function
table, such as `OwnedSlice`. This rule is now in `computeCallReturnOrigin` (`src/Gig/Check.zig`, line 1610).
For a reference argument it often keeps only the lifetime of the data behind the reference.

That is correct for `&Allocator`: the result does not point into the `Allocator` variable, only into the memory
behind it. It is wrong for `&Arena` or `&FixedBufferAllocator`, because there the result points into the arena
itself.

**Change.** Apply the narrow rule only when the argument is an `Allocator` (or an `Io` handle), by value or by
reference. For a reference to any other type, keep the reference's own lifetime as well:
`merge(originOf(arg), pointeeValueOrigin(arg))`. The code already does this in the `containsVTableStructByValue`
branch.

This may reject some correct functions. Those can state the exact dependency with `region(...)`.

**Tests:** `compile_errors/arena_borrow_through_wrapper_fn.gig`, `fba_borrow_through_wrapper_list.gig`.

### Problem 13: task handles hide other lifetimes

**Change.** This is the in-progress `TaskScopeOrigin` change. It keeps a task handle's scope next to the other
lifetimes of a value instead of replacing them. Check it with the tests once it builds.

**Tests:** `compile_errors/task_handle_masks_region_escape.gig`, `task_handle_masks_loan_in_call.gig`,
`task_handle_escapes_scope_through_fn.gig`.

## Individual fixes in the library

### Problem 14: `Writer`, `Reader` and `Io` handles made from integers

**Change:**

1. Change the context field from `usize` to `*raw anyopaque` in `Writer` (`lib/std/Io/Writer.gig`, line 53),
   `Reader` (`lib/std/Io/Reader.gig`, line 68) and `Io` (`userdata`). Use `?*raw anyopaque` where a handle can
   have no context, as `Writer.failing` does.
2. Make `Writer.init`, `Reader.init` and the matching `Io` constructor `pub unsafe fn`.
3. Change the context parameter of the function-table functions to the same raw pointer type.

The raw pointer field rule then rejects struct literals of these handles in safe code. The `spawn` checks reject
sending them to another thread (fix 15). The functions in the function tables reach their state through
`unsafe` code, as they already do.

The safe constructors such as `Fixed.writer(self: &Self) Writer` build the handle inside `unsafe`. They must keep
the handle tied to `self`. Today this happens because `Writer` contains a reference (`vtable`). Adding
`region(self)` makes it explicit.

**Tests:** `memory_safety/writer_forged_ctx_arbitrary_address.gig`, `writer_forged_vtable_overflows_buffer.gig`,
`reader_forged_ctx_arbitrary_address.gig`, `io_forged_userdata_arbitrary_address.gig`.

### Problem 16: `fiber.ClaimSlot` and `Continuation`

**Change:**

1. Add `pub const unsafe_init = true;` to `ClaimSlot` and `Context` (`lib/std/Io/fiber.gig`, line 175). Their
   fields hold machine addresses as integers, so the raw pointer rule does not cover them.
2. Make `ClaimSlot.handle()` return `region(slot) unique Continuation`, and give `Continuation` a reference marker
   field (see D), so that a continuation cannot outlive its slot.
3. In `resumeWith`, check the slot's `state` before switching. Resuming a slot that was never suspended, such as
   a fresh `ClaimSlot.init()` with `pc = 0`, should cause a panic and not a jump.

If safe code never needs to create continuations itself, a simpler option is to make `handle()` and
`resumeWith()` `unsafe fn` and keep the safe API in the scheduler.

**Tests:** `memory_safety/fiber_forged_continuation_jumps.gig`,
`compile_errors/fiber_continuation_outlives_slot.gig`.

### Problem 20: raw containers reachable through public fields

Freeing a copy of `HashMap.table` is not the only danger. After `put` grows the map, reading through an old copy
of the table also reads freed memory, because the copy is not tied to the map.

**Change.** `RawList` and `RawHashMap` are building blocks whose correct use depends on their owner. Make all
their public methods `pub unsafe fn`, and call them from `ArrayList`, `HashMap`, `ArrayHashMap`, `BufMap` and
`BufSet` inside `unsafe` blocks. Reading `m.table` stays possible, but nothing useful can be done with it in safe
code.

The alternative is private fields. That is a larger language change and is not needed for safety.

**Tests:** `memory_safety/hash_map_public_raw_table_freed.gig`, `array_hash_map_public_raw_keys_freed.gig`.

### Problem 22: freeing through the wrong allocator

**Change:**

1. Replace the zero-size `_alloc_marker` in `OwnedSlice` (`lib/std/mem.gig`, line 2817) with fields that record
   the allocator that made the allocation: its `ptr` and `vtable`.
2. `Allocator.free` (line 2915) compares them with its own and panics if they differ. The cost is two words per
   `OwnedSlice` and one comparison per `free`.
3. `FixedBufferAllocator.init(backing, buf)` (`lib/std/heap/FixedBufferAllocator.gig`, line 47) can then check
   that `buf` came from `backing`. A simpler option is to let it allocate its buffer itself:
   `init(backing, size)`.

**Tests:** `memory_safety/free_through_wrong_allocator.gig`, `fixed_buffer_allocator_foreign_buffer.gig`.

### Problem 23: `heap.checkTestAllocator()`

**Change.** Report leaks without freeing the leaked blocks. If the test runner needs to free them between tests,
give it a separate `unsafe fn` for that (`lib/std/heap.gig`, line 210, and `endPeriod` in
`lib/std/heap/debug_allocator.gig`).

**Test:** `memory_safety/check_test_allocator_frees_live_blocks.gig`.

### Problem 25: `mem.bytesAsSlice`

**Change.** Add the same compile-time check that `bytesAsValue` already has:
`if (comptime !anyBitPatternIsValid(T)) @compileError(...)` (`lib/std/mem.gig`, line 1972). See also point C.2
about `unsafe_init` types.

**Test:** `memory_safety/mem_bytes_as_slice_forges_slice.gig`.

### Problem 26: `mem.absorbSentinel`

**Change.** For a slice type without a sentinel, return the slice unchanged (`lib/std/mem.gig`, line 2107, and
`lib/std/meta.gig`, line 1108). Alternatively, make it a compile error to call it on such a type.

**Test:** `memory_safety/mem_absorb_sentinel_plain_slice.gig`.

### Problem 27: `mem.toBytes` and `mem.asBytes` show padding

**Change.** Add a compile-time helper `hasNoPadding(T)`. It checks that the sizes of all fields add up to
`@sizeOf(T)`, recursively for nested types. `toBytes` and `asBytes` (`lib/std/mem.gig`, lines 1908 and 1915)
report a compile error for types with padding. Zig's standard library has a similar helper called
`hasUniqueRepresentation`; it was not ported to Gig.

**Test:** `memory_safety/mem_to_bytes_exposes_padding.gig`.

### Problems 29, 30 and 31: size calculations that do not match the writing code

All three problems have the same pattern. The function first computes how much space it needs, and then writes
with raw pointers inside `unsafe`, without checking the bounds again. When the calculation is wrong, the write
goes past the buffer.

**General change.** Write with ordinary slice indexing, which checks bounds. After fix A these checks also stay
in release builds. A wrong calculation then causes a panic and not memory corruption. Use raw pointer writes only
where measurements show a need, and add a comment that explains why the indices are in range.

**Specific changes:**

- **29.** In `fs.path.relativeAlloc` (`lib/std/fs/path.gig`, lines 927 and 934), the computed size is one byte
  smaller than what the loop writes. Compute the size with the same steps as the loop, or build the result with a
  growing list.
- **30.** In `Uri.Component.percentEncodeAlloc` and `percentEncode` (`lib/std/Uri.gig`, lines 104–115, 150 and
  164), call `isValidChar` only once per character, or check the remaining space on every write.
- **31.** In `fmt.float.render` (`lib/std/fmt/float.gig`), make the size calculation for decimal mode
  (lines 264–267) match the code that writes the digits (lines 310–321). Large precisions with large integer
  parts are the case that is currently wrong.

**Tests:** `memory_safety/fs_path_relative_alloc_overflow.gig`, `uri_percent_encode_stateful_predicate.gig`,
`fmt_float_render_precision_overflow.gig`.

### Problem 32: `posix.mapFile`

**Change:**

1. Check with `fstat` that the requested length is not larger than the file, and return an error otherwise
   (`lib/std/posix.gig`, line 1276).
2. This does not help when another process shortens the file later. That case cannot be prevented with `mmap`.
   For this reason, other languages mark file mapping as unsafe. Make `mapFile` an `unsafe fn`, or document the
   limit clearly. Making it `unsafe fn` is the more honest choice.

**Test:** `memory_safety/posix_map_file_past_eof.gig`.

## Correct programs that are rejected

### A getter without `region(...)` on a local struct

`behavior/borrow_getter_copy_from_local.gig` and `borrow_getter_copy_from_local_value.gig` fail for the same
reason. A function without an annotation is assumed to return something that may point at its argument itself.
When the argument is the address of a local variable, the result cannot leave the function.

**Change:**

- **Short term:** when this error appears and the called function has no `region(...)` annotation, add a note
  to the error message suggesting `region(self.*)`.
- **Long term:** compute the dependency from the body of the called function. If the returned value is only read
  through the reference, and is not the reference or a pointer into the referenced variable, treat the function
  as if it had `region(self.*)`. This requires checking callees before callers. For recursive functions, fall
  back to the current rule.

### `ArrayList.get` from a local list

`behavior/borrow_list_item_copy_then_drop.gig`. `ArrayList.get` already has `region(self.*)`
(`lib/std/ArrayList.gig`, line 95). The checker still treats a value read out of the list as if it pointed into
the list, because the list keeps its items behind a raw pointer.

**Change.** In `pointeeValueOrigin` in `src/Gig/Check.zig`, give values read out of a container the lifetimes of
the values that were stored in it, without adding a loan on the container itself. The checker already tracks
references stored into containers; that information should be used here.

## Suggested order of work

1. **Fix A** (release builds). This is a small change, and without it no other guarantee holds in optimized
   builds.
2. **Fix B** (copying `unique` values) and problems 7, 9 and 10. These are small, local changes in Sema and the
   checker.
3. **Finish and test the in-progress changes.** Then apply fix C to the library types listed above, and
   fixes 14, 16 and 20.
4. **Fix D** (marker fields and `region(self)`) for problems 11, 17, 18, 19 and 24, together with the new error
   for `region(...)` annotations that have no effect.
5. **Problems 8 and 12** in the checker, and **fix E** (`Cell`) for threads.
6. **The remaining library fixes** (22, 23, 25–27, 29–32). Then go through the library's `unsafe` blocks
   against the rule in fix C.

After each step, run the matching tests, for example
`zig build test-gig -Dtest-filter=memory_safety/release_`. When all 74 new tests pass and the 241 existing tests
still pass, every problem in the audit report is fixed.

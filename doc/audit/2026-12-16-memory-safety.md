# Memory safety audit of Gig

Date: 16 December 2026. Code audited: compiler and standard library at commit `e41822e0` (the later commits up
to `70addf03` change only documentation).

## Summary

Gig promises that a program without `unsafe` blocks cannot corrupt memory: it cannot read or write outside an
allocation, use memory after it was freed, free memory twice, or keep a reference to a stack variable or a
region after it is gone. This audit checked that promise.

All problems reported in the previous rounds are fixed. The 71 test programs written for them now behave
correctly, the 241 tests of `zig build test-gig` pass, and the tests of the whole standard library pass.

The audit found 32 new problems. For each of them there is a program without `unsafe` that compiles and then
crashes, reads stale data, or overwrites other memory. Every problem was confirmed by building and running such
a program. They fall into two groups:

- 13 problems in the compiler (Sema and the safety checker `src/Gig/Check.zig`);
- 19 problems in the standard library: public functions that are safe to call but can corrupt memory when used
  in a particular way.

The four most serious problems are:

1. **Release builds are not memory safe.** `-OReleaseFast` and `-OReleaseSmall` remove all bounds checks, null
   checks and union tag checks, also from code without `unsafe` (problem 1).
2. **A single-owner (`unique`) value can be copied through a shared reference.** This gives two owners of one
   allocation and leads to double frees and use after free. Ordinary code can hit it (problem 2).
3. **`with` and struct literals can set any field.** Gig has no private fields, so code outside a type can set
   the length of an `OwnedSlice` or the internal counters of a library type. Many library problems below come
   from this (problems 5, 6 and 28).
4. **A program can jump to an arbitrary address** through `std.Io.fiber.ClaimSlot`, without `unsafe`
   (problem 16).

Each problem has a test in `test/gig/`. These 74 tests fail now and should pass once the problem is fixed (see
"Tests" at the end).

## How the audit was done

1. All test programs from the earlier rounds were run again.
2. Three reviewers worked in parallel on separate areas: the safety checker, the `unsafe` boundary in Sema
   together with the standard library, and release builds, `defer`, fiber stacks, I/O handles and threads.
3. For every suspected problem a short program was written that uses no `unsafe`. A problem counts as confirmed
   only if the program compiles and, when run, crashes, prints stale data, or changes memory it does not own.
4. All programs reported by the reviewers were built and run again independently before being included here.

## Problems in the compiler

### 1. Release builds remove safety checks

With `-OReleaseFast` or `-OReleaseSmall`, the compiler leaves out the run-time checks that make safe code safe:

| Code | Debug and ReleaseSafe | ReleaseFast and ReleaseSmall |
|---|---|---|
| `s[i]` with `i` out of bounds | panic | segmentation fault |
| `arr[8]` on a 4-element array | panic | reads stack memory and continues |
| `s[1..n]` past the end | panic | segmentation fault |
| `opt.?` when `opt` is null | panic | segmentation fault |
| reading an inactive union field | panic | treats an integer as a slice, segmentation fault |
| `@enumFromInt` with an invalid value | panic | `@tagName` reads out of bounds |
| reaching `unreachable` | panic | continues running |

Only checks written in library code survive, for example the bounds check in `OwnedSlice.get`.
`doc/zig-keywords.md` describes this behaviour as expected, as in Zig.

**Fix:** keep the safety checks in all build modes for code outside `unsafe`, or reject these build modes for
Gig programs. Unchecked operations can be offered explicitly inside `unsafe`.

**Tests:** `memory_safety/release_fast_*.gig`, `memory_safety/release_small_slice_index_oob.gig`.

### 2. A `unique` value can be copied through a shared reference

```gig
fn steal(h: &H) unique OwnedSlice(u8) {
    return h.b; // h.b is a `unique` field, h is only a shared reference
}
```

The caller now has a second owner of `h.b`. Freeing one of them leaves the other pointing to freed memory. The
same happens with `return h.*`, `return s[0]` for `s: []unique T`, `move p.buf`, `consume(p.*)` and
`const copy = p.*;` (where the copy is later destroyed automatically).

**Cause:** when the checker sees a load of a `unique` value, it creates a new owned value without checking that
the source is owned (`src/Gig/Check.zig`, handling of `.load`, around line 2020).

**Fix:** reading a `unique` value through a shared reference should be a compile error, as it already is for
indexing a local array.

**Tests:** `compile_errors/unique_copy_out_of_shared_field.gig`, `unique_copy_out_of_shared_deref.gig`,
`unique_copy_out_of_shared_slice.gig`, `unique_move_field_through_shared_ref.gig`,
`unique_consume_deref_through_shared_ref.gig`, `unique_copy_through_shared_ref_dropped.gig`.

### 3. `@splat` copies a `unique` value

`const arr: [2]unique OwnedSlice(u8) = @splat(move buf);` gives two owners of `buf`. Freeing `arr[0]` and then
reading `arr[1]` crashes.

**Cause:** `zirSplat` in `src/Sema.zig` (around line 23500) does not check the element type.
**Fix:** reject `@splat` of `unique` values.
**Test:** `compile_errors/unique_splat_duplicates.gig`.

### 4. A `frozen` value can be converted to a plain value

`const c: H = f;` where `f` is `frozen H` produces an ordinary `H` that owns the same `unique` fields as `f`.
Freeing `c.buf` and then reading `f.buf` crashes.

**Cause:** the coercion rule in `src/Sema.zig` around line 29578.
**Fix:** reject this coercion when the type contains `unique` fields.
**Test:** `compile_errors/frozen_coerce_to_plain_duplicates_owner.gig`.

### 5. `with` can change any field of a `unique` struct

```gig
const big = with(move a, .{ .len = 64 }); // a was allocated with 16 bytes
const big2 = big.set(16, 0xAA);            // writes into the next allocation
```

`OwnedSlice` relies on `len` matching the allocation. `with` lets any code change it, so `set` and `asSlice`
then access memory past the end.

**Cause:** `zirGigUniqueUpdate` in `src/Sema.zig` (around line 36285) has no restrictions. The underlying issue
is that Gig has no private fields.
**Fix:** add private fields, or allow `with` and struct literals for types with raw pointer fields only inside
the file that defines the type.
**Tests:** `memory_safety/with_rewrites_owned_slice_len.gig`, `memory_safety/with_huge_owned_slice_len_read.gig`.

### 6. Safe code can build an `OwnedSlice` around a raw pointer it receives

A safe function can be used as an allocator callback. It then receives a raw pointer and can write
`const o: mem.OwnedSlice(u8) = .{ .ptr = p, .len = len + (1 << 20), ._alloc_marker = .{} };`. Reading from `o`
goes far past the allocation.

**Cause:** initializing a raw pointer field in a struct literal does not require `unsafe`, and a safe function
can be stored where an `unsafe fn` is expected.
**Fix:** require `unsafe` for struct literals that set raw pointer fields.
**Test:** `memory_safety/safe_callback_forges_owned_slice.gig`.

### 7. Reading an `extern const` does not require `unsafe`

`extern const _start: []u8;` declares a symbol with a type the compiler cannot check. Reading it printed a length
of 72092919083256048 and then crashed. Calling extern functions and `@extern` already require `unsafe`.

**Cause:** the path that reads declarations (`analyzeNavRefInner` in `src/Sema.zig`, around line 31379) has no
check.
**Fix:** require `unsafe` to read extern variables and constants.
**Tests:** `compile_errors/extern_const_slice_read_requires_unsafe.gig`,
`compile_errors/extern_const_array_read_requires_unsafe.gig`.

### 8. `continue :label` in a labeled switch is not treated as a loop

```gig
sw: switch (start) {
    1 => print(buf.asSlice()[0]),
    0 => { alloc.free(u8, move buf); continue :sw 1; },
    else => {},
}
```

The checker analyses each branch once and does not see that branch 1 runs after branch 0. This allows use after
free, freeing twice, and references that outlive their owner.

**Cause:** `src/Gig/Check.zig` has no case for `.switch_dispatch` and handles `loop_switch_br` like an ordinary
switch (around lines 2810–2835).
**Fix:** analyse a labeled switch like a loop, repeating until the state no longer changes.
**Tests:** `compile_errors/labeled_switch_continue_use_after_free.gig`,
`labeled_switch_continue_double_consume.gig`, `labeled_switch_continue_borrow_then_free.gig`.

### 9. Vectors of references are not tracked

A `@Vector(2, &u8)` can hold references into a buffer that is then freed, or the address of a local variable that
is returned from its function.

**Cause:** `containsBorrowImpl` and `containsDataBorrowImpl` in `src/Type.zig` have no case for vector types.
**Fix:** add the vector case, or forbid references as vector elements.
**Tests:** `compile_errors/vector_of_borrows_use_after_free.gig`, `vector_of_borrows_stack_escape.gig`.

### 10. `unique &T` and `unique []T` accept shared references

`fn wrap(s: []u8) unique []u8 { return s; }` is accepted. The checker treats the result as owned memory and stops
tracking where it came from. Returning `&x` of a local as `unique &u8` is also accepted.

**Cause:** the pointer coercion in Sema only forbids conversions between `frozen` and `unique`, and `src/Type.zig`
treats `unique` pointers as owning.
**Fix:** reject the coercion from a shared reference to a `unique` pointer.
**Tests:** `compile_errors/unique_slice_from_shared_slice.gig`, `unique_ref_to_local_escapes.gig`,
`unique_slice_to_local_escapes.gig`.

### 11. A region handle loses its lifetime when passed through a function or struct

Inside `region tmp { ... }`, memory allocated with `tmp.alloc(...)` cannot leave the block. Memory allocated with
`idr(tmp).alloc(...)`, where `idr` just returns its argument, or through a struct field holding `tmp`, can leave
the block and is then read after the region was freed.

**Cause:** the checker recognises the region only by the instruction that created the handle. The handle type
`std.lang.Region` contains only a raw pointer, so its lifetime is lost after a copy.
**Fix:** give the region handle a type whose lifetime the checker tracks through copies, calls and fields.
**Tests:** `compile_errors/region_handle_through_fn_escapes.gig`, `region_handle_through_struct_escapes.gig`.

### 12. A wrapper function hides that an allocation depends on an arena

```gig
fn grab(a: &Arena) !unique OwnedSlice(u8) {
    return a.allocator().alloc(u8, 100_000, 7);
}
```

`const b = try grab(&arena); arena.deinit();` is accepted, and reading `b` afterwards crashes. Calling
`arena.allocator().alloc(...)` directly is correctly rejected. The same happens with an `ArrayList` that outlives
its `FixedBufferAllocator` or arena.

**Cause:** a special rule for calls that return a `unique` value containing only function pointers. For a
reference argument it keeps only the lifetime of the data behind the reference and drops the reference itself
(`src/Gig/Check.zig`, lines 2268 and 2300–2318).
**Fix:** keep the reference's own lifetime in this rule.
**Tests:** `compile_errors/arena_borrow_through_wrapper_fn.gig`, `fba_borrow_through_wrapper_list.gig`.

### 13. Task handles hide other lifetimes

- When a value combines a task handle with other references, for example `.{ task, region_slice }`, the
  checker keeps only the task handle's lifetime. Region memory can then leave its region.
- At a call, the checker ignores the lifetime of any argument that contains a task handle. A slice passed in the
  same tuple as the handle is no longer tied to its buffer.
- A task handle passed through a function can leave its `scope` block. Returning it directly is correctly
  rejected.

**Cause:** `LexicalOrigin.merge` (`src/Gig/Check.zig`, lines 126–127) and the call rule around line 2321.
**Fix:** track task handles separately from the other lifetimes of a value instead of letting them replace each
other.
**Tests:** `compile_errors/task_handle_masks_region_escape.gig`, `task_handle_masks_loan_in_call.gig`,
`task_handle_escapes_scope_through_fn.gig`.

## Problems in the standard library

### 14. `Writer`, `Reader` and `Io` handles can be made from any integer

These handles store their context as a plain integer (`ctx: usize`, `userdata: usize`), and both the constructor
`Writer.init(ctx, vtable)` and the fields are public. Safe code can copy the function table of a real writer and
pair it with any address:

```gig
const evil = Writer.init(0x10000, real.vtable);
evil.writeAll("pwned") catch {}; // writes to address 0x10000
```

Pairing the context of a 16-byte `Writer.Fixed` with the function table of a 48-byte one writes 48 bytes into
the 16-byte buffer. `Reader` and `Io` behave the same way.

**Files:** `lib/std/Io/Writer.gig` (line 53), `lib/std/Io/Reader.gig` (line 68), `lib/std/Io.gig`.
**Fix:** store the context as a raw pointer and make the constructor and the function table entries
`unsafe fn`, so that only `unsafe` code can create a handle.
**Tests:** `memory_safety/writer_forged_ctx_arbitrary_address.gig`, `writer_forged_vtable_overflows_buffer.gig`,
`reader_forged_ctx_arbitrary_address.gig`, `io_forged_userdata_arbitrary_address.gig`.

### 15. Several threads can write to one `Writer.Fixed` at the same time

Threads started with `scope(io)` can receive a shared reference to a `Writer.Fixed`, or a copy of its handle,
and write to it without any locking. `fixedWrite` reads the current length twice, so two threads writing at the
same time can copy data past the end of the buffer. In Debug builds this ends in an "integer overflow" panic
after the out-of-bounds write has already happened; in ReleaseFast it crashes. A second test shows lost writes.

The compiler already refuses to pass raw pointers to `spawn`. It does not apply here because the writer stores
its address as an integer.

**Files:** `lib/std/Io/Writer.gig` (`Fixed`, `fixedWrite`).
**Fix:** the change for problem 14 brings these handles under the existing `spawn` rule. Types that change their
contents through a shared reference also need locking or should not be shareable between threads.
**Tests:** `memory_safety/writer_shared_across_threads_race.gig`,
`memory_safety/writer_handle_shared_across_threads_race.gig`. These depend on timing; they failed in every run
during the audit.

### 16. A program can jump to any address through `fiber.ClaimSlot`

`ClaimSlot` has public fields `fiber_ctx` (stack pointer, frame pointer, program counter), and the safe function
`ClaimSlot.handle()` turns any slot into a `Continuation`. Resuming that continuation switches to whatever the
slot contains:

```gig
const slot: fiber.ClaimSlot = .{
    .state = 0,
    .fiber_ctx = .{ .sp = 0x7000_0000, .fp = 0, .pc = 0x4141_4141_4141 },
    .caller_ctx = .{ .sp = 0, .fp = 0, .pc = 0 },
    .payload = 0,
};
_ = slot.handle().resumeWith(.ready, 0);
```

The program crashes with the instruction pointer at `0x414141414141` and the stack pointer at `0x70000000`, both
chosen by the program. A `Continuation` can also outlive the slot it points to; claiming it then writes into a
stack frame that no longer exists.

**File:** `lib/std/Io/fiber.gig` (lines 184–200 and 250).
**Fix:** make the slot's fields private or the slot constructible only in `unsafe` code, and tie the
`Continuation` to the lifetime of its slot.
**Tests:** `memory_safety/fiber_forged_continuation_jumps.gig`,
`compile_errors/fiber_continuation_outlives_slot.gig`.

### 17. List and treap cursors work after the container is freed

A cursor of `SinglyLinkedList`, `DoublyLinkedList` or `Treap` holds a raw pointer to a node and is not tied to
its container. Each container numbers its versions from zero, so a cursor from a freed container, or from a
different container, passes the version check. Writing through such a cursor changed another allocation to
`0x4141414141414141`; reading through it returned data of a newer allocation.

**Files:** `lib/std/treap.gig`, `lib/std/SinglyLinkedList.gig`, `lib/std/DoublyLinkedList.gig`.
**Fix:** tie cursors to their container as a borrow, or give each container a unique identity that the cursor
checks.
**Tests:** `memory_safety/singly_linked_list_cursor_outlives_list.gig`,
`doubly_linked_list_cursor_outlives_list.gig`, `treap_cursor_outlives_treap.gig`,
`treap_cursor_from_other_treap.gig`.

### 18. `MultiArrayList.slice()` works after the list is freed

The view returned by `slice()` is not tied to the list. After `deinit` it reads memory that has been reused.

**File:** `lib/std/multi_array_list.gig` (lines 354 and 369).
**Test:** `memory_safety/multi_array_list_slice_outlives_list.gig`.

### 19. `MemoryPool` boxes are not tied to their pool

- A box can be used after `pool.deinit()`.
- After `pool.reset()`, the pool hands out a cell that a live box still uses, so two boxes share one cell.
- `destroy` accepts boxes from other allocators and writes an 8-byte link into them. With a 1-byte box this
  overwrites the next allocation.

The annotation `region(self, value)` on `create` does not tie the box to the pool.

**File:** `lib/std/heap/memory_pool.gig` (lines 82 and 100).
**Tests:** `memory_safety/memory_pool_deinit_with_live_box.gig`, `memory_pool_reset_with_live_box.gig`,
`memory_pool_destroy_foreign_box.gig`.

### 20. Internal raw containers are reachable through public fields

`RawList` and `RawHashMap` are no longer exported, but `HashMap.table`, the `ks`, `vs` and `hs` fields of
`ArrayHashMap`, and the `table` fields of `BufMap` and `BufSet` are public. `m.table.free()` frees the table of a
map that is still in use, and growing a copy of the table frees the original.

**Files:** `lib/std/HashMap.gig` (line 23), `lib/std/array_hash_map.gig` (lines 25–27), `lib/std/BufMap.gig`,
`lib/std/BufSet.gig`.
**Tests:** `memory_safety/hash_map_public_raw_table_freed.gig`, `array_hash_map_public_raw_keys_freed.gig`.

### 21. Containers of `unique` elements copy those elements

`ArrayList(unique T)` and `MultiArrayList` copy their elements in `clone`, and `SinglyLinkedList.get` copies the
element out of the node. Afterwards two owners exist for one allocation.

**Files:** `lib/std/RawList.gig` (line 327, used by `ArrayList.clone`), `lib/std/multi_array_list.gig`
(line 338), `lib/std/SinglyLinkedList.gig` (line 121).
**Fix:** reject `unique` element types in these containers, or move elements instead of copying them.
**Tests:** `memory_safety/array_list_of_unique_clone_duplicates.gig`,
`singly_linked_list_of_unique_get_duplicates.gig`, `multi_array_list_of_unique_clone_duplicates.gig`.

### 22. Memory can be freed through the wrong allocator

`Allocator.free` does not check that the memory came from that allocator. Freeing memory of a
`FixedBufferAllocator` through `page_allocator` unmaps a page that still holds other live allocations.
Similarly, `FixedBufferAllocator.init(backing, buf)` does not check that `buf` came from `backing`, and its
`deinit` frees the buffer through the wrong allocator.

**Files:** `lib/std/mem.gig` (line 2915), `lib/std/heap/FixedBufferAllocator.gig` (lines 47 and 106).
**Fix:** record in each `OwnedSlice` which allocator it belongs to and check it in `free`.
**Tests:** `memory_safety/free_through_wrong_allocator.gig`, `fixed_buffer_allocator_foreign_buffer.gig`.

### 23. `heap.checkTestAllocator()` frees memory that is still in use

This public function frees every block that is still allocated from `test_allocator`, including blocks the
caller still owns. Reading such a block afterwards crashes.

**Files:** `lib/std/heap.gig` (line 210), `lib/std/heap/debug_allocator.gig` (`endPeriod`).
**Fix:** only report leaks in this function, or make it available to the test runner only.
**Test:** `memory_safety/check_test_allocator_frees_live_blocks.gig`.

### 24. `std.lang.Region` can be used after `deinit`, and returns uninitialized memory

`Region.init` and `Region.deinit` are public, `Region` is an ordinary copyable struct, and `deinit` does not
consume it. Memory allocated from a region can be read after `deinit`, and `alloc` can be called after
`deinit`. In addition, `alloc` does not clear the memory it returns, so a program can read old stack contents.

**File:** `lib/std/lang.gig` (lines 1464 and 1506).
**Fix:** make `Region` a `unique` type whose `deinit` consumes it, or keep `init` and `deinit` internal to the
`region` block. Clear allocated memory, or return it in a form that has to be written before it is read.
**Tests:** `memory_safety/region_handle_deinit_then_use.gig`, `region_handle_alloc_after_deinit.gig`,
`region_alloc_uninitialized.gig`.

### 25. `mem.bytesAsSlice` can create slices from plain bytes

`mem.bytesAsSlice(T, bytes)` accepts any type, including slices and pointers. Combined with `mem.toBytes`, a
program can build a slice with any address and length and read through it.

**File:** `lib/std/mem.gig` (line 1972).
**Fix:** reject element types that contain pointers or slices.
**Test:** `memory_safety/mem_bytes_as_slice_forges_slice.gig`.

### 26. `mem.absorbSentinel` makes a slice one byte longer

For a slice without a sentinel, `mem.absorbSentinel` returns a slice that is one element longer, which includes
a byte of the next allocation.

**Files:** `lib/std/mem.gig` (line 2107) and `lib/std/meta.gig` (line 1108).
**Test:** `memory_safety/mem_absorb_sentinel_plain_slice.gig`.

### 27. `mem.toBytes` and `mem.asBytes` expose uninitialized padding

For a struct with padding between fields, the returned bytes include the padding, which contains old stack
data.

**File:** `lib/std/mem.gig` (lines 1908 and 1915).
**Fix:** reject types with padding, or zero the padding.
**Test:** `memory_safety/mem_to_bytes_exposes_padding.gig`.

### 28. Struct literals can set the internal state of library types

Because there are no private fields, a program can create
`Sha256{ .s = @splat(0), .buf = @splat(0), .buf_len = 1 << 32, .total_len = 0 }`. `peek()` then writes at index
`buf_len` without a bounds check and crashes. The same applies to `Poly1305.leftover`, the `buf_len` fields of
Blake2, Blake3, Md5 and Sha1, `Keccak` state, `process.Args`, `fs.Dir`, `fs.File` and `process.Child`; only the
`Sha256` case was run.

**File:** `lib/std/crypto/internal.gig` (line 185) for `Sha256`.
**Fix:** private fields (see problem 5); until then, bounds checks on every index taken from a field.
**Test:** `memory_safety/struct_literal_forges_hasher_state.gig`.

### 29. `fs.path.relativeAlloc` writes one byte past its buffer

`relativeAlloc(a, "/", "/var/lib", "/var")` changed the first byte of the next allocation from `V` to `/`.

**File:** `lib/std/fs/path.gig` (lines 927 and 934).
**Test:** `memory_safety/fs_path_relative_alloc_overflow.gig`.

### 30. `Uri` percent encoding trusts the caller's function twice

`Uri.Component.percentEncodeAlloc` and `percentEncode` call the caller's `isValidChar` function once to compute
the output size and again while writing. A function that returns different answers the second time makes the
encoder write three bytes per character into space reserved for one. In the test, the next allocation changed
from `NNN` to `aaa`.

**File:** `lib/std/Uri.gig` (lines 104–115, 150 and 164).
**Fix:** check the remaining space while writing, or compute the encoding in a single pass.
**Test:** `memory_safety/uri_percent_encode_stateful_predicate.gig`.

### 31. `fmt.float.render` writes past its buffer for large precisions

In decimal mode with a large precision, for numbers like `12345.6`, the size calculation is up to 16 bytes too
small. For `-1234567890123456.8` with precision 345 the function reports 363 bytes in a 347-byte buffer.

**File:** `lib/std/fmt/float.gig` (lines 264–267 compared with 310–321).
**Test:** `memory_safety/fmt_float_render_precision_overflow.gig`.

### 32. `posix.mapFile` accepts a length larger than the file

The returned slice can extend past the end of the file. Reading that part raises SIGBUS, and so does reading
after the file was shortened by `ftruncate`. This is a crash rather than memory corruption, so it is less
severe than the other problems.

**File:** `lib/std/posix.gig` (line 1276).
**Test:** `memory_safety/posix_map_file_past_eof.gig`.

## Correct programs that are rejected

These programs are correct but the compiler rejects them:

- A method without a `region(...)` annotation that returns a slice stored in a local struct (`v.slice()`) is
  rejected as "reference to local stack allocation escapes". Adding `region(self.*)` to the method fixes it.
- The same with a function that returns a copy of the struct through a reference (`get(&v)`).
- A function that returns `l.get(0)` from a local `ArrayList([]u8)` is rejected with "cannot drop unique value
  while a shared borrow is still active", although the returned slice points to the stored string, not into the
  list.

**Tests:** `behavior/borrow_getter_copy_from_local.gig`, `behavior/borrow_getter_copy_from_local_value.gig`,
`behavior/borrow_list_item_copy_then_drop.gig`.

## What was checked and found correct

- Everything reported in the previous rounds: references stored in structs, optionals, tuples, arrays, unions and
  containers; sub-slices; references returned from functions; `region(...)` annotations, also on generic
  functions and functions with more than 32 parameters; struct literals returned from functions and blocks;
  method calls on local structs; arena and fixed-buffer allocators; reading raw pointer fields from safe code;
  the allocator function table.
- `defer`, `errdefer` and automatic destruction at the end of a scope while a reference is still in use (10
  programs, all rejected).
- Stack overflow in tasks: a 2 MiB local array and deep recursion in a spawned task both stop at the guard page
  with a crash and do not overwrite other memory. The x86_64 backend touches every page of a large stack frame.
- Allocators and arenas cannot be passed to `spawn`, because they contain raw pointers.
- `@bitCast` with pointers is checked inside structs, arrays and optionals; packed structs cannot contain
  pointers; `@ptrCast`, `@constCast`, `@ptrFromInt` and `@field` on raw fields require `unsafe`.
- In the standard library: index, length and capacity checks of the containers, the sort functions, `base64`,
  `leb128`, `unicode`, number parsing, most of `fmt`, the hash functions, `Random` and all crypto algorithms
  when used through their normal API.

## Tests

The audit added 74 tests to `test/gig/`:

- 26 in `compile_errors/`: programs the compiler must reject (problems 2–4 and 7–13, and the second part of 16).
- 45 in the new directory `memory_safety/`: programs that must not corrupt memory when run (problems 1, 5, 6 and
  14–32).
- 3 in `behavior/`: the correct programs that are currently rejected.

The test runner (`test/gig/runner.zig`) has two additions:

- **`memory_safety/` tests.** Each program prints `MEMORY-UNSAFE` when it gets past the unsafe operation or
  finds that other memory changed. A test passes when the program is rejected at compile time, or when it runs
  and exits normally (with exit code 0 or with a safety panic) without printing `MEMORY-UNSAFE`. It fails when
  the program is killed by a signal such as SIGSEGV or SIGBUS, or prints the marker. A file can list further
  failure markers with `// UNSAFE-MARKER:` and build flags with `// FLAGS:` (for example `-OReleaseFast`).
  Because a compile error counts as a pass, the runner prints the compiler's message for such a pass. This makes
  it visible when a test passes only because of a typo or a renamed function.
- **`// EXPECT-ERROR-ANY: a | b` in compile error tests.** The test passes if the compiler output contains at
  least one of the listed messages. It is used where a problem can be fixed in more than one reasonable way,
  each with a different error message.

At the time of writing all 74 new tests fail, because all problems are still open, and the 241 existing tests
pass. `zig build test-gig` therefore reports failures until the problems are fixed. A single area can be run
with a filter, for example `zig build test-gig -Dtest-filter=memory_safety/`.

## Suggested order of work

1. Keep safety checks in release builds (problem 1). Without this, no other guarantee holds in optimized builds.
2. Forbid copying `unique` values through shared references, `@splat` and `frozen` conversion (problems 2–4).
3. Add private fields, or restrict `with` and struct literals for types with raw pointer fields (problems 5, 6
   and 28). This also removes most of problems 14, 16 and 20.
4. Make `Writer`, `Reader`, `Io` and `ClaimSlot` impossible to construct without `unsafe` (problems 14–16).
5. Fix the remaining checker gaps (problems 7–13).
6. Fix the library functions (problems 17–27 and 29–32).

# Port notes: containers and allocators

Batch: `lib/std/heap.gig` + `lib/std/heap/`, `ArrayList`, `HashMap` and the container modules. Guide:
[../stdlib-porting.md](../stdlib-porting.md). Run one module with
`gig test --test-filter <name> --gig-lib-dir lib --cache-dir "$(mktemp -d)" lib/std/std.gig`; each module has a
one-line `test/gig/stdlib/<module>.gig` (`// MODE: test-std <name>`). Program-level checks:
`test/gig/behavior/stdlib_containers.gig` (and the older `stdlib_collections_and_sync.gig`, still green) and
three `compile_errors/*_use_after_*.gig` files for the `unique` containers.

## Design in one page

* **A container is a `unique` handle that stores its allocator.** `deinit(self: unique T)` runs when the handle
  dies (or is overwritten in a `var`); every operation consumes it and returns it (`Error!unique T` if it may allocate, `(unique Self, Item)`
  if it removes something); reads take `&T`, and callers rebind a local `var` (`var list = ArrayList(u32).init(gpa); list = try list.append(1);`). On `error.OutOfMemory` the container is consumed (and freed by its
  `deinit`); keep a `clone()` if a retry is needed.
* **Storage layers are plain values.** A `unique` field cannot be moved out of a type that has a `deinit`
  ("cannot move a field out of a value of type ...: it has a destructor"), so containers cannot wrap an
  `ArrayList`. `RawList(T)` and `RawHashMap(K, V)` are the same code as `ArrayList`/`HashMap` as plain
  copyable structs without a destructor ("take it by value, return the new one, never use the old one");
  `ArrayList`/`HashMap` are thin shells over them and `PriorityQueue`, `PriorityDequeue`, `Deque`,
  `BitStack`, `BufSet`, `BufMap`, `ArrayHashMap`, `MultiArrayList` hold them (or the same four fields) and
  enforce uniqueness with their own handle. A plain `RawList` *field* works with update-first `with(move self, .{ .list = ... })` (`F7`).
* **No pointers into a container.** `getPtr`/`value_ptr`/`atPtr` become by-value reads plus `put`/`set`.
  `getOrPut(key, value)` takes the value to insert and returns the value in the map plus `found_existing`.
* **Cursors instead of node pointers** (linked lists, treap): a `Cursor` is a copyable token `{ node, version }`;
  the container bumps `version` on every change that can free a node, and a stale cursor panics ("stale cursor")
  instead of touching freed memory. This is a runtime check because the compiler does not track a borrow stored
  in a struct field (see findings), so an iterator that holds `&list` would not stop the list from being
  consumed.
* **Allocators keep their bookkeeping in a heap cell** (`*raw State`) behind a `unique` handle: `a.allocator()`
  borrows the handle and returns a `mem.Allocator` whose context is the cell. Queries and `reset` take `&Self`
  (they change only the cell). Allocations must not outlive the handle (as in Zig).
* Zig's names are kept; deviations are in each module's doc comment.

## Ported

| Gig file | Zig original | Covered | Deviations | Tests |
|---|---|---|---|---|
| `lib/std/heap.gig` | `heap.zig` | `page_allocator`, `page_size_min/max`, `pageSize`, re-exports below, `GeneralPurposeAllocator = DebugAllocator`, `test_allocator` + `checkTestAllocator` (see below) | page size is a constant 4096 | 4 in `heap.gig` (the `refAllDecls` test plus 3), `--test-filter heap` runs all of `heap/` too |
| `lib/std/heap/FixedBufferAllocator.gig` | `heap/FixedBufferAllocator.zig` | `init(backing, OwnedSlice)`, `initCapacity`, `initUnsafe(ptr, len)`, `allocator`, `reset`, `capacity`, `bytesUsed`, `ownsSlice`, `isLastAllocation`; freeing the last allocation takes it back | header (64 bytes) carved from the buffer; `deinit` returns an owned buffer to its allocator; no `threadSafeAllocator`, no resize/remap (the vtable has none) | 1 |
| `lib/std/heap/ArenaAllocator.gig` | `heap/ArenaAllocator.zig` | chunk list, `allocator`, `reset(.free_all/.retain_capacity/.{retain_with_limit})`, `queryCapacity`, last-allocation `free` rolls back | `init` is fallible (state cell from the child); `reset` returns nothing | 6 |
| `lib/std/heap/memory_pool.gig` | `heap/memory_pool.zig` | `MemoryPool(Item)`: `init`, `initPreheated`, `preheat`, `create(value) -> unique OwnedBox`, `destroy`, `reset`, free list | `create` takes the value and returns an `OwnedBox`; no `MemoryPoolAligned`/`Extra` | 4 |
| `lib/std/heap/debug_allocator.gig` | `heap/debug_allocator.zig` | `DebugAllocator(config)`: tracking table; detects double free, invalid free, size mismatch, leaks; poisons freed memory (`0xAA`); `detectLeaks`, `totalRequestedBytes`, `badFrees`, memory limit; `finish() Check` (Zig's `deinit() Check`); `Config.panic_on_error`; `heap.TestAllocator` = `DebugAllocator(.{ .panic_on_error = true })` | no stack traces, not thread safe, no `never_unmap`/`retain_metadata`; `deinit` (the destructor) reports and, with `panic_on_error`, panics on leaks; use-after-free is not detected beyond the poison | 8 |
| `lib/std/heap/StackFallbackAllocator.gig` | `heap.zig` `StackFallbackAllocator` | `StackFallbackAllocator(size)`: block first, fallback when full; `reset` | the block is not on the stack (one allocation from the fallback made by `init`; Gig cannot hand out a pointer into a movable by-value local) | 2 |
| `lib/std/RawList.gig` | (storage layer of `array_list.zig`) | plain growable buffer: append/insert/remove/replaceRange/resize/shrink/clone/toOwnedSlice/fromOwnedSlice | new module, not in Zig | 5 |
| `lib/std/ArrayList.gig` | `array_list.zig` (managed) | `init`, `initCapacity`, `fromOwnedSlice`, `deinit`, `items`, `get`, `set`, `swap`, `append`, `appendSlice`, `appendNTimes`, `appendAssumeCapacity`, `insert`, `insertSlice`, `replaceRange`, `pop`/`popOrNull`, `orderedRemove`, `swapRemove`, `getLast`, `getLastOrNull`/`last`, `ensureTotalCapacity(Precise)`, `ensureUnusedCapacity`, `resize`, `shrinkAndFree`, `shrinkRetainingCapacity`, `clearRetainingCapacity`, `clearAndFree`, `clone`, `toOwnedSlice`; old API and fields (`.len`, `.cap`) unchanged | growth is Zig's 1.5x+8 now (was 2x); no `sort`, `writer`, `unusedCapacitySlice` | 7 |
| `lib/std/RawHashMap.gig` | (storage layer of `hash_map.zig`) | open-addressing table, plain value | new module | covered through `HashMap` |
| `lib/std/HashMap.gig` | `hash_map.zig` | `HashMap`, `AutoHashMap`, `StringHashMap`; `get`, `contains`, `getEntry`, `put`, `putAssumeCapacity`, `putNoClobber`, `fetchPut`, `getOrPut`, `remove`, `fetchRemove`, `clearRetainingCapacity`, `clearAndFree`, `ensureTotalCapacity`, `ensureUnusedCapacity`, `count`/`len`, `capacity`, `iterator`, `keys`/`values` (owned snapshots), `clone`; existing `init/put/get/remove/len/deinit` unchanged | any key type `auto_hash` knows (slices by content); no `Context`/`max_load_percentage` parameters; by-value API. Also fixes a latent bug: `put` stopped at the first tombstone and could add a second copy of a key that sat behind it; tombstones now count in the load factor | 13 |
| `lib/std/auto_hash.gig` | `hash/auto_hash.zig`, `meta.eql` (private copy) | `hash(K, key)`, `eql(K, a, b)` for ints, floats, bool, enums, optionals, arrays, structs, tagged unions, slices | the hash is this module's own mixer, not Wyhash; will be replaced by `std.hash.autoHash` when that batch lands | 3 |
| `lib/std/PriorityQueue.gig` | `priority_queue.zig` | all of it: `push`, `pushSlice`, `peek`, `pop`, `popIndex`, `update`, `count`, `capacity`, `items`, `fromOwnedSlice`, capacity functions, iterator; all 23 original tests (+1 leak check) | managed handle (`init(allocator, context)`); iterator is a cursor | 23 |
| `lib/std/PriorityDequeue.gig` | `priority_dequeue.zig` | min-max heap: `push`, `pushSlice`, `peekMin/Max`, `popMin/Max`, `popIndex`, `update`, `fromOwnedSlice`, iterator, capacity functions | as `PriorityQueue`; the three fuzz tests are one deterministic alternating-ends test | 20 |
| `lib/std/Deque.gig` | `deque.zig` | ring buffer: `pushFront/Back` (+`Bounded`, `AssumeCapacity`, `Slice` variants), `popFront/Back`, `front`, `back`, `at`, `set`, `slices`, `iterator`, capacity functions | `initBuffer` is `fromOwnedSlice`; no `frontPtr`/`atPtr`; the fuzz test is a deterministic run against an `ArrayList` oracle | 9 |
| `lib/std/BitStack.gig` | `BitStack.zig` | `push`, `peek`, `pop`, `ensureTotalCapacity`, `count`, `push/peek/popWithState` | the `...WithState` helpers take and return the buffer and bit length by value | 4 |
| `lib/std/SinglyLinkedList.gig` | `SinglyLinkedList.zig` | `SinglyLinkedList(T)`: `prepend`, `append`, `insertAfter`, `popFirst`, `removeNext`, `remove`, `reverse`, `clear`, `len` (O(1)), cursors (`first`, `next`, `nth`, `findLast`, `get`, `set`, `countChildren`), iterator | not intrusive: owned heap nodes, generic over the payload, version-checked cursors | 4 |
| `lib/std/DoublyLinkedList.gig` | `DoublyLinkedList.zig` | `DoublyLinkedList(T)`: `append`, `prepend`, `insertAfter`, `insertBefore`, `remove`, `popFirst`, `popLast`/`pop`, `concatByMoving` (returns both lists), `len`, cursors (`first`, `last`, `next`, `prev`, `nth`, `get`, `set`), forward and reverse iterators | as above | 4 |
| `lib/std/treap.gig` | `treap.zig` | `Treap(Key, compareFn)` ordered set: `insert`, `put` (replace), `remove`, `removeAt`, `find`, `contains`, `getMin`, `getMax`, `next`, `prev`, `key`, `count`, `inorderIterator` | owned nodes + cursors; `Entry`/`getEntryFor`/`Entry.set` are `find`/`insert`/`put`/`remove`; for a map use a struct key whose comparison looks at one field | 9 |
| `lib/std/array_hash_map.gig` | `array_hash_map.zig` | `ArrayHashMap`, `AutoArrayHashMap`, `StringArrayHashMap`: insertion-ordered dense arrays + index; `keys()`, `values()` slices, `getOrPut`, `put`, `fetchPut`, `putNoClobber`, `putAssumeCapacity(New)`, `get`, `getEntry`, `getIndex`, `getKey`, `contains`, `swapRemove(At)`, `orderedRemove(At)`, `fetchSwapRemove`, `fetchOrderedRemove`, `pop`, `shrinkRetainingCapacity`, `shrinkAndFree`, `clearRetainingCapacity`, `clearAndFree`, `reIndex`, `setKey`, `clone`, iterator | no `Context`/`Adapted` variants, hash always stored, no pointers, no `sort`, `orderedRemoveAtMany`, `lockPointers`, `reinit` | 11 |
| `lib/std/multi_array_list.gig` | `multi_array_list.zig` | `MultiArrayList(T)` for structs: `items(.field)`, `get`, `set`, `setField`, `append`, `appendAssumeCapacity`, `appendBounded`, `insert`, `pop`, `swapRemove`, `orderedRemove`, `swap`, `setCapacity`, `ensureTotalCapacity`, `shrinkAndFree`, `clear...`, `clone`, `slice()`, `sort(ctx)`, `FieldEnum` | structs only (no tagged unions); `items` is read-only; no `addOne`/`addManyAt`/`orderedRemoveMany`; `sort` is an insertion sort whose `lessThan` gets the list | 10 |
| `lib/std/BufSet.gig` | `buf_set.zig` | `insert`, `contains`, `remove`, `count`, `iterator`, `allocator`, `clone`, `cloneWithAllocator`; helpers `dupeString`/`freeString` | `unique` handle; `insert`/`remove` consume | 6 |
| `lib/std/BufMap.gig` | `buf_map.zig` | `put`, `putMove` (takes `unique OwnedSlice`s), `get`, `remove`, `count`, `iterator` | no `getPtr` | 3 |

## Not ported

| Module or function | Size of the original | Reason | Class |
|---|---|---|---|
| `HashMap(K, V, Context, max_load)` parameters, `...Context`/`...Adapted` variants, `getPtr`, `removeByPtr`, `ensureTotalCapacity` with allocation-failure fuzzing | ~700 of 2200 lines | Gig has no pointers into a container; contexts need a story for state-carrying hash/eql (`anytype` context values hit the `void`-through-`tail` backend bug) | WALL-LANGUAGE (pointers), EFFORT (contexts) |
| `ArrayList`: `sort`, `writer`/`print`, `unusedCapacitySlice`, `addOne`/`addManyAsSlice` (hand out slots), `moveToUnmanaged` | ~600 | slots need a mutable slice; `sort` needs `std.sort`; `print` needs `std.fmt`/`Io.Writer` | WALL-LANGUAGE, DEPENDS (fmt/Io, sort batches) |
| `ArrayHashMap`: `sort`, `orderedRemoveAtMany`, `lockPointers`, `store_hash = false`, contexts | ~400 | `sort` needs `std.sort`; the rest is context machinery or pointer-stability checks that do not exist without pointers | DEPENDS (sort), WALL-LANGUAGE |
| `MultiArrayList`: tagged unions, `addOne`, `addManyAt`, `insertAssumeCapacity`'s slot form, `orderedRemoveMany`, `sortSpan`/`sortUnstable` | ~250 | unions need `meta.BareUnion`/`activeTag`; slot-returning functions need pointers | DEPENDS (meta), WALL-LANGUAGE |
| `heap`: `c_allocator`, `raw_c_allocator`, `smp_allocator`, `wasm_allocator`, `SmpAllocator`, `BrkAllocator`, `PageAllocator` variants, `ThreadSafeAllocator`, `LoggingAllocator`, `ScopedLoggingAllocator`, `testing.FailingAllocator` | ~3000 | no libc; the page allocator is the only system source here; logging needs `std.log`/`fmt`; the failing allocator belongs to `testing.gig` (not my file) and is easy now: a vtable over a counter in a heap cell | OUT-OF-SCOPE (libc, wasm), DEPENDS (log/fmt), EFFORT (failing allocator) |
| `DebugAllocator`: stack traces, `never_unmap`, thread safety, bucketed small-size classes | ~1300 | the tracking table covers the checks (double free, leaks, size) but not the allocation strategy; no debug-info reader to print traces | EFFORT |
| `MemoryPoolAligned`, `MemoryPoolExtra` | ~100 | `MemoryPool` rounds up to the item's alignment already; the extra options are rarely used | EFFORT |
| `SinglyLinkedList`/`DoublyLinkedList` intrusive form (`Node` embedded in a user struct, `@fieldParentPtr`) | the whole of both | intrusive nodes are raw `*Node` aliases of user memory: not expressible safely | WALL-DESIGN (decided: owned generic nodes) |
| `Treap` intrusive `Node`/`Entry.set(node)`; `SliceIterRandomOrder` test helper | ~200 | same as above; the helper needs `std.Random` | WALL-DESIGN, DEPENDS (Random) |
| `PriorityQueue`/`PriorityDequeue`/`Deque` fuzz tests with `std.testing.fuzz`/`Smith`/`FuzzAllocator`; `checkAllAllocationFailures` tests | ~200 | no fuzz engine or failing allocator yet (replaced by deterministic oracle tests) | DEPENDS (testing batch) |

## Adopting the leak-checking allocator in `std.testing` (for the owners of `testing.gig` and the test runner)

`std.testing.allocator` is still the page allocator, so leaks go unnoticed. `heap.gig` now has
`heap.test_allocator` (a `mem.Allocator` constant: a `TestAllocator` over the page allocator whose state lives in
one fixed-address page, the way `std.lang` keeps its task table) and `heap.checkTestAllocator() TestReport`
(`{ leaked_blocks, leaked_bytes, bad_frees }`; it frees the leaked blocks and resets the counters, so the next test
starts clean). Two small edits make `std.testing.allocator` meaningful:

```gig
// lib/std/testing.gig
pub const allocator = heap.test_allocator;

// lib/compiler/test_runner.gig, after each `t.func() catch ...`
const report = std.heap.checkTestAllocator();
if (report.leaked_blocks != 0 or report.bad_frees != 0) {
    std.debug.writeStderr("FAIL "); std.debug.writeStderr(t.name); std.debug.writeStderr(": memory leaked\n");
    return error.MemoryLeak;
}
```

A double or invalid free panics at the free (the test dies there). Verified here with both edits applied in a
scratch copy (not committed: `testing.gig` and the runner belong to other batches): the whole
`gig test lib/std/std.gig` run reports no leak in any module, and a test that allocates from
`std.testing.allocator` and drops the slice is reported as `LEAK <name>`.

Tests that want a private checker use
`const ta = try heap.TestAllocator.init(heap.page_allocator); const a = ta.allocator();` (its `deinit` panics on a
leak when `ta` goes out of scope; `ta.finish()` returns `.ok`/`.leak`/`.bad_free` instead). At least one test in
every container module here runs under a `TestAllocator` and ends with `ta.finish() == .ok`. The `RawList` tests
use `heap.page_allocator` explicitly and do leak (a `RawList` has no destructor).

## Findings (compiler and checker)

Minimal programs; every one was observed with `gig test` on the built compiler.

1. **`with` on a struct that has a `void` field crashes the x86_64 backend** (`panic: store: (none)`; WALL-COMPILER).
   Worked around by holding a context in `struct { value: Context, pad: u8 }` (`PriorityQueue`,
   `PriorityDequeue`).
   ```gig
   fn S(comptime C: type) type { return struct { n: usize, context: C,
       pub fn bump(self: unique @This()) unique @This() { const n = self.n + 1; return with(move self, .{ .n = n }); } }; }
   test "void field with" { const s: unique S(void) = .{ .n = 1, .context = {} }; const s2 = s.bump(); _ = s2; }
   ```
2. **A borrow stored in a struct field was not tracked** (a soundness gap at the time of the port; closed
   since). The list could be consumed while an iterator holding `&list` was alive, so the containers use
   version-checked cursors instead of iterators that hold the borrow. The compiler now rejects the program
   below at `l.bump()`: "cannot move unique value while a shared borrow is still active".
   ```gig
   const L = struct { n: usize, pub const It = struct { list: &L, i: usize };
       pub fn iter(self: &L) It { return .{ .list = self, .i = 0 }; }
       pub fn bump(l: unique L) unique L { const n = l.n + 1; return with(move l, .{ .n = n }); }
       pub fn deinit(l: unique L) void { _ = l; } };
   test "x" { const l: unique L = .{ .n = 0 }; const it = l.iter(); const l2 = l.bump(); _ = it.i; _ = l2; }   // was accepted; is rejected now
   ```
3. **A value that merely contains an `Allocator` counts as a borrow of what it was copied from** (checker
   over-approximation, because `Allocator.vtable` is a `&VTable`): `const a = map.alloc; ...; with(move map, ...)`
   fails with "cannot move unique value while a shared borrow is still active", and a function that takes `&S`
   and returns a struct holding an `Allocator` (e.g. `fn clone(self: &Raw) !Raw`) fails with "reference to local
   stack allocation escapes its enclosing scope" when called on a temporary and returned. Workarounds: read the
   fields inline (`self.table.alloc`) instead of keeping a local, and take `Self` by value in the helper. A
   different spelling of the same family, which I could not reduce further:
   ```gig
   const IntMap = std.HashMap(u32, u32);
   fn fillAssume(map: unique IntMap, n: u32) !unique IntMap { if (n == 0) return map;
       const next = map.putAssumeCapacity(n, n + 10); tail return fillAssume(move next, n - 1); }
   test "A" { const map1 = try IntMap.init(std.testing.allocator).ensureTotalCapacity(20);
       const initial = map1.capacity();                       // a usize
       const map2 = try fillAssume(move map1, 20);
       try std.testing.expectEqual(initial, map2.capacity()); // error: cannot drop unique value while a shared borrow is still active
       map2.deinit(); }
   ```
   (Making `fillAssume` return `unique IntMap` instead of `!unique IntMap` makes it compile.)
4. **A failed `catch` capture keeps the borrow alive**: `if (self.table.getEntry(key)) |e| { ...; self.table.put(...) catch |err| { return err; } }`
   fails ("cannot drop unique value while a shared borrow is still active") because the capture `e` is live in
   the block where the error path drops `self`. Compute what is needed from `e` first (`BufMap.put` detaches the
   old value as a raw pointer in an `unsafe` block).
5. `--test-filter` that matches no test exits 0 without output, so a misspelt `// MODE: test-std <filter>`
   passes vacuously. Every wrapper here was checked by temporarily breaking one expectation.
6. A `test` block in a file that is only reachable as `pub const X = @import("sub/X.gig")` from a module is not
   discovered; `heap.gig` ends with `test { @import("testing.gig").refAllDecls(@This()); }` for its sub-files
   (std.gig's `refAllDecls` goes one level).
7. Smaller: `raw`, `tail`, `move` are keywords (fields called `raw`/`tail` do not parse); a local that shadows a
   declaration of the enclosing struct (`at`, `next`, `allocator`, `Pair`) is an error; `catch |_|` is "discard of error capture"; the testing
   `expectEqual` cannot compare `*raw T` (it dereferences them); `@Enum(u16, .exhaustive,
   names, &values)` works. *(Post-proposal note: `x += 1`, local `var` / `while : (step)`, `(A, B)` tuple types `F9`, `unsafe(expr)` `F8`, and `comptime` array-producing `for (0..N) |i|` `F1` now replace the earlier recursive `tail return` probe/sift/iota helpers.)*

Things that worked and are worth knowing: `for (0..n) |i| { p[i] = ...; }` over a raw pointer inside `unsafe` is
the easy way to fill and shift memory; a recursive self-`tail return` with `unique` parameters is fine; a
`mem.OwnedSlice` has no destructor, so a slice may be turned into a bare `[]T` (built from its raw pointer in
`unsafe`) and later freed by rebuilding the pointer; a struct can be assembled field by field from a seed value
read out of scratch storage (`MultiArrayList.get`).

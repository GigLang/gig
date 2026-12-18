# Memory safety audit of Gig, with a design for the fixes

Date: 17 December 2026. Auditor: Claude Fable 5.2.

Code audited: commit `704f13e0`. The compiler (`src/`) and the standard library (`lib/`) are the same in this
commit as in `279ac22e`. Every result below was produced with a compiler built from these sources.

Line numbers refer to commit `704f13e0`. Commit `c464f588`, made while the audit was running, changes
comments, the `-O` help text and `Optimize.runtimeSafety` in `src/Sema.zig`, `src/main.zig` and
`lib/std/lang.gig`. It does not touch the code discussed here, but it moves the line numbers: add 1 to the
numbers in `src/Sema.zig`, and subtract 3 from the one in `lib/std/lang.gig`. `src/Gig/Check.zig` and the
other library files are unchanged.

## Summary

Gig promises that a program without `unsafe` cannot corrupt memory. This audit found nine ways to break that
promise and one correct program that the compiler rejects. For each of the nine there is a program without
`unsafe` that compiles and then crashes, frees memory twice, or reads freed memory. Every one was built and
run before it was included here.

| # | Problem | Where | Effect |
|---|---|---|---|
| 1 | `@TypeOf` switches off the `unsafe` check, and what it computes reaches run-time code | Sema | pointer to any address, read and write |
| 2 | A field moved out on one path is forgotten where the paths join | checker | value destroyed twice, double free |
| 3 | Copying an owned value into a result location is treated as an alias, not a move | checker | value destroyed twice, double free |
| 4 | A function pointer type can promise `region(...)` for a function that does not keep it | Sema | use after free |
| 5 | `Io.Writer.Allocating`: a slice of the buffer survives a reallocation | library, checker | use after free |
| 6 | `Allocator.dupe` and `Region.dupe` drop the lifetime of borrowed elements | library | use after free |
| 7 | `sync.Mutex(T)` loses the borrows inside `T`, and `release` stores short-lived ones | library | use after free |
| 8 | A `unique` value that is known at compile time is not tracked | Sema, checker | value handed on and destroyed twice |
| 9 | `continue :sw` can carry a reference to a variable of the prong it leaves | checker | dangling reference (no corruption with today's back ends) |
| 10 | A nested struct literal with owned fields is rejected | checker | correct program does not compile |

Problems 1, 2 and 3 are the most serious. Problem 1 gives safe code an arbitrary read and write. Problems 2
and 3 appear in ordinary code: `if (c) consume(move s.field);` and `const x: T = maybe orelse .{ ... };`.

The audit added 29 tests to `test/gig/`. All of them fail now and should pass when the problems are fixed.
All other tests of the repository pass (390 at commit `704f13e0`, 391 at `c464f588`).

Part 1 describes the problems. Part 2 is the design of the fixes. Part 3 lists the tests.

## How the audit was done, and what it did not cover

1. The whole safety checker (`src/Gig/Check.zig`) and the type predicates it uses (`src/Type.zig`) were read.
   Each suspected weakness was turned into a program without `unsafe`. A problem counts as confirmed only if
   that program compiles and misbehaves when run.
2. Six reviewers were started in parallel for the rest: the `unsafe` boundary in Sema, run-time checks in
   every build mode, containers and allocators, the runtime and concurrency, `mem`/`fmt`/`Io`, and the
   operating-system layer. All six stopped after a few minutes because the API quota ran out. Two of them had
   already written programs that pointed to problems 1 and 5; I ran those programs again and analysed them
   myself. The other four left nothing usable.
3. After that I sampled the remaining areas by hand (see "What was checked and found correct").

Because of step 2 this audit is **not complete**. These areas were only sampled and need another pass:

- index and size arithmetic inside the `unsafe` blocks of the containers, `fmt`, `unicode`, `base64`, `hash`,
  `crypto` and `sort`;
- the operating-system layer beyond the list of system-call wrappers;
- data races under `scope(io)` and the `Send`/`Sync` checks of `spawn`;
- run-time checks through the C back end;
- `src/Gig/Lower.zig` (tested through programs only, not read).

# Part 1. The problems

## 1. `@TypeOf` switches off the `unsafe` check

```gig
fn forge() &u64 {
    return @ptrFromInt(0x41414140);     // not valid in safe code
}

pub fn main() void {
    _ = @TypeOf(comptime forge());      // accepted: no `unsafe` check inside @TypeOf
    const p: &u64 = comptime forge();   // accepted: the result of the first call is reused
    std.debug.print("{d}\n", .{p.*});   // reads address 0x41414140
}
```

Without the `@TypeOf` line the compiler rejects `forge` ("'@ptrFromInt' requires an 'unsafe' block"). With it,
the program compiles and is killed by SIGSEGV at the address it chose. The same works for `undefined`, for a
call to an `unsafe fn`, and for a struct literal of `OwnedSlice`: a forged `OwnedSlice` at address
`0x41414000` followed by `set` writes to that address. No function is needed either:

```gig
const T = @TypeOf(.{@as(&u64, @ptrFromInt(0x41414140))});
const t: T = .{};          // the tuple type remembers its element as a comptime field
const p: &u64 = t[0];
```

**Cause.** `requireUnsafe` returns at once when `block.is_typeof` is set (`src/Sema.zig`, line 36363), and so
do `gigRequireSafeContainerInit` (line 36732) and the checks at lines 7056, 9529, 9647, 19225, 19256, 19437,
19765, 36501 and 36538. The idea was that code inside `@TypeOf` never runs. But it is evaluated at compile
time, and its values leave `@TypeOf` in two ways:

- The result of a comptime call is remembered. A later identical call outside `@TypeOf` takes the remembered
  result and never analyses the function body. The flag is passed on to the block of an inlined call
  (line 7498), so the body was analysed without the check the first time.
- The type of an anonymous tuple stores comptime-known elements as comptime fields, and `.{}` of that type
  produces them.

**Tests:** `compile_errors/typeof_comptime_call_skips_unsafe_check.gig`,
`typeof_tuple_comptime_field_skips_unsafe_check.gig`, `typeof_comptime_call_of_unsafe_fn.gig`,
`typeof_comptime_call_returns_undefined.gig`, `typeof_comptime_call_forges_owned_slice.gig`.

## 2. A field moved out on one path is forgotten where the paths join

```gig
fn f(cond: bool, a: unique A) void {
    if (cond) {
        eat(move a.x);
    }
    eat(move a.x);      // accepted: a.x is moved a second time
}
```

The second move is accepted. Even without it the program is wrong: `a.x` is destroyed inside `eat` and a
second time when `a` goes out of scope. With a destructor that prints, a run shows the same id destroyed
twice. With an `OwnedSlice` this is a double free; `memory_safety/field_moved_in_branch_double_free.gig` ends
with SIGSEGV because the second free unmaps a block that is in use.

The same happens when the move is in the `else` branch, in both branches, in a `switch` prong, in a loop body
that is left with `break`, and for a field of a field. It happens when the struct is a parameter or the
result of a call. It does not happen for a local that was built field by field with a struct literal.

**Cause.** The checker keeps the state of each place (initialized, moved, maybe moved) in a map, and it adds
a place to the map the first time the place is used (`src/Gig/Check.zig`, lines 2384–2388 for a load and
2811–2818 for a field value). When two paths join, `adoptPlaces`, `joinPlaces` and `mergeChanged`
(lines 319–332 and 386–397) only look at the places that are in the map of the state they merge into. That
is the state from before the branch. A field that was first used inside the branch is not in it, so its
"moved" state is dropped. After the join the field is added again as "initialized".

A local built with a struct literal works because the field stores of the literal add the field places
before the branch.

**Tests:** `compile_errors/field_moved_in_branch_then_moved_again.gig`,
`field_moved_in_both_branches_then_moved_again.gig`, `field_moved_in_switch_prong_then_moved_again.gig`,
`field_moved_in_loop_then_moved_again.gig`, `nested_field_moved_in_branch_then_moved_again.gig`,
`field_freed_in_branch_then_freed_again.gig`, `memory_safety/field_moved_in_branch_dropped_twice.gig`,
`memory_safety/field_moved_in_branch_double_free.gig`.

## 3. Copying an owned value into a result location is treated as an alias

```gig
fn f(maybe: ?unique A) void {
    const x: unique A = maybe orelse .{ .p = make(9) };
    eat(move x.p);
}   // `maybe` is destroyed here, although its payload moved into `x`
```

`f(.{ .p = make(2) })` prints `eat 2, deinit 2, deinit 2`. The same happens with `res catch .{ ... }`, with a
`switch` where one prong is a literal and another is an owned value, and with `if (c) .{ ... } else b`.
`memory_safety/result_location_copy_double_free.gig` shows it with real memory and ends with SIGSEGV.

**Cause.** When one arm of the initializer is a struct literal, the whole declaration writes through a result
pointer. The other arm then becomes `store(alloc_x, value)`. The checker has a rule for such stores
(`src/Gig/Check.zig`, lines 2272–2297): a store of a value into a fresh `alloc` is assumed to be a spill, made
only to take the value's address, and the `alloc` becomes another name for the value. Nothing is consumed.
Here the store is not a spill: `x` is a new owner. The alias is recorded in the state of the branch and is
lost at the join (the alias map is not merged). After the join `x` and the source are two separate owners of
one value, and both are destroyed.

**Tests:** `memory_safety/result_location_copy_dropped_twice.gig`,
`memory_safety/result_location_copy_double_free.gig`,
`compile_errors/result_location_copy_in_switch_prong_needs_move.gig`,
`compile_errors/result_location_copy_in_if_arm_needs_move.gig`.

## 4. A function pointer type can promise `region(...)` for a function that does not keep it

```gig
fn pickA(a: []u8, b: []u8) region(a) []u8 { return a; }
fn pickB(a: []u8, b: []u8) []u8 { return b; }          // no annotation, returns b

fn call(f: &@TypeOf(pickA), a: []u8, b: []u8) []u8 {
    return f(a, b);                                    // the checker ties the result to `a` only
}

const s = call(&pickB, keep.asSlice(), gone.asSlice()); // accepted
alloc.free(u8, move gone);                              // accepted: `s` is not tied to `gone`
std.debug.print("{d}\n", .{s[0]});                      // SIGSEGV
```

The same works through a struct field of that pointer type (a table of functions).

**Cause.** `coerceInMemoryAllowedFns` (`src/Sema.zig`, line 30042) compares `unsafe`, the calling convention,
the return type and the parameters, but not `return_region_deps`. At a call through a pointer the checker
uses the annotation of the pointer type (`src/Gig/Check.zig`, line 1826).

**Tests:** `compile_errors/fn_pointer_coercion_adds_region_promise.gig`,
`compile_errors/fn_pointer_field_coercion_adds_region_promise.gig`.

## 5. `Io.Writer.Allocating`: a slice of the buffer survives a reallocation

```gig
const a = try Writer.Allocating.init(std.heap.page_allocator);
const w = a.writer();
try w.splatByteAll('A', 4096);
const view = a.written();          // slice into the heap block
try w.splatByteAll('B', 8192);     // grows: allocates a new block, frees the old one
const c = view[0];                 // SIGSEGV
```

`a.ensureCapacity(n)` has the same effect without a writer handle. `w.writeAll(a.written())` makes the
library itself copy from the freed block.

**Cause.** `Allocating` changes its state through a shared reference: `writer`, `ensureCapacity` and
`clearRetainingCapacity` take `&Allocating` (`lib/std/Io/Writer.gig`, lines 370–397). `written()` (line 377)
returns a slice into the current block. For the checker a call with `&a` is a read. It cannot conflict with
the borrow `view`, so nothing stops the block from being freed while `view` is alive. The type is not marked
`interior_mutable`, and that marker would not help here: today it is used for the thread checks and to keep
such values out of read-only memory, not for borrows.

This is a general gap, not only a bug in one type. Any type that changes through a shared reference and also
hands out borrows of what it changes has it. The other cases in the library are `Writer.Fixed(N).buffered()`,
`Reader.Fixed.remaining()` and the `Reader` functions that return a slice of the read buffer (`buffered`,
`peek`, `take` and the delimiter functions). I found no path in them that frees or reallocates the buffer
through a shared reference, so the result there is a slice whose contents change, not a use after free.

**Tests:** `compile_errors/writer_allocating_written_then_grow.gig`,
`writer_allocating_self_append.gig`, `writer_allocating_ensure_capacity_frees_view.gig`.

## 6. `Allocator.dupe` and `Region.dupe` drop the lifetime of borrowed elements

```gig
const inner = try alloc.alloc(u8, 4096, 7);
const arr: [1][]u8 = .{inner.asSlice()};
const copy = try alloc.dupe([]u8, &arr);   // copies the slices, not the bytes
alloc.free(u8, move inner);                // accepted
const s = copy.get(0);
std.debug.print("{d}\n", .{s[0]});         // SIGSEGV
```

`Region.dupe` behaves the same.

**Cause.** Both functions are annotated `region(self)` (`lib/std/mem.gig`, line 3030; `lib/std/lang.gig`,
line 1551). That says the result depends only on the allocator. It is true when the elements are plain data.
When the element type holds a borrow, the copy holds the same borrows, and the annotation hides them.

The checker cannot find such a mistake. Inside the library the elements are copied through raw pointers, and
a value loaded through a raw pointer has no lifetime. So every `region(...)` annotation on a function with
`unsafe` code is accepted as written. I went through the signatures of all 81 annotations in `lib/std`. These
two and `Mutex.init` (problem 7) leave out a parameter whose borrows end up in the result. The other
functions that leave out a borrowed parameter (the hash map lookups, `BufMap.put`) either return stored
values or copy the parameter; I read the body of `BufMap.put`, but not all of the others.

**Tests:** `compile_errors/allocator_dupe_of_borrows_outlives_owner.gig`,
`compile_errors/region_dupe_of_borrows_outlives_owner.gig`.

## 7. `sync.Mutex(T)` loses the borrows inside `T`, and `release` stores short-lived ones

```gig
const Holder = struct { s: []u8 };

const buf = try alloc.alloc(u8, 4096, 7);
const m = try std.sync.Mutex(Holder).init(alloc, .{ .s = buf.asSlice() });
alloc.free(u8, move buf);                  // accepted
const tok, const h = m.acquire();
std.debug.print("{d}\n", .{h.s[0]});       // SIGSEGV
```

and

```gig
const m = try std.sync.Mutex(Holder).init(alloc, .{ .s = "static" });
{
    const buf = try alloc.alloc(u8, 4096, 7);
    const tok, const h = m.acquire();
    m.release(move tok, .{ .s = buf.asSlice() });   // stores a borrow of `buf` in the mutex
    alloc.free(u8, move buf);                        // accepted
}
const tok2, const h2 = m.acquire();
std.debug.print("{d}\n", .{h2.s[0]});                // SIGSEGV
```

**Cause.** `init` is annotated `region(allocator)` (`lib/std/sync.gig`, line 41), which hides the borrows in
`initial`, as in problem 6. `release` (line 93) stores `updated` through a shared reference and returns
nothing, so no value exists that could carry the lifetime of `updated`. The checker does not model a store
through `&Self`.

**Tests:** `compile_errors/mutex_init_value_borrow_outlives_owner.gig`,
`compile_errors/mutex_release_stashes_short_borrow.gig`.

## 8. A `unique` value that is known at compile time is not tracked

```gig
const p = comptime make(1);   // unique P
eat(p);
eat(p);                        // accepted
```

The program prints `eat 1, deinit 1, eat 1, deinit 1`.

**Cause.** `girGigMove` returns its operand unchanged when the operand is known at compile time
(`src/Sema.zig`, line 36432). The checker tracks instructions; a compile-time value is not an instruction, and
`consumeIfAffine` skips it (`src/Gig/Check.zig`, line 1650).

I found no way to make a compile-time `unique` value own run-time memory in safe code, so this is a broken
ownership rule and not a memory error by itself. Globals of `unique` type are already rejected, and a
`unique` local that is written as a struct literal is tracked correctly.

**Test:** `compile_errors/comptime_known_unique_used_twice.gig`.

## 9. `continue :sw` can carry a reference to a variable of the prong it leaves

```gig
sw: switch (St{ .start = n }) {
    .start => |v| {
        const local: u64 = @as(u64, v) * 3;
        continue :sw .{ .have = &local };   // accepted
    },
    .have => |p| return p.*,                // `local` belongs to a block that has ended
    .done => return 0,
}
```

The same reference leaving through `break :blk &local` is rejected ("reference to local stack allocation
escapes its enclosing scope").

**Cause.** The `.switch_dispatch` case (`src/Gig/Check.zig`, lines 3360–3392) merges the origin of the operand
into the next round but does not check it against the depth of the switch, as `.br` does for a block
(lines 3078–3090).

With both back ends that can be used today (x86_64, and C compiled with `cc -O0`, `-O2` and `-O3`) the
program reads the right value, apparently because a stack slot is not reused inside one call. I could not
make it read wrong data. It is a violation of the language rule, and it becomes a real error as soon as a
back end reuses stack slots. A borrow of an owned value that the prong frees is rejected correctly.

**Test:** `compile_errors/labeled_switch_continue_carries_local_ref.gig`.

## 10. A nested struct literal with owned fields is rejected

```gig
const S = struct { a: unique P, b: unique P };   // P has a destructor
const N = struct { inner: S, tag: u32 };

const n: N = .{ .inner = .{ .a = make(1), .b = make(2) }, .tag = 7 };
// error: cannot drop unique value while a shared borrow is still active
```

The program is correct. The error appears at the end of the scope, where `n.inner.a` and `n.inner.b` are
destroyed one after the other. The likely cause is that the pointer to `n.inner` which the compiler makes
for this is used for both fields, and the checker counts it as a borrow that is still alive while the first
field is destroyed. I could not confirm this in the AIR, because the AIR of a rejected function is not
printed. What supports it: the literal is accepted when the inner struct has only one owned field, and when
the outer struct has two inner structs with one owned field each. The same struct returned from a function is
also accepted.

**Test:** `behavior/nested_struct_literal_with_owned_fields.gig`.

## What was checked and found correct

- All 390 tests that `test/gig/` had at commit `704f13e0` pass with the compiler built from that commit.
- Borrows: an owner cannot be freed while a value that borrows it is alive, also when the borrow is kept in
  a struct that is 64 levels deep, in a struct that would hold both the owner and a slice of it, in an
  `ArrayList([]u8)`, or as a key of a `StringHashMap`. The deep struct was read both by value and through
  a reference to its innermost field. A slice from `items()` blocks `append`. A list built on an arena
  cannot leave the function that owns the arena.
- Moves: moving the same value twice is rejected through tuples, arrays, `inline for`, `@call`, struct
  literals and a comptime struct with a `unique` field.
- Destructors run exactly once for `switch` captures, `opt.?`, `orelse return`, `catch return`, tuple
  destructuring and `if (opt) |v|` inside a branch.
- Sema: `s.ptr` of a slice is a raw pointer, and indexing or slicing it needs `unsafe`. `s[0..n :0]` with
  `n == s.len` panics. `@fieldParentPtr` and `@bitCast` with pointers or optional pointers need `unsafe`. An
  enum with an invalid value can be made with `@bitCast` into a packed struct, but `switch`, `@tagName` and
  `EnumArray.get` all panic on it. `mem.zeroes` rejects types with references. A reference to a temporary
  cannot be returned. A global of `unique` type is rejected.
- Stack: a function with a 4 MiB frame, called in a fiber with a 1 MiB stack, touches every page from the
  top down before it uses the frame, in Debug, ReleaseFast and ReleaseSmall. It stops at the guard page.
- Library: `ArrayList.fromOwnedSlice` with memory of another allocator panics. The iterators of the hash
  maps and of `Deque` check their index against the container on every call, so a forged index does
  nothing. In `os/linux.gig`, 68 of the 106 public functions are `unsafe fn`; the safe ones whose signatures I
  looked at take file descriptors, not addresses. `test_allocator` is locked, and the `Io` back ends use
  atomic operations.
- A self tail call with swapped arguments (`tail return f(n - 1, b, a)`) passes the right values.

Two things that are leaks and not memory errors: `with(move s, .{ .a = new })` does not destroy the old
value of `a`, and a `frozen` value is never destroyed.

# Part 2. Design of the fixes

## Overview

| Fix | Problems | Size |
|---|---|---|
| A. The `unsafe` check does not depend on `@TypeOf` | 1 | small, in Sema |
| B. Place states are complete where paths join | 2 | small, in the checker |
| C. Sema marks spills; every other store of an owned value is a move | 3 | small, in Sema and the checker |
| D. Function pointer coercion compares `region(...)` | 4 | small, in Sema |
| E. A call that may change a value ends the borrows of its contents | 5 | medium, in the checker |
| F. Annotations in `unsafe` code must be complete | 6, 7 | medium, in the checker and the library |
| G. Types that store through `&Self` do not accept borrows | 7 | small, in the library |
| H. A `unique` binding is always an instruction | 8 | small, in AstGen and Sema |
| I. `continue :sw` is checked like `break` | 9 | small, in the checker |
| J. Pointers made for destructors are not borrows | 10 | small, in the checker |
| K. The checker fails closed at its limits | none known | small |

The common idea of A, B, C and H is that the checker must not guess. Today it guesses that code in `@TypeOf`
has no effect, that a place it has not seen yet is initialized on every path, that a store into a new slot is
a spill, and that a compile-time value needs no owner. Each guess is replaced by a fact that Sema records or
by a rule that covers all cases.

The common idea of E, F and G is that the library must not be able to make a promise the compiler cannot
check without saying so. Today a `region(...)` annotation on a function with `unsafe` code is such a promise,
and so is a method that changes its object through `&Self`.

## A. The `unsafe` check does not depend on `@TypeOf` (problem 1)

**Change.** Remove `block.is_typeof` from every condition in `src/Sema.zig` that decides whether `unsafe` is
required:

- `requireUnsafe` (line 36363): `if (block.unsafe_ctx) return;`
- `gigRequireSafeContainerInit` (line 36732): the same;
- the conditions of the form `!block.unsafe_ctx and !block.is_typeof` at lines 7056, 9529, 9647, 19225,
  19256, 19437, 19765, 36501 and 36538.

Keep `is_typeof` where it means "no run-time code is emitted": destructors, scope and region markers, error
traces (lines 6151, 18536, 18587, 23072, 23106, 37280, 37471, 37588 and 37603).

After this change the body of a function is checked in the same way wherever it is first evaluated, so the
remembered result of a comptime call is always the result of checked code. No change to the memoization is
needed. The comptime fields of tuple types are covered too, because the expression that produces the element
is checked.

**Effect on existing code.** Library code that uses `@TypeOf(expr)` with a raw-pointer operation in `expr`,
outside `unsafe`, stops compiling. Wrap those uses in an `unsafe` block. Build `lib/std` and fix what the
compiler reports; the number of places was not counted.

**Tests:** the five `compile_errors/typeof_*.gig` tests. They expect the existing message
"requires an 'unsafe' block".

## B. Place states are complete where paths join (problem 2)

**Rule.** A place that is not in the map of a path has not been touched on that path, so it is initialized
there. A join must use this rule for both sides.

**Change** in `src/Gig/Check.zig`, `PathState`:

- `joinPlaces(self, other)`: for every place in `self`, join with `other.places.get(k) orelse .initialized`.
  Then, for every place in `other` that is not in `self`, insert `join(.initialized, other_state)`.
- `adoptPlaces(self, other)`: replace the map of `self` by a copy of the map of `other`, as `adoptOrigins`
  already does for origins. It is used when `other` is the only path that continues. A place that only
  `self` knew was touched on a path that ended, so by the rule above it is initialized again, which is what
  leaving it out of the map means.
- `mergeChanged`: the same union as `joinPlaces`. It reports a change when it inserts a place whose state is
  not `.initialized`.

All three need the allocator as a parameter, because they can now insert. `mergeFrom` and the callers
(`joinArm`, the `.block`, `.br`, `.repeat`, `.switch_dispatch` and `.loop_switch_br` cases) pass it on.

`join(.initialized, .moved)` is `.maybe_moved`. That gives the right result for all cases:

- moved in one branch: maybe moved after the join, so a second move is "use of moved unique value";
- moved in both branches: moved;
- moved in a loop body that is left with `break`: maybe moved after the loop.

**Destructors.** When the struct goes out of scope, the field's `gig_drop` now sees `.maybe_moved`. The
existing code for that state (lines 2478–2494) gives the field place a drop flag, and the `move a.x` that
moved it sets the flag. This is the same mechanism that already works for a whole value moved in one branch
and for a field of a local built with a struct literal. `src/Gig/Lower.zig` needs no change.

**Aliases.** Merge the alias map too: keep an alias that exists on only one side, and keep an alias that is
equal on both sides. If the two sides give one instruction different aliases, report an internal error. After
fix C this cannot happen.

**Tests:** the six `compile_errors/field_*` and `nested_field_*` tests (message "use of moved unique value")
and the two `memory_safety/field_moved_in_branch_*` tests.

## C. Sema marks spills; every other store of an owned value is a move (problem 3)

**Change in Sema.** Add a side table `gig_spill_allocs` next to `gig_drop_projs`. Where Sema creates a
temporary slot only to take the address of a value (the `alloc` + `store` + pointer cast that `analyzeRef`
emits for `&value` and for a method call on a value), it records the `alloc` instruction in the table.

**Change in the checker** (`src/Gig/Check.zig`, lines 2272–2297). Replace the test `is_const_spill` by
`c.sema.gig_spill_allocs.contains(d_idx)`. A spill stays an alias. Every other store of a `unique` value
consumes the value (`consumeIfAffine`) and makes the destination an initialized place.

**Result for the reported programs.**

- `maybe orelse .{ ... }`: on the path where `maybe` has a payload, the store moves the payload, so `maybe`
  is moved. On the other path `maybe` is empty. The join of moved and empty is moved, and `maybe` is not
  destroyed. The same holds for `catch`.
- `switch (k) { 0 => .{ ... }, else => b }` and `if (c) .{ ... } else b`: `b` is moved on one path only. It
  has a destructor, so it needs a drop flag, and the store is not an explicit `move`. The existing error
  appears: "…one of its moves is not an explicit 'move'". The program is accepted when the arm is written
  `else => move b`. That form is already handled correctly today.

**Effect on existing code.** `const x: T = y;` with an explicit type and a `unique` `y` now moves `y`: `y`
cannot be used afterwards. Without the type, `x` and `y` are one instruction and nothing changes. To make
both forms equal, AstGen can wrap an identifier that initializes a `const` in an implicit `move`
(`moveIfBindingIdent`), as it does for call arguments. This is optional.

**Optional improvement.** `Lower.zig` could set the drop flag at any instruction that consumes a flagged
place, not only at `gig_move`. Then the explicit `move` would not be required in the two rejected forms.

**Tests:** `memory_safety/result_location_copy_dropped_twice.gig` and `result_location_copy_double_free.gig`
(they must run and print the expected line), `compile_errors/result_location_copy_in_switch_prong_needs_move.gig`
and `result_location_copy_in_if_arm_needs_move.gig` (message "explicit 'move'").

## D. Function pointer coercion compares `region(...)` (problem 4)

**Change** in `coerceInMemoryAllowedFns` (`src/Sema.zig`, line 30042). With `s` and `d` the
`ReturnRegionDeps` of the source and the destination:

- `d` has no annotation: allowed. Callers through such a pointer already assume that the result may borrow
  from every argument.
- `d` has an annotation and `s` has none: rejected. A function whose dependencies are not declared cannot
  keep a promise.
- both have one: allowed when `s.direct` is a subset of `d.direct`, and `s.deref` is a subset of
  `d.direct | d.deref`.
- when the pointer is mutable (`dest_is_mut`), require equality.

Add a result `fn_region_deps` to the coercion error with the note "the function pointer type promises
'region(...)' that the function does not declare". Print the annotation in the name of a function type, so
that the two types in the message differ.

An unannotated function could later be accepted when the summary inferred by the checker proves the promise.
This is not needed now.

**Tests:** the two `compile_errors/fn_pointer_*` tests. They accept a message that contains "expected type"
or "region".

## E. A call that may change a value ends the borrows of its contents (problem 5)

The library needs types that change through a shared reference: a writer is copied into every function that
prints. The checker must know them, and it must stop borrows of their contents from living across a change.

**Marker.** Every type whose methods change it through `&Self` declares `pub const interior_mutable = true;`.
`Writer.Fixed`, `Discarding`, `Mutex`, the `Io` back ends and the readers already do. Add it to
`Writer.Allocating`. The helper `gigTypeHasInteriorMutability` in Sema already reads the marker.

**Definitions** for the checker, with `P` a place (or a parameter) whose type is interior-mutable:

- A *handle* of `P` is a reference to `P` itself (`&a`, a pointer whose pointee type is the interior-mutable
  type), or a value whose origin has a loan on `P` and whose type contains no data borrow. The `Writer`
  returned by `a.writer()` is of the second kind: it holds a raw pointer and a table of functions.
- A *content borrow* of `P` is any other live value whose origin has a loan on `P` and whose type contains a
  data borrow (`containsDataBorrow`). `a.written()` is one.

For a parameter of type `&X` with an interior-mutable `X`, "has a loan on `P`" means "has the parameter in
its parameter masks".

**Rule.** At a call that receives a handle of `P` as an argument, no content borrow of `P` may be alive after
the call, and none may be another argument of the same call. Otherwise report: "cannot call a function that
may change '{type}' while a shared borrow is still active".

**Change** in the `.call` case of `src/Gig/Check.zig`. For each argument that is a handle of some `P`, go
through `state.origins` and `state.slot_origins` exactly as `checkNoLiveBorrow` does, but keep only holders
that are content borrows of `P`. The liveness sets are already computed. The other arguments are checked with
the existing `ConcurrentArgs`.

**Result.**

- `const view = a.written(); try w.splatByteAll(...); use(view);` is rejected at the write.
- `w.writeAll(a.written())` is rejected: the handle and the content borrow are arguments of one call.
- `try testing.expectEqualStrings("x", fixed.buffered());` stays valid: the borrow is not used after a later
  call. This is the common use: 41 of the 49 calls of `buffered()` in `lib/std` are written this way.
- A function `fn f(w: Writer, s: []u8)` that writes `s` to `w` is checked at its call sites, where the
  loans are known.

The rule is conservative. A call that only reads, such as `a.capacity()`, also ends content borrows. If this
turns out to be a burden, a method can be given a way to declare that it does not change its object. Do not
add that before it is needed.

**Simpler alternative.** Forbid safe methods of interior-mutable types from returning data borrows at all
(an error at the declaration of `written`, `buffered`, `remaining` and the `Reader` functions named in
problem 5). This needs no change in the checker, but it removes an API that `lib/std` alone uses in more than
50 places, so the rule above is preferred.

**Tests:** the three `compile_errors/writer_allocating_*` tests. They accept the message above, or the
messages that the simpler alternative would produce.

## F. Annotations in `unsafe` code must be complete (problems 6 and 7)

### F.1 Correct the three annotations

- `Allocator.dupe` (`lib/std/mem.gig`, line 3030): `region(self, m.*)`.
- `Region.dupe` (`lib/std/lang.gig`, line 1551): `region(self, items.*)`.
- `Mutex.init` (`lib/std/sync.gig`, line 41): `region(allocator, initial)`. With fix G this is only a
  second line of defence.

### F.2 A `.*` dependency on plain data is empty

With F.1 alone, `alloc.dupe(u8, tmp.asSlice())` would tie the copy to `tmp`. The reason is in
`pointeeValueOrigin` (`src/Gig/Check.zig`, line 1386): when nothing is recorded for the pointee, it falls back
to the origin of the pointer itself. For bytes that is wrong, because bytes hold no borrows.

**Change** in `computeCallReturnOrigin` (line 1879): when the mode of an argument is `.deref` and the pointee
type of the argument contains no borrow (`!arg_ty.childType(zcu).containsBorrow(zcu)`), the argument
contributes nothing. After this, `dupe(u8, ...)` gives a result that depends on the allocator only, and
`dupe([]u8, ...)` gives one that also depends on what the elements borrow.

### F.3 The compiler checks that an annotation is complete

The mistake in `dupe` and `Mutex.init` is easy to make again: the annotation is right for plain element
types and wrong for element types with borrows. The compiler can find it from the types alone.

**Rule.** Consider a function with an explicit `region(...)` annotation whose body uses raw-pointer
operations (the checker's `has_raw_ops`), so that the checker cannot verify the annotation. Let `R` be the set
of borrow types that occur in the return type, also behind raw pointers and inside structs. For each
parameter that the annotation does not list, let `Q` be the set of borrow types that occur in its type. If
`R` and `Q` have a type in common, the function is rejected: "'region(...)' does not list parameter '{name}',
whose borrows of type '{type}' can be part of the result".

Table types that hold only function pointers (`&Allocator.VTable`) do not count, as in `containsDataBorrow`.

The check runs at the end of `Check.run`, once per instantiation, so a generic function is checked for the
types it is used with:

- `dupe(u8, m)`: the result holds no data borrow; accepted with `region(self)` or `region(self, m.*)`.
- `dupe([]u8, m)`: the result and `m` both hold `[]u8`; `region(self)` is rejected.
- `Mutex(Holder).init(allocator, initial)`: the result and `initial` both hold `[]u8`; `region(allocator)` is
  rejected.

**Functions that the rule rejects although they are right.** `HashMap([]u8, []u8).get(self, key)` is
annotated `region(self.*)` and does not list `key`. The result is a stored value and never the key, but the
compiler cannot see that. The same holds for `getEntry`, for the `array_hash_map` lookups, and for
`BufMap.get` and `BufMap.put`. There are two ways to deal with them:

1. Split the function. An `unsafe fn` finds the index, and a safe function without raw operations reads the
   element through a method that takes only `self` and the index. The safe function has no raw operations,
   so the checker verifies its annotation by following the values.
2. Add a way to write an unchecked annotation: `unsafe region(self.*)`. The parser accepts `unsafe` before
   `region` in a function prototype, and F.3 skips such a function. Every unchecked promise in the library
   is then marked with the word `unsafe` and can be found with a search.

Option 2 is the smaller change and is recommended. `unsafe fn` functions are not checked by F.3, because
their callers are already responsible.

**Tests:** `compile_errors/allocator_dupe_of_borrows_outlives_owner.gig` and
`region_dupe_of_borrows_outlives_owner.gig`. After F.1 and F.2 the free is rejected with "cannot move unique
value while a shared borrow is still active".

## G. Types that store through `&Self` do not accept borrows (problem 7)

`Mutex.release` stores its argument in memory that outlives the call, through a shared reference. No return
value carries the lifetime, so a rule about return values (F) cannot help. The rule in E does not help
either: nothing is borrowed from the mutex here, something is stored into it.

**Change.** A generic type that stores caller data through `&Self` rejects payload types with borrows:

```gig
comptime {
    if (std.meta.containsBorrow(T)) {
        @compileError("Mutex(T): the protected type must not contain borrows; store an owned value");
    }
}
```

Add `std.meta.containsBorrow` next to `std.meta.isAffine` (`lib/std/meta.gig`, line 964). It can be written
with `@typeInfo`, in the same way: a pointer that is neither `raw` nor `unique` is a borrow, and the function
looks into raw and unique pointers, optionals, error unions, arrays, structs and unions.

All uses of `Mutex` in the library and in the tests protect plain data (`u32`, `u64`, counters), so nothing
existing is affected. `Mutex` is the only type I found in `lib/std` whose safe API stores a caller's value
through `&Self` without returning something that carries its lifetime. (`MemoryPool.create` returns a box
that does, and `spawn` has its own rule.) A type added later (a channel, a cell) needs the same guard; add
this to the rule for library code from the previous audit.

**Tests:** `compile_errors/mutex_release_stashes_short_borrow.gig` and
`mutex_init_value_borrow_outlives_owner.gig`. They accept "must not contain borrow" or, if only F.1 is done,
"while a shared borrow is still active".

## H. A `unique` binding is always an instruction (problem 8)

The checker tracks instructions. A compile-time value is not one. The fix gives every `unique` binding an
instruction.

**Change in AstGen.** For `const x = init;`, emit a new extended instruction `gig_own(init)` and bind `x` to
it. AstGen already emits a `gig_drop` for every such binding, so this adds one more marker of the same kind.

**Change in Sema.** `girGigOwn`: when the block is a run-time block, the type of the operand is affine
(`isAffine`) and the operand is known at compile time, emit `gig_move` with the constant as operand and
return that instruction. In every other case return the operand, so nothing changes for other values.
In `girGigMove` (line 36432) keep the shortcut for compile-time operands only when the type is not affine.

The checker then sees an instruction with its own place (the `.gig_move` case at line 2416 already does
`state.places.put(inst, .initialized)`), and the second use is "use of moved unique value". `Lower.zig`
removes the marker and forwards the constant, so the generated code does not change.

**Test:** `compile_errors/comptime_known_unique_used_twice.gig`.

## I. `continue :sw` is checked like `break` (problem 9)

**Change** in `src/Gig/Check.zig`. Give `LoopTarget` the fields that `BlockTarget` has: `target_depth`,
`active_regions_at_entry` and `active_scopes_at_entry`. Fill them in the `.loop_switch_br` case
(line 3273). In the `.switch_dispatch` case (line 3360), when the operand type contains a borrow or a task
handle, call `checkOriginValidAt(op_orig, lt.target_depth, lt.active_regions_at_entry,
lt.active_scopes_at_entry, false)`, and the same for the pointee origin when the operand is a pointer. This
is what `.br` does at lines 3078–3093.

**Test:** `compile_errors/labeled_switch_continue_carries_local_ref.gig` (message "escapes its enclosing
scope").

## J. Pointers made for destructors are not borrows (problem 10)

Sema records the field projections it creates for destructors in `gig_drop_projs`. The checker already
skips the "moved" check for them (lines 2741 and 2796).

**Change.** In the field-pointer cases of `src/Gig/Check.zig` (line 2730), when the instruction is in
`gig_drop_projs`, also put it into `binding_ptrs`. `checkNoLiveBorrow` skips holders in `binding_ptrs`
(line 1619), so the pointer to `n.inner` no longer blocks the destructor of `n.inner.a`.

The cause of this problem is not confirmed (see problem 10). Start by printing the AIR of the test before
the checker runs. If the pointer that blocks the destructor is not in `gig_drop_projs`, Sema has to record it
there first.

**Test:** `behavior/nested_struct_literal_with_owned_fields.gig`. It also checks the order and number of the
destructor calls.

## K. The checker fails closed at its limits

No failing program is known for these three places. Each gives up silently, and the result of giving up is
"accepted".

- **Labeled switch.** The loop over `continue :sw` edges stops after 16 rounds (line 3290) and uses the state
  it has. Report an error when the state still changes after the last round.
- **Loops.** `.loop` checks the body exactly twice (lines 3394–3416). Repeat until the state at the back edge
  stops changing, with the same limit and the same error. The previous fix document asked for this as well.
- **Chains.** `resolveRoot` and `markHolderRef` follow at most 32 steps (lines 443 and 785). The chains are
  finite, so remove the limit. Field chains of up to 64 levels were tested and are handled correctly today.
  I did not find out which part of the checker covers them, so the limit should not be relied on.

## Order of work

1. **A.** One small change in Sema, and it closes the arbitrary read and write. Then rebuild `lib/std` and
   wrap the uses of `@TypeOf` that now need `unsafe`.
2. **B and J.** Both are in the place and borrow handling of the checker. B makes fields maybe moved in more
   cases, and J removes a false error in the same code, so they should be tested together.
3. **C.** Needs the side table from Sema. After C, run the whole standard library: `const x: T = y` with a
   `unique` `y` now moves `y`.
4. **D, H and I.** Independent and small.
5. **F.1, F.2 and G.** Library changes with one change in the checker. Then **F.3** with the `unsafe region`
   form, which needs a parser change.
6. **E.** The largest change in the checker. Mark `Writer.Allocating` first.
7. **K.**

After each step run the tests of that step, for example
`zig build test-gig -Dno-lib -Dtest-filter=typeof_`, and then the whole suite. When the 29 new tests pass and
the other tests still pass, every problem in this report is fixed.

# Part 3. Tests

The audit added 29 tests to `test/gig/`. They follow the rules of `test/gig/runner.zig` at commit `704f13e0`:
a test in `compile_errors/` must be rejected with one of the listed messages, and a test in `memory_safety/`
must run and print exactly the expected line.

| Problem | Tests | Expected after the fix |
|---|---|---|
| 1 | `compile_errors/typeof_comptime_call_skips_unsafe_check.gig`, `typeof_tuple_comptime_field_skips_unsafe_check.gig`, `typeof_comptime_call_of_unsafe_fn.gig`, `typeof_comptime_call_returns_undefined.gig`, `typeof_comptime_call_forges_owned_slice.gig` | rejected: "requires an 'unsafe' block" |
| 2 | `compile_errors/field_moved_in_branch_then_moved_again.gig`, `field_moved_in_both_branches_then_moved_again.gig`, `field_moved_in_switch_prong_then_moved_again.gig`, `field_moved_in_loop_then_moved_again.gig`, `nested_field_moved_in_branch_then_moved_again.gig`, `field_freed_in_branch_then_freed_again.gig` | rejected: "use of moved unique value" |
| 2 | `memory_safety/field_moved_in_branch_dropped_twice.gig`, `memory_safety/field_moved_in_branch_double_free.gig` | runs; every value destroyed once |
| 3 | `memory_safety/result_location_copy_dropped_twice.gig`, `memory_safety/result_location_copy_double_free.gig` | runs; every value destroyed once |
| 3 | `compile_errors/result_location_copy_in_switch_prong_needs_move.gig`, `result_location_copy_in_if_arm_needs_move.gig` | rejected: "explicit 'move'" |
| 4 | `compile_errors/fn_pointer_coercion_adds_region_promise.gig`, `fn_pointer_field_coercion_adds_region_promise.gig` | rejected |
| 5 | `compile_errors/writer_allocating_written_then_grow.gig`, `writer_allocating_self_append.gig`, `writer_allocating_ensure_capacity_frees_view.gig` | rejected |
| 6 | `compile_errors/allocator_dupe_of_borrows_outlives_owner.gig`, `region_dupe_of_borrows_outlives_owner.gig` | rejected: "while a shared borrow is still active" |
| 7 | `compile_errors/mutex_init_value_borrow_outlives_owner.gig`, `mutex_release_stashes_short_borrow.gig` | rejected |
| 8 | `compile_errors/comptime_known_unique_used_twice.gig` | rejected: "use of moved unique value" |
| 9 | `compile_errors/labeled_switch_continue_carries_local_ref.gig` | rejected: "escapes its enclosing scope" |
| 10 | `behavior/nested_struct_literal_with_owned_fields.gig` | compiles and runs |

The tests for problems 4, 5 and 7 use `EXPECT-ERROR-ANY` with more than one message, because the message
depends on which form of the fix is chosen. Where a fix in Part 2 names a message, the test contains it. If
a fix is implemented with another message, change the expectation line of the test.

The two `memory_safety/*_dropped_twice.gig` tests print `D;` from a destructor and list `D;D;` as a marker
that always fails the run. Each scenario runs once on the path that moves the value and once on the path that
keeps it, so the tests also fail if a fix stops destroying a value that was not moved.

At commit `704f13e0`, with the compiler built from the committed sources: the 29 new tests fail, each for the
reason described in Part 1, and the 390 existing tests pass. The whole suite was run again with the compiler
built from commit `c464f588`: the same 29 tests fail and the 391 other tests pass.

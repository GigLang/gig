# Memory safety audit of Gig, with a design for the fixes

Date: 17 December 2026. Auditor: Claude Fable 5.2.

**This is the second version.** The first version was reviewed by Junie (`gemini-4-carbon`) in
[`gemini4carbon-memory_safety-2026.12.17-zig-be248cc1-gig-3f552363.md`](gemini4carbon-memory_safety-2026.12.17-zig-be248cc1-gig-3f552363.md).
I checked every claim of that review by running a program or by reading the code. Then I built the fixes in a
private copy of the compiler (the prototype) to test the designs. This version contains the result:

- five more problems: two found by the review (3b, 6b), two that the review described as defects of my fix B
  but that are in today's compiler (2b, 2c), and one found while building the prototype (8b);
- more ways to reach problems 1, 4, 8 and 9, found by the review;
- corrected designs for fixes A, B, C, E, G, H and I, and smaller changes to D, F and J;
- a prototype of fixes A to J as a patch. With it, all 449 tests of the repository and the tests of the
  standard library pass;
- 29 more tests, and the three tests for problem 5 rewritten.
- added after the first issue of this version: the changes to the documentation that the fixes need, in the
  same patch (see "Documentation changes in the patch").

Part 4 lists every point of the review with what I found.

Code audited: commit `24225d11`. The compiler (`src/`) and the standard library (`lib/`) are the same in this
commit as in `c464f588`. Line numbers refer to commit `24225d11`. Every result below was produced with a
compiler built from these sources.

## Summary

Gig promises that a program without `unsafe` cannot corrupt memory. This audit found fourteen ways to break an
ownership or lifetime rule in a program without `unsafe`, and one correct program that the compiler rejects.
For each of the fourteen there is a program that the compiler accepts. For problems 1 to 7 that program then
crashes, frees memory twice, or reads freed memory. Every program was built and run before it was included.

| # | Problem | Where | Effect |
|---|---|---|---|
| 1 | `@TypeOf` switches off the `unsafe` check, and what it computes reaches run-time code | Sema | pointer to any address, read and write |
| 2 | A field moved out on one path is forgotten where the paths join | checker | value destroyed twice, double free |
| 2b | *new:* the fields of a struct share one drop flag | checker, Lower | a field is destroyed twice when the whole struct is moved on one path |
| 2c | *new:* the whole struct is moved on one path and one of its fields on another | checker | a field is destroyed twice |
| 3 | Copying an owned value into a result location is treated as an alias, not a move | checker | value destroyed twice, double free |
| 3b | *new:* an owned value gets a second name in an inner block (a second `const`, a capture, destructuring) | checker | value destroyed twice, double free; in the simplest form the compiler stops with an internal error |
| 4 | A function pointer type can promise `region(...)` for a function that does not keep it | Sema | use after free |
| 5 | `Io.Writer.Allocating`: a slice of the buffer survives a reallocation | library | use after free |
| 6 | `Allocator.dupe` and `Region.dupe` drop the lifetime of borrowed elements | library | use after free |
| 6b | *new:* `Region.dupe` copies elements that have an owner | library | two owners of one buffer, use after free |
| 7 | `sync.Mutex(T)` loses the borrows inside `T`, and `release` stores short-lived ones | library | use after free |
| 8 | A `unique` value that is known at compile time is not tracked | Sema, checker | value handed on twice; never destroyed if it is not handed on |
| 8b | *new:* a `unique` value of a type without fields is not tracked | Sema | value handed on twice; a `must_consume` value is accepted unused; its destructor never runs |
| 9 | `continue :sw` can carry a reference to a variable of the prong it leaves | checker | dangling reference (no corruption with today's back ends) |
| 10 | A nested struct literal with owned fields is rejected | checker | correct program does not compile |

Problems 1, 2, 2b, 3 and 3b are the most serious. Problem 1 gives safe code an arbitrary read and write. The
others appear in ordinary code: `if (c) consume(move s.field);`, `if (c) consume(move s);`,
`const x: T = maybe orelse .{ ... };` and `if (c) { const b = a; ... }`.

Problems 8 and 8b break the ownership rule but do not corrupt memory by themselves: I found no way for a
value that is known at compile time to own run-time memory in safe code, and a value without fields owns
nothing.

**State of the fixes.** Fixes A to J exist as a prototype:
[`fable5.2-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.prototype.patch`](fable5.2-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.prototype.patch)
(10 files, 393 lines added, 86 removed). It applies to commit `24225d11` with `git apply`. It is **not**
applied to the repository. With the prototype, all 449 tests in `test/gig/` pass, and so do the tests of the
standard library. Four parts of the design are not in the prototype and are not tested: K, F.3, G.2 and E.2.
See "The prototype" in Part 2.

**Tests.** `test/gig/` now holds 58 tests from this audit. With the compiler built from commit `24225d11`,
55 of them fail, each for the reason described in Part 1. The other three are correct programs that pass now
and must keep passing; a fix that is too broad breaks them. The 391 other tests of the repository pass.

Part 1 describes the problems. Part 2 is the design of the fixes. Part 3 lists the tests. Part 4 answers the
review.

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
4. For the second version, each claim of the review about the compiler or the library was tested with a
   program on the unchanged compiler. A claim about a fix was checked against the text of the first version
   and the source. For fixes A, I and J, I also built the fix as the first version described it and ran the
   programs.
5. Each fix was then built in a private copy of the sources. After each fix I ran the tests of that problem,
   and at the end the whole suite and the tests of the standard library (`gig test lib/std/std.gig`), with
   empty caches.

Because of step 2 this audit is **not complete**. These areas were only sampled and need another pass:

- index and size arithmetic inside the `unsafe` blocks of the containers, `fmt`, `unicode`, `base64`, `hash`,
  `crypto` and `sort`;
- the operating-system layer beyond the list of system-call wrappers;
- data races under `scope(io)` and the `Send`/`Sync` checks of `spawn`;
- run-time checks through the C back end;
- `src/Gig/Lower.zig` (read only where the prototype changes it).

The prototype was tested on Linux with the x86_64 back end only.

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

**Cause.** `requireUnsafe` returns at once when `block.is_typeof` is set (`src/Sema.zig`, line 36364), and so
do `gigRequireSafeContainerInit` (line 36733) and the checks at lines 7057, 9530, 9648, 19226, 19257, 19438,
19766, 36502 and 36539. The idea was that code inside `@TypeOf` never runs. But it is evaluated at compile
time, and its values leave `@TypeOf` in three ways:

- The result of a comptime call is remembered. A later identical call outside `@TypeOf` takes the remembered
  result and never analyses the function body. The flag is passed on to the block of an inlined call
  (line 7499), so the body was analysed without the check the first time.
- The type of an anonymous tuple stores comptime-known elements as comptime fields, and `.{}` of that type
  produces them.
- *(found by the review)* A function that returns a type is also remembered. Its body can compute a forged
  value and store it in a declaration of the type:

```gig
fn Forged(comptime n: u8) type {
    const p: &u64 = @ptrFromInt(0x41414140);
    return struct { pub const ref: &u64 = p; };
}
_ = @TypeOf(Forged(0){});               // the body runs without the check
const q: &u64 = Forged(0).ref;          // accepted; reading q.* is a SIGSEGV
```

**Tests:** `compile_errors/typeof_comptime_call_skips_unsafe_check.gig`,
`typeof_tuple_comptime_field_skips_unsafe_check.gig`, `typeof_comptime_call_of_unsafe_fn.gig`,
`typeof_comptime_call_returns_undefined.gig`, `typeof_comptime_call_forges_owned_slice.gig`,
`typeof_generic_type_skips_unsafe_check.gig`.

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
(with or without `break`), and for a field of a field. It happens when the struct is a parameter or the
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

### 2b. The fields of a struct share one drop flag

```gig
const Pair = struct { first: unique P, second: unique P };   // P has a destructor, Pair has none

fn f(c: bool) void {
    const p = makePair();
    if (c) consume(move p);
}   // f(true): `first` is destroyed inside `consume` and again here
```

`f(true)` prints `D2;D1;` inside `consume` and then `D1;` at the end of `f`. It happens when `p` is a struct
literal, the result of a call or a parameter, and also for a tuple
(`if (c) { const x, const y = move pair; ... }`). `memory_safety/struct_moved_in_branch_double_free.gig`
shows it with real memory and ends with SIGSEGV.

**Cause.** A struct without a destructor of its own is destroyed field by field, so there is one `gig_drop`
for each field. After the `if`, `p` is maybe moved, and each of these drops becomes a conditional drop. Both
use the drop flag of `p`: the `gig_drop` case walks up to the enclosing place and takes its flag
(`src/Gig/Check.zig`, lines 2458–2475). The lowered conditional drop is "read the flag, set it to false,
destroy if it was false" (`src/Gig/Lower.zig`, lines 382–387). The drop of `second` runs first and clears
the flag. The drop of `first` then reads false and destroys the field again.

This problem does not depend on problem 2. It is in the compiler today, also for a local built with a struct
literal.

**Tests:** `memory_safety/struct_moved_in_branch_fields_dropped_twice.gig`,
`memory_safety/struct_moved_in_branch_double_free.gig`.

### 2c. The whole struct is moved on one path and one of its fields on another

```gig
const p: Pair = .{ .first = make(1), .second = make(2) };
if (c) {
    consume(move p);
} else {
    take(move p.first);
}
```

On the `else` path the program prints `D1;` inside `take` and then `D2;D1;` at the end of the scope: `first`
is destroyed twice.

**Cause.** The drop of `p.first` uses the flag of `p` (see 2b). Only `move p` sets that flag. `move p.first`
does not, so on the path that moves the field the flag is false and the field is destroyed again.

**Test:** `memory_safety/whole_and_field_moves_on_different_paths.gig`.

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
Here the store is not a spill: `x` is a new owner. After the join `x` and the source are two separate owners
of one value, and both are destroyed.

**Tests:** `memory_safety/result_location_copy_dropped_twice.gig`,
`memory_safety/result_location_copy_double_free.gig`,
`compile_errors/result_location_copy_in_switch_prong_needs_move.gig`,
`compile_errors/result_location_copy_in_if_arm_needs_move.gig`.

### 3b. An owned value gets a second name in an inner block

*(The review found the first form. The other forms and the loop were found while checking it.)*

```gig
const a = make(1);
if (c1) {
    take(move a);
} else if (c2) {
    const b = a;        // a second name for the same value
    _ = b;
}                       // `b` ends here: the value is destroyed
                        // `a` ends at the end of the function: destroyed again
```

With `c1` false and `c2` true the destructor runs twice.
`memory_safety/alias_binding_in_branch_double_free.gig` shows it with real memory.

The same happens with every form that gives the value another name without `move`:

- `const b: unique P = a;` (with a type);
- `const x, const y = pair;` (destructuring; both elements are destroyed twice);
- `const v = h.buf;` (a field);
- `if (opt) |v| { ... }` and `switch (u) { .a => |v| { ... }, ... }` when the capture is not handed on;
- `opt.?` and `@as(T, a)`;
- any of these in a loop body: a value that was created before the loop is destroyed in every round.

When no path contains an explicit `move` of the value, the compiler does not accept the program but stops
with an internal error ("attempt to use null value", `src/Gig/Check.zig`, line 3530):

```gig
const a = make(1);
if (c) {
    const b = a;
    _ = b;
}
```

**Cause.** The second name is not a new value. It refers to the same instruction, and its scope gets its own
`gig_drop` for that instruction. The drop at the end of the inner block marks the place as moved, which is
right. After the join the place is maybe moved, so the drop at the end of the outer scope becomes a
conditional drop with a drop flag. Only an explicit `move` sets a drop flag. The inner drop does not, so the
flag is false and the value is destroyed again. The lowered code of the example shows it: the first branch has
`store(flag, true)`, the second branch calls `deinit` and does not touch the flag, and the end of the function
calls `deinit` when the flag is false.

The internal error has the same cause. The end of `Check.run` expects every flagged place to have at least
one consumer, and a drop is not a consumer.

**Tests:** `compile_errors/alias_binding_in_branch_destroys_value_twice.gig`,
`alias_binding_in_branch_then_scope_end.gig`, `alias_binding_in_loop_destroys_value_twice.gig`,
`destructure_in_branch_destroys_value_twice.gig`, `field_alias_in_branch_destroys_value_twice.gig`,
`optional_capture_in_branch_destroys_value_twice.gig`, `switch_capture_in_prong_destroys_value_twice.gig`,
`memory_safety/alias_binding_in_branch_double_free.gig`, and the correct program
`behavior/owned_value_rebound_with_move_in_branch.gig`.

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

*(Found by the review.)* It also works without a written pointer type. The two results of an `if` get one
common type, and for function pointers that is the type of the first one:

```gig
fn pickB(a: []u8, b: []u8) region(b) []u8 { return b; }

const f = if (first) &pickA else &pickB;   // the type of `f` promises region(a)
const s = f(keep.asSlice(), gone.asSlice());
alloc.free(u8, move gone);                 // accepted
```

**Cause.** `coerceInMemoryAllowedFns` (`src/Sema.zig`, line 30043) compares `unsafe`, the calling convention,
the return type and the parameters, but not `return_region_deps`. Peer type resolution uses the same
function. At a call through a pointer the checker uses the annotation of the pointer type
(`computeCallReturnOrigin`, `src/Gig/Check.zig`, line 1811).

**Tests:** `compile_errors/fn_pointer_coercion_adds_region_promise.gig`,
`fn_pointer_field_coercion_adds_region_promise.gig`, `fn_pointer_peer_resolution_adds_region_promise.gig`.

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
returns a slice into the current block, and `growTo` (line 432) frees that block. For the checker a call with
`&a` is a read. It cannot conflict with the borrow `view`, so nothing stops the block from being freed while
`view` is alive.

The slice is tied to `a` itself: `a.deinit()` and `a.toOwnedSlice()` are rejected while `view` is alive, and
`view` cannot be returned from the function that owns `a`. Only the reallocation is not covered.

**Views whose contents change.** Other types also change through a shared reference and hand out borrows of
what they change: `Writer.Fixed(N).buffered()`, `Reader.Fixed.remaining()`, the `Reader` functions that return
a slice of the read buffer (`buffered`, `peek`, `take` and the delimiter functions), and, as the review adds,
`fs.Dir.Iterator.next()`, whose entry name points into a buffer that the next call overwrites. I found no path
in them that frees or reallocates the buffer through a shared reference. The result there is a slice of bytes
whose contents change while it is borrowed. The memory stays valid and every byte value is a valid `u8`, so
this does not corrupt memory.

**Tests:** `memory_safety/writer_allocating_view_survives_growth.gig`,
`writer_allocating_self_append.gig`, `writer_allocating_view_survives_ensure_capacity.gig`.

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
line 1548). That says the result depends only on the allocator. It is true when the elements are plain data.
When the element type holds a borrow, the copy holds the same borrows, and the annotation hides them.

The checker cannot find such a mistake. Inside the library the elements are copied through raw pointers, and
a value loaded through a raw pointer has no lifetime. So every `region(...)` annotation on a function with
`unsafe` code is accepted as written. I went through the signatures of all 81 annotations in `lib/std`. These
two and `Mutex.init` (problem 7) leave out a parameter whose borrows end up in the result. The other
functions that leave out a borrowed parameter (the hash map lookups, `BufMap.put`) either return stored
values or copy the parameter; I read the body of `BufMap.put`, but not all of the others. The review reports
the same three after its own pass over the annotations.

**Tests:** `compile_errors/allocator_dupe_of_borrows_outlives_owner.gig`,
`compile_errors/region_dupe_of_borrows_outlives_owner.gig`.

### 6b. `Region.dupe` copies elements that have an owner

*(Found by the review.)*

```gig
region r {
    const view = blk: {
        const arr: [1]unique Buf = .{.{ .data = try alloc.alloc(u8, 4096, 7) }};
        const copy = try r.dupe(unique Buf, &arr);   // a second owner of the same buffer
        break :blk copy;
    };                                               // `arr` ends: the buffer is freed
    std.debug.print("{d}\n", .{view[0].data.get(0)}); // SIGSEGV
}
```

**Cause.** `Allocator.dupe` refuses element types with an owner (`std.meta.isAffine`,
`lib/std/mem.gig`, line 3032). `Region.dupe` has no such check and copies the elements bit by bit.

`mem.concat` and `mem.replaceOwned` have no check either, but they do not compile for such element types
("cannot move or copy unique value … out of array or slice by index"), so they are not a hole.

**Test:** `compile_errors/region_dupe_of_unique_elements.gig`.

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

The program prints `eat 1, deinit 1, eat 1, deinit 1`. If `p` is not handed on at all, its destructor never
runs.

The review showed three more forms (the first three below), and I found five while checking them. All are
accepted today:

```gig
const a, const b = comptime .{ make(1), make(2) };  eat(a); eat(a);     // destructuring
fn twice(comptime p: unique P) void { eat(p); eat(p); }                 // comptime parameter
const T = @TypeOf(.{comptime make(1)}); const t: T = .{}; eat(t[0]); eat(t[0]);   // comptime field of a tuple type
const S = struct { comptime p: unique P = make(1), n: u32 };            // declared comptime field: s.p twice
const t = comptime .{ make(1), make(2) };  eat(t[0]); eat(t[0]);        // element of a comptime tuple
if (comptime makeOpt()) |p| { eat(p); eat(p); }                         // capture
inline for (comptime .{make(1)}) |p| { eat(p); eat(p); }                // inline for
const p = comptime make(1); const q = p;  eat(p); eat(q);               // second name
```

**Cause.** `zirGigMove` returns its operand unchanged when the operand is known at compile time
(`src/Sema.zig`, line 36433). The checker tracks instructions; a compile-time value is not an instruction, and
`consumeIfAffine` skips it (`src/Gig/Check.zig`, line 1650). `emitGigDropImpl` (`src/Sema.zig`, line 37288)
emits no destructor call for a compile-time value.

I found no way to make a compile-time `unique` value own run-time memory in safe code, so this is a broken
ownership rule and not a memory error by itself. Globals of `unique` type are already rejected, and a
`unique` local that is written as a struct literal is tracked correctly.

The review also lists a default value of a struct field (`p: unique P = make(1)`). I do not count it: every
`Box{}` is a new value that is built from the initializer, as if `make(1)` were written at each literal. No
single value is used twice.

**Tests:** `compile_errors/comptime_known_unique_used_twice.gig`,
`comptime_known_unique_destructured_used_twice.gig`, `comptime_known_unique_rebound_used_twice.gig`,
`comptime_param_unique_used_twice.gig`, `comptime_field_unique_read_twice.gig`,
`comptime_tuple_type_field_unique_read_twice.gig`, `comptime_tuple_element_unique_used_twice.gig`,
`comptime_optional_capture_unique_used_twice.gig`, `inline_for_comptime_unique_used_twice.gig`,
`behavior/comptime_known_unique_destroyed_once.gig`.

### 8b. A `unique` value of a type without fields is not tracked

```gig
const Token = struct {
    pub const must_consume = true;
    pub fn deinit(self: unique Token) void { ... }
};

const t = issue();     // unique Token
spend(move t);
spend(move t);         // accepted
```

A `must_consume` token that is never used is accepted too, and the destructor of such a value never runs
unless it is called by hand.

**Cause.** A type without fields has exactly one possible value. Sema treats a value of such a type as known
at compile time everywhere, also when it is the result of a run-time call. So the value is never an
instruction, and everything in problem 8 applies to it.

No type in `lib/std` is affected: the four `must_consume` types there have a field (`LockToken` has
`_phantom: usize`). The problem matters for a user who writes a token type as proof that something is held
or was done.

**Test:** `compile_errors/zero_sized_unique_used_twice.gig`.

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

The same works when the operand is a reference: `sw: switch (&x) { else => |p| { const local = ...;
continue :sw &local; } }` *(found by the review)*.

The same reference leaving through `break :blk &local` is rejected ("reference to local stack allocation
escapes its enclosing scope").

**Cause.** There are two gaps, and the first version of this document named only the first. The review
found the second.

- The `.switch_dispatch` case (`src/Gig/Check.zig`, line 3360) merges the origin of the operand into the
  next round but does not check it against the depth of the switch, as `.br` does for a block.
- The prong has no depth of its own. Sema leaves out the block of a prong that nothing breaks to, so `local`
  is allocated at the depth of the code around the switch. A check that compares depths then finds nothing
  wrong. This also defeats a check that exists: when the switch has captures, the new operand is stored
  into a slot that was made before the switch (`src/Sema.zig`, line 10643), and the store is checked against
  the depth of that slot. The `switch_dispatch` instruction then carries only the value that selects the
  prong, which for a union is its tag.

With both back ends that can be used today (x86_64, and C compiled with `cc -O0`, `-O2` and `-O3`) the
program reads the right value, apparently because a stack slot is not reused inside one call. I could not
make it read wrong data. It is a violation of the language rule, and it becomes a real error as soon as a
back end reuses stack slots. A borrow of an owned value that the prong frees is rejected correctly.

**Tests:** `compile_errors/labeled_switch_continue_carries_local_ref.gig`,
`labeled_switch_continue_carries_local_ref_by_pointer.gig`, and the correct program
`behavior/labeled_switch_continue_carries_outer_ref.gig`.

## 10. A nested struct literal with owned fields is rejected

```gig
const S = struct { a: unique P, b: unique P };   // P has a destructor
const N = struct { inner: S, tag: u32 };

const n: N = .{ .inner = .{ .a = make(1), .b = make(2) }, .tag = 7 };
// error: cannot drop unique value while a shared borrow is still active
```

The program is correct. The error appears at the end of the scope, where `n.inner.a` and `n.inner.b` are
destroyed one after the other.

**Cause.** To destroy the fields of `n.inner`, Sema makes one pointer to `n.inner` and uses it for both
fields (`emitGigDropImpl`, `src/Sema.zig`, line 37288). It records this pointer in `gig_drop_projs`. The
checker gives the pointer an origin with a loan on `n.inner`, like any reference. The pointer is still needed
for the second field when the first field is destroyed, so the checker sees a live borrow. The first version
gave this cause as likely; the review traced it in the code, and the prototype confirms it: without the
origin the program compiles.

**Test:** `behavior/nested_struct_literal_with_owned_fields.gig`.

## What was checked and found correct

- All 391 other tests of `test/gig/` pass with the compiler built from commit `24225d11`.
- Borrows: an owner cannot be freed while a value that borrows it is alive, also when the borrow is kept in
  a struct that is 64 levels deep, in a struct that would hold both the owner and a slice of it, in an
  `ArrayList([]u8)`, or as a key of a `StringHashMap`. The deep struct was read both by value and through
  a reference to its innermost field. A slice from `items()` blocks `append`. A list built on an arena
  cannot leave the function that owns the arena.
- A result that borrows through a reference (`fn get(h: &Holder) []u8 { return h.s; }`) stays tied to the
  owner of the borrowed memory, also when the function is called through a function pointer type without
  an annotation or through a table of functions.
- A value whose type keeps its allocator behind a raw pointer cannot outlive that allocator. I tested
  `Writer.Allocating`, `ArenaAllocator`, `FixedBufferAllocator`, `StackFallbackAllocator`, `DebugAllocator`
  and `MemoryPool`: each is rejected ("cannot drop unique value while a shared borrow is still active").
  The reason is that `Type.containsBorrow` looks through raw pointers.
- Moves: moving the same value twice is rejected through tuples, arrays, `inline for`, `@call`, struct
  literals and a comptime struct with a `unique` field.
- Destructors run exactly once for `switch` captures, `opt.?`, `orelse return`, `catch return`, tuple
  destructuring and `if (opt) |v|` **when the captured value is handed on** (`take(v)`). The first version
  made this claim without the condition. When the capture is left to the end of its block, see problem 3b.
- Sema: `s.ptr` of a slice is a raw pointer, and indexing or slicing it needs `unsafe`. `s[0..n :0]` with
  `n == s.len` panics. `@fieldParentPtr` and `@bitCast` with pointers or optional pointers need `unsafe`. An
  enum with an invalid value can be made with `@bitCast` into a packed struct, but `switch`, `@tagName` and
  `EnumArray.get` all panic on it. `mem.zeroes` rejects types with references. A reference to a temporary
  cannot be returned. A global of `unique` type is rejected.
- `@typeInfo` works on `unique` and `frozen` types. I tested structs, unions, enums, arrays, optionals and
  integers, and field types taken from the `@typeInfo` of a struct. The comment in `lib/std/testing.gig`
  (line 153) that says it crashes the compiler is out of date.
- Threads: `Mutex(T)` can be shared between tasks only when `unique T` can be sent
  (`pub const SyncRequiresSend = unique T;`, `lib/std/sync.gig`, line 27).
- Stack: a function with a 4 MiB frame, called in a fiber with a 1 MiB stack, touches every page from the
  top down before it uses the frame, in Debug, ReleaseFast and ReleaseSmall. It stops at the guard page.
- Library: `ArrayList.fromOwnedSlice` with memory of another allocator panics. The iterators of the hash
  maps and of `Deque` check their index against the container on every call, so a forged index does
  nothing. In `os/linux.gig`, 68 of the 114 public functions (methods included) are `unsafe fn`; the safe
  ones whose signatures I looked at take file descriptors, not addresses. `test_allocator` is locked, and
  the `Io` back ends use atomic operations.
- A self tail call with swapped arguments (`tail return f(n - 1, b, a)`) passes the right values.

Four things that are leaks and not memory errors. The prototype does not change them.

- `with(move s, .{ .a = new })` does not destroy the old value of `a`.
- A `frozen` value is never destroyed.
- `switch (move u) { .a => |v| ..., .c => {} }`: a prong that does not capture an owned payload does not
  destroy it.
- A drop flag is not cleared on a path where the drop was removed at compile time. In a loop, one round can
  then leave the flag set, and the value of the next round is not destroyed:

  ```gig
  for (0..3) |i| {
      const h = make(i);
      if (i == 0) {
          take(move h);          // sets the drop flag of `h`
          if (more) continue;    // `h` is moved on this path: no drop, and the flag stays set
      }
  }                              // conditional drop: round 1 reads the flag that round 0 left set
  ```

  This destroys the values of rounds 0 and 2 but not of round 1. To fix it, `Lower.zig` clears the flag
  where the flagged place is defined.

One defect outside memory safety: `@Fn` cannot be used at all. The compiler stops with the internal error
"std.lang is corrupt" (`interpretStdLangType`, `src/Sema.zig`, line 2891). The reason appears to be that
`Type.Fn.Attributes` in `lib/std/lang.gig` has the fields `is_unsafe` and `return_regions`, and the type that
the compiler reads the value into has only `callconv` and `varargs`.

# Part 2. Design of the fixes

## Overview

| Fix | Problems | Where | State |
|---|---|---|---|
| A. The `unsafe` check does not depend on `@TypeOf` | 1 | Sema, one library line | prototype |
| B. Place states are complete where paths join; one drop flag for each dropped place | 2, 2b, 2c | checker, Lower | prototype |
| C. Sema marks spills; a value that is destroyed under a second name must be moved there | 3, 3b | Sema, checker | prototype |
| D. Function pointer coercion compares `region(...)` | 4 | Sema | prototype |
| E.1 `Writer.Allocating` keeps a block that a view can point into | 5 | library | prototype |
| E.2 A call that may change a value ends the borrows of its contents | views whose contents change | checker | design only, optional |
| F.1, F.2 Complete the annotations; a `.*` dependency on plain data is empty | 6, 6b, 7 | library, checker | prototype |
| F.3 The compiler checks that an annotation on `unsafe` code is complete | none known | checker, parser | design only |
| G.1 `Mutex(T)` does not accept a `T` with borrows | 7 | library | prototype |
| G.2 A store through `&Self` is checked like a store | 7, without the limit of G.1 | checker | design only |
| H. An owned value is always an instruction | 8, 8b | Sema | prototype |
| I. A prong is a scope, and `continue :sw` is checked like `break` | 9 | checker | prototype |
| J. Pointers made for destructors are not borrows | 10 | checker | prototype |
| K. The checker fails closed at its limits | none known | checker | design only |

The common idea of A, B, C and H is that the checker must not guess. Today it guesses that code in `@TypeOf`
has no effect, that a place it has not seen yet is initialized on every path, that a store into a new slot is
a spill, that a drop needs no flag, and that a compile-time value needs no owner. Each guess is replaced by a
fact that Sema records or by a rule that covers all cases.

The common idea of E, F and G is that the library must not be able to make a promise the compiler cannot
check without saying so. Today a `region(...)` annotation on a function with `unsafe` code is such a promise,
and so is a method that changes its object through `&Self`.

## The prototype

The patch
[`fable5.2-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.prototype.patch`](fable5.2-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.prototype.patch)
contains fixes A to J and the changes to the documentation that these fixes need. `git apply` applies it to
commit `24225d11` and to commit `0ac38717`, which has the same compiler, library and documentation. It is a
reference for the implementation, not a finished change.

| Fix | Files and places |
|---|---|
| A | `src/Sema.zig`: eleven conditions, the child blocks of `zirTypeofBuiltin` and `zirTypeofPeer`. `lib/std/mem.gig`: one test line |
| B | `src/Gig/Check.zig`: `effectiveState`, `forgetDescendants`, `adoptPlaces`, `joinPlaces`, `mergeFrom`, `mergeChanged`, the `gig_drop` case, the end of `run`, `Flags.moves`. `src/Gig/Lower.zig`: the `gig_move` case |
| C | `src/Sema.zig`: `gig_spill_allocs`, `analyzeRef`. `src/Zcu/PerThread.zig`: clearing the table. `src/Gig/Check.zig`: the store rule, `PathState.dropped`, `drops_run`, `wasDropped`, two checks in the `gig_drop` case |
| D | `src/Sema.zig`: `coerceInMemoryAllowedFns`, the result `fn_region_deps` and its note |
| E.1 | `lib/std/Io/Writer.gig`: `Allocating` |
| F.1, F.2 | `lib/std/mem.gig`, `lib/std/lang.gig`, `lib/std/sync.gig`: annotations and one guard. `src/Gig/Check.zig`: `computeCallReturnOrigin` |
| G.1 | `lib/std/meta.gig`: `containsBorrow`. `lib/std/sync.gig`: the guard |
| H | `src/Sema.zig`: `gigOwnComptimeValue` and its call in `analyzeBodyInner`, `structInitAnon`, `arrayInitAnon`, the argument check in the call analysis. `src/Sema/type_resolution.zig`: comptime fields |
| I | `src/Gig/Check.zig`: `LoopTarget`, the `.loop_switch_br`, `.switch_dispatch`, `.switch_br` and `.cond_br` cases |
| J | `src/Gig/Check.zig`: the field pointer case |
| Documentation | eight files in `doc/`; see "Documentation changes in the patch" |

**What was run with it.**

- The whole suite `test/gig/`: 449 passed, 0 failed. That is the 391 other tests and the 58 tests of this
  audit.
- The tests of the standard library, `gig test lib/std/std.gig`: passed. The run used empty caches. This
  matters because the compiler cache does not notice a changed compiler binary, so a run with an old cache
  proves nothing.
- The suite was also run in full at four earlier steps: with fix A alone; with A, B, I and J; with C added;
  and with D, F, G.1 and H added. The library tests were run at the same steps. At every step, the only
  tests that failed were tests of this audit for problems that were not fixed yet.
- After the documentation changes were added, the whole patch was applied to commit `0ac38717` in a new copy
  and the compiler was built from that copy. The suite: 449 passed, 0 failed. The tests of the standard
  library: passed, with the same output as with the unchanged compiler.

**What the prototype leaves open.**

- K, F.3, G.2 and E.2 are not in it.
- The messages are drafts. The documentation in the patch quotes parts of them.
- H: the value that the hook creates has no source location of its own, and the error for a type without
  fields is reported at the function, not at the expression.
- H: destructuring a `comptime` tuple of owned values is rejected with the general message "unable to resolve
  comptime value". Writing `const t = comptime ...; const a, const b = t;` works.
- D: the name of a function type does not show its `region(...)`, so the message for two function pointers
  with different annotations names the same type twice.

## A. The `unsafe` check does not depend on `@TypeOf` (problem 1)

**Change.** Three parts. The first version had only the first part; the review showed that the second is
needed.

1. Remove `block.is_typeof` from every condition in `src/Sema.zig` that decides whether `unsafe` is required:
   `requireUnsafe` (line 36364) becomes `if (block.unsafe_ctx) return;`, `gigRequireSafeContainerInit`
   (line 36733) the same, and the conditions of the form `!block.unsafe_ctx and !block.is_typeof` at lines
   7057, 9530, 9648, 19226, 19257, 19438, 19766, 36502 and 36539 lose their second half.
2. Give the block that `@TypeOf` creates the `unsafe` context of the code around it: add
   `.unsafe_ctx = block.unsafe_ctx` to the `child_block` of `zirTypeofBuiltin` (line 17610) and of
   `zirTypeofPeer` (line 17671). A new block starts with `unsafe_ctx = false`. Without this line,
   `@TypeOf(p.*)` is rejected inside `unsafe { ... }` and inside an `unsafe fn` as well. I built part 1 alone
   and saw exactly this error.
3. In `lib/std/mem.gig`, move line 2203 (`try std.testing.expect(@TypeOf(span(sentinel_ptr)) == [:0]u16);`)
   into the `unsafe` block that ends just above it.

Keep `is_typeof` where it means "no run-time code is emitted": destructors, scope and region markers, error
traces (lines 6152, 18537, 18588, 23073, 23107, 37281, 37472, 37589 and 37604). Its other uses do not decide
whether `unsafe` is required, and they stay as they are.

After this change the body of a function is checked in the same way wherever it is first evaluated, so the
remembered result of a comptime call, and a remembered type, is always the result of checked code. No change
to the memoization is needed. An inlined call already takes its `unsafe` context from the function that is
called and not from the caller (line 7500, `.unsafe_ctx = func_ty_info.is_unsafe`).

**Effect on existing code.** Measured with the prototype: one line of `lib/std` (part 3) and no test.

One more case can appear in user code: `@TypeOf` in the signature of an `unsafe fn`, for example
`unsafe fn get(p: *raw const T) @TypeOf(p.*)`. A signature is not inside the function's `unsafe` context, so
this is rejected after the fix. It is accepted today only because of the hole. If such signatures are wanted,
evaluate the parameter types and the return type of an `unsafe fn` with `unsafe_ctx = true`. The prototype
does not do this.

The review also asks for `.unsafe_ctx` in `ensurePostHoc` (line 18220). That block does not copy `is_typeof`
either, so it is not connected to this problem, and all tests pass without it.

**Tests:** the six `compile_errors/typeof_*.gig` tests (message "requires an 'unsafe' block") and
`behavior/typeof_of_raw_pointer_inside_unsafe.gig`, which must keep passing.

## B. Place states are complete where paths join, and each dropped place has its own flag (problems 2, 2b, 2c)

The first version had only rule 2, and in a weaker form: a place that is missing from a map counted as
initialized, whatever the state of the value around it. The review showed that this is not enough when a
value and one of its fields are moved on different paths, and that `Lower.zig` has to change. Problems 2b and
2c came out of checking that.

**Rule 1: the state of a place takes the enclosing places into account.** A new function
`effectiveState(state, place)` returns:

- the recorded state of the place, if that is moved or empty;
- otherwise the state of the nearest enclosing place that is moved or empty, if there is one;
- otherwise maybe moved, if the place or one of the enclosing places is maybe moved;
- otherwise initialized. A place that is in no map has not been touched, so it is initialized.

**Rule 2: a join looks at every place that either path knows.** `joinPlaces(self, other)` goes through the
places of both maps. For each it stores `join(effectiveState(self, k), effectiveState(other, k))`.
`mergeChanged` uses the same function and reports whether anything changed. `adoptPlaces(self, other)`
replaces the map of `self` by a copy of the map of `other`; it is used when `other` is the only path that
continues. All of them need the allocator and the checker as parameters, and `mergeFrom` and the callers
(`joinArm`, the `.block`, `.br`, `.repeat`, `.switch_dispatch` and `.loop_switch_br` cases) pass them on.

`join(.initialized, .moved)` is `.maybe_moved`. That gives the right result for all cases:

- a field moved in one branch: maybe moved after the join, so a second move is "use of moved unique value";
- moved in both branches: moved;
- the whole value moved on one path and a field on the other: on the first path the effective state of the
  field is moved, so the field is moved after the join and its destructor is removed at compile time.

**Rule 3: a value that is defined again is whole again.** When the checker reaches an instruction that is a
root place and has field places, it removes the recorded states of all places inside it
(`forgetDescendants`). This happens in the second pass over a loop body. Without it, the "moved" state of a
field from the first pass would be joined into the next round, and
`for (...) { const h = make(); take(move h.buf); }` would be rejected.

**Rule 4: one drop flag for each dropped place.** In the `gig_drop` case the state is
`effectiveState(state, place)` and the flag belongs to `place` itself, never to an enclosing place. At the
end of `Check.run`, for each flagged place, the checker goes through the consumers of the place and of every
place that encloses it. Each must be a `gig_move` (the existing error otherwise), and each gets the flag
added to its list. `Flags.moves` therefore maps a `gig_move` to a list of flags. A missing consumer list is
not an error (today line 3530 unwraps it).

**Change in `Lower.zig`** (the `gig_move` case, line 325). With one flag the marker becomes
`store(flag, true)` as today. With several flags it becomes a `block` whose body stores `true` into each flag
and then leaves the block. A body cannot grow in place, so the stores are new instructions in the body of
that block.

With rule 4, `move p` sets the flags of `p.first` and `p.second`, and `move p.first` sets the flag of
`p.first` only. Each conditional drop reads and clears its own flag. That closes 2b and 2c.

**Tests:** the six `compile_errors/field_*` and `nested_field_*` tests (message "use of moved unique value"),
the two `memory_safety/field_moved_in_branch_*` tests, and for 2b and 2c
`memory_safety/struct_moved_in_branch_fields_dropped_twice.gig`, `struct_moved_in_branch_double_free.gig` and
`whole_and_field_moves_on_different_paths.gig`.

## C. Spills are marked, and a value that is destroyed under a second name must be moved there (problems 3, 3b)

### C.1 Sema marks spills; every other store of an owned value is a move

**Change in Sema.** Add a side table `gig_spill_allocs` next to `gig_drop_projs`. `analyzeRef`
(`src/Sema.zig`, line 31656) creates a temporary slot only to take the address of a value; it records the
`alloc` instruction (line 31707) in the table. The table is cleared with the other tables in
`src/Zcu/PerThread.zig`.

**Change in the checker** (`src/Gig/Check.zig`, lines 2272–2297). A store into an `alloc` is a spill only if
the `alloc` is in the table. A spill stays an alias. Every other store of a `unique` value consumes the value
and makes the destination an initialized place. The code for that exists; today the test `is_const_spill`
keeps the store away from it.

**Result for the reported programs.**

- `maybe orelse .{ ... }`: on the path where `maybe` has a payload, the store moves the payload, so `maybe`
  is moved. On the other path `maybe` is empty. The join of moved and empty is moved, and `maybe` is not
  destroyed. The same holds for `catch`.
- `switch (k) { 0 => .{ ... }, else => b }` and `if (c) .{ ... } else b`: `b` is moved on one path only. It
  has a destructor, so it needs a drop flag, and the store is not an explicit `move`. The existing error
  appears: "…one of its moves is not an explicit 'move'". The program is accepted when the arm is written
  `else => move b`.

**Effect on existing code.** None in the tests or in `lib/std`.

### C.2 A drop does not set a drop flag, so a value that was destroyed on some paths must not need one

The cause of 3b is that two `gig_drop` markers for one place can both run on one path, and the second one
depends on a flag that the first one does not set. The rule is stated at the drop, where the double
destruction would happen. It then covers every way of giving a value a second name.

**Change in the checker.**

- `PathState` gets a set `dropped`: the places that a `gig_drop` destroyed on some path that reaches this
  point. It is copied with the state, joined as a union, and replaced by a copy in `adoptPlaces`. A root
  place leaves the set when its defining instruction is checked again, and its field places leave with it.
- The checker gets a set `drops_run`: the `gig_drop` instructions that ran a destructor in some pass.
- In the `gig_drop` case, when the drop destroys the value (the state is initialized or maybe moved), the
  place goes into `dropped` and the instruction into `drops_run`.
- Rule a. When the state is maybe moved and the place, or a place that encloses it, is in `dropped`: error.
  "a value of type '{f}' is destroyed on some control-flow paths before its scope ends, because it is bound
  to another name in an inner block (a capture or a second 'const'); write 'move' where it is bound so that
  the compiler can track it".
- Rule b. When the state is moved, this same instruction is in `drops_run`, and the place is in `dropped`:
  error. "a value of type '{f}' that was created outside the loop is destroyed inside it, because it is
  bound to another name there; write 'move' where it is bound". This is the loop: the second pass over the
  body starts from the state at the back edge, where the value is already destroyed.

**Why this covers everything.** A value is destroyed twice only if two drops of its place both run on one
path. When the place is moved on every path that reaches the second drop, the checker removes that drop.
When it is initialized on every path, no drop has run. What is left is a drop that sees "maybe moved", and
such a drop runs under a flag that only moves set. Rule a rejects it whenever one of the paths destroyed the
value with a drop. An ordinary drop cannot trigger the rule: the drop at the end of a value's own scope is
the last thing on its path, and the drops on early exits (`return`, `break`) end their path.

**What the user writes.** Each rejected form has a form with `move` that is accepted and correct:
`const b = move a;`, `const v = move h.buf;`, `const x, const y = move pair;`, `if (move opt) |v|` and
`switch (move u)`. The value then has a new owner, and the old name is moved on that path.
`behavior/owned_value_rebound_with_move_in_branch.gig` checks four of them.

A second name in the *same* block (`const a = make(1); const b = a;`) stays valid: both drops are on the same
path, the second is removed, and the value is destroyed once.

**What becomes an error that looks harmless.** A `switch` on a union where one prong captures an owned
payload and does not hand it on, and another prong has no owned payload:
`switch (u) { .a => |v| { _ = v; }, .b => {} }`. After the switch `u` is destroyed on one path only. Today the
compiler stops with an internal error on this program, so nothing that compiles now breaks. Two improvements
are possible later, and neither is needed for safety:

- In a prong whose union field has no owned payload, mark the union as empty, as is done for `null`.
- Let AstGen wrap the operand in an implicit `move` when it is a plain name in `const b = name`,
  `if (name) |v|`, `switch (name)` or a destructuring. Then the natural forms work without the word `move`.

**Tests:** for C.1 `memory_safety/result_location_copy_dropped_twice.gig` and
`result_location_copy_double_free.gig` (they must run and print the expected line),
`compile_errors/result_location_copy_in_switch_prong_needs_move.gig` and
`result_location_copy_in_if_arm_needs_move.gig` (message "explicit 'move'"). For C.2 the seven
`compile_errors/*_destroys_value_twice.gig` and `alias_binding_in_branch_then_scope_end.gig` tests,
`memory_safety/alias_binding_in_branch_double_free.gig` and
`behavior/owned_value_rebound_with_move_in_branch.gig`.

## D. Function pointer coercion compares `region(...)` (problem 4)

**Change** in `coerceInMemoryAllowedFns` (`src/Sema.zig`, line 30043), after the return types were compared.
The check applies only when the return type of the destination can hold a borrow (`containsBorrow`), which is
the condition under which the checker uses the annotation at a call. The review asked for this condition;
without it a function that returns plain data could not be assigned to a pointer type with another annotation.

With `s` and `d` the `ReturnRegionDeps` of the source and the destination:

- `d` has no annotation: allowed. Callers through such a pointer already assume that the result may borrow
  from every argument. For a mutable pointer (`dest_is_mut`), `s` must then have no annotation either.
- `d` has an annotation and `s` has none: rejected. A function whose dependencies are not declared cannot
  keep a promise.
- both have one: allowed when `s.direct` is a subset of `d.direct`, and `s.deref` is a subset of
  `d.direct | d.deref`. For a mutable pointer, require equality.

A new coercion result `fn_region_deps` adds the note "the function pointer type promises 'region(...)' that
the function does not declare".

**Peer types.** Peer type resolution tries the coercion in both directions, so after this change
`if (c) &pickA else &pickB` with two different annotations is rejected ("incompatible types"). That closes
the second route of problem 4. The user can write the type of the pointer without an annotation. The review
proposes to compute the common annotation instead (`direct = d1 | d2`, `deref = (r1 | r2) & ~direct`); this
is a convenience and can be added later.

**A clause in a function type expression is not kept.** I found this while writing the documentation.
`fn (a: []u8, b: []u8) region(a) []u8` is the same type as `fn ([]u8, []u8) []u8`: the parser accepts the
clause, and the type does not record it. Only the type of a function declaration carries a clause, so
`&@TypeOf(pickA)` is the only way to write a pointer type that has one. This is sound: a pointer type without
a clause accepts every function, and a call through it ties the result to all arguments. But the syntax
promises something else. Record the clause in the type, or reject it in a type expression. The patch does not
change this; its documentation says how it is.

**Also needed.** Print the annotation in the name of a function type. Without it the message for the peer
case reads "incompatible types: '&fn ([]u8, []u8) []u8' and '&fn ([]u8, []u8) []u8'".

**`@Fn` and `@typeInfo`.** The review points out that `zirReifyFn` (line 20429) passes neither `is_unsafe`
nor the annotation, and that `@typeInfo` reports only the `direct` part. Both are true. Today this is not a
hole, because `@Fn` stops the compiler (see the end of Part 1). When `@Fn` is repaired, it must carry both
attributes, or a type made with `@Fn` would be a way around this fix and around `unsafe fn`.

**Effect on existing code.** None in the tests or in `lib/std`.

**Tests:** the three `compile_errors/fn_pointer_*` tests. The first two accept a message that contains
"expected type" or "region"; the test for peer types also accepts "incompatible types".

## E. `Io.Writer.Allocating` (problem 5)

The first version proposed one rule in the checker for all types that change through a shared reference. The
review showed that this rule, as written, rejects seven methods of `Io.Reader` that hold a slice of the buffer
across a call such as `r.toss(n)`. I confirmed that in the source. I also found my definitions too loose in
two places (a reference to a handle, and a struct that holds a handle and a slice). A rule of this size needs
a prototype of its own.

The use after free does not need that rule. It is one function in one type, and the fix belongs there.

### E.1 `Allocating` keeps a block that a view can point into

**Rule for the library.** A method that takes `&Self` must not free or move memory that a borrow returned by
another method can point into.

**Change** in `lib/std/Io/Writer.gig`.

- `State` gets two fields: `viewed: bool` and `retired: ?*raw Retired`, where
  `Retired = struct { next: ?*raw Retired, ptr: [*]raw u8, cap: usize }`.
- `written()` sets `viewed` when it returns a slice of a block.
- `growTo`: when the old block exists and `viewed` is set, the old block is not freed. It is put on the
  `retired` list. The list node is allocated before the new block, so a failed allocation leaves the state
  unchanged. After the growth `viewed` is false, because no view of the new block exists.
- `deinit` frees the blocks on the list. `toOwnedSlice` takes the `Allocating` by value, so `deinit` runs
  when it returns.

This is sound because a view borrows the `Allocating`: the compiler rejects `deinit` and `toOwnedSlice` while
a view is alive. So every block that a view can point into lives until no view exists.

The cost is one flag and one pointer in the state. A program that takes no view before it has finished
writing keeps no old block. A program that takes views between writes keeps the old blocks until the end;
with doubling growth they add up to less than the size of the final block.

After the change, the three programs of problem 5 are correct programs: the view shows the bytes that were
written before it was taken. The documentation comment of `written()` says "It is invalidated by the next
write"; the patch replaces it. One case stays in the class of "views whose contents change": after
`clearRetainingCapacity`, a write goes into the same block, so the bytes of an older view change. The memory
stays valid.

### E.2 A call that may change a value ends the borrows of its contents (a sketch, optional, not tested)

This is the rule of the first version. It would turn the "views whose contents change" of problem 5 into
compile errors. It is not needed for memory safety after E.1, and it is not ready to be built.

Every type whose methods change it through `&Self` declares `pub const interior_mutable = true;`. For a place
`P` of such a type:

- A *handle* of `P` is a value with a loan on `P` through which `P` can be changed: a reference to `P`, or a
  value such as the `Writer` returned by `a.writer()`, which holds a raw pointer and a table of functions.
- A *view* of `P` is a live value with a loan on `P` whose type holds a data borrow, such as the slice from
  `a.written()`.
- At a call that receives a handle of `P`, no view of `P` may be alive after the call, and none may be
  another argument of the same call.

Open points:

- The first version told a handle from a view by the type alone ("contains no data borrow"). That is too
  loose in two cases. A reference to a handle (`&w`) contains a borrow and would count as a view. A struct
  that holds a `Writer` and a slice is both a handle and a view, and the definition makes it a view only.
  The rule needs a definition that looks at the parts of a type.
- Seven methods of `Io.Reader` hold a view across a call that takes the reader. `take`, `peekDelimFrom`,
  `takeDelimiterInclusive`, `takeDelimiterExclusive`, `takeDelimiter`, `takeSentinel` and
  `discardExclusiveFrom` call `toss` or `capacity` while a slice from `peek` or `buffered` is alive. The
  review found them, and I confirmed each one in `lib/std/Io/Reader.gig`. They must work on the buffer
  directly, or a method needs a way to declare that it does not change its object.
- The marker is missing where the rule needs it: on `Writer.Allocating`, on the handle types `Writer` and
  `Reader`, and on `fs.Dir.Iterator`. The review lists them.
- The review proposes a variant that tells a handle from a view by the `interior_mutable` marker of the
  holder's type. It has not been built either.

Build this rule only with a prototype and a run of the whole library.

**Tests:** the three `memory_safety/writer_allocating_*` tests. They expect the programs to run and to read
the right bytes. In the first version these were `compile_errors` tests; they were rewritten because E.1 makes
the programs correct. If E.2 is built later, `view_survives_growth` and `view_survives_ensure_capacity` become
compile errors and their expectation line changes.

## F. Annotations on `unsafe` code (problems 6, 6b and 7)

### F.1 Correct the three annotations, and guard `Region.dupe`

- `Allocator.dupe` (`lib/std/mem.gig`, line 3030): `region(self, m.*)`.
- `Region.dupe` (`lib/std/lang.gig`, line 1548): `region(self, items.*)`, and the same guard that
  `Allocator.dupe` has: `if (std.meta.isAffine(T)) @compileError(...)`. This closes 6b.
- `Mutex.init` (`lib/std/sync.gig`, line 41): `region(allocator, initial)`. With fix G.1 this is only a
  second line of defence.

The review also asks for an overflow check on `items.len * @sizeOf(T)` in `Region.dupe`. It is not needed:
`items` is an existing slice, so the product is the size of memory that exists.

### F.2 A `.*` dependency on plain data is empty

With F.1 alone, `alloc.dupe(u8, tmp.asSlice())` would tie the copy to `tmp`. The reason is in
`pointeeValueOrigin` (`src/Gig/Check.zig`, line 1386): when nothing is recorded for the pointee, it falls back
to the origin of the pointer itself. For bytes that is wrong, because bytes hold no borrows.

**Change** in `computeCallReturnOrigin` (line 1811): when the mode of an argument is `.deref`, the argument is
a pointer, and its pointee type contains no borrow, the argument contributes nothing. After this,
`dupe(u8, ...)` gives a result that depends on the allocator only, and `dupe([]u8, ...)` gives one that also
depends on what the elements borrow.

`region(p.*)` means "the result takes the borrows that are stored in what `p` points to". It does not mean
"the result points into the memory of `p`"; that is `region(p)`. All 41 annotations with `.*` in `lib/std` are
on containers and return elements or clones, so none of them relies on the fallback. A function with `unsafe`
code that returns a pointer into `p` and is annotated `region(p.*)` would be wrong after this change, and
only by accident right before it.

### F.3 The compiler checks that an annotation is complete (design only)

The mistake in `dupe` and `Mutex.init` is easy to make again: the annotation is right for plain element
types and wrong for element types with borrows. The compiler can find it from the types alone. This is a
check for mistakes, not a proof.

**Rule.** It applies to a function that

- is not an `unsafe fn` (its callers are already responsible),
- has an explicit `region(...)` annotation,
- has a body that the checker cannot follow: it uses raw-pointer operations (`has_raw_ops`) or calls an
  `unsafe fn`, and
- returns a type that holds a data borrow.

Let `R` be the set of borrow types that occur in the return type, also behind raw pointers and inside
structs. For each run-time parameter that the annotation names neither as `p` nor as `p.*`, let `Q` be the set
of borrow types in its type. If `R` and `Q` have a type in common, the function is rejected:
"'region(...)' does not list parameter '{name}', whose borrows of type '{type}' can be part of the result".
Table types that hold only function pointers (`&Allocator.VTable`) do not count, as in `containsDataBorrow`.

The check runs at the end of `Check.run`, once per instantiation, so a generic function is checked for the
types it is used with: `dupe(u8, m)` is accepted with `region(self)`, `dupe([]u8, m)` is not.

Two points of this rule come from the review: a parameter named as `p.*` counts as listed (so the container
functions annotated `region(self.*)` are not affected), and a call to an `unsafe fn` counts like a raw
operation (so a wrapper around an unchecked helper is checked too).

**Functions that the rule rejects although they are right.** `HashMap([]u8, []u8).get(self, key)` is
annotated `region(self.*)` and does not list `key`. The result is a stored value and never the key, but the
compiler cannot see that. The same holds for `getEntry`, for the `array_hash_map` lookups, and for
`BufMap.get` and `BufMap.put`. The review counts twelve such safe methods in `lib/std`; I did not verify the
number. For them, add a way to write an unchecked annotation: `unsafe region(self.*)`. The parser accepts
`unsafe` before `region` in a function prototype, and F.3 skips such a function. Every unchecked promise in
the library is then marked with the word `unsafe` and can be found with a search.

**Tests:** `compile_errors/allocator_dupe_of_borrows_outlives_owner.gig` and
`region_dupe_of_borrows_outlives_owner.gig` (after F.1 and F.2 the free is rejected with "cannot move unique
value while a shared borrow is still active"), `compile_errors/region_dupe_of_unique_elements.gig`, and
`behavior/allocator_dupe_of_bytes_outlives_source.gig`, which fails with F.1 alone and must keep passing.

## G. `Mutex(T)` (problem 7)

`Mutex.release` stores its argument in memory that outlives the call, through a shared reference. No return
value carries the lifetime, so a rule about return values (F) cannot help.

### G.1 `Mutex(T)` does not accept a `T` with borrows

```gig
comptime {
    if (std.meta.containsBorrow(T)) {
        @compileError("Mutex(T): the protected type '" ++ @typeName(T) ++ "' must not contain borrows; store an owned value");
    }
}
```

Add `std.meta.containsBorrow` next to `std.meta.isAffine` (`lib/std/meta.gig`, line 964). It is written with
`@typeInfo` in the same way: a pointer that is neither `raw` nor `unique` is a borrow, and the function looks
into raw and unique pointers, optionals, error unions, arrays, structs and unions. Two details:

- `std.lang.Region` holds only a raw pointer but is a borrow for the compiler, so the function returns true
  for it. The review pointed this out.
- The function stops at depth 16 and returns true. A type that refers to itself through a raw pointer is
  therefore rejected.

**Limit.** The marker `_alloc_marker: [0]&Allocator.VTable` is a borrow, so `Mutex(OwnedSlice(u8))` and
`Mutex(ArrayList(u8))` are rejected. The mutex is limited to plain data. This is sound, and nothing that
exists is affected: `lib/std` does not use `Mutex` itself, and every use in the tests protects plain data
(`u32`, `u64`, structs of numbers). But it is a real limit, as the review says. Making an exception for the
marker would not be sound: a container made from a short-lived arena could then be stored in a mutex that
outlives the arena.

`Mutex` is the only type I found in `lib/std` whose safe API stores a caller's value through `&Self` without
returning something that carries its lifetime. (`MemoryPool.create` returns a box that does, and `spawn` has
its own rule.) A type added later (a channel, a cell) needs the same guard; add this to the rule for library
code from the previous audit.

### G.2 A store through `&Self` is checked like a store (design only)

This removes the limit of G.1. The type names the methods that store an argument, for example
`pub const stores_argument = .{"release"};`. At a call of such a method with the object `m` and a stored
argument `v` whose type holds a borrow:

- If `m` is a reference to a local place `L`: the origin of `v` must be valid at the depth of `L` (the same
  check as for a store into `L`), and the origin of `v` is added to the slot origin of `L`, without the loans
  on `L` itself. After that, what `v` borrows cannot be freed while `L` is alive.
- If `m` is a parameter: the origin of `v` must be static or come from `m` itself. A function cannot know how
  long the mutex of its caller lives.

The exception for loans on `L` itself matters. A value that `acquire` returns carries a loan on the mutex
(`acquire` is annotated `region(m)`; I checked that `m.deinit()` is rejected while such a value is alive).
Handing the same value back with `release` must stay valid. The rule that the review proposes, "the origin of
the argument must be static", has no such exception. It would reject `m.release(tok, v)` for the value just
acquired, for every `T` that holds a borrow, including `OwnedSlice(u8)`.

**Tests:** `compile_errors/mutex_release_stashes_short_borrow.gig` and
`mutex_init_value_borrow_outlives_owner.gig`. They accept "must not contain borrow" (G.1) or "while a shared
borrow is still active" (F.1 or G.2).

## H. An owned value is always an instruction (problems 8, 8b)

The first version added a marker at `const x = init;` only. The review showed three ways around it, and there
are more (problem 8). The checker tracks instructions, so the fix has to act where Sema produces a value, not
where the source binds a name.

### H.1 One hook where Sema records the result of an instruction

`analyzeBodyInner` (`src/Sema.zig`, line 1135) stores the result of every ZIR instruction in `inst_map`
(line 2020). At that point, a new function `gigOwnComptimeValue(block, result)` replaces the result when all
of this holds:

- the block is a run-time block (not `comptime`, not inside `@TypeOf`);
- the result is known at compile time and is not `undefined`;
- its type is affine (`isAffine`, which excludes `frozen`).

The replacement is a `gig_move` instruction with the constant as operand. Every later use of the ZIR
instruction then refers to this one AIR instruction, so the checker sees a single place: the second use is
"use of moved unique value", and the drop at the end of the scope destroys the value once. `Lower.zig`
removes the marker and forwards the constant, so the generated code does not change.

The hook is at the definition, so the instruction it creates comes before all uses. It covers `const`,
destructuring, captures, `inline for`, element access, second names and call arguments without a rule for
each.

### H.2 An owned value is never a `comptime` field

Every read of a `comptime` field gives the value again, so H.1 would make a new owner at each read.

- `arrayInitAnon` (line 19739) and `structInitAnon` (line 19383) already keep an element out of the comptime
  fields of the type when it refers to a `comptime var`. Do the same when the type of the element is affine.
- In the layout resolution of a struct (`src/Sema/type_resolution.zig`, line 400), a declared `comptime`
  field with an affine type is an error: "a 'comptime' field cannot have the owned type '{f}'".

### H.3 An owned value is not passed to a `comptime` parameter

Inside the function a `comptime` parameter is a value known at compile time, and the parameters do not go
through the hook of H.1. In the call analysis (line 6953), an argument for a parameter that is declared
`comptime` is an error when its type is affine: "a 'comptime' parameter cannot take a value of the owned type
'{f}'".

### H.4 An owned value has a size (8b)

A value of a struct, union or enum type with one possible value cannot become an instruction: Sema requires
such a value to be known at compile time. So it cannot be tracked. In the hook of H.1, a result of such a
type that is affine is an error: "a value of the owned type '{f}' has no size at run time, so its ownership
cannot be tracked; give the type a field". Every value has to be created by some expression in run-time
code, so this rejects every program that creates such a value. Other types with one possible value, such as
`unique void` or an array of length zero, are not reported: only a struct, union or enum can declare a
destructor or `must_consume`, so there is nothing to track in them.

The other way to fix 8b is to make Sema treat such values as run-time values of size zero. That is a deep
change in Sema and in the back ends, and I did not try it.

**Effect on existing code.** None in the tests or in `lib/std`. A `unique` value that entered run-time code
is not known at compile time, so it cannot be used in a later `comptime` expression of the same function. I
know no program that this breaks: in the three forms I tried (`comptime p.id`, `[p.id]u8` and
`if (p.id != 3) @compileError(...)`), today's compiler does not treat the value as known either.

**Tests:** the ten `compile_errors` tests of problem 8 and 8b and
`behavior/comptime_known_unique_destroyed_once.gig`.

## I. A prong is a scope, and `continue :sw` is checked like `break` (problem 9)

The first version had only the first part. The review showed that it rejects neither program, and I confirmed
that by building it alone.

**Change** in `src/Gig/Check.zig`.

1. Give `LoopTarget` the fields that `BlockTarget` has: `target_depth` and `active_regions_at_entry`. Fill
   them in the `.loop_switch_br` case (line 3273). In the `.switch_dispatch` case (line 3360), when the
   operand type contains a borrow or a task handle, call `checkOriginValidAt` with these values for the
   origin of the operand, and for the pointee origin when the operand is a pointer.
2. Check each prong of `.loop_switch_br` with `depth + 1`. A variable of the prong then has a greater depth
   than the switch, and both the new check and the existing check of the store into the operand slot reject a
   reference to it.
3. Do the same for the prongs of `.switch_br` (line 3246) and the two arms of `.cond_br` (line 3151). No
   failing program is known for these two, but the reason is the same: Sema can leave out the block of a
   branch, and the variables of the branch still end with it.

**Tests:** `compile_errors/labeled_switch_continue_carries_local_ref.gig` and
`labeled_switch_continue_carries_local_ref_by_pointer.gig` (message "escapes its enclosing scope"), and
`behavior/labeled_switch_continue_carries_outer_ref.gig`, which must keep passing.

## J. Pointers made for destructors are not borrows (problem 10)

Sema records the field projections it creates for destructors in `gig_drop_projs`. The checker already
skips the "moved" check for them (lines 2741 and 2796).

**Change.** In the field-pointer case of `src/Gig/Check.zig` (line 2730), do not record an origin for an
instruction that is in `gig_drop_projs`. Such a pointer cannot escape, and without an origin it holds no loan.
This is the form that the review proposes.

The first version proposed to put the pointer into `binding_ptrs`, so that `checkNoLiveBorrow` skips it. I
built both forms. Each accepts a literal with two levels, a literal with three levels, a literal with three
levels where an inner field is moved on one path, and a literal inside an optional, and each destroys every
field once. The prototype uses the form without an origin because it is the simpler one: `binding_ptrs` has a
second use in the checker (line 2336), and a pointer without an origin cannot block any other check. Only
this form was run with the whole suite.

The review also proposes to leave these instructions out of `collectHoldersAndScopes` so that the liveness
sets get smaller. That is an optimization and was not tested.

**Test:** `behavior/nested_struct_literal_with_owned_fields.gig`. It also checks the order and number of the
destructor calls.

## K. The checker fails closed at its limits (design only)

No failing program is known for these three places. Each gives up silently, and the result of giving up is
"accepted".

- **Labeled switch.** The loop over `continue :sw` edges stops after 16 rounds (line 3290) and uses the state
  it has. Report an error when the state still changes after the last round.
- **Loops.** `.loop` checks the body exactly twice (lines 3394–3416). Repeat until the state at the back edge
  stops changing, with the same limit and the same error. The previous fix document asked for this as well.
  From the review: take a copy of the state at the loop entry and check each pass on a copy of it, so that
  the first pass does not change the entry state; a loop without a back edge then still needs one pass.
  Rule b of C.2 should then no longer be needed: a drop in a later pass sees "maybe moved", and rule a
  applies. This was not tested.
- **Chains.** `resolveRoot` and `markHolderRef` follow at most 32 steps (lines 443 and 785). The chains are
  finite, so remove the limit. Field chains of up to 64 levels were tested and are handled correctly today.
  I did not find out which part of the checker covers them, so the limit should not be relied on.

Also from the review: `LoanSet.merge` allocates a new set even when the second set is a subset of the first.
Return the first set in that case. It matters when a loop is checked many times.

## What the fixes change for users

Most of what the fixes reject is a hole itself: a program that compiles today and then destroys a value twice
or reads freed memory. For example, after C.1 the arm in `if (c) .{ ... } else b` must be written `move b`.

Four changes go further or are visible in ordinary code. Each follows from a fix in this document; none is a
separate proposal. They are not equally necessary.

| Change | Fix | Problem | Is it needed for memory safety? |
|---|---|---|---|
| A second name for an owned value in an inner block (`const b = a`, a capture, destructuring) is an error when the value is destroyed there on some paths and not on others, or in a loop. The user writes `move`. | C.2 | 3b: value destroyed twice | Yes. The rule rejects nothing else: each program it rejects stops the compiler today or destroys a value twice on one of its paths. The only other way to close the hole is to make these forms move the value without the word `move` (the optional change in C.2). That changes the language more. |
| An owned value cannot be a `comptime` parameter or a `comptime` field. A `unique` struct, union or enum without fields is rejected. | H.2, H.3, H.4 | 8, 8b: value used twice | Not with today's library: no way is known to corrupt memory through problems 8 and 8b. It is needed for the ownership rule itself. A safe API that relies on a `unique` token being used once, around `unsafe` code of its own, is not sound without it. The bans also reject correct programs, such as a token type without fields that is used once; the remedy is one field. Tracking such values instead of banning them needs a deep change in Sema (H.4). |
| `Mutex(T)` rejects a `T` that contains a borrow. This is a limit of a library type, not of the language. | G.1 | 7: use after free | Yes, in this form or as G.2. `release` stores a value that can outlive what it borrows, and only G.1 or G.2 stops that. G.1 is wider than the hole: it also rejects containers and a `T` that holds only static data. G.2 removes that. |
| `@TypeOf` with a raw-pointer operation is rejected in the signature of an `unsafe fn`. | A | 1: arbitrary read and write | Fix A is needed. This effect is not: it goes away when the signature of an `unsafe fn` is evaluated as `unsafe` code (see fix A). |

## Documentation changes in the patch

The patch changes eight files in `doc/`. `README.md` and `PLAN.md` are not changed: what they say about drop
flags, regions and `Mutex(T)` stays true at their level of detail. `doc/langref.html.in` still describes Zig,
as `README.md` says, and contains none of these rules. The comments in the code change with the code, for
example the comment of `Allocating.written()`.

**Changes that follow from the fixes.**

| Fix | Where | What the documentation says after the patch |
|---|---|---|
| B | `doc/gig-vs-zig.md` (ownership, checker, lowering); `doc/gig-keywords.md` (`move`); `doc/zig-keywords.md` (`struct`, `if`) | Each place that is destroyed on its own has a drop flag, so a field can have one. A `move` sets the flag of every flagged place that it moves, with one store or with a block of stores. |
| C.1, C.2 | `doc/gig-vs-zig.md` (ownership, checker); `doc/gig-keywords.md` (`move`); `doc/zig-keywords.md` (`if`, `switch`); `doc/zig-to-gig.md` (§1.2) | A store of an owned value into a result is a move and is written `move`. A second name is not a move. When the value would be destroyed under the second name on some paths only, or in a loop, that is an error; the forms with `move` are listed. |
| A | `doc/gig-vs-zig.md` (the `unsafe` boundary); `doc/gig-keywords.md` (`unsafe`) | The operand of `@TypeOf` is checked like other code. The signature of an `unsafe fn` is outside its `unsafe` context. |
| D | `doc/gig-vs-zig.md` (regions); `doc/gig-keywords.md` (`region`); `doc/zig-keywords.md` (`fn`); `doc/zig-to-gig.md` (§3.3) | The rule for the coercion of a function to a function pointer type that carries a clause. Two pointers with different clauses have no common type. A clause in a function type expression is not kept (see fix D). |
| F.1, F.2 | `doc/gig-keywords.md` (`region`); `doc/stdlib-porting.md` (conventions) | `Region.dupe` rejects an owned element type. A `.*` entry stands for the borrows stored in the pointee and is empty for plain data. A clause on a function with `unsafe` code must be complete. |
| G.1 | `doc/zig-to-gig.md` (§5.3); `doc/stdlib-porting.md` (conventions) | `Mutex(T)` accepts only a `T` without borrows. A new type that stores a caller's value through `&Self` needs the same guard. |
| H | `doc/gig-vs-zig.md` (types and Sema); `doc/gig-keywords.md` (`unique`); `doc/zig-keywords.md` (`struct`, `comptime`) | An owned value that is known at compile time gets one owner in run-time code. A `comptime` parameter or field cannot hold an owned value. An owned struct, union or enum needs a size at run time. |
| I | `doc/zig-keywords.md` (`switch`, `continue`) | The operand of `continue :sw` is checked like the operand of `break`. |
| E.1 | `doc/stdlib-port/fmt-io.md`; `doc/stdlib-porting.md` (conventions) | A slice from `Allocating.written()` stays valid as long as the `Allocating` lives. A method that takes `&Self` must not free memory that a borrow can point into. |
| J | none | The fix removes a wrong error, and no document describes that error. |

**Corrections of passages that were out of date.** These do not depend on the fixes. They are in the patch
because they stand in the paragraphs that the fixes change, or repeat a claim that stands there. Three of the
four describe a hole or a crash that no longer exists.

- "`@typeInfo` of a `unique` or `frozen` type crashes the compiler": `doc/stdlib-port.md`,
  `doc/stdlib-porting.md`, `doc/stdlib-port/fmt-io.md`. It works, and the test in `fmt-io.md` passes.
- "A borrow stored in a struct field is not tracked": `doc/stdlib-port.md`, `doc/stdlib-porting.md`,
  `doc/stdlib-port/containers.md`. The program in `containers.md` and two stronger forms of it are rejected:
  "cannot move unique value while a shared borrow is still active".
- "A writer outliving its sink is not caught": `doc/stdlib-port/fmt-io.md`. `Writer` has a reference field
  today (`vtable: &VTable`), and `region(self)` on `writer()` is enforced. Eleven programs in which a `Writer`
  or `Reader` handle leaves the scope of its sink, or the sink is moved while the handle is in use, are
  rejected.
- "`pub const is_sync = true;` lets `&Self` cross `spawn`": `doc/zig-to-gig.md` (two places) and
  `doc/zig-keywords.md`. The compiler does not look for this name. It looks for `unsafeSend`, `unsafeSync` and
  `SyncRequiresSend` (`src/Sema.zig`, lines 36970, 37063 and 37064). `Mutex(T)` declares the last two.

**How the text was checked.** I wrote 71 small programs for the forms that the new text calls valid or
invalid, and for the corrected passages. Each was compiled with the patched compiler and with the compiler of
commit `24225d11`, and the valid ones were run. The patched compiler gives what the text says. For the
corrected passages both compilers give the same result.

**Seen and not changed.** `doc/gig-keywords.md` (line 270) and `doc/zig-to-gig.md` (line 372) list `dupeZ` and
`allocator()` among the methods of a region, and give `create(T)` and `alloc(T, n, fill)`. `std.lang.Region`
has `alloc(T, count)`, `dupe(T, items)` and `create(T, val)`. This has nothing to do with memory safety, so
the patch leaves it.

## Order of work

The prototype can be split by fix with the table in "The prototype". With each step, take the parts of the
documentation changes that "Documentation changes in the patch" lists for its fixes.

1. **A.** It closes the arbitrary read and write. Then build `lib/std`.
2. **B and J.** Both are in the place and borrow handling of the checker, and B needs the change in
   `Lower.zig`. Test them together.
3. **C.** C.1 needs the side table from Sema. C.2 needs B, because it relies on the states after a join.
4. **I, D and H.** Independent of each other.
5. **F.1, F.2, G.1 and E.1.** Library changes with one change in the checker.
6. Finish the open points of the prototype: source locations and messages for H, the name of function types
   for D.
7. The parts without a prototype: **K**, then **F.3** (with the `unsafe region` form, which needs a parser
   change), then **G.2**, then, if wanted, **E.2**.

After each step run the tests of that step, for example
`zig build test-gig -Dno-lib -Dtest-filter=typeof_`, then the whole suite, then `gig test lib/std/std.gig`
with an empty cache. When the 58 tests of this audit pass and the other tests still pass, every problem in
this report is fixed.

# Part 3. Tests

`test/gig/` holds 58 tests from this audit: 41 in `compile_errors/`, 11 in `memory_safety/` and 6 in
`behavior/`. They follow the rules of `test/gig/runner.zig`: a test in `compile_errors/` must be rejected
with one of the listed messages, a test in `memory_safety/` must be rejected with the listed message or run
and print exactly the expected line, and a test in `behavior/` must run and print the expected text.

A name in **bold** is new in the second version.

| Problem | Tests | Expected after the fix |
|---|---|---|
| 1 | `compile_errors/typeof_comptime_call_skips_unsafe_check.gig`, `typeof_tuple_comptime_field_skips_unsafe_check.gig`, `typeof_comptime_call_of_unsafe_fn.gig`, `typeof_comptime_call_returns_undefined.gig`, `typeof_comptime_call_forges_owned_slice.gig`, **`typeof_generic_type_skips_unsafe_check.gig`** | rejected: "requires an 'unsafe' block" |
| 1 | **`behavior/typeof_of_raw_pointer_inside_unsafe.gig`** | runs (passes today) |
| 2 | `compile_errors/field_moved_in_branch_then_moved_again.gig`, `field_moved_in_both_branches_then_moved_again.gig`, `field_moved_in_switch_prong_then_moved_again.gig`, `field_moved_in_loop_then_moved_again.gig`, `nested_field_moved_in_branch_then_moved_again.gig`, `field_freed_in_branch_then_freed_again.gig` | rejected: "use of moved unique value" |
| 2 | `memory_safety/field_moved_in_branch_dropped_twice.gig`, `field_moved_in_branch_double_free.gig` | runs; every value destroyed once |
| 2b | **`memory_safety/struct_moved_in_branch_fields_dropped_twice.gig`**, **`struct_moved_in_branch_double_free.gig`** | runs; every value destroyed once |
| 2c | **`memory_safety/whole_and_field_moves_on_different_paths.gig`** | runs; every value destroyed once |
| 3 | `memory_safety/result_location_copy_dropped_twice.gig`, `result_location_copy_double_free.gig` | runs; every value destroyed once |
| 3 | `compile_errors/result_location_copy_in_switch_prong_needs_move.gig`, `result_location_copy_in_if_arm_needs_move.gig` | rejected: "explicit 'move'" |
| 3b | **`compile_errors/alias_binding_in_branch_destroys_value_twice.gig`**, **`alias_binding_in_branch_then_scope_end.gig`**, **`alias_binding_in_loop_destroys_value_twice.gig`**, **`destructure_in_branch_destroys_value_twice.gig`**, **`field_alias_in_branch_destroys_value_twice.gig`**, **`optional_capture_in_branch_destroys_value_twice.gig`**, **`switch_capture_in_prong_destroys_value_twice.gig`** | rejected: "bound to another name" or "not an explicit 'move'" |
| 3b | **`memory_safety/alias_binding_in_branch_double_free.gig`** | rejected: "so that the compiler can track it" |
| 3b | **`behavior/owned_value_rebound_with_move_in_branch.gig`** | runs; every value destroyed once |
| 4 | `compile_errors/fn_pointer_coercion_adds_region_promise.gig`, `fn_pointer_field_coercion_adds_region_promise.gig`, **`fn_pointer_peer_resolution_adds_region_promise.gig`** | rejected |
| 5 | **`memory_safety/writer_allocating_view_survives_growth.gig`**, **`writer_allocating_self_append.gig`**, **`writer_allocating_view_survives_ensure_capacity.gig`** | runs; the view shows the bytes that were written |
| 6 | `compile_errors/allocator_dupe_of_borrows_outlives_owner.gig`, `region_dupe_of_borrows_outlives_owner.gig` | rejected: "while a shared borrow is still active" |
| 6 | **`behavior/allocator_dupe_of_bytes_outlives_source.gig`** | runs (passes today) |
| 6b | **`compile_errors/region_dupe_of_unique_elements.gig`** | rejected: "Region.dupe cannot copy" |
| 7 | `compile_errors/mutex_init_value_borrow_outlives_owner.gig`, `mutex_release_stashes_short_borrow.gig` | rejected |
| 8 | `compile_errors/comptime_known_unique_used_twice.gig`, **`comptime_known_unique_rebound_used_twice.gig`**, **`comptime_tuple_element_unique_used_twice.gig`**, **`comptime_optional_capture_unique_used_twice.gig`**, **`inline_for_comptime_unique_used_twice.gig`** | rejected: "use of moved unique value" |
| 8 | **`compile_errors/comptime_known_unique_destructured_used_twice.gig`**, **`comptime_param_unique_used_twice.gig`**, **`comptime_field_unique_read_twice.gig`**, **`comptime_tuple_type_field_unique_read_twice.gig`** | rejected (several messages accepted) |
| 8 | **`behavior/comptime_known_unique_destroyed_once.gig`** | runs; every value destroyed once |
| 8b | **`compile_errors/zero_sized_unique_used_twice.gig`** | rejected: "has no size at run time" or "use of moved unique value" |
| 9 | `compile_errors/labeled_switch_continue_carries_local_ref.gig`, **`labeled_switch_continue_carries_local_ref_by_pointer.gig`** | rejected: "escapes its enclosing scope" |
| 9 | **`behavior/labeled_switch_continue_carries_outer_ref.gig`** | runs (passes today) |
| 10 | `behavior/nested_struct_literal_with_owned_fields.gig` | compiles and runs |

**The three tests that pass today** are correct programs. Each one fails with a fix that is too broad:
`typeof_of_raw_pointer_inside_unsafe` with fix A without its second part,
`allocator_dupe_of_bytes_outlives_source` with F.1 without F.2, and
`labeled_switch_continue_carries_outer_ref` with a version of fix I that rejects every reference.

**The three tests for problem 5** replace `compile_errors/writer_allocating_written_then_grow.gig`,
`writer_allocating_self_append.gig` and `writer_allocating_ensure_capacity_frees_view.gig` of the first
version. The programs are the same. The old tests expected a compile error; the new ones expect a correct
run (see E.1).

Several tests use `EXPECT-ERROR-ANY` with more than one message, because the message depends on which form of
the fix is chosen. Where a fix in Part 2 names a message, the test contains it. If a fix is implemented with
another message, change the expectation line of the test.

The `memory_safety/*_dropped_twice.gig` tests and `whole_and_field_moves_on_different_paths.gig` print a
letter and an id from each destructor and compare the whole line. Each scenario runs once on the path that
moves the value and once on the path that keeps it, so the tests also fail if a fix stops destroying a value
that was not moved.

**Results.**

- With the compiler built from commit `24225d11`: 55 of the 58 tests fail, each for the reason described in
  Part 1. The three correct programs named above pass. The 391 other tests pass.
- With the prototype: all 449 tests pass.

# Part 4. The review by Gemini 4 Carbon: what was checked and what changed

The review confirms the ten problems of the first version and says that seven of the fixes (A, B, C, E, G, H
and I) are unsound, incomplete or break the library. I tested each claim. The result in short:

| Fix | The review says | What I found | What changed here |
|---|---|---|---|
| A | breaks `@TypeOf` inside `unsafe`; one library line affected | right on both points | part 2 and part 3 of fix A; one more route in problem 1 |
| B | two soundness bugs | bug 1 is not in the text of the fix; bug 2 is right, and it is also in today's compiler | new rules 1, 3 and 4; `Lower.zig` changes; problems 2b and 2c |
| C | misses `const b = a` in an inner block | right, and wider than described | problem 3b; fix C.2, built in the checker instead of AstGen |
| D | sound; three amendments | first accepted; second is first of all a hole today; third is right but `@Fn` does not work today | condition on the return type; peer route in problem 4; note on `@Fn` |
| E | fails its own program; breaks `Io.Reader` | the first point is about a rule that the first version did not contain; the second is right | E.1 in the library closes the hole; the checker rule is optional (E.2) |
| F | F.1 good; F.2 and F.3 need a redesign | F.2 is described wrongly and works; the points on F.3 are refinements | guard in `Region.dupe` (6b); two conditions in F.3 |
| G | `@typeInfo` crashes; the ban is too strict or unsound; use a static-origin rule | no crash; the ban is sound but strict; the proposed rule rejects the normal use | G.1 with the `Region` case and its limit stated; G.2 |
| H | four ways around it | three are right, one is not a violation; five more exist | hook in Sema instead of a marker in AstGen; problem 8b |
| I | rejects neither program | right | parts 2 and 3 of fix I; second cause in problem 9 |
| J | inherited loans remain at three levels | this is about a change that the first version did not propose; both forms work | the simpler form of the review is used |
| K | sound; two amendments | accepted, not tested | added to K |

The prototype is the evidence for the fixes: the corrected designs were built and pass the tests. The points
in detail:

**Problem 1 and fix A.**

- The route through a function that returns a type is real. The program in problem 1 ends with SIGSEGV on
  today's compiler and is rejected with fix A.
- Fix A as first written rejects `@TypeOf(p.*)` inside `unsafe { }`. I built it and saw the error. With
  `unsafe_ctx` passed on, the error is gone.
- With the complete fix, building the tests of `lib/std` reports exactly one error, at `mem.gig:2203`, as the
  review says.
- `ensurePostHoc` does not need the change (see fix A).
- Not in the review: `@TypeOf` in the signature of an `unsafe fn` is rejected after the fix (see fix A).

**Problem 2 and fix B.**

- "Bug 1" says that the new `joinPlaces` leaves a place that only `self` knows as moved. The text of the fix
  said "for every place in `self`, join with `other.places.get(k) orelse .initialized`", which gives maybe
  moved. The review analysed the function as it is in the compiler today.
- "Bug 2" is right. The default "initialized" ignores a moved enclosing place, the flag of a field drop
  belonged to the enclosing place, and one `gig_move` could set one flag only. My sentence "`Lower.zig` needs
  no change" was wrong.
- Both effects of bug 2 are in the compiler today and do not need fix B to appear: problems 2b and 2c.
- The design in B is the one the review proposes (effective state, symmetric join, a flag for each dropped
  place, several flags for one move), plus rule 3, which the proposal lacks: without it a loop that moves a
  field of a value created in the loop body is rejected in the second pass.
- The paragraph about merging the alias map is gone. The prototype works without it.

**Problem 3 and fix C.**

- The second name in an inner block is real: an internal error in the simple form, a double destructor when
  another path has an explicit move. A type on the `const` changes nothing.
- It is wider than the review shows. Captures, destructuring, a field value, `opt.?`, `@as` and a loop body
  behave the same (problem 3b). The fix of the review does name captures.
- The review proposes a new marker `gig_bind` that AstGen emits for a `const` declaration and for the
  by-value captures of `if`, `while` and `switch`. I did not take this route. The marker has to be added at
  every place in AstGen that binds a name, and a place that is forgotten stays a hole. The list of the review
  does not contain destructuring, which goes through another function of AstGen (`assignDestructure`).
  Rule a of C.2 is stated at the drop, so it does not depend on how the second name was made. The implicit
  move in AstGen is still a good convenience and is listed as optional in C.2.

**Problem 4 and fix D.**

- The condition on the return type is accepted and is in the prototype.
- Peer types: today `if (c) &pickA else &pickB` takes the type of the first operand, and the program reads
  freed memory. So this is first of all a second route into problem 4. With fix D it is rejected. Computing
  the common annotation is optional.
- `@Fn`: `zirReifyFn` drops both attributes, as the review says, but `@Fn` cannot be used today.
- The review quotes a sentence about an "unconditional" rule from fix D. That sentence was not in the first
  version. The first version had no condition at all, so the amendment was needed anyway.

**Problem 5 and fix E.**

- `fs.Dir.Iterator` is a new example of a view whose contents change. `Writer.Fixed` and the `Reader`
  functions were in the first version, with the same classification. None of them frees memory.
- The review says that `Allocating` and five allocator types lack `_alloc_marker` and can therefore outlive
  the allocator they were made from. This is not so. I wrote the program for each of the six types, and each
  is rejected by today's compiler (see "What was checked and found correct").
- The review says that `Allocating` has neither `unsafe_init` nor `interior_mutable`. That is true. I found
  no way for safe code to use it: a literal of the type is rejected because of its raw pointer field, and
  neither a reference to an `Allocating` nor its writer handle can be passed to `spawn`. The markers are
  needed only if E.2 is built.
- "Fix E fails on its own program" refers to a rule, "call `checkNoLiveBorrow` on the root place of the
  argument", that was not in the first version. The rule of the first version defined a handle through
  loans, and the writer `w` is a handle of `a` under that definition.
- "It breaks `Io.Reader`" is right for the rule of the first version: seven methods hold a slice of the
  buffer across `toss` or `capacity`. The other part of the claim, a conflict between `fx.buffered()` and a
  live writer handle, does not arise, because a handle is not a view.
- The alternative of the review is close to the rule of the first version plus a rewrite of those seven
  methods. Neither version of that rule has been built. The use after free is now closed in the library
  (E.1), with a prototype, and the rule is optional (E.2).

**Problem 6 and fix F.**

- `Region.dupe` without the `isAffine` guard is a real hole (6b).
- `mem.concat` and `mem.replaceOwned` do not compile for owned elements, so they are not holes.
- The multiplication in `Region.dupe` cannot overflow (see F.1).
- "F.2 is ineffective on its own" describes a check that runs again at the end of `Check.run`. F.2 was and
  is the rule for `.deref` arguments in `computeCallReturnOrigin`. It is not meant to work alone: it
  removes a false error that F.1 would cause. With F.1 and F.2 both tests of problem 6 pass and
  `dupe(u8, ...)` stays independent of its source.
- F.3: `unsafe fn` was already excluded. "Listed" now means `p` or `p.*`. A call to an `unsafe fn` now counts
  like a raw operation. A wrapper that calls only safe functions needs nothing: the checker follows the
  values and compares the result with the annotation (`checkOriginValidAt`, `src/Gig/Check.zig`, line 1668).

**Problem 7 and fix G.**

- "`Mutex(T)` lacks `SyncRequiresSend`": it has it (`lib/std/sync.gig`, line 27), and
  `compile_errors/spawn_mutex_non_send_rejected.gig` passes.
- "`@typeInfo` on a `unique` type crashes the compiler": it does not. The claim repeats a comment in
  `lib/std/testing.gig` (line 153) that is out of date. With today's compiler I called `@typeInfo` on
  `unique` and `frozen` structs, unions, enums, arrays, optionals and integers, and every call works.
  `std.meta.containsBorrow` in the prototype relies on this and makes both tests of problem 7 pass.
- The special case for `Region` is right and is in G.1.
- The limit of the ban (no containers in a mutex) is right and is now stated in G.1.
- The review argues against an "option 2" that makes `Mutex` a linear value. The first version did not
  propose it.
- The static-origin rule is not adopted as written (see G.2).

**Problem 8 and fix H.**

- Destructuring, a `comptime` parameter and a comptime field of a tuple type get around the first design.
  All three programs are accepted today and rejected by the prototype.
- A default value of a field is not a violation (see problem 8).
- The alternative of the review (forbid the carriers, do not fold, wrap at the boundary of `comptime`) and
  fix H agree in substance. H uses one hook in Sema instead of rules for `comptime` blocks, so it also covers
  the forms that the review does not list. Building it showed problem 8b.

**Problem 9 and fix I.**

- The first design rejects neither program. I built it alone and both were still accepted.
- Both parts that the review asks for are in fix I. The first version described only one of the two causes.

**Problem 10 and fix J.**

- The review traced the cause in the code. The first version could only call it likely.
- Its criticism of the fix is about a change that leaves out only the loan on the field place. The first
  version proposed something else: to put the pointer into `binding_ptrs`. I built that form, and it accepts
  literals with three levels and a literal inside an optional.
- The form that the review proposes (no origin for these pointers) accepts them too. It is simpler, and fix J
  now uses it.

**Fix K.** Both amendments are accepted as written. They were not tested.

# From Zig to Gig: How Standard Patterns Must Be Written Differently

Gig keeps Zig's core feel—explicit allocators, error unions (`!T`), `try`/`catch`, optionals (`?T`/`orelse`), `switch`, labeled blocks, `defer`/`errdefer`, `comptime` generics, and zero hidden runtime or garbage collector—while **eliminating all mutable variables (`var`), mutable references (`*T`/`&mut`), unchecked lifetimes, and unstructured concurrency**. Gig source files use `.gig` (`.zig` is rejected with no compatibility mode).

This guide focuses strictly on **standard Zig patterns that do not compile in Gig and how they must be written instead**, with side-by-side Zig and Gig samples. For compiler internals see [gig-vs-zig.md](gig-vs-zig.md); for exhaustive keyword-by-keyword specifications see [gig-keywords.md](gig-keywords.md) and [zig-keywords.md](zig-keywords.md).

---

## Quick Migration Cheat Sheet

| Standard Zig Pattern | Why It Fails in Gig | How to Write It in Gig | Section |
|---|---|---|---|
| `var x: u32 = 0; x += 1;` | `var`, reassignment, and `+=` do not exist | Immutable `const` steps, `if`/`switch`/block expressions, destructuring | [§1.1](#11-local-variables-reassignment-and-compound-assignment) |
| `fn bump(s: *State) void { s.n += 1; }` | No mutable pointers (`*T`) or field assignment | Consume-and-return on `unique State` with `move` and `with(move s, .{ ... })` | [§1.2](#12-mutating-structs-and-methods-unique-move-and-with) |
| `arr[i] = v;` / `fn fill(out: []u8)` | Safe arrays and `[]T` slices are strictly read-only | `std.mem.arrayWith`, `OwnedSlice(T).set`, value returns, or `&std.Io.Writer` | [§1.3](#13-updating-arrays-and-filling-output-buffers) |
| Sharing a `const` graph across threads | `const` is shallow; mutable aliases are rejected | `const f = freeze(move x);` producing deeply immutable `frozen T` | [§1.4](#14-deep-immutability-for-sharing-freeze-and-frozen-t) |
| `var global_state = ...;` / `threadlocal var` | Mutable globals and `threadlocal` are removed | Thread `unique` state, `std.process.Init`, or `std.sync.Mutex(T)` | [§1.5](#15-mutable-globals-and-thread-locals) |
| `while (i < n) : (i += 1) { acc += xs[i]; }` | No `var` and no `while (...) : (step)` clause | Self-recursive `tail return` helper (guaranteed $O(1)$ stack loop) | [§2.1](#21-counting-loops-accumulators-and-stateful-while-loops-tail-return) |
| `var found: ?usize = null; for (xs) ...` | Cannot mutate `found` from inside `for` | Direct `return` from a helper or `break :blk val` from a labeled block | [§2.2](#22-early-exit-searches-and-read-only-for-scans) |
| `while (it.next()) \|part\| { ... }` | `it.next()` cannot mutate `&it` in place | Value-returning `const it1, const item = it0.next();` + `tail return` | [§2.3](#23-stateful-iterators-and-linked-container-cursors) |
| `comptime var tbl: [N]u32 = undefined;` | No `comptime var`, `undefined`, or comptime raw writes | `inline for` for unrolling; `comptime` recursion with `++` for tables | [§2.4](#24-compile-time-loops-and-lookup-tables) |
| `*const T`, `[]const T`, `[*c]T`, `*const fn` | Replaced by Gig capability pointers | `&T`, `[]T`, `&fn (...) R` in safe code; `*raw T` / `*raw const T` in `unsafe` | [§3.1](#31-pointers-slices-and-function-pointers) |
| `ArenaAllocator` for temporary scratch data | Verbose and allows dangling slices to escape | `region scratch { ... }` (2 KiB inline stack-first arena, escape-checked) | [§3.2](#32-scoped-scratch-allocations-region-blocks) |
| Returning one of several input slices | Shortest input lifetime is assumed by default | `fn pick(a: []u8, b: []u8) region(a) []u8` or `region(self.*)` | [§3.3](#33-returning-borrowed-references-regiona-b) |
| `gpa.alloc(T, n)` + `defer gpa.free(s)` | Raw slices permit UAF, double-free, uninit reads | `alloc.alloc(T, n, fill)` -> `unique OwnedSlice(T)`, consumed by `free` | [§4.1](#41-heap-allocation-ownedslice-and-ownedbox) |
| `try list.append(x);` / `map.getPtr(k)` | Containers cannot mutate through `*Self` or hand out `*V` | `const l1 = try l0.append(x);`, `const l2, const v = l1.pop();` | [§4.2](#42-standard-containers-arraylist-hashmap-priorityqueue-deque) |
| Manual `defer x.deinit();` / `file.close()` | Easy to forget or double-run on error paths | Automatic `deinit(unique Self)` drops; linear `must_consume` for `File` | [§4.3](#43-resource-cleanup-automatic-deinit-vs-linear-must_consume) |
| `std.Thread.spawn` / legacy `async`/`suspend` | Unstructured threads can outlive stack borrows | `scope { const t = spawn f(x); const r = join t; }` (`scope(io)` for threads) | [§5.1](#51-spawning-tasks-fibers-by-default-os-threads-with-scopeio) |
| Manual error flags & thread join cleanup | Error exits risk leaked or hung background tasks | `try join` auto-cancels the `scope`, interrupts at `checkCancel()`, and drains | [§5.2](#52-error-propagation-and-cooperative-cancellation) |
| `mutex.lock(); defer mutex.unlock(); x += 1;` | Lock is decoupled from the data it protects | `const tok, const v0 = mtx.acquire(); mtx.release(move tok, move v1);` | [§5.3](#53-shared-mutable-state-across-tasks-stdsyncmutext) |
| `var buf: [64]u8 = undefined; bufPrint(&buf, ...)` | No `undefined` buffers or mutable output slices | `fmt.bufPrint(64, ...)` -> `.{ [64]u8, usize }`; immutable `Io.Writer` handles | [§6.1](#61-formatting-and-streams-stdiowriter-stdioreader-stdfmt) |
| `prng.random().int(u32)` / `hasher.update(b)` | Stateful PRNGs/hashers cannot mutate `*self` | `const rng1, const x = Random.int(rng0, u32);` / `const h1 = h0.update(b);` | [§6.2](#62-prngs-and-streaming-hashers) |
| Global allocators / `std.process.args()` globals | Process capabilities are explicit | `pub fn main(init: std.process.Init) !void` (`arena`, `gpa`, `io`, `args`) | [§6.3](#63-program-entrypoints-and-process-capabilities) |
| Unrestricted `@ptrCast`, `asm`, `extern "c" fn` | Unchecked operations forbidden in safe code | Isolate inside `unsafe { ... }` or `unsafe fn` with `*raw` / `MaybeUninit` | [§7.1](#71-raw-pointers-uninitialized-memory-inline-asm-and-c-ffi) |

---

## 1. Mutability and State Updates (Zero `var`, Zero `&mut`)

### 1.1 Local Variables, Reassignment, and Compound Assignment

Every binding in Gig is `const`. `var`, variable reassignment (`x = 2`), and compound assignment operators (`+=`, `-=`, `*=`, `^=`, `|=`, etc.) are rejected at parse/compile time. Compute state transitions through new bindings, `if`/`switch` expressions, labeled blocks, and tuple destructuring.

**Zig:**
```zig
var price: u64 = base_price;
if (has_discount) {
    price -= 10;
}
var tax: u64 = 0;
if (taxable) {
    tax = price / 10;
}
const total = price + tax;
```

**Gig:**
```gig
const discounted: u64 = if (has_discount) base_price - 10 else base_price;
const tax: u64 = if (taxable) discounted / 10 else 0;
const total = discounted + tax;

// Multi-step initialization with early exits uses labeled blocks + tuple destructuring:
const clamped, const capped = blk: {
    if (total > 1_000) break :blk .{ @as(u64, 1_000), true };
    break :blk .{ total, false };
};
```

### 1.2 Mutating Structs and Methods (`unique`, `move`, and `with`)

In Zig, stateful types mutate fields in place through `*Self`. In Gig, exclusive ownership is represented by `unique T`:
- Passing or returning a `unique T` **consumes** the old binding (`move x`; bare identifiers in `return`, `break`, `spawn`, `join`, and affine call arguments are implicitly moved). Using a binding after `move` is a compile error.
- `with(move s, .{ .field = new_val })` consumes `s: unique S` and produces an updated `unique S`.
- Read-only methods take `self: &Self` (shared immutable borrow). While any `&Self` or field borrow is live, `self` cannot be moved, updated, frozen, or dropped.

> **Important:** Compute any expressions that read from `self` **before** `with(move self, ...)`, so `self` is not read after being moved.

**Zig:**
```zig
const Connection = struct {
    fd: i32,
    bytes_sent: u64,

    pub fn recordSend(self: *Connection, n: u64) void {
        self.bytes_sent += n;
    }
};

var conn = Connection{ .fd = 3, .bytes_sent = 0 };
conn.recordSend(128);
```

**Gig:**
```gig
const Connection = struct {
    fd: i32,
    bytes_sent: u64,

    pub fn recordSend(self: unique Connection, n: u64) unique Connection {
        const next_total = self.bytes_sent + n; // read before `move self`
        return with(move self, .{ .bytes_sent = next_total });
    }

    pub fn sentSoFar(self: &Connection) u64 {
        return self.bytes_sent;
    }
};

const conn0: unique Connection = .{ .fd = 3, .bytes_sent = 0 };
const conn1 = conn0.recordSend(128);
const seen = conn1.sentSoFar(); // auto-borrows `&conn1` only for this call
_ = seen;
```

**Disjoint field moves and conditional moves:**
- You can borrow one field (`const by = &pair.y;`) while moving a sibling field (`consume(move pair.x);`), provided `pair`'s type does not define a custom `deinit` destructor.
- If a `unique` value with a `deinit` destructor is moved in only one branch of an `if`/`switch`, the compiler synthesizes a 1-byte stack drop flag so the other path still cleans it up; every move of that binding must be written with an explicit `move`. A copy into a result is such a move: write `const x: unique T = if (c) .{ ... } else move b;`.
- A second name does not move a value: after `const b = a;`, or in `if (opt) |v|`, the value is destroyed where the second name ends. Inside a branch or a loop body that would destroy it on some paths only, which the compiler rejects; say `move` there (`const b = move a;`, `if (move opt) |v|`, `switch (move u)`, `const x, const y = move pair;`).
- A struct with `deinit`, an optional, a union and an error union are destroyed as a whole, so no part of them may be moved out or destroyed on its own while the value stays. Take the whole value first: `if (move opt) |pair| consume(move pair.x);`.

### 1.3 Updating Arrays and Filling Output Buffers

Safe arrays (`[N]T`) and safe slices (`[]T`) cannot be mutated by index (`a[i] = v` is illegal), and functions cannot accept a safe `out: []u8` buffer to fill. Choose the replacement based on buffer lifetime and size:

**Zig:**
```zig
// 1. Mutating a fixed array
var a = [4]u32{ 10, 20, 30, 40 };
a[2] = 99;

// 2. Filling a caller-supplied output slice
fn encodeHeader(magic: u32, out: []u8) void {
    std.mem.writeInt(u32, out[0..4], magic, .little);
}
```

**Gig:**
```gig
const std = @import("std");

// 1a. Small fixed-size array update or generation by value:
const a0 = [4]u32{ 10, 20, 30, 40 };
const a1 = std.mem.arrayWith(u32, 4, a0, 2, 99);
const squares = std.mem.arrayGenerate(usize, 4, struct {
    fn at(i: usize) usize {
        return i * i;
    }
}.at);

// 1b. Large/mutable contiguous buffer on the heap (updates in place with O(1) `.set`):
const buf0 = try alloc.alloc(u32, 1024, 0);
const buf1 = buf0.set(2, 99);
alloc.free(u32, move buf1);

// 2. Output buffers become value returns, `unique OwnedSlice(u8)` returns, or `&std.Io.Writer`:
fn encodeHeader(magic: u32) [4]u8 {
    return std.mem.writeInt(u32, magic, .little);
}
```

### 1.4 Deep Immutability for Sharing (`freeze` and `frozen T`)

In Zig, `const` is shallow: a `const` struct containing slices or pointers does not prove that reachable memory is immutable or unaliased. In Gig, `freeze(move val)` consumes a `unique T` (requiring zero active borrows) and yields `frozen T`—a copyable, **transitively read-only** value where every projected field, slice, optional, or pointer is also `frozen` and safe to share across concurrent tasks without synchronization.

**Zig:**
```zig
// Convention-only immutability: callers must promise nobody mutates `req` anymore.
var req = try parseRequest(alloc, raw_bytes);
const shared_req: *const Request = &req;
```

**Gig:**
```gig
const raw_req: unique Request = try parseRequest(alloc, raw_bytes);
const req: frozen Request = freeze(move raw_req); // `raw_req` is consumed; zero writable aliases exist

// `req` is freely copyable (not affine) and deeply read-only:
const a = inspect(req);
const b = inspect(req);
```

### 1.5 Mutable Globals and Thread-Locals

Module-level `var` declarations and the `threadlocal` keyword do not exist in Gig. Top-level `const` declarations are compile-time constants.
- Pass state explicitly as `unique` parameters (or capabilities via `std.process.Init`; see [§6.3](#63-program-entrypoints-and-process-capabilities)).
- When state must be shared and mutated across concurrent tasks, allocate a `std.sync.Mutex(T)` in an enclosing scope and pass `&mtx` to child tasks (see [§5.3](#53-shared-mutable-state-across-tasks-stdsyncmutext)).

---

## 2. Cycles, Loops, and Iteration (Loops Without `var`)

### 2.1 Counting Loops, Accumulators, and Stateful `while` Loops (`tail return`)

Because Gig has no `var` and removes Zig's `while (cond) : (step)` continue expression, **stateful loops are written as tail-recursive functions using `tail return`**. Self-tail calls (`tail return sameFn(...)`) are lowered directly to an in-frame loop before code generation, guaranteeing **$O(1)$ stack usage** on every backend—even across millions of iterations and while threading `unique` containers.

**Zig:**
```zig
fn sumSquares(xs: []const u64) u64 {
    var i: usize = 0;
    var acc: u64 = 0;
    while (i < xs.len) : (i += 1) {
        acc += xs[i] * xs[i];
    }
    return acc;
}

fn pushMultiples(gpa: std.mem.Allocator, n: u64) !std.ArrayList(u64) {
    var list: std.ArrayList(u64) = .empty;
    errdefer list.deinit(gpa);
    var cur: u64 = 0;
    while (cur < n) : (cur += 1) {
        try list.append(gpa, cur * 10);
    }
    return list;
}
```

**Gig:**
```gig
const std = @import("std");

fn sumSquares(xs: []u64) u64 {
    return sumSquaresFrom(xs, 0, 0);
}

fn sumSquaresFrom(xs: []u64, i: usize, acc: u64) u64 {
    if (i >= xs.len) return acc;
    tail return sumSquaresFrom(xs, i + 1, acc + xs[i] * xs[i]);
}

fn pushMultiples(alloc: std.mem.Allocator, n: u64) !unique std.ArrayList(u64) {
    return pushMultiplesLoop(std.ArrayList(u64).init(alloc), 0, n);
}

fn pushMultiplesLoop(
    list: unique std.ArrayList(u64),
    cur: u64,
    limit: u64,
) !unique std.ArrayList(u64) {
    if (cur >= limit) return move list;
    const next = try list.append(cur * 10); // on OOM, `list` is automatically dropped
    tail return pushMultiplesLoop(move next, cur + 1, limit);
}
```

**Rules for `tail return`:**
1. **No pending cleanups in the same frame:** `tail return` is rejected inside an active `region` or `scope`, when a `defer` / `errdefer` is active, or when a local binding with `deinit` or `must_consume` has not yet been moved/consumed. Put `region`/`scope`/`defer` in the **caller** of the loop helper, or consume locals before `tail return`.
2. **No local stack borrows:** Arguments passed to `tail return` cannot borrow local stack memory of the retiring frame.
3. **Self vs. cross-function tail calls:** Self-recursion (`tail return f(...)` inside `f`) works on all backends. Tail calls to a *different* function (including instantiating the same generic function with a different `comptime` argument) require the C or LLVM backend and are rejected on native backends.

### 2.2 Early-Exit Searches and Read-Only `for` Scans

`for (slice) |item|`, `for (slice, 0..) |item, i|`, and `for (start..end) |i|` still work in Gig! Because there is no mutable accumulator variable, use `for` for **early-exit searches** (via `return` or labeled `break`), assertions/I/O side effects, or raw-pointer writes inside `unsafe`. Capturing by pointer on a safe slice (`for (xs) |*x|`) yields an immutable `&T`, never a mutable pointer.

**Zig:**
```zig
var first_diff: ?usize = null;
for (0..@min(a.len, b.len)) |i| {
    if (a[i] != b[i]) {
        first_diff = i;
        break;
    }
}
```

**Gig:**
```gig
const shortest = if (a.len < b.len) a.len else b.len;
const first_diff: ?usize = search: {
    for (0..shortest) |i| {
        if (a[i] != b[i]) break :search i;
    }
    break :search null;
};
```

### 2.3 Stateful Iterators and Linked-Container Cursors

In Zig, iterators mutate their cursor via `while (it.next()) |item|`. In Gig, standard library iterators (`std.mem.splitScalar`, `tokenizeAny`, `window`, `bit_set` iterators, `std.process.Args.Iterator`, `fs.path.ComponentIterator`) are **immutable values** whose `next(self)` method returns `.{ advanced_iterator, ?item }`:

**Zig:**
```zig
var it = std.mem.tokenizeScalar(u8, "alpha,beta,,gamma", ',');
var count: usize = 0;
while (it.next()) |tok| {
    if (tok.len > 4) count += 1;
}
```

**Gig:**
```gig
const std = @import("std");

fn countLongTokens(input: []u8) usize {
    return countLoop(std.mem.tokenizeScalar(u8, input, ','), 0);
}

fn countLoop(it: std.mem.TokenIterator(u8, .scalar), acc: usize) usize {
    const next_it, const maybe_tok = it.next();
    const tok = maybe_tok orelse return acc;
    const bonus: usize = if (tok.len > 4) 1 else 0;
    tail return countLoop(next_it, acc + bonus);
}
```

**Node-based containers (`DoublyLinkedList`, `SinglyLinkedList`, `Treap`):**
Instead of intrusive `*Node` pointers (`@fieldParentPtr`), Gig's linked containers own heap nodes behind a `unique` handle and expose copyable, version-checked **`Cursor`** tokens (`list.first()`, `list.next(c)`, `list.get(c)`). Any structural mutation bumps the container's version and invalidates old cursors cleanly instead of allowing dangling node pointers.

### 2.4 Compile-Time Loops and Lookup Tables

Gig has no `comptime var` and forbids raw-pointer writes at `comptime`.
- For unrolled side effects or tuple/field traversal, use **`inline for`**.
- For building `comptime` arrays/tables, use **`comptime` recursion with `++`** (keep depth reasonable or divide-and-conquer for large tables).

**Zig:**
```zig
const lut = blk: {
    var table: [8]u16 = undefined;
    for (&table, 0..) |*slot, i| {
        slot.* = @intCast(i * 3 + 1);
    }
    break :blk table;
};
```

**Gig:**
```gig
fn buildLut(comptime n: usize) [n]u16 {
    if (n == 0) return .{};
    return buildLut(n - 1) ++ [1]u16{@intCast((n - 1) * 3 + 1)};
}

const lut: [8]u16 = comptime buildLut(8);
```

---

## 3. Pointers, Slices, Lifetimes, and Scoped Arenas

### 3.1 Pointers, Slices, and Function Pointers

Gig separates safe, borrow-checked references from unchecked raw pointers at the syntax level:

| Concept | Zig | Gig |
|---|---|---|
| Safe single-item borrow (read-only) | `*const T` | `&T` (`*const T` and `&const T` are syntax errors) |
| Safe slice borrow (read-only) | `[]const T` | `[]T` (`[]const T` without `raw` is a compile error) |
| Sentinel-terminated read-only slice | `[:0]const u8` | `[:0]u8` |
| Runtime function pointer | `*const fn (u32) u32` | `&fn (u32) u32` (`&unsafe fn (...)` for unsafe fns) |
| Mutable / unchecked single pointer | `*T` | `*raw T` (usable only in `unsafe`) |
| Read-only unchecked pointer | `*const T` / `[*]const T` | `*raw const T` / `[*]raw const T` / `[*:0]raw const u8` |
| Mutable / unchecked slice | `[]T` | `[]raw T` (usable only in `unsafe`) |
| C pointer | `[*c]T` | Removed; use `?*raw T`, `[*]raw T`, or `[*:0]raw const u8` |

**Zig:**
```zig
fn apply(f: *const fn ([]const u8) usize, msg: *const []const u8) usize {
    return f(msg.*);
}
```

**Gig:**
```gig
fn apply(f: &fn ([]u8) usize, msg: &[]u8) usize {
    return f(msg.*);
}
```

### 3.2 Scoped Scratch Allocations (`region` Blocks)

Instead of manually wiring `std.heap.ArenaAllocator` with `defer arena.deinit()` (where nothing stops a slice allocated in the arena from escaping and dangling), Gig provides lexical **`region <name> { ... }`** blocks:
- Reserves a **2 KiB inline chunk on the caller's stack frame** (`mmap` is only called if allocations exceed 2 KiB) and automatically cleans up on every block exit.
- Exposes `name.alloc(T, n, fill)` / `name.create(T, val)` / `name.dupe(T, slice)` / `name.dupeZ(T, slice)` / `name.allocator()`.
- **Compile-time escape-checked:** any reference into `tmp` that escapes `region tmp` fails compilation, while inner regions can explicitly copy surviving results into an enclosing `region`!

**Zig:**
```zig
var conn_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
defer conn_arena.deinit();

const session_id = blk: {
    var tmp_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp_arena.deinit();
    const hdrs = try readHeaders(tmp_arena.allocator());
    // Bug hazard in Zig: `break :blk hdrs.session_id;` compiles and dangles!
    break :blk try conn_arena.allocator().dupe(u8, hdrs.session_id);
};
```

**Gig:**
```gig
region connection {
    const session_id = parse: {
        region tmp {
            const hdrs = try readHeaders(tmp);
            // `break :parse hdrs.session_id;` is a compile error (escapes `tmp`)!
            break :parse try connection.dupe(u8, hdrs.session_id);
        }
    };
    try resumeSession(session_id);
}
```

### 3.3 Returning Borrowed References (`region(a, b.*)`)

Gig never requires Rust-style lifetime type parameters on structs. When a function returns a borrowed reference or slice (`&T`, `[]T`, or a struct containing one) and takes multiple borrowed inputs, Gig conservatively ties the return value to the **shortest** input lifetime unless you add a `region(...)` return clause:
- `region(a)` — returned borrow comes from parameter `a` (so shorter-lived argument `b` can be freed immediately).
- `region(self.*)` — returned borrow comes from data stored *inside* `self`'s pointee rather than the short-lived `&Self` borrow itself (used on container getters like `ArrayList.get`).
- `region()` — returned borrow references only static memory.

A pointer to a function keeps the function's clause (`const f = &pickFirst;`), and a function converts to a pointer type that carries a clause only if it promises no more than that type. A pointer type without a clause, such as `&fn ([]u8, []u8) []u8`, accepts every function with that signature and is checked conservatively: the result is tied to all borrowed arguments.

**Gig:**
```gig
fn pickFirst(a: []u8, b: []u8) region(a) []u8 {
    _ = b;
    return a;
}

pub fn demo(alloc: std.mem.Allocator) !void {
    const buf_a = try alloc.alloc(u8, 4, 'a');
    const buf_b = try alloc.alloc(u8, 4, 'b');
    const chosen = pickFirst(buf_a.asSlice(), buf_b.asSlice());
    alloc.free(u8, move buf_b); // allowed while `chosen` is still live!
    std.debug.assert(chosen[0] == 'a');
    alloc.free(u8, move buf_a);
}
```

---

## 4. Heap Allocation, Containers, and Deterministic Cleanup

### 4.1 Heap Allocation (`OwnedSlice` and `OwnedBox`)

Zig's `Allocator.alloc` returns an uninitialized raw slice `[]T`, leaving use-after-free, double-free, and stale pointers after `realloc` up to programmer discipline. Gig's `std.mem.Allocator` returns affine owned handles and requires an initial value so safe code never observes `undefined`:

**Zig:**
```zig
const box = try alloc.create(u64);
defer alloc.destroy(box);
box.* = 42;

var slice = try alloc.alloc(u32, 4);
defer alloc.free(slice);
@memset(slice, 7);
slice[2] = 99;
slice = try alloc.realloc(slice, 8);
```

**Gig:**
```gig
const b0 = try alloc.create(u64, 10); // `unique OwnedBox(u64)`, initialized to 10
const b1 = b0.set(42);
std.debug.assert(b1.get() == 42);
alloc.destroy(u64, move b1);          // consumes `b1`; double-destroy or UAF is a compile error

const s0 = try alloc.alloc(u32, 4, 7); // `unique OwnedSlice(u32)`, all 4 elements set to 7
const s1 = s0.set(2, 99);
const s2 = try alloc.realloc(u32, move s1, 8, 0); // consumes `s1`, fills new tail slots with 0
const view: []u32 = s2.asSlice();      // read-only borrow; `s2` cannot move while `view` is used
std.debug.assert(view[2] == 99);
alloc.free(u32, move s2);              // valid once `view` is no longer used (non-lexical liveness)
```

### 4.2 Standard Containers (`ArrayList`, `HashMap`, `PriorityQueue`, `Deque`)

All managed containers in `std` are `unique` handles that store their allocator:
- Mutations consume `unique Self` and return `!unique Self` (or `unique Self`).
- Removing operations return a tuple `.{ updated_container, item }` to be destructured.
- `getPtr` / `value_ptr` / `addOne` slot pointers do not exist; read by value with `get` and write back with `put` / `set`.

**Zig:**
```zig
var list = std.ArrayList(u64).init(alloc);
defer list.deinit();
try list.append(10);
try list.append(20);
const last = list.pop();

var map = std.StringHashMap(u64).init(alloc);
defer map.deinit();
try map.put("alpha", 1);
if (map.getPtr("alpha")) |v_ptr| v_ptr.* += 10;
```

**Gig:**
```gig
const l0 = std.ArrayList(u64).init(alloc);
const l1 = try l0.append(10);
const l2 = try l1.append(20);
const l3, const last = l2.pop(); // `last` is `?u64`; `l3` is automatically dropped at scope exit!
_ = &l3;
_ = last;

const m0 = std.StringHashMap(u64).init(alloc);
const m1 = try m0.put("alpha", 1);
const m2 = if (m1.get("alpha")) |cur| try m1.put("alpha", cur + 10) else move m1;
std.debug.assert(m2.get("alpha").? == 11);
// `m2.deinit()` runs automatically when `m2` goes out of scope (or call `m2.deinit();` early)
```

### 4.3 Resource Cleanup: Automatic `deinit` vs. Linear `must_consume`

Gig replaces manual `defer` discipline with **two** compile-time mechanisms (while keeping `defer`/`errdefer` available for custom ordering):

1. **Automatic Destructors (`pub fn deinit(self: unique Self) void`):**
   Used for memory containers (`ArrayList`, `HashMap`, `ArenaAllocator`, `Writer.Allocating`, `Mutex`). If a binding is still owned when its scope exits (normally, via `break`/`return`, or via `try` error propagation), the compiler automatically calls `deinit` in reverse declaration order—including recursively through structs, tuples, arrays, optionals, error unions, and tagged unions, and across `if`/`switch`/`while` payload captures.
2. **Linear `must_consume` Types (`pub const must_consume = true;`):**
   Used when silent cleanup is wrong or has observable I/O parameters/errors (`std.fs.File`, `std.fs.Dir`, `std.process.Child`, network connections). Letting an owned `must_consume` value fall out of scope (even on a `try` error path!) is a **compile error**—you must explicitly consume it (e.g., `defer file.close();` or `errdefer conn.close(io);`).

**Zig:**
```zig
const file = try std.fs.cwd().createFile("out.txt", .{});
defer file.close(); // forgetting this line compiles silently and leaks the fd!
try file.writeAll("hello\n");
```

**Gig:**
```gig
const file = try std.fs.cwd().createFile("out.txt", .{});
defer file.close(); // mandatory: omitting this fails compilation (`File` is `must_consume`)!
try file.writeAll("hello\n"); // borrows `&file` (or use `file.unowned()` for a copyable unowned view)
```

---

## 5. Concurrency, Synchronization, and Cancellation

### 5.1 Spawning Tasks: Fibers by Default, OS Threads with `scope(io)`

Zig's old `async`/`suspend`/`resume`/`nosuspend`/`anyframe` keywords are removed, and detached `std.Thread.spawn` calls that can outlive stack borrows are replaced by **structured concurrency** (`scope`, `spawn`, `join`):
- Every `spawn callee(args...)` must sit lexically inside a `scope { ... }` or `scope(io) { ... }` block.
- **No `async` function coloring:** tasks are stackful coroutines (1 MiB guard-paged fibers by default), so any ordinary function can yield via `std.lang.yieldNow()` or `try io.yield()`.
- **Same code runs on OS threads:** pass `io` from `std.Io.Threaded` into `scope(io)` and each `spawn` runs in parallel on its own OS thread (Linux `x86_64`).
- `join task` consumes the affine task handle once (double-`join` and escaping task handles are compile errors).
- Any memory borrowed by a spawned task must outlive the `scope` and be safe to share (`frozen T`, plain immutable data, or `&T` where `T` is `Sync`: plain data, or a type that declares an audited `pub unsafe fn unsafeSync() void`, such as `std.sync.Mutex(T)`).

**Zig:**
```zig
var r1: u64 = 0;
var r2: u64 = 0;
const t1 = try std.Thread.spawn(.{}, loadProfile, .{ &req, &r1 });
const t2 = try std.Thread.spawn(.{}, loadPolicy, .{ &req, &r2 });
t1.join();
t2.join();
```

**Gig:**
```gig
const std = @import("std");

fn handle(io: std.Io, raw_req: unique Request) !u64 {
    const req = freeze(move raw_req); // deeply immutable -> safe to share across tasks!

    // Cooperative fibers with `scope { ... }`, or OS threads if `io` comes from `std.Io.Threaded`:
    return blk: {
        scope(io) {
            const profile = spawn loadProfile(io, req);
            const policy = spawn loadPolicy(io, req);

            const u = try join profile;
            const r = try join policy;
            break :blk u + r;
        } // guaranteed barrier: all child tasks have finished before `scope` exits
    };
}
```

### 5.2 Error Propagation and Cooperative Cancellation

In Zig, if worker 1 fails while worker 2 is still running, you must manually signal cancellation and still remember to join worker 2 before unwinding stack memory it borrows.

In Gig, leaving a `scope` via `try` or an error `return` **automatically cancels the scope and drains all tasks** before any outer `errdefer`, `defer`, `region`, or destructor runs:
- Unstarted tasks that own no destructors/`must_consume` arguments are skipped immediately; tasks owning `unique` resources still run to clean up their arguments.
- Running tasks (and nested `scope`s) observe `error.Canceled` at `try io.checkCancel()` / `try std.lang.checkCancel()`.
- Critical sections that must finish without interruption can mask cancellation temporarily via `io.swapCancelProtection(.blocked)`.

**Gig:**
```gig
fn worker(io: std.Io, step_id: u64) !u64 {
    try io.yield();       // cooperative suspension point
    try io.checkCancel(); // returns `error.Canceled` if a sibling task failed

    // Critical cleanup section that must not be interrupted by cancellation:
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    return step_id * 10;
}
```

### 5.3 Shared Mutable State Across Tasks (`std.sync.Mutex(T)`)

In Zig, `std.Thread.Mutex` protects nothing in the type system: nothing stops reading or mutating the guarded variable without holding the lock.

In Gig, `std.sync.Mutex(T)` **owns** `unique T`. `mtx.acquire()` returns both an affine `unique LockToken(T)` and the `unique T` value moved out of the cell; `mtx.release(move tok, move updated)` consumes both back to unlock. Because `Mutex(T)` declares itself `Sync` (`pub unsafe fn unsafeSync() void`, with `SyncRequiresSend = unique T`), `&mtx` can be passed directly into concurrent `spawn` tasks!

`T` must not contain borrows: `release` stores the value in the mutex, which can outlive what the value borrows. The limit is checked at compile time (`std.meta.containsBorrow`) and it is wide: besides `&U` and `[]U` fields it excludes `OwnedSlice`, `ArrayList` and every other type that carries an allocator. Raw pointers are not borrows, so a type that refers to itself through them (a list node with `next: ?*raw Node`) is accepted. Protect plain data, as in the example below.

**Zig:**
```zig
var mu: std.Thread.Mutex = .{};
var counter: u64 = 0;

fn add(mu_ptr: *std.Thread.Mutex, count_ptr: *u64, delta: u64) void {
    mu_ptr.lock();
    defer mu_ptr.unlock();
    count_ptr.* += delta;
}
```

**Gig:**
```gig
const std = @import("std");

const Counter = struct { value: u64 };

fn add(mtx: &std.sync.Mutex(Counter), delta: u64) void {
    const tok, const c0 = mtx.acquire();
    const next_val = c0.value + delta;
    const c1 = with(move c0, .{ .value = next_val });
    mtx.release(move tok, move c1); // forgetting `release` or reusing `c0`/`tok` fails to compile
}

pub fn runConcurrentIncrements(alloc: std.mem.Allocator) !u64 {
    const init_val: unique Counter = .{ .value = 100 };
    const mtx = try std.sync.Mutex(Counter).init(alloc, move init_val);
    defer mtx.deinit();

    scope {
        const a = spawn add(&mtx, 20);
        const b = spawn add(&mtx, 3);
        join a;
        join b;
    }

    const tok, const final_c = mtx.acquire();
    const result = final_c.value;
    mtx.release(move tok, move final_c);
    return result; // 123
}
```

---

## 6. Formatting, Streams, Stateful Stdlib Engines, and `main`

### 6.1 Formatting and Streams (`std.Io.Writer`, `std.Io.Reader`, `std.fmt`)

In Zig `0.17`, `std.Io.Writer` and `std.Io.Reader` hold inline mutable buffers mutated through `*Writer` / `*Reader`, and `std.fmt.bufPrint` writes into a mutable `[]u8` slice.

In Gig:
- `std.fmt.bufPrint(N, fmt, args)` returns `.{ [N]u8, usize }` by value (no `undefined` stack array needed!).
- `std.fmt.allocPrint(alloc, fmt, args)` returns `unique OwnedSlice(u8)`.
- `std.Io.Writer` and `std.Io.Reader` are **immutable copyable handles** obtained from sink/source owners (`Writer.Fixed(N).init()`, `Writer.Allocating.init(alloc)`, `Writer.Buffered(N).init(out)`, `Writer.stdout()`, `Reader.Fixed.init(bytes)`). Functions take `w: &std.Io.Writer` (including custom `{f}` formatters).

> **Note on inline sinks (`Fixed`, `Buffered`, `Discarding`):** Bind the sink to a local `const` via `.init()` and keep it in place while its `.writer()` handle is in use.

**Zig:**
```zig
var buf: [64]u8 = undefined;
const msg = try std.fmt.bufPrint(&buf, "item={d}", .{42});

pub fn format(self: Point, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("({d}, {d})", .{ self.x, self.y });
}
```

**Gig:**
```gig
const std = @import("std");
const Writer = std.Io.Writer;

// 1. One-shot stack formatting returns `(buffer, len)` by value:
const raw_buf, const len = try std.fmt.bufPrint(64, "item={d}", .{42});
const msg: []u8 = raw_buf[0..len];

// 2. Streaming into a fixed stack sink or growing heap sink:
const sink = Writer.Fixed(128).init();
const w = sink.writer();
try w.print("msg={s};", .{msg});
const written: []u8 = sink.buffered();

const heap_sink = try Writer.Allocating.init(alloc);
const hw = heap_sink.writer();
try hw.print("total={d}", .{written.len});
const owned_text = try heap_sink.toOwnedSlice(); // `unique OwnedSlice(u8)`
alloc.free(u8, move owned_text);

// 3. Custom `{f}` formatting takes `&std.Io.Writer`:
const Point = struct {
    x: i32,
    y: i32,

    pub fn format(self: Point, writer: &Writer) Writer.Error!void {
        try writer.print("({d}, {d})", .{ self.x, self.y });
    }
};
```

### 6.2 PRNGs and Streaming Hashers

PRNG engines (`std.Random.DefaultPrng`, `Pcg`, `SplitMix64`) and streaming hashers (`std.hash.Wyhash`, `Fnv1a_64`, `Crc32`) are `unique` values rather than pointer-mutated state machines:
- `std.Random` functions take the engine and return `.{ next_engine, value }`.
- Hasher `.update(bytes)` consumes `unique H` and returns the updated `unique H`; `.final()` borrows `&H` read-only so it can be called without consuming the hasher.

**Zig:**
```zig
var prng = std.Random.DefaultPrng.init(42);
const rand = prng.random();
const die = rand.intRangeAtMost(u8, 1, 6);

var h = std.hash.Wyhash.init(0);
h.update("hello ");
h.update("gig");
const digest = h.final();
```

**Gig:**
```gig
const std = @import("std");

const rng0 = std.Random.DefaultPrng.init(42);
const rng1, const die = std.Random.intRangeAtMost(move rng0, u8, 1, 6);
const rng2, const coin = std.Random.boolean(move rng1);
_ = &rng2;
_ = .{ die, coin };

const h0 = std.hash.Wyhash.init(0);
const h1 = h0.update("hello ");
const h2 = h1.update("gig");
const digest = h2.final(); // borrows `&h2`
_ = digest;
```

### 6.3 Program Entrypoints and Process Capabilities

In addition to `pub fn main() void` / `pub fn main() !void`, a Gig executable can declare `pub fn main(init: std.process.Init) !void` to receive explicit process-level capabilities instead of reaching for globals:
- `init.arena: std.lang.Region` — process-lifetime region reclaimed when `main` returns;
- `init.gpa: std.mem.Allocator` — general-purpose allocator returning owned handles;
- `init.io: std.Io` — process concurrency/I/O backend;
- `init.args: std.process.Args` — command-line arguments (`count()`, `get(i)`, value-based `iterate()`).

**Gig:**
```gig
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const app_name = init.args.get(0) orelse "gig-app";
    const banner = try init.arena.dupe(u8, app_name);

    const box = try init.gpa.create(usize, banner.len);
    init.gpa.destroy(usize, move box);
}
```

---

## 7. Low-Level Systems Code, C FFI, `undefined`, and Syntax Traps

### 7.1 Raw Pointers, Uninitialized Memory, Inline `asm`, and C FFI

In Zig, raw pointer casts, `undefined`, untagged unions, inline `asm`, atomics, and `extern "c"` calls are available in any function. In Gig, all unchecked operations must sit inside **`unsafe { ... }`** or **`unsafe fn`**—the standard pattern is to wrap a tiny `unsafe` core inside a safe Gig function signature:

- **Operations requiring `unsafe`:** dereferencing/indexing/slicing/doing arithmetic on `*raw` / `[*]raw` / `[]raw` pointers, calling `unsafe fn` or `extern fn`, reading `extern const` declarations, `undefined`, untagged/`extern` union field access, `asm` / `asm volatile`, `@ptrCast`, `@constCast`, `@alignCast`, `@ptrFromInt`, `@intFromPtr`, `@fieldParentPtr`, non-POD `@bitCast` (note: POD `@bitCast` like `@as(u32, @bitCast(@as(f32, 1.0)))` is safe!), `@memcpy`/`@memmove`/`@memset`, `@atomic*`/`@cmpxchg*`, and `std.mem.MaybeUninit(T).assumeInit`.
- **Automatic drops are paused inside `unsafe`:** manage resource destruction explicitly inside `unsafe` blocks.
- **Local scratch storage rule for `unsafe` out-pointers (syscalls / C FFI):** Never initialize a local `const` scratch struct with a pure `comptime` constant and mutate it through `@constCast` (the compiler may constant-fold reads or place it in read-only memory). Use `std.os.linux.Scratch(T).zeroed()` / `ByteScratch(N).zeroed()`, `MaybeUninit`, or initialize from a runtime function call, and read back through the raw pointer.

**Zig:**
```zig
extern "c" fn strlen(s: [*:0]const u8) usize;

pub fn cStringLen(s: [:0]const u8) usize {
    return strlen(s.ptr);
}
```

**Gig:**
```gig
unsafe extern "c" fn strlen(s: [*:0]raw const u8) usize;

pub fn cStringLen(s: [:0]u8) usize {
    return unsafe blk: {
        const raw_s: [*:0]raw const u8 = @ptrCast(s.ptr);
        break :blk strlen(raw_s);
    };
}
```

**Uninitialized slots with `MaybeUninit(T)`:**
```gig
const MU = std.mem.MaybeUninit(u64);
const empty_slot = MU.uninit(); // creating uninit storage is safe; reading it requires `unsafe`
_ = &empty_slot;

const filled_slot = MU.init(99);
const val = unsafe blk: {
    break :blk MU.assumeInit(filled_slot);
};
```

### 7.2 Smaller Syntax and Identifier Traps When Porting Zig Code

| Zig Construct | Gig Replacement |
|---|---|
| Identifiers named `unique`, `move`, `with`, `freeze`, `frozen`, `region`, `scope`, `spawn`, `join`, `tail`, `unsafe`, `raw` | Escape with `@"..."`: e.g. `std.mem.@"join"`, `std.fs.path.@"join"`, `std.process.Child.@"spawn"` |
| `const _ = expr;` | `_ = expr;` (`const _ = ...` is rejected) |
| `foo() catch \|_\| fallback` / `if (x) ... else \|_\| ...` | `foo() catch fallback` or `foo() catch { ... }` (wildcard error capture `\|_\|` is rejected; named `catch \|err\|` works) |
| `errdefer \|err\| cleanup(err);` | `errdefer cleanup();` (`errdefer` does not take an error payload capture) |
| `[_]u8{0} ** 64` or `"ab" ** 4` | `@as([64]u8, @splat(0))` for scalars, or `"ab" ++ "ab" ++ "ab" ++ "ab"` (`**` is removed) |
| `fn helper(x: unique anytype)` | `fn helper(x: anytype) @TypeOf(x)` (`anytype` must appear bare; `unique` ownership is preserved through `anytype`) |
| Shadowing an outer container/file declaration name with a parameter or local | Rename the local/parameter (shadowing outer declarations is an error) |

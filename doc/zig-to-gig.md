# Porting Zig to Gig: Practical Migration Guide

Gig is a memory- and concurrency-safe systems language built on the Zig compiler (`0.17.1` fork) with **zero GC**, **zero lifetime annotations on references**, **zero `&mut` / safe `*T`**, **zero global `var`**, and **zero Zig backward-compatibility baggage**.

*(Migrating older **pre-proposal Gig** code to **post-proposal Gig**? See [**`doc/gig-migration.md`**](gig-migration.md).)*

When translating Zig source files (`.zig`) to Gig (`.gig`), apply the transformations below.

---

## 1. File Extensions & Imports

1. Rename `.zig` files to `.gig`.
2. Update `@import("foo.zig")` paths to `@import("foo.gig")`.
3. Builtin modules `@import("std")`, `@import("builtin")`, and `@import("root")` work identically (backed by `lib/std/std.gig` and `lib/std/lang.gig`).
4. Pass `-Werror` (or `-fwarnings-as-errors`) on the CLI to treat compiler warnings (such as deprecated body markers) as errors.

---

## 2. Variables, Loops & Mutation

### 2.1 Local `var`, Compound Assignment, and `while : (step)` Work Directly!

Inside `fn` and `test` blocks, Gig supports `var` (with a mandatory initializer `= expr`), `comptime var`, all 17 compound assignment operators (`+=`, `+%=`, `+|=` , `-=`, `*=`, `<<=`, `^=`, `|=`, ...), mixed destructuring (`var a, const b = ...;` / `it, const item = it.next();`), and `while (cond) : (step)`:

```gig
// Works directly in Gig!
pub fn sumSquares(xs: []u64) u64 {
    var acc: u64 = 0;
    var i: usize = 0;
    while (i < xs.len) : (i += 1) {
        acc += xs[i] * xs[i];
    }
    return acc;
}
```

**Important Gig rules on `var`:**
- **Mandatory initializer (`V2`):** `var x: u32 = 0;` (`var x: u32;` without `= ...` does not parse, and `undefined` is rejected in safe runtime code).
- **Unused mutability is an error (`V3`):** Use `const` unless the variable is actually reassigned or passed to `@ptrCast(&v)` in `unsafe`.
- **Exclusivity (`X3a`–`X3c`):** Assigning to `v` (or `v.field` / `v[i]`) while a borrow (`&v`, `v[a..b]`) or a second name of an owned `var` is still live is a compile error.
- **No mutable captures:** `for (xs) |*x|` yields an immutable `&T`, not `*T`. Mutate local arrays via `arr[i] = val;`.

### 2.2 Expression-Oriented Loops: Array `for` (`F1`), Spread (`F2`), Fold `for` (`F3`), and `tail return`

In addition to `var` loops, Gig provides concise expression forms that avoid mutable temporaries altogether:

```gig
// Stateful fold (`F3`): works on slices, arrays, ranges, and `unique` state!
const total = for (acc: u64 = 0; xs) |x| acc + x * x;

// Array-producing `for` (`F1`) — works at runtime AND `comptime`!
const table: [256]u32 = for (0..256) |i| crcEntry(@intCast(i));
const sums: [4]u32 = for (lhs, rhs) |a, b| a +% b;

// Array spread (`F2`) and `**` repetition:
const block: [16]u8 = .{ tag, len, ..payload, ..@splat(0) };
const banner = "=-" ** 16;

// Verified zero-stack-growth tail calls (`tail return`):
fn searchTree(node: ?&Node, key: u64) ?&Node {
    const n = node orelse return null;
    if (key == n.key) return n;
    tail return searchTree(if (key < n.key) n.left else n.right, key);
}
```

### 2.3 Container-Level / Global `var` & `threadlocal` Are Forbidden (`V4`)

Gig forbids `var`, `pub var`, `extern var`, `comptime var`, and `threadlocal` at container/file scope. Pass state explicitly as function arguments, `Io` / `Allocator` capabilities, or `std.sync.Mutex(T)` handles.

---

## 3. Pointers, References, Slices & Tuple Types

| Zig Syntax | Safe Gig Replacement | Unsafe / FFI Gig Replacement |
|---|---|---|
| `*const T` | `&T` (safe immutable reference) | `*raw const T` |
| `*T` (mutating param) | Consume `unique T` & return updated `unique T` (or `(unique T, Out)`) | `*raw T` (inside `unsafe`) |
| `[]const T` | `[]T` (safe slices are **always** immutable; `[]const T` is a syntax error) | `[]raw const T` |
| `[]T` (writable buffer) | Local `var buf: [N]T`, `unique OwnedSlice(T)`, `unique ArrayList(T)`, or `Region.alloc` | `[]raw T` (inside `unsafe`) |
| `[:0]const u8` | `[:0]u8` | `[:0]raw const u8` |
| `[*:0]const u8` (C string) | `[]u8` / `[:0]u8` | `[*:0]raw const u8` |
| `*const fn (A) B` | `&fn (A) B` | `&unsafe fn (A) callconv(.c) B` |
| `struct { A, B }` (tuple) | `(A, B)` (`()` empty, `(A,)` 1-tuple; `(A)` is grouping, `F9`) | `(A, B)` |

### 3.1 Transforming Zig `*Self` Mutating Methods -> Consume-and-Return + `with` (`F7`)

Zig mutates containers and state machines through `*Self`; Gig consumes `unique Self` (or plain `Self` for copyable values) and returns the updated value, while callers rebind a local `var`:

**Zig:**
```zig
pub const Buffer = struct {
    slice: []u8,
    len: usize,

    pub fn push(self: *Buffer, b: u8) void {
        self.slice[self.len] = b;
        self.len += 1;
    }

    pub fn deinit(self: *Buffer, gpa: Allocator) void {
        gpa.free(self.slice);
    }
};
```

**Gig:**
```gig
pub const Buffer = struct {
    data: unique std.mem.OwnedSlice(u8),
    len: usize,

    // Read-only methods take `&Buffer` (auto-borrowed on `buf.used()`, including `frozen Buffer` via `F10`!).
    pub fn used(self: &Buffer) []u8 {
        return self.data.asSlice()[0..self.len];
    }

    // `with` evaluates updates BEFORE moving `self` (`F7`)!
    pub fn push(self: unique Buffer, b: u8) unique Buffer {
        const len = self.len;
        return with(move self, .{
            .data = self.data.set(len, b),
            .len = len + 1,
        });
    }

    // Automatic destructor runs at scope exit or on `var` overwrite when `Buffer` is not moved!
    pub fn deinit(self: unique Buffer) void {
        self.data.allocator.free(u8, move self.data);
    }
};

// Caller ergonomics with local `var`:
var buf = try Buffer.init(gpa, 16);
buf = buf.push('a');
buf = buf.push('b');
```

---

## 4. Ownership, Type Header Options (`F14`), and `.wipe_on_drop` (`F11`)

### 4.1 Ownership Rules
- **Explicit `move`:** Passing a named `unique` binding (`const` or `var`) as a function argument, struct/tuple/array element, `with` target, or `F1`/`F3` loop value requires `move x` (bare `return x;` and method receivers `x.method()` auto-move).
- **No borrowed-only owned temporaries:** `makeOwned().borrowMethod()` is rejected if `makeOwned()` returns a `unique` value that is never bound; write `const tmp = makeOwned(); const r = tmp.borrowMethod();`.
- **Deep immutability (`freeze` / `frozen`):** `const shared = freeze move owned_cfg;` turns `unique T` into copyable, `Sync` `frozen T`, which auto-borrows on `&T` method calls (`shared.lookup(k)`, `F10`).

### 4.2 Container Header Options (`F14`) & Secret Zeroing (`F11`)
Declare container properties in the header (or `struct(...);` at the top of a file-root struct):
```gig
pub const Transaction = struct(.must_consume) { ... };
pub const RawHandle   = struct(.unsafe_init, .unsafe_send) { fd: i32 };
pub const SecretKey   = struct(.wipe_on_drop) { bytes: [32]u8 }; // volatile-zeros `const`/`var` slots on drop!
```
Available options: `.must_consume`, `.interior_mutable`, `.unsafe_init`, `.unsafe_send`, `.unsafe_send_if_send = T`, `.unsafe_sync`, `.unsafe_sync_if_sync = T`, `.unsafe_sync_if_send = T`, `.wipe_on_drop` (inspected via `@typeInfo(T).@"struct".options` / `.@"union".options` / `.@"enum".options`).

---

## 5. Returning References & Lexical Regions (`region`)

1. **Functions returning `&T` or `[]T`:**
   - Single borrow-carrying parameter: works automatically (`F12` even coerces `&get` to `&fn (&S) region(self) []u8`!).
   - Multiple parameters that could carry borrows: annotate which parameter(s) the return value may borrow from:
     ```gig
     fn pickPrefix(primary: []u8, fallback: []u8, n: usize) region(primary) []u8 {
         _ = fallback;
         return primary[0..n];
     }
     ```
     *(Use `param.*` when returning a reference stored inside a borrowed struct, e.g. `fn data(v: &View) region(v.*) []u8`.)*

2. **Temporary scratch allocations (`ArenaAllocator` -> `region r`):**
   ```gig
   const digest = try region scratch {
       const buf = try scratch.dupe(u8, input); // 2 KiB inline stack fast path, O(1) bulk free at `}`!
       break : digest computeHash(buf);        // compile error if any slice of `scratch` escapes!
   };
   ```

---

## 6. Concurrency: `std.Thread` -> `scope` / `spawn` / `join` (`F6`)

**Zig:**
```zig
const t1 = try std.Thread.spawn(.{}, work, .{a});
const t2 = try std.Thread.spawn(.{}, work, .{b});
t1.join();
t2.join();
```

**Gig:**
```gig
const backend = std.Io.Threaded.init();
const r1, const r2 = try scope(backend.io()) par: {
    break :par join .{
        spawn work(a),
        spawn work(b),
    };
};
```
- Tasks cannot borrow mutable local `var`s (`C1`); bind shared data to an outer `const` or `frozen` value before `scope`.
- For bounded-concurrency parallel reductions over large slices, use `std.Io.reduceWaves`.

---

## 7. C FFI, Syscalls, `unsafe(expr)` (`F8`), and `@ptrCast(&var)` (`U1`)

All C `extern fn` calls, inline `asm`, raw pointer dereferences, pointer casts, `@memcpy`/`@memmove`/`@memset`, and `@cVaArg`/`@cVaCopy`/`@cVaEnd` require `unsafe`:

```gig
extern "c" fn clock_gettime(clk_id: c_int, tp: *raw Timespec) c_int;

pub fn nowMonotonic() !Timespec {
    var ts: Timespec = .{ .sec = 0, .nsec = 0 };
    // `U1` raw door: `@ptrCast(&ts)` on a `var` place produces `*raw Timespec` without `@constCast`!
    // `F8`: `unsafe(expr)` avoids multi-line `unsafe blk:` boilerplate!
    if (unsafe(clock_gettime(1, @ptrCast(&ts))) != 0) return error.SystemResources;
    return ts;
}
```

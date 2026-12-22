# Migrating from Pre-Proposal Gig to Post-Proposal Gig

This guide covers how to migrate code written in **pre-proposal Gig** (zero `var`, `tail return`-only loops, `Scratch` raw-pointer array builders, body marker declarations, and verbose `unsafe blk:` blocks) to **post-proposal Gig**, incorporating the actual compiler implementation of:

- **Proposal 1** ([`1-simpler-language-revised-fable5.2.md`](proposals/1-simpler-language-revised-fable5.2.md) + audit rounds 1–3): array-producing `for` (`F1`), array literal spread (`F2`) and `**` repetition, stateful fold `for` (`F3`, Stages 1, 2a, and 2b), aggregate `join` (`F6`), update-first `with` (`F7`), `unsafe(expr)` (`F8`), `(A, B)` tuple types (`F9`), `frozen` receiver auto-borrow (`F10`), `.wipe_on_drop` (`F11`), unannotated function-to-`region(...)` pointer coercion (`F12`), library helpers (`F13`), and container header options (`F14`).
- **Proposal 2** ([`2-local-var-revised4-fable5.2.md`](proposals/2-local-var-revised4-fable5.2.md) + [`review5`](proposals/2-local-var-review5-fable5.2.md)): function-local `var` and `comptime var`, place assignments (`=`) and all 17 compound assignment operators (`+=`, `^=`, `<<=`, ...), mixed destructuring, `while (cond) : (step)`, and the `unsafe` raw-pointer door `@ptrCast(&place)`.

> **What did NOT change:** Gig still has **no mutable references (`&mut` / safe `*T`)**, **no global or container-level `var`**, **no `threadlocal`**, **no mutable `for`/`if`/`switch` captures**, and **no implicit copying of `unique` values**. All mutation of local `var` bindings happens by direct assignment to a visible local place, checked for active borrows and second names by `src/Gig/Check.zig`.

---

## 1. Quick Migration Cheat Sheet

| Pre-Proposal Gig Idiom | Post-Proposal Gig Replacement | Key Benefit |
|---|---|---|
| `fn sumFrom(xs, i, acc) { ... tail return sumFrom(...); }` | `for (acc: u64 = 0; xs) \|x\| acc + x` **or** `var acc: u64 = 0; for (xs) \|x\| acc += x;` | Eliminates auxiliary recursive helper functions |
| Open-condition `tail return` state machine / shrinking slice | `var rest = input; while (rest.len > 0) : (rest = rest[1..]) { ... }` | Handles borrowed state (`[]T`) that `F3` fold forbids |
| `const l1 = try l0.append(a); const l2 = try l1.append(b);` | `var l = List.init(gpa); l = try l.append(a); l = try l.append(b);` | Eliminates `l0`/`l1`/`l2` SSA numbering |
| `const rng1, const a = ...; const rng2, const b = ...;` | `var rng = ...; rng, const a = Random.int(move rng, u32);` | Rebinds `var` in place while binding fresh `const` outputs |
| `const n = s.n + 1; return with(move s, .{ .n = n });` | `return with(move s, .{ .n = s.n + 1 });` (or `s.n += 1;` on a `var`) | Update expressions run *before* target `move` (`F7`) |
| `std.mem.arrayGenerate*` / `arrayWith` / recursive `++` tables | `for (0..N) \|i\| expr` or `for (a, b) \|x, y\| x + y` | Zero callbacks, zero `O(N^2)` `++`, works at `comptime` (`F1`) |
| Hand-unrolled limb+carry chains (`s0`..`s15`) | `var carry: u64 = 0; const out = for (a, b) \|x, y\| blk: { ... };` | Combines `F1` array construction with an outer `var` (`P6`) |
| `Scratch` struct + `@ptrCast(@constCast(&cell.items))` writer | `var buf: [N]u8 = @splat(0); buf[i] = b;` | 100% safe, zero `unsafe`, works at `comptime` |
| `Scratch` struct for syscall / C FFI out-pointer | `var st: Stat = zeroed; unsafe { sys(@ptrCast(&st)); }` | No `Scratch`, no `@constCast`, never constant-folded (`U1`) |
| `.{ a, b, 0, 0, 0, 0 }` / `"ab" ++ "ab" ++ "ab"` | `.{ a, b, ..@splat(0) }`, `.{ ..head, tail }`, `"ab" ** 3` | Concise fixed-array assembly and repetition (`F2`) |
| `unsafe blk: { break :blk expr; }` | `unsafe(expr)` | One-line delimited `unsafe` expression (`F8`) |
| `struct { Self, ?Item }` / `struct { [N]u8, usize }` | `(Self, ?Item)` / `([N]u8, usize)` (`()` empty, `(T,)` 1-tuple) | Concise tuple type notation (`F9`) |
| `const t1 = spawn a(); const t2 = spawn b(); ... join t1 ...` | `const r1, const r2 = try join .{ spawn a(), spawn b() };` | Spawns all tasks first, joins in order (`F6`) |
| `(&frozen_val).method()` | `frozen_val.method()` | Auto-borrows `frozen T` receiver to `self: &T` (`F10`) |
| `pub const must_consume = true;` / `pub unsafe fn unsafeSend()` | `struct(.must_consume, .unsafe_send) { ... }` (or root `struct(...);`) | Validated by parser/Sema; legacy forms warn / fail `-Werror` (`F14`) |
| `@hasDecl(T, "must_consume")` | `@typeInfo(T).@"struct".options.must_consume` | Unified reflection across structs, unions, and enums (`F14`) |
| Manual zero loop inside `deinit(self: unique Secret)` | `struct(.wipe_on_drop) { ... }` (no `deinit`) | Volatile-wipes actual `const`/`var` stack slots, not copies (`F11`) |

---

## 2. Replacing `tail return` Helpers and Numbered `const` Chains

### 2.1 Pure Reductions: Fold `for (state = init; inputs) |elem| body` (`F3`)

When a loop folds one or more plain or `unique` accumulators over slices, arrays, or ranges (`0..n`), replace the `tail return` helper function with a single fold `for` expression:

**Before (pre-proposal Gig):**
```gig
pub fn sumSquares(xs: []u64) u64 {
    return sumSquaresFrom(xs, 0, 0);
}

fn sumSquaresFrom(xs: []u64, i: usize, acc: u64) u64 {
    if (i >= xs.len) return acc;
    tail return sumSquaresFrom(xs, i + 1, acc + xs[i] * xs[i]);
}
```

**After (post-proposal Gig):**
```gig
pub fn sumSquares(xs: []u64) u64 {
    return for (acc: u64 = 0; xs) |x| acc + x * x;
}
```

**Compiler rules & details for `F3` fold:**
- **Multiple state bindings:** `const sum, const prod = for (s: u64 = 0, p: u64 = 1; xs) |x| .{ s + x, p * x };`
- **Early exit & `else`:** Unlabeled `break val` exits the fold early with `val`. If an `else` expression is attached (`for (acc = init; xs) |x| body else fallback`), normal exhaustion evaluates `fallback` (with the final state bindings in scope) as the loop's value. Unlabeled `continue` is a compile error because every iteration must supply the next state.
- **Owned (`unique`) state (`Stage 2b`):** Supported! Initializers, next-state expressions, `else`, and `break` values of owned types require explicit `move` (or a fresh rvalue):
  ```gig
  const final_buf = for (b = move init_buf; chunks) |chunk| try b.appendSlice(chunk);
  ```
- **No borrows or task handles in fold state (`S1`):** Fold state types cannot contain safe borrows (`&T`, `[]T`, `std.lang.Region`, or `Allocator` which holds `&VTable`) or `Task` handles. For loops that advance a slice (`rest = rest[1..]`) or hold borrowed state, use a local `var` + `while` (§2.2).
- **Thresholds:** Unrolled up to `64` iterations when lengths are `comptime`-known (`256` when moving an `[N]unique T` input array by value), lowered to a zero-drop-flag runtime slot loop above `64` or for runtime lengths, and unrolled with **no upper limit at `comptime`**.

### 2.2 Imperative Loops, Shrinking Slices, and Numbered `const` Chains: Local `var` & `while : (step)`

Where pre-proposal Gig threaded 5–10 arguments through `tail return` helpers or wrote `s0`, `s1`, `s2`, ..., declare local `var` bindings and use `=`, compound assignments (`+=`, `+%=`, `+|=` , `-=`, `-%=`, `-|=`, `*=`, `*%=`, `*|=` , `/=`, `%=`, `<<=`, `<<|=`, `>>=`, `&=`, `^=`, `|=`), mixed destructuring, and `while (cond) : (step)`:

**Before (pre-proposal Gig):**
```gig
pub fn countTokens(input: []u8) usize {
    return countLoop(std.mem.tokenizeScalar(u8, input, ','), 0);
}

fn countLoop(it: std.mem.TokenIterator(u8, .scalar), count: usize) usize {
    const next_it, const tok_opt = it.next();
    const tok = tok_opt orelse return count;
    const add: usize = if (tok.len > 3) 1 else 0;
    tail return countLoop(next_it, count + add);
}
```

**After (post-proposal Gig):**
```gig
pub fn countTokens(input: []u8) usize {
    var it = std.mem.tokenizeScalar(u8, input, ',');
    var count: usize = 0;
    while (true) {
        it, const tok_opt = it.next();
        const tok = tok_opt orelse return count;
        if (tok.len > 3) count += 1;
    }
}
```

**Threading `unique` containers and PRNGs without `l0`/`l1`/`l2`:**
```gig
var list = std.ArrayList(u32).init(gpa); // automatic `deinit` still runs on scope exit / error!
list = try list.append(10);              // `list` is moved into `append`; on error, `append` drops it
list = try list.append(20);
list, const popped = list.pop();

var rng = std.Random.DefaultPrng.init(seed);
rng, const roll = std.Random.intRangeAtMost(move rng, u8, 1, 6);
```

**When to keep `tail return`:**
- Cross-function mutual tail recursion on C/LLVM backends;
- Recursive divide-and-conquer / tree traversal functions whose final branch can reuse the stack frame (`tail return walk(node.right, ...)`).

---

## 3. Array Construction, Buffer Filling, and Eliminating `Scratch` + `unsafe`

### 3.1 Array-Producing `for` (`F1`), Spread (`F2`), and `**`

Replace `std.mem.arrayGenerate`, `arrayGenerateCtx`, `arrayWith`, `textbuf.tableGenerate`, and recursive `comptime` `++` table builders with array-producing `for` and array spread:

**Before (pre-proposal Gig):**
```gig
const lookup_table = blk: {
    @setEvalBranchQuota(100_000);
    break :blk genTable(256);
};

fn genTable(comptime n: usize) [n]u32 {
    if (n == 0) return .{};
    return genTable(n - 1) ++ [1]u32{entry(n - 1)};
}
```

**After (post-proposal Gig):**
```gig
const lookup_table: [256]u32 = for (0..256) |i| entry(i);
```

**Element-wise maps, spreads, repetition, and carry scans:**
```gig
// Element-wise map (`F1`):
const sum_limbs: [16]u32 = for (a.limbs, b.limbs) |x, y| x +% y;

// Spread (`F2`) and `**` repetition:
const padded: [8]u32 = .{ lo, hi, ..@splat(0) };
const combined: [16]u32 = .{ ..(for (0..8) |i| lhs[i]), ..rhs };
const repeated = "ab" ** 4; // `*const [8:0]u8` ("abababab"), non-affine elements only

// Carry scan (`F1` + outer `var`, `P6`):
var carry: u64 = 0;
const limbs: [8]u32 = for (a, b) |ai, bi| step: {
    const wide = @as(u64, ai) + @as(u64, bi) + carry;
    carry = wide >> 32;
    break :step @truncate(wide);
};
```

**Actual compiler rules for `F1` & `F2`:**
- Inputs to array-producing `for` must have `comptime`-known equal lengths (`[N]T`, `&[N]T`, or `a..b` / `a..` paired with a bounded input); slices `[]T` are rejected.
- No `else`, no `inline for`, no `|*x|` pointer captures, and no unlabeled `break`/`continue` targeting the array `for` (`try`, `return`, and `break :outer` are allowed and unwind already-built owned elements in reverse order).
- Owned elements require explicit `move`: `for (move owned_arr) |elem| ...` and `.{ ..move owned_arr }`.
- Plain non-owned `F1` loops with `N > 64` lower to a runtime loop with **no upper length limit**; non-plain or affine-input `F1` loops unroll up to `N <= 256` at runtime and have **no length limit at `comptime`**.
- At most one inferred `..@splat(v)` may appear per array literal (requires a known target array length and non-affine `v`).

### 3.2 Replacing `Scratch` Buffer Writers with Safe `var` Arrays (and `U1` Raw Door)

In pre-proposal Gig, two very common patterns used `struct { items: [N]T }` + `@ptrCast(@constCast(&cell.items))`:

1. **Pure Gig encoders/builders** (`base64`, `leb128`, `unicode`, `crypto` hashes/ciphers, `fmt`, `Uri`):
   Delete `Scratch` and `unsafe` completely — mutate a local `var buf: [N]u8 = @splat(0);` directly in safe code! Because safe `var` arrays contain no raw pointers, these functions now also work at **`comptime`**.

   **Before (pre-proposal Gig):**
   ```gig
   pub fn writeUleb128(val: u64) struct { [10]u8, usize } {
       return textbuf.arrayWritten(u8, 10, 0, val, writeUleb128Raw);
   }
   unsafe fn writeUleb128Raw(v: u64, dst: [*]raw u8) usize { ... }
   ```

   **After (post-proposal Gig):**
   ```gig
   pub fn writeUleb128(value: u64) ([10]u8, usize) {
       var out: [10]u8 = @splat(0);
       var v = value;
       var i: usize = 0;
       while (true) {
           const byte: u8 = @truncate(v & 0x7f);
           v >>= 7;
           if (v == 0) {
               out[i] = byte;
               return .{ out, i + 1 };
           }
           out[i] = byte | 0x80;
           i += 1;
       }
   }
   ```

2. **Kernel syscalls / C FFI out-buffers (`U1` raw door):**
   Declare a `var` and pass `@ptrCast(&buf)` inside `unsafe`. When `place` is a valid `var` place (`v`, `v.field`, `v[i]`) and the target type is a mutable raw pointer (`*raw T`, `[*]raw T`, `[]raw T`, or optional `?*raw T`), **no `@constCast` is needed**, Sema **never constant-folds** the `var` (so `runtimeZero()` / `Scratch` is obsolete!), and `@ptrCast(&place)` satisfies the `var` mutation check (`V3`):

   **Before (pre-proposal Gig):**
   ```gig
   const s = Scratch(timespec).zeroed();
   const rc = unsafe blk: {
       break :blk syscall2(.clock_gettime, clk, @intFromPtr(s.ptr()));
   };
   const ts = unsafe blk: { break :blk s.ptr().*; };
   ```

   **After (post-proposal Gig):**
   ```gig
   var ts: timespec = .{ .sec = 0, .nsec = 0 };
   const rc = unsafe(syscall2(.clock_gettime, clk, @intFromPtr(@as(*raw timespec, @ptrCast(&ts)))));
   // `ts` can now be read directly in safe code!
   ```

---

## 4. `with` Order (`F7`), `unsafe(expr)` (`F8`), Tuple Types (`F9`), and `frozen` Receivers (`F10`)

### 4.1 `with(move s, .{ ... })` Evaluates Updates First (`F7`)
Pre-proposal Gig evaluated `move s` *before* the update literal, forcing temporary bindings whenever an update read `s`. Post-proposal Gig evaluates update fields left-to-right **first**, then consumes `s` (leaving `s` unconsumed if an update exits early via `try`):

```gig
// Before:
const next_len = self.len + n;
return with(move self, .{ .len = next_len });

// After:
return with(move self, .{ .len = self.len + n });
```
*(In addition, if `s` is a local `var s: unique S` in `S`'s defining file — or `S` contains no raw pointers — plain non-owned fields can be updated directly via `s.len += n;` without `with`! Replacing an owned field still uses `s = with(move s, .{ .buf = new_buf });`.)*

### 4.2 Delimited `unsafe(expr)` (`F8`)
Replace single-expression `unsafe blk: { break :blk expr; }` blocks with `unsafe(expr)`:
```gig
// Before:
pub fn get(self: &Self) T {
    return unsafe blk: {
        break :blk self.ptr.*;
    };
}

// After:
pub fn get(self: &Self) T {
    return unsafe(self.ptr.*);
}
```
*(Multi-statement `unsafe { ... }` blocks remain unchanged; brace-less `unsafe expr` without parentheses does not parse.)*

### 4.3 `(A, B)` Tuple Types (`F9`)
Replace anonymous tuple `struct { A, B }` types in signatures, variables, and generic arguments:
- `()` — 0-element tuple type (`struct {}`)
- `(A,)` — 1-element tuple type (trailing comma required; `(A)` without a comma is parenthesized grouping)
- `(A, B)` / `(unique Self, ?T)` — $N$-element tuple type

### 4.4 `frozen` Receiver Auto-Borrow (`F10`) & Function-Pointer Coercion (`F12`)
- **`F10`:** A `frozen T` value or `&frozen T` reference now auto-borrows directly when calling a `fn method(self: &T)` method (`cfg.port()` instead of `(&cfg).port()`). Note: `spawn worker(&cfg)` still requires explicit `&cfg` on a binding that outlives the `scope`.
- **`F12`:** An unannotated single-source accessor `fn asSlice(self: &Buf) []u8` now coerces directly to `&fn (self: &Buf) region(self) []u8` (provided `self` is the sole origin-bearing parameter, and `self.*` is included in `region(...)` whenever `self`'s pointee can itself hold a borrow or raw pointer).

---

## 5. Concurrency: Aggregate `join` (`F6`), Value Scopes, and `Io.reduceWaves` (`F13`)

```gig
// Value-producing scope + paired join (`F6`):
const user, const policy = try scope(io) lookup: {
    break :lookup join .{
        spawn loadUser(io, req),
        spawn loadPolicy(io, req),
    };
};
```
- **Evaluation order:** `join expr` evaluates `expr` completely first (so every `spawn` in the tuple or `[N]Task(R)` array is queued/started before the first `join` waits), then awaits handles in index order (up to 256 handles).
- **Error & cancellation semantics:** If any element returns an error union, `join` returns an error union over the merged error set and tuple/array of payloads. **`join` itself never cancels the scope**: propagating an error out of `scope` via `try` triggers `Scope.cancel` + `Scope.drain`, whereas handling it inside the scope with `catch` leaves sibling tasks un-canceled to drain normally.
- **Scope exit rule:** `break :lookup val` targeting the `scope`'s **own** label drains normally; breaking to an outer label or returning early cancels unfinished children first, then drains.
- **Bounded parallelism (`F13`):** Use `try std.Io.reduceWaves(Acc, wave_width, io, count, initial, ctx, worker, combine)` (`1 <= wave_width <= 16`) for bounded-concurrency map/reduce over slices or index ranges.

---

## 6. Type Header Options (`F14`) and `.wipe_on_drop` (`F11`)

### 6.1 Migrating Legacy Body Markers to Type Header Options (`F14`)

All 8 compiler-recognized body declarations are deprecated (they still take effect, emit compiler warnings, and **fail builds under `-Werror`**):

| Deprecated Body Declaration | Post-Proposal Header Option |
|---|---|
| `pub const must_consume = true;` | `.must_consume` (or `.must_consume = bool_expr`) |
| `pub const interior_mutable = true;` | `.interior_mutable` |
| `pub const unsafe_init = true;` | `.unsafe_init` |
| `pub unsafe fn unsafeSend() void {}` | `.unsafe_send` |
| `...` + `pub const SendRequiresSend = T;` | `.unsafe_send_if_send = T` |
| `pub unsafe fn unsafeSync() void {}` | `.unsafe_sync` |
| `...` + `pub const SyncRequiresSync = T;` | `.unsafe_sync_if_sync = T` |
| `...` + `pub const SyncRequiresSend = T;` | `.unsafe_sync_if_send = T` |
| *(new in Proposal 1 `F11`)* | `.wipe_on_drop` |

**Container and file-root forms supported by the compiler:**
```gig
const Handle = struct(.must_consume, .unsafe_init) { fd: i32 };
const Flags  = packed struct(u32, .must_consume) { bits: u32 };
const Tag    = enum(u8, .must_consume) { a = 0, b = 1 };
const Cell   = union(enum, .interior_mutable) { empty: void, val: u64 };

// At the top of a file-root struct (after `//!` doc comments, before `const` / fields):
struct(.must_consume, .unsafe_init, .unsafe_send);
```
*(Note: `opaque {}` does not accept header options.)*

**Reflection migration:** Replace `@hasDecl(T, "must_consume")` / `T.must_consume` (which warn and fail `-Werror`) with `@typeInfo`:
```gig
const opts = switch (@typeInfo(T)) {
    .@"struct" => |s| s.options,
    .@"union" => |u| u.options,
    .@"enum" => |e| e.options,
    else => std.lang.Type.TypeOptions{},
};
```

### 6.2 Zeroing Secret Storage with `.wipe_on_drop` (`F11`)

Declare secret-bearing non-`packed` structs or unions with `.wipe_on_drop` and **no `deinit`**:
```gig
const KeyMaterial = struct(.wipe_on_drop) {
    bytes: [32]u8,
};
```
- **Actual compiler behavior:** `const` and `var` bindings of `.wipe_on_drop` types (and composites containing them: structs, tuples, arrays, optionals, error unions, tagged unions) are backed by stack slots and volatile-zeroed when dropped (and before overwriting a `var` with `=`), after running destructors of any owned fields. Plain `struct(.wipe_on_drop)` remains copyable (each slot wipes independently); combine with `unique KeyMaterial` for move-only ownership.
- **Important implementation limit:** Unnamed rvalue temporaries and by-value parameters that are not placed in a pointer-backed local slot (`consume(makeSecret())`, `_ = makeSecret();`) are **not** wiped automatically — bind secrets to a `const`/`var` or store heap-backed secrets in `OwnedBox`.

---

## 7. Compiler Safety Tightening & Pitfalls to Watch During Migration

1. **Unused mutability is an error (`V3`):** `var x: u32 = 0;` without any subsequent assignment or mutable-raw `@ptrCast(&x)` fails compilation (`local variable is never mutated; consider using 'const'`).
2. **Array element borrows coarsen to the array (`P5` + `X3a`):** Taking `&arr[0]` or `arr[0..2]` borrows the whole `arr` place; assigning `arr[1] = v` is rejected while that reference/slice is still used. Finish reading the slice before mutating `arr`, or index `arr` directly.
3. **Second names of owned `var`s (`X3c`):** `if (opt_var) |v| { opt_var = null; ... }` is rejected because `v` is a second name of `opt_var`'s owned payload whose scope ends *after* the assignment. Either move out (`if (move opt_var) |v| { opt_var = null; ... }`) or finish `if (opt_var) |v| { use(&v); }` **before** `opt_var = null;`.
4. **Sentinel elements are read-only (`review5` `F1`):** Indexing `buf[N] = x` on a sentinel-terminated array `[N:0]u8` is rejected at compile time (and traps on runtime `i == N` in all optimization modes), even inside `unsafe`.
5. **Tasks cannot borrow `var`s (`C1`):** `spawn worker(&my_var)` is a compile error even if `my_var` outlives `scope`. Snapshot into an immutable binding first (`const frozen_view = my_var; scope { _ = spawn worker(&frozen_view); }`) or move/copy the value.
6. **Owned temporaries cannot be borrowed and dropped (`review5` `F5`):** `makeOwned().inspect()` or `makeOwned().field` (where `makeOwned()` returns a `unique` type and is only borrowed) is now rejected with `"an owned temporary ... is only borrowed and would never be destroyed; bind it to a 'const'"`. Write `const tmp = makeOwned(); const v = tmp.inspect();`.
7. **Write gate (`W1`–`W3`):** Bare `@constCast(&x)` on a safe reference is rejected even in `unsafe` (must cast to a `raw` pointer); `@memcpy`, `@memmove`, `@memset`, `@cVaArg`, `@cVaCopy`, and `@cVaEnd` require `unsafe` (`@cVaStart` is allowed in safe variadic functions via `var ap = @cVaStart();`).
8. **`.interior_mutable` & `Sync`:** `.interior_mutable` types are **not** `Sync` unless they also declare `.unsafe_sync` (sharing `&T` / `frozen T` across `spawn` or declaring a container-level `const` otherwise requires `unsafe`). Owned `.interior_mutable` values share a single backing slot across `&self` calls, moves, and `deinit`; copyable `.interior_mutable` `const` sinks (`Io.Writer.Fixed`, `Io.Reader.Fixed`) still copy their initial value if copied by value, so keep them in one binding and pass `.writer()` / `&sink`.
9. **`region(...)` result carrier check:** A function with `region(x)` whose return type holds an encapsulated raw pointer and no safe borrow (`&T`, `[]T`, `Region`) or `Task` handle is rejected; add a zero-size carrier field `_borrowed: [0]&T = .{}`.
10. **`@errorReturnTrace()` & scalar `unique`:** `@errorReturnTrace()` now returns `?*raw std.lang.StackTrace` (dereferencing requires `unsafe`), and `unique` on scalars/vectors (`unique u32`, `unique bool`, `unique @Vector(...)`) is rejected.
11. **Moving `unique` elements through `[*]raw T` inside loops:** Because `Check.zig` coarsens indexed projections `move ptr[i]` to the outer `ptr` place, moving affine elements out of a `[*]raw T` buffer inside a `while`/`for` loop is rejected on the loop back-edge (`use of moved unique value`). Keep a 4-line self-`tail return` helper (`unsafe fn dropRange(ptr: [*]raw T, from: usize, end: usize) void`) for raw-buffer owned-element drop/relocation loops so each step receives a fresh `ptr` parameter.

# Porting the Zig standard library to Gig

How to turn a module of Zig's `std` into Gig, what the language and compiler allow, and the conventions the
port follows. [stdlib-port.md](stdlib-port.md) tracks module coverage, and [gig-migration.md](gig-migration.md)
documents migrating pre-proposal Gig code to post-proposal Gig.

The original Zig sources are in git history: `git show master:lib/std/<path>.zig`
(`git ls-tree -r --name-only master -- lib/std/<dir>` lists a directory). Port the module, port its `test`
blocks, and keep Zig's public names unless Gig's ownership/aliasing rules require a value-returning shape.

## Running things

```sh
GIG=./gig-out/bin/gig
# the tests of one library module, which live in the module's own file (like Zig's):
$GIG test -Werror --test-filter <module> --gig-lib-dir lib --cache-dir "$(mktemp -d)" lib/std/std.gig
# a standalone test file, or a program:
$GIG test -Werror      --gig-lib-dir lib --cache-dir "$(mktemp -d)" file.gig
$GIG build-exe -Werror --gig-lib-dir lib --cache-dir "$(mktemp -d)" file.gig -femit-bin=/tmp/x && /tmp/x
# format edited files canonically:
$GIG fmt lib/std/<module>.gig
# full parallel suite (uses all CPU cores automatically; `-j N` overrides worker count):
./gig-out/bin/runner $GIG lib test/gig -j 64
```

* Pass `-Werror` so deprecated constructs or warnings fail immediately, and use an isolated `--cache-dir` when running multiple `gig` processes concurrently.
* `gig test lib/std/std.gig` runs the `test` blocks of every module that `std.gig` exports (`pub const name = @import("name.gig");`).
* `// MODE: test-std <filter>` in `test/gig/stdlib/<module>.gig` registers a standard-library filter with `test/gig/runner.gig`.
* A module exporting `__zig_`/`mem*`/`__*ti3` symbols belongs in `lib/compiler_rt/`; test it via a standalone program under `test/gig/stdlib/compiler_rt_*.gig` and compile-check `-target aarch64-linux`.

## The language in one page

Gig is Zig with affine ownership, lexical borrows/regions, and structured concurrency, written in the safe subset plus minimal `unsafe` cores.

| Zig | Gig |
|---|---|
| Local `var x: T = init; x += 1;` & `comptime var` | Works in `fn` and `test` blocks (`=` + all 17 `op=`, mandatory `= init`, unused `var` is an error) |
| Global / container `var`, `threadlocal` | Forbidden (`V4`); pass capabilities (`Io`, `Allocator`, `&Mutex(T)`) explicitly |
| `while (c) \|..\| : (step)` | Works directly (`step` may be any assignment or block expression) |
| `for (xs) \|x\| ...`, `inline for` | Works as statement **or** array-producing expression (`const out: [N]T = for (0..N) \|i\| ...;`, `F1`) |
| Accumulator fold | `for (acc: T = init; xs) \|x\| next_acc` (`F3`; supports `unique` state, `break val`, and `else`) |
| Array assembly | `.{ a, b, ..rest, ..@splat(0) }` (`F2`), `a ++ b`, and `"ab" ** 4` |
| `[]const T`, `*const T` | `[]T` (always read-only), `&T` (shared borrow; `frozen T` auto-borrows to `&T` on method calls, `F10`) |
| `*T`, `[*]T`, `[*c]T`, `?*T` | `*raw T`, `[*]raw T`, `?*raw T` — dereference/cast only inside `unsafe { }`, `unsafe(expr)` (`F8`), or `unsafe fn` |
| `[:0]const u8`, `[*:0]const u8` | `[:0]u8`; raw C strings are `[*:0]raw const u8` / `[*:0]raw u8` |
| `fn f(self: *Self)` mutating `self` | `fn f(self: unique Self, ...) unique Self` (or plain `Self` -> `Self`); callers rebind `var s = ...; s = s.f(...);` |
| `struct { A, B }` tuple return | `(A, B)` (`()` empty, `(A,)` 1-tuple, `F9`) |
| `defer x.deinit()` | `pub fn deinit(self: unique Self) void` runs automatically on scope exit and `var` overwrite |
| Type markers & secret zeroing | Header options `struct(.must_consume, .unsafe_init, .interior_mutable, .unsafe_send, .unsafe_sync, .wipe_on_drop)` or file-root `struct(...);` (`F11`, `F14`) |
| `std.mem.Allocator` | `alloc` returns `unique OwnedSlice(T)` (`set`, `setSlice`, `asSlice`); `free` consumes `move slice` |
| `@import("std")` inside `lib/std` | `@import("std.gig")`; siblings by relative path (`@import("mem.gig")`) |

Reflection (`@typeInfo(T)`): `.@"struct"`, `.@"union"`, and `.@"enum"` expose `.options: std.lang.Type.TypeOptions` (`must_consume`, `interior_mutable`, `unsafe_init`, `unsafe_send`, `unsafe_send_if_send`, `unsafe_sync`, `unsafe_sync_if_sync`, `unsafe_sync_if_send`, `wipe_on_drop`), alongside `fields` / `field_names` / `field_types`. Escape Gig's 12 keywords when used as identifiers (`@"join"`, `@"raw"`, etc.).

### Loops and state: `var` / `while`, `F3` fold `for`, and `tail return`

1. **Imperative loops (`var` + `while : (step)` / `for`):** Best for multi-variable state machines, early exits, Carry/limb arithmetic, and advancing slice views (`var rest = input; while (rest.len > 0) : (rest = rest[1..]) { ... }`).
2. **Expression folds (`F3`):** Best for pure reductions over slices/ranges/arrays (including `unique` state, as long as the state type holds no borrows or task handles):
   ```gig
   pub fn hash(bytes: []u8) u32 {
       return for (h: u32 = 0x811c9dc5; bytes) |b| (h ^ b) *% 0x01000193;
   }
   ```
3. **Verified tail calls (`tail return selfFn(...)`):** Best for recursive divide-and-conquer / tree walks with guaranteed $O(1)$ stack frames. (Note: cross-function `tail return` requires LLVM/C backends; generic instantiations with different `comptime` arguments are distinct functions.)

### Updating `unique` structs: `with` (`F7`) and local `var`

`with(move self, .{ .field = expr })` evaluates update expressions **before** consuming `self` (`F7`), so updates can read `self` directly:

```gig
pub fn step(self: unique Fnv, x: u8) unique Fnv {
    return with(move self, .{ .state = (self.state ^ x) *% 0x01000193 });
}
```

Inside a type's own file (or when a `unique` struct contains no raw pointers), plain non-owned fields of a local `var s = move self;` can also be mutated directly (`s.len += 1;`); replacing an owned field uses `with`.

### Building arrays and buffers

* **Fixed-size arrays in safe code (works at `comptime` and runtime!):**
  * **Expression form (`F1` + `F2`):** `const lut: [256]u32 = for (0..256) |i| entry(i);` and `.{ header, ..payload, ..@splat(0) }`.
  * **Imperative buffer filling:** Declare `var out: [N]u8 = @splat(0); var len: usize = 0; out[len] = b; len += 1; return .{ out, len };` — **zero `unsafe`, zero `Scratch` structs, and `comptime`-compatible**.
* **Heap buffers:** `var out = try allocator.alloc(T, n, fill); out = out.setSlice(0, src); return move out;` (or `std.ArrayList(T)` / `std.Io.Writer.Allocating`).
* **Syscall / C FFI out-buffers (`U1` raw door):** Declare `var st: Stat = zeroed;` and pass `@ptrCast(&st)` inside `unsafe(...)` (`F8`). On a valid `var` place, `@ptrCast(&st)` produces `*raw Stat` / `[*]raw u8` **without `@constCast`** and is never constant-folded by Sema.
* **Public APIs replacing Zig's `out: []u8`:** Return `([N]u8, usize)`, take an `Allocator` and return `unique OwnedSlice(u8)`, or stream to `&std.Io.Writer`.

## Known compiler & target constraints

| Area | Current Constraint | Workaround / Rule |
|---|---|---|
| Unnamed temporaries of `.wipe_on_drop` | `Lower.emitWipePlace` only wipes pointer-backed `const` and `var` slots | Bind secret values to a `const` or `var` (or `OwnedBox`) rather than discarding bare rvalue calls |
| Borrowed owned temporaries | `makeOwned().borrowMethod()` is rejected (`review5` `F5`) | Bind `const tmp = makeOwned();` before borrowing |
| `void` / zero-size args in `with` or generic `tail return` | Native x86_64 backend `store: (none)` | Avoid `void` runtime fields or branch before zero-size self tail call |
| Cross-function `tail return` | Supported on C and LLVM backends only | Use `var`/`while` or self-`tail return` on native x86_64 |
| `aarch64` backend | Compile-checked (`-fno-emit-bin`); `@splat` on arrays > 16 elements or >8 reg args crashes codegen | Avoid `@splat` > 16 elements in code compiled for `aarch64` (such as `compiler_rt` and `os/linux`) |
| `f80` formatting / arithmetic | Not yet supported in `std.fmt.float` | Prints `(f80)` placeholder; `f16`/`f32`/`f64`/`f128` arithmetic is supported |
| `@cImport` | Not available | Bind C functions with `extern "c" fn` or use `std.os.linux` / `std.posix` syscalls |

## Conventions

* Keep Zig's names, argument order, and doc comments; document value-returning signature deviations.
* Prefer safe `var` arrays, `F1` array `for`, and `F3` fold over `unsafe` raw pointers whenever possible.
* When writing an `unsafe` core:
  * Ensure `region(...)` clauses name every argument whose memory or borrows the result can hold (`region(self, m.*)` when copying slices of borrows), and include `_borrowed: [0]&T = .{}` if the returned view wraps only a raw pointer.
  * Never free or move backing memory through `&Self` while a slice returned by another `&Self` method may still view it (see `Io.Writer.Allocating`'s retired-buffer list).
  * Reject borrow-containing types (`std.meta.containsBorrow(T)`) when storing through `&Self` without propagating origins, and reject affine types (`std.meta.isAffine(T)`) in bitwise `dupe`/`copy` helpers.
* Format every file with `./gig-out/bin/gig fmt` and ensure zero warnings under `-Werror`.

# Porting the Zig standard library to Gig

How to turn a module of Zig's `std` into Gig, what the language and compiler do and do not allow today, and
the conventions the port follows. [stdlib-port.md](stdlib-port.md) is the status: what is ported, what is not,
and why.

The original Zig sources are in git history: `git show master:lib/std/<path>.zig`
(`git ls-tree -r --name-only master -- lib/std/<dir>` lists a directory). Port the module, port its `test`
blocks, and keep Zig's public names unless Gig's rules force a different shape.

## Running things

```sh
GIG=/home/prime/Repositories/crust.zig/zig-out/bin/gig     # the built compiler; never rebuild or modify it
# the tests of one library module, which live in the module's own file (like Zig's):
$GIG test --test-filter <module> --zig-lib-dir <worktree>/lib --cache-dir "$(mktemp -d)" <worktree>/lib/std/std.gig
# a standalone test file, or a program:
$GIG test       --zig-lib-dir <worktree>/lib --cache-dir "$(mktemp -d)" file.gig
$GIG build-exe  --zig-lib-dir <worktree>/lib --cache-dir "$(mktemp -d)" file.gig -femit-bin=/tmp/x && /tmp/x
```

* Always pass a fresh `--cache-dir` (`mktemp -d`); an old cache can hide a change.
* `gig test lib/std/std.gig` runs the `test` blocks of every module that `std.gig` exports. A module is exported
  by one line `pub const name = @import("name.gig");` in `lib/std/std.gig`; add yours there.
* `// MODE: test-std <filter>` in a file under `test/gig/stdlib/` makes the harness run that filter; create one
  such one-line file per module (`test/gig/stdlib/<module>.gig`). Full suite: `zig build test-gig -Dno-lib`
  (slow, not needed while iterating).
* A module with a `__zig_`/`mem*`/`__*ti3` function belongs to `lib/compiler_rt/`; it is only built when a
  program needs the symbol, so test it with a program that uses the operation (see
  `test/gig/stdlib/compiler_rt_udivti3.gig`).

## The language in one page

Gig is Zig with ownership. The library is written in the safe subset plus small `unsafe` cores.

| Zig | Gig |
|---|---|
| `var x = ...; x += 1;` | does not exist. Thread state through recursion parameters, or use the toolkit below |
| `while (c) \|..\| : (step)` | does not exist; `while (c) { }` exists but cannot change anything it tests |
| `for (xs) \|x\| ...`, `for (xs, 0..) \|x, i\|`, `for (0..n) \|i\|`, `inline for` | all work (no accumulator, so use them for searches with `return`, for side effects through raw pointers, and for comptime unrolling) |
| `[]const T`, `*const T` | `[]T` (always read-only), `&T` (shared borrow) |
| `*T`, `[*]T`, `[*c]T`, `?*T` | `*raw T`, `[*]raw T`, only inside `unsafe { }` or `unsafe fn` |
| `[:0]const u8`, `[*:0]const u8` | `[:0]u8` is fine; many-item sentinel pointers are `[*:0]raw u8` |
| `&buf` to a local array to write into it | a slice is read-only: see "Writing into memory" |
| `fn f(self: *Self)` mutating `self` | `fn f(self: unique Self, ...) unique Self` (consume and return), or take `&Self` and only read |
| `defer x.deinit()` | `pub fn deinit(self: unique Self) void` runs when the owner dies |
| `try`, `catch`, `errdefer`, error sets, optionals, `switch`, labeled blocks, `comptime`, `anytype`, `@typeInfo`, `@field`, `inline else` | unchanged |
| `std.mem.Allocator` with `alloc/free/create/destroy` | `std.mem.Allocator` whose `alloc` returns `unique OwnedSlice(T)` that `free` consumes |
| `@import("std")` inside `lib/std` | `@import("std.gig")`; siblings by path (`@import("mem.gig")`, `@import("hash/fnv.gig")`) |

Reflection is the newer Zig shape: `@typeInfo(T).@"struct"` has `field_names`, `field_types` (parallel
arrays), not a `fields` slice; unions have the same, enums `field_names`/`field_values`, pointers `.size`/
`.child`. Identifiers that are Gig keywords must be quoted: `@"join"`, `@"unique"`, `@"frozen"`, `@"raw"`,
`@"scope"`, `@"tail"`, `@"with"`, `@"region"`, `@"move"`, `@"unsafe"`, `@"spawn"`, `@"freeze"`.

### Loops and state: recursion with accumulators

```gig
fn sum(xs: []u32) u32 { return sumFrom(xs, 0, 0); }
fn sumFrom(xs: []u32, i: usize, acc: u32) u32 {
    if (i >= xs.len) return acc;
    tail return sumFrom(xs, i + 1, acc +% xs[i]);   // guaranteed constant stack
}
```

`tail return f(...)` is only accepted when `f` is the function itself. A generic function instantiated with a
different `comptime` argument is a *different* function, so `tail return g(T, i + 1)` with a `comptime i` is
rejected ("compiler backend 'stage2_x86_64' does not support tail calls"). Iterate at comptime with
`inline for`, not with recursion.

### State: `unique` values and `with`

A stateful object (hasher, PRNG, builder, container) is a `unique` struct; every update consumes it and returns
the next one. `with(move s, .{ .field = v })` builds the next value; its field expressions must not read `s`
after the `move`, so compute them first:

```gig
fn step(self: unique Fnv, x: u8) unique Fnv {
    const state = (self.state ^ x) *% 0x01000193;     // read self first ...
    return with(move self, .{ .state = state });      // ... then move it
}
```

`with` only accepts a `unique` struct. For a plain value (no ownership) rebuild the struct literal. Method
syntax on a `unique self` needs a `unique` receiver (`Fnv.init().update(...)` works when `init` returns
`unique Fnv`).

### Writing into memory

Gig has no assignment to variables, array elements or fields. Everything that fills memory is `unsafe` raw
pointer code behind a safe function. Pick the tool by what is being built:

* **A small fixed-size array**: `std.mem.arrayWith(T, N, a, i, v)` (copy with one element replaced),
  `arrayGenerate(T, N, f)` / `arrayGenerateCtx(T, N, context, f)` (element `i` is `f(i)` / `f(context, i)`),
  `arrayFromSlice(T, N, s)`. They build the array in scratch storage and return it by value. O(N) per call, so
  for hot loops over big buffers use a heap buffer.
* **A heap buffer**: `try allocator.alloc(T, n, fill)` gives `unique OwnedSlice(T)`; `set(i, v)` writes in place
  and returns the slice; `asSlice()` reads; `allocator.free(T, move s)` ends it. `std.ArrayList` and
  `std.HashMap` are built the same way and are the models for new containers.
* **Anything else**: your own `unsafe` core. Declare local scratch as a plain one-field struct initialised from
  a run-time value (`const cell: struct { items: [N]T } = .{ .items = @splat(x) };`), take
  `@ptrCast(@constCast(&cell.items))` as a `[*]raw T`, write through it in `unsafe`, read the result back as a
  value (`@as(*raw [N]T, @ptrCast(p)).*`). Do not use a bare `union` as scratch: it carries a hidden safety
  tag, so its payload does not start at its address (this is also why `MaybeUninit` is not a byte buffer).
  Writing into a by-value parameter (`self.items[i] = v` or through `&self.items`) is lost: the pointer is to a
  copy, and `cannot assign to constant` is reported for the direct form.

Public APIs that Zig writes as `fn f(out: []u8, ...)` become one of: a function returning `[N]u8` and a length,
a function taking an allocator and returning `unique OwnedSlice(u8)`, or (once `std.Io.Writer` exists) a
function taking a writer. Document which in the module's doc comment.

## Things that do not work yet (verified)

Each of these was hit while porting; the third column says what to do instead. The complete list, with minimal
reproductions, is in [stdlib-port.md](stdlib-port.md) and the notes under `stdlib-port/`. Add new ones.

| Operation | Symptom | Instead |
|---|---|---|
| `unsafe` code at comptime (raw-pointer writes, so `std.mem.arrayGenerate`) | `unable to evaluate comptime expression` | build comptime tables with `++` recursion or `inline for` over a tuple |
| a scratch array initialised with `@splat(0)` and written through `@constCast` | the writes are silently lost (constant folding) | initialise scratch from a run-time value |
| a `void` value in a `with`, `alloc(void, ..)`, or a `void` context through a generic `tail return` | x86_64 backend `store: (none)` | do not use `void` fields/arguments in such code |
| self `tail return` with a zero-size argument (`[0]T`, `void`) | x86_64 backend crash | branch before the call |
| comptime recursion deeper than a few hundred calls | compiler segfault | `inline for`, or restructure |
| `**` (array repetition) | does not parse/compile | `++` |
| `unique anytype` | rejected | plain `anytype` carries a `unique` value correctly |
| tail call to another function | compile error on the native backends | self tail calls only; use `inline for` for comptime iteration |
| `@bitCast` to an `extern struct`, `@Pointer(..)` | rejected / compiler abort | `@ptrCast` in `unsafe` |
| aarch64: executables, `@splat` of arrays > 16 or vectors, >8 argument registers | the backend crashes or `start.gig` fails | aarch64 code is compile-checked only |
| f80 arithmetic and formatting | no support | none |
| `std.c`, libc, `@cImport` | not available | raw syscalls (`std.os.linux`, `std.posix`) |

Things that *were* on this list and now work: `@memcpy`/`@memmove` (exported by `lib/compiler_rt/mem.gig`), 128-
and 256-bit `/` and `%`, `f128` arithmetic, `@sin`/`@cos`/`@exp`/`@log`/`@pow`/`@rem` on floats, `std.Io.Writer`,
`std.Io.Reader`, `std.fmt`, `std.debug.print`, `@typeInfo(@TypeOf(x))` for `x: unique S`, and the tracking of a
borrow that is stored in a struct field (a value cannot be moved while a struct that holds `&value` is in use).

Write `// WALL:` comments where a limitation shaped the code, and list every limitation in your notes file with
a minimal reproduction.

## Conventions

* Keep Zig's names, argument order and doc comments. State deviations in the doc comment of the function.
* Prefer the safe shape: no `unsafe` in a public signature; `unsafe` inside, justified by a comment.
* `unsafe` inside a safe function makes promises that the compiler does not check. Three of them have gone
  wrong before:
  * A `region(...)` clause must name every argument whose memory or borrows the result can hold. A copy of a
    slice is `region(self, m.*)`: `m.*` stands for the borrows stored in the elements.
  * A method that takes `&Self` must not free or move memory that a borrow returned by another method can
    point into. `Writer.Allocating` keeps a block that `written()` handed out until `deinit`.
  * A type whose method stores a caller's value through `&Self`, without returning something that carries the
    lifetime of the value, must reject a `T` that contains borrows
    (`if (std.meta.containsBorrow(T)) @compileError(...)`, as `sync.Mutex(T)` does). A function that copies
    elements bit by bit must reject an affine `T` (`std.meta.isAffine`), as `Allocator.dupe` and
    `Region.dupe` do.
* One module per file in `lib/std/` (or a directory with a root file): `lib/std/hash/fnv.gig` is exported as
  `std.hash.Fnv1a_32` through `lib/std/hash.gig`, as in Zig.
* Port the original `test` blocks next to the code and add tests for every deviation. A ported module with
  only its happy path tested is not done. Run them (see above) before committing.
* Run `$GIG fmt --check <files>` is not needed; keep the style of `lib/std/ascii.gig`.
* Commit on your branch with small commits; message style: `std: <module>: <what>`; end with the
  `Co-Authored-By` line the repository uses.

## Ownership of shared files (parallel work)

To keep parallel ports mergeable, only the owner edits a shared file; everyone else asks for what they need in
their notes (and works around it locally, with a private helper):

* `lib/std/mem.gig`, `lib/std/math.gig`, `lib/std/testing.gig`, `lib/std/heap.gig`: the batch named for that
  file in the task, nobody else.
* `lib/std/std.gig`: add only your own `pub const` lines at the end of the import block.
* `src/`: nobody. A compiler problem is a finding: write the smallest program that shows it in the notes.

## Notes file

Each batch writes `doc/stdlib-port/<batch>.md` with two tables:

* **Ported**: Gig file, original Zig file(s), what is covered, deviations from Zig, tests.
* **Not ported**: module or function, size of the original, reason, and one of
  `WALL-COMPILER` (a compiler or backend bug; minimal repro), `WALL-LANGUAGE` (needs something Gig does not
  have, e.g. mutable borrows), `WALL-DESIGN` (needs a decision first, e.g. the writer interface),
  `DEPENDS` (blocked on another batch, name it), `EFFORT` (not done for lack of time, nothing blocks it),
  `OUT-OF-SCOPE` (platform-specific or about the Zig language itself).

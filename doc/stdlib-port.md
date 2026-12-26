# Standard library port: status

What of Zig's `std` (0.17.1, `git show master:lib/std/...`: 563 files, about 485,000 lines) exists in Gig today,
what does not, and what stopped it. [stdlib-porting.md](stdlib-porting.md) is the how-to; the per-batch notes in
[stdlib-port/](stdlib-port/) have the function-level tables and the minimal reproductions.

Verified by `./gig-out/bin/runner ./gig-out/bin/gig lib test/gig -j 64` (**700** cases run in parallel across all CPU cores under `-Werror`,
including 43 per-module `test-std` suites and 41 `compiler_rt` programs checked against independently computed values)
and by the unfiltered `gig test -Werror lib/std/std.gig`, which runs ~1,160 `test` blocks on x86_64 Linux with every
`std.testing.allocator` allocation checked for leaks.

| | |
|---|---|
| Gig in `lib/` (`lib/std`, `lib/compiler_rt`, `lib/compiler`) | **69,064 lines** across 167 `.gig` files (**2,854 net lines redeemed** from `71,918` by the Proposal 1 & Proposal 2 modernization) |
| Targets run | Linux x86_64 (self-hosted backend, plus `-ofmt=c` where marked). aarch64 is compile-checked (`-target aarch64-linux -fno-emit-bin`): no aarch64 executable can be built yet (below) |
| Not attempted by design | other operating systems, libc, the Zig-language tooling in `std.zig` |

## Status by original module

"Ported" means the module's public API exists under Zig's names (with the deviations in the batch notes) and its
original tests, adapted, pass. Line counts are the original Zig sources.

| Original module | Lines | Status | Notes |
|---|---:|---|---|
| `zig/` | 83,529 | not ported, out of scope | the tokenizer, parser, AstGen, ZIR and friends *of the Zig language*. Gig's frontend is `src/frontend/` in the stage-0 compiler; porting that is the compiler's self-hosting, not the library's |
| `os/` | 62,322 | partial | Linux x86_64 + aarch64: syscall tables, `E`, flags, ~90 wrappers. Other operating systems and architectures out of scope; sockets, epoll, io_uring, signals, vDSO not done ([os](stdlib-port/os.md)) |
| `crypto/` | 61,190 | partial | sha2, md5, sha1, blake2, sha3/shake/keccak, blake3, hmac, hkdf, pbkdf2, chacha20/xchacha20 (+Poly1305 AEADs), aes block, `getrandom`, `timing_safe`. Not: curves, ml-kem/dsa, argon2/scrypt/bcrypt, tls/Certificate, siphash-auth/cmac/aegis/modes ([crypto](stdlib-port/crypto.md)) |
| `Io/` | 51,467 | partial | the concurrency `Io` (fibers, threads, continuations) predates the port. New: `Writer`, `Reader` (+ sinks). Not: `Uring`/`Kqueue`/`Dispatch`, `Io.File`/`Dir`, `net`, `Group` ([fmt-io](stdlib-port/fmt-io.md)) |
| `Target/` | 38,984 | not ported | `Target.gig` has the basic types. The per-CPU feature tables are generated data: mechanical, not blocked (EFFORT) |
| `math/` | 19,630 | ported, except `big` and `complex` | f16/f32/f64/f128 functions, integer helpers, constants ([rt-float-libm-math](stdlib-port/rt-float-libm-math.md)) |
| `c/` | 16,881 | not ported, out of scope | libc bindings; there is no libc |
| `Build/` | 15,897 | not ported | needs the build runner `lib/compiler/Maker.gig` (still absent); `fs`, `process` and `fmt` now exist |
| `debug/` | 14,795 | minimal | panic, `print`, `writeFd`. No stack traces, DWARF, `SelfInfo`: need the `dwarf`/`elf` readers |
| `compress/` | 8,101 | not ported | pure algorithms (flate, lzma, zstd, xz); unblocked now (Reader/Writer, hash). EFFORT |
| `zon/`, `json/` | 14,674 | not ported | reflection plus `Writer`; unblocked now. EFFORT |
| `heap/` | 7,132 | partial | Fixed buffer, Arena, MemoryPool, StackFallback, Debug/GeneralPurpose, a process-wide leak-checking test allocator. No libc/wasm/SMP allocators ([containers](stdlib-port/containers.md)) |
| `mem/` | 5,939 | mostly | search, trim, split/tokenize, ints, owned-slice algorithms, array helpers. Not: packed-int, byte-swap, sentinel-allocating forms ([mem-meta-sort](stdlib-port/mem-meta-sort.md)) |
| `fmt/` | 5,878 | mostly | comptime format strings, ints, floats (f16/f32/f64), `parseInt`/`parseFloat`, hex. `f80`/`f128` not |
| `http/` | 5,814 | not ported | needs sockets, `Io`, tls. DEPENDS |
| `fs/` | 5,778 | partial | `fs.path` complete (POSIX), `File`, `Dir`, `cwd`, `readFileAlloc`. Not: locks, `walk`, `AtomicFile`, Windows |
| `hash/` | 5,748 | ported | fnv, adler, the CRC catalogue, murmur, wyhash, xxhash, cityhash, siphash, `autoHash` ([hash-random](stdlib-port/hash-random.md)) |
| `lang/` | 4,563 | n/a | Gig's own `lang.gig` (rewritten for Gig) |
| `elf`, `macho`, `coff`, `pdb`, `dwarf/`, `wasm`, `spirv` | 10,481 | not ported | binary-format readers. EFFORT |
| `process/` | 3,374 | partial | args, environment, `exit`, `Child` (spawn/wait/kill/run). `start.gig` now records `argc/argv/envp` |
| `array_list`, `array_hash_map`, `hash_map`, `multi_array_list` | 8,284 | partial | `ArrayList` (full API), `HashMap`/`AutoHashMap`/`StringHashMap`, `ArrayHashMap` family, `MultiArrayList`, over `RawList`/`RawHashMap`. No pointer-returning APIs (`getPtr`, `addOne`), no custom contexts |
| `testing/` | 2,582 | partial | `expect*` family with structural `expectEqual`, `expectFmt`, leak-checking allocator. No fuzzing, no `FailingAllocator` |
| `sort/` | 2,554 | ported | insertion, heap, block (stable), pdq (introsort), binary search family, `sortedArray`. Algorithms are not Zig's |
| `Random/` | 2,452 | mostly | SplitMix64, Xoshiro256, Xoroshiro128, Pcg, Sfc64, RomuTrio, Isaac64, helper layer. Not: `floatNorm`/`floatExp`, ChaCha/Ascon-based CSPRNGs, the type-erased `Random` struct |
| `unicode/` | 2,291 | ported | utf8, utf16le, wtf8, iterators |
| `tar/`, `zip` | 2,953 | not ported | need `compress` and the `fs` readers/writers. DEPENDS |
| `posix` | 2,207 | partial | errno-mapped wrappers for the calls the library uses |
| `bit_set` | 1,874 | ported | Integer, Array, Static, managed Dynamic |
| `Thread`, `Progress` | 3,404 | not ported | `Thread`: Gig's threads are `scope`/`spawn` tasks (`std.lang.Scope`), an unstructured `Thread.spawn` is a design question (WALL-DESIGN). `Progress` needs a terminal writer |
| `enums`, `meta/` | 2,809 | mostly | `EnumSet/Map/Array`, reflection helpers over the new `field_names`/`field_types` shape. Not: `TrailerFlags`, `EnumMultiset` |
| `priority_queue`, `priority_dequeue`, `deque`, `treap`, `DoublyLinkedList`, `SinglyLinkedList`, `buf_map`, `buf_set`, `BitStack` | 3,993 | ported (owned design) | linked lists and `Treap` own their nodes and are used through version-checked cursors; the intrusive forms are not expressible safely |
| `start` | 895 | n/a | Gig's own `start.gig` |
| `Uri`, `static_string_map`, `base64`, `ascii`, `leb128`, `time`, `log` | 3,172 | ported | the formatting entry points that take a `Writer` are listed in [text](stdlib-port/text.md) |
| `simd`, `atomic`, `tz`, `valgrind`, `dynamic_library`, `pie`, `SemanticVersion` | 3,220 | mostly not ported | `simd`: array-only helpers. `atomic`/`tz`/`SemanticVersion`: EFFORT, nothing blocks them. `valgrind`, `dynamic_library`, `pie`: out of scope without libc |
| `lib/compiler_rt/` | 140 files | ported for x86_64 | 33 exported symbols: 128/256-bit division, overflow/bit ops for C callers, `mem*`, f128 soft float, libm (f64/f32/f16) ([rt-int-mem](stdlib-port/rt-int-mem.md)) |

## What the port decided

* **Mutation & Proposals 1–2 idioms.** Gig has no `&mut` / safe `*T` and no global `var`. Inside functions, library code uses checked local `var` places (`=`, `+=`, `while (c) : (step)`), safe local `var buf: [N]T` buffers, `F1` array-producing `for` (`for (0..N) |i| ...`), `F2` spreads (`..x`, `..@splat(v)`) and `**`, `F3` folds (`for (acc = init; xs) |x| ...`), `F8` `unsafe(expr)`, `F9` `(A, B)` tuple types, and Proposal 2's `U1` raw door (`@ptrCast(&var_place)` for syscalls/FFI); heap buffers are `unique OwnedSlice`, and stateful objects (hashers, PRNGs, containers) are `unique` values updated by consume-and-return (`F7` `with(move s, .{ .f = s.f + 1 })`).
* **Container header options (`F14`).** Type properties and concurrency contracts live in container headers (`struct(.must_consume, .unsafe_init, .interior_mutable, .unsafe_send, .unsafe_sync, .wipe_on_drop)` or file-root `struct(...);`), verified under `-Werror`.
* **`std.Io.Writer` / `Reader`** are immutable, copyable handles `{ ctx, vtable }`; the sink's state lives behind
  `ctx` and is touched only in `unsafe` vtable functions, as `mem.Allocator` does.
* **Owned nodes instead of intrusive nodes** for lists and trees, because a node that is a field of the user's
  struct is a raw alias.
* **Fixed addresses.** Gig has no mutable globals, so process-wide state sits in a page mapped at a fixed address:
  `0x6f60_0000_0000` the `std.lang` task table, `0x6f61_0000_0000` `std.process` start information,
  `0x6f62_0000_0000` the `heap.test_allocator`. The next module takes `0x6f63_...`.
* **Tests** live next to the code (as in Zig) and run with `gig test -Werror lib/std/std.gig --test-filter <module>`;
  `std.zig`-style `test { refAllDecls(@This()); }` in `std.gig` makes them discoverable. The test runner fails a
  test that leaks through `std.testing.allocator`.

## What was not tackled, and why

Reasons: **WALL-COMPILER** a compiler bug or missing feature, **WALL-LANGUAGE** something Gig does not have by
design, **WALL-DESIGN** needs a decision first, **DEPENDS** blocked on another unfinished piece, **EFFORT** nothing
blocks it, **OUT-OF-SCOPE**. The per-item tables are in the batch notes.

### Blocked by the compiler (each has a minimal repro in the batch notes)

* **x86_64 backend**: a `void` value (a `void` field in a struct used with `with`, `alloc(void, ...)`, a `void`
  context argument through a generic `tail return`) crashes codegen with `store: (none)`; a self `tail return`
  with a zero-size argument (`[0]T`, `void`) crashes it too; an `inline fn` containing `@mulAdd` called twice in
  one function crashes `Air/Liveness`.
* **aarch64 backend**: a function using more than 8 argument registers, `@splat` of an array above 16 elements and
  of a `@Vector`, and 128-bit `@mulWithOverflow`/`@popCount`/`@byteSwap` crash or are rejected; `start.gig` fails
  with `invalid constraint: 'X'`, so **no aarch64 executable can be built**. All aarch64 code in the port is
  compile-checked and disassembled only.
* **Sema/comptime**: `@Pointer(...)` aborts with "std.lang is corrupt"; deep comptime call-stack recursion (>500
  calls) aborts the compiler (comptime `var` / `F1` / `F3` loops avoid recursion completely, and safe local `var`
  arrays + `F1` array `for` now evaluate directly at comptime without raw pointers).
* **Checker**: a struct containing an `Allocator` borrows from `&self` if constructed from `&self` (pass `self.alloc`
  by value instead), and moving `unique` elements through `[*]raw T` inside a `while`/`for` loop coarsens `ptr` across
  iterations (keep a 4-line `tail return` helper for raw-buffer owned-element drop/relocation loops). Note: `region(...)`
  on raw-pointer-only return types without a borrow carrier, borrowed owned temporaries (`F5`), and `.interior_mutable`
  types shared across `spawn` without `.unsafe_sync` are all enforced at compile time.
* **Toolchain**: `Target.Cpu.Arch.endian()` is missing, so `std.lang.Endian.native` does not compile
  (`mem.native_endian` is the workaround); `@bitCast` to an extern struct is rejected; `--test-filter` with no match,
  and tests in files nothing references, are silently ignored; the test runner reports only the first failing test.
  *(Resolved post-Proposals 1 & 2: `**` array/string repetition works, and local `var` + `@ptrCast(&var_place)` `U1`
  replaces `Scratch` + `@constCast` without constant-folding hazards.)*

### Blocked by the language (by design)

Pointers into containers (`getPtr`, `addOne`, `Treap` entries), mutable slices and out-parameters
(`readSliceAll`, `percentDecodeInPlace`, `lowerString(output, ...)`), intrusive nodes, the type-erased
`Random` struct, `TrailerFlags`, `zeroInit`, closures, `unique anytype`. Each has a Gig-shaped replacement
documented in the batch notes (arrays and owned slices returned by value, cursors, context arguments).

### Needs a design decision

An unstructured `std.Thread` next to structured `scope`/`spawn`; `Writer` buffer/`drain` exposure (the handle
cannot hand out its sink's buffer); a managed-only `DynamicBitSet` (a destructor cannot take an allocator);
`OwnedSlice` has no destructor and is not `must_consume`, so a dropped slice leaks silently (the runtime allocator
check found one in the port; making it `must_consume` would turn those into compile errors but touches every
caller).

### Unblocked by this port, not done (EFFORT)

`compress`, `tar`, `zip`, `json`, `zon`, `Target` tables, `elf`/`macho`/`coff`/`dwarf`/`pdb` readers (and with them
stack traces), `Uri.format` and the other `Writer`-taking functions of `Uri`/`unicode`/`base64`/`string_literal`,
`atomic`, `tz`, `Progress`, `Build` (needs `Maker`), `crypto` curves, tls and the remaining AEAD modes,
`FailingAllocator`/fuzzing in `testing`, `f80`/`f128` transcendental functions and formatting.

### Out of scope

Other operating systems and architectures (`os/windows`, `uefi`, `wasi`, ...), libc and `std.c`, `valgrind`,
`dynamic_library`, `pie`, `zig/` (Zig-language tooling), `math.big`/`math.complex`, 32-bit `compiler_rt` helpers,
`secureZero`/`classify` (volatile and Valgrind annotations).

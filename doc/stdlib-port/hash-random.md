# Port notes: hashing and random numbers

Batch: `std.hash` (and the hash functions of `std.crypto`), `std.Random`, `std.crypto.timing_safe`.
Run the tests with `gig test --test-filter hash|Random|timing_safe --zig-lib-dir lib --cache-dir "$(mktemp -d)" lib/std/std.gig`
(the three have a one-line harness file each in `test/gig/stdlib/`: `hash.gig`, `random.gig`, `timing_safe.gig`).
Everything below passes (about 40 s for the whole `hash` filter, most of it compiling the CRC catalogue).

## Design

* **Hashers are `unique` values.** `init(...)` makes one, `update(self: unique H, bytes: []u8) unique H` consumes it
  and returns the next, `final(self: &H) T` only reads (so it is idempotent and the hasher can keep being fed),
  `hash(...)` is the one-shot function. `autoHash(hasher, key)` and `autoHashStrat(hasher, key, strat)` take the
  hasher and return the next one (`const h = autoHash(Wyhash.init(0), key);`). `hasher` is an `anytype` parameter and
  the result type is `@TypeOf(hasher)`.
* **PRNG engines are `unique` values.** An engine has `Word` (`u64`, `u32` for `Pcg`) and
  `next(self: unique E) struct { unique E, Word }`. `std.Random` is a namespace of generic functions that take the
  engine as their first argument and return `struct { engine, result }`
  (`const rng1, const roll = Random.intRangeAtMost(rng, u8, 1, 6);`). The `Random` interface struct (`ptr` and `fillFn`)
  has no equivalent: nothing needs a type-erased generator. Seeding is `init` (Zig's `seed` and `seedTwo` are
  `init` and `Pcg.initTwo`). `fill(buf)` is `Random.fill(rng, n)` (returns `[n]u8`) and `Random.fillOwned(rng, buf)`
  (fills a `unique OwnedSlice(u8)`); the bytes are Zig's (least significant first, the last word cut).
* **Comptime.** The pure hash functions work in `comptime` blocks: they read integers with `bits.readLe`, which is one
  unaligned load at run time and a byte-by-byte assembly under `@inComptime()`. Code that writes through raw
  pointers (the smhasher check, `Random.fill` of word engines, `Isaac64`, `timing_safe.add`/`sub`) is run-time only.
* Shared private helpers are in `lib/std/hash/bits.gig` (`readLe`, `rotl`, `rotr`, `writeBytes`, `readPartialLe`,
  `runtimeZero`, `iotaBytes`, `native_is_big`); they stand in for `std.mem`/`std.math` functions that are not ported yet
  and are not exported. Once `std.mem.readInt`/`std.math.rotl` exist they can be replaced.

## Ported

| Gig file | Zig original | Covered | Deviations | Tests |
|---|---|---|---|---|
| `lib/std/hash.gig` | `hash.zig` | all exports (`Adler32`, `autoHash`, `autoHashStrat`, `Strategy`, `crc`, `Crc32`, `Fnv1a_32/64/128`, `SipHash64/128`, `Murmur*`, `CityHash*`, `Wyhash`, `XxHash*`), `int` | hashers are `unique` | `int` vectors for u1..u64, i16/i32/i64 |
| `lib/std/hash/fnv.gig` | `hash/fnv.zig` | `Fnv1a_32/64/128` | `unique` hasher | 3 vectors + iterative api + comptime + incremental |
| `lib/std/hash/Adler32.gig` | `hash/Adler32.zig` | `Adler32`, `permute`, `update`, `hash` | `init()` and `final()` added (Zig has the `adler` field), pure recursion in 5552-byte chunks | sanity, long, very long, very long with variation |
| `lib/std/hash/crc.gig`, `crc/test.gig` | `hash/crc.zig`, `crc/test.zig` | `Algorithm`, `Generic`, the whole catalogue (CRC-3 to CRC-82, generated from Zig's file), `CRC-32/ISO-HDLC` as `Crc32` | table built at comptime by `++` of 256 one-element arrays; `CRC-32/ISCSI` is the table version on every target (Zig uses the x86 `crc32` instruction, `crc/Crc32c.zig` is not ported) | all 116 known-answer tests (hash and 2-part update) |
| `lib/std/hash/murmur.gig` | `hash/murmur.zig` | `Murmur2_32`, `Murmur2_64`, `Murmur3_32` (all `hash*` functions) | none | uint32/uint64 equality, 3 smhasher verifications, comptime |
| `lib/std/hash/wyhash.gig` | `hash/wyhash.zig` | `Wyhash` (streaming and one-shot) | `a`,`b`,`state[3]` become `s0`,`s1`,`s2` (`a`,`b` were temporaries) | 7 vectors (run time, comptime, streaming), smhasher, iterative api, last-sixteen |
| `lib/std/hash/xxhash.gig` | `hash/xxhash.zig` | `XxHash32`, `XxHash64`, `XxHash3` (streaming and one-shot) | `input` is `[]u8`; XxHash3 derives the seeded secret lane by lane instead of storing a 192-byte copy | all vectors (incl. 3-8 KB inputs), 3 smhasher, 3 iterative api, new split-input test (any chunking equals one-shot), comptime for the <=240-byte paths |
| `lib/std/hash/cityhash.gig` | `hash/cityhash.zig` | `CityHash32`, `CityHash64` | none | 2 smhasher verifications, comptime == run time |
| `lib/std/crypto/siphash.gig` | `crypto/siphash.zig` | `SipHash64(c, d)`, `SipHash128(c, d)`: `init`, `update`, `peek`, `final`, `finalResult`, `finalInt`, `create`, `toInt` | `final` / `create` return the tag array instead of writing `out` | 64 + 64 reference vectors, iterative non-divisible update, block-boundary update |
| `lib/std/hash/auto_hash.gig` | `hash/auto_hash.zig` | `HashStrategy`, `hash`, `hashPointer`, `hashArray`, `autoHash`, `typeContainsSlice`; ints, bool, enum, error set, pointer (3 strategies), optional, array, vector, struct, tagged union, error union | integers are hashed through bytes built with `@bitCast` (the unique-representation shortcut is not needed); following a raw pointer inside `Deep` is an `unsafe` deref | all 14 Zig tests (heap/array pointers by `OwnedSlice` and `&`), plus integer byte layout |
| `lib/std/hash/verify.gig` | `hash/verify.zig` | `smhasher`, `iterativeApi` | `smhasher` is run-time only | used by the hash tests |
| `lib/std/Random.gig` | `Random.zig` | `fill`, `bytes`, `array`, `boolean`, `int`, `enumValue(WithIndex)`, `uintLessThan(Biased)`, `uintAtMost(Biased)`, `intRangeLessThan(Biased)`, `intRangeAtMost(Biased)`, `float` (f32, f64), `shuffle(WithIndex)` (over `unique OwnedSlice`), `weightedIndex`, `limitRangeBiased`, `DefaultPrng` | engine-passing style (see Design); `uintLessThan` needs `T` of at most 64 bits | see `Random/test.gig` |
| `lib/std/Random/test.gig` | `Random/test.zig` | all tests except CSPRNG and the chi-square HashMap bookkeeping (replaced by `OwnedSlice` histograms, still run) | helpers `expectSequence`, `expectFill64/32` shared with the engines | int, boolean, enum, intLessThan, intAtMost, Biased, splitmix64, float (correctness, coverage, chi-square), shuffle, range, weightedIndex (u64, i4, f32, f64), plus comptime variants |
| `lib/std/Random/{SplitMix64,Xoshiro256,Xoroshiro128,Pcg,Sfc64,RomuTrio,Isaac64}.gig` | same names | `init`, `next`, `jump` (Xoshiro256, Xoroshiro128), `seedWithBuf` (RomuTrio, as a constructor), `initTwo` (Pcg) | `Isaac64`'s refill and seeding are `unsafe` cores on a scratch copy of the 4 KiB tables | the known-answer sequences, the `fill` tests, jumps |
| `lib/std/Random/lcg.gig` | `Random/lcg.zig` | `Wrapping(T)` | `unique`, `next` returns the pair | one sequence |
| `lib/std/crypto/timing_safe.gig` | `crypto/timing_safe.zig` | `eql` (arrays and vectors), `compare`, `add`, `sub` | `add`/`sub` return `{ result, carry }` | eql (array, vector, comptime), compare, add/sub round trip, carries |

## Not ported

| Module or function | Size of the original | Reason | Class |
|---|---|---|---|
| `Random.floatNorm`, `Random.floatExp`, `Random/ziggurat.zig` | 160 lines + tables | uses `@exp` and `@log` on floats, which have no run-time support yet | WALL-COMPILER (`undefined symbol: exp`/`log`; see the guide's table) |
| `Random/ChaCha.zig`, `Random/Ascon.zig`, `Random.DefaultCsprng` | 130 + 100 lines | they sit on `std.crypto.stream.chacha` and `std.crypto.core.Ascon` | DEPENDS (crypto batch) |
| `Random` interface struct (`ptr`, `fillFn`, `init(pointer, fill)`), `Random.IoSource` | 40 lines | type-erased generator through a mutable pointer; `IoSource` needs `std.Io` | WALL-LANGUAGE / DEPENDS (Io) |
| `crypto.timing_safe.classify`, `declassify` | 40 lines | Valgrind annotations (`std.valgrind`) | OUT-OF-SCOPE |
| `hash/crc/Crc32c.zig` | 200 lines | SSE4.2 `crc32` instruction through inline asm and a platform check; results are the same as the table version | OUT-OF-SCOPE (the table version is used) |
| `hash/benchmark.zig`, `Random/benchmark.zig` | 400 lines | benchmarks (need `std.time`, `std.process`) | OUT-OF-SCOPE |
| `hash_map.zig` (`AutoContext`, `hash_map.getAutoHashFn`) | 600 lines | belongs to the container batch; `autoHash` is ready for it | DEPENDS (HashMap owner) |
| `uintLessThan` and friends for `T` wider than 64 bits | n/a | needs 256-bit multiplication (`__multi3` family at width 256) | WALL-COMPILER (untested; asserts nothing, may not link) |
| Comptime runs of `verify.smhasher` and of streaming `update` | n/a | they write through raw pointers (`unable to evaluate comptime expression`) | WALL-LANGUAGE |

## Findings: what did not work, and what to do instead

Each has a minimal reproduction.

| Finding | Reproduction | Instead |
|---|---|---|
| **A scratch buffer initialised with a compile-time constant loses its writes.** The guide says "initialise from a run-time value", but `@splat(0)` looks run-time and is not. | `const cell: struct { items: [16]u8 } = .{ .items = @splat(0) }; unsafe { const p: [*]raw u8 = @ptrCast(@constCast(&cell.items)); p[3] = 4; } return cell.items[3];` (or read back through a `*raw [16]u8`) returns 0 | `@splat(bits.runtimeZero())` where `runtimeZero` is an ordinary function returning 0 (a call is run-time); or init from a function parameter |
| No compound assignment, no `**` | `x ^= y` and `[_]u8{'Z'} ** 48` give "binary operator '^' has whitespace on one side, but not the other" (the lexer reads `^` and `=`) | `p.h = p.h ^ y`; `@as([48]u8, @splat('Z'))` |
| `unique anytype` is not a type expression | `fn f(h: unique anytype) unique @TypeOf(h)` -> "expected type expression, found 'anytype'" | `fn f(h: anytype) @TypeOf(h)`: a unique value passes through `anytype` and keeps its ownership rules, including `with` and tuples of unique values (`struct { unique E, u64 }`, destructuring `const g, const v = e.next();` and `tail return` all work) |
| `Target.Cpu.Arch.endian()` does not exist (so `std.lang.Endian.native`, which calls it in `lang.gig` line 997, cannot be used) | `const e = @import("builtin").target.cpu.arch.endian();` -> "no field or member function named 'endian' in 'Target.Cpu.Arch'" (`lang.gig` line 997 uses it) | a table of big-endian architectures in `hash/bits.gig` (`native_is_big`) |
| `@intFromPtr` needs `unsafe` even for a safe `&T` | `const a = @intFromPtr(&x);` -> "'@intFromPtr' requires an 'unsafe' block" | wrap it (`hash/auto_hash.gig: addressOf`) |
| `undefined` is unsafe | `@shuffle(u64, v, undefined, mask)` -> "'undefined' requires an 'unsafe' block" | pass the vector twice |
| `testing.expectEqual(expected: anytype, actual: @TypeOf(expected))` rejects a literal `expected` with a run-time `actual` (Zig accepts) | `try expectEqual(0x1, f(x))` -> "unable to resolve comptime value ... must be comptime-known"; `expectEqual(@as(u16, 0x2880), f(@as(i16, 1)))` -> "expected type 'u16', found 'i16'" | `@as(T, literal)` of the actual's type. Suggestion for the `testing.gig` owner: take both operands `anytype` and peer-resolve |
| The test runner stops at the first failing test of the run | with several failing tests only the first `FAIL` line appears | fix one at a time |
| `std.mem.arrayGenerate*` is not comptime-capable (it writes through raw pointers) | `comptime std.mem.arrayGenerate(u32, 256, &f)` -> "unable to evaluate comptime expression" | `genTable(n - 1) ++ [1]T{ f(n - 1) }` with `@setEvalBranchQuota(100000)` works at comptime (used by `crc.gig`) |
| `@typeInfo(@TypeOf(f)).@"fn".param_types` and `.return_type` work; `.pointer.size` is `.one`/`.many`/`.slice`/`.c` and `.pointer.attrs.is_raw` tells `*raw T` from `&T` | n/a | used by `verify.gig` and `auto_hash.gig` |
| Compile time | The CRC catalogue instantiates about 110 generics with a 256-entry comptime table each | about 40 s for the `hash` filter; consider trimming `@setEvalBranchQuota` or gating rarely used CRCs if the suite gets slow |

## Requests for the owners of shared files

* `std.mem`: `readInt`/`writeInt` (the unaligned load that `bits.readLe` does), `swap`, a comptime-capable
  `arrayGenerate` (a `comptime` branch that builds the array with `++`).
* `std.math`: `rotl`, `rotr`, `mulWide`, `floatEps`, `approxEqRel` (the Random tests use `testing.expectApproxEqRel`).
* `std.testing`: `expectEqual` that peer-resolves both operands (see the table).
* `std.enums.values`, `std.meta.activeTag`, `std.meta.hasUniqueRepresentation` are used by Zig's `Random` and `auto_hash`;
  the port goes through `@typeInfo(...).@"enum".field_names` and `switch (key) { inline else => ... }` instead.

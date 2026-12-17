# Port notes: `std.Io.Writer`, `std.Io.Reader`, `std.fmt`, `std.debug.print`, `std.testing`

Batch: output and formatting. Branch `worktree-agent-a6f776942f84566e3`. Files:

| | |
|---|---|
| `lib/std/Io/Writer.gig` | `Writer` handle, sinks, `print`/`printValue` and every `print*` helper, LEB128, `writeInt` |
| `lib/std/Io/Reader.gig` | `Reader` handle, sources, `take`/`peek`/`fill`, delimiters, `takeInt`, `stream*`, `readAlloc*` |
| `lib/std/fmt.gig` | format-string language (comptime parser), `bufPrint`, `allocPrint`, `count`, `parseInt`, hex helpers, `alt`, `fmtSliceHex*`, `fmtIntSize*` |
| `lib/std/fmt/float.gig` | shortest float digits (Burger-Dybvig on a 40-limb bignum), decimal/scientific layout |
| `lib/std/fmt/comptime_print.gig` | `comptimePrint`: a pure-comptime twin of `printValue` |
| `lib/std/fmt/parse_float.gig` | `parseFloat` for `f16`/`f32`/`f64` (decimal, hex, inf, nan), exact rounding |
| `lib/std/debug.gig` | `print` |
| `lib/std/testing.gig` | `expectFmt`; every failure message now shows the values with `{any}` |

Compile-error tests for malformed format strings: `test/gig/compile_errors/fmt_*.gig`.

Tests: `gig test --test-filter <f> --zig-lib-dir lib lib/std/std.gig` with `f` = `fmt` (fmt.gig, fmt/float.gig,
fmt/comptime_print.gig), `Io.Writer`, `Io.Reader`, `testing`; plus `test/gig/stdlib/fmt_api.gig` (the public face,
written the way a user of the library writes it). The `// MODE: test-std` files are `fmt.gig`, `io_writer.gig`,
`io_reader.gig` in `test/gig/stdlib/`.

## The design, for the other batches

### Why a handle

Zig's `Writer` is `{ vtable, buffer, end }`, mutated through `*Writer` by every call, and `Reader` is the same
with `seek`/`end`. Gig has no mutable borrows, and threading a `unique Writer` through `print` (every `try`
would have to give the writer back on both paths) is not usable. So:

```gig
pub const Writer = struct { ctx: usize, vtable: &VTable };           // Io/Writer.gig, the file itself
pub const VTable = struct { write: &fn (usize, []u8) Error!usize, flush: &fn (usize) Error!void };
```

A `Writer` is an immutable, copyable handle (like `std.mem.Allocator` and `std.Io`). The mutable state of the
sink (buffer and fill level, a counter, a fd, a heap block) lives behind `ctx`, in the object that owns it, and
only the vtable functions touch it, in `unsafe`. This is sound for the reason `Allocator` is: the handle never
changes, so `&Writer` is enough for every method, and the unsafe part is confined to the sink's few functions.
`ctx` is a `usize` (as in `std.Io`), not a raw pointer, so a `Writer` is an ordinary safe value that can sit in
any struct and be passed anywhere; decoding it is the sink's `unsafe`.

`Reader` is the same shape (`fill`, `buffered`, `toss`, `capacity` in its vtable). There is no `buffer`/`end`/
`drain`/`rebase` protocol: `write(ctx, bytes)` takes a prefix of `bytes` and returns how many; buffering is a
property of a sink (`Fixed`, `Buffered`), not of the handle.

### Using it

```gig
// A function that makes text takes a writer. Methods work on `Writer` and on `&Writer`.
pub fn dump(w: &std.Io.Writer, x: Thing) std.Io.Writer.Error!void { try w.print("{d} {s}", .{ x.n, x.name }); }

// A type that prints itself for `{f}`:
pub fn format(self: @This(), w: &std.Io.Writer) std.Io.Writer.Error!void { ... }

// Into memory on the stack (WriteFailed when full):
const buf = std.Io.Writer.Fixed(256).init();     // must be a `const` initialised by a call, see below
const w = buf.writer();
try dump(&w, thing);
use(buf.buffered());                             // []u8, valid until the next write

// Into the heap:
const aw = try std.Io.Writer.Allocating.init(allocator);   // unique, deinit runs by itself
try dump(&aw.writer(), thing);
const bytes = try aw.toOwnedSlice();             // unique OwnedSlice(u8); allocator.free(u8, move bytes)

// To a file descriptor: std.Io.Writer.stderr() / stdout() / fd(n) (unbuffered), or
const out = std.Io.Writer.Buffered(4096).init(std.Io.Writer.stdout());  // flush() it
// Counting / dropping:  Discarding.init(); .count()
// Strings:  std.fmt.bufPrint(N, fmt, args) -> struct { [N]u8, usize };  allocPrint;  count;  comptimePrint
```

Sinks (`Fixed(N)`, `Discarding`, `Buffered(N)`) keep their state inline: create them with `init()` into a
`const` and call `writer()`. The writer borrows the sink: `writer()` is declared `region(self)` and `Writer`
holds a reference (`vtable: &VTable`), so the compiler rejects a writer that leaves the scope of its sink
("reference to local stack allocation escapes its enclosing scope") and a move of an owned value that holds
the sink while the writer is in use. `Allocating` keeps its state in a heap block so that its handle can
move. A slice from `Allocating.written()` stays valid as long as the `Allocating` lives: a block that such a
slice points into is kept until `deinit` (its bytes change only when `clearRetainingCapacity` is followed by
a write). The `const x = Sink.init()` must be a local constant initialised by a call (not a literal, and not a
container-level declaration, which is evaluated at comptime): a comptime-known aggregate may be placed in
read-only memory, and the sink writes to itself.

A custom sink (a hasher, a checksum, a line counter) is a struct that owns its state, a `VTable` and
`Writer.init(@intFromPtr(self), &vtable)`; see the test `a custom sink` in `Io/Writer.gig`.

### Formatting

* `Writer.print(comptime fmt, args)` is Zig's: `{[arg][spec]:[fill][align][width].[precision]}`, positional and
  named arguments, `{[name]}` widths and precisions, `{{` `}}`. Specifiers: `d x X o b c u s q e E t B Bi b64 any
  f * ? !` (`{?x}`, `{!d}`), as in `std.Io.Writer.print`.
* The format string is parsed at comptime by pure functions (`fmt.Placeholder.parse`, `fmt.nthPiece`,
  `fmt.scan`); `print` is an `inline for` over the pieces. Comptime recursion nests in the compiler (limit about
  500 calls, then the compiler segfaults), so the scanners that walk characters are `for` loops.
* Integers of every width (the `u64` path divides natively; wider ones use 32-bit limbs and need no 128-bit
  division); the `+` sign for a non-negative signed value when a width is given, as in Zig.
* Floats `f16 f32 f64 comptime_float` (not `f80`/`f128`, which print as `(f80)`): `{}`/`{d}` decimal, `{e}`/`{E}`
  scientific, `{x}` hexadecimal. Same output as Zig's Ryu: shortest round-trip digits, then a precision rounds
  *those digits* (half up), not the binary value.
* A reference `&T` prints as the `T` it points to (Zig would print an address; `{*}` still prints it), which
  is what a Gig caller means by passing `&x`.
* Not available: `{f}` needs a `Writer` (so not in `comptimePrint`), untagged/extern unions print `.{ ... }`.

## Ported

| Gig | Zig original | Covered | Deviations | Tests |
|---|---|---|---|---|
| `Io/Writer.gig` | `Io/Writer.zig` (3073 lines) | `write`, `writeAll`, `writeByte`, `splatByteAll` (+ `writeByteNTimes`), `splatBytesAll`, `writeVecAll`, `writeSplatAll`, `flush`, `print`, `printValue` (all types), `printInt` (any width, any base 2..36), `printAscii*`, `printUnicodeCodepoint`, `printHex`, `printBase64`, `printStringEscaped`, `printFloat`, `printFloatHex*`, `printByteSize`, `printAddress`, `printArray`/`printVector`, `alignBuffer*`, `writeInt`, `writeSliceEndian`, `writeUleb128`/`writeSleb128`/`writeLeb128`, sinks `Fixed`, `Allocating`, `Discarding`, `Buffered`, `fd`/`stdout`/`stderr`, `failing` | handle design above; no `buffer`/`end`/`drain`/`rebase`/`sendFile`/`writableSlice`; `fixed(buf)` is `Fixed(N)`; `Discarding`/`Allocating` are types with `writer()`; `{q}` is Zig's string-literal escape without UTF-8 awareness | `Io.Writer.test.*` (sinks, ints, LEB128 vectors of Zig, `{q}`, `{b64}`, hex, padding, max_depth, vectors, custom sink) and the `fmt.test.*` below |
| `Io/Reader.gig` | `Io/Reader.zig` (2439) | `fill`, `peek*`, `take*`, `toss`, `buffered`, `takeByte[Signed]`, `takeInt`/`peekInt`/`takeVarInt`, `takeEnum[Nonexhaustive]`, `takeLeb128`, `readByte`/`readInt`/`readAll` (old names), `takeDelimiter*`/`peekDelimiter*`/`takeSentinel`, `discard*`, `stream`/`streamExact`/`streamRemaining`/`streamDelimiter[Ending]`, `readAllocAll`/`readAllocShort`/`allocRemaining`, sources `Fixed`, `Fd(N)`, `ending`, `failing` | handle design; limits are `usize` (no `Limit`); `takeArray` returns the array by value; `readAlloc*`/`allocRemaining` return `unique OwnedSlice(u8)`; `readSliceAll`/`readSliceShort`/`readVec` (mutable output) do not exist | `Io.Reader.test.*`: Zig's `fixed` tests, plus `Fd` through a pipe with a buffer smaller than the data |
| `fmt.gig` | `fmt.zig` (1580) | `Alignment`, `Case`, `Options`, `Number`, `Specifier`, `Placeholder`, `bufPrint`, `count`, `allocPrint`, `comptimePrint`, `printInt`, `digits2`, `parseInt`/`parseUnsigned`/`parseIntWithGenericCharacter`/`parseIntSizeSuffix`, `charToDigit`/`digitToChar`, `bytesToHex`/`hexToBytes`/`hex`/`hex_charset`, `Alt`/`alt`, `fmtSliceHexLower/Upper`, `fmtIntSizeDec/Bin`, `fieldIndex` | `Parser`/`ArgState` are replaced by pure comptime scanners; `bufPrint` returns `struct { [N]u8, usize }`; `printInt` and `hexToBytes` the same; `allocPrint` returns `unique OwnedSlice(u8)`; `bufPrintSentinel`/`allocPrintSentinel` not provided | `fmt.test.*`: the `test` blocks of `fmt.zig` (escaped braces, int, optional, error, padded, array, slice, struct, enum, non-exhaustive enum, union, float.*, positional, padding, named/runtime width and precision, recursive format, vector, enum literal, type, null, parseInt/parseUnsigned/parseIntSizeSuffix, bytesToHex/hexToBytes/hex, alt) and more |
| `fmt/float.gig` | `fmt/float.zig` (1695) | `render`, `bufferSize`, `FloatDecimal`, scientific/decimal layout, rounding to a precision, the f32/f64 check tables of Zig's own test | Ryu and its 100 KB of tables replaced by Burger-Dybvig free-format printing on a fixed 40-limb bignum (only `u64` arithmetic); `render` returns the text in an array (`Rendered(T)`); `{E}`/`INF`/`NAN` honour the case | `fmt.float.test.format f32`, `format f64`, `float.*` in `fmt.gig` |
| `fmt/comptime_print.gig` | `fmt.comptimePrint` | the same format strings and types at comptime, floats included (shortest digits with `comptime_int`) | returns a comptime `[]u8`; `{f}`, `{*}`, `{B}`, pointers and hex floats are errors | `fmt.comptime_print.test.*` |
| `fmt/parse_float.gig` | `fmt/parse_float.zig` and `parse_float/*` (~1500 lines) | `parseFloat(T, s)`, `ParseFloatError`: decimal with up to 768 significant digits, hex floats, `inf`/`infinity`/`nan`, Zig's underscore rule, round to nearest even, subnormals, overflow | Eisel-Lemire and the fast path are replaced by one exact route on a 128-limb big integer (`u128` at most); `f80`/`f128` unsupported | `fmt.parse_float.test.*`: Zig's `parseFloat`, `nan and inf`, `largest normals`, `hex.*` cases, ties and edge cases of rounding, 1200 pseudo-random print-then-parse round trips |
| `debug.gig` | `debug.print` | `print(fmt, args)` to stderr through a 512-byte buffer | does not lock stderr | `fmt_api.gig` |
| `testing.gig` | `testing.zig` | `expectFmt`; diagnostics with the values for `expectEqual`, `expectEqualSlices` (first difference), `expectEqualStrings` (first difference), `expectError`, `expectApprox*`, `expectStringStartsWith/EndsWith` | `expectEqual` keeps its structural comparison | `test/gig/stdlib/testing_module.gig` and every other `expectFmt` |

## Not ported

| Item | Original size | Reason | Class |
|---|---|---|---|
| `Writer`: `buffer`, `end`, `drain`, `rebase`, `writableSlice*`, `writableArray`, `undo`, `advance`, `consume`, `buffered()` of the handle | ~600 lines | the buffer is the sink's, not the handle's; there is no `*Writer` to expose it through | WALL-DESIGN |
| `Writer.hashed`, `Hashed`, `Hashing` | ~130 | a hash sink is a custom sink (recipe above) once `std.hash`/`std.crypto` exist | DEPENDS (hash/crypto batches) |
| `Writer.sendFile*`, `Reader.Limited`, `Reader.hashed`, `streamExactPreserve`, `takeStructPointer`/`peekStructPointer`, `takeStruct`, `writeStruct`, `writeSliceSwap`, `fromArrayList`/`toArrayList`, `File.Reader/Writer` | ~500 | need `std.Io.File`, `Limit`, pointer-to-bytes reinterpretation (`@ptrCast` to packed structs in safe code) or `ArrayList(u8)` interop | DEPENDS (fs/Io.File batch) / EFFORT |
| `Reader.readSliceAll/readSliceShort/readVec/appendExact/appendRemaining*` | ~250 | mutable output slices; use `readAllocAll`, `allocRemaining` or `stream` into a `Writer` | WALL-LANGUAGE |
| `{x}` on `f80`/`f128`, all of `f80`/`f128` formatting | ~100 | the compiler has no `f80`/`f128` arithmetic and `compiler_rt` no soft float; `f80`/`f128` values print as `(f80)` and `parseFloat` of them is a compile error | WALL-COMPILER |
| `{f}`-style `Alt`'s generic `Formatter` of old `std.fmt` (`fmtSliceEscapeLower/Upper`, `fmtId`, `fmtDuration`, ...) | ~300 | removed from Zig's `fmt.zig`; `fmtId`/`stringEscape` belong to `std.zig` | OUT-OF-SCOPE |
| `fmt.bufPrintSentinel`, `allocPrintSentinel`, `Parser` struct tests ("parser until", "parser peek", ...) | ~200 | `Parser` does not exist (mutable cursor); the pure scanners are tested through `Placeholder.parse` and every `print` | WALL-LANGUAGE |
| `test "printValue max_depth"` with self-referential structs, `{*}` on `@ptrFromInt` addresses, `{x}` on f80/f128, `std.os.windows.Win32Error`, `[*c]const u8` | ~120 | no `?*Self` mutable cycles, no `@ptrFromInt` in safe test code, no `[*c]`, no windows | WALL-LANGUAGE / OUT-OF-SCOPE |

## Verified limitations met on the way

| Operation | Symptom | Instead |
|---|---|---|
| `@typeInfo(T)` where `T` is `unique S` or `frozen S` and `S` a struct | was a compiler crash (`reached unreachable code` in `Sema.zirTypeInfo`); works now | `testing.isPrintable` still checks `@typeName(T)` for a `unique `/`frozen ` prefix first. Repro below |
| comptime recursion deeper than about 500 calls (`tail return` included: at comptime it nests) | the compiler segfaults (stack overflow in Sema), no diagnostic | comptime scanners are `for` loops; `comptimePrint` recurses on halves. Repro below |
| raw-pointer writes (`@constCast`, `[*]raw`) at comptime | `unable to evaluate comptime expression ... operation is runtime due to this operand` | no `Writer` at comptime, so `comptimePrint` is separate code made of `++`; `std.fmt.hex` and the `mem.array*` builders are runtime-only |
| `"ab" ** 3` (array repetition) | `binary operator '*' has whitespace on one side, but not the other` | write the `++` chain |
| taking `&f` of a generic (`anytype`) function and calling it through a value | `generic function being called must be comptime-known` | give the helper a concrete parameter type, or pass the function itself (not its address) |
| runtime `a ++ b` of arrays | `undefined symbol: memcpy` | avoid, or compare the parts separately |
| a comptime-known aggregate bound with `const` and mutated through `@constCast` | may be placed in read-only memory | create sinks with a call (`Fixed(N).init()`), whose result is stack storage |
| `region(self)` on a function returning a struct that holds no reference | accepted, not enforced | give the struct a reference field: `Writer` has `vtable: &VTable`, so `writer()` is enforced; see "Using it" |
| `u128`/`i128` `*`, `+`, `-`, shifts, comparisons, `@truncate` | work at runtime (division/modulo are not needed: wide printing divides 32-bit limbs) | |
| `@floatFromInt(u64)`, `f64` `/` and `*` | work | |

Repro for the former `@typeInfo` crash (the test passes now):

```gig
const std = @import("std");
const S = struct { a: u32 };
fn make() unique S { return .{ .a = 1 }; }
fn isStruct(x: anytype) bool { return @typeInfo(@TypeOf(x)) == .@"struct"; }
test "x" { const s = make(); try std.testing.expect(isStruct(s)); }
```

Repro for the comptime recursion limit:

```gig
const std = @import("std");
fn depth(n: usize, acc: usize) usize {
    if (n == 0) return acc;
    tail return depth(n - 1, acc + 1);
}
test "x" { @setEvalBranchQuota(10_000_000); try std.testing.expectEqual(@as(usize, 600), comptime depth(600, 0)); }
```

## For the next batches

* Anything that wants text takes `&std.Io.Writer`; anything that wants bytes takes `&std.Io.Reader`; tests build
  them with `Writer.Fixed(N)`/`Reader.Fixed.init(bytes)`. Function parameters can be written as `w: &Writer`.
* `std.debug.print` is the quick way to look at a value while porting; `testing.expectFmt` is the quick way to
  check a text.
* `mem.gig` (another batch) may grow `eql`/`readInt` helpers that make parts of `Reader.gig` shorter; nothing in
  this batch depends on a function that is not in `mem.gig` today except `arrayFromSlice`, `arrayGenerateCtx`,
  `eql`, `startsWith`, `OwnedSlice` and `Allocator`.
* `fmt/float.gig` (40 limbs) and `fmt/parse_float.gig` (128 limbs) each carry a small copy of the same bignum
  primitives (add, subtract, compare, multiply and divide by a small number, shift); `std.math.big` should
  replace both once it exists.

# Port notes: text and encodings

Batch: `unicode`, `leb128`, `base64`, `parse` (the `parse*` functions of `std.fmt` and `std.zig.string_literal`),
`Uri`, `static_string_map`. Run any module's tests with

```sh
gig test --test-filter <module> --zig-lib-dir lib --cache-dir "$(mktemp -d)" lib/std/std.gig
```

(`unicode`, `leb128`, `base64`, `parse`, `Uri`, `static_string_map`; each also has a one-line
`test/gig/stdlib/<module>.gig`). All of them pass, and so does the whole `gig test lib/std/std.gig`.

## How the buffer-writing APIs of Zig became Gig functions

Gig has no mutable slices, so `fn encode(dest: []u8, source: []const u8) []const u8` cannot exist. The text modules
share one private helper, `lib/std/textbuf.gig` (not exported from `std.gig`; it is meant to move into `std.mem`):

| helper | use |
|---|---|
| `arrayWritten(T, N, fill, context, write)` | `N`-element array after an `unsafe` writer ran over it; returns `.{ array, writer_result }`. Public APIs return `.{ array, len }` with the capacity `N` as a `comptime` argument. |
| `ownedWritten(T, allocator, len, fill, context, write)` | the same into a `unique OwnedSlice(T)`. |
| `tableGenerate(T, lo, hi, context, f)` | array of `f(context, i)` built by concatenation: no `unsafe`, works **at compile time** and at run time. Used where Zig builds tables or runs a function at comptime (base64 codecs, `bytesToHex`, `hexToBytes`, `StaticStringMap`). |

Most writers are pure per-element functions (base64 encoding, hex) or a short `unsafe` tail-recursive loop that cannot
fail because a first, safe pass has validated the input and measured the output (UTF-16/UTF-8, percent decoding,
LEB128, string literals). Iterators are values: `nextCodepoint(it)` returns `.{ next_it, ?codepoint }`.

## Ported

| Gig file | Zig original | Covered | Deviations | Tests |
|---|---|---|---|---|
| `lib/std/unicode.gig` | `unicode.zig` | `replacement_character`, UTF-8 length/encode/decode (2,3,4 byte)/validate/count, `Utf8View`/`Utf8Iterator` (value iterators, `peek`), UTF-16 surrogate helpers, `Utf16LeIterator`, `Wtf16LeIterator`, WTF-8 (`wtf8Encode/Decode/ValidateSlice`, `Wtf8View`/`Wtf8Iterator`), UTF-16LE <-> UTF-8 and WTF-16LE <-> WTF-8 as arrays (`utf16LeToUtf8(N, ..)`), `...Alloc`, `...AllocZ` and `...ArrayList` forms, `calcUtf16LeLen`/`calcWtf16LeLen`/`calcWtf8Len`, string-literal conversion at compile time, `wtf8ToUtf8Lossy*`. Extras: `Utf8LossyIterator`, `utf8ReplaceIllFormedAlloc`, `utf16LeToUtf8LossyAlloc` (the writer-free part of `fmtUtf8`/`fmtUtf16Le`). | `utf8Encode(c)` returns `.{ [4]u8, len }`; buffer APIs take `N`; `AllocZ` returns the buffer with its terminator inside (`len + 1`); iterators are values; no SIMD fast paths; errors are explicit sets (not inferred). | all original `test` blocks (comptime and run time) plus tests of the extras |
| `lib/std/leb128.gig` | `leb128.zig`, `Io/Reader.zig` (`takeLeb128`), `Io/Writer.zig` (`writeLeb128`, `writeUleb128`, `writeSleb128`) | `writeUnsignedFixed/SignedFixed/UnsignedExtended`, `readLeb128/readUleb128/readIleb128` from a slice (`.{ value, bytes_used }`), `writeLeb128/Uleb128/Sleb128` returning `.{ array, len }`, `maxLeb128Len` | the readers and writers of `std.Io` do not exist yet, so the functions work on slices; integers up to 128 bits | the original deserialize/serialize tests of Reader and Writer, the fixed-width tests, round trips |
| `lib/std/base64.gig` | `base64.zig` | `Codecs`, `standard`, `standard_no_pad`, `url_safe`, `url_safe_no_pad`, `Base64Encoder` (`calcSize`, `encode`, `encodeAlloc`), `Base64Decoder` (`calcSizeUpperBound`, `calcSizeForSlice`, `decode`, `decodeAlloc`), `Base64DecoderWithIgnore`, all with the original error set and the same error for every input | `encode(N, source)` / `decode(N, source)` return `.{ array, len }` (`decode` gives `NoSpaceLeft` when it does not fit); no 16-byte fast path; the codecs and `encode`/`decode` of the plain decoder work at compile time, the `...WithIgnore` decoder is run-time only | all original tests (run time, and compile time for the plain codecs), plus owned buffers and a custom alphabet |
| `lib/std/parse.gig`, `lib/std/parse/float.gig`, `lib/std/parse/string_literal.gig` | `fmt.zig` (`parseInt`, `parseIntWithGenericCharacter`, `parseUnsigned`, `parseIntSizeSuffix`, `ParseIntError`, `charToDigit`, `digitToChar`, `bytesToHex`, `hexToBytes`), `fmt/parse_float*.zig`, `zig/string_literal.zig` (`parseCharLiteral`, `parseEscapeSequence`, `parseAlloc`) | integers of any width up to 128 bits and any `Character` type; `parseFloat` for `f16`, `f32`, `f64`: decimal (exact fast path, exact "simple decimal conversion" for everything else, ties to even), hexadecimal, `inf`/`infinity`/`nan`, the underscore rules | `digitToChar`/`bytesToHex` take `upper: bool` instead of `fmt.Case`; `hexToBytes(N, input)` returns `.{ array, len }`; `parseEscapeSequence` returns the new offset; `parseFloat` limits below; there is no `parseIntSizeless` in Zig: the function is `parseIntSizeSuffix` | original `parseInt`, `parseUnsigned`, `parseIntSizeSuffix`, `parseFloat` (for f16/f32/f64), special values, hex, `parseCharLiteral`, `parseAlloc`, `bytesToHex`, `hexToBytes` blocks, plus ties, denormals, overflow to infinity and 80-digit inputs checked against known bit patterns |
| `lib/std/Uri.gig` | `Uri.zig` | `Uri`, `Component` (`isEmpty`, `toRaw`, `toRawAlloc`, `escapedAlloc`/`userAlloc`/`passwordAlloc`/`hostAlloc`/`pathAlloc`/`queryAlloc`/`fragmentAlloc`, `percentEncode`, `percentEncodeAlloc`), `percentDecode`, `percentDecodeAlloc`, `parse`, `parseAfterScheme`, `ParseError`, `Format.Flags`, `toOwnedString`, `resolve` (RFC 3986 section 5, with dot-segment removal and path merging) | `format`/`fmt`/`writeToStream`/`Component.format*` are replaced by `toOwnedString` and `*Alloc`; `resolveInPlace` is `resolve(allocator, base, new)` returning the resolved URI as text in an owned buffer; `Component.@"raw"` (`raw` is a Gig keyword); the host length limit is `Uri.host_name_max_len` (254, `std.Io.net.HostName.max_len`) | all original parse tests, percent encoding/decoding, `format`, malformed input, plus the RFC 3986 section 5.4 normal and abnormal examples |
| `lib/std/static_string_map.gig` | `static_string_map.zig` | `StaticStringMap`, `StaticStringMapWithEql`, `defaultEql`, `eqlAsciiIgnoreCase`, `initComptime` (arrays, slices and tuples), `initEnum`, `init`/`deinit` (as `Owned`), `get`, `has`, `getIndex`, `getLongestPrefix`, `getLongestPrefixIndex`, `keys`, `values` | sorted by rank instead of sorting in place; `init` returns an `Owned` map (a `unique` value; `view()` is the plain map); `eql` is passed as `&fn`; a runtime map of keys only has no `values()` | all original tests |

## Not ported

| Module or function | Original size | Reason | Kind |
|---|---|---|---|
| `unicode.fmtUtf8`, `fmtUtf16Le` | 60 lines | print to a `std.Io.Writer`; the replacement logic is available without a writer (`Utf8LossyIterator`, `utf8ReplaceIllFormedAlloc`, `utf16LeToUtf8LossyAlloc`) | DEPENDS (fmt/Io writer batch) |
| `unicode`: vectorized fast paths (`std.simd`) | 80 lines | only speed; no `@Vector` reductions needed for correctness | EFFORT |
| `base64.Base64Encoder.encodeWriter` | 8 lines | takes a `std.Io.Writer` | DEPENDS (fmt/Io writer batch) |
| `Uri.format`, `writeToStream`, `fmt`, `Format.default`, `Component.formatRaw/formatEscaped/formatUser/formatPassword/formatHost/formatPath/formatQuery/formatFragment`, `Component.percentEncode(writer, ..)` | 120 lines | write to a `std.Io.Writer` (see `toOwnedString`, `*Alloc`, `percentEncode(N, ..)` for the equivalents) | DEPENDS (fmt/Io writer batch) |
| `Uri.percentDecodeBackwards`, `percentDecodeInPlace` | 30 lines | rewrite a caller's buffer (`percentDecode*` return the result) | WALL-LANGUAGE (mutable slices) |
| `Uri.Component.toRawMaybeAlloc` | 10 lines | returns the input slice when nothing is escaped, allocating through an arena: `toRawAlloc` always allocates | WALL-DESIGN (arena allocators) |
| `parse.parseFloat` for `f80`, `f128` | 400 lines (convert_*, decimal.zig) | needs `f128`/`f80` arithmetic and comparison (`undefined symbol: __multf3`, ...) | WALL-COMPILER (compiler_rt `float.gig`) |
| `parse_float` Eisel-Lemire | 350 lines with a 650-entry table | an optimization only: the exact slow path handles every input it would | EFFORT |
| `string_literal.parseWrite`, `Error.fmt` | 70 lines | write to a `std.Io.Writer`; `parseAlloc` is ported | DEPENDS (fmt/Io writer batch) |
| `leb128`: streaming reads (`Reader.takeLeb128` on a refilling reader) | - | `std.Io.Reader` does not exist; the slice readers cover the algorithm | DEPENDS (Io reader batch) |
| `unicode` etc.: `std.array_list.Managed` forms | - | ported as `unique ArrayList` in and out (`utf8ToUtf16LeArrayList`, ...) | (done, deviation) |

## Things that do not work (verified), with repros

| Operation | Symptom | Instead |
|---|---|---|
| `allocator.alloc(void, 3, {})` (an `OwnedSlice(void)`) | **compiler crash**: `Generating function 'mem.Allocator.fillLoop__func_N'`, `panic: store: (none)` in `x86_64/CodeGen.zig`. Repro: `test "x" { const s = try std.testing.allocator.alloc(void, 3, {}); std.testing.allocator.free(void, move s); }` | `static_string_map` stores no values for a map of keys only that is built at run time (`ValueStore`). WALL-COMPILER |
| `unsafe` raw-pointer code at compile time (`comptime std.mem.arrayGenerate(u16, 4, &gen)`) | `unable to evaluate comptime expression ... operation is runtime due to this operand` | build the array by concatenation: `textbuf.tableGenerate` (`[1]T{f(i)} ++ rest`, recursion by halving), which also runs at run time. A comptime-capable `mem.arrayGenerate` should use the same trick. WALL-LANGUAGE |
| `comptime { ... return x; }` in a function that is called at run time | `function called at runtime cannot return value at comptime` (Zig's code uses `inline fn`) | `return comptime blk: { ... break :blk x; };` |
| `comptime kvs_list.len == 0` when `kvs_list` is a run-time slice | `unable to evaluate comptime expression` | `@TypeOf(kvs_list) == @TypeOf(.{})` for the empty tuple, then a run-time length test |
| calling a method that takes `&Self` on a `const` of a comptime-only type (`StaticStringMap(type)`) | `unable to resolve comptime value ... types are not available at runtime` (Zig infers `comptime`) | `const map = comptime ...init...;` and `comptime map.get("a").?.foo` |
| `tail return other_function(...)` | `unable to perform tail call: compiler backend 'stage2_x86_64' does not support tail calls` (already in the guide) | plain `return`, or make the loop one function |
| `raw` as a name (`union { raw: []u8 }`, `fn f(raw: []u8)`, `.raw`) | `expected type expression, found 'raw'` | `@"raw"` for the field, another name for variables |
| `test` blocks in a file that a module only imports (`parse/float.gig` from `parse.gig`) | they are never run, and not reported | add `test { testing.refAllDecls(@This()); }` to the importing file, with the imported file as a `pub const` (done in `parse.gig`) |
| `testing.expectEqual(5, f())` with a `comptime_int` expected value | the actual value does not coerce to `comptime_int` | `@as(T, 5)` (the ported tests use a helper) |

Not a bug but worth knowing: `if (cond) tail return f(x);` parses; a `unique` value passed by value to an `anytype`
function is moved (pass `&value`); `return move x` ends a `unique` local; error paths that hold `unique` buffers free them explicitly with
`catch |err| { allocator.free(T, move buf); return err; }` (done everywhere here; whether the compiler would
insist on it was not tested).

## Requests for the owners of shared files

* `std.mem`: adopt `arrayWritten`, `ownedWritten` and `tableGenerate` from `lib/std/textbuf.gig` (then delete the file);
  a comptime-capable `arrayGenerate`; `indexOfScalarPos`, `lastIndexOfScalar`, `indexOfAny`, `startsWith` on
  `anytype` slices (the Uri module has private versions); `readInt`/`writeInt`/`nativeToLittle`/`byteSwap` helpers
  (unicode has a private `leToNative`).
* `std.math`: `inf`, `nan`, `isNan`, `isInf`, `floatMax`, `floatMin`, `floatTrueMin`, `cast`, `powi`, `IntFittingRange`
  (`parse` has private versions of the first three and of `cast`).
* `std.testing`: `expectEqual` accepting an `actual` that coerces to `@TypeOf(expected)` for `comptime_int` expected
  values (what Zig's current `expectEqual` does), and `expectFmt` once the writer exists.

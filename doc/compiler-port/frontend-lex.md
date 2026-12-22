# Port notes: frontend lexer, literals, primitives, and builtins (`primitives`, `BuiltinFn`, `number_literal`, `string_literal`, `tokenizer`)

Batch `frontend-lex`. Conventions follow [`../compiler-porting.md`](../compiler-porting.md) and [`../zig-to-gig.md`](../zig-to-gig.md).
Every module in this batch is 100% safe Gig (`0` `unsafe` blocks across all 5 files) and carries inline unit tests verified with leak-checking `std.testing.allocator`:

```sh
GIG=./zig-out/bin/gig0
for f in primitives BuiltinFn number_literal string_literal tokenizer; do
    $GIG fmt --check src/frontend/$f.gig
    $GIG test -Werror --zig-lib-dir lib --cache-dir "$(mktemp -d)" src/frontend/$f.gig
done
```

## Ported

| Gig file | Zig original | Covered | Deviations from Zig | Tests |
|---|---|---|---|---|
| `src/frontend/primitives.gig` | `src/frontend/primitives.zig` (64 lines) | `names` (`std.StaticStringMap(void)`), `isPrimitive` | `name: []u8` instead of `[]const u8`; 1-tuple `.{"anyerror"}` entries in `StaticStringMap(void).initComptime` | Zig's `isPrimitive` tests plus all 29 static primitive names, `u0`/`i0`/leading-zero widths, and negative cases |
| `src/frontend/BuiltinFn.gig` | `src/frontend/BuiltinFn.zig` (1,077 lines) | File-root `BuiltinFn` struct, `Tag` (all 129 tags), `EvalToError`, `list` (`std.StaticStringMap(BuiltinFn)`), `fromName` | `list` initialized with `[_]([]u8, BuiltinFn)` tuples; added `pub fn fromName(name: []u8) ?BuiltinFn` convenience lookup alongside `list.get` | Completeness check (`list.keys().len == 129`), round-trip of every `@` builtin, Gig builtins (`@backingInt`, `@fromBackingInt`), type reifiers (`@FieldType`, `@Tuple`, `@Pointer`, `@Fn`, `@Struct`, `@Union`, `@Enum`), `eval_to_error` / `allows_lvalue` / `illegal_outside_function` / variadic metadata, and negative lookups |
| `src/frontend/number_literal.gig` | `src/frontend/number_literal.zig` (208 lines) | `ParseError`, `Base`, `FloatBase`, `Result`, `InvalidDigit`, `Error`, `parseNumberLiteral` | `bytes: []u8`; `Error.invalid_digit` payload named `InvalidDigit`; float grammar validation check calls `std.fmt.parseFloat(f64, bytes)` (`f128` not yet supported in `std.fmt.parseFloat`) over a deterministic PRNG corpus instead of `std.testing.fuzz` | Original `parseNumberLiteral` tests, `int` / `big_int` / `float` across all bases (`u64` max & overflow), all 17 `Error` tags, and 2,000-iteration deterministic float-grammar consistency check |
| `src/frontend/string_literal.gig` | `src/frontend/string_literal.zig` (389 lines) | `ParseError`, `ParsedCharLiteral`, `Result`, `Error` (`fmt`, `offset`), `FormatMessage` / `FormatError` (`format` for `{f}`), `parseCharLiteral`, `parseEscapeSequence`, `parseWrite`, `parseAppend`, `parseAlloc` | Slices are `[]u8` and writers are `&Writer`; `parseEscapeSequence(slice, offset)` returns `(ParsedCharLiteral, usize)` by value; added `parseAppend(bytes: unique ArrayList(u8), raw_string: []u8) region(bytes) Allocator.Error!(unique ArrayList(u8), Result)` preserving accumulated buffers on syntax errors; `parseAlloc` returns `unique OwnedSlice(u8)`; `FormatMessage` / `FormatError` implements `format(self, writer: &Writer)` directly for `{f}` instead of `std.fmt.Alt`; guards truncated multi-byte UTF-8 in `parseCharLiteral` | Original `parseCharLiteral` and `parseAlloc` tests plus truncated UTF-8, `parseWrite` (`Writer.Fixed` success and overflow `WriteFailed`), `parseAppend` (prefix preservation, `region(bytes)` with short-lived slice, non-leaking syntax failure), and all 10 `Error.fmt` `{f}` messages |
| `src/frontend/tokenizer.gig` | `src/frontend/tokenizer.zig` (1,769 lines) | `Token`, `Token.Loc`, `Token.keywords` (all 53 Gig/Zig keywords), `Token.getKeyword`, `Token.Tag` (all 125 tags, `lexeme`, `symbol`), `Tokenizer` (`init`, `next`, `nextToken`, `dump`) | `buffer: [:0]u8`; `Tokenizer.next(self: Tokenizer) (Tokenizer, Token)` (aliased as `nextToken`) advances and returns the copyable cursor by value with zero `unsafe` and zero `undefined`; `dump` takes `&Tokenizer` and `&Token`; fuzz-property check uses a deterministic weighted PRNG instead of `std.testing.fuzz` | All 34 `testTokenize` test blocks from `tokenizer.zig`, a dedicated test for all 12 Gig safety/ownership/concurrency keywords and `lexeme`/`symbol` coverage of all 125 `Token.Tag` variants, plus 1,000-iteration property test verifying location invariants, NUL/control-byte rejection, and EOF termination |

## Deviations

1. **Read-only slices and shared references (`[]u8`, `[:0]u8`, `&T`, `&Writer`):**
   Every `[]const u8` / `[:0]const u8` parameter and return type becomes `[]u8` / `[:0]u8`, and `*Writer` / `*const T` becomes `&Writer` / `&T`.
2. **Value-returning state machines and cursors (`Tokenizer.next`, `parseEscapeSequence`):**
   * `Tokenizer` holds only `{ buffer: [:0]u8, index: usize }`, so `pub fn next(self: Tokenizer) (Tokenizer, Token)` (also aliased as `nextToken`) consumes and returns the updated `Tokenizer` by value (`tokenizer, const token = tokenizer.next();`), eliminating `*Tokenizer` and `undefined` initialization without any `unsafe`.
   * `string_literal.parseEscapeSequence(slice: []u8, offset: usize) (ParsedCharLiteral, usize)` returns the parsed result and updated byte offset by value, matching `lib/std/parse/string_literal.gig`.
3. **Owned buffer accumulation (`string_literal.parseAppend` & `parseAlloc`):**
   * Zig's `AstGen` and `ZonGen` wrap `&ArrayList(u8)` in `Writer.Allocating.fromArrayList` and call `parseWrite`. Because Gig's `ArrayList(u8)` is `unique`, `string_literal.gig` provides `parseAppend(bytes: unique ArrayList(u8), raw_string: []u8) region(bytes) Allocator.Error!(unique ArrayList(u8), Result)`. On syntax failure it returns `(move list, .{ .failure = err })` so callers retain their string table without leaking; only `error.OutOfMemory` unwinds.
   * The `region(bytes)` annotation decouples the returned `ArrayList`'s allocator vtable borrow from `raw_string`, allowing callers to pass short-lived local slices.
   * `parseAlloc` returns `ParseError!unique OwnedSlice(u8)` instead of raw `[]u8`.
4. **Direct `{f}` formatting (`FormatMessage` / `FormatError`):**
   Gig's `std.Io.Writer` dispatches `{f}` directly to `value.format(w: &Writer) Writer.Error!void` (`std.fmt.Alt` is absent). `Error.fmt(raw_string)` returns `FormatMessage` (aliased as `FormatError`) with `pub fn format(self: FormatMessage, writer: &Writer) Writer.Error!void`.
5. **Deterministic property tests in place of `std.testing.fuzz`:**
   `lib/std/testing.gig` does not implement `fuzz` or `Smith` (`DEPENDS`). Both `number_literal.gig` (`checkFloat`) and `tokenizer.gig` (`checkPropertiesUpheld`) run deterministic xorshift PRNG loops reproducing the original byte-distribution weights.

## Not ported

| Module or function | Size of original | Reason | Category |
|---|---|---|---|
| `std.testing.fuzz` / `std.testing.Smith` wrappers in `number_literal` and `tokenizer` | 25 lines | `lib/std/testing.gig` has no fuzzer runner yet; replaced by deterministic PRNG loops exercising the identical `checkFloat` and `checkPropertiesUpheld` predicates | DEPENDS (`testing`) |

## Findings

1. **Slicing a field of an `.interior_mutable` struct outside its defining module requires `unsafe`, whereas an accessor method on `&Self` does not:**
   `std.Io.Writer.Fixed(N)` is declared `struct(.unsafe_init, .interior_mutable)`. Indexing `fx.buf[0..fx.end]` directly in a caller fails with `borrowing a non-interior-mutable field of an interior-mutable type as a shared reference requires an 'unsafe' block or 'unsafe fn'`; calling `fx.buffered()` works cleanly in safe code.
   ```gig
   const std = @import("std");
   test "Fixed.buffered vs direct buf slice" {
       const fx = std.Io.Writer.Fixed(16).init();
       const w = fx.writer();
       try w.writeAll("hi");
       try std.testing.expectEqualStrings("hi", fx.buffered());
   }
   ```
2. **Zero-payload `union(enum)` field access (`UnionType.tag`) yields the backing enum tag, not a union value:**
   Writing `Error.empty_char_literal.fmt("''")` fails because `Error.empty_char_literal` has type `@typeInfo(Error).@"union".tag_type.?`. Construct the union value explicitly with `Error{ .empty_char_literal = {} }` (or coerce to `Error` via a typed binding) before calling union methods.
   ```gig
   const std = @import("std");
   const U = union(enum) { a: usize, b };
   fn isB(u: U) bool {
       return u == .b;
   }
   test "zero-payload union construction" {
       try std.testing.expect(isB(U{ .b = {} }));
   }
   ```
3. **`std.lang.Type.Enum` exposes `.field_names` rather than `.fields`:**
   In Gig 0.2 (`lib/std/lang.gig`), `@typeInfo(E).@"enum"` provides `field_names: [][:0]u8` and `values` rather than Zig's `fields` struct slice. Enum cardinality and compile-time iteration use `@typeInfo(E).@"enum".field_names`.
4. **`std.fmt.parseFloat` currently supports `f16`, `f32`, and `f64` (`f128` is unimplemented):**
   `lib/std/fmt/parse_float.gig` emits `@compileError("parseFloat of f128 is not supported yet")`. Because float literal grammar (`ParseFloatError = error{InvalidCharacter}`) is identical across IEEE widths (overflow rounds to `inf`), `number_literal.gig`'s `checkFloat` validates `.float` tokens against `std.fmt.parseFloat(f64, bytes)`.
5. **Taking `&Writer.failing` via a `const` local materializes a `!Sync` static constant (`WALL-DESIGN`):**
   `std.Io.Writer` contains `ctx: ?*raw anyopaque` and `_unsync: [0]*raw u8`. Because `Writer.failing` is comptime-known, `const fail_w = Writer.failing; _ = &fail_w;` promotes `fail_w` to a static constant and fails with `declaring a global constant that contains a raw pointer (not thread-safe / 'Sync') requires an 'unsafe' block or 'unsafe fn'`. Runtime sinks (`const tiny = Writer.Fixed(2).init(); const w = tiny.writer();`) live on the stack and borrow cleanly with `&w`.
6. **Labeled `switch` state machines and runtime sentinel slicing work in 100% safe Gig:**
   `Tokenizer.next`'s 44-state `state: switch (State.start)` with `continue :state .tag` and runtime sentinel-terminated slice construction `source_buf[0..len :0]` (after `source_buf[len] = 0`) compile and pass with `-Werror` and zero `unsafe`.

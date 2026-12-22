# Port notes: ZON lowering, diagnostic bundle conversion, and ZOIR text printer (`ZonGen`, `print_zoir`)

Batch `zon`: `src/frontend/ZonGen.gig` and `src/print_zoir.gig` (building on `src/frontend/Zoir.gig`, `src/frontend/Ast.gig`, `src/frontend/number_literal.gig`, `src/frontend/string_literal.gig`, `src/frontend/primitives.gig`, and `src/support.gig`). Conventions follow [`../compiler-porting.md`](../compiler-porting.md) and [`../zig-to-gig.md`](../zig-to-gig.md).

Both modules in this batch are **100% safe Gig (`0` `unsafe` blocks)** and are verified with `-Werror` and leak-checking `std.testing.allocator`:

```sh
GIG=./zig-out/bin/gig0
$GIG fmt --check src/frontend/ZonGen.gig src/print_zoir.gig
$GIG test -Werror --zig-lib-dir lib --cache-dir "$(mktemp -d)" src/print_zoir.gig
```

## Ported

| Gig file | Zig original | Covered | Deviations from Zig | Tests |
|---|---|---|---|---|
| `src/frontend/ZonGen.gig` | `src/frontend/ZonGen.zig` (934 lines) + `src/frontend.zig` `addZoirErrorMessages` (72 lines) | `Options` (`parse_str_lits`), `generate`, `addZoirErrorMessages`, `strLitSizeHint`, `parseStrLit`, all 181 `Ast.Node.Tag` cases in `expr`, positive/negative `i32` small ints & `big_int` arbitrary-precision literals (decimal/hex/octal/binary), exact IEEE-754 `f128` decimal & hex float parsing + lossless `f32` `float_literal_small` fast-path + 4x`u32` `float_literal` storage, `char_literal`, `enum_literal`, `@"..."` identifiers, `string_literal` & `multiline_string_literal` (with `StringTable` deduplication and embedded-NUL slice storage), `.{}` `empty_literal`, tuple/array literals, struct literals (duplicate field detection + note on later field), number/string/AST error lowering | Consume-and-return `unique ZonGen` without embedding `tree: &Ast`; struct-of-arrays `NodeList` (`tags`, `datas`, `ast_nodes`) matching `Zoir.gig`; `StringTable` replaces `ArrayList(u8)` + `StringIndexAdapter`; `HashMap(Zoir.NullTerminatedString, Ast.TokenIndex)` replaces `BufferFirstAllocator` + `AutoHashMapUnmanaged`; self-contained exact `parseFloatF128Bits` + `tryLosslessF32FromF128Bits` since `std.fmt.parseFloat` supports up to `f64`; `addZoirErrorMessages` handles both `zoir.compile_errors` + `error_notes` and raw unlowered `tree.errors` | Exercised via `std.testing.refAllDecls(ZonGen)` and 6 test suites in `src/print_zoir.gig` covering primitives, multi-base small/big ints, `f32`/`f128` floats + 64-case bit-exact print/parse round-trips, strings/enums/chars/`parse_str_lits = false`, nested structs/arrays, duplicate fields, disallowed AST constructs, and `ErrorBundle` rendering |
| `src/print_zoir.gig` | `src/print_zoir.zig` (118 lines) + `src/frontend.zig` `FormatId` (`fmtId`, `fmtIdP`, `fmtIdPU`) | `Error`, `renderToWriter(zoir: &Zoir, tree: &Ast, gpa: Allocator, w: &Writer)`, `FormatId` (`Flags`, `format`), `fmtId`, `fmtIdP`, `fmtIdPU`, byte-size header (`# Nodes`, `# Extra Data Items`, `# BigInt Limbs`, `# String Table Bytes`, `# Total ZON Bytes`), recursive indented rendering of all 14 `Zoir.Node` variants, Burger-Dybvig shortest round-trip decimal formatting for `f128` | Accepts `(zoir: &Zoir, tree: &Ast, gpa: Allocator, w: &Writer)` and frees temporary `big_int.Const.toStringAlloc` slices so leak-checking allocators succeed; implements 128-bit Burger-Dybvig decimal formatting (`writeFloatF128Decimal`) since `std.Io.Writer.printFloat` currently prints `(f128)` for `f128` | 6 test suites + `refAllDecls` in `src/print_zoir.gig` (including `WriteFailed` propagation without leaks and a self-contained ZON test `Ast` builder independent of `Parse.gig`) |

## Deviations

1. **Struct-of-arrays `Zoir` generation & decoupled `&Ast` borrows:**
   * `ZonGen` accumulates nodes in `NodeList` (`tags`, `datas`, `ast_nodes`) and hands the packed `OwnedSlice`s directly to `unique Zoir` (with `errdefer` cleanup on every converted slice so partial `toOwnedSlice` OOMs cannot leak).
   * `tree: &Ast` is passed as an explicit borrowed parameter to `ZonGen` methods, and every method accepting borrowed slices (`&Ast`, `[]u8`, `[]Zoir.CompileError.Note`) carries `region(zg_in)` so `ZonGen`'s `Allocator` handle never couples to short-lived caller borrows.
   * `ZonGen` and `NodeList` intentionally omit `pub fn deinit`: all owned fields (`ArrayList`, `StringTable`) run their automatic destructors on `OutOfMemory` unwinds while still allowing individual fields to be moved into the returned `Zoir`.
2. **`StringTable` and `HashMap` in place of `StringIndexAdapter` and `BufferFirstAllocator`:**
   * Non-NUL strings and `@"..."` identifiers are deduplicated through `support.StringTable.put`, while string literals containing embedded NUL bytes (and diagnostic messages containing NUL bytes) use `StringTable.appendRawZ`.
   * Duplicate struct field detection uses `std.HashMap(Zoir.NullTerminatedString, Ast.TokenIndex).fetchPut`, preserving upstream's exact behavior of reporting the first duplicate pair (`error: duplicate struct field name` at the earlier token + `note: duplicate name here` at the duplicate token).
3. **Exact `f128` float literal parsing (`ZonGen.gig`) and Burger-Dybvig decimal printing (`print_zoir.gig`):**
   * `lib/std/fmt/parse_float.gig` and `lib/std/fmt/float.gig` currently support `f16`/`f32`/`f64` only (`parseFloat(f128, ...)` is a `@compileError`, and `Writer.print("{d}", .{x})` prints `(f128)`).
   * `ZonGen.gig` implements `parseFloatF128Bits` (arbitrary-precision `u32`-limb decimal/hex significand scaling with `f128_max_digits = 11700` and round-to-nearest-even `roundToBits128` down to subnormal `2^-16494`) plus bit-exact `tryLosslessF32FromF128Bits` (covering `±0.0`, `±inf`, normal `f32`, and subnormal `f32` down to `0x1p-149`).
   * `print_zoir.gig` implements `writeFloatF128Decimal` (113-bit Burger-Dybvig shortest round-trip decimal extraction into `u128` mantissa digits + streaming decimal layout via `Writer`), verified by a 64-case pseudo-random 128-bit print-then-parse round-trip test.
4. **Unified ZON `ErrorBundle.Wip` population (`ZonGen.addZoirErrorMessages`):**
   * `addZoirErrorMessages(eb: unique ErrorBundle.Wip, zoir: &Zoir, tree: &Ast, src_path: []u8) region(eb) Allocator.Error!unique ErrorBundle.Wip` converts `zoir.compile_errors` and `zoir.error_notes` (including AST parse errors lowered by `ZonGen.generate` via `tree.renderError`), and also falls back to rendering `tree.errors` directly when given an unlowered `Ast` with parse errors.
   * Note slots are populated through `ErrorBundle.Wip.addRootErrorMessage` (which already reserves `em.notes_len` slots and returns `notes_start`) + `wip.setNote(...)`.

## Findings

1. **Fallible `try` expressions inside a composite struct literal after already-constructed `unique` fields fail borrow checking on the error-unwind drop path:**
   Constructing `var zg: unique ZonGen = .{ .gpa = gpa, .nodes = NodeList.init(gpa), ..., .strings = try StringTable.init(gpa) };` fails at `.nodes = NodeList.init(gpa)` with `error: cannot drop unique value while a shared borrow is still active` because `NodeList.init(gpa)` captures `gpa`'s `&Allocator.VTable` borrow region while the subsequent `try StringTable.init(gpa)` introduces a partial-initialization unwind drop edge. Binding fallible `try` results to locals *before* assembling the composite struct literal compiles cleanly:
   ```gig
   const std = @import("std");
   const S = struct {
       a: unique std.ArrayList(u8),
       b: unique std.ArrayList(u8),
   };
   fn make(gpa: std.mem.Allocator) !unique S {
       const b = try std.ArrayList(u8).initCapacity(gpa, 4);
       return .{
           .a = std.ArrayList(u8).init(gpa),
           .b = move b,
       };
   }
   test "pre-bind fallible unique fields before struct literal" {
       const s = try make(std.testing.allocator);
       try std.testing.expectEqual(@as(usize, 0), s.a.len + s.b.len);
   }
   ```
2. **Returning `fnCall(..., local_unique.borrowView())` directly when `local_unique` has an automatic `deinit` conflicts with scope-exit drop:**
   Writing `return zg.setBigIntLiteralNode(dest_node, src_node, owned_big.toConst());` (where `owned_big: unique big_int.Owned` has `pub fn deinit`) keeps the temporary `Const` borrow of `owned_big` live across the `return` statement's implicit drop of `owned_big`. Completing the call into `zg = try zg.setBigIntLiteralNode(...); owned_big.deinit(); return move zg;` ends the borrow before `owned_big` is destroyed.
3. **`std.Io.Writer` and `std.fmt` lack `f128` formatting and `u128 / 10` runtime division (`WALL-STDLIB` / `WALL-COMPILER`):**
   `std.Io.Writer.printFloat` prints `(f128)` for `f128` operands, and `std.fmt.parseFloat(f128, ...)` is a `@compileError`. Implementing `parseFloatF128Bits` in `ZonGen.gig` and Burger-Dybvig `writeFloatF128Decimal` (using 4x32-bit `divRem10U128` over `u64` arithmetic so `__udivti3` is never needed) provides full IEEE-754 binary128 support in 100% safe Gig.
4. **`support.ErrorBundle.Wip.addRootErrorMessage` reserves note slots internally (unlike Stage-0 `std.zig.ErrorBundle.Wip`):**
   In Stage-0 Zig, callers invoke `try eb.addRootErrorMessage(...)` followed by `const notes_start = try eb.reserveNotes(note_count)`. In `src/support/ErrorBundle.gig`, `addRootErrorMessage` already calls `reserveNotes(em.notes_len)` when `em.notes_len > 0` and returns `(unique Wip, notes_start)`. Calling `reserveNotes` a second time would double-allocate note words and leave the root message's note slots zeroed.

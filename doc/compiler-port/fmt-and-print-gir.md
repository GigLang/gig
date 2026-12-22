# Batch Port Notes — `src/print_gir.gig` and `src/fmt.gig`

## Ported

| Stage-0 Zig source | Pure-Gig 0.2 target | Lines | Notes |
| --- | --- | ---: | --- |
| `src/print_gir.zig` | `src/print_gir.gig` | ~3,715 | Full pure-Gig GIR debug text printer (`renderAsText`, `renderInstruction`, `renderSingleInstruction`, `renderInstructionContext`, `FormatId` / `fmtId` / `fmtIdP` / `fmtIdPU`), covering all `Gir.Inst.Tag` and `Gir.Inst.Extended` opcodes (including all 30 `gig_*` ownership, region, scope, place, and fold opcodes), container declarations (`struct_decl`, `union_decl`, `enum_decl`, `opaque_decl`, `tuple_decl`, `error_set_decl`), `declaration`, `func` / `func_inferred` / `func_fancy`, `switch_block*`, inline `asm` / `asm_expr`, source-location spans, and `Imports:`, with zero `unsafe` blocks and unit tests |
| `src/fmt.zig` | `src/fmt.gig` | ~1,102 | Full pure-Gig source formatter API and CLI (`formatSourceAlloc`, `formatSourceWithPathAlloc`, `run`, `runWithStdin`), supporting `.gig` and `.zon` formatting, `.zig` rejection, recursive directory walking (`std.fs.Dir`), `-h`/`--help`, `--color [auto\|off\|on]`, `--stdin`, `--check`, `--ast-check`, `--exclude`, `--zon`, and `--complexity`, structured `ErrorBundle` diagnostics, and sibling-tempfile atomic replacement, with zero `unsafe` blocks and unit tests |

## Deviations

1. **Zero `unsafe` blocks (`src/print_gir.gig`, `src/fmt.gig`)**:
   - `src/print_gir.zig` decoded `int_big` limbs via `@ptrCast(@alignCast(...))` over `gir.string_bytes` (`u8`-aligned byte buffer). `src/print_gir.gig` decodes little-endian `big_int.Limb` words into a heap-allocated `OwnedSlice(big_int.Limb)` via safe byte shifts before calling `big_int.Const.toStringAlloc`, avoiding unaligned pointer casts and freeing temporaries cleanly on `error.WriteFailed`.
   - `src/print_gir.zig` mutated fields on a single `Writer` struct (`indent`, `parent_decl_node`, `line_col_cursor`, `stream`). `src/print_gir.gig` splits immutable `Context` (`gpa`, `tree`, `code`, `stream`, recursion flags) from copyable `State` (`indent`, `parent_decl_node`, `line_col_cursor`), threading `State` by value with zero aliasing or `unsafe` casts.
2. **Pure-integer IEEE-754 `f128` -> `f64` conversion (`src/print_gir.gig`)**:
   - In `gig0`'s C backend, `@as(f64, @floatCast(f128_val))` emits a call to `__trunctfdf2`, which is not linked by default when building standalone test binaries without `compiler_rt`. `f128ToF64` implements exact IEEE-754 binary128 -> binary64 round-to-nearest-even conversion (including NaN, ±Inf, normals, subnormals, carry-into-normal, and underflow) in pure `u128`/`u64` integer arithmetic.
3. **Callable `fmt.run` and in-memory `fmt.formatSourceAlloc` (`src/fmt.gig`)**:
   - `src/fmt.zig` coupled CLI argument parsing to `std.process.exit`, global stdio fds, and `std.zig.SimpleComptimeReason`/`Ast.renderError` helpers in `std.zig`. `src/fmt.gig` imports `frontend/Ast.gig`, `frontend/Parse.gig`, `frontend/Ast/Render.gig`, `frontend/ZonGen.gig`, and `support.gig` directly (never `src/frontend.gig`), exposes `formatSourceAlloc(gpa, source, mode)` returning `FormatSourceResult{ .formatted, .errors }`, and exposes `run(gpa, args, stdout, stderr) !u8` returning exit code `0`, `1`, or `2` (plus `runWithStdin` for hermetic `--stdin` unit testing).
4. **Value-preserved `FileOutcome` state threading & atomic sibling write (`src/fmt.gig`)**:
   - Instead of `std.Io.Dir.writeFileAtomic` (not part of Gig's minimal `std.fs`), `writeFileAtomicInDir` writes to an exclusive sibling `.gig-fmt-<pid>-<seq>-<basename>` file in the target directory, preserves file mode bits (`stat.mode & 0o7777`), and atomically renames over `sub_path` (falling back to direct `writeFile` for symbolic links or read-only parent directories).
   - `fmtPathFile` returns `StepError!(unique FmtState, FileOutcome)` rather than throwing recoverable filesystem errors, ensuring `unique FmtState` (including the `seen` inode `AutoHashMap`) is never dropped when probing a directory path (`FileOutcome.is_dir`) or reporting a per-file I/O error (`FileOutcome.fs_err`).
5. **Removed dead unreferenced Stage-0 helpers (`src/print_gir.zig`)**:
   - Omitted three unreferenced private methods from `src/print_gir.zig` (`writeFromBackingInt`, `writeArrayInitSent`, `writeInstNode`) so `src/print_gir.gig` compiles cleanly under `-Werror`.

## Findings

1. **Bug fixed from `src/print_gir.zig`: `LineColCursor` end-of-line `source_line` slice**:
   - In `src/print_gir.zig`, `findLineColumn` computed `line_end = std.mem.indexOfScalarPos(u8, source[1..], self.line_col_cursor.off, '\n')`. Shifting `source` by `1` caused `self.line_col_cursor.off` to index one byte ahead, and when `want_offset` landed directly on a `'\n'` byte (`source[cur.off] == '\n'`), scanning `source[1..]` skipped that newline and merged the next line into `source_line`. `LineColCursor.find` in `src/print_gir.gig` scans `source[cur.off..]` directly (`while (line_end < source.len and source[line_end] != '\n') line_end += 1;`), matching `support.source.findLineColumn` identically across forward, end-of-line, and backward seeks.
2. **Gig `std.fs.Dir.statFile` handles directories without `error.IsDir`**:
   - Unlike Zig's `statFile` (whose error set includes `error.IsDir` from Windows handle semantics), Gig's `lib/std/fs/Dir.gig` `statFile` calls `statat` directly and returns directory metadata (including `.inode` and `.kind = .directory`) without `error.IsDir` in its error set. `--exclude <dir>` in `src/fmt.gig` therefore records directory inodes in a single `statFile` call.
3. **Consuming `must_consume` handles (`fs.File`) cleanly across fallible cleanup**:
   - Because `std.fs.File` is `must_consume` and `tmp_file.close()` consumes `tmp_file` by value, conditional `if (!closed) tmp_file.close()` inside `errdefer` triggers a partial-move diagnostic. Placing `errdefer dir.deleteFile(tmp_sub) catch {};` immediately after `createFile` and enclosing `defer tmp_file.close(); try tmp_file.writeAll(data);` in a nested lexical block before `dir.rename(...)` guarantees unconditional linear consumption on both normal and error-unwind paths with zero boolean bookkeeping.
4. **Receiver evaluation order on consume-and-return builders**:
   - Writing `b, const idx = try b.addInst(..., blk: { b, const pl = try b.addExtra(...); break :blk pl; });` fails borrow checking because the outer receiver `b` is bound before evaluating argument expressions that reassign `b`. Hoisting `b, const pl = try b.addExtra(...);` to the preceding statement avoids overlapping borrows cleanly.

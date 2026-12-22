# Batch — `Ast/Render` & `AstRlAnnotate`

Pure Gig 0.2 port of Stage-0 `src/frontend/Ast/Render.zig` (4,173 lines) and
`src/frontend/AstRlAnnotate.zig` (1,076 lines), with zero `unsafe`, zero
`undefined`, and leak-checked unit tests for all Zig and Gig 0.2 AST forms.

## Ported

| Stage-0 Zig file | Gig 0.2 file | Summary |
| --- | --- | --- |
| `src/frontend/Ast/Render.zig` | `src/frontend/Ast/Render.gig` | Canonical AST source formatter (`renderTree`, `renderAlloc`, `Fixups`, `AutoIndentingStream`, `indent_delta = 4`, `Error = Writer.Error \|\| Allocator.Error`). Formats all Zig AST nodes and all 14 Gig AST node families (`&T`, `*raw T`, `[*]raw T`, `[]T`, `unique T`, `frozen T`, `move`, `freeze`, `with`, `spawn`, `join`, `region`, `scope`, `unsafe`, `unsafe fn` + `region(...)`, tuple types `(A, B)` / `(A,)`, `..expr` array spread, `for` fold loops, container options `struct(.opt1, .opt2 = val)` + root `struct(.opt1);`, `tail return`), comments (`//`, `///`, `//!`), blank line preservation, multiline string literals, multi-column array init alignment, `zig fmt: off` / `zig fmt: on`, and `.zon` mode. |
| `src/frontend/AstRlAnnotate.zig` | `src/frontend/AstRlAnnotate.gig` | Pre-`AstGen` result-location annotation pass (`annotate`, `annotateArena`, `ExpressionResultInfo`, `RlNeededSet` / `NodeSet`, `ResultInfo`) over `&Ast`, computing both `need_rl` and `consumes_res_ptr` per AST node. |

## Deviations

1. **Pure-Gig value-threaded `AutoIndentingStream` + `State` (`Ast/Render.gig`)**:
   - Stage-0 `Render.zig` mutated `AutoIndentingStream` via `*AutoIndentingStream`
     and implemented `rendersMultiline` using custom `std.Io.Writer.VTable`
     callbacks (`drainNoNewline`) with `@fieldParentPtr`.
   - `Render.gig` separates immutable inputs (`Context`: `gpa`, `w: ?&Writer`,
     `tree: &Ast`, `fixups: Fixups`, `checking_newlines: bool`) from linear
     formatting state (`State`: `ais: unique AutoIndentingStream` +
     `scratch: unique ArrayList(usize)`), threading `unique State` by value.
   - `AutoIndentingStream` natively supports `fail_on_newline: bool` and
     `w: ?&Writer = null`, eliminating custom `Writer` vtables and `unsafe`
     pointer casts completely. All 4 Stage-0 `ais.print` sites are replaced by
     direct `writeAll` / `writeByte` / `writeEscapedString` / `insertNewline`
     calls.
2. **Borrowed `Fixups` map references (`Ast/Render.gig`)**:
   - Stage-0 stored mutable Zig unmanaged hash maps by value inside `Fixups`.
   - `Render.gig` defines optional shared references (`?&TokenSet`, `?&NodeSet`,
     `?&NodeStringMap`, `?&NodeMap`, `?&IdentifierMap`, `?[]u8`) all defaulting
     to `null`, so `Fixups` is trivially copyable (`fixups: Fixups = .{}`) while
     preserving full parity with all 8 Stage-0 fixup capabilities.
3. **Dense O(1) `RlNeededSet` + LIFO `ArrayList(Block)` (`AstRlAnnotate.gig`)**:
   - Stage-0 `AstRlAnnotate.zig` returned an arena-backed `AutoHashMapUnmanaged`
     of `Ast.Node.Index` keys and linked `Block` scopes via stack pointers
     (`parent: ?*Block`) mutated by inner `:blk` breaks.
   - `AstRlAnnotate.gig` stores a dense `OwnedSlice(ExpressionResultInfo)` of
     length `tree.nodeCount()` indexed in O(1) by `@backingInt(node)` (recording
     both `need_rl` and `consumes_res_ptr`), and tracks open labeled blocks and
     loops in a LIFO `ArrayList(Block)` on `Pass` with zero raw or stack
     pointers.
   - `annotate(gpa, tree)` is the primary entry point; `annotateArena(gpa, arena, tree)`
     is also provided for drop-in signature parity with Stage-0 callers.
4. **Bugfix — Container options traversal in `AstRlAnnotate.gig`**:
   - Stage-0 `AstRlAnnotate.zig` did not traverse `root_decl.ast.options` or
     `container_decl.ast.options` (e.g. `struct(.unsafe_send_if_send = T)`), and
     had no switch arms for `.container_option` or `.root_container_options` in
     `expr` (falling into `else` or panicking on `fullContainerDecl(node).?`).
   - `AstRlAnnotate.gig` explicitly handles `.container_option` and
     `.root_container_options` and traverses `ast.options` with
     `ResultInfo.type_only` in both `annotate` and `containerDecl`.

## Findings

1. **Composite structs owning `unique` fields must be reconstructed as wholes**:
   Assigning directly to an owned field (`self.list = try self.list.append(x)`)
   is rejected with `cannot assign to a part of owned type ...; replace the whole variable instead`.
   Grouping scalar state into a copyable sub-struct (`AisScalars`) and providing
   thin forwarding methods on the outer linear struct (`State`) keeps call sites
   ergonomic (`st = try st.writeAll(ctx, bytes)`) while avoiding both partial
   moves and field-reassignment errors.
2. **Scope `Writer.Allocating.writer()` borrows before `toOwnedSlice()`**:
   Because `aw.writer()` returns a `Writer` with `region(self)`, wrapping its
   usage in an inner `{ const w = aw.writer(); ... }` block ends the borrow
   cleanly before `return aw.toOwnedSlice()` moves `aw`.
3. **Missing `std.ascii.whitespace` constant in `lib/std/ascii.gig`**:
   `lib/std/ascii.gig` provides `isWhitespace(c: u8)` rather than the 6-byte
   `whitespace` slice constant used with `mem.trimStart` / `mem.trimEnd` in
   Stage-0 Zig; defining `const ascii_whitespace = " \t\n\r\x0b\x0c";` locally
   matches `std.ascii.isWhitespace` byte-for-byte.
4. **`Ast.full.ContainerField.convertToNonTupleLike` is value-returning in `Ast.gig`**:
   Unlike Stage-0 `field.convertToNonTupleLike(&tree)`, `Ast.gig` returns the
   updated `ContainerField` by value (`field = field.convertToNonTupleLike(tree)`).

## Verification

- `./zig-out/bin/gig0 fmt --check src/frontend/Ast/Render.gig src/frontend/AstRlAnnotate.gig` -> exit `0`
- `./zig-out/bin/gig0 test -Werror --zig-lib-dir lib --cache-dir "$(mktemp -d)" src/frontend/AstRlAnnotate.gig` -> exit `0` (compiles and tests both `AstRlAnnotate.gig` and `Ast/Render.gig` via `refAllDecls`, zero warnings, zero memory leaks under `std.heap.TestAllocator`)

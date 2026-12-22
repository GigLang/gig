# Batch — `Parse` (`src/frontend/Parse.gig`)

Complete, 100% safe pure Gig 0.2 port of Stage-0 `src/frontend/Parse.zig` (3,888 lines; plus `Ast.parse` / `Ast.parseZon` entrypoints from `src/frontend/Ast.zig`), with zero `unsafe`, zero `undefined`, linear `unique Parse` ownership, and leak-checked unit + disk-file tests.

## Ported

| Stage-0 Zig file | Gig 0.2 file | Summary |
| --- | --- | --- |
| `src/frontend/Parse.zig` + `Ast.parse` / `Ast.parseZon` | `src/frontend/Parse.gig` | Predictive recursive-descent parser (`parse`, `parseZon`, `parseTokens`, `parseRoot`, `parseZonRoot`, `initCapacity`, `Ctx`, `Outcome`) producing an owned `unique Ast`. Supports all Zig grammar productions and all 14 Gig 0.2 syntax constructs (`&T` shared references, `*raw T` / `*raw const T` / `[*]raw T` / `[]raw volatile T`, safe slices `[]T` / `[:0]T`, `unique T`, `frozen T`, `move expr`, `freeze(expr)`, `with(target, updates)`, `spawn expr`, `join expr`, `region name { ... }`, `scope { ... }` / `scope(io) { ... }`, `unsafe { ... }` / `unsafe(expr)`, `unsafe fn` + `region(a, b.*)` return borrow annotations, `(A, B)` / `(A,)` parenthesized tuple types, `..expr` array literal spread, `for (states; inputs) |captures|` fold loops, `struct(.opt1, .opt2 = val)` container options + file-root `struct(.opt1, ...);`, and `tail return expr`), all Gig-specific syntax diagnostics (`global_var_removed_in_gig`, `expected_raw_pointer`, `c_pointer_removed_in_gig`, `redundant_const_on_slice`, `raw_required_on_slice_modifier`), `.zon` mode, and `options.recover` syntax error recovery. |

## Deviations

1. **Copyable `Ctx` token/source view decoupled from linear `unique Parse`**:
   - Stage-0 `Parse.zig` stored `source: []const u8`, `tokens: Ast.TokenList.Slice` (`tags` + `starts`), `nodes: Ast.NodeList` (`MultiArrayList`), `errors`, `extra_data`, and `scratch` inside `*Parse` with an explicit `deinit`.
   - `Parse.gig` stores only `gpa`, `tok_i`, `recover`, and six owned `unique ArrayList(...)` buffers (`errors`, `node_tags`, `node_main_tokens`, `node_data`, `extra_data`, `scratch`) on `Parse`, with **no** `pub fn deinit`. On `error.OutOfMemory`, Gig's automatic composite drop elaboration frees all six `ArrayList`s cleanly without `errdefer`.
   - Read-only token/source slices are passed via a copyable `Ctx = struct { source: [:0]u8, token_tags: []Token.Tag, token_starts: []Ast.ByteOffset }`, and `Ctx`-taking parser methods annotate `region(p)` so `Parse`'s `Allocator.VTable` reference never captures the short-lived borrow of `tok_tags.items()` / `tok_starts.items()`.
2. **Value-level `Outcome(T)` for recoverable syntax errors**:
   - Stage-0 used `error{ ParseError, OutOfMemory }` (`Error!T`), relying on mutable `*Parse` to retain accumulated AST nodes and diagnostics across `error.ParseError`.
   - Because returning a Zig/Gig error discards the return tuple (dropping a linear `unique Parse`), `Parse.gig` models syntax failure as `Outcome(T) = union(enum) { ok: T, fail: void }` and reserves `Allocator.Error` (`error{OutOfMemory}`) exclusively for allocation failures (`Allocator.Error!(unique Parse, Outcome(T))`).
   - Scratch-scoped and node-reserving productions (`parseContainerMembers`, `expectVarAssignStatement`, `finishAssignDestructureExpr`, `parseBlock`, `parseForStatement`, `parseForFoldStates`, `parseForFoldInputs`, `parseCurlySuffixExpr`, `parseDotInit`, `parseTupleTypeRest`, `expectAsmExpr`, `parseSwitchProng`, `parseCallArgs`, `expectContainerDeclAuto`, `parseSwitchProngList`, `parseParamDeclList`, `expectBuiltinCall`, `expectFor`, and `parseFnProto`) use small outer wrapper functions that restore `p.scratch` (`shrinkScratch`) or call `unreserveNode` regardless of `.ok` vs `.fail`, eliminating `defer` / `errdefer` mutation of `Parse`.
3. **Safe tagged unions (`Ast.Node.Data` & `Ast.Error.Extra`) and zero `undefined`**:
   - All `.data = undefined` placeholders (`parseRoot`, `parseZonRoot`, `reserveNode`) are replaced with valid initial `Node.Data` variants (`.extra_range` `{ 0, 0 }` for `.zig` root so `tree.rootDecls()` is safe even when `recover = false` stops early, and `.none` for `.zon` root and reserved slots).
   - Gig keyword AST tags are escaped as `.@"move"`, `.@"freeze"`, `.@"spawn"`, and `.@"join"` to match `Ast.Node.Tag` in `Ast.gig`.
4. **Top-level `parse` / `parseZon` / `parseTokens` entrypoints**:
   - Because `Ast.gig` does not import `Parse.gig` (avoiding circular dependencies for standalone `gig0 test`), `Parse.gig` exposes `pub fn parse`, `pub fn parseZon`, and `pub fn parseTokens` directly (renaming the internal ZON root method on `Parse` to `parseZonRoot` so it does not collide with top-level `Parse.parseZon`).

## Findings

1. **`errdefer` moving a `unique OwnedSlice` conflicts with a subsequent fallible `return fnCall(move slice)`**:
   Unlike `ArrayList(T)` (which implements `pub fn deinit`), `mem.OwnedSlice(T)` must be freed via `gpa.free(T, move slice)`. Writing `errdefer gpa.free(T, move owned);` followed by `return finishAst(..., move owned);` is rightly rejected by Gig's move checker (`use of moved unique value`) because an error returned by `finishAst` after consuming `owned` would also trigger the caller's `errdefer`, causing a double free. Using explicit `catch |err| { gpa.free(...); return err; }` around each sequential `toOwnedSlice()` transition makes ownership transfer strictly single-path and leak-free across every allocation boundary.
2. **Left-to-right tuple evaluation order with `move p`**:
   Writing `.{ move p, .{ .ok = p.scratch.get(i) } }` fails with `use of moved unique value of type 'unique Parse'` because element `0` moves `p` before element `1` borrows `p.scratch`. Binding scalar/copyable projections (`const first = p.scratch.get(i);`) before constructing `.{ move p, ... }` avoids the conflict cleanly.
3. **Self-hosting frontend verification**:
   `Parse.gig` parses `lib/std/ArrayList.gig`, `lib/std/mem.gig`, `lib/std/fs/Dir.gig`, `src/frontend/tokenizer.gig`, `src/frontend/Ast.gig`, `build.zig.zon` (in `.zon` mode), and all ~6,940 lines of `src/frontend/Parse.gig` itself from disk with zero syntax errors and zero memory leaks.

## Verification

- `./zig-out/bin/gig0 fmt --check src/frontend/Parse.gig` -> exit `0`
- `./zig-out/bin/gig0 test -Werror --zig-lib-dir lib --cache-dir "$(mktemp -d)" src/frontend/Parse.gig` -> exit `0` (zero warnings, zero memory leaks under `std.testing.allocator`)

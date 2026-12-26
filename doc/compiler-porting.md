# Porting the Gig Compiler from Zig to Gig

How to migrate a subsystem of `src/` from Stage-0 Zig (`0.17.1`) to pure Gig (`0.2`), following the conventions of [`doc/zig-to-gig.md`](zig-to-gig.md) and [`doc/stdlib-porting.md`](stdlib-porting.md). Overall status and per-subsystem tables live in [`doc/compiler-port.md`](compiler-port.md) and [`doc/compiler-port/`](compiler-port/).

## Running & Verifying

With `./gig-out/bin/gig` bootstrapped via `bootstrap.c` (`cc -std=c99 -O2 -o bootstrap bootstrap.c && ./bootstrap -j64 --with-gigc`):

```sh
GIG=./gig-out/bin/gig
# Test an individual ported compiler module (with leak-checking std.testing.allocator):
$GIG test -Werror --stack 39845888 --gig-lib-dir lib --cache-dir "$(mktemp -d)" src/<path>.gig
# Rebuild the pure-Gig compiler executable (`gig-out/bin/gigc`) from live `src/main.gig`:
$GIG build-exe -O ReleaseFast --gig-lib-dir lib -femit-bin=gig-out/bin/gigc src/main.gig
# Format-check `src` and `lib` and run CTest verification suites:
cmake -B build && cmake --build build -j64 && ctest --test-dir build --output-on-failure -j64
# Format `.gig` files canonically:
$GIG fmt src/<path>.gig
# Run the full parallel language test harness (700 cases):
$GIG build-exe -O ReleaseFast --gig-lib-dir lib -femit-bin=gig-out/bin/runner test/gig/runner.gig
./gig-out/bin/runner $GIG lib test/gig -j 64
```

* Always pass `-Werror` and an isolated `--cache-dir` when running parallel checks.
* Format every created/edited `.gig` file with `./gig-out/bin/gig fmt` and confirm `--check` exits `0`.

## Target Scope (Matching `doc/stdlib-port.md`)

* **In scope:** Linux `x86_64` + C backend (`-ofmt=c`):
  1. `src/support/` (`source`, `StringTable`, `ErrorBundle`, `big_int`)
  2. `src/frontend/` + `src/frontend.gig` + `src/fmt.gig` + `src/print_gir.gig` + `src/print_goir.gig` (`tokenizer`, `primitives`, `BuiltinFn`, `string_literal`, `number_literal`, `Ast`, `Parse`, `Ast/Render`, `AstRlAnnotate`, `Goir`, `ZonGen`, `Gir`, `AstGen`)
  3. Core IR, types, values & targets (`dev`, `RangeSet`, `Builtin`, `target`, `print_targets`, `print_env`, `Air`, `Air/{Verify,Liveness,Liveness/Verify,print,Legalize}`, `InternPool`, `Type`, `Value`, `mutable_value`, `print_value`)
  4. Gig safety & semantic passes (`Gig/Check`, `Gig/Lower`, `Sema/{air_ext,arith,comptime_eval,comptime_ptr_access,LowerZon,reinterpret,type_info,type_resolution}`, `Sema`, `Module`, `Gcu`, `Gcu/PerThread`, `Compilation`, `Compilation/Config`)
  5. Codegen, linker & CLI (`codegen`, `codegen/c*`, `link`, `link/C`, `register_manager`, `codegen/x86_64/{abi,bits,Mir,Encoding,encoder,Disassembler}`, `link/{ConstPool,StringTable,Queue,LdScript,table_section}`, `crash_report`, `tracy`, `main`)
* **Out of scope (by design):** Non-Linux OS/linker targets (`MachO`, `tapi`, `Coff`, `mingw`, `libs/*`), LLVM/Clang C++ bindings (`codegen/llvm`, `Lld`, `zig_*.cpp`), Wasm (`codegen/wasm`, `link/Wasm`), and disabled backends (`loongarch`, `spirv`, `sparc64`, `riscv64`, `powerpc`, `spork8`, `arm`, `mips`, `s390x`).

## Key Compiler-Specific Zig -> Gig 0.2 Patterns

1. **Read-only slices & borrows:** `[]const T` -> `[]T`, `[:0]const u8` -> `[:0]u8`, `*const T` -> `&T`, `*Writer` -> `&Writer` (`format(self: T, w: &Writer) Writer.Error!void` works directly with `{f}`).
2. **Owned IRs (`Ast`, `Gir`, `Goir`, `Air`) with struct-of-arrays `OwnedSlice`s:**
   Store `alloc: Allocator` + `unique OwnedSlice(...)` parallel arrays instead of unmanaged slices; define `pub fn deinit(self: unique Self) void` for automatic scope-exit cleanup and `&Self` accessors for zero-`unsafe` O(1) reads (which also work on `frozen Self` via `F10`).
3. **Stateful recursive passes (`Parse`, `Render`, `AstRlAnnotate`, `ZonGen`, `AstGen`, `Check`, `Lower`):**
   * Thread state by consume-and-return on a local `var` (`p, const node = try p.parseExpr();`), **or**
   * When syntax-error recovery must preserve accumulated state across recoverable failures (`Parse`, `ZonGen`, `AstGen`), return a value outcome (`Allocator.Error!(unique Self, ?T)` or `(unique Self, Outcome)`) so only fatal `error.OutOfMemory` unwinds and drops `Self`.
   * Keep `const tree = self.tree;` (`&Ast`) as an immutable borrowed reference passed separately (`fn step(self: unique Pass, tree: &Ast, ...)`), **never** embedding `&Ast` inside a `unique` struct if that would couple borrow lifetimes to owned state!
4. **Escaping Gig's 12 keywords:** Identifiers named `raw`, `join`, `spawn`, `scope`, `region`, `move`, `freeze`, `frozen`, `unique`, `with`, `tail`, or `unsafe` must be escaped (`@"raw"`, `@"join"`, etc.) or renamed on local bindings.
5. **Composite destructors vs explicit `deinit`:** The Gig compiler automatically recursively drops owned fields of structs that have **no** `pub fn deinit`. Omit `deinit` on composite state structs (`Wip`, `StringTable`, `Parse`, `ZonGen`, `AstGen`, etc.) so individual owned fields can be moved out and replaced; define `pub fn deinit(self: unique Self) void` only on leaf resource wrappers holding `OwnedSlice` or raw allocations.
6. **`region(self)` on `Allocator`-bearing structs:** Because `std.mem.Allocator` contains `&Allocator.VTable`, any method `fn op(self: unique Self, slice: []T) !(unique Self, ...)` without a `region(...)` clause defaults to intersecting `self` and `slice` lifetimes. Add `region(self)` so callers can pass short-lived local slices.
7. **End temporary borrows before `move`:** Extract scalar lengths/booleans from `owned_slice.asSlice()` in a sub-block before `move owned_slice` into a returned struct.
8. **Notes & `// WALL:` comments:** Every batch writes `doc/compiler-port/<batch>.md` with `Ported`, `Not ported` (`WALL-COMPILER`, `WALL-LANGUAGE`, `WALL-DESIGN`, `DEPENDS`, `EFFORT`, `OUT-OF-SCOPE`), and minimal reproductions of any compiler findings.

# Compiler port: status

Migration of the Gig compiler (`src/`) from Stage-0 Zig (`0.17.1`, `src/*.zig`) to **pure Gig 0.2 (`src/*.gig`)**,
following [`doc/zig-to-gig.md`](zig-to-gig.md) and [`doc/stdlib-port.md`](stdlib-port.md).
[`doc/compiler-porting.md`](compiler-porting.md) is the how-to; the per-batch notes in
[`doc/compiler-port/`](compiler-port/) record design deviations and Stage-0 compiler findings.

The compiler is **100% self-hosted in pure Gig**: `bootstrap.c` and `CMakeLists.txt` compile the 64 ISO C11 shards in
`stage1/` to produce `gig` (`gig-out/bin/gig`), which self-compiles live `src/main.gig` into **`gig-out/bin/gigc`** at a
verified binary and shard fixed point with zero host Zig dependency.

---

## Architecture & Subsystem Inventory (79 `.gig` Modules, ~115K Lines)

| Layer | Pure-Gig Modules (`src/`) | Highlights |
|---|---|---|
| **Support** | `support.gig`, `support/{source,StringTable,ErrorBundle,big_int,Cache}.gig` | Zero-`unsafe` source buffers, interned string table, arbitrary-precision two's-complement integers, structured ANSI/plain `ErrorBundle`, SipHash64 content-addressed manifest cache |
| **Target, Builtin & Config** | `target.gig`, `Builtin.gig`, `Compilation/Config.gig`, `build_options.gig`, `crash_report.gig`, `dev.gig`, `print_targets.gig`, `print_env.gig`, `tracy.gig` | Target ABI/feature helpers, `@import("builtin")` generator, compilation config resolution, CLI target/environment reporters |
| **Frontend (`Ast` / `Gir` / `Goir` / `fmt`)** | `frontend.gig`, `frontend/{tokenizer,Ast,Parse,Ast/Render,AstRlAnnotate,Goir,ZonGen,Gir,AstGen,BuiltinFn,primitives,number_literal,string_literal}.gig`, `print_gir.gig`, `print_goir.gig`, `fmt.gig` | Complete Gig 0.2 lexer, parser, canonical source formatter, RLS annotator, ZON lowerer, GIR representation, and `0`-`unsafe` `AstGen` |
| **Canonical IR (`InternPool`, `Type`, `Value`, `Air`)** | `InternPool.gig`, `Type.gig`, `Value.gig`, `print_value.gig`, `Air.gig`, `Air/{print,Verify,Liveness,Liveness/Verify,Legalize}.gig` | Canonical type/value interner (`gig_qual_type`, `gig_val`, `ReturnRegionDeps`, `deinit_nav`, container options), analyzed SSA IR, dominance/type verifier, liveness + tomb verifier, scalarizer/legalizer |
| **Semantic Analysis & Compilation Unit** | `Module.gig`, `Gcu.gig`, `Gcu/PerThread.gig`, `RangeSet.gig`, `mutable_value.gig`, `Sema.gig`, `Sema/{air_ext,arith,comptime_eval,comptime_ptr_access,LowerZon,reinterpret,type_info,type_resolution}.gig` | `0`-`unsafe` multi-file `Gcu`, namespace/container/Nav resolution, comptime evaluator, `@import`, checked/wrapping/saturating arithmetic, endian-aware `@bitCast`, runtime `Gir -> Air` lowering & `unsafe` gating |
| **Gig Safety Verifier & Lowerer** | `Gig/Check.gig`, `Gig/Lower.gig` | `0`-`unsafe` implementation of all 4 compile-time safety passes (**Pass A** affine moves / `must_consume`, **Pass B** lexical regions & borrow escape, **Pass C** `scope`/`spawn`/`join` concurrency, **Pass D** `tail return`) + deterministic RAII destructor & drop-flag lowering |
| **Backends, Register Manager & Linker** | `codegen.gig`, `codegen/c.gig`, `codegen/c/type.gig`, `codegen/x86_64/{bits,abi,Encoding,encoder,Disassembler,Mir}.gig`, `register_manager.gig`, `link.gig`, `link/{C,StringTable,MappedFile,ConstPool,Queue,LdScript,table_section}.gig` | Portable ISO C11 code generator (`-ofmt=c`) + native Linux `x86_64` executable/object/shared-library/test-runner linker via system `cc`, plus pure-Gig `x86_64` instruction encoder/disassembler/MIR & register manager |
| **Top-Level Pipeline & CLI (`gigc`)** | `Compilation.gig`, `main.gig`, `compiler.gig` | Standalone `gig-out/bin/gigc` supporting `build-exe`, `build-obj`, `build-lib`, `run`, `test`, `fmt`, `ast-check`, `targets`, `env`, `version` |

---

## Safety Audit (`unsafe` & Global State)

* **Global mutable `var`s across all 79 `src/**/*.gig` files:** **`0`**
* **`unsafe` blocks across `AstGen`, `Sema`, `Gcu`, `Compilation`, `main`, `Gig/Check`, `Gig/Lower`, `Air/{print,Verify,Legalize}`, `codegen/c*`, `link/C`:** **`0`**
* **Total audited `unsafe` blocks across all 79 `.gig` files:** **`6` total**, each documented with a `// SAFETY:` invariant comment:
  1. `src/Air/Liveness.gig` (1): reinterpreting `[]u32` instruction-index death spans in `extra` as `[]Air.Inst.Index` (`@sizeOf(Air.Inst.Index) == @sizeOf(u32)`).
  2. `src/link/MappedFile.gig` (5): POSIX `mmap` / `mremap` / `munmap` raw address wrapping (`std.posix` does not expose `mmap` in `lib/std`).

---

## Batch Notes & Stage-0 Compiler Findings

* [`frontend-lex.md`](compiler-port/frontend-lex.md) — `support/*`, `tokenizer`, `primitives`, `BuiltinFn`, `string_literal`, `number_literal`
* [`parse.md`](compiler-port/parse.md) — `Ast` & `Parse`
* [`ast-render-and-rl.md`](compiler-port/ast-render-and-rl.md) — `Ast/Render` & `AstRlAnnotate`
* [`zon.md`](compiler-port/zon.md) — `Goir`, `ZonGen`, `print_goir`
* [`fmt-and-print-gir.md`](compiler-port/fmt-and-print-gir.md) — `Gir`, `print_gir`, `fmt`
* [`astgen.md`](compiler-port/astgen.md) — `AstGen` (`Ast -> Gir`)
* [`core-ir.md`](compiler-port/core-ir.md) — `InternPool`, `Type`, `Value`, `print_value`, `Air`
* [`air-passes.md`](compiler-port/air-passes.md) — `Air/{print,Verify,Liveness,Liveness/Verify,Legalize}`
* [`sema-helpers.md`](compiler-port/sema-helpers.md) — `RangeSet`, `mutable_value`, `Sema/{arith,LowerZon,type_resolution,reinterpret,comptime_ptr_access}`
* [`sema-and-zcu.md`](compiler-port/sema-and-zcu.md) — `Module`, `Gcu`, `Gcu/PerThread`, `Sema`
* [`gig-safety.md`](compiler-port/gig-safety.md) — `Gig/Check` & `Gig/Lower`
* [`c-backend-and-link.md`](compiler-port/c-backend-and-link.md) — `codegen`, `codegen/c`, `codegen/c/type`, `link`, `link/C`
* [`x86_64-and-link-io.md`](compiler-port/x86_64-and-link-io.md) & [`x86_64-mir-and-regalloc.md`](compiler-port/x86_64-mir-and-regalloc.md) — `codegen/x86_64/*`, `register_manager`, `link/{MappedFile,StringTable,ConstPool}`
* [`driver-and-link-leafs.md`](compiler-port/driver-and-link-leafs.md) & [`target-and-cache.md`](compiler-port/target-and-cache.md) — `target`, `Builtin`, `Compilation/Config`, `support/Cache`, `link/{Queue,LdScript,table_section}`, `print_targets`, `print_env`
* [`compilation-and-cli.md`](compiler-port/compilation-and-cli.md) — `Compilation`, `main` (`gigc`), `build.zig`, and Stage-0 `(&s).opt_unique_field.?` premature-drop bug discovery

---

## Building & Verifying `gigc`

```sh
# Bootstrap `gig-out/bin/gig` and self-compile `gig-out/bin/gigc` via C99/C11:
cc -std=c99 -O2 -o bootstrap bootstrap.c
./bootstrap -j64 --with-gigc

# Or build and run CTest verification suites via CMake:
cmake -B build -DGIG_BUILD_GIGC=ON
cmake --build build -j64
ctest --test-dir build --output-on-failure -j64

# Invoke `gig-out/bin/gigc` directly:
./gig-out/bin/gigc version
./gig-out/bin/gigc run hello.gig
./gig-out/bin/gigc test hello.gig
./gig-out/bin/gigc build-exe -O ReleaseFast -femit-bin=hello hello.gig
./gig-out/bin/gigc build-exe -ofmt=c -femit-bin=hello.c hello.gig
```

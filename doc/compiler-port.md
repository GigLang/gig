# Compiler port: status

Migration of the Gig compiler (`src/`) from Stage-0 Zig (`0.17.1`, `src/*.zig`) to **pure Gig 0.2 (`src/*.gig`)**,
following [`doc/zig-to-gig.md`](zig-to-gig.md) and [`doc/stdlib-port.md`](stdlib-port.md).
[`doc/compiler-porting.md`](compiler-porting.md) is the how-to; the per-batch notes in
[`doc/compiler-port/`](compiler-port/) record design deviations and Stage-0 compiler findings.

Stage-0 `src/*.zig` (`gig-out/bin/gig`) remains in tree as the host Zig bootstrap compiler that builds and verifies
the standalone pure-Gig compiler binary **`gig-out/bin/gigc`** (`zig build gigc -Dno-lib` and
`zig build test-compiler-gig -Dno-lib`).

---

## Architecture & Subsystem Inventory (76 `.gig` Modules, 95,968 Lines)

| Layer | Pure-Gig Modules (`src/`) | Highlights |
|---|---|---|
| **Support** | `support.gig`, `support/{source,StringTable,ErrorBundle,big_int,Cache}.gig` | Zero-`unsafe` source buffers, interned string table, arbitrary-precision two's-complement integers, structured ANSI/plain `ErrorBundle`, SipHash64 content-addressed manifest cache |
| **Target, Builtin & Config** | `target.gig`, `Builtin.gig`, `Compilation/Config.gig`, `build_options.gig`, `crash_report.gig`, `dev.gig`, `print_targets.gig`, `print_env.gig`, `tracy.gig` | Target ABI/feature helpers, `@import("builtin")` generator, compilation config resolution, CLI target/environment reporters |
| **Frontend (`Ast` / `Gir` / `Zoir` / `fmt`)** | `frontend.gig`, `frontend/{tokenizer,Ast,Parse,Ast/Render,AstRlAnnotate,Zoir,ZonGen,Gir,AstGen,BuiltinFn,primitives,number_literal,string_literal}.gig`, `print_gir.gig`, `print_zoir.gig`, `fmt.gig` | Complete Gig 0.2 lexer, parser, canonical source formatter, RLS annotator, ZON lowerer, GIR representation, and `0`-`unsafe` `AstGen` lowering all Zig + 14 Gig constructs |
| **Canonical IR (`InternPool`, `Type`, `Value`, `Air`)** | `InternPool.gig`, `Type.gig`, `Value.gig`, `print_value.gig`, `Air.gig`, `Air/{print,Verify,Liveness,Liveness/Verify,Legalize}.gig` | Canonical type/value interner (`gig_qual_type`, `gig_val`, `ReturnRegionDeps`, `deinit_nav`, container options), analyzed SSA IR, dominance/type verifier, liveness + tomb verifier, scalarizer/legalizer |
| **Semantic Analysis & Compilation Unit** | `Module.gig`, `Zcu.gig`, `Zcu/PerThread.gig`, `RangeSet.gig`, `mutable_value.gig`, `Sema.gig`, `Sema/{arith,LowerZon,type_resolution,reinterpret,comptime_ptr_access}.gig` | `0`-`unsafe` multi-file `Zcu`, namespace/container/Nav resolution, comptime evaluator, `@import`, checked/wrapping/saturating arithmetic, endian-aware `@bitCast`, runtime `Gir -> Air` lowering & `unsafe` gating |
| **Gig Safety Verifier & Lowerer** | `Gig/Check.gig`, `Gig/Lower.gig` | `0`-`unsafe` implementation of all 4 compile-time safety passes (**Pass A** affine moves / `must_consume`, **Pass B** lexical regions & borrow escape, **Pass C** `scope`/`spawn`/`join` concurrency, **Pass D** `tail return`) + deterministic RAII destructor & drop-flag lowering |
| **Backends, Register Manager & Linker** | `codegen.gig`, `codegen/c.gig`, `codegen/c/type.gig`, `codegen/x86_64/{bits,abi,Encoding,encoder,Disassembler,Mir}.gig`, `register_manager.gig`, `link.gig`, `link/{C,StringTable,MappedFile,ConstPool,Queue,LdScript,table_section}.gig` | Portable ISO C11 code generator (`-ofmt=c`) + native Linux `x86_64` executable/object/shared-library/test-runner linker via system `cc`, plus pure-Gig `x86_64` instruction encoder/disassembler/MIR & register manager |
| **Top-Level Pipeline & CLI (`gigc`)** | `Compilation.gig`, `main.gig`, `compiler.gig` | Standalone `gig-out/bin/gigc` supporting `build-exe`, `build-obj`, `build-lib`, `run`, `test`, `fmt`, `ast-check`, `targets`, `env`, `version` |

---

## Safety Audit (`unsafe` & Global State)

* **Global mutable `var`s across all 76 `src/**/*.gig` files:** **`0`**
* **`unsafe` blocks across `AstGen`, `Sema`, `Zcu`, `Compilation`, `main`, `Gig/Check`, `Gig/Lower`, `Air/{print,Verify,Legalize}`, `codegen/c*`, `link/C`:** **`0`**
* **Total audited `unsafe` blocks across all 76 `.gig` files:** **`6` total**, each documented with a `// SAFETY:` invariant comment:
  1. `src/Air/Liveness.gig` (1): reinterpreting `[]u32` instruction-index death spans in `extra` as `[]Air.Inst.Index` (`@sizeOf(Air.Inst.Index) == @sizeOf(u32)`).
  2. `src/link/MappedFile.gig` (5): POSIX `mmap` / `mremap` / `munmap` raw address wrapping (`std.posix` does not expose `mmap` in `lib/std`).

---

## Batch Notes & Stage-0 Compiler Findings

* [`frontend-lex.md`](compiler-port/frontend-lex.md) — `support/*`, `tokenizer`, `primitives`, `BuiltinFn`, `string_literal`, `number_literal`
* [`parse.md`](compiler-port/parse.md) — `Ast` & `Parse`
* [`ast-render-and-rl.md`](compiler-port/ast-render-and-rl.md) — `Ast/Render` & `AstRlAnnotate`
* [`zon.md`](compiler-port/zon.md) — `Zoir`, `ZonGen`, `print_zoir`
* [`fmt-and-print-gir.md`](compiler-port/fmt-and-print-gir.md) — `Gir`, `print_gir`, `fmt`
* [`astgen.md`](compiler-port/astgen.md) — `AstGen` (`Ast -> Gir`)
* [`core-ir.md`](compiler-port/core-ir.md) — `InternPool`, `Type`, `Value`, `print_value`, `Air`
* [`air-passes.md`](compiler-port/air-passes.md) — `Air/{print,Verify,Liveness,Liveness/Verify,Legalize}`
* [`sema-helpers.md`](compiler-port/sema-helpers.md) — `RangeSet`, `mutable_value`, `Sema/{arith,LowerZon,type_resolution,reinterpret,comptime_ptr_access}`
* [`sema-and-zcu.md`](compiler-port/sema-and-zcu.md) — `Module`, `Zcu`, `Zcu/PerThread`, `Sema`
* [`gig-safety.md`](compiler-port/gig-safety.md) — `Gig/Check` & `Gig/Lower`
* [`c-backend-and-link.md`](compiler-port/c-backend-and-link.md) — `codegen`, `codegen/c`, `codegen/c/type`, `link`, `link/C`
* [`x86_64-and-link-io.md`](compiler-port/x86_64-and-link-io.md) & [`x86_64-mir-and-regalloc.md`](compiler-port/x86_64-mir-and-regalloc.md) — `codegen/x86_64/*`, `register_manager`, `link/{MappedFile,StringTable,ConstPool}`
* [`driver-and-link-leafs.md`](compiler-port/driver-and-link-leafs.md) & [`target-and-cache.md`](compiler-port/target-and-cache.md) — `target`, `Builtin`, `Compilation/Config`, `support/Cache`, `link/{Queue,LdScript,table_section}`, `print_targets`, `print_env`
* [`compilation-and-cli.md`](compiler-port/compilation-and-cli.md) — `Compilation`, `main` (`gigc`), `build.zig`, and Stage-0 `(&s).opt_unique_field.?` premature-drop bug discovery

---

## Building & Verifying `gigc`

```sh
# Build Stage-0 gig (`gig-out/bin/gig`) and the pure-Gig compiler (`gig-out/bin/gigc`):
zig build -Dno-lib -j64
zig build gigc -Dno-lib -j64

# Format-check all 76 `src/**/*.gig` modules and run end-to-end compiler tests:
zig build test-compiler-gig -Dno-lib -j64

# Invoke `gig-out/bin/gigc` directly:
./gig-out/bin/gigc version
./gig-out/bin/gigc run hello.gig
./gig-out/bin/gigc test hello.gig
./gig-out/bin/gigc build-exe -O ReleaseFast -femit-bin=hello hello.gig
./gig-out/bin/gigc build-exe -ofmt=c -femit-bin=hello.c hello.gig
```

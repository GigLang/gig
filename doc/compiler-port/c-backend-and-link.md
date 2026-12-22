# Batch: C11 Backend & Linker (`codegen/c`, `link/C`)

## Ported

| Gig file | Source | Lines | Status |
|---|---|---|---|
| `src/codegen/c/type.gig` | `src/codegen/c/type.zig` | 1,001 | Complete (`TypeGraph`, C11 forward decls, slices, value-wrapped arrays, structs, unions, optionals, error unions) |
| `src/codegen/c.gig` | `src/codegen/c.zig` | 4,424 | Complete (`renderValue`, `generateFunction`, hoisted locals, arithmetic/bitmasks, structured control flow, calls) |
| `src/codegen.gig` | `src/codegen.zig` | 139 | Complete (`c`, `c_type`, `x86_64` facade) |
| `src/link/C.gig` | `src/link/C.zig` | 1,448 | Complete (`CObject`, `emitCSource`, `buildBinaryWithSystemCc`, end-to-end native execution tests) |
| `src/link.gig` | `src/link.zig` | 57 | Complete (`C`, `StringTable`, `MappedFile`, `ConstPool`, `Queue`, `LdScript`, `table_section` facade) |

## Deviations

* **Transparent `unique`/`frozen` qualifier unwrapping:** `codegen/c/type.gig` and `codegen/c.gig` unwrap `gig_qual_type` (`unique T` / `frozen T` -> `T`) after `Gig/Check` + `Gig/Lower` have verified and lowered all ownership/region invariants.
* **Direct `cc -std=c11` invocation on Linux `x86_64`:** `link/C.gig` emits self-contained portable C11 translation units (`-ofmt=c`) and invokes the system C compiler via `std.process.Child.run` to produce native `.Exe` / `.Obj` / `.Lib` outputs and test runners.

## Findings

1. **`std.lang.TypeId` naming in `lib/std/lang.gig`:**
   Upstream's `std.builtin.TypeId` is exposed as `std.lang.TypeId` (updated on `Type.zigTypeTag` in `src/Type.gig`).
2. **Scoped `&Writer.Allocating` borrows during recursive codegen:**
   Owning `hdr_sink` and `body_sink` on `generateFunctionWithCollector`'s stack frame and passing `&Writer.Allocating` borrows into `FuncGen` avoids borrow-vs-move conflicts when threading `unique FuncGen` across expression emission.

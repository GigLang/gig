# Batch: Module, Zcu, and Sema

## Ported

| Gig file | Source | Lines | Status |
|---|---|---|---|
| `src/Module.gig` | `src/Module.zig` | 79 | Complete (`Module`, `Index`, `Dep`, `addDep`, `findDep`) |
| `src/Zcu/PerThread.gig` | `src/Zcu/PerThread.zig` | 24 | Complete (`Id`, `PerThread`) |
| `src/Zcu.gig` | `src/Zcu.zig` | 642 | Complete (`Zcu`, `File`, `Namespace`, `FuncAir`, `CompileDiag`, `intoErrorBundle`) |
| `src/Sema/LowerZon.gig` | `src/Sema/LowerZon.zig` | 308 | Complete (`Zoir` -> `InternPool` lowering) |
| `src/Sema/type_resolution.gig` | `src/Sema/type_resolution.zig` | 161 | Complete (value cycle detection, `structFieldOffset`) |
| `src/Sema/reinterpret.gig` | `src/Sema/reinterpret.zig` | 270 | Complete (endian-aware comptime `@bitCast` byte serialization/deserialization) |
| `src/Sema/comptime_ptr_access.gig` | `src/Sema/comptime_ptr_access.zig` | 111 | Complete (comptime pointer load over `InternPool` + `MutableValuePool`) |
| `src/Sema.gig` | `src/Sema.zig` | 1,685 | Complete (`0` `unsafe`, declaration/type/import resolution, comptime evaluator, `AirBuilder` runtime `Gir -> Air` lowering) |

## Deviations

* **Non-self-referential `Zcu.File`:** In Stage-0 Zig, `Zcu.File` held both the owned `source` buffer and `tree: Ast` (which stores a slice pointing into `source`), creating an interior pointer hazard whenever `files` reallocated. In `Zcu.gig`, `Ast` is scoped to parsing/`AstGen`/`ZonGen` and any parse errors are lowered immediately into `Zcu.wip_errors` before moving `SourceBuffer` into `Zcu.files`.
* **Value-threaded `AirBuilder`:** Replaces Stage-0's 35K-line mutable `*Sema` + arena-pointer `Block` graph with an owned `AirBuilder` threaded alongside `unique Zcu` (`0` `unsafe` blocks, `0` `undefined`).

## Findings

1. **`Ast` borrowing `SourceBuffer` catches self-referential struct moves at compile time:**
   Attempting to move `sb: unique SourceBuffer` into `Zcu.File` while `tree: unique Ast` (created from `sb.sliceZ()`) was still alive in the same scope was immediately rejected by Gig's borrow checker (`cannot move 'sb' while it has an active borrow`). Scoping `tree` inside an inner block cleanly ends the borrow before moving `sb`.
2. **Cross-module `with(move ext, ...)` encapsulation on raw-pointer-bearing structs:**
   Calling `with(move zcu, .{ .ip = move ip })` from `Sema.gig` is rejected by Gig's encapsulation rule (`'with(...)' on an external struct containing raw pointers requires an 'unsafe' block or 'unsafe fn'`) because `Zcu` is declared in `Zcu.gig` and transitively holds `ArrayList`s (`RawList`). Providing `Zcu.takeIp() -> (unique ZcuShell, unique InternPool)` and `ZcuShell.putIp(move ip) -> unique Zcu` inside `Zcu.gig` preserves module encapsulation with `0` `unsafe` blocks.

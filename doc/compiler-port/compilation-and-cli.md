# Batch: Top-Level Compilation Pipeline & CLI Driver (`Compilation`, `main`, `compiler`)

## Ported

| Gig file | Source | Lines | Status |
|---|---|---|---|
| `src/Compilation.gig` | `src/Compilation.zig` | 478 | Complete (`0` `unsafe`, end-to-end `Source -> Parse -> AstGen -> Gir -> Zcu/Sema -> Air -> Gig/Check -> Gig/Lower -> codegen/c -> link/C`) |
| `src/main.gig` | `src/main.zig` | 379 | Complete (`0` `unsafe`, `version`, `targets`, `env`, `fmt`, `ast-check`, `build-exe`, `build-obj`, `build-lib`, `run`, `test`) |
| `src/compiler.gig` | `src/main.zig` (root exports) | 58 | Complete (pure-Gig compiler module graph facade) |
| `build.zig` | `build.zig` | +23 | Added `gigc` and `test-compiler-gig` build steps |

## Deviations

* **Arena-backed CLI allocator over `init.gpa`:** `src/main.gig` wraps `init.gpa` (`std.heap.page_allocator`) in `std.heap.ArenaAllocator` so compiler passes sub-allocate from large chunks instead of issuing per-allocation `mmap`/`munmap` syscalls, automatically releasing all chunks via RAII at process exit.
* **Single-hop AIR dispatch + 38 MB stack:** `Sema.analyzeAirInst` dispatches in a single switch hop rather than a multi-function `else` chain, and `gigc` links with `--stack 39845888` (matching Stage-0 `gig` in `build.zig`).
* **Unified east-const C11 emission:** Removed redundant west-const `const` specifiers before `c_type.writeType` in `src/codegen/c.gig` so pointer temporaries (`uint8_t const *`) compile cleanly under `cc -std=c11 -Wall -Wextra -Werror`.

## Findings

1. **Stage-0 compiler bug — `(&struct_val).opt_unique_field.?` implicitly copies and drops `unique` inner payload:**
   In Stage-0 `gig0`, unwrapping an optional `unique` field through a shared reference (`zcu.getFile(idx).gir.?` where `gir: ?unique Gir`) copies the inner `Gir` value onto a temporary and runs `Gir.deinit()` at statement end, freeing `File.gir`'s heap buffers while `Zcu` still owns them! Adding `pub fn girRef(f: &File) ?&Gir { if (f.gir) |*g| return g; return null; }` borrows `&Gir` safely without triggering a value copy or premature drop.
2. **Explicit `region(gpa, air_in)` annotations on `Gig/Check.checkFunction` and `Gig/Lower.lower`:**
   Without explicit `region(...)` clauses, Gig's conservative return-region inference assumes `CheckResult` and lowered `Air` may borrow `&InternPool`, preventing callers from storing lowered `Air` values after moving `InternPool` back into `Zcu`.

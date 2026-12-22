# Batch: AST-to-GIR Lowering (`AstGen`)

## Ported

| Gig file | Source | Lines | Status |
|---|---|---|---|
| `src/frontend/AstGen.gig` | `src/frontend/AstGen.zig` | 4,333 | Complete (`0` `unsafe`, `generate(gpa, tree) -> unique Gir`, full Zig + 14 Gig constructs) |

## Deviations

* **Flat index-addressed `ScopeEntry` and `BlockFrame` stacks:** Replaces Stage-0's linked list of mutable stack-frame `*Scope` / `*GenGir` pointers with value-typed `ArrayList(ScopeEntry)` and `ArrayList(BlockFrame)` tables (`ScopeIndex`, `BlockIndex`, `NamespaceIndex`), eliminating all dangling stack-pointer hazards with `0` `unsafe` blocks.
* **Value-typed `GenRes` error recovery:** Recoverable compile errors record `Gir.Inst.CompileErrors.Item` entries and return `.fail` without unwinding or dropping `unique AstGen`, allowing multi-error collection across containers and functions.

## Findings

1. **Reserved Gig 0.2 keywords (`scope`, `raw`, `move`, `freeze`, `unique`, `frozen`, `region`):**
   Stage-0 Zig compiler sources frequently name local bindings `scope: *Scope` and `raw: []const u8`; in Gig 0.2 both `scope` and `raw` are keywords and must be renamed (`sc_idx`, `raw_str`) or escaped (`@"scope"`, `@"raw"`).
2. **Capturing `const gpa = ag_in.gpa` before moving `unique AstGen`:**
   Referencing `ag.gpa` inside `defer` blocks after `ag` is moved across helper calls triggers Gig's affine use-after-move checker; binding the copyable `Allocator` handle up front (`const gpa = ag_in.gpa`) keeps `defer` cleanups independent of `ag`'s linear ownership.

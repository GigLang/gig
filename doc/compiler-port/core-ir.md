# Batch: Core Support, AST, GIR, InternPool, Type, Value, and AIR

## Ported

| Gig file | Source | Lines | Status |
|---|---|---|---|
| `src/support/source.gig` | `std.zig` source/loc/escape/color | 307 | Complete (`SrcHasher`, `Loc`, `findLineColumn`, `lineDelta`, `stringEscape`, `charEscape`, `Color`, `SourceBuffer`) |
| `src/support/StringTable.gig` | `std.zig.StringBundle` / `StringIndexAdapter` | 209 | Complete (`0` `unsafe`, Wyhash open-addressing interned NUL-terminated pool) |
| `src/support/ErrorBundle.gig` | `std.zig.ErrorBundle` | 479 | Complete (`ErrorBundle` + `Wip` + plain/ANSI renderer) |
| `src/support/big_int.gig` | `std.math.big.int` | 481 | Complete (`Const`, `Owned`, base 2..36 parse/format, `add`/`sub`/`mul`, `fitsInTwosComp`, `toInt`, `toFloat`) |
| `src/support.gig` | new umbrella | 19 | Complete |
| `src/Builtin.gig` | `src/Builtin.zig` | 305 | Complete (`hash` + `@import("builtin")` source generation) |
| `src/frontend/Ast.gig` | `src/frontend/Ast.zig` | 3,516 | Complete (all Zig + 14 Gig node tags, tagged `Node.Data` & `Error.Extra`, zero-buffer `full.*` inspectors) |
| `src/frontend/Zoir.gig` | `src/frontend/Zoir.zig` | 253 | Complete (`Node`, `Index`, `Range`, `CompileError`) |
| `src/frontend/Gir.gig` | `src/frontend/Gir.zig` | 3,803 | Complete (all standard + `gig_*` extended opcodes, tagged `Inst.Data`, `ReturnRegionDeps`, container/switch iterators, `addGirErrorMessages`) |
| `src/frontend.gig` | `src/frontend.zig` | 233 | Complete (`FormatId`, `parse`, `parseZon`, `renderAlloc`, `putAstErrorsIntoBundle`) |
| `src/InternPool.gig` | `src/InternPool.zig` | 2,065 | Complete (`0` `unsafe`, 128 static indices, `PackedKey`, `GigQual`, `StructType`/`UnionType`/`EnumType`/`FuncType`/`Nav`) |
| `src/Type.gig` | `src/Type.zig` | 734 | Complete (`isUnique`, `isFrozen`, `isRawPtr`, `isUnsafeFn`, `fnReturnRegionDeps`, `containsPtrOrUnique`, target ABI layout, `{f}` formatting) |
| `src/Value.gig` | `src/Value.zig` | 274 | Complete (scalar, big_int, float, slice, aggregate, optional, error value queries) |
| `src/print_value.gig` | `src/print_value.zig` | 170 | Complete (`Formatter` for `{f}`) |
| `src/Air.gig` | `src/Air.zig` | 1,287 | Complete (tagged `Inst.Data`, `gig_*` safety/concurrency markers, `typeOf`, `unwrapBlock`/`unwrapCall`/`unwrapCondBr`/`unwrapSwitchBr`) |

## Deviations

* **Safe tagged unions for IR payloads (`Ast.Node.Data`, `Gir.Inst.Data`, `Air.Inst.Data`):** Stage-0 Zig used bare `union` payloads relying on unchecked active-field reads. All three IRs in Gig use explicit tagged unions (`union(enum)` / `union(FieldEnum)`), catching mismatched payload accesses at runtime in debug builds with zero `unsafe`.
* **Zero-buffer `Ast.full*` inspectors:** By borrowing 1- or 2-element `[]Node.Index` views directly from `tree.node_data` (`region(tree)`), `tree.fullStructInit(node)` / `fullArrayInit` / `fullCall` / `fullFnProto` / `fullContainerDecl` eliminate caller `*[2]Ast.Node.Index` stack scratch buffers across `Render`, `AstRlAnnotate`, `ZonGen`, and `AstGen`.
* **Single-owner `InternPool` with `PackedKey`:** Replaces Stage-0's 13K-line lock-free sharded arena/atomic `InternPool` with a deterministic single-owner `unique InternPool` backed by scalar `PackedKey` records (32 bytes, `0` `unsafe` blocks).

## Findings

1. **`std.meta.needsDrop` comptime branch quota on deeply nested unions (`InternPool.Key`):**
   `ArrayList(T).RawList.deinit` evaluates `if (comptime std.meta.needsDrop(T))` (`isAffine(T) or isMustConsume(T) or hasWipeOnDrop(T)`) in an independent comptime scope with the default 1,000 backwards-branch limit. A 33-variant union containing nested unions (`Key` + `CallingConvention`) exceeds 1,000 branches; packing stored elements into a flat scalar `PackedKey` struct reduced `needsDrop` to 7 scalar field checks.
2. **Composite destructors block field moves:**
   Defining `pub fn deinit` on an aggregate prevents moving individual `unique` fields out of it. Omitting `deinit` on composite structs (`ErrorBundle.Wip`, `StringTable`, `InternPool`) lets Gig's compiler synthesize recursive field drops while preserving field-level `move`.

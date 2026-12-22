# AIR Analysis, Verification, Printing & Legalization Passes — Gig 0.2 Port Notes

## Ported

| Zig Source | Pure-Gig Target | Lines | `unsafe` Blocks | Summary |
| :--- | :--- | ---: | ---: | :--- |
| `src/Air/print.zig` | `src/Air/print.gig` | 1,306 | 0 | `write` and `writeInst` rendering every `Air.Inst.Tag` (nested `block`, `loop`, `cond_br`, `switch_br`, `try`/`try_ptr`, `call`, `aggregate_init`, `assembly`, `shuffle_*`, and all 10 `gig_*` safety/concurrency instructions) with optional `%N!` tomb markers from `?&Liveness`. |
| `src/Air/Liveness.zig` | `src/Air/Liveness.gig` | 1,952 | 1 | Two-pass backward dataflow liveness analysis (`analyze(gpa, air, ip)`) computing `bpi = 4` inline tomb nibbles (`isUnused`, `operandDies`, `dies`), >3-operand `iterateBigTomb` bitsets, and mirrored branch death lists (`getCondBr`, `getBlock`, `getSwitchBr`, `getSwitchBrProng`) with `loop` / `loop_switch_br` live-across back-edge resolution. The single `unsafe` block casts `[]u32` death-index spans in `extra` to `[]Air.Inst.Index` (`@sizeOf == 4`, `@alignOf == 4`), matching `Air.bodySlice`. |
| `src/Air/Liveness/Verify.zig` | `src/Air/Liveness/Verify.gig` | 928 | 0 | `verify(gpa, air, ip, liveness)` forward liveness verifier proving every live SSA value dies at most once and at least once along every reachable control-flow path and no operand is referenced after its tomb. |
| `src/Air/Verify.zig` | `src/Air/Verify.gig` | 1,328 | 0 | `verify(gpa, air, ip, tgt)` (plus `verifyWithReturnType`) checking full SSA dominance (`visible` scope stack), single placement, `noreturn` block/branch/loop termination, enclosing `br`/`repeat`/`switch_dispatch` targets, and operand/cast/return type consistency. |
| `src/Air/Legalize.zig` | `src/Air/Legalize.gig` | 2,470 | 0 | `Feature` / `Features` (`std.enums.EnumSet(Feature)`), `scalarize(tag)`, and `legalize(gpa, move air, ip, features)` transforming `unique Air` with read-only `&InternPool` across vector scalarization (`un_op`, `ty_op`, `bin_op`, `cmp_vector`, `select`, `mul_add`, `reduce`, `splat`, `shuffle_one`, `shuffle_two`, `array_to_vector`), saturating arithmetic (`expand_add_sat`, `expand_sub_sat`, `expand_mul_sat`, `expand_shl_sat`), shift legalization (`unsplat_shift_rhs`, `expand_oversize_shifts`), and ceiling division (`expand_div_ceil`). |

## Deviations

1. **Decoupled from `Zcu` / `Pt` (`&Air` + `&InternPool` signatures)**:
   All five passes operate directly on `&Air` (or `unique Air` -> `unique Air` in `Legalize.legalize`) and immutable `&InternPool` (plus `&std.Target` in `Verify.verify`), eliminating `Zcu.PerThread` dependencies so passes can run standalone and in unit tests without constructing a full compilation unit.
2. **Value-returning iterators and immutable pass state threading**:
   - `Liveness.BigTomb.feed` takes `BigTomb` by value and returns `(BigTomb, bool)` instead of mutating `*BigTomb`.
   - `Liveness.SwitchBrTable` owns `OwnedSlice(ProngSpan)` (`{ start, len }` offsets into `Liveness.extra`) with `deaths(self, liveness, prong_idx) region(liveness) []Air.Inst.Index`, avoiding nested heap allocations of slices-of-slices while keeping lifetime tracking explicit.
   - Mutable pass structs (`*Analysis`, `*Verify`, `*Writer`, `*Legalize`) are replaced by linear `unique` state structs threaded by value (`s = try step(move s, ...)`) backed by `ArrayList` and `AutoHashMap` for automatic drop on error unwinds.
3. **`Air.gig` extra payload alignment (`MulAdd`, `AggregateInit`, `gig_*`)**:
   - Matched `src/Air.gig`'s `Air.MulAdd` (`{ mulend1, mulend2, addend }` in `extra`) and `Air.AggregateInit` (`{ elems_len }` header followed by `elems_len` `Inst.Ref` words) across all five passes.
   - Extended `Liveness`, `Liveness/Verify`, `Verify`, and `print` to handle all 10 `gig_*` ownership/region/scope/concurrency instructions (`gig_move`, `gig_freeze`, `gig_region_begin`/`end`, `gig_drop`, `gig_scope_begin`/`end`, `gig_var_init`, `gig_spawn`, `gig_join`) rather than treating them as `unreachable`.
4. **Read-only `&InternPool` synthesis in `Legalize.gig`**:
   - Soft-float `compiler_rt` lowering (`legalize_compiler_rt_call`, which is not in `src/Air.gig`) and SPIR-V-only `spirv_runtime_array_len` are omitted.
   - Because `&InternPool` is immutable during `Legalize.legalize`, saturating integer expansions (`add_sat`, `sub_sat`, `mul_sat`, `shl_sat`), `div_ceil`, oversize shifts, and vector element indices synthesize exact arbitrary-width constants in pure SSA AIR (e.g. `minInt(iN) = bit_reverse(0 - (~0))`, `maxInt(iN) = ~minInt(iN)`, and `O(log idx)` index doubling) without interning new types or constants.
5. **Strengthened `Air/Verify.gig` error reporting**:
   - Where `Verify.zig` only checked a subset of casts via assertions and omitted dominance/terminator checks, `Verify.gig` returns `Error.VerifyFail` on SSA dominance violations (forward refs, self refs, cross-branch refs), duplicate instruction placement, missing `noreturn` terminators, dead instructions after `noreturn`, invalid `br`/`repeat`/`switch_dispatch` targets, and operand/type mismatches.

## Findings

1. **Latent `std.lang.TypeTag` reference in `src/Type.gig`**:
   `Type.zigTypeTag` (`src/Type.gig:234`) return-annotates `std.lang.TypeTag`, which does not exist in `lib/std/lang.gig` (`std.lang.Type` is a `union(enum)` whose tag type is `std.meta.Tag(std.lang.Type)`). It was previously unreferenced thanks to lazy declaration analysis; `Verify.gig` and `Legalize.gig` define a local `typeTag(ty, ip) std.meta.Tag(std.lang.Type)` helper to stay strictly within scope without touching `src/Type.gig`.
2. **Explicit `region(s_in)` annotations on `(unique State, u32)` builders**:
   Because `State` embeds `Allocator` (which holds raw/vtable pointers), helper functions taking both `s_in: unique State` and temporary `[]Air.Inst.Index` slices default to inferring `region(s_in, slice_param)` on the returned `State`. Annotating `region(s_in)` on `addExtraWords`, `addBlockBody`, `addCondBrPayload`, and `addAggregateInitPayload` prevents temporary slice borrows from contaminating `State`'s lifetime.
3. **Automatic drop vs manual `defer` on `ArrayList` / `HashMap`**:
   In Gig 0.2, `ArrayList` and `HashMap` define `pub fn deinit`, so `var` bindings are automatically dropped on normal scope exit and `try` unwinds; pairing them with manual `defer x.deinit()` while also rebinding `x = try x.append(...)` triggers a move-before-use error because `defer` captures a move of `x`. Relying on automatic drop for `ArrayList`/`HashMap` state fields made error paths across `Liveness`, `Liveness/Verify`, `Verify`, and `Legalize` completely leak-free without manual `errdefer` chains.

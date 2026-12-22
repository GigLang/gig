# Gig Compile-Time Safety Verifier & AIR Ownership Lowering — Gig 0.2 Port Notes

## Ported

| Zig Source | Pure-Gig Target | Lines | `unsafe` Blocks | Summary |
| :--- | :--- | ---: | ---: | :--- |
| `src/Gig/Check.zig` | `src/Gig/Check.gig` | 4,890 | 0 | `checkFunction(gpa, move air, ip, fn_ty) -> unique CheckResult`, `Diagnostic`, `Kind`, `OwnershipState`, `Origin`, `isAffineType`, and `containsBorrow`. Implements all four Gig compile-time safety passes over typed `Air` with backward liveness (`live_after_normal` + `live_after_drop`), per-instruction/field-projection ownership lattice joins (`uninitialized`, `live`, `moved`, `maybe_moved`, `partially_moved`, `empty`), fixed-point `loop` / `loop_switch_br` convergence, lexical `region` & `ReturnRegionDeps` borrow escape checking, `scope` / `spawn` / `join` concurrency verification, and guaranteed tail-call (`call_always_tail`) safety. |
| `src/Gig/Lower.zig` | `src/Gig/Lower.gig` | 1,810 | 0 | `lower(gpa, move air, ip, num_cond_drop_flags) -> unique Air` and `isGigTag`. Rewrites verified `Air` into pure backend-ready standard `Air` with zero `gig_*` opcodes remaining: allocates `*bool` / `*u1` stack drop-flag slots (`alloc` + `store` `true` on init/reassignment, `store` `false` on `gig_move`), lowers live `destructor` `gig_drop`s (including recursive `?T` / `E!T` / `struct` composite drops) and `conditional` `gig_drop`s (`load` flag + `cond_br` + `deinit` call), forwards `gig_move`, `gig_freeze`, `gig_join`, `gig_spawn`, and qualifier-only `bit_cast` across all `Air.Inst.Ref` operands, and strips `gig_var_init`, `gig_region_begin`/`end`, `gig_scope_begin`/`end`, and dead `gig_drop`s. |

## Deviations

1. **Decoupled from `Zcu` / `Pt` (`unique Air` + `&InternPool` + `fn_ty: Type`)**:
   - Stage-0 `Check.zig` and `Lower.zig` mutated `Zcu.ErrorMsg` queues through `Zcu.PerThread`, interned synthetic `*u1` types directly into a mutable `InternPool`, and resolved `Nav` destructor functions via `Zcu` namespace lookups.
   - Pure-Gig `Check.checkFunction` and `Lower.lower` operate standalone on `unique Air` and immutable `&InternPool`:
     - `Check.checkFunction` collects structured `Diagnostic` records (`kind`, `msg`, `inst`, `note_msg`, `note_inst`) into `CheckResult.diagnostics` (deduplicating `(inst, kind)` across fixed-point loop iterations) and returns `Allocator.Error!unique CheckResult` rather than aborting on the first `error.AnalysisFail`.
     - `Lower.lower` resolves stack drop-flag pointer types (`*bool` -> `*u1` -> `Type.ptr_usize`) by scanning existing interned pointer keys in `&InternPool` without mutating `InternPool`, and resolves `deinit_fn` from `Air.GigDrop.deinit_fn` with fallback to `val_ty.deinitNav(ip)`.
2. **Dense `0..instCount()` Dataflow & Forwarding Arrays**:
   - Replaced Stage-0's 20+ per-branch `AutoHashMap` tables (`places`, `move_sites`, `dropped`, `parted`, `aliases`, `origins`, `slot_origins`, `pointee_origins`, `forward_map`, etc.) with dense instruction-indexed `ArrayList` tables (`0..air.instCount()`) extended with canonical `(parent_place, field_index)` projections (`inst_count..totalPlaces()`).
   - This makes branch cloning, lattice joins, conditional-drop flag numbering (`0..num_cond_drop_flags`), and diagnostic emission 100% deterministic and free of hash-iteration order dependence while relying on `ArrayList`'s automatic drop for leak-free error unwinding.
3. **Whole-Value `Air.deinit` Preservation & Drop-free `CheckResult` Field Extraction**:
   - Because `Air` defines `pub fn deinit`, moving individual `OwnedSlice` fields out of `unique Air` is rejected by Gig 0.2's whole-value destructor rule; both `Check.checkFunction` (when rewriting dead/conditional `gig_drop`s) and `Lower.lower` duplicate the backing slices, call `air_in.deinit()` on the whole `unique Air`, and construct the updated `unique Air`.
   - `CheckResult` intentionally omits a custom `pub fn deinit` so callers can move `check_res.air` directly into `Lower.lower(gpa, move check_res.air, &ip, check_res.num_cond_drop_flags)` while `check_res.diagnostics` (`ArrayList(Diagnostic)` with `Diagnostic.deinit`) is still automatically dropped at scope exit.

## Findings

1. **Dogfooding Gig's Own `region(...)` Annotations Inside `Check.gig`**:
   - Compiling `Check.gig` under `gig0` exercised the exact shorter-lifetime intersection rules that `Check.gig` itself implements:
     - Recursive state-threading passes (`checkBody`, `consumeAffineValue`, `analyzeBodyBackward`, `adoptFrom`, `joinInto`) take both owned state (`c_in: unique Checker`, `state_in: unique PathState`) and borrowed IR/tables (`air: &Air`, `ip: &InternPool`, `src: &PathState`). Without explicit `region(c_in, state_in)` / `region(lb_in)` / `region(gpa, dst_in)` annotations, default intersection conservatively ties the returned `Checker`/`PathState` to `&air_in` or temporary branch states.
     - `ArrayList.clone()` carries `region(self)`, so cloning `u64`/`u32`/`Origin` lists from a borrowed `&PathState` into a returned `PathState` propagates `src`'s borrow unless copied via an allocator-parameterized `region(gpa)` helper (`cloneU32List`, `cloneOriginList`, `cloneU64List`).
     - `Allocator.dupe(u8, s)` carries `region(self, m.*)` because `OwnedSlice(u8)` wraps a slice header; annotating `emitDiag` with `region(c_in, msg, note_text.*)` cleanly discharges `note_text` at every static-literal call site.
2. **Whole-Struct `with(move s, ...)` vs Partial Field Moves**:
   - In Gig 0.2, `with(move s, .{ .field = v })` requires `s` to be un-parted; once a `unique` field (`ArrayList`) is moved out (`var f = move s.f;`), `s` must be reconstructed via an explicit struct literal `.{ .f = move f, ... }`. Centralizing those reconstructions in 1-line setter methods on `PathState`, `Checker`, and `Lowerer` kept the main `checkBody` and `rewriteSlice` switches concise.
3. **Unreferenced `Type.zigTypeTag` Return Type in `src/Type.gig`**:
   - Calling `ty.zigTypeTag(ip)` surfaced a latent bug at `src/Type.gig:234` (`std.lang.TypeTag` instead of `std.meta.Tag(std.lang.Type)`). Both `Check.gig` and `Lower.gig` use a local `isPtrType(ty, ip)` helper inspecting `ip.indexToKey(ip.unwrapGigQual(ty.toIntern()))` directly so `src/Type.gig` remains untouched.

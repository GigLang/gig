# Independent Verification and Fix Evaluation of the Fable 5.2 Memory-Safety Audit

Date: 17 December 2026. Auditor: Junie (`gemini-4-carbon`).

Code audited: Gig commit `3f552363` (upstream Zig 0.17.1 snapshot `be248cc1`), independently verifying [`fable5.2-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.md`](fable5.2-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.md) (authored against `704f13e0` / `c464f588`). Line numbers below refer to commit `3f552363`.

## Executive Summary

All **nine memory-safety issues** reported by Fable 5.2 (plus the nested-drop false positive `#10` and the fixed-iteration loop cutoffs in `Fix K`) were **independently verified** both statically in the compiler/standard-library source (`src/`, `lib/std/`) and empirically against `./zig-out/bin/gig` (with all `24` `compile_errors` reproducers unexpectedly compiling with exit code `0`, both `*_dropped_twice.gig` reproducers running destructors twice, both `*_double_free.gig` reproducers crashing with `SIGSEGV` exit `139` in safe code, and `nested_struct_literal_with_owned_fields.gig` failing to compile).

While Fable 5.2's **bug diagnoses** are accurate on `8` of the `9` issues (and partially accurate on `#9`, where the actual AIR escape path for tagged unions differs from the report's diagnosis), **seven of its proposed fixes (`Fix A`, `Fix B`, `Fix C`, `Fix E`, `Fix G`, `Fix H`, and `Fix I`) have soundness holes, compiler-crash siblings, standard-library breakage, or incomplete coverage if implemented as written**:

| Issue | Verification | Fable 5.2 Proposed Fix | Verdict on Proposed Fix |
| :--- | :--- | :--- | :--- |
| **1.** `@TypeOf` bypasses `unsafe` + comptime cache / tuple default leak | **Confirmed** (`5/5` repros + `1` extra vector) | **Fix A**: Remove `is_typeof` bypasses in `Sema.zig` | **Needs Amendment** — `girTypeofBuiltin` and `girTypeofPeer` forget `.unsafe_ctx = block.unsafe_ctx`, breaking `@TypeOf` even *inside* `unsafe`. Only `1` line in `lib/` (`lib/std/mem.gig:2203`) is affected outside `unsafe`. |
| **2.** Branch/switch/loop merges drop newly created field places | **Confirmed** (`SIGSEGV` double-free + `6/6` repros) | **Fix B**: Copy/join missing keys in `PathState` assuming `.initialized` | **Unsound as Written** — (1) `joinPlaces` lacks an `else` branch for `self \ other`, erasing destructors and bypassing `must_consume` on `if (c) move h.buf`; (2) assuming `.initialized` ignores moved ancestors (`if (c) move h else move h.buf` -> double-free), and `Flags.moves` only supports `1` flag per `gig_move`. |
| **3.** Result-location store into `alloc` treated as spill copy | **Confirmed** (`SIGSEGV` double-free + **new compiler panic & double-free sibling**) | **Fix C**: Track `sema.gig_spill_allocs` instead of `is_const_spill` | **Incomplete** — Fixes `.store` path, but misses the rvalue `Scope.LocalVal` sibling (`if (c) { const b = a; }`), which **panics `Check.zig:3530` today** and **double-frees at runtime** without `alloc`/`store`. |
| **4.** Function-pointer coercion ignores `region(...)` | **Confirmed** (`2/2` repros) | **Fix D**: Enforce `ReturnRegionDeps` subtyping in `coerceInMemoryAllowedFns` | **Sound Core; Needs 3 Amendments** — Gate on `dest_ret_ty.containsBorrow(zcu)`, add lattice join in `resolvePeerTypes`, and preserve `is_unsafe` + `return_region_deps` in `girReifyFn` (`@Fn`). |
| **5.** `Io.Writer.Allocating` frees buffer via `&Self` while `written()` is live | **Confirmed** (+ `Reader.Fd`, `Writer.Fixed`, `fs.Dir.Iterator`) | **Fix E**: `checkNoLiveBorrow` on `&T` args where `T` is `interior_mutable` | **Unsound & Breaks `lib/std`** — Misses `w = a.writer(); view = a.written(); w.splatByteAll(...)` because `placeOf(&w) != place(a)`; checking `loans` instead breaks `7` core `Io.Reader` methods and `9` test suites. |
| **6.** `Allocator.dupe` & `Region.dupe` `region(self)` drops element borrows | **Confirmed** (+ `Region.dupe` missing `isAffine(T)` & overflow check) | **Fix F**: `region(self, m.*)` + `has_raw_ops` check + `unsafe region(...)` | **F.1 Good; F.2/F.3 Need Redesign** — `F.2` alone is a no-op when raw ops hide borrow flow; `F.3` hits `19`–`43` `lib/` functions if `region(self.*)` isn't exempted and misses safe wrappers. |
| **7.** `Mutex.init` drops `initial` borrows; `Mutex.release` stashes short borrows | **Confirmed** (`2/2` repros) | **Fix G**: Ban borrows in `T` via `std.meta`, OR make `Mutex` linear (`unique`) | **Replace** — `@typeInfo(unique X)` crashes compiler; banning `_alloc_marker` bans `OwnedSlice`/`ArrayList` in `Mutex`, while allowing `_alloc_marker` leaves scoped-allocator UAF; linear `Mutex` breaks cross-thread sharing. Enforcing `origin.isStatic()` on `release` solves all three. |
| **8.** Comptime-known `unique` value duplicated at runtime | **Confirmed** (+ `4` bypasses) | **Fix H**: Emit `gig_own` on `const x = init;` in `AstGen.varDecl` | **Bypassable in 4 Ways** — Misses tuple destructuring (`const a, const b = ...`), `comptime` parameters, tuple comptime fields, and struct default field values. Enforce at the comptime->runtime boundary instead. |
| **9.** Labeled `switch` `continue :sw` carries local stack ref | **Confirmed** | **Fix I**: Run `checkOriginValidAt` on `switch_dispatch` operand | **Fails 0/2 Reproducers Alone** — For tagged unions with captures, `Sema` passes only the enum tag to `switch_dispatch` (`op_orig == .static`) and stores the union into `operand_alloc`; both fail because `loop_switch_br` never increments `state.depth`. |
| *(Bonus)* **10.** Nested struct literal with `>= 2` owned inner fields rejected | **Confirmed & Root-Caused in AIR** | **Fix J**: Skip `field_place` loan on `gig_drop_projs` | **Needs Amendment** — Inherited parent loans remain on `>= 3` levels / non-`localSlotRoot` slots, and `gig_drop_projs` bloats liveness bitsets. |
| *(Bonus)* **K.** Fixed `16`-pass `loop_switch_br` / `2`-pass `loop` cutoffs | **Confirmed** | **Fix K**: `while (true)` fixed-point iteration | **Sound; Needs 2 Amendments** — Clone `entry_state` in `.loop` (don't mutate `state` on pass 1) and short-circuit `LoanSet.merge` allocations when `b` is a subset of `a`. |

---

## Detailed Verification & Fix Evaluation

### Issue 1 & Fix A — `@TypeOf` Disables `unsafe` Checks and Leaks Forged Values via Comptime Memoization & Reified Defaults

#### Independent Verification
- **Confirmed (`src/Sema.zig:36364`, `7057`, `7499`, `7558`, `9530`, `9648`, `19226`, `19257`, `19438`, `19766`, `36502`, `36539`, `36733`).**
- `requireUnsafe` returns early whenever `block.is_typeof` is `true`, and `analyzeCall` propagates `.is_typeof = block.is_typeof` into inlined comptime callees (`src/Sema.zig:7499`) while memoizing the result in `InternPool` keyed solely on `(func, args)` (`src/Sema.zig:7558`).
- Both escape vectors reported by Fable 5.2 (memoized `comptime forge()` and tuple/anonymous-struct comptime field defaults via `girTupleInit` / `girStructInitAnon` at `src/Sema.zig:19779`, `19455`) are confirmed.
- **Additional escape vector**: Generic function/type instantiation (`fn MakeEvil(comptime _: u8) type`) evaluated first inside `@TypeOf(MakeEvil(0){})` also caches the instantiated type in `InternPool` while `is_typeof` suppresses `requireUnsafe`, exposing declarations like `MakeEvil(0).forged_ref` to safe code.

#### Evaluation of Fix A & Required Amendments
- **Efficiency**: Optimal. Removing `is_typeof` from safety gates is `O(1)`, adds zero compile-time or runtime cost, and avoids polluting `InternPool.Key.MemoizedCall` with an `unsafe_ctx` bit.
- **Standard-library impact**: Across all `216` `@TypeOf(` occurrences in `lib/`, **only `1` single line** is outside `unsafe` while calling an `unsafe` operation: `lib/std/mem.gig:2203` (`try std.testing.expect(@TypeOf(span(sentinel_ptr)) == [:0]u16);`), immediately below an `unsafe { ... }` block at lines `2197–2202`.
- **Critical bug in Fix A as written**:
  In `src/Sema.zig`, both `girTypeofBuiltin` (lines `17615–17628`) and `girTypeofPeer` (lines `17681–17695`) construct `child_block: Block = .{ ... }` **without** copying `.unsafe_ctx = block.unsafe_ctx` (`Block.unsafe_ctx` defaults to `false`; `ensurePostHoc` at line `18249` also omits `.unsafe_ctx = block.unsafe_ctx`).
  If `or block.is_typeof` is removed from `requireUnsafe` without fixing those `Block` initializers, `@TypeOf(raw_ptr.*)` and `@TypeOf(span(sentinel_ptr))` **fail to compile even inside `unsafe { ... }` or an `unsafe fn`**—directly contradicting Fable 5.2's migration note to wrap such `@TypeOf` calls in `unsafe`.
- **Recommended Amendment**:
  1. Remove `block.is_typeof` from `requireUnsafe` (`src/Sema.zig:36364`) and the eight inline `!block.is_typeof` guards.
  2. Add `.unsafe_ctx = block.unsafe_ctx` to `child_block` in `girTypeofBuiltin` (`src/Sema.zig:17623`), `girTypeofPeer` (`src/Sema.zig:17689`), and `ensurePostHoc` (`src/Sema.zig:18257`).
  3. Move `lib/std/mem.gig:2203` inside the `unsafe` block at `lib/std/mem.gig:2197–2202`.

---

### Issue 2 & Fix B — Branch, Switch, and Loop Merges Drop Newly Created Field Places

#### Independent Verification
- **Confirmed (`src/Gig/Check.zig:319–332`, `388–397`).**
- Field places are registered lazily in `state.places` on first projection/move (`agg_field_val` at line `2817`, `consumeIfAffine` at line `1658`). Because `adoptPlaces`, `joinPlaces`, and `mergeChanged` iterate only `self.places` (cloned before the branch), any field place introduced inside a branch, switch prong, `block` break, or loop body is silently discarded on merge, allowing double-moves and double-frees (`SIGSEGV` in `field_moved_in_branch_double_free.gig`).

#### Evaluation of Fix B — Two Soundness Bugs & Complete Alternative
Fable 5.2's Fix B has **two serious soundness bugs** as specified:

1. **Bug 1 — Unidirectional `joinPlaces` erases destructors and bypasses `must_consume`**:
   Look at `PathState.joinPlaces` (`src/Gig/Check.zig:327–332`):
   ```zig
   fn joinPlaces(self: *PathState, other: *const PathState) void {
       var it = self.places.iterator();
       while (it.next()) |kv| {
           if (other.places.get(kv.key_ptr.*)) |ps| kv.value_ptr.* = kv.value_ptr.*.join(ps);
       }
   }
   ```
   When `if (early) release(move h.buf);` (no `else`) is analyzed:
   - `joinArm(state, &then_state, true)` calls `adoptPlaces`, putting `fp_buf -> .moved` into `state.places` (`self`).
   - `joinArm(state, &else_state, false)` calls `joinPlaces(&else_state)`, where `fp_buf` is in `self.places` and **missing** from `other.places` (`else_state`).
   - Line `330` skips `fp_buf` because `other.places.get(fp_buf)` is `null`, and Fix B's proposed loop over `other.places` keys missing from `self.places` also skips `fp_buf`!
   - Consequently, `state.places[fp_buf]` remains **`.moved`** instead of `.maybe_moved`: at scope exit `gig_drop` erases `h.buf`'s destructor (`early == false` leaks `h.buf`) and **allows a `must_consume` field moved in only the `then` branch to silently escape consumption on `else`**.

2. **Bug 2 — Assuming missing keys are `.initialized` + single-flag `Flags.moves` causes a double-free on mixed whole/field moves**:
   Consider valid safe code that moves the whole struct on one path and one field on another:
   ```gig
   const Holder = struct { buf: unique P, other: unique P };
   pub fn mixed(c1: bool, c2: bool) void {
       const h = makeHolder();
       if (c1) {
           takeHolder(move h);
       } else if (c2) {
           takeP(move h.buf);
       }
   }
   ```
   - Even in the 2-way case (`else takeP(move h.buf)`): `then` has `h: .moved` and `fp_buf` absent; `else` has `h: .initialized` and `fp_buf: .moved`. Fix B assumes `fp_buf` was `.initialized` on `then` (ignoring that its ancestor `h` was `.moved`!), producing `fp_buf: .maybe_moved` and `h: .maybe_moved`. At scope exit, `gig_drop(h.buf)` walks `place_parent` (`src/Gig/Check.zig:2461–2474`) and **overwrites `flag_target = h`**. Only `move h` sets `flag(h)`—`move h.buf` does not! When `c1 == false`, `takeP(move h.buf)` frees `h.buf`, `flag(h)` stays `false`, and scope exit **frees `h.buf` a second time (double-free)**.
   - In the 3-way case above (`c1`, `c2`, fallthrough): `h.other`'s drop flag must be set only by `move h`, while `h.buf`'s drop flag must be set by **both** `move h` and `move h.buf`. `Flags.moves` (`AutoHashMapUnmanaged(Air.Inst.Index, u32)` at `src/Gig/Check.zig:487`) can only map each `gig_move` instruction to **one** `u32` flag, so one flag overwrites the other!

#### Complete Alternative for Fix B
1. **Ancestor-aware state lookup (`Checker.effectivePlaceState`)**:
   ```zig
   fn effectivePlaceState(c: *const Checker, state: *const PathState, place: Air.Inst.Index) PlaceState {
       var saw_maybe = false;
       var cur = place;
       while (true) {
           if (state.places.get(cur)) |ps| switch (ps) {
               .moved, .empty => return ps,
               .maybe_moved => saw_maybe = true,
               .initialized => {},
           };
           cur = c.place_parent.get(cur) orelse break;
       }
       return if (saw_maybe) .maybe_moved else .initialized;
   }
   ```
2. **Symmetric merge in `adoptPlaces`, `joinPlaces`, and `mergeChanged`**:
   - `adoptPlaces(gpa, other)`: `self.places.clearRetainingCapacity()`, then insert all entries from `other.places`.
   - `joinPlaces(c, gpa, other)` and `mergeChanged(c, gpa, arena, other)`:
     - Snapshot/update every key `k` in `self.places` lacking an entry in `other.places` by joining `self.places[k]` with `c.effectivePlaceState(other, k)`.
     - For every key `k` in `other.places` lacking an entry in `self.places`, compute `const self_ps = c.effectivePlaceState(self, k)` first (before mutating `self.places`, or snapshot) and insert `self_ps.join(other_ps)`.
     *(Now in the 2-way `if (c1) move h else move h.buf`, `c.effectivePlaceState(&then_state, fp_buf)` is `.moved`, `join(.moved, .moved) == .moved`, and `gig_drop(h.buf)` is statically erased with **zero** runtime flag overhead!)*
3. **Leaf-keyed drop flags + multi-flag `Flags.moves`**:
   - In `gig_drop` (`src/Gig/Check.zig:2458–2494`), set `place_state = c.effectivePlaceState(state, place)` and key `c.flag_of_place` directly on `place` (never overwriting `flag_target` with an ancestor; structs with their own `deinit` already reject partial field moves at line `2452`, so conditional drops on partially-movable structs are always leaf drops).
   - In `Check.run` (`src/Gig/Check.zig:3525–3536`), for each `(place, flag)` in `flag_of_place`, walk `cur = place` up `c.place_parent` and collect consumers from `c.consumers.get(cur)` at every level.
   - Represent `Flags.moves` with an inline single-flag fast path (`union(enum) { one: u32, many: []const u32 }` allocated from an arena or `Flags`-owned buffer when `> 1` leaf flags share one `gig_move`), and in `src/Gig/Lower.zig:328–335` keep the single `.store` rewrite for `.one` and emit a `.block` of `.store`s for `.many`.

---

### Issue 3 & Fix C — Result-Location Copy of `unique` Without `move` (Plus an Unreported Rvalue Compiler Panic & Double-Free Sibling)

#### Independent Verification
- **Confirmed (`src/Gig/Check.zig:2275–2297`).**
- `is_const_spill` treats every `.store` / `.store_safe` into an `.alloc` whose value is not directly wrapped in `.gig_move` or `.gig_freeze` as an address-taking spill (`state.aliases.put(d_idx, v_root)`) rather than a move (`consumeIfAffine`). Result-location expressions (`orelse`, `catch`, `if`, `switch` where one arm constructs into the result pointer and the other copies an existing `unique` binding into it) leave the source `.initialized` while the destination `alloc` gets its own `gig_drop`, running the destructor twice.

#### Evaluation of Fix C — Uncovered Sibling Bug Missed by Fix C
- **What Fix C gets right**: Recording `alloc`s created by `Sema.analyzeRef` (`src/Sema.zig:31707`) in `sema.gig_spill_allocs` (`AutoHashMapUnmanaged(Air.Inst.Index, void)`, cleared in `PerThread.zig:3619`) is `O(1)` and cleanly separates `analyzeRef` spills from result-location `alloc`s (other Sema `alloc` sites such as `unionInit` at `19182`, `finishStructInit` at `19335`, `girTupleInit` at `19826`, and `girGigUniqueUpdate` at `36565` store through field/payload pointers rather than directly into `.alloc`, so they already hit `consumeIfAffine`).
- **Critical sibling hole missed by Fix C (`Scope.LocalVal` rvalue alias path)**:
  Look at `AstGen.varDecl` (`src/frontend/AstGen.zig:3533–3562`): when `!astgen.nodes_need_rl.contains(node)` (for instance, `const b = a;` or `const b: unique P = a;`—note that `AstRlAnnotate` returns `false` for an identifier initializer even *with* a type annotation!), `AstGen` does **not** emit `.alloc` or `.store` at all. It creates a `Scope.LocalVal` binding `b` directly to `%a` and registers a **second** `emitGigDropDefer` on `%a` at `b`'s scope exit!
  We empirically verified **two live bugs** on this path with `./zig-out/bin/gig` that **survive Fix B + Fix C**:
  1. **Compiler crash (`Check.zig:3530` null-pointer unwrap)**:
     ```gig
     const a = make(1);
     if (cond) {
         const b = a;
         _ = b;
     }
     ```
     At the end of `if (cond)`, `b`'s `gig_drop(%a)` marks `then_state.places[%a] = .moved` (`src/Gig/Check.zig:2503`) **without** calling `consumeIfAffine` (so `checker.consumers.get(%a)` is `null`). After the `if`, `%a` becomes `.maybe_moved`, outer `gig_drop(%a)` allocates a drop flag, and `Check.zig:3530` (`checker.consumers.get(place).?.items`) **panics the compiler** (`thread panic: attempt to use null value`).
  2. **Silent runtime double-free**:
     ```gig
     const a = make(1);
     if (c1) {
         take(move a);
     } else if (c2) {
         const b = a;
         _ = b;
     }
     ```
     When `c1 == false` and `c2 == true`, `checker.consumers.get(%a)` is non-null (`[%move_a]` from `c1`), so the compiler does not panic; `b`'s scope exit drops `a` once without setting `flag 0`, and `main`'s scope exit sees `flag 0 == false` and **drops `a` a second time (`D;D;`)**!

#### Complete Amendment for Fix C
Combine `sema.gig_spill_allocs` (for the `.store` path) with an explicit binding-ownership transfer on the `Scope.LocalVal` / capture path:
- In `AstGen.varDecl` (`src/frontend/AstGen.zig:3540–3561`) (and by-value `if`/`while`/`switch` payload captures), emit a lightweight `gig_bind` extended GIR/AIR marker when `!gz.is_comptime` (or whenever `operand_ty.isAffine(zcu)` in `Sema`):
  - If `operand` is already a `.gig_move` instruction (the user wrote `const b = move a;`), `girGigBind` can simply return `operand` (which already created a fresh SSA `Place` and recorded `.gig_move` in `consumers`).
  - Otherwise, when `operand_ty.isAffine(zcu)`, `girGigBind` emits an `Air.Inst` (say `.gig_bind`, lowered identically to `.gig_move` in `Lower.zig` via `forward_map`) that calls `consumeIfAffine` in `Check.zig` and initializes `%bind` as `b`'s distinct `Place`.
  - On unconditional `const b = a;`, `a` is consumed cleanly with zero runtime overhead; on conditional `if (cond) { const b = a; }`, `Check.zig:3531` sees `tags[consumer] == .gig_bind != .gig_move` and emits the exact intended diagnostic (`write 'move a' wherever it is handed on`) instead of crashing or double-freeing!

---

### Issue 4 & Fix D — Function-Pointer Coercion Ignores `region(...)` Annotations

#### Independent Verification
- **Confirmed (`src/Sema.zig:30043–30164`).**
- `ReturnRegionDeps` (`direct: u15`, `deref: u15`, `is_explicit: bool`) is interned and hashed on `InternPool.Key.FuncType`, so `fn (&u64, &u64) &u64` and `fn (a: &u64, b: &u64) region(a) &u64` are distinct types, yet `coerceInMemoryAllowedFns` never inspects `src_info.return_region_deps` or `dest_info.return_region_deps`. Coercing an unannotated or wider-region function to a narrower `region(a)` or `region()` function pointer erases return-borrow provenance in safe code.

#### Evaluation of Fix D & Three Amendments
- **Soundness & Efficiency**: Fable 5.2's subtyping check is `O(params_len)` (`O(1)` bitwise check when annotated) and mathematically sound: a function pointer's `region(...)` is an upper bound on which arguments' borrows may appear in the return value, so `src -> dest` is covariant in the allowed set (`src.direct <= dest.direct` and `src.deref <= dest.direct | dest.deref`, with exact equality when `dest_is_mut`).
- **Three Recommended Amendments**:
  1. **Only enforce when `dest_ret_ty.containsBorrow(zcu)`**: Fable 5.2 writes *"whenever the return type can carry a borrow (or unconditionally when either side has an annotation)"*. Use `if (Type.fromInterned(dest_info.return_type).containsBorrow(zcu))` rather than the unconditional rule: if a generic `fn (a: &u64) region(a) T` is instantiated with `T = u64`, its return value carries no borrows (`computeCallReturnOrigin` at `src/Gig/Check.zig:1824` returns `.static` immediately), so coercing it to `&const fn (&u64) u64` or `&const fn (&u64) region() u64` is completely sound. *(Task handles already ignore `region(...)` at `src/Gig/Check.zig:1837`.)*
  2. **Compute the join in `resolvePeerTypes` (`src/Sema.zig:34153–34160`)**: `resolvePeerTypes` for `.func` (and pointers to `.func`) currently tests only `ty -> cur_ty` and `cur_ty -> ty`. Under Fix D, `const f = if (cond) &pickFirst else &pickSecond;` (where `pickFirst` is `region(a)` and `pickSecond` is `region(b)`) fails with a peer-type conflict because neither is a subtype of the other, even though their least upper bound (`region(a, b)`: `direct = d1 | d2`, `deref = (r1 | r2) & ~(d1 | d2)`) is unique and trivial to synthesize via `ip.getFuncType`.
  3. **Fix `@Fn` / `@typeInfo` round-tripping (`src/Sema.zig:16565`, `20516–20525`)**: During inspection of `return_region_deps`, we found that `girTypeInfo` (`src/Sema.zig:16566`) only exports `.direct` (dropping `.deref` and `.is_explicit`), and `girReifyFn` (`@Fn` at `src/Sema.zig:20516`) drops **both** `fn_attrs.is_unsafe` and `fn_attrs.return_regions`! Wire `.is_unsafe = fn_attrs.is_unsafe` and full `return_region_deps` through `Type.Fn.Attributes` and `girReifyFn`.

---

### Issue 5 & Fix E — `Io.Writer.Allocating` (and Sibling Stdlib Types) Invalidates Borrowed Slices Through `&Self`

#### Independent Verification & Additional Affected Types in `lib/std`
- **Confirmed in `lib/std/Io/Writer.gig:344–443`**: `Allocating.written(&Allocating) []u8` returns a slice into `self.state.ptr`, while both `Allocating.ensureCapacity(&Allocating, ...)` and `Writer` handles returned by `Allocating.writer(&Allocating)` call `growTo`, freeing the old heap buffer behind the live `[]u8` slice. In addition, `Allocating` lacks `pub const unsafe_init = true;`, lacks `pub const interior_mutable = true;`, and stores `allocator: Allocator` inside `*raw State` without `_alloc_marker: [0]&Allocator.VTable = .{}` on `Allocating` itself (allowing `unique Allocating` to outlive a regional/scoped backing allocator—the same missing `_alloc_marker` issue also exists on `ArenaAllocator`, `FixedBufferAllocator`, `StackFallbackAllocator`, `DebugAllocator`, and `MemoryPool` in `lib/std/heap/*.gig`).
- **Three additional types in `lib/std` with the same `&Self` slice-invalidation bug**:
  1. **`std.Io.Reader` + `std.Io.Reader.Fd(N)` (`lib/std/Io/Reader.gig:18–43`, `226–240`)**: Holding `[]u8` from `r.peek()` / `r.take()` / `r.buffered()` across a subsequent `r.fill()` / `r.peek()` / `r.take()` on `r: &Reader` runs `Fd.fillFrom`, which compacts `s.buf` (`moveDown`) and `sysRead`s over the bytes backing the live `[]u8` slice! (`Reader` also lacks `pub const interior_mutable = true;`.)
  2. **`std.Io.Writer.Fixed(N)` (`lib/std/Io/Writer.gig:196–218`)**: Holding `[]u8` from `fx.buffered()` across `fx.reset()` + `w.writeAll(...)` overwrites `fx.buf` in place behind the immutable `[]u8` borrow.
  3. **`std.fs.Dir.Iterator` (`lib/std/fs/Dir.gig:344–428`)**: `it.next(&Iterator)` returns `Entry{ .name: []u8 }` pointing into `self.state.ptr`; a subsequent `it.next()` overwrites that buffer via `linux.getdents64` while the previous `entry.name` borrow is still live! (`Iterator` also lacks `pub const interior_mutable = true;`.)

#### Evaluation of Fix E — Why Fix E Both Fails Its Own Primary Reproducer and Breaks `lib/std`
Fable 5.2 proposes: *"At any call, for each argument `arg` whose type is `&T` (or contains a handle to an `interior_mutable` value) where `T` has `interior_mutable`: call `checkNoLiveBorrow` on the root place of `arg`."*

1. **Unsoundness — Fails on Fable 5.2's own primary test (`writer_allocating_written_then_grow.gig`)**:
   ```gig
   const a = try Writer.Allocating.init(std.heap.page_allocator);
   const w = a.writer();
   try w.splatByteAll('A', 4096);
   const view = a.written();
   try w.splatByteAll('B', 8192); // passes `&w`, NOT `&a`!
   ```
   At `const w = a.writer()`, `w` (`Writer`, a copyable non-affine struct) is its own SSA/`alloc` place `place(w)` whose `origin.loans` contains `place(a)` (`resolveRoot` only follows `aliases`, which is populated only for `make_ptr_const` and `isAffine` types at `src/Gig/Check.zig:2887`). At `const view = a.written()`, `view`'s `origin.loans` contains `place(a)`—**not `place(w)`**. At `w.splatByteAll('B', 8192)`, `placeOf(state, &w)` is `place(w)`. Because `placesOverlap(place(w), place(a))` is `false`, calling `checkNoLiveBorrow` on `placeOf(&w)` **accepts `writer_allocating_written_then_grow.gig` without error**!

2. **Stdlib Breakage — Checking `originOf(arg).loans` instead breaks `lib/std` in `16` places**:
   Suppose we amend Fix E so a call on `&w` checks `checkNoLiveBorrow` on both `place(w)` and every place in `originOf(w).loans` (`place(a)`):
   - **Handle-vs-owner conflict (`9` test suites in `Writer.gig`, `Reader.gig`, `fmt.gig`)**: Because `w = fx.writer()` *itself* carries `loans = { place(fx) }` (`region(self)`) and remains live for subsequent `w.writeAll(...)` calls, calling `fx.buffered()` or `fx.reset()` while `w` is live sees `w` as an active loan on `fx` and **rejects `fx.buffered()` / `fx.reset()`**!
   - **Internal `Io.Reader` breakage (`7` core methods, `8` sites in `lib/std/Io/Reader.gig`)**:
     - `Reader.take` (`lines 345–349`): `const result = try r.peek(n); r.toss(n); return result;`
     - `Reader.peekDelimFrom` (`lines 533–540`): holds `contents = r.buffered()` across read-only `r.capacity()`
     - `Reader.takeDelimiterInclusive` (`543–547`), `takeDelimiterExclusive` (`564–568`), `takeDelimiter` (`572–585`), `takeSentinel` (`588–592`), `discardExclusiveFrom` (`632–648`)
     All `7` hold a `[]u8` slice borrowed from `r` live across `r.toss(...)` or `r.capacity()` and fail to compile under Fix E!

#### Recommended Alternative for Issue 5
Combine **capability-vs-content loan distinction** in `Check.zig` with targeted stdlib cleanup:
1. **Mark all interior-mutable handles/sinks consistently**: Add `pub const interior_mutable = true;` (and `pub const unsafe_init = true;` + `_alloc_marker: [0]&Allocator.VTable = .{}` where missing) to `Io.Writer.Allocating`, `Io.Writer`, `Io.Reader`, and `fs.Dir.Iterator` (plus `_alloc_marker` on the `5` heap allocators in `lib/std/heap/`).
2. **Distinguish handle capabilities from content borrows in `Check.zig`**:
   - Define a type as an *interior-mutable handle* when `gigTypeHasInteriorMutability(ty)` is true (e.g., `Writer`, `Reader`, `Allocating`, `Fixed`, `Fd`, `Dir.Iterator`, `Mutex`), whereas `[]u8` / `&T` (where `T` is plain data) is a *content borrow*.
   - At any call taking `arg` of type `&M` (or by-value `M`) where `M` has `interior_mutable`: check that no **content-borrow holder** (excluding holders whose own type is an interior-mutable handle like `w: Writer` or `r: Reader`!) is live after `cur_inst` with a loan overlapping `{ placeOf(arg) } U originOf(arg).loans`.
   - **Result**:
     - `w = a.writer(); view = a.written(); w.splatByteAll(...)`: `w` has `originOf(&w).loans = { place(a) }`, `view` (`[]u8`) is a content borrow with `loans = { place(a) }` live after `splatByteAll` -> **rejected**!
     - `a.written()` followed by `a.ensureCapacity(...)` or `w.writeAll(a.written())`: **rejected**!
     - `it = dir.iterate(); e1 = try it.next(); e2 = try it.next(); use(e1.?.name);`: **rejected**!
     - `r.take(4)` followed by `r.take(4)` while the first `[]u8` is still live: **rejected**!
     - `w = fx.writer(); try w.writeAll("hi"); expectEqualStrings("hi", fx.buffered()); fx.reset(); try w.writeAll("yo");` (`view` dies before `reset()`/`writeAll()`, while `w: Writer` is an interior-mutable handle rather than a content slice): **accepted** across all `9` test suites!
3. **In `lib/std/Io/Reader.gig`**: Have the `7` internal `take*` / `peekDelimFrom` methods read `r.buf[r.start..r.end]` / call an internal `tossRaw` directly instead of calling public `&Reader` methods while holding `peek()`'s `[]u8` slice (safe because `toss` only advances `start` without compacting `buf`).

---

### Issue 6 & Fix F — `Allocator.dupe` and `Region.dupe` Drop Borrow Lifetimes of Duplicated Elements

#### Independent Verification & Audit of All `80` `region(...)` Annotations in `lib/`
- **Confirmed (`lib/std/mem.gig:3030`, `lib/std/lang.gig:1548`).**
- Exhaustive audit of all **`80` `region(...)` function return annotations across `27` files in `lib/`** confirmed that **only `3`** drop lifetimes of borrows that actually flow into the return value: `Allocator.dupe` (`lib/std/mem.gig:3030`), `Region.dupe` (`lib/std/lang.gig:1548`), and `Mutex.init` (`lib/std/sync.gig:41`, Issue 7).
- **Two additional bugs found in `Region.dupe` (`lib/std/lang.gig:1548`)**:
  1. **Missing `isAffine(T)` guard**: Unlike `Allocator.dupe` (`lib/std/mem.gig:3032`), `Region.dupe` omits `if (std.meta.isAffine(T)) @compileError(...)`, allowing safe code to pass `[]unique P` and bitwise-duplicate `unique` values into a fresh `[]unique P`! *(Note: `std.mem.replaceOwned` at `lib/std/mem.gig:2388` and `std.mem.concat` at `lib/std/mem.gig:2433` also lack `isAffine(T)` guards and should get them too.)*
  2. **Unchecked multiplication overflow**: `items.len * @sizeOf(T)` at `lib/std/lang.gig:1550` lacks the `@mulWithOverflow` check present in `Region.alloc` at line `1538`.

#### Evaluation of Fix F (`F.1`, `F.2`, `F.3`) & Better Design
- **Fix F.1 (`region(self, m.*)` and `region(self, items.*)`)**: Sound, zero-cost, and exact (+ add `isAffine(T)` and `@mulWithOverflow` to `Region.dupe`).
- **Why Fix F.2 is ineffective on its own**: When `c.has_raw_ops` is `true`, raw pointer casts (`@ptrCast(m.ptr)`) sever SSA borrow provenance in `Check.zig`, so `c.return_origin` only sees `self` (`param 0`) and **never records `m` (`param 2`) in `return_origin`**. Thus re-running `checkOriginValidAt(c.return_origin, ...)` at `Check.run` end (`F.2`) still passes on `Allocator.dupe` and `Region.dupe`!
- **Quantified false-positive cost of Fix F.3 (`unsafe region(...)`)**:
  - Across `lib/`, **`16` sound functions** with `unsafe` bodies omit a borrow-capable parameter from `region(...)` (such as `HashMap.get(self, key) region(self.*) ?V`, `ArrayHashMap.get/getEntry/getKey`, `BufMap.get/put/dupeRaw`, `BufSet.insert/remove/copyInto/dupeRaw`, `RawHashMap.*`—where `4` of the `16` are already `pub unsafe fn`, leaving `12` safe-API methods).
  - **Pitfall in F.3 specification**: If F.3 also treats `region(self.*)` (which drops `self`'s outer `&Self` loan while keeping inner element borrows `self.*`) as "narrowing" `self`, **`24` additional container accessor/iterator functions** (`ArrayList.get`, `OwnedSlice.get`, `Deque.at`, `HashMap.Iterator.next`, etc.) are hit (`40` sound functions total!). Conversely, **`4` safe-body wrappers** (`BufSet.cloneWithAllocator`, `BufSet.dupeString`, `static_string_map.fillSortedKeys/Values`) omit parameters *without* `unsafe` in their own bodies by delegating to helpers.
- **Recommended Amendment to Fix F**:
  1. Apply **F.1** (+ `isAffine(T)` and `@mulWithOverflow` in `Region.dupe`).
  2. If adding `unsafe region(...)` (**F.3**), scope the requirement precisely in `Check.run` so it triggers **only** when:
     - `!func_ty.isUnsafeFn(zcu)` (`unsafe fn` is already explicitly `unsafe`),
     - `c.has_raw_ops` is `true` and `rdeps.hasAnnotation()` and `ret_ty.containsDataBorrow(zcu)`, and
     - Some runtime parameter `i` with `param_ty.containsDataBorrow(zcu)` has **neither** `direct` **nor** `deref` bit `i` set in `rdeps` (so `region(self.*)` container projections are **not** penalized, reducing `lib/std` annotations from `40` down to just **`12`** genuine key-lookup / deep-copy methods in `HashMap`, `ArrayHashMap`, `BufMap`, and `BufSet`).

---

### Issue 7 & Fix G — `Mutex.init` Drops `initial`'s Borrows and `Mutex.release` Stashes Short-Lived Borrows via `&Self`

#### Independent Verification
- **Confirmed (`lib/std/sync.gig:41`, `93`).**
- `Mutex.init` has `region(allocator)`, dropping borrows inside `initial: unique T`.
- `Mutex.release(m: &Self, tok: unique LockToken(T), updated: unique T) void` writes `m.cell.value = move updated;` through `&Self` and returns `void`. Because `&Mutex(T)` has no invariant inner lifetime parameter `'b` (`fn sneak(m: &Mutex(&u64))` cannot express that `updated` must outlive the caller's `Mutex` owner rather than the borrow `m`), arbitrary short-lived borrows can be stashed into a long-lived `Mutex`.
- **Additional `Send`/`Sync` issue found in `Mutex(T)` (`lib/std/sync.gig:27`)**: `Mutex(T)` unconditionally declares `pub unsafe fn unsafeSync() void {}` without `pub const SyncRequiresSend = T;` / `SendRequiresSend = T;` (contrast `OwnedBox(T)` / `OwnedSlice(T)` at `lib/std/mem.gig:2868–2871, 2905–2908`), allowing thread-unsync types carrying `_unsync: [0]*raw u8` to cross OS threads via `&Mutex(T)`.

#### Evaluation of Fix G — Critical Flaws in Both Proposed Options
1. **Why Fix G Option 1 (`containsBorrows(T)` via `@typeInfo` in `std.meta`) fails**:
   - **Compiler crash (`WALL`)**: Calling `@typeInfo` on a `unique X` or `frozen X` field type crashes the compiler (`lib/std/testing.gig:154`), and `std.lang.Region` contains only `*raw RegionState` (`is_raw == true`), which `@typeInfo` cannot distinguish from raw pointers without special-casing `Region`.
   - **The `_alloc_marker` Catch-22**: Every owned heap container in `lib/std` (`OwnedSlice`, `OwnedBox`, `ArrayList`, `HashMap`, etc.) embeds `_alloc_marker: [0]&Allocator.VTable` (`!is_raw`):
     - If `containsBorrows(T)` bans all `!is_raw` pointers, **`Mutex(T)` cannot hold `OwnedSlice`, `OwnedBox`, `ArrayList`, `HashMap`, or any heap-allocated data structure!**
     - If `containsBorrows(T)` ignores vtable pointers (`containsDataBorrow`), **`Mutex(OwnedSlice(u8))` is still unsound**: an inner block can allocate `OwnedSlice(u8)` from a short-lived `ArenaAllocator` / `FixedBufferAllocator`, stash it into an outer `Mutex(OwnedSlice(u8))` via `m.release(...)`, destroy the arena at block exit, and trigger **use-after-free** when the outer scope accesses or drops the `Mutex`!
2. **Why Fix G Option 2 (making `acquire`/`release` consume and return `unique Mutex(T)`) fails**:
   - A `unique Mutex(T)` cannot be shared across spawned tasks or threads (`spawn` rejects non-`frozen` `unique` captures at `src/Sema.zig:37015`, and `&frozen Mutex(T)` cannot call a `unique Self` method), **destroying `Mutex(T)`'s entire purpose as a cross-thread synchronization primitive**!

#### Superior Alternative for Issue 7
Keep `&Mutex(T)` shareable across threads **and** allow `OwnedSlice` / `ArrayList` / `HashMap` / `'static` slices inside `Mutex(T)` with **100% soundness**:
1. **Fix `Mutex.init` and `Send`/`Sync` bounds (`lib/std/sync.gig:27, 41`)**: Remove `region(allocator)` (or change to `region(allocator, initial)`), add `_val_marker: [0]T = .{}` to `Mutex(T)`, and add `pub const SyncRequiresSend = T; pub const SendRequiresSend = T;`.
2. **Enforce static-origin stashing at `interior_mutable` write sinks in `Check.zig`**:
   - Any value stored into shared `interior_mutable` state via `&Self` without a lifetime-carrying return (specifically, arguments of type `T` where `T.containsBorrow(zcu) or T.containsTaskHandle(zcu)` passed alongside an `&M` argument where `M` has `interior_mutable` and the return type is `void`—or explicitly marked via `Mutex.release` / a parameter attribute or type marker `pub const static_borrow_sink = true`) must satisfy **`c.originOf(state, arg_ref).isStatic()`** (and `!arg_ty.containsTaskHandle(zcu)`).
   - **Why this strictly dominates both Option 1 and Option 2**:
     - `Mutex(OwnedSlice(u8))` / `Mutex(ArrayList(u8))` allocated from `page_allocator` or top-level `DebugAllocator` has `origin == .static` -> **allowed and shared across threads!**
     - `Mutex(OwnedSlice(u8))` where `release` passes a slice allocated from a short-lived local `ArenaAllocator` / `FixedBufferAllocator` has non-static `origin` -> **rejected at compile time!**
     - `Mutex([]u8)` holding `"static string literal"` (`origin == .static`) -> **allowed**, while stashing `&short_lived_local` or a regional slice (`origin != .static`) in `Mutex.release` -> **rejected at compile time!**
     - If `mtx` was initialized with `Mutex.init(page_allocator, &short_lived)`, `mtx` itself is bounded by `short_lived` (`region(allocator, initial)`), `acquire(m)` ties extracted `&short_lived` to `m` (`region(m)`), and `sneak(m)` cannot replace the inner value with an even shorter `&inner_local` because `&inner_local` is not `.static`!

---

### Issue 8 & Fix H — Comptime-Known `unique` Value Bypasses Move Tracking and Destructors

#### Independent Verification
- **Confirmed (`src/Sema.zig:36433`, `37297`; `src/Gig/Check.zig:1650`).**
- `const p = comptime make(1);` resolves `p` to an interned `Value` (`ref.toIndex() == null`), so `girGigMove` is a no-op, `consumeIfAffine` returns immediately at `ref.toIndex() orelse return`, and `emitGigDropImpl` returns immediately at `if (sema.resolveValue(operand) != null) return;` (meaning an unused `comptime` `must_consume` value also bypasses linearity checks, and a `deinit` type is leaked if unused or dropped twice if passed twice!).

#### Evaluation of Fix H — Four Bypasses & Complete Alternative
Fable 5.2 proposes emitting `gig_own(init)` only for `const x = init;` in `AstGen.varDecl`. That leaves **four trivial bypasses** wide open:
1. **Destructuring bindings (`src/frontend/AstGen.zig:3805`)**:
   `const a, const b = comptime .{ make(1), make(2) }; eat(a); eat(a);`
   `assignDestructure` never calls `varDecl`; worse, line `3805` sets `this_variable_comptime = is_const and value_is_comptime` and emits `.alloc_inferred_comptime`, so every read of `a` folds back to an interned comptime `Value`!
2. **`comptime` function parameters**:
   `fn dup(comptime p: unique P) void { eat(p); eat(p); }` — `p` is never bound with `const`.
3. **Tuple / anonymous-struct comptime fields (`src/Sema.zig:19779`, `27533`)**:
   `const T = @TypeOf(.{ comptime make(1) }); eat((T{})[0]); eat((T{})[0]);` — `struct_type.field_is_comptime_bits` returns the interned default `Value` on every field access!
4. **Struct default field values**:
   `const Box = struct { p: unique P = make(1) };` — every `Box{}` copies the same comptime `unique P`!

#### Complete Alternative for Issue 8
Because any comptime `Value` stored in a type, signature, or comptime slot can be read `N` times, enforce linearity **at the comptime carrier & comptime-to-runtime boundary in `Sema`** (complementing `gig_bind` from Fix C):
1. **Ban repeatable comptime carriers of non-`frozen` affine types** (matching `gigValidateGlobalConst` at `src/Sema.zig:37106`):
   - Reject `comptime` function parameters (`checkParamType`), `comptime` struct/tuple fields (`girStructInitAnon` / `girTupleInit` / struct decl resolution), and struct default field initializers when `!ty.isFrozen(zcu) and ty.isAffine(zcu)`.
2. **Never fold runtime `const` slots to comptime when `isAffine`**:
   - In `Sema.zig:4053` (`resolveComptimeKnownAllocPtr`) and `AstGen.zig:3805` (`assignDestructure`), do not convert a runtime `const` binding of an `isAffine` type into a comptime allocation.
3. **Materialize comptime affine rvalues at the comptime->runtime boundary**:
   - Whenever a `comptime` block/expression (`girBlockComptime` / `reachableExprComptime`) returns a value `ref` into a runtime block (`!parent_block.isComptime() and !parent_block.is_typeof`) with `sema.typeOf(ref).isAffine(zcu)` and `ref.toInterned() != null`, wrap it immediately in `.gig_bind` (`Air.Inst.Index`) at that boundary! Then `const p = comptime make(1);`, `const a, const b = comptime .{ make(1), make(2) };`, `if (comptime makeOpt()) |p|`, and `eat(comptime make(1))` all receive a single runtime SSA `Place` that is both move-checked by `Check.zig` and drop-checked by `emitGigDropImpl`.

---

### Issue 9 & Fix I — Labeled `switch` (`continue :sw`) Carries Local Stack Reference Across Prongs

#### Independent Verification
- **Confirmed (`labeled_switch_continue_carries_local_ref.gig` and direct pointer `sw: switch (&x)` both compile with `rc=0`).**

#### Evaluation of Fix I — Proof That Fix I Alone Fails `0/2` Reproducers
Fable 5.2 proposes adding `target_depth` and `active_regions_at_entry` to `LoopTarget` and calling `checkOriginValidAt(op_orig, lt.target_depth, ...)` at `switch_dispatch` (`src/Gig/Check.zig:3365`).

**Tracing `src/Sema.zig:10642–10675` and `src/Gig/Check.zig:2307, 3273–3390` (and confirming empirically with `./zig-out/bin/gig`) proves that Fix I as written fails on BOTH its own tagged-union reproducer AND direct pointer switches:**
1. **Why `switch_dispatch`'s operand has `op_orig == .static` on `labeled_switch_continue_carries_local_ref.gig`**:
   In `girSwitchBlock` (`src/Sema.zig:10642–10675`), when a labeled switch on `St = union(enum) { start: u32, have: &u64, done }` has runtime payload captures (`gir_switch.any_maybe_runtime_capture == true`), `continue :sw .{ .have = &local }` emits:
   - `store(operand.loop.operand_alloc, .{ .have = &local })` (`line 10643`), and
   - `switch_dispatch(switch_inst, new_cond)` (`line 10670`), where **`new_cond` has type `@TagType(St)` (the enum tag `.have`, which contains zero borrows, so `op_orig == .static`)**!
   Checking `op_orig` at `switch_dispatch` never sees `&local` on tagged-union switches!
2. **Why `.store` (`Check.zig:2307`) AND `switch_dispatch` both miss `&local`**:
   `Check.zig:2307` *already* calls `checkOriginValidAt(val_origin, senv.depth, ...)` on `store(operand_alloc, .{ .have = &local })`! Why didn't it fire?
   - `operand_alloc` was created before `loop_switch_br` at `state.depth == 1` (`senv.depth = 1`).
   - Inside `.loop_switch_br` (`src/Gig/Check.zig:3280–3318`), **`case_state.depth` is never incremented** (`case_state.depth == 1`).
   - Because the prong `.start => |v| { const local: u64 = ...; continue :sw .{ .have = &local }; }` ends in `continue :sw` with no `break` targeting the prong block, `Sema.resolveBlockBody` (`src/Sema.zig:5440`) elides the prong's AIR `.block`, emitting `local`'s `.alloc` directly in `case.body` at `state.depth == 1`!
   - Thus `alloc_depth` (`1`) `> dest_depth` (`1`) is **`false`** in both `.store` and `switch_dispatch`! *(Empirically confirmed: wrapping `local` in a non-elided inner `blk: { ... }` inside the prong already triggers `error: reference to local stack allocation escapes its enclosing scope` today!)*

#### Complete Fix for Issue 9
**Both** halves are required:
1. **Increment prong lexical depth**: In `.loop_switch_br` (`src/Gig/Check.zig:3301, 3311`) and `.switch_br` (`src/Gig/Check.zig:3252, 3262`), increment `case_state.depth += 1` and `else_state.depth += 1` so prong-local `alloc`s get `alloc_depth = entry_state.depth + 1 > senv.depth` (fixing tagged-union switches via `operand_alloc`'s existing `.store` check).
2. **Check `switch_dispatch` operand AND `pointeeValueOrigin`**: Add `target_depth = state.depth`, `active_regions_at_entry`, and `dispatch_pointee_origin: Origin = .static` to `LoopTarget`; at `switch_dispatch` (`src/Gig/Check.zig:3365`), run `checkOriginValidAt` on `op_orig` (and on `try c.pointeeValueOrigin(state, op_ref)` when `op_ty.zigTypeTag(zcu) == .pointer`, merging into `lt.dispatch_pointee_origin` and `entry_state.pointee_origins[op_idx]`), fixing non-capture pointer switches (`sw: switch (&x)`).

---

### Bonus Evaluation: Issue 10 (Fix J) & Loop Fixed-Point Cutoffs (Fix K)

#### Issue 10 & Fix J — Nested Struct Literal With `>= 2` Owned Inner Fields Falsely Rejected
- **Exact AIR Root Cause Confirmed (`src/Sema.zig:37347–37351` + `src/Gig/Check.zig:2767–2790`)**:
  Fable 5.2 noted it could not inspect the rejected AIR to confirm whether Sema already put the intermediate projection into `gig_drop_projs`. Source inspection confirms:
  1. For `const n: N = .{ .inner = .{ .a = ..., .b = ... }, .tag = 7 };` (`operand_is_ptr == 1`), `emitGigDropImpl` emits `%fp_inner = structFieldPtrByIndex(block, src, %n_ptr, 0, N)` **and already inserts `%fp_inner` into `sema.gig_drop_projs` at line `37349`**, then recursively emits `%fp_b`, `gig_drop(%fp_b)`, `%fp_a`, `gig_drop(%fp_a)`.
  2. Because `%fp_inner` has type `&S` (`(&S).containsBorrow(zcu) == true`), `Check.zig:2774` adds `LoanSet.singleton(place(n.inner))` to `%fp_inner`'s origin, and `%fp_inner` is live across `gig_drop(%fp_b)` because `%fp_a` uses `%fp_inner` afterward—triggering `checkNoLiveBorrow` on `place(n.inner.b)`!
- **Bug & Efficiency Improvement in Fix J**:
  - Merely skipping `LoanSet.singleton(field_place)` at `Check.zig:2774/2784` leaves **inherited parent loans** on `orig` (`var orig = c.originOf(state, parent_ref)` at line `2745`) whenever `c.localSlotRoot(p_idx)` is `null` (e.g., behind `optional_payload_ptr` / `unwrap_errunion_payload_ptr`) or across `>= 3` nesting levels, **still falsely rejecting valid code**!
  - Furthermore, `collectHoldersAndScopes` (`src/Gig/Check.zig:675`) currently assigns every `gig_drop_projs` instruction a dense holder bit in `live_after_normal` / `live_after_drop` (`O(N_insts * words_per_set)`).
  - **Better Fix J**: Skip `c.sema.gig_drop_projs.contains(inst)` in `collectHoldersAndScopes` (`Check.zig:675`), skip inserting `inst` into `state.origins` in `struct_field_ptr` (`Check.zig:2788`), and add `if (c.sema.gig_drop_projs.contains(holder)) continue;` alongside `binding_ptrs` in `checkNoLiveBorrow` (`Check.zig:1619`). This is sound at arbitrary depth and shrinks backward-liveness bitsets.

#### Loop Fixed-Point Cutoffs & Fix K (`16` Iterations in `loop_switch_br`, `2` Iterations in `loop`)
- **Termination Proof Verified**: Over a fixed AIR body, `PlaceState` has lattice height `2` (`initialized -> maybe_moved` or `empty -> moved`), `LexicalOrigin` depth/region IDs are drawn from the static set of instructions (`mergeChanged` never increments `entry_state.depth`), and `LoanSet` bitsets are bounded by `num_places` / `num_params`. Monotone `while (true)` fixed-point iteration is guaranteed to terminate.
- **Two Recommended Amendments for Fix K**:
  1. **Do not mutate `state` in place on pass 1 of `.loop` (`src/Gig/Check.zig:3403`)**: Currently `.loop` runs pass 1 directly on `state` and pass 2 on `rs`. Under a `while (true)` fixed-point loop, clone `var entry_state = try state.clone(c.gpa)` (matching `loop_switch_br`), run `checkBody` on a per-pass clone `iter_state` of `entry_state`, and break as soon as `lt.repeat_state == null` or `!try entry_state.mergeChanged(c.gpa, c.arena, rs)` (so non-repeating loops still run in `1` pass).
  2. **Avoid `c.arena` churn in `LoanSet.merge` (`src/Gig/Check.zig:64–75`)**: When `extra.len > 0` (`>= 64` places), `LoanSet.merge` allocates a new slice in `c.arena` whenever `!LoanSet.eql(a, b)`, even if `b` is already a subset of `a` (`(a | b) == a`). Adding a 5-line `b.isSubsetOf(a)` fast path returns `a` with zero allocation during multi-pass state-machine convergence.

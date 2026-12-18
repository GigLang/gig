**Executive Assessment**

Claude Fable 5.2's second-round audit (`doc/audit/fable5.2-on-gemini4carbon-memory_safety-2026.12.17.md`) and prototype patch (`doc/audit/fable5.2-memory_safety-2026.12.17-zig-be248cc1-gig-704f13e0.prototype.patch`) are a **major step forward**: building a working prototype and adding `29` targeted tests (`58` total) validated nearly every structural critique from our review, uncovered **five real sub-issues** (`2b`, `2c`, wider `3b`, `6b`, and `8b`), and corrected three genuine inaccuracies in our prior report.

However, static verification of every hunk in `.prototype.patch` against `src/` and `lib/std/` shows that the patch is **not yet airtight**:

1. **Does it fix everything? — No.** **Four memory-safety / ownership holes remain exploitable in safe code** even with the patch applied:
   - **Critical double-free (`Fixes B & C.2`)** on structs with custom `deinit`, optionals (`?Pair`), error unions, and tagged unions when one path moves the whole value and another path moves or alias-drops a child field (`Check.zig:2452` + `wasDropped` walking only upward).
   - **High-severity use-after-free (`Fix G.1`)** via `Mutex(unique std.lang.Region)` (`std.meta.containsBorrow` checks `T == std.lang.Region`, which is `false` for `unique std.lang.Region`, while `Sema.zig:29732` implicitly coerces `Region -> unique Region`).
   - **Ownership duplication (`Fix H`)** via non-affine comptime carriers (`const ptr = comptime &make(1); eat(ptr.*); eat(ptr.*);`, `const s: []unique P = comptime &.{ make(1) };`, and `fn twice(comptime ptr: &unique P)`).
   - **Ownership duplication & `must_consume` bypass (`Fix H`)** via struct default field initializers (`p: unique P = make(1)`) and single-value array wrappers (`[1]unique Token`).
2. **Does it introduce new issues? — Yes.**
   - **Breaks valid labeled-switch (`continue :sw`) state machines (`Fixes B & C.2`)**: `.store` into `operand_alloc` resets `places[dst_idx] = .initialized` without clearing `state.dropped` or calling `forgetDescendants`, causing false `"use of moved unique value"` and `"bound to another name"` errors on pass `2`.
   - **Breaks valid single-use comptime destructuring (`Fix H`)**: `const a, const b = comptime .{ make(1), make(2) }; eat(move a); eat(move b);` fails with `"unable to resolve comptime value"` because `AstGen.zig:3805` still emits `.alloc_inferred_comptime`.
   - **Degrades diagnostics / `unsafe fn` signatures (`Fixes A, D, H`)**: `H.4` reports errors at `.zero` (function start), `Type.print` omits `unsafe` and `region(...)` on function types, and `@TypeOf(raw_ptr.*)` in `unsafe fn` parameter/return types is rejected.
   - **Proposed `Fix G.2` in Part 2 (`lines 1144–1160`) is unsound as designed**: retro-mutating `L`'s origin is bypassed by `freeze` + two `&Mutex(T)` aliases (`alias1.release`, `alloc.free`, `alias2.acquire` -> `SIGSEGV`).

---

**1. Review of Claude Fable 5.2's Review (`Part 4`)**

**Where Claude Validated & Extended Our Findings**

- **Issue 1 (`Fix A`)**: Confirmed our generic-type memoization escape (`Forged(0).ref`), empirically reproduced `@TypeOf(p.*)` failing *inside* `unsafe { ... }` without `.unsafe_ctx = block.unsafe_ctx` on `girTypeofBuiltin`/`girTypeofPeer`, and confirmed that `lib/std/mem.gig:2203` is the sole affected line across `lib/std`.
- **Issue 2 (`Fix B`)**: Confirmed our mixed whole/field move + shared drop-flag bug, proved it already causes `SIGSEGV` double-frees on today's compiler (`Problems 2b` and `2c`), adopted `effectiveState` + symmetric join + leaf-keyed drop flags + multi-flag `.block` lowering in `Lower.zig`, and added **`Rule 3` (`forgetDescendants`)**, which our sketch missed for loops.
- **Issue 3 (`Fix C`)**: Confirmed the `Scope.LocalVal` inner-rebind compiler panic and silent runtime double-free (`Problem 3b`), expanding it to captures, destructuring, field values, `opt.?`, `@as`, and loops, and enforcing it at `gig_drop` (`C.2`) rather than scattering markers across `AstGen`.
- **Issue 4 (`Fix D`)**: Adopted `dest_ret_ty.containsBorrow(zcu)`, confirmed peer-type resolution (`if (c) &pickA else &pickB`) is a live UAF vector today, and verified `@Fn` / `@typeInfo` drop `is_unsafe` and `return_region_deps` (noting `@Fn` currently aborts in `interpretStdLangType` anyway).
- **Issue 5 (`Fix E`)**: Confirmed `7` `Io.Reader` methods break under a naive `&Self` borrow rule and confirmed `fs.Dir.Iterator.next()` overwrites borrowed slices; replaced the invasive checker rule with a clean library-local `retired` block list in `Writer.Allocating` (`Fix E.1`).
- **Issue 6 (`Fix F`)**: Confirmed `Region.dupe` lacked `isAffine(T)` (`Problem 6b`), confirmed only `3/80` `region(...)` annotations in `lib/std` drop result borrows, added `Fix F.2` so `dupe(u8, tmp)` stays independent of `tmp`, and adopted both of our `F.3` refinements (`p.*` counts as listed; `unsafe fn` calls count alongside `has_raw_ops`).
- **Issue 8 (`Fix H`), Issue 9 (`Fix I`), Issue 10 (`Fix J`), `Fix K`**: Confirmed our comptime bypasses (plus `5` more and zero-sized `unique` `Problem 8b`), empirically verified `Fix I` v1 rejected `0/2` reproducers without prong depth increments, adopted no-origin `gig_drop_projs` for `Fix J`, and adopted both `Fix K` amendments.

**Where Claude Fairly Corrected Our Prior Report**

1. **`_alloc_marker` on `Writer.Allocating` and `lib/std/heap/*` allocators**: `Type.containsBorrow` (`src/Type.zig:372`) already recurses through `*raw` pointers into `State.allocator.vtable` (`&VTable`), so those types already cannot outlive a scoped/regional allocator.
2. **`@typeInfo(unique T)` and `Mutex.SyncRequiresSend`**: `@typeInfo` handles `unique`/`frozen` types without crashing (the `// WALL` comment at `lib/std/testing.gig:154` is stale), and `lib/std/sync.gig:27` already declares `pub const SyncRequiresSend = unique T;`.
3. **Our pure `origin.isStatic()` proposal for `Mutex.release`**: Because `Mutex.acquire(m)` is annotated `region(m)`, the acquired value `v` carries a loan on `m` (`!v_orig.isStatic()`), so requiring `isStatic()` unmodified would have rejected `const tok, const v = m.acquire(); m.release(move tok, move v);` when `T` contains borrows.

**Where Claude's Review Was Mistaken**

- **Struct default field initializers (`p: unique P = make(1)`) — `lines 509–511, 1494`**:
  Claude wrote: *"every `Box{}` is a new value that is built from the initializer, as if `make(1)` were written at each literal. No single value is used twice."*
  Inspection of `src/Sema.zig:19270–19278` (`finishStructInit`) disproves this: `ensureStructDefaultsResolved` evaluates `make(1)` **once** at compile time into `struct_type.field_defaults[i]`, and every `Box{ .n = rt }` copies `.fromIntern(field_default)` into `field_inits[i]` **without** passing through `analyzeBodyInner` or `gigOwnComptimeValue` (see **Hole 4** below).

---

**2. Remaining Soundness Holes in `.prototype.patch` ("Does It Fix Everything?")**

**Hole 1 (Critical — Double-Free in Safe Code): Partial Field Move or Alias-Drop on Custom-`deinit` / Optional / Union Owners When Another Path Moves the Whole Owner (`Fixes B & C.2`)**

Look at `src/Gig/Check.zig:2451–2457` (left untouched by the patch) together with `patch lines 176–182`, `266–296`, and `475–491`:

```zig
const place = c.placeOf(state, idx);
if (!isMoved(state, place) and c.hasMovedDescendant(state, place)) {
    ...
    return c.fail("cannot move a field out of a value of type '{f}': it has a destructor ('deinit') that needs the whole value", .{ty.fmt(zcu)});
}
```

Three behaviors combine into a runtime double-free whenever a single `gig_drop(place)` owns a whole value (`Outer` with custom `pub fn deinit`, `?Pair`, `Error!Pair`, or `union(enum)` with owned struct payload):
1. `isMoved(state, place)` (`src/Gig/Check.zig:1515`) returns `ps == .moved or ps == .maybe_moved` — i.e., **`true` when `place` is `.maybe_moved`**, so `!isMoved(state, place)` evaluates to **`false`** and **completely skips** the partial-move error whenever another branch moved `place` as a whole!
2. `wasDropped(state, place)` (`patch lines 176–182`) walks **only upward** (`c.place_parent`), never downward (`c.place_children`), so inner drops of child fields (`fp_a`, `fp_b` in `state.dropped`) are invisible when `gig_drop(place)` runs on the parent `place`!
3. `Check.run`'s consumer-flag loop (`patch lines 475–491`) also walks **only upward** (`c.place_parent`), so `flag_of_place[place]` is set only by `move o` / `move opt` and **never** by `move o.p` or `if (opt) |pair|`.

**Safe-code double-free #1A (bypasses `Fix B` in 6 lines):**
```gig
const Outer = struct {
    p: unique Buf,
    pub fn deinit(self: unique Outer) void {
        // frees self.p
    }
};

fn boom(c: bool) !void {
    const o = try makeOuter();
    if (c) {
        takeOuter(move o);   // sets flag(o) = true
    } else {
        takeBuf(move o.p);   // frees o.p; flag(o) stays false!
    }
} // boom(false): `o` is .maybe_moved -> `!isMoved` is false -> Outer.deinit(o) double-frees o.p (SIGSEGV)!
```

**Safe-code double-free #1B (bypasses `Fix C.2` via optional/union capture):**
```gig
fn boomOpt(c1: bool, c2: bool) !void {
    const opt: ?Pair = try makeOptPair(); // Pair = struct { a: unique Buf, b: unique Buf } (no custom deinit)
    if (c1) {
        takeOpt(move opt);                // sets flag(opt) = true
    } else if (c2) {
        if (opt) |pair| { _ = pair; }     // drops fp_b and fp_a; `dropped = { fp_a, fp_b }`; flag(opt) stays false!
    }
} // boomOpt(false, true): `wasDropped(opt)` is false -> gig_drop(opt) double-frees BOTH fields!
```

> **Trap to avoid when fixing `Check.zig:2452`**: Do **not** simply replace `!isMoved(state, place)` with `place_state != .moved` while keeping `c.hasMovedDescendant(state, place)`. When `const o: unique Outer = .{ .p = ... };` is built from a struct literal, `fp_p` is in `state.places`; after `if (c) takeOuter(move o);`, `joinPlaces` (`patch line 61`) computes `effectiveState(then, fp_p) == .moved` and writes `state.places[fp_p] = .maybe_moved`, which would make `hasMovedDescendant(state, o)` falsely reject valid whole-value moves! Instead, check a helper `c.hasConsumedOrDroppedDescendant(state, place)` testing whether any proper descendant `kid` of `place` is in `c.consumers` or `state.dropped` (and run it whenever `place_state != .empty`).

---

**Hole 2 (High — Use-After-Free in Safe Code): `Mutex(unique std.lang.Region)` Bypasses `std.meta.containsBorrow` (`Fix G.1`)**

In `lib/std/meta.gig` (`patch lines 975–980`):
```gig
fn containsBorrowDepth(comptime T: type, comptime depth: usize) bool {
    if (depth > 16) return true;
    if (T == std.lang.Region) return true;
    return switch (@typeInfo(T)) { ... };
}
```
- In Gig, `unique std.lang.Region != std.lang.Region` and `frozen std.lang.Region != std.lang.Region` (the exact reason `std.meta.isAffine` at `lib/std/meta.gig:965–966` tests `frozen T == T` and `unique T == T`).
- `@typeInfo(unique std.lang.Region)` unwraps the `unique` qualifier and inspects `Region`'s single field `state: *raw RegionState` (`buf: [*]raw u8`, `cap: usize`, `used: usize`), returning **`false`**!
- Meanwhile, `Sema.coerceInMemoryAllowed` (`src/Sema.zig:29732`: `dest_qual == .unique and src_qual == .none`) allows implicit coercion from `std.lang.Region` to `unique std.lang.Region`!

**Safe-code UAF reproducer:**
```gig
region r_outer {
    const m = try std.sync.Mutex(unique std.lang.Region).init(alloc, r_outer);
    {
        region r_inner {
            const tok, _ = m.acquire();
            m.release(move tok, r_inner); // coerces Region -> unique Region, stashing r_inner!
        } // r_inner exits and frees/unmaps its region backing memory
    }
    const tok2, const dangling = m.acquire();
    const slice = try dangling.alloc(u8, 4096); // UAF / SIGSEGV!
    m.release(move tok2, move dangling);
}
```
- **Fix**: Check `if (T == std.lang.Region or T == unique std.lang.Region or T == frozen std.lang.Region) return true;` in `containsBorrowDepth`.

---

**Hole 3 (Medium — Ownership Duplication): Non-Affine Comptime Carriers (`&unique P`, `[]unique P`, `comptime` Pointer Params) Bypass `Fix H`**

- `gigOwnComptimeValue` (`patch line 634`) exits early on `if (!ty.isAffine(zcu)) return ref;`, and `H.3` (`patch line 586`) only checks `if (arg_ty.isAffine(zcu))` (plus `std.math.cast(u5, arg_idx)` silently skips parameters at index `>= 32`).
- `Type.isAffine` (`src/Type.zig:137–173`) returns **`false`** for `&unique P` and `[]unique P`.
- Inside `comptime`, `Sema.analyzeRef` (`src/Sema.zig:31678`: `const allow_static_uav = block.isComptime() or ...`) interns a static `.uav` pointer `&unique P`. When `const ptr = comptime &make(1);` returns to runtime `main()`, `ptr` stays an interned comptime `Value` (never hitting `validateRuntimeValueEx`), and each `ptr.*` folds at comptime in `analyzeLoad` (`src/Sema.zig:31767`) to `Value(make(1))`, which `gigOwnComptimeValue` wraps in a **distinct** `.gig_move` SSA place on every read:
  ```gig
  const ptr = comptime &make(1);
  eat(ptr.*); // gig_move #1 -> eat 1, deinit 1
  eat(ptr.*); // gig_move #2 -> eat 1, deinit 1 (accepted!)
  ```
  The same bypass works via `const s: []unique P = comptime &.{ make(1) }; eat(s[0]); eat(s[0]);` (which also bypasses `Check.zig`'s ban on indexing `[]unique P`!) and `fn twice(comptime ptr: &unique P) void { eat(ptr.*); eat(ptr.*); }`.
- **Fix**: Define a recursive `Type.containsAffine(zcu)` predicate (looking through non-`frozen` pointers/slices, matching `gigValidateSyncImpl` at `src/Sema.zig:37038`), reject `comptime` parameters (at any `arg_idx` via `fn_gir_info` as well as `func_ty_info`) and comptime-evaluated rvalues entering runtime blocks when their type `containsAffine(zcu)` (`!ty.isAffine(zcu)`), or block `.uav` creation on `operand_ty.isAffine(zcu)` even in `block.isComptime()` unless inside `@TypeOf`.

---

**Hole 4 (Medium — Ownership Duplication & `must_consume` Bypass): Struct Default Field Initializers & `[1]unique Token` Arrays (`Fix H`)**

1. **Struct default field values (`src/Sema.zig:19270–19278`)**:
   ```gig
   const Box = struct { p: unique P = make(1), n: u32 };
   pub fn bad(x: u32) void {
       const b1: Box = .{ .n = x };
       const b2: Box = .{ .n = x + 1 };
       eat(move b1.p); // eat 1, deinit 1
       eat(move b2.p); // eat 1, deinit 1 (single comptime `make(1)` destroyed twice!)
   }
   ```
   And if `P` has `pub const must_consume = true` and `Box` is never instantiated (or `.p` is explicitly provided), the default `make(1)` value is silently dropped at comptime without ever being consumed. Reject `struct_type.field_defaults[i] != .none` when `field_ty.isAffine(zcu)` in `src/Sema/type_resolution.zig` (or `ensureStructDefaultsResolved`).
2. **Zero-sized `unique` wrapped in a fixed array (`patch line 641`)**:
   `gigOwnComptimeValue` only rejects `.one_possible_value` when `ty.unwrapGigQual(zcu).zigTypeTag(zcu)` is `.@"struct", .@"union", .@"enum"`. For `[1]unique Token` returned from `comptime` (`const a = comptime issueArr();`), `classify(zcu)` is `.one_possible_value` while `zigTypeTag` is `.array`, hitting `else => return ref` and bypassing `H.4`. Check recursively whether `.one_possible_value` contains any affine struct/union/enum (or reject zero-sized `must_consume`/`deinit` types directly during layout resolution).

---

**3. New Issues & Regressions Introduced by `.prototype.patch`**

1. **False Positive on Valid `sw: switch` (`loop_switch_br`) State Machines (`Check.zig:2355` vs `patch lines 227–230`)**:
   - `checkBody` clears `state.dropped` and calls `forgetDescendants` only when visiting the root instruction (`patch lines 227–230`).
   - In a labeled switch with captures (`sw: switch (St{ .step = init_pair })`), `Sema` emits `operand.loop.operand_alloc` **before** `loop_switch_br` (`src/Sema.zig:10643`) and re-initializes it with `.store` on `continue :sw .{ .step = makePair() }`.
   - Because `.store` (`Check.zig:2355`) sets `state.places.put(c.gpa, dst_idx, .initialized)` **without** calling `_ = state.dropped.remove(dst_idx)` or `c.forgetDescendants(state, dst_idx)`, moved field states (`fp_a: .moved`) and `dropped` entries on `%operand_alloc` leak across `continue :sw` into pass `2`, falsely rejecting valid state machines with `"use of moved unique value"` or `"bound to another name in an inner block"`.
   - **Fix**: Add `_ = state.dropped.remove(dst_idx); c.forgetDescendants(state, dst_idx);` right next to `try state.places.put(c.gpa, dst_idx, .initialized);` at `src/Gig/Check.zig:2355`.

2. **Breaks Valid Single-Use Comptime Tuple Destructuring & Aligned Constants (`AstGen.zig:3805, 3576` + `Fix H`)**:
   - `const a, const b = comptime .{ make(1), make(2) }; eat(move a); eat(move b);` is valid Gig code, yet the patch rejects it with `"unable to resolve comptime value"` because `AstGen.assignDestructure` (`src/frontend/AstGen.zig:3805`) sets `this_variable_comptime = is_comptime or (is_const and value_is_comptime)` and emits `.alloc_inferred_comptime`, which clashes with `gigOwnComptimeValue`'s runtime `.gig_move` instruction.
   - **Fix**: In `AstGen.zig:3805` (and `3564`), only force `.alloc_inferred_comptime` when `gz.is_comptime` or `full.comptime_token != null` (not merely `tree.nodeTag(rhs) == .@"comptime"`), and in `Sema.zig:4053` (`resolveComptimeKnownAllocPtr`) gate constant-folding of `.inferred_alloc` on `!final_elem_ty.isAffine(zcu)`.

3. **Proposed `Fix G.2` in Part 2 (`lines 1144–1160`) Is Unsound — Do Not Implement As Written**:
   - `G.2` proposes adding `originOf(v)` to `slot_origins[L]` when `m` is a reference to a local `Mutex` `L`. In Gig, `unique Mutex(Holder)` can be frozen (`const fmtx = freeze mtx0;`, which has no `gig_drop`) and aliased before `release`:
     ```gig
     const mtx0 = try Mutex(Holder).init(alloc, .{ .s = "static" });
     const fmtx = freeze mtx0;
     const alias1: &Mutex(Holder) = &fmtx;
     const alias2: &Mutex(Holder) = &fmtx; // `fmtx` is dead after this line
     {
         const buf = try alloc.alloc(u8, 4096, 7);
         const tok, _ = alias1.acquire();
         alias1.release(move tok, .{ .s = buf.asSlice() }); // `alias1` is dead after this line
         alloc.free(u8, move buf); // neither `fmtx` nor `alias1` is live here -> ACCEPTED!
     }
     const tok2, const h2 = alias2.acquire(); // reads freed `buf` via `alias2` -> SIGSEGV!
     ```
   - **Sound design for `G.2` (if lifting `G.1`'s container ban later)**: Never retro-mutate `L`'s origin after shared `&Mutex` aliases can exist. Instead, fix `Mutex(T)`'s borrow bound at `init(allocator, initial)` (`region(allocator, initial)`), annotate `acquire(m: &Self)`'s payload or check at `m.release(tok, updated)` that `originOf(updated)` — after stripping the lock's direct loan on `place(m)` (and `m`'s stack-slot depth when `!T.containsDataBorrow(zcu)`) — is a **subset** of `originOf(mtx)` (or `.static` when `m`'s owner origin is unknown). That permits `Mutex(OwnedSlice(u8))` / `Mutex(ArrayList(u8))` and `m.release(move tok, move v)` while blocking short-lived arenas and `alias1`/`alias2` stashing.

---

**4. Concrete Improvements to the Patch**

1. **Update `holderDropStillActive` to use `effectiveState` (`src/Gig/Check.zig:1589–1595`)**:
   `holderDropStillActive` still queries `state.places.get(place)` directly; if an enclosing struct was moved (`state.places[parent] = .moved`), a previously registered field place still has `.initialized` in `state.places`, falsely keeping a borrow alive across `gig_drop`. Replace `state.places.get(place)` with `const ps = c.effectiveState(state, place); return ps == .initialized or ps == .maybe_moved;`.
2. **Avoid unnecessary buffer retirement in `Writer.Allocating.written()` (`lib/std/Io/Writer.gig`, `patch line 870`)**:
   Check `if (self.state.len == 0) break :blk &.{};` **before** setting `self.state.viewed = true`. Otherwise calling `a.written()` when `len == 0` (including inside `toOwnedSlice` or after `clearRetainingCapacity`) needlessly marks an allocated block as `viewed` and retains it on the next growth. In `toOwnedSlice`, when `!self.state.viewed` and `len == cap` (or `cap == 0`), the existing buffer could also be transferred directly instead of allocating and copying a second time.
3. **Eliminate per-move heap allocations in `Flags.moves` (`src/Gig/Check.zig`, `patch line 125`)**:
   Changing `Flags.moves` to `AutoHashMapUnmanaged(Air.Inst.Index, ArrayListUnmanaged(u32))` does a separate `gpa` heap allocation for every flagged `gig_move`, even though `99%+` of moves set exactly `1` flag. Use `union(enum) { one: u32, many: std.ArrayListUnmanaged(u32) }` to keep single-flag moves zero-allocation.
4. **Clear loop drop flags on place definition (`src/Gig/Lower.zig`)**:
   Include the 3-line `Lower.zig` fix noted in Claude's Part 1 (`lines 653–667`): emit `store(flag, false)` when the flagged place is defined so an early `continue` after `move h` in iteration `0` cannot leave `flag == true` and skip iteration `1`'s destructor.
5. **Diagnostics, `unsafe fn` signatures, and liveness bitsets**:
   - Pass `gir_inst` (or `block.src(.{ .node_offset_... })`) into `gigOwnComptimeValue` in `analyzeBodyInner` (`src/Sema.zig:2020`) instead of `block.nodeOffset(.zero)`.
   - Set `.unsafe_ctx = is_unsafe` when evaluating parameter and return types of an `unsafe fn` so `unsafe fn get(p: *raw const T) @TypeOf(p.*)` continues to compile.
   - Print `unsafe ` and `region(...)` in `Type.print` (`src/Type.zig:1351–1399`), and consider synthesizing the `ReturnRegionDeps` lattice join (`d1 | d2`, `(r1 | r2) & ~(d1 | d2)`) in `resolvePeerTypes`.
   - Skip `c.sema.gig_drop_projs.contains(inst)` in `collectHoldersAndScopes` (`src/Gig/Check.zig:675`) to shrink the `O(N_insts * words_per_set)` liveness bitsets on nested structs, and implement `Fix K` so `.loop` and `.loop_switch_br` iterate to fixed point instead of cutting off at `2` / `16` passes.
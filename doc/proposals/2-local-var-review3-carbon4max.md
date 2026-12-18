# Third review of Claude's audit and plan v6: local `var`

| | |
|---|---|
| Subject | [2-local-var-review3-fable5.2.md](2-local-var-review3-fable5.2.md) (S1, corrections to v5, D1, D2) and [2-local-var-revised3-fable5.2.md](2-local-var-revised3-fable5.2.md) (plan v6), both by Claude Fable 5.2, 2026-12-18 |
| Earlier documents | v1 [2-local-var-initial-carbon4max.md](2-local-var-initial-carbon4max.md); reviews [1](2-local-var-review-fable5.2.md), [response 1](2-local-var-review-carbon4max.md), [2](2-local-var-review2-fable5.2.md), [response 2](2-local-var-review2-carbon4max.md); plans [v2](2-local-var-revised-fable5.2.md), [v3](2-local-var-revised-carbon4max.md), [v4](2-local-var-revised2-fable5.2.md), [v5](2-local-var-revised2-carbon4max.md) |
| Result | Plan v7: [2-local-var-revised3-carbon4max.md](2-local-var-revised3-carbon4max.md) |
| Reviewer | Gemini 4 Carbon |
| Date | 2026-12-18 |
| Compiler state | `136dadbd` (`ZIR` $\to$ `GIR` rename; line numbers match `c79effb9`) |
| Evidence | Reading of the sources only (`src/`, `lib/`, `test/`). Nothing was compiled or run. |

## 1. Verdict

1. **Every finding and correction in Claude's third review (`2-local-var-review3-fable5.2.md`) holds up on reading the code.**
   - **S1 (`R8`, `X3c`)** is a genuine blocking soundness defect in every plan from v2 through v5. Unmoved copies of owned values rely on *"a moved place stays moved"*; re-initializing a variable on assignment (`O2`) revives second names unless `X3c` rejects assignments while any second name of an overlapping place is still live.
   - **Corrections 2.1, 2.2, 2.3, and 2.5** are all right: `ever_borrowed` in `AstGen` follows source order rather than execution order in loops, so removing `A4` is the right call (`2.3`); field pointers record their canonical `fieldPlace` in `ptr_place` rather than `aliases` (`2.1`); `continue :sw` stores into `operand_alloc` without re-running `alloc` (`2.2`); and keeping every runtime non-`@TypeOf` `inlineCall` block makes stripped and unstripped builds identical (`2.5`).
   - **Decision `D1` (`P3` = Build + Change)** is right: the `Ring` counterexample (`review3`, 7.1) proves that `with`'s `containsRawPtr` check protects cross-field invariants on owned structs whose private raw-pointer field prevents external literal construction today.
   - **Header discipline** (stating *"reading of the sources only"* and keeping Section 12's explicit assumption list) is adopted.
2. **Reading the exact compiler paths that plan v6 (`2-local-var-revised3-fable5.2.md`) relies on—including the new `X3c` filter and the newly added `D2` (`U1–U3`) raw-pointer door—turned up five remaining safety and correctness gaps (`V6-G1` through `V6-G5`):**
   - **`V6-G1` (Blocking — Stage A heap use-after-free & Stage B data race in `X3c`):** `Stage A.4` (`revised3:531–533`) tells `X3c` to leave out *"the slot of the variable and the pointers into it (`local_slot_root`): those carry loans and belong to X3a"*. In `Check.zig`, taking `&` of an rvalue or `LocalVal` (`Sema.zirRef`, `Sema.zig:31910–31924`) creates a spill slot `alloc_spill` in `gig_spill_allocs` and a `make_ptr_const` pointer `ptr_spill` that is registered in **both `binding_ptrs` (`Check.zig:3014`, exempting it from `X3a`) and `local_slot_root` (`Check.zig:3026`, pointing to `alloc_spill`)**. Leaving out `local_slot_root` skips `alloc_spill` and `ptr_spill` in `X3c` too, so `const r: &unique Buf = &(@as(unique Buf, x)); x = Buf.init(a); use(r.asSlice());` frees `x` in `O1` and reads freed memory in safe Stage A code.
   - **`V6-G2` (Blocking — Double free in today's compiler missed by `Stage A0.2` and `I1`, plus `X3c` bypass on fields):** `Stage A0.2` (`revised3:474–477`) switches `resolveRoot` to `placeOf` only on payload *pointers* and `try_ptr`. Value field reads `.agg_field_val` (`Check.zig:2972–2973`) also put their canonical `fieldPlace` in `ptr_place` without an `aliases` entry, yet `.optional_payload` / `.unwrap_errunion_payload` (`Check.zig:3005, 3046`) and `is_const_spill` (`Check.zig:2426`) still call `state.resolveRoot`, linking `if (s.opt) |v|` and `s.buf.append(1)` (after an earlier `&s.opt` / `&s.buf`) to a non-place `.agg_field_val` instruction (`agg2 != fp1`). That double-frees `s.opt` / `s.buf` in safe code today, bypasses `X3c` (`placesOverlap(agg2, slot_s) == false`), and slips past v6's `I1` (which checks only moving `.load`s and only whether `aliases` is non-empty, not whether the target is a registered place).
   - **`V6-G3` (Blocking — Safe-code immutability bypass today and in Stage A):** Plan v6 assumes *"every pointer cast requires `unsafe` (`Sema.zig:22276`)"* (`review3:435`, `revised3:303`). That holds for `ptrCastFull`, **not** for standalone `@constCast` or `@volatileCast` (`AstGen.zig:9328–9341` $\to$ `Sema.girPtrCastNoDest`, `Sema.zig:22879–22911`), which omits `requireUnsafe` entirely and turns `&T` / `[]T` into a mutable non-raw `*T` / `[]mut T` in safe code. In addition, `girMemcpy` (`Sema.zig:25105`) and `girMemset` (`Sema.zig:25368`) omit `requireUnsafe` even on raw pointers. Thus `@memset(@constCast(&x), 0)` and `@memcpy(@constCast(&x), &y)` compile in safe code without `unsafe` both today and in Stage A (even after `P2` removes `p.* = v`).
   - **`V6-G4` (High — Four lowering defects in `D2` / `U1–U3` `@ptrCast(&place)`):** (a) Resolving the root of `&place` to a mutable `.alloc` slot in `Sema` lets `Type.fieldPtrType` (`Type.zig:3643–3655`) produce mutable pointers (`is_const = false`) for slice `.len`/`.ptr`, union fields `u.a`, and `frozen` `var` fields unless `Sema` validates `P2` on every step of `&place`; (b) `@ptrCast(&words)` to `[]raw U` (`Sema.zig:22852–22865`) emits `.ptr_cast` + `.slice`, and `is_make_ptr_const` (`Check.zig:3010–3012`) currently lacks `res_ty.isConstPtr(zcu) and !res_ty.isRawPtr(zcu)`; (c) `AstGen.ptrCast` runs even when `flags.ptr_cast` is false (`@alignCast(&x)`) and marks `V3` before `Sema` knows whether the destination is `*raw U` or safe `&U` (`const r: &U = @ptrCast(&x);`); and (d) skipping `.ptr_cast` before line `3002` (`checkNotMoved`) misses moved struct fields (`consume(move s.f); @ptrCast(&s.f)`).
   - **`V6-G5` (Medium — Aligned `var` slots in `girAllocExtended` & interned constants in `Stage A0.6`):** `Stage A.3` (`revised3:516`) records `var` slots in `alloc_mut` and `alloc_inferred_mut` but omits `Sema.girAllocExtended` (`Sema.zig:3382–3467`, `!small.is_const`), leaving `var buf align(16): ...` treated as `const` (`binding_ptrs` exempts `&buf`); and `Check.zig:2492`'s `val_ref.toIndex() != null` guard must be removed in `Stage A0.6` (not deferred to `Stage A.4`) so `continue :sw .done` on an owned union re-initializes `operand_alloc` and resets its drop flag.

| # | Area | Finding | Effect | Severity |
|---|---|---|---|---|
| S1, 2.1–2.5, D1 | Claude's review3 | Second names (`X3c`), removing `A4`, `placeOf`, `continue :sw` flags, keeping `inlineCall` blocks, `P3` = long form | Confirmed by reading `src/` | adopt (with refinements below) |
| V6-G1 | `revised3:531–535`; `Sema.zig:31910`, `Check.zig:2365, 3014, 3026` | `X3c` excludes all `local_slot_root` entries, skipping `gig_spill_allocs` slots and their `binding_ptrs` | `&(@as(unique Buf, x))` before `x = e` frees `x` and reads freed heap memory in safe Stage A code; breaks `&b` on destructorless `unique` types and Stage B `spawn` | blocking |
| V6-G2 | `Check.zig:2426, 3005, 3046, 1785`; `revised3:203, 474` | `.optional_payload` / `.unwrap_errunion_payload` and `is_const_spill` call `resolveRoot` instead of `placeOf` on `.agg_field_val`; `I1` checks only `.load` | Double free today on `if (s.opt) \|v\| consume(move v)` and `s.buf.append(1)` after `&s.field`; bypasses `X3c` and `I1` | blocking |
| V6-G3 | `Sema.zig:22879, 25105, 25368`; `revised3:303` | `girPtrCastNoDest` (`@constCast`/`@volatileCast` alone) and raw `@memcpy`/`@memset` never call `requireUnsafe`; `@constCast` makes non-raw `*T` | `@memset(@constCast(&x), 0)` mutates `const`s, borrowed `var`s, `unique` values, and `spawn` data in safe code | blocking |
| V6-G4 | `Type.zig:3643–3655`, `Sema.zig:22852`, `AstGen.zig:9238`, `Check.zig:3002, 3010` | `U1` (`@ptrCast(&place)`) bypasses `P2` on mutable slots, mis-handles `[]raw U`, suppresses `V3` on safe casts, and can skip `checkNotMoved` on fields | `@ptrCast(&s.len)` / `&u.a` / `&frozen_var.x` allowed without `@constCast`; unused-var check missed on `@ptrCast(&x)` to `&U`; moved-field raw pointer allowed | high |
| V6-G5 | `Sema.zig:3382–3467`, `Check.zig:2492`, `Lower.zig:708` | `girAllocExtended` (`var x align(N)`) omitted from `Stage A.3`; `val_ref.toIndex() != null` deferred past `Stage A0.6` | Aligned `var` treated as `const` (`&x` exempt from `X3a`/`C1`); `continue :sw .done` skips re-init and flag reset in `Stage A0` | medium |

---

## 2. Verification of Claude's Round 3 findings and decisions

- **`S1` / `R8` / `X3c` (`review3`, Section 3):** Confirmed. Reading `Check.zig:2427, 2527, 2967, 2973, 3046` confirms that unmoved affine reads share the underlying place and rely on `.moved` being monotone for the lifetime of all names. `O2` breaks monotonicity when a variable is reassigned; `if (opt) |v| { opt = null; consume(move v); }` and `switch (state) { .reading => |buf| state = .{ .done = buf.len() }, ... }` would both destroy the payload in `O1` and then read or destroy `v`/`buf` a second time without `X3c`.
- **Corrections to v5 (`review3`, Section 2):**
  - `2.1` (`placeOf` on payload pointers): Confirmed at `Check.zig:2916` vs `3005`. *(See `V6-G2` for the matching value and spill sites at `Check.zig:2426` and `3005`.)*
  - `2.2` (`continue :sw` dispatch store): Confirmed at `Sema.zig:10426–10433, 10693` and `Check.zig:2492–2498`. *(See `V6-G5b` for `continue :sw .done` when `toIndex() == null`.)*
  - `2.3` (removing `A4`): Confirmed. In `while (true) { if (!first) { pair = .{ .x = p.y, .y = p.x }; break; } p = &pair; first = false; }`, `AstGen` lowers `pair = ...` before seeing `p = &pair`, so `!ever_borrowed` is unsound. Removing `A4` completely is cleaner and makes `W5` uniform.
  - `2.5` (`inlineCall` block & `tail return`): Confirmed at `Sema.zig:7509–7514, 7612` and `Sema.zig:5525–5594`. Passing `!block.isComptime() and !block.is_typeof` as the retention flag to `resolveAnalyzedBlock` while letting `!strip` choose `.dbg_inline_block` vs `.block` keeps identical `Check.zig` block depth in stripped and unstripped builds. And text-searching all 52 `tail return` occurrences in `test/` and all 542 in `lib/` found none with a conditionally moved owned local.
- **Decision `D1` (`P3` = Build + Change, `review3`, Section 7.1):** Confirmed at `Sema.zig:36707–36716` and `36954–36969`. A plain (`copy`) struct's fields can all be copied into a struct literal outside its defining file whenever `gigRequireSafeContainerInit` allows the literal, whereas an owned struct with a private raw-pointer-bearing field (`Ring` holding `unique Buf`) cannot be built by literal outside its file and is protected by `with`'s `containsRawPtr` check today. Matching `P3` to the long form (`with` when stepping through an owned struct, literal when stepping through a plain struct) preserves today's exact encapsulation boundary.
- **Decision `D2` (`U1–U3`: `@ptrCast(&place)` in `unsafe` code, `review3`, Section 7.2):** Good design choice—avoiding both implicit `&T -> *raw T` coercion and new syntax while replacing 54 `@ptrCast(@constCast(&local))` sites once locals become `var`. Its compiler specification in `Stage A.2–A.4`, however, needs the four fixes in `V6-G4` (plus `Stage A0`'s `V6-G3`).

---

## 3. Five safety and correctness gaps in plan v6 (`2-local-var-revised3-fable5.2.md`)

### 3.1 V6-G1 (Blocking): `X3c`'s `local_slot_root` exclusion skips `gig_spill_allocs` slots and their `binding_ptrs`, causing Stage A use-after-free

Plan v6 specifies `X3c` in `Stage A.4` (`revised3:531–535`, matching `review3:293–295`) as:

> *"At a commit to `P` the checker walks the instructions that name a place overlapping `P` (`aliases`, `ptr_place`). It leaves out the slot of the variable and the pointers into it (`local_slot_root`): those carry loans and belong to X3a. It rejects if one of the rest is live after the commit, in normal use or by a drop marker."*

Trace what `Sema.zirRef` (`src/Sema.zig:31910–31924`) and `Check.zig` actually record whenever `&` (or a reference receiver) is applied to an owned rvalue copy or a `LocalVal` second name:

1. `Sema.zirRef` (`31910–31924`) emits `alloc_spill = .alloc(*unique T)` (adding `alloc_spill` to `sema.gig_spill_allocs`), `.store(alloc_spill, copy_val)`, and `ptr_spill = .ptr_cast(&unique T, alloc_spill)`.
2. At `.alloc` (`Check.zig:2365–2366`), `alloc_spill` gets **`c.local_slot_root.put(alloc_spill, alloc_spill)`** and **`c.binding_ptrs.put(alloc_spill, {})`**.
3. At `.store` (`Check.zig:2422–2430`, `is_const_spill`), `state.aliases.put(alloc_spill, slot_x)` links `alloc_spill` to `slot_x`, with `loans = {}`. **`copy_val` has no further uses if no `gig_drop` was emitted for `copy_val`.**
4. At `ptr_spill = .ptr_cast(&unique T, alloc_spill)` (`Check.zig:3010–3014, 3026, 3046`), `is_make_ptr_const` is **`true`** (`tag == .ptr_cast and tags[alloc_spill] == .alloc` with equal child type). Therefore `ptr_spill` gets:
   - **`c.binding_ptrs.put(ptr_spill, {})`** (`3014`) $\implies$ **`X3a` (`Check.zig:1748`) unconditionally skips `ptr_spill`!**
   - **`c.local_slot_root.put(ptr_spill, alloc_spill)`** (`3026`) $\implies$ **`X3c`'s `local_slot_root` filter skips `ptr_spill` (and `alloc_spill`) too!**
   - `state.aliases.put(ptr_spill, slot_x)` (`3046`).

Two safe Stage A programs exploit the resulting blind spot between `X3a` and `X3c`:

```gig
// 1. Heap use-after-free in safe Stage A code via unnamed rvalue spill:
var x: unique Buf = Buf.init(a);
const r: &unique Buf = &(@as(unique Buf, x)); // `@as(...)` is an unnamed expression: no `gig_drop`!
                                              // `load_x` dies at `.store(alloc_spill, load_x)`.
x = Buf.init(a);                              // O1 destroys old `x` (frees heap buffer)!
                                              // X3a skips `ptr_spill` & `alloc_spill` (`binding_ptrs`).
                                              // X3c skips `ptr_spill` & `alloc_spill` (`local_slot_root`),
                                              // and `load_x` is dead!
use(r.asSlice());                             // USE-AFTER-FREE of the freed buffer!

// 2. Duplicate live owner on a destructorless `unique` type (`Sema.zig:37541` emits no `gig_drop`):
const Token = struct { id: u64, bytes: [64]u8 };
var tok: unique Token = makeToken(1);
const b = tok;                                // `AstGen.ref_table` (`13758`) spills `load_tok` here;
                                              // `emitGigDropImpl` (`37541`) returns without `gig_drop`.
tok = makeToken(2);                           // `load_tok` is dead; `ptr_b` & `alloc_spill` skipped by both!
readToken(&b);                                // `b` survives the assignment!
```

In Stage B (`C2`), `spawn worker(r, io)` followed by `x = Buf.init(a)` inside `scope(io)` likewise passes both `X3a` and `X3c`, creating a concurrent data race and use-after-free.

**Two-part fix (`X3c`, `Stage A.4`):**
1. Leave out **only** instructions whose `localSlotRoot` is the **root slot of `P` itself**—specifically `inst == root_slot_of_P` and any `inst` with `c.localSlotRoot(inst) == root_slot_of_P and !c.binding_ptrs.contains(inst)`. Spill slots (`localSlotRoot(inst) == alloc_spill != root_slot_of_P`) and their `binding_ptrs` (`ptr_spill`) stay in `X3c`'s walk; both are already liveness holders (`Check.zig:726`), so `r` / `&b` keeping `ptr_spill` live across `x = ...` is rejected immediately, while in-loop `const b = x; inspect(&b); x = next(move b);` still passes because `clearHolderInst` (`Check.zig:1144`) clears both `ptr_b` and `alloc_spill` at their definitions inside the loop body.
2. In `X3c`, test **`isLiveAfterNormal(commit, inst) or isLiveAfterDrop(commit, inst)`** directly—do **not** gate `isLiveAfterDrop` on `holderDropStillActive(state, inst)` (`Check.zig:1752`). On `const b = x; consume(move b); x = e;` (`review3:273`), `slot_x` is `.moved` just before `x = e`, so `holderDropStillActive` (`1722`) would return `false` even though `O2` is about to reset `slot_x` to `.initialized` and re-arm `b`'s scope-exit `gig_drop`.

---

### 3.2 V6-G2 (Blocking): `.optional_payload` / `.unwrap_errunion_payload` (`Check.zig:3005, 3046`) and `is_const_spill` (`Check.zig:2426`) still use `resolveRoot` instead of `placeOf` on `.agg_field_val`

`Stage A0.2` (`revised3:474–477`) fixes `resolveRoot` $\to$ `placeOf` only for **payload pointers** (`3018–3047`) and `try_ptr` (`3371–3395`). However, `.agg_field_val` (`Check.zig:2972–2973`) behaves identically to `.struct_field_ptr`: it registers the canonical `fieldPlace(parent_place, sf.field_index, inst)` (`fp1`, the *first* projection of that field) in **`c.ptr_place`**, puts **nothing** in `state.aliases`, and inserts only `fp1`—not later `.agg_field_val` instructions `agg2`—into `c.place_parent` (`1567`) and `state.places` (`2975`).

Two existing sites in `Check.zig` feed an `.agg_field_val` (`agg2`) into `state.resolveRoot`, getting back `agg2` instead of `fp1`:

1. **`Check.zig:3005, 3046` (`.optional_payload`, `.unwrap_errunion_payload`, `.wrap_optional`, `.wrap_errunion_payload`, `.bit_cast*`):**
   ```gig
   const S = struct { opt: ?unique Buf, n: u32 }; // no custom `deinit`
   fn doubleFree1(s: S) void {
       inspect(&s.opt);        // 1st projection `fp1`: canonical id of `fieldPlace(s, 0)`
       if (s.opt) |v| {        // `s.opt` is `.agg_field_val` (`agg2`, `ptr_place[agg2] = fp1`);
                               // `|v|` is `.optional_payload(agg2)`: `resolveRoot(agg2)` = `agg2` != `fp1`!
           consume(move v);    // marks `agg2` `.moved`; `fp1` stays `.initialized`!
       }                       // scope exit of `s` drops `fp1` a SECOND time (double free today)!
   }
   ```
   And on a `var s: S` in Stage A, `inspect(&s.opt); if (s.opt) |v| { s = fresh; consume(move v); }` bypasses **`X3c`** as well, because `v`'s `aliases` entry points to `agg2`, which has no `place_parent` entry (`placesOverlap(agg2, slot_s)` at `Check.zig:1652` returns `false`).
2. **`Check.zig:2426` (`is_const_spill`):**
   ```gig
   const S2 = struct { buf: unique Buf, n: u32 }; // no custom `deinit`
   fn doubleFree2(s: S2) unique Buf {
       inspect(&s.buf);        // 1st projection `fp1`: canonical id of `fieldPlace(s, 0)`
       return s.buf.append(1); // `s.buf` (`agg2`) spilled via `gig_spill_allocs`; line 2426 sets
                               // `aliases[alloc_spill] = resolveRoot(agg2) = agg2` -> `fp1` freed again!
   }
   ```

Notice also why v6's **`I1`** (`revised3:203–206`, asserted only on moving `.load`s when `ptr` has no entry in `ptr_place` or `aliases`) misses both: `doubleFree1` moves `v` via `.gig_move` (not `.load`), and in both `doubleFree1` and `doubleFree2` `aliases` *is* populated—it just points to `agg2`, which is not a registered place!

**Fix (`Stage A0.2` & `I1`):**
1. Have `placeOf` (`Check.zig:1557–1560`) check `c.ptr_place` both before **and after** `resolveRoot`:
   ```zig
   fn placeOf(c: *const Checker, state: *const PathState, idx: Air.Inst.Index) Air.Inst.Index {
       if (c.ptr_place.get(idx)) |p| return p;
       const root = state.resolveRoot(idx);
       return c.ptr_place.get(root) orelse root;
   }
   ```
   and replace `state.resolveRoot(...)` with `c.placeOf(state, ...)` at **`Check.zig:2426`** (`is_const_spill`), **`2521/2526`** (`.load`), **`3005`** (the entire `2984–3053` cast/payload handler, both value and pointer tags), and **`3384`** (`.try_ptr*`).
2. Assert **`I1` in `consumeIfAffine` (`Check.zig:1785`)** (covering *every* move, not just `.load`): `root = c.placeOf(state, idx)` must be a registered place (`state.places.contains(root) or c.place_parent.contains(root)`), else internal compiler error.

---

### 3.3 V6-G3 (Blocking): Standalone `@constCast` / `@volatileCast` (`girPtrCastNoDest`) and raw `@memcpy` / `@memset` omit `requireUnsafe` today and in Stage A

Plan v6 relies on *"a pointer cast requires `unsafe` (`Sema.zig:22276`)"* (`review3:435`, `revised3:303`) and *"Not included: a mutable pointer of any kind in safe code (`R1`)"* (`revised3:438`).

Reading `AstGen.ptrCast` and `Sema.zig` shows two gaps in today's compiler that directly break `G1`, `G5`, `G6`, `R1`, `P3`, and `U1`:

1. **Standalone `@constCast` / `@volatileCast` (`AstGen.zig:9328–9341` $\to$ `Sema.girPtrCastNoDest`, `Sema.zig:22879–22911`):**
   When a cast chain contains only `@constCast` and/or `@volatileCast` (no `@ptrCast`, `@alignCast`, or `@addrSpaceCast`), `AstGen.ptrCast` emits `.ptr_cast_no_dest`, which calls `girPtrCastNoDest` instead of `ptrCastFull` (`22276`). `girPtrCastNoDest` **never calls `sema.requireUnsafe`**, and sets `ptr_info.flags.is_const = false` while leaving `ptr_info.gig_flags.is_raw = false`—manufacturing a **mutable non-raw pointer `*T` / `[]mut T`** in safe code!
2. **`@memcpy` / `@memmove` (`Sema.zig:25105–25128`) and `@memset` (`Sema.zig:25368–25388`):**
   Both check `!dest_ty.isConstPtr(zcu)` and `checkMemOperand` (`34827`), and **neither calls `sema.requireUnsafe`**, even when `dest_ty.isRawPtr(zcu)` or `src_ty.isRawPtr(zcu)`.

Consequences:
- Today, `(@constCast(&c)).* = 99;` and `@memset(@constCast(&c), 0);` compile in safe code without `unsafe`.
- In Stage A (even after `P2` removes `p.* = v` from assignment syntax), **`@memset(@constCast(&x), 0)` and `@memcpy(@constCast(&x), &y)` still compile in safe code without `unsafe`**, mutating `const`s, overwriting `var`s behind live `&T` borrows (`G1`), clobbering `Ring.head` outside `ring.gig` (`P3`, Assumption 12), overwriting `unique` values without destructors (`G5`), and racing with `spawn` tasks (`G6`). Likewise, if an `unsafe` block yields `w: *raw [80]u32` or `[]raw u8` via `U1`, safe code outside `unsafe` can write through `w` with `@memset(w, 0)` or `@memcpy(w, &other)`.
- Across all of `lib/std/`, all 56 occurrences of `@constCast` already pair it with `@ptrCast` to a raw pointer (`@ptrCast(@constCast(...))`); zero sites use standalone `@constCast`.

**Fix (`Stage A0`):**
1. In `Sema.girPtrCastNoDest` (`Sema.zig:22879`), call `try sema.requireUnsafe(block, src, "pointer cast ('@constCast'/'@volatileCast')")`, and reject `flags.const_cast` unless `ptr_info.gig_flags.is_raw` (so `@constCast` never creates a non-raw mutable pointer; dropping `const` from `&T`/`[]T` requires `@ptrCast(@constCast(...))` to a raw pointer).
2. In `Sema.girMemcpy` (`Sema.zig:25105`) and `Sema.girMemset` (`Sema.zig:25368`), call `try sema.requireUnsafe` whenever `dest_ty.isRawPtr(zcu)` or `src_ty.isRawPtr(zcu)`.

---

### 3.4 V6-G4 (High): Four lowering gaps in `D2` (`U1–U3`, `@ptrCast(&place)` raw door)

Checking `U1–U2` (`revised3:298–310`) and `Stage A.2–A.4` (`lines 513–522, 537–541`) against `AstGen.zig`, `Sema.zig`, `Type.zig`, and `Check.zig` turned up four concrete bugs:

1. **`P2` is bypassed when `Sema` resolves the root of `&place` to a mutable `.alloc` slot (`Type.zig:3643–3655`):**
   `U1` (`line 299`) specifies *"`place` is as in P1 and P2"*, where `P2` forbids slice `.len`/`.ptr`, union fields `u.a`, pointer dereferences, slice elements, and steps through `frozen` values. In `AstGen` (untyped), `&s.len`, `&u.a`, `&holder.ref_field.x`, and `&frozen_var.x` look identical to valid `VariableName .FieldName` places. In `Sema`, if the root variable resolves to its mutable `.alloc` slot (`ptr_info.flags.is_const == false`), `Type.fieldPtrType` (`Type.zig:3643–3655`) evaluates `ptr_stays_frozen = ... or (raw_child.isFrozen(zcu) and ptr_info.flags.is_const)` $\to$ **`false`**, and yields mutable `*usize` / `*FieldType` (`is_const = false`) for `&s.len`, `&u.a`, and `&frozen_var.x`!
   - **Fix:** `Sema` must validate every step of `U1`'s `&place` against `P2` (struct/tuple fields and array/vector indices only, no pointer auto-deref, no slice `.len`/`.ptr` or slice elements, no union payloads, and no steps through `frozen` types). If any step fails `P2`, `Sema` resolves `&place` as an ordinary read-only `X2` borrow (`is_const = true`), so `@ptrCast(&s.len)` to `*raw usize` is rejected at `Sema.zig:22587` (`discards const qualifier`) while `@ptrCast(@constCast(&...))` continues to work as today.
2. **Slice (`[]raw U` vs `[]U`) and optional (`?*raw U` vs `?&U`) destinations (`Sema.zig:22846–22865`), plus `is_make_ptr_const` (`Check.zig:3010–3012`):**
   In `ptrCastFull`, `dest_ty` may be a slice (`const w: []raw u8 = @ptrCast(&words);` or safe `const r: []u8 = @ptrCast(&words);`) or an optional pointer (`?*raw u32`, `?&u32`). Define *"mutable raw pointer"* on `dest_info = dest_ty.ptrInfo(zcu)` as **`dest_info.gig_flags.is_raw and !dest_info.flags.is_const`**. When `dest_ty` is `[]raw u8`, `ptrCastFull` (`22852–22865`) emits an intermediate `coerced_ptr = .ptr_cast([*]raw u8, operand_ptr)` followed by `.slice`; Sema must record that intermediate `.ptr_cast` (as well as the final result) as unlinked, **and** `Stage A0` should tighten `is_make_ptr_const` (`Check.zig:3010–3012`) to require `res_ty.isConstPtr(zcu) and !res_ty.isRawPtr(zcu)` so no raw or mutable pointer cast can ever match `is_make_ptr_const`.
3. **`AstGen.ptrCast` runs without `@ptrCast` (`@alignCast(&x)`) and suppresses `V3` on safe casts (`const r: &U = @ptrCast(&x);`):**
   `AstGen.ptrCast` (`AstGen.zig:9238, 9903–9907`) handles all five cast builtins even when `flags.ptr_cast` is `false`, and cannot tell whether `dest_ty` is `*raw U` or safe `&U` (`revised3:608`). Marking `x` as assigned in `AstGen` (`Stage A.2`, `line 515`) suppresses `V3` ("never assigned") on `var x: u32 = 1; const r: &u8 = unsafe @ptrCast(&x);`!
   - **Fix:** Enter the `U1` path in `AstGen` only when `flags.ptr_cast` is `true` (passing `result_type` from `AstGen.zig:9347` / `typeCast`), and check `V3` for `var`s in `Sema` so a runtime `var` counts as assigned only when it has a real commit or a `U1` cast whose resolved `dest_info` satisfies `gig_flags.is_raw and !flags.is_const`.
4. **`checkNotMoved` must run before the raw-door early exit (`Check.zig:2898, 3002`, `revised3:538`):**
   `.struct_field_ptr` (`Check.zig:2898`) runs `checkNotMovedProjection` (checking only whether the parent struct was moved as a whole, not whether the projected field itself was moved). In `.ptr_cast` (`Check.zig:3002`), `try c.checkNotMoved(state, op_ref)` must run *before* skipping link/loan recording on a raw door so `consume(move s.f); const p: *raw Buf = @ptrCast(&s.f);` is rejected.

---

### 3.5 V6-G5 (Medium): Aligned `var` slots in `Sema.girAllocExtended` (`Stage A.3`) and `Check.zig:2492` in `Stage A0.6`

1. **`var` with `align(...)` (`Sema.girAllocExtended`, `src/Sema.zig:3382–3467`):**
   `Stage A.3` (`revised3:516`) records variable slots *"where `alloc_mut` and `alloc_inferred_mut` are analysed"*. In `AstGen.varDecl` (`AstGen.zig:3611, 3627`) and `assignDestructureMaybeDecls` (`3867, 3884`), any `var` with an `align(...)` modifier (`var buf align(16): [64]u8 = ...;` or `var x align(16) = ...;`) emits `.alloc_extended` (`Gir.Inst.Extended.alloc`), analyzed in `Sema.girAllocExtended` (`!small.is_const`) and `girResolveInferredAlloc` (`4082`). Recording `var` slots in `girAllocExtended` (`!small.is_const`) as well is required; otherwise `Check.zig` treats aligned `var`s as `const`s (`binding_ptrs` exempts `&buf`, bypassing `X1`, `X2`, `X3a`, and `C1`).
2. **Unconditional re-initialization at `Check.zig:2492` belongs in `Stage A0.6`, not `Stage A.4`:**
   `O2.1` (`revised3:360–361`) notes that `Check.zig:2492` skips `val_ref.toIndex() == null`, yet `Stage A` (`line 526`) is where v6 lifts that guard. In `Stage A0`, `continue :sw .done` on a labeled `switch` over an owned union (`const U = union(enum) { a: unique Buf, done };`) stores `.done` as an interned constant (`toIndex() == null`) into `operand_alloc` (`Sema.zig:10693`): if an `else => |u|` prong conditionally consumes `u`, `Check.zig:2492` skips both `placeRedefined`/`places.put(.initialized)` and the `O2` flag reset in `Stage A0`. Lift `val_ref.toIndex() != null` at `Check.zig:2492` in `Stage A0.6`.
   *(Implementation note for `Stage A0.6` in `Lower.zig`: `Lowerer.rewriteBody` at `Lower.zig:708–739` writes back into fixed-length `body_len` slices and underflows `body_len - kept.items.len` if `kept` grows, so attaching `flag = false` stores to a non-`.arg` instruction inside `rewriteBody` must wrap that instruction in an `Air.Block` at the same `Air.Inst.Index`, just as `.gig_move` does at `Lower.zig:338–356`.)*

---

## 4. Source-reading check of Section 12 of `2-local-var-revised3-fable5.2.md`

Nothing below was compiled or run; each row records what reading the cited compiler files showed and what still awaits test execution.

| # | Item in v6 Section 12 | Reading verdict at `136dadbd` | Source evidence & remaining test obligation |
|---|---|---|---|
| 1 | Loan tracking is complete for plain data (`X2`) | **Holds on code reading once `V6-G3` & `V6-G5a` are fixed; still needs adversarial test campaign** | `Type.containsBorrow` (`Type.zig:358–417`) is `true` for all non-raw, non-unique pointers/slices (including `&VTable`), and `Check.zig:2021` propagates `&vtable_var` through `vtable_only_unique_ret`. `girAllocExtended` (`V6-G5a`) and `@constCast`/`@memcpy`/`@memset` (`V6-G3`) must be included. |
| 2 | List of second names is complete | **Incomplete without `V6-G2`; complete on code reading with `V6-G2`** | All non-consuming affine reads in `Check.zig:2328–3641` go through `2427` (`is_const_spill`), `2527` (`.load`), `2967`/`2973` (`.agg_field_val`), or `3046` (`.optional_payload`, `.unwrap_errunion_payload`, `.wrap_optional`, `.wrap_errunion_payload`, `.bit_cast*`). Fixing `2426` and `3005` to call `placeOf` (`V6-G2`) closes the `.agg_field_val` hole. |
| 3 | `X3c`'s liveness (`markHolderRef` & `gig_drop`) | **Needs `V6-G1` fix; operand coverage confirmed by reading; compile-time cost still needs measurement** | Adding `inst_ty.isAffine(zcu)` at `Check.zig:726` tracks all affine values across `markInstOperands` (`1160–1417`), terminators (`925–1138`), and `gig_drop_projs` (`1147–1150`). `X3c` must filter only `localSlotRoot(inst) == var_slot_of_P` (not all `local_slot_root` entries) and test `isLiveAfterDrop` without `holderDropStillActive` (`V6-G1`). |
| 4 | Defects of today's compiler are real | **Confirmed by reading (+ `V6-G2` & `V6-G3`)** | Each trace (`V4-G1`, `V6-G2`, `V6-G3`, `N2` + dispatch store, `N3` + `V4-G5a`) was checked instruction by instruction; runtime confirmation awaits Stage A0 tests. |
| 5 | `B1` holds on every shipped backend | **Confirmed by reading 9 backends (`spork8` `.alloc` unimplemented)** | Matches Round 2 audit (`llvm`, `c`, `x86_64`, `aarch64`, `riscv64`, `wasm`, `loongarch`, `sparc64`, `spirv`; `spork8/CodeGen.zig:244` is `TODO`). |
| 6 | Every named run-time local is declared in a GIR block | **Confirmed by reading `AstGen.zig` and `Check.zig`** | Unlabeled blocks (`AstGen.zig:2844`), labeled blocks (`2931`), `while` (`6846, 6894`), `for` (`7251, 7277`) all emit GIR `.block`/`.loop`; `if` arms (`Check.zig:3332, 3340`) and `switch` prongs (`Check.zig:3416, 3427, 3473, 3484`) increment `state.depth` directly. |
| 7 | A load copies | **Confirmed by reading** | `Air.Inst.Tag.load` produces a value copy in all backends (`FuncGen.zig:6755`, `c.zig:3372`). |
| 8 | LLVM parameter attributes stay true | **Confirmed by reading `llvm.zig:3935–4014`** | `noalias` is placed only on `unique`/`frozen` pointer params (`3947`), never `&T` or `*raw T`; `readonly` (`3980, 4003`) holds for the call duration under `X3a` and `U3.2`. |
| 9 | Place type without index eval; `@setRuntimeSafety`; `comptime var` | **Confirmed by reading** | Checked in Round 1 (`Sema.zig:5878`, `35438–35489`). |
| 10 | `lib/std` has no further type like `Dir.Iterator` | **Confirmed by reading all 154 files in Round 2** | `Dir.Iterator` (`Dir.gig:344`) was the sole `unsafe`-backed container lacking both a direct raw pointer and `unsafe_init`. |
| 11 | Stage A0 items 3, 4-restructuring, 5 change no verdict; no test needs conditional drop at `tail return` | **Confirmed by reading + text search across `test/` (52 hits) & `lib/` (542 hits); suite run still required** | Must be confirmed by running the test suite in Stage A0. |
| 12 | `P3` covers every way to change a field in safe code | **False today due to `V6-G3`; holds on reading once `V6-G3` & `V6-G4a` are fixed** | Without `V6-G3`, `@constCast(&r.head)` and `@memset` bypass `P3` in safe code; closing `girPtrCastNoDest`, `girMemcpy`, `girMemset`, and `U1`'s `P2` check closes the bypass. |
| 13 | `U2.3`: runtime `var` is never folded by `Sema`, and backends reload after escaped raw writes | **Sema part confirmed by reading (`Sema.zig:3433, 3462, 3961, 3991`); backend part awaits `-OReleaseFast` test** | `Sema` adds only `is_const` slots to `maybe_comptime_allocs` / `base_allocs`, so `analyzeLoad` (`31973`) never constant-folds a runtime `var` slot. |

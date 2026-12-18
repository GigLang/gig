# Second review of Claude's audit and plan v4: exclusive local `var`

| | |
|---|---|
| Reviews | [2-local-var-review2-fable5.2.md](2-local-var-review2-fable5.2.md) and [2-local-var-revised2-fable5.2.md](2-local-var-revised2-fable5.2.md) (plan v4), both by Claude Fable 5.2, 2026-12-18 |
| Earlier rounds | [2-local-var-initial-carbon4max.md](2-local-var-initial-carbon4max.md) (v1), [2-local-var-review-fable5.2.md](2-local-var-review-fable5.2.md), [2-local-var-revised-fable5.2.md](2-local-var-revised-fable5.2.md) (v2), [2-local-var-review-carbon4max.md](2-local-var-review-carbon4max.md), [2-local-var-revised-carbon4max.md](2-local-var-revised-carbon4max.md) (v3) |
| Reviewer | Gemini 4 Carbon |
| Date | 2026-12-18 |
| Compiler state | `c79effb9` (working tree `ZIR` $\to$ `GIR` rename; line numbers unchanged) |
| Evidence | Direct verification against `src/` (including all 9 backends in `src/codegen/`) and all 154 files in `lib/std/`. Nothing was compiled or run. |
| Revision | [2-local-var-revised2-carbon4max.md](2-local-var-revised2-carbon4max.md) (plan v5) |

## 1. Verdict

1. **All four of Claude's new findings (`N1`–`N4`) and all three detail corrections to my earlier review check out against `c79effb9`.**
   - `N1` (`aliases` and `owned_slot_ptrs` on uses by name, unified via `R7` with the constant binding-pointer branch at `Check.zig:3010–3047` minus `binding_ptrs`) is a major catch and much cleaner than enumerating duties on a standalone handler.
   - `N2` (runtime drop flags staying `true` across loop iterations when an exit's `gig_drop` marker is erased) is a genuine bug in Gig today (`Lower.zig:328–356, 404–410, 1171–1186`).
   - `N3` (keeping one AIR depth scale and preserving block scopes under `-fstrip`) and `N4` (forbidding place steps through `frozen` values) are both right, as is **Option L** for `P3` (`gigRequireSafeContainerInit`) once `lib/std` is audited.
2. **Plan v4 (`2-local-var-revised2-fable5.2.md`) still has 5 concrete safety and correctness gaps (`V4-G1` through `V4-G5`)**, found by auditing the exact code paths v4 relies on and verifying every open assumption in its Section 12:
   - **`V4-G1` (Blocking — Double free in today's compiler and under v4 `X2`):** Right next to `is_make_ptr_const` in `Check.zig:3018–3047` and in `.try_ptr` (`Check.zig:3384–3386`), `.optional_payload_ptr*`, `.unwrap_errunion_payload_ptr*`, and `.try_ptr*` propagate `owned_slot_ptrs` (`X2.2`) **without** setting `state.aliases` (`X2.1`), because `Type.isAffine` (`Type.zig:144, 171`) is `false` for all shared pointer types (`&unique T`). Moving through `opt.?.append(b)`, `(try eu).append(b)`, or `if (opt) |*p| close(move p.*)` leaves the variable `.initialized` and **double-frees** at `O1` or scope exit.
   - **`V4-G2` (High — `Stage A0.5` / `O2` fix for `N2` misses struct fields and self-tail-call loops):** Clearing a drop flag *"at the instruction that creates its place"* fails when the flagged place is a `fieldPlace` (`Check.zig:1563`, whose `Air.Inst.Index` is the *first projection instruction*, which can sit inside a conditional branch) or a parameter of a self-tail-recursive function (`Lower.zig:794`, whose `.arg` sits *outside* `tail_loop_inst`).
   - **`V4-G3` (High — `A4` in-place optimization clobbers live shared borrows, violating `G1`):** Checking only that `rhs` *"does not name the variable"* misses indirect borrows that die inside `rhs` (`const p = &pair; pair = .{ .x = p.y, .y = p.x };`, which `X3a` accepts), overwriting `pair.x` in place before `p.x` is read.
   - **`V4-G4` (High — `lib/std` handle/invariant audit for `Stage A0.1` & `P3` Option L):** Auditing all 154 files in `lib/std` found **`std.fs.Dir.Iterator` (`lib/std/fs/Dir.gig:344`)**, which lacks `unsafe_init`, `must_consume`, and direct raw pointers, allowing a **4,096-byte heap buffer overflow** (`linux.getdents64` at `line 383`) via struct literal today and **allocator confusion** (`it.allocator = wrong;` $\to$ `deinit` at `line 365`) under `P3` Option L.
   - **`V4-G5` (Medium — Two `Stage A0` edge cases):** `Sema.inlineCall` (`Sema.zig:7509, 7532, 7612`) leaves `child_block.need_debug_scope = null` and passes `!strip`, bypassing `Stage A0.6` (`N3`) in `-fstrip` builds; and `Check.zig:2623–2647` omits `if (extra.in_tail != 0)` on `.maybe_moved`, violating `O5`.

All 5 fixes are small, localized, and fit directly into `R7` ("repair existing mechanisms in `Stage A0`"). They are incorporated into [2-local-var-revised2-carbon4max.md](2-local-var-revised2-carbon4max.md) (plan v5).

### Summary of findings on `2-local-var-review2-fable5.2.md` and `2-local-var-revised2-fable5.2.md`

| # | Area | Finding | Effect | Severity |
|---|---|---|---|---|
| N1–N4 | Claude's review2 | Shared binding-ptr path (`N1`), loop drop-flag leak (`N2`), single depth scale (`N3`), no `frozen` steps (`N4`) | All 4 confirmed against `c79effb9` | adopt (with `V4-G1`, `V4-G2`, `V4-G5`) |
| V4-G1 | `Check.zig:3018, 3045, 3384`; v4 `X2` | `optional_payload_ptr*`, `unwrap_errunion_payload_ptr*`, and `try_ptr*` grant `owned_slot_ptrs` without `aliases` (`(&unique T).isAffine == false`) | `opt.?.append(b)`, `(try eu).append(b)`, and `if (opt) \|*p\| close(move p.*)` double-free in safe code (today & in v4) | blocking |
| V4-G2 | v4 `O2` & `Stage A0.5` (`N2` fix) | Clearing flag at `place` instead of `rootPlace(place)` misses `fieldPlace`s inside branches (`Check.zig:1563`), and `.arg` sits outside `tail_loop_inst` (`Lower.zig:794`) | Skipped destructors and skipped `wipe_on_drop` wipes in loops and self-tail recursion | high |
| V4-G3 | v4 `A4` (and v3 `A4`) | Syntactic `"rhs does not name x"` misses live indirect `&x` (`const p = &pair; pair = .{ .x = p.y, .y = p.x };`) | Mid-expression clobber of live `&T` (violates `G1` and miscompiles swap) | high |
| V4-G4 | `lib/std/fs/Dir.gig:344`; v4 `Stage A0.1` & `P3` | `std.fs.Dir.Iterator` has no direct raw ptr, no `must_consume`, and no `unsafe_init` | 4,096-byte `getdents64` heap overflow via literal today; arbitrary-allocator free via `it.allocator = ...` under `P3` | high |
| V4-G5 | `Sema.zig:7509, 7612` & `Check.zig:2624` | `inlineCall` ignores `addDbgVar` `need_debug_scope` under `-fstrip`; `.maybe_moved` omits `in_tail != 0` | `inline fn` `&inner` escape accepted in `-fstrip`; conditionally moved local permitted across `tail return` | medium |

---

## 2. Verification of Claude's second review (`2-local-var-review2-fable5.2.md`)

### 2.1 Confirmation of `N1`–`N4`

- **`N1` (Confirmed, Blocking in v2 and v3):**
  In `Check.zig:3013–3047`, `is_make_ptr_const` sets both `c.owned_slot_ptrs.put(inst, {})` (`3016`) and `state.aliases.put(inst, root)` (`3046`), in addition to `local_slot_root`, `pointee_origins`, `slot_origins`, and `orig.loans`. Because `AstGen` lowers field reads (`AstGen.zig:6399`), method receivers (`10633`), and pointer captures through `.ref` / `.ref_const`, omitting `aliases` and `owned_slot_ptrs` from `var_borrow` breaks use-after-move checks (`conn.buf.asSlice()`), by-value method receivers (`buf = try buf.append(b)`), and disjoint sibling-field `fieldPlace` parenting (`pair.b += 1` under `&pair.a`). Routing variable uses-by-name through the exact `is_make_ptr_const` branch minus `binding_ptrs` (`R7`) solves all of them—once `V4-G1` below is also fixed on the sibling payload-pointer arms.
- **`N2` (Confirmed, Real compiler bug today):**
  `Lower.zig:1171–1186` initializes drop flags to `false` once in the function prologue, `Lower.zig:335` sets them to `true` at `.gig_move`, and `Lower.zig:409` resets them to `false` *only* inside `Air.GigDrop.conditional`. An inner loop exit (`continue`) whose `place_state` is `.moved` has its `.gig_drop` erased (`Check.zig:2621`), leaving the flag `true` on the next iteration and skipping that iteration's destructor. *(See `V4-G2` for two cases that v4's `Stage A0.5` fix misses.)*
- **`N3` (Confirmed):**
  v3's `X5` compared AstGen source-brace count in `slot_env` against `Check.zig`'s AIR construct depth in `local_stack` and only emitted `gig_var_end` for `var`s, missing `{ const inner: u32 = compute(); outer = &inner; }` in `-fstrip` builds. Keeping one AIR depth scale and making `Sema`'s block retention independent of `-fstrip` is cleaner. *(See `V4-G5a` for `Sema.inlineCall`.)*
- **`N4` (Confirmed):**
  Adding *"a place step does not go through a value of `frozen` type"* to `P2` matches `doc/gig-keywords.md` and `girGigUniqueUpdate` (`Sema.zig:36699`).

### 2.2 Verification of Claude's detail corrections to my first review

All three detail corrections in Section 2 of `2-local-var-review2-fable5.2.md` are right:

1. **`R-G2` details (`Check.zig:1446–1455`):** When `local_slot_root` and `pointee_origins` are absent on `var_borrow`, `pointeeValueOrigin` falls back on line `1454` to `originOf(ptr_ref).promoteDirectParamsToDeref`, which preserves `loan(outer)` and drops `loan(inner)`. Thus the wild union read (`inner = .{ .num = 0x41414141 }`) stands as a Stage A soundness bug, whereas the `spawn` example was already rejected in Stage A by `C1` via `loan(holder)` and would only become a data race in Stage B (`C2`).
2. **`R-G3` Claim 1 (`AstGen.zig:2839–2864`):** `AstGen.blockExpr` emits a GIR `.block` for runtime unlabeled blocks (`!gz.is_comptime`, `2839–2860`); only the `else` (`gz.is_comptime`, `2861–2864`) inlines statements. `Sema.resolveAnalyzedBlock` (`Sema.zig:5546`) is the sole place where runtime blocks are elided when `!need_debug_scope`.
3. **`R-G1` Option L vs v3's 4-part `P3`:** If safe code outside a struct's defining file can construct `Conn{ ... }` with arbitrary field values, blocking `conn.bytes_sent += n` solely because `Conn` has a safe `deinit` creates two inconsistent rules without protecting any cross-field invariant that a literal could not already violate. Adopting **Option L** (`P3` = `gigRequireSafeContainerInit`) is better—**provided** every `lib/std` type whose `unsafe` code relies on cross-field invariants without a direct raw pointer carries `pub const unsafe_init = true` (which uncovered `std.fs.Dir.Iterator` in `V4-G4` below).

---

## 3. Five safety and correctness gaps in plan v4 (`2-local-var-revised2-fable5.2.md`)

### V4-G1 (Blocking). `.optional_payload_ptr*`, `.unwrap_errunion_payload_ptr*`, and `.try_ptr*` grant `owned_slot_ptrs` (`X2.2`) without `aliases` (`X2.1`), causing double-free today and in v4

Plan v4 (`X2.1` and `X2.2`, `lines 164–168`) relies on the invariant that every pointer in `owned_slot_ptrs` (through which `.load` is permitted to move an affine value, `Check.zig:2512–2518`) also names the underlying variable's place via `state.aliases` (`Check.zig:2521, 2527`), so the move is recorded against the variable.

Inspecting `Check.zig` and `Type.zig` shows **that invariant is broken today on payload-unwrap pointers**:

1. **`.optional_payload_ptr*` and `.unwrap_errunion_payload_ptr*` (`src/Gig/Check.zig:3018–3023` & `3045–3047`):**
   ```zig
   } else if ((tag == .optional_payload_ptr or tag == .optional_payload_ptr_set or
       tag == .unwrap_errunion_payload_ptr or tag == .errunion_payload_ptr_set) and
       c.owned_slot_ptrs.contains(op_idx))
   {
       try c.owned_slot_ptrs.put(c.gpa, inst, {});
   }
   ...
   if (is_make_ptr_const or res_ty.isAffine(zcu)) {
       try state.aliases.put(c.gpa, inst, root);
   }
   ```
   `res_ty` of `.optional_payload_ptr` / `.unwrap_errunion_payload_ptr` (`Sema.zig:8300`) is a shared pointer (`&unique T` / `*const unique T`). In `Type.isAffine` (`src/Type.zig:137–173`), `.ptr_type` hits `else => false` (`line 171`): **`res_ty.isAffine(zcu)` is always `false` for pointers!** And `is_make_ptr_const` is `false` (`tag != .ptr_cast`). Thus `inst` enters `owned_slot_ptrs`, **never enters `state.aliases`**, and `state.resolveRoot(inst)` at `.load` (`Check.zig:2521`) resolves to `inst` instead of `root`!
2. **`.try_ptr` and `.try_ptr_cold` (`src/Gig/Check.zig:3384–3386`):**
   Emitted by `AstGen.zig:6202` and `Sema.zig:18358` whenever `(try eu)` is evaluated in a `.ref` / `.ref_const` context (such as a method receiver `(try eu).append(1)`). Line `3385` puts `inst` into `owned_slot_ptrs` and **never touches `state.aliases` (or `pointee_origins`) at all**.

**Concrete double-free programs (compile in safe code today with `const`, and in v4 with `var`):**

```gig
// 1. Optional unwrap receiver (`optional_payload_ptr`):
var opt: ?unique Buf = Buf.init(alloc);
opt = try opt.?.append(1);   // `append` moves `optional_payload_ptr`, NOT `opt`!
                             // `O1` sees `opt == .initialized` and frees the old buffer a SECOND time!

// 2. Pointer capture (`optional_payload_ptr`):
const opt2: ?unique Buf = Buf.init(alloc);
if (opt2) |*p| {
    consume(move p.*);       // moves `p`, leaving `opt2` `.initialized`!
}                            // scope exit drops `opt2` a SECOND time!

// 3. `try` receiver (`try_ptr`):
const eu: anyerror!unique Buf = Buf.init(alloc);
const b2 = try (try eu).append(1); // `append` moves `try_ptr`, leaving `eu` `.initialized` -> DOUBLE FREE!
```

**Fix (`Stage A0`).** Whenever `.optional_payload_ptr`, `.optional_payload_ptr_set`, `.unwrap_errunion_payload_ptr`, `.errunion_payload_ptr_set` (`Check.zig:3018–3023`), or `.try_ptr` / `.try_ptr_cold` (`Check.zig:3384–3386`) operates on `op_idx` / `ptr_idx`, record `try state.aliases.put(c.gpa, inst, root);` (and in `.try_ptr*`, also propagate `pointee_origins` from `slot_origins` / `pointee_origins` just like `Check.zig:3027–3036`).

---

### V4-G2 (High). `Stage A0.5` / `O2`'s fix for `N2` ("clear the flag at the instruction that creates its place") fails on struct field places and self-tail-call loops

In plan v4 (`O2` at `lines 264–270` and `Stage A0, item 5` at `lines 358–359`), each runtime drop flag is cleared *"at the instruction that creates its place, and at every commit to the place or to a place that contains it"*.

There are **two cases** in `Check.zig` and `Lower.zig` where the `Air.Inst.Index` key in `flag_of_place` does **not** execute at the start of each loop iteration:

1. **Field places (`fieldPlace`, `src/Gig/Check.zig:1563–1572`):**
   For a struct without a custom `deinit` (`const Pair = struct { a: unique Item, b: unique Item };`), `Sema.emitGigDropImpl` emits per-field `gig_drop` markers. `Check.zig:1563` assigns `fieldPlace(pair, 0, first_inst) = first_inst`, where `first_inst` is the **first `.struct_field_ptr` or `.agg_field_val` instruction** that projected `.a`:
   ```gig
   for (0..3) |i| {
       const pair: Pair = .{ .a = itemA(i), .b = itemB(i) };
       if (i == 0) {
           take(move pair.a);          // <-- `first_inst` is THIS projection inside `if (i == 0)`!
           take(move pair.b);
           continue;                   // <-- exit markers are `.moved` -> erased!
       }
       if (i == 7) take(move pair.a);  // <-- makes end-of-loop drop of `pair.a` conditional
   }
   ```
   On `i == 1`, `if (i == 0)` is not taken, so `first_inst` **never executes**, `flag(pair.a)` stays `true` from `i == 0`, and `itemA(1)`'s destructor (or `wipe_on_drop` wipe) is **still skipped**! (`Check.zig:2309` already guards `if (!c.place_parent.contains(inst)) c.placeRedefined(state, inst);` for this exact reason: a `fieldPlace` is created when its **root ancestor** is created, not at `first_inst`.)

2. **Parameters of self-tail-recursive functions (`setupSelfTailLoop`, `src/Gig/Lower.zig:775–864, 1188–1195`):**
   ```gig
   fn walk(item: unique Item, step: usize) void {
       if (step == 0) {
           take(move item);                   // sets flag(arg_0) = true
           tail return walk(freshItem(), 1);  // tail-edge drop is `.moved` -> erased; repeats `tail_loop_inst`
       }
       if (step == 7) take(move item);        // makes function-exit drop conditional
   }                                          // step == 1: flag(arg_0) is still true -> `freshItem()` skipped!
   ```
   `setupSelfTailLoop` keeps leading `.arg` instructions in `new_main` **outside** `tail_loop_inst` (`Lower.zig:794`). Clearing `flag(arg_0)` at `arg_0` runs once before the loop, never on `tail return` iterations!

**Fix (`Stage A0.5` & `O2`).**
1. Walk `place_parent` to `root = rootPlace(place)` (`while (c.place_parent.get(r)) |p| r = p;`) and attach the creation-time `flag = false` store for `place` to **`root`**, so creating an aggregate (or `.alloc` inside a loop, `Sema.zig:3931, 3961`) clears the flags of `root` and all its flagged descendants.
2. In `Lower.zig`, when `has_self_tail` is true and `root` is a leading `.arg` instruction (`Lower.zig:800–835`), emit the `flag = false` reset **inside `tail_loop_inst` at loop head** (right after the parameter slot `.load`s) so every recursive tail iteration starts with clean parameter flags.

---

### V4-G3 (High). `A4` in-place optimization clobbers live indirect `&T` borrows, violating `G1`

Both v3 (`lines 196–199`) and v4 (`A4`, `lines 142–144`) state:
> *"The compiler may build the value directly in the variable when the result is the same program: the right-hand side does not name the variable, contains no exit, and the type is plain data."*

Consider:
```gig
var pair: Pair = .{ .x = 10, .y = 20 };
const p: &Pair = &pair;
pair = .{ .x = p.y, .y = p.x };
```
1. `p` is last read inside step 2 (`rhs`) and is dead after step 3 (commit), and `Pair` carries no borrow. Under `X2` and `X3a`/`X3b`, **this program is accepted** (for the exact same reason `x = next(&x)` is accepted), and `A1` defines its meaning as `.{ .x = 20, .y = 10 }`.
2. Yet `rhs` **does not syntactically name `pair`** (it names `p`), contains no exit, and `Pair` is plain data!
3. If `AstGen` applies `A4` and passes `pair`'s slot as the result location of `.{ .x = p.y, .y = p.x }`, field `.x` writes `20` into `pair.x` **while `p: &Pair` is still live**, and `p.x` then reads `20` instead of `10`—producing `.{ .x = 20, .y = 20 }` and directly violating **`G1`** (*"a shared reference never sees its target change"*). The same hazard hits `pair = computeFromRef(p)` if `computeFromRef` writes through its return-slot pointer (`ret_ptr`) before finishing reads of `p`.

**Fix (`A4`).** State the semantic precondition: in-place construction into `x` is valid only when **no borrow overlapping `x` is live on entry to step 2**, `rhs` does not mention `x`, `rhs` cannot exit early (`try`, `break`, `continue`, `return`—nor `@panic`/checked arithmetic if `x` could be observed, though plain locals cannot be observed across panics), and `x` is plain data. Because `AstGen` runs before loan analysis, `AstGen` may apply `A4` **only when `x` has never been borrowed (`!local_ptr.ever_borrowed`) prior to the assignment**; otherwise `AstGen` always evaluates `rhs` to a temporary (`R1`) and leaves copy elision to the backend.

---

### V4-G4 (High). Exhaustive `lib/std` audit for `Stage A0.1` & `P3` Option L: `std.fs.Dir.Iterator` lacks `unsafe_init`

Claude noted in `review2` (`lines 90–91`) and `Stage A0, item 1` (`lines 350–352`) that only `must_consume` types had been searched for missing `unsafe_init`. Auditing all 154 `.gig` files, all 29 `pub fn deinit` containers, and all 38 `OwnedSlice`/`OwnedBox` sites across `lib/std` found **one unguarded memory-unsafe container**:

- **`std.fs.Dir.Iterator` (`lib/std/fs/Dir.gig:344–411`):**
  ```gig
  pub const Iterator = struct {
      allocator: Allocator,
      fd: Handle,
      state: unique OwnedSlice(u64),
      ...
  ```
  `Iterator` has **no direct raw-pointer field** (`hasDirectRawPtrField == false`, because the raw pointer is inside `OwnedSlice(u64)`), **no `must_consume`**, and **no `pub const unsafe_init = true;`**.
  1. **4,096-byte heap buffer overflow in safe code today (struct literal):** Safe code can construct `Dir.Iterator{ .allocator = gpa, .fd = fd, .state = try gpa.alloc(u64, 2, 0) }`; calling `try it.next()` passes `self.state.ptr + 2` directly to `linux.getdents64(fd, bytes, 4096)` (`line 383`) without checking `self.state.len >= state_words`!
  2. **Allocator confusion in safe code under `P3` Option L (field assignment):** On a valid `var it = try dir.iterate(gpa);`, `it.allocator = other_alloc;` is a plain-field write allowed by `P3` Option L unless `Iterator` has `unsafe_init`; `it.deinit()` (`line 365`) then frees `gpa`'s buffer into `other_alloc`!

- **Verification of the rest of `lib/std`:** Every other `unsafe`-backed container in `lib/std` was checked and is already protected by either `pub const unsafe_init = true` (31 declarations: `BufMap`, `BufSet`, `HashMap`, `ArrayHashMap`, `Io.*`, `sync.Mutex`/`LockToken`, `OwnedSlice`, `OwnedBox`, `lang.Region`/`Scope`, etc.) or a direct raw-pointer field (`ArrayList`, `BitStack`, `Deque`, `DoublyLinkedList`, `SinglyLinkedList`, `PriorityQueue`, `PriorityDequeue`, `DynamicBitSet`, `MultiArrayList`, `ArenaAllocator`, `FixedBufferAllocator`, `StackFallbackAllocator`, `DebugAllocator`, `MemoryPool`, `posix.Mapping`, `Treap`, `Treap.Cursor`). `StaticStringMap.Owned` (`static_string_map.gig:332`) uses safe bounds-checked slices only. *(Note also for `Stage A0.1`: `std.fs.File.fromHandle` at `File.gig:197` and `std.fs.Dir.fromHandle` at `Dir.gig:76` are intentional safe constructors in Gig's POSIX integer-FD model, matching safe `std.posix.close(fd)` at `posix.gig:468`; adding `pub const unsafe_init = true` to `File`, `Dir`, `Child`, and `Dir.Iterator` prevents raw literal construction and `f.handle = 0` mutation leak of `must_consume` handles while keeping `File.fromHandle` explicit.)*

**Fix (`Stage A0.1`).** Add `pub const unsafe_init = true;` to **`std.fs.Dir.Iterator`** alongside `std.fs.File`, `std.fs.Dir`, and `std.process.Child`. With those four marked, `P3` Option L (`gigRequireSafeContainerInit`) is verified sound across all of `lib/std`.

---

### V4-G5 (Medium). Two `Stage A0` edge cases: `Sema.inlineCall` under `-fstrip` (`X5`) and `.maybe_moved` on `tail return` (`L3`/`O5`)

1. **`Sema.inlineCall` (`src/Sema.zig:7509, 7532, 7612`) bypasses `Stage A0.6` (`N3`) in `-fstrip` builds:**
   In `Sema.inlineCall`:
   - `line 7509` computes `const need_debug_scope = !block.isComptime() and !block.is_typeof and !block.ownerModule().strip;`;
   - `line 7532` leaves `child_block.need_debug_scope = null`, so moving `if (block.need_debug_scope) |ptr| ptr.* = true;` above the `strip` check in `addDbgVar` (`Stage A0.6`) is a **no-op** for locals declared at the top level of an `inline fn`;
   - `line 7612` passes `need_debug_scope` (`false` when stripped) to `resolveAnalyzedBlock`, eliding the inline call's block!
   Thus `inline fn leak() &u32 { const inner: u32 = compute(); return &inner; }` assigned via `outer = leak();` is rejected in Debug builds (`.dbg_inline_block` increments `state.depth` at `Check.zig:3162`) **but accepted under `-fstrip`**!
   - **Fix (`Stage A0.6`):** In `Sema.inlineCall`, track `var inline_has_local = false; child_block.need_debug_scope = &inline_has_local;` and pass `need_debug_scope or inline_has_local` to `resolveAnalyzedBlock` at `line 7612` (keeping `.block` as the tag when `strip` is true so no debug info is emitted).
2. **Missing `extra.in_tail != 0` check in `.maybe_moved` (`src/Gig/Check.zig:2623–2647`):**
   `Check.zig:2652` rejects `extra.in_tail != 0` when `place_state == .initialized`, but **omits that check in `.maybe_moved` (`lines 2623–2647`)**. If an owned binding is moved on only one branch (`if (cond) list.deinit(); tail return f();`), `Check.zig` emits a conditional destructor before the tail call instead of rejecting it per `O5`.
   - **Fix (`Stage A0.3` / `L3`):** Enforce `if (extra.in_tail != 0)` in **both** `.initialized` and `.maybe_moved`.

---

## 4. Verification scorecard for Section 12 of `2-local-var-revised2-fable5.2.md`

Every assumption in Section 12 of plan v4 was checked directly against the codebase:

| # | Assumption in `2-local-var-revised2-fable5.2.md` | Verified verdict | Source evidence at `c79effb9` |
|---|---|---|---|
| 1 | Loan tracking is complete for plain data (`X2`) | **True once `V4-G1` & `V4-G3` are fixed** | `X2` sharing `Check.zig:3010–3047` (minus `binding_ptrs`) handles direct borrows, field projections, slices, and method receivers; fixing `aliases` on `optional_payload_ptr*` / `unwrap_errunion_payload_ptr*` (`3045`) and `try_ptr*` (`3384`) (`V4-G1`) and restricting `A4` (`V4-G3`) closes the remaining holes. |
| 2 | `N2` is real | **Confirmed true (+ `V4-G2` refinement)** | `Lower.zig:335, 409, 1180` leaves drop flags `true` across erased loop-exit `gig_drop`s (`Check.zig:2621`). Clearing at `rootPlace(place)` and inside `setupSelfTailLoop` (`V4-G2`) makes the fix complete. |
| 3 | `B1` (local stack slots live until function return) holds on every shipped backend | **Verified true across all 9 backends** | Read all 9 backends in `src/codegen/`: `llvm` (`FuncGen.zig:5017`, no `llvm.lifetime`), `c` (`c.zig:3296`, unfreeable `allocs`), `x86_64` (`CodeGen.zig:174269`), `aarch64` (`Select.zig:10069`, monotonic `stack_size`), `riscv64` (`CodeGen.zig:1714, 2183`), `loongarch` (`Select.zig:819`, monotonic `stack_size`), `wasm` (`CodeGen.zig:1189, 2320`, monotonic `stack_size`), `sparc64` (`CodeGen.zig:851`), and `spirv` (`CodeGen.zig:7062`, function-prologue `OpVariable`). |
| 4 | Every named runtime local is declared in a block that reaches Sema as a GIR block (or depth-incrementing construct) | **True once `V4-G5a` is fixed** | Verified unlabeled blocks (`AstGen.zig:2844`), labeled blocks (`2931`), destructuring decls (`3990` calls `addDbgVar`), `if`/`else` (`Check.zig:3332`), `switch` prongs (`Check.zig:3416, 3473`), and `while`/`for` (`Check.zig:3583`). Only `Sema.inlineCall` (`Sema.zig:7509, 7532, 7612`) dropped `need_debug_scope` under `-fstrip` (`V4-G5a`). |
| 5 | A load copies | **Verified true** | LLVM (`FuncGen.zig:6755`), C (`c.zig:3372`), and self-hosted backends copy or materialize value registers/fresh slots on `.load`; reads never alias subsequent slot writes. |
| 6 | LLVM parameter attributes (`llvm.zig:3945–3982`) remain valid | **Verified true** | `readonly` on `&T` holds (no callee writes through `&T`, and `X3a` blocks caller mutation while the call runs); `noalias` on `unique`/`frozen` holds (`X6`); `dereferenceable` holds (`X5` + `B1`). |
| 7 | Static place types, safe bounds checks, `for`/`switch` value copies, `comptime var` isolation | **Verified true** | Verified in Round 1 (`Type.zig`, `Sema.zig:5877, 10034, 35438`, `AstGen.zig:7221, 7720`). |
| 8 | `Stage A0` items 2–4 change no verdict on today's suite | **True (noting `V4-G5b`)** | Loop convergence and two-phase `L3` preserve all valid programs; adding `in_tail != 0` to `.maybe_moved` (`V4-G5b`) closes an unintended `tail return` loophole. |

**Verdict**

The implementation of `doc/proposals/1-simpler-language-revised-fable5.2.md` (note: located at `doc/proposals/`, not `doc/proposal/`, implemented in commit `6a4dac32`) is **incomplete and does not conform to the specification**.

All four spec-violation areas reported by Astra 6.3 (**`G5`/`S2`**, **`A2`/`S6`**, **`W1`**, and **`H4`/`H5`**) were independently verified and reproduced against the compiled `6a4dac32` `gig` binary, including **five compiler aborts (`exit 134`) / malformed-AIR failures on valid programs**, **invalid programs silently accepted**, and **silent runtime memory corruption** under `.wipe_on_drop`. In addition, an `F12` (`R3`) coercion hole and a test-harness masking defect were found.

---

**Test-Harness Masking Defect (Why Broken Tests Passed)**

Every new Proposal 1 behavior and concurrency test (8 files: `test/gig/behavior/p1_*.gig` and `test/gig/concurrency/p1_f6_aggregate_join.gig`) uses `// EXPECT-OUTPUT:` on line 1, but `test/gig/runner.zig:608, 689` only parses `// EXPECT-STDOUT:`. As a result, `zig build test-gig` **never checked stdout for any of the 8 new behavior/concurrency tests**.

Running all 8 tests directly shows **4 of 8 disagree with their own expected output**:
- `test/gig/behavior/p1_f11_wipe_on_drop.gig`: expected `plain_wiped=0|unique_field_drop_then_wipe=D7;0|moved_no_wipe=99;D9;0`, actual `plain_wiped=170|unique_field_drop_then_wipe=85|moved_no_wipe=D9;99;D9;0` (neither wipe nor `Child.deinit` ran because the test declared `s` and `w` inside `unsafe blk:`, where `Sema.girGigDrop` at `src/Sema.zig:39695` skips all drops).
- `test/gig/concurrency/p1_f6_aggregate_join.gig`: expected `try_cancel=1`, actual `try_cancel=0` (`secondWaitAndRecord` was `skippable=true` and skipped before starting, so cancellation of a running sibling was never observed).
- `test/gig/behavior/p1_f1_f2_for_array_and_spread.gig`: expected `in_unwind=D102;D101;D200;`, actual `in_unwind=D101;D102;D200;`.
- `test/gig/behavior/p1_f3_fold_stage1_2a_2b.gig`: expected `s1=10:15:3,6:nf` and `D10;D12;D15;rep=19;D19;`, actual `s1=10:15:6,6:nf` and `D10;D11;D13;D16;rep=20;D20;`.

---

**Confirmed Spec Violations (With Reproduced Evidence)**

**1. `G5` / `S2` (and `A4` / `B1` / Stage 2 Parity) — Implicit Ownership Moves Without `move`**

- **Owned fold initializers accepted without `move` (Stage 1, Stage 2b, and 0-iteration fold)**:
  - `src/frontend/AstGen.zig:8853–8880` (`forFoldExpr`) and `src/Sema.zig:37940–37985` (`girGigForFold`) never verify that owned initializers are written with `move`. In Stage 2b, `src/Sema.zig:38310` emits `.store` into the fold slot, which `src/Gig/Check.zig:2701` (`consumeIfAffine`) silently consumes without requiring `.gig_move`.
  - Reproduced (all compile with exit `0` and run, violating `G5` and `S2`):
    ```gig
    const init: unique Res = .{ .id = 10 };
    const out1 = for (acc = init; 0..2) |_| step(move acc); // Stage 1: accepted (out=12;D12;)
    const out2 = for (acc = init; 0..n) |_| step(move acc); // Stage 2b: accepted (out=12;D12;)
    const out3 = for (acc = init; 0..0) |_| move acc;       // 0 iters: accepted (out=10;D10;)
    ```
- **Owned fold state returned from body without `move` (Stage 1 & Stage 2b)**:
  - Reproduced (compiles and runs with exit `0` in both Stage 1 and Stage 2b):
    ```gig
    const out = for (acc = move init; 0..n) |_| acc; // silently moves `acc` without `move`
    ```
- **Over-broad `isSpreadOwnedExpr` (`src/frontend/AstGen.zig:2351–2398`)**:
  - Classifies `.block`, `.if_simple`, `.@"if"`, `.@"switch"`, etc. as owned/moved inputs regardless of whether their inner branches wrote `move`. Combined with `moveIfBindingIdent` on `break`, both `for (blk: { break :blk a; }) |r| r.id` and `.{ ..(blk: { break :blk a; }) }` compile and consume owned array `a` without `move`.
- **Stage 2 / `G1` parity failure on moved owned array input in `F3`**:
  - `for (acc: u32 = 0; move a) |r| acc + r.id` succeeds when `a: [64]unique Res` (Stage 1) but is **rejected** when `a: [65]unique Res` (Stage 2: `src/Sema.zig:38374` does not pre-destructure `move a` into `gig_destructure_elems`, causing `src/Gig/Check.zig:3498` to reject `array_elem_val`).
- **`F1` `for (move a) |_| expr` with discard capture**:
  - `for (move a) |_| @as(u32, 7)` on `a: [2]unique Res` fails with `"an owned temporary of type '[2]unique Res' is only borrowed and would never be destroyed; bind it to a 'const'"` because `src/Sema.zig:37455` skips pre-destructuring when `is_discard` is set.

**2. `A2` / `S6` (and `G1` / Stage 2a) — Valid Programs Abort Compilation or Emit Malformed AIR**

- **Common root cause in `src/Sema.zig:37319–37356` (`gigResolveBodyInSubBlock`)**:
  - When a sub-block body or `else` branch unconditionally diverges, `resolveBlockBody` returns a `.block` `Air.Inst.Ref` of type `noreturn` rather than `.unreachable_value`. Callers in `girGigForArray` (`src/Sema.zig:37595, 37761`) and `girGigForFold` (`src/Sema.zig:38165, 38273, 38392, 38451`) only check `== .unreachable_value` instead of checking `sema.typeOf(ref).isNoReturn(zcu)`.
- **Reproduced compiler aborts (`exit 134`, `panic: reached unreachable code`)**:
  1. **`A2` — Stage 1 `F1` unconditional `return`**:
     ```gig
     fn go() u32 {
         const a = for (0..4) |_| return 99;
         return a[0];
     }
     ```
     Aborts at `src/Sema.zig:2380` (`resolveValue` `.no_possible_value`) via `girGigUnwindDrops` -> `emitGigDropImpl` (`src/Sema.zig:37315, 39710`) after pushing the iteration-0 `noreturn` block ref into `unwind_list` and trying to drop it on iteration 1.
  2. **`S6` — Stage 2b `F3` unconditional `break`**:
     ```gig
     fn go(n: usize) u32 {
         return for (acc: unique Res = .{ .id = 10 }; 0..n) |_| break 42 else acc.id;
     }
     ```
     Aborts at `src/Sema.zig:2380` via `extractFoldNextStates` -> `coerce` (`src/Sema.zig:37849`).
  3. **`S6` — Stage 1 `F3` unconditionally diverging `else`**:
     ```gig
     fn go(target: usize) error{NotFound}!unique Res {
         return for (acc: unique Res = .{ .id = 10 }; 0..3) |i| blk: {
             if (i == target) break move acc;
             break :blk inc(move acc);
         } else return error.NotFound;
     }
     ```
     Aborts at `src/Sema.zig:2380` via `resolveAnalyzedBlock` -> `resolvePeerTypes` (`src/Sema.zig:38282`).
  4. **`S6` — Stage 2b `F3` unconditionally diverging `else`**:
     Same program with runtime `0..n` aborts at `src/Sema.zig:38477` (`resolveAnalyzedBlock` -> `resolvePeerTypes` -> `resolveValue`).
  5. **`G1` — Stage 2a `F1` `comptime_int` element (`n > 64`)**:
     ```gig
     const a = for (0..100) |_| 42;
     ```
     Aborts with `exit 134` at `src/Sema.zig:2096` (`assert(air_ref.toInterned() != null)` in `analyzeBodyInner`) because Stage 2a allocates a runtime `[100]comptime_int` (`src/Sema.zig:37628`) without checking `elem_ty.isComptimeOnly(zcu)`. Works for `n <= 64`, crashes for `n > 64`.
- **Reproduced malformed AIR (`error(air_verify)` + `LivenessInvalid`, `exit 1`)**:
  6. **`A2` — Stage 2a `F1` unconditional `break :outer` / `return` (`n > 64`)**:
     ```gig
     const v: u32 = outer: {
         const a = for (0..65) |_| break :outer 99;
         break :outer a[0];
     };
     ```
     And `const a = for (0..65) |_| return 99;`. Both emit `load([65]noreturn, ...)` and loop instructions after `noreturn`, failing with `error(air_verify): body contains instructions after noreturn` and `error(liveness_verify): dead operand reused`.
- **Minor `A2` label gap**: `AstGen.forArrayExpr` (`src/frontend/AstGen.zig:8661–8663`) checks label redefinition for `lbl: for (0..4) |i| i` but never attaches or validates `label.used`, silently accepting unused labels on array-producing `for`.

**3. `W1` (`.wipe_on_drop`) — Missing Wipes AND Silent Corruption of Live Memory**

Root causes in `src/Gig/Lower.zig:162–188, 222–264`, `src/Sema.zig:39710`, and `src/Type.zig`:
- `Lower.emitWipeOfValue` (`src/Gig/Lower.zig:174–181`) **only wipes if the dropped AIR operand is directly a `.load` from a pointer** (`if (op_tag != .load) return;`). Anything else (`.call`, `.aggregate_init`, `.struct_field_val`, `.array_elem_val`, `.optional_payload`, `.unwrap_errunion_payload`, union payloads, function params) is **silently skipped**.
- Conversely, when the operand *is* a `.load` from a slot, `emitWipeOfValue` wipes **the source pointer of that `.load`**, even if the value was copied or moved to a different binding and the original slot is still live or has been reassigned.
- `Sema.emitGigDropImpl` (`src/Sema.zig:39710`) returns early if `sema.resolveValue(operand) != null`, so comptime-initialized `.wipe_on_drop` values never emit `.gig_drop`.
- `Type.isAffine` does not include plain `.wipe_on_drop` types, so `Check.zig` tracks neither moves nor drop flags on non-`unique` `.wipe_on_drop` bindings.

Reproduced failures:
1. **Silent memory corruption of a live `var` after `move` + reassignment**:
   ```gig
   var s: unique Secret = make(0xaa);
   {
       const t = move s;
       s = make(0xbb); // 187
   } // dropping `t` traces `t` -> `load(s_alloc)` and WIPES live `s` to 0!
   return s.bytes[0]; // prints 0 instead of 187!
   ```
2. **Silent memory corruption of a live original after copy**:
   - `const orig: Secret = make(0xaa); { const p = &orig; const copy: Secret = p.*; }` -> `orig.bytes[0]` becomes `0`.
   - `var orig: Secret = make(0xaa); { const copy: Secret = orig; }` -> `orig.bytes[0]` becomes `0`.
3. **No wipe on call-returned secret in safe code**:
   - `const s: Secret = make(0xaa);` (outside `unsafe`) leaves `0xaa` (`170`) unwiped on the stack because `make` is `.call`, not `.load`.
4. **No wipe on comptime-initialized secret in safe code**:
   - `const s: Secret = .{ .bytes = @splat(0xaa) };` (outside `unsafe`) leaves `0xaa` (`170`) unwiped because `emitGigDropImpl` exits early on comptime-known values.
5. **No wipe on tagged union payload**:
   - `const U = union(enum) { none: void, sec: unique Secret };` leaves `0xaa`/`171` unwiped (`src/Gig/Lower.zig:254–264` does not recurse into `.wipe_on_drop` union payloads).

*(When the operand happens to be a `.load` from a safe `var` slot without move+reassign, volatile zeroing does work on both native and `-ofmt=c`.)*

**4. `H4` / `H4a` / `H4b` / `H5` (`F14` Type Options & Compatibility Warnings)**

- **`H4` — Deprecated body markers do not warn when not lazily queried (`-Werror` exits `0`)**:
  - A struct declaring **all 8** legacy body markers (`unsafe_init`, `interior_mutable`, `must_consume`, `unsafeSend`, `unsafeSync`, `SendRequiresSend`, `SyncRequiresSync`, `SyncRequiresSend`) compiles cleanly with `-Werror` (exit `0`, zero warnings) when initialized inside `unsafe` and not inspected by `spawn`/`@typeInfo`/drop. `src/Sema.zig` only emits deprecation warnings inside lazy query helpers (`gigTypeHasMarkerFlag`, `gigTypeIsSend`, `gigTypeIsSync`, `gigTypeOptions`), never during container declaration resolution.
- **`H5` — `T.unsafeSend` and `T.unsafeSync` field access fails on header-spelled types**:
  - For `const T = struct(.unsafe_send) { x: u32 };`, `@hasDecl(T, "unsafeSend")` returns `true`, yet `T.unsafeSend` fails with `error: struct 'T' has no member named 'unsafeSend'`. Root cause: `Sema.gigHeaderOptionCompatDecl` (`src/Sema.zig:38710–38754`) returns `null` for `"unsafeSend"` and `"unsafeSync"` when `!only_has_decl`. (`T.must_consume`, `T.unsafe_init`, `T.interior_mutable`, `T.SendRequiresSend`, `T.SyncRequiresSync`, and `T.SyncRequiresSend` do work and warn.)
- **`H4a` — Dual spellings drop legacy `Send`/`Sync` requirement types from `@typeInfo`**:
  - For `const Both = struct(.unsafe_send) { pub const SendRequiresSend = *raw u8; x: u32 };`, `@typeInfo(Both).@"struct".options` returns `unsafe_send = true, unsafe_send_if_send = null` because `src/Sema.zig:38833` gates the fallback on `if (out.unsafe_send_if_send == null and !out.unsafe_send)`. The same bug exists for `SyncRequiresSync` and `SyncRequiresSend` at `src/Sema.zig:38840–38849`. (At `spawn` time, `gigTypeIsSend` does check `SendRequiresSend` and rejects it, so reflection disagrees with enforcement.)
- **`H4` / `H4b` — Unmigrated files & missing `-Werror` enforcement**:
  - 8 file-root structs in `lib/std/` still use body markers (`BufMap.gig`, `BufSet.gig`, `Io.gig`, `Io/Reader.gig`, `Io/Writer.gig`, `fs/Dir.gig`, `fs/File.gig`, `process/Child.gig`), and `src/Sema.zig:38787` explicitly suppresses deprecation warnings for file-root structs because header-option syntax does not cover file-root containers.
  - ~20 existing test files under `test/gig/` still contain 44 legacy body markers (`must_consume`, `unsafe_init`, `interior_mutable`, `unsafeSend`, `unsafeSync`, `SendRequiresSend`, `SyncRequiresSync`, `SyncRequiresSend`) rather than being migrated to header syntax as required by Stage 1 / Section 10.
  - Neither `build.zig` nor `test/gig/runner.zig` enables `-Werror`, and no test verifies `-Werror` failure or that all 8 legacy spellings individually preserve their effect and emit warnings.

**5. `F12` (`R3`) — Optional/Wrapped Borrow Parameters Bypass `.*` Requirement**

- `Sema.gigParamNeedsDeref` (`src/Sema.zig:30502–30512`) only checks `param_ty.zigTypeTag(zcu) == .pointer`, missing `?&T`, `!&T`, `[N]&T`, and structs/tuples containing `&T`.
- Reproduced (accepted with exit `0`, violating `R3`):
  ```gig
  const Wrap = struct { s: []u8 };
  fn get(w: ?&Wrap) []u8 { return if (w) |p| p.s else "empty"; }
  pub fn main() void {
      const f: &fn (w: ?&Wrap) region(w) []u8 = &get; // accepted without `w.*`!
      _ = f;
  }
  ```

---

**Stage-by-Stage Completeness Matrix**

**Stage 0 — Groundwork**

- **1. Comptime owned-element guard on `std.mem` array helpers**: **Done** (`lib/std/mem.gig:2794–2833`) and compile-error tested (`p1_s0_array_*_owned_rejected.gig`).
- **2. Early exit inside aggregate literal**: **Done** (`src/frontend/AstGen.zig:2251–2346, 2746–2840`) — tested in `p1_s0_*` (stdout unchecked due to `EXPECT-OUTPUT:`; passes when run directly).
- **3. Test `with` replacing an owned field**: **Done** in `p1_s0_*` (stdout unchecked due to `EXPECT-OUTPUT:`; passes when run directly).
- **4. Document value-producing `scope` (`break :blk` drains vs outer exit cancels)**: **Done** in `doc/gig-keywords.md:346–351` (not updated in `doc/gig-vs-zig.md`).
- **5. Two unrelated defects (`unique` tuple on `-ofmt=c` and `"ab" ** 3`)**: **Implemented** (`src/codegen/c.zig`, `src/frontend/tokenizer.zig`/`Parse.zig`/`AstGen.zig`/`Sema.zig`); verified empirically on both, **but** no `// ALSO: c-backend` test exists for `unique` tuples.
- **6. Ownership of `for` captures**: **Not done** — still listed as open in `PLAN.md:18` and undocumented in `doc/gig-keywords.md` / `doc/gig-vs-zig.md`.

**Ground Rules (`G1`–`G6`) & Proposal 2 Interaction (`P1`–`P6`)**

- **`G1`**: **Violated** (Stage 2a `comptime_int` abort, Stage 2a diverging-body AIR error, Stage 2 owned array input rejection at `N = 65`).
- **`G2`**: **Conforms** (`Check.zig` changes are scoped to Stage 2a `region` at `repeat` and Stage 2b `L1`–`L4` fold slots; `Lower.zig` changes are scoped to Stage 3 `F11`).
- **`G3` & `G4`**: **Conforms** (`deinit`/`must_consume` semantics and `std.lang.Scope`/`Region` runtime logic unchanged).
- **`G5`**: **Violated** (see Section 1 above).
- **`G6`**: **Conforms** (`unsafe(expr)` is delimited; brace-less `unsafe expr` remains rejected).
- **`P1`–`P6`**: `P2` (reject assigning to fold state) and `P3` (outer `var` mutation in `F1`/`F3`) work; `P4` was not used (`L1`–`L4` was implemented directly, which is allowed, modulo the `S2` and `S6` bugs above).

**Stage 1 (`F1`, `F2`, `F3`, `F6`, `F7`, `F8`, `F9`, `F10`, `F14`)**

- **`F1` (Array-producing `for`)**: Implemented in `AstGen`/`Sema`/`Render`, works at comptime and runtime; **broken** on `A2` unconditional exits, Stage 2a `comptime_int`, `move a` with `|_|`, and unused labels. Missing tests for `A1` (differing lengths), `A5` (`|*x|`), void body, and `A7` (>256 non-plain limit).
- **`F2` (Array spread `..`)**: Implemented (`..x`, `..move x`, `..@splat(v)`, `..(for ...)`); works including Karatsuba-style `..(for ...)`. Missing behavior tests for `..move x` on owned arrays and `..(for ...)`.
- **`F3` (Fold)**: Implemented across `Parse`/`Ast`/`Render`/`AstRlAnnotate`/`AstGen`/`Sema`; **broken** on `G5`/`S2`, `S6` aborts, Stage 2 owned array inputs, and `AstGen.forFoldExpr` passing `.rl = .none` to `break`/`else` (ignoring result type `ri`). Note `S8`: `while` state list is rejected, while `while (c) : (step)` is intentionally retained by Proposal 2 (`var`).
- **`F6` (Aggregate `join`)**: Implemented (`src/Sema.zig:39957–40120`) for tuples and arrays of task handles with `J1`–`J4` checks. Missing tests for mixed error/non-error handles and for canceling an actively running sibling task (`p1_f6_aggregate_join.gig` outputs `try_cancel=0`).
- **`F7` (`with` update-expr-first)**: Implemented (`src/frontend/AstGen.zig:1336–1356`) and works including reading `s` inside `with(move s, .{ .id = s.id + 5 })`; missing a behavior test that actually reads/borrows the target in the update expression.
- **`F8` (`unsafe(expr)`)**: Implemented (`Parse.zig`, `AstGen.zig`, `Render.zig`); missing compile-error test that brace-less `unsafe expr` is still rejected.
- **`F9` (`(A, B)` tuple type)**: Implemented (`Parse.zig:2701–2732`, `AstGen.zig:1716–1758`, `Render.zig`), including `(unique T, U)`, `(&T, U)`, `([]u8, U)`, `(A,)`.
- **`F10` (`frozen` receiver auto-borrow)**: Works (`src/Sema.zig:27765–27781, 30833–30843`); missing negative test that `spawn worker(frozen_val)` is still rejected when `worker` takes `&T`.
- **`F14` (Type options in header)**: Parser/AST/Render/Sema option validation and `@typeInfo` fields implemented; **broken** on `H4`/`H4a`/`H4b`/`H5` and stdlib/test migration (see Section 4 above).

**Stage 2a & 2b**

- **Stage 2a**: Plain loop lowering for `F1` (>64) and `F3` (>64 or runtime) plus `src/Gig/Check.zig:3625–3637` `region` check at `repeat` implemented; **broken** on `F1` `comptime_int` (>64) and `F1` unconditional exits (>64).
- **Stage 2b**: `L1`–`L4` markers (`gig_fold_slot_loads`/`stores` + converged `drop_records`) implemented without drop flags on fold slots; **broken** on `S2`, `S6` aborts, and Stage 2 owned array inputs.

**Stage 3 (`F11`, `F12`, `F13`)**

- **`F11` (`.wipe_on_drop`)**: `W2` rejections (`deinit`, `packed`) work; **`W1` is severely broken** (missing wipes + silent memory corruption of live values + broken test).
- **`F12` (Unannotated fn coercion)**: Shared `Type.canCarryOrigin` (`src/Type.zig:1475–1536`) and `Sema.coerceInMemoryAllowedFns` (`src/Sema.zig:30514–30620`) implemented; **broken** on `R3` for wrapped borrows (`?&Wrap`).
- **`F13` (Library items)**: All 4 items implemented:
  1. `OwnedSlice(T).setSlice` (`lib/std/mem.gig:2919–2934`) — OOB panic + comptime affine guard + tests.
  2. `std.crypto.formatRedacted` (`lib/std/crypto.gig:100–104`) — implemented + tested.
  3. `std.mem` array helpers (`lib/std/mem.gig:2794–2833`) — rewritten with `F1` `for`, `Scratch` and 4 `unsafe` blocks removed, works at comptime (stale comment on lines 2785–2791 still describes `Scratch` and "Gig has no `var`").
  4. `std.Io.reduceWaves` (`lib/std/Io.gig:245–274`) — written using `F1`, `F3`, and `F6` + tested.

**Section 7 (Removed / Out-of-Scope Features)**

- **Conforms**: None of `loop` keyword, brace-less `unsafe expr`, `while` state list, `continue (a, b)`, unlabeled `break v` from `scope`/`region`/`unsafe`, `inline for` literal segments, or `+=`/slice updates in `with` were added.

**Section 10 (Test Suite Gaps Summary)**

- Fix `// EXPECT-OUTPUT:` -> `// EXPECT-STDOUT:` in all 8 `p1_*` behavior/concurrency tests and fix the 4 failing expectations/test bodies (`p1_f11_wipe_on_drop.gig`, `p1_f6_aggregate_join.gig`, `p1_f1_f2_for_array_and_spread.gig`, `p1_f3_fold_stage1_2a_2b.gig`).
- Add `// ALSO: c-backend` and `// ALSO: release` coverage (currently **0** of the `p1_*` tests run on `-ofmt=c` or release modes, including Stage 0's `unique` tuple C-backend fix and `F11` `.wipe_on_drop`).
- Add missing tests required by Section 10: `F1` `|*x|` rejection (`A5`), differing-length rejection (`A1`), void body rejection, >256 non-plain rejection (`A7`), `F2` `..move x` owned array spread & `..(for ...)`, `F3` `_` state name rejection (`S9`) & Stage 2b rejection matrix (region/task handle/unlabeled continue/task borrowing state), `F6` mixed error/non-error handles & running-sibling cancellation, `F7` reading target in `with`, `F8` brace-less `unsafe expr` rejection, `F10` `spawn` with `frozen` value rejection, `F11` conditional drop-flag wipe & move+reassign/copy non-corruption tests, `F12` negative `R1`/`R3` cases (incl. `?&Wrap`), and `F14` all 8 legacy markers + `-Werror` + `T.unsafeSend`/`T.unsafeSync` + migrated existing marker tests.
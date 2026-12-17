# Gig memory-safety conformance review and implementation plan

17 December 2026 · Revision `5c57e4bd` with the stricter test expectations in this review

## TL;DR

**Gig passed the tested memory-safety requirements on Linux x86_64. Its public safety-reporting API failed.**
All 390 project fixtures passed, including the regression cases for all 32 items in the
[16 December report](2026-12-16-memory-safety.md). ReleaseFast and ReleaseSmall performed the
tested bounds checks even though `std.lang.Optimize.runtimeSafety()` reported checks off.
That discrepancy fails a separate API acceptance test. The results establish the behavior of
these programs on the tested targets. They cannot establish safety for every possible program
or thread interleaving.

## Verification results

The [runner](../../test/gig/runner.zig) previously accepted any build failure or any normal
exit without a failure marker in `memory_safety/`. Each of its 47 fixtures now requires
one explicit outcome. The original project suite and the stricter suite both reported 390
passes. Only the stricter results count as evidence below.

| Required outcome | Passed | What the runner verified |
|---|---:|---|
| Compiler rejection | 25 | Compiler exit 1 and the required error diagnostic. For 17 cases with shared diagnostic text, the line and column must also match. An unexpected successful build fails the test before execution. |
| Safety panic | 16 | Successful build, exit 1, the expected `panic: ` message on stderr and empty stdout. A signal, unrelated error or different panic fails. |
| Normal completion | 6 | Successful build, checked result, exit 0, exact completion message and empty stderr. |

All three outcomes reject AIR verifier errors. Runtime failure markers remain additional
failure conditions. The six normal completions check region initialization, relative paths,
URI encoding, float formatting, file mapping and pthread tasks. The formatting and mapping
cases require the specific API errors `BufferTooSmall` and `InvalidArgument` before returning
success. The runner's own tests check missing or conflicting expectations, unrelated diagnostics,
compiler signals, unexpected exit codes, wrong panic messages and absent completion output.

### Traceability to the 16 December report

The original 74 regression fixtures comprise 26 [compile-error cases](../../test/gig/compile_errors),
45 [memory-safety cases](../../test/gig/memory_safety) and three [valid programs](../../test/gig/behavior).
The other two fixtures in `memory_safety/` cover a missing `main` and libc-backed tasks.
The table records the observed outcome for each numbered group. A rejection verifies the
compiler boundary reached by that fixture. It gives no runtime evidence about code after it.

| Item | Requirement | Verified outcome |
|---|---|---|
| 1 | Runtime checks in optimized builds | 7 ReleaseFast panics and 1 ReleaseSmall panic matched their specific diagnostics |
| 2 | Shared access preserves ownership | 6 rejections |
| 3–4 | Affine replication and frozen conversions | 1 rejection each |
| 5–6 | Protected updates and construction | 2 and 1 rejections respectively |
| 7–8 | External data access and ownership across control flow | 2 and 3 rejections respectively |
| 9–10 | Borrow tracking in vectors and unique views | 2 and 3 rejections respectively |
| 11–13 | Region handles, allocator wrappers and task lifetimes | 2, 2 and 3 rejections respectively |
| 14–16 | I/O construction, thread sharing and continuations | 4, 2 and 2 rejections respectively |
| 17 | List and tree cursor validity | 4 collection-specific panics |
| 18 | Lifetime of a multi-array view | 1 rejection |
| 19 | Pool lifetime and allocation identity | 2 rejections and 1 pool identity panic |
| 20–21 | Container access and affine elements | 2 and 3 rejections respectively |
| 22 | Allocator identity | 2 allocator-specific panics |
| 23 | Test allocator access | 1 rejection |
| 24 | Region lifecycle and initialization | 2 rejections and 1 successful zero-initialization check |
| 25–27 | Valid byte conversions, sentinel types and padding | 1 rejection each |
| 28 | Hash state validation | 1 buffer length panic |
| 29–32 | Path, URI, formatting and mapping contracts | 4 successful result checks |

The three previously rejected valid programs also passed. They exercise a getter returning
a stored slice, a copied local value containing a slice and a copied list element whose
backing storage outlives the list. These positive controls check that the compiler still
accepts ordinary use of the APIs.

## What the compiler and runtime are responsible for

The static guarantee depends on the order of operations. [AstGen](../../src/frontend/AstGen.zig)
places cleanups on scope exits. [Sema](../../src/Sema.zig) checks operations requiring
`unsafe` and emits ownership and lifetime markers. [PerThread](../../src/Zcu/PerThread.zig)
calls [GigCheck](../../src/Gig/Check.zig) on the annotated function body before
[GigLower](../../src/Gig/Lower.zig) replaces those markers with ordinary instructions.
The checker determines which moves and drops are legal. Lowering has to preserve those
decisions on each exit, including exits taken only at runtime.

For dynamic indices, allocator identity and task completion, the generated checks and
library implementations also matter. The compiler accepts a safe call to a library method
based on its interface. Its implementation may use `unsafe`. A successful type check alone
cannot establish the behavior of the allocator, scheduler or an external function.

### Evidence by promise

Names refer to fixtures under [test/gig](../../test/gig). Each row pairs a legal operation
with a compiler diagnostic or another observable check. The running examples check values,
cleanup order or both.

| Promise | Evidence | What the test establishes |
|---|---|---|
| One owner after a move | `partial_move_disjoint_ok`, `partial_move_then_whole`, `drop_loop_exits` | A disjoint field remains usable. Moving the whole partially moved value is rejected. A conditional move in one iteration does not suppress cleanup on later iterations, including `continue` and `break`. |
| Cleanup on every exit | `drop_try_existing_owners`, `must_consume_try_exit`, `must_consume_mutex_branches` | An inner guard drops before an outer parameter on both success and propagated error. A ticket must be accounted for on the error path. A mutex token released by `errdefer` permits reacquisition and a subsequent commit. |
| Read-only sharing and freezing | `freeze_while_borrowed`, `frozen_field_transitive`, `scope_borrow_then_freeze` | A live borrow prevents freezing. The child finishes reading before the parent freezes its owner on both cooperative and threaded back ends. |
| Borrowed results stay tied to their sources | `return_region_two_sources`, `region_return_annotation_violation`, `local_stack_escape_return` | Both declared inputs can back a returned view. A temporary selector can expire independently. The compiler diagnoses an undeclared source and a returned local reference. |
| Structured task lifetimes | `spawn_borrow_shorter_region`, `scope_early_exit_cancels_children`, `scope_unjoined_result_drop`, `double_join_rejected` | The compiler checks capture lifetime and single join. The runtime tests observe cancellation and cleanup of unjoined results. |
| One-shot continuations | `oneshot_continuation`, `continuation_parallel_claim_stress`, `continuation_double_resume` | A claim has one winner in the tested schedules, and a consumed handle cannot be reused. These schedules cover a subset of possible interleavings. |
| Tail calls preserve lifetimes | `caller_borrow_and_owner`, `tail_return_inside_region`, `tail_call_local_ref_rejected` | A self-tail call can carry caller-owned input and transfer a single accumulator. The last iteration drops it once. An outstanding local region cleanup or a local reference blocks the call. |
| Explicit unsafe boundary | `comptime_unsafe_boundary`, `comptime_call_unsafe_fn`, `disable_runtime_safety`, `unsafe_boundary_ok` | Calling the same trivial `unsafe fn` at compile time succeeds inside `unsafe` and is diagnosed outside it. Turning checks off requires explicit authority. |
| Owned storage across resize | `owned_slice_resize`, `borrow_slice_use_after_free` | After the last use of the old view, growth preserves the prefix and fills new elements. Shrinking and a zero-length round trip finish with a balanced [test allocator](../../lib/compiler/test_runner.gig). |

The older status notes understated cleanup coverage. `captureDropScope` in AstGen handles
by-value `if`, `while` and `switch` payloads. `emitGigDropImpl` in Sema and
`emitDropOfValue` in lowering handle composite cleanup. The existing
`container_pointee_borrows_and_frozen_drops` case checks aggregate and payload drops.
The new loop test concerns a binding created **inside** the body. It makes no claim about
ownership of a `for` element capture. A `catch` capture binds an error.

## Remaining fix for the public safety policy

**Observed discrepancy.** [`Optimize.runtimeSafety()`](../../lib/std/lang.gig) returned
`true` for `.debug` and `.safe`, and `false` for `.fast` and `.small`. Its enum comments
also describe checks as disabled in the last two modes. In [Sema](../../src/Sema.zig),
`Block.wantSafety` for ordinary runtime code and `Block.wantSafeTypes` default to
`block.want_safety orelse true`. `zirSetRuntimeSafety` requires `unsafe` to disable checks.
The release-mode runtime tests above exercised the actual check. As a separate check,
the C back end emitted a length comparison and an `outOfBounds` branch before a dynamic
slice read in all four modes. A noinline function reading indices 0 and 1 of `"xy"`
returned the expected bytes in each C executable.

1. Keep the compiler's default enabled in every mode. Keep the existing enum tags, aliases
   and method signature. Make the public method report that default for all four tags and
   update the comments in `lib/std/lang.gig`. Define it as a query about the **default**,
   since an optimization mode cannot tell a caller the local setting in an `unsafe` block.
2. Correct the stale build-mode comment on `Block.want_safety` in `src/Sema.zig`. Preserve
   explicit local settings and the distinction between runtime code and compile-time evaluation.
   Keep this policy independent of the host Zig compiler's own optimization mode.
3. Move the [standalone acceptance test](optimize_runtime_safety.gig) into
   `test/gig/behavior/` with the implementation. It reports all four values and fails
   with `TestUnexpectedResult` on this revision. It lives beside this proposal so the
   expected failure is separate from the 390 project fixtures. Building the test in
   each mode reproduced the same two incorrect answers.

```sh
for mode in Debug ReleaseSafe ReleaseFast ReleaseSmall; do
  ./zig-out/bin/gig test -O"$mode" --zig-lib-dir ./lib doc/audit/optimize_runtime_safety.gig
done
```

The change is complete when the query agrees in all four modes, `disable_runtime_safety`
still produces its specific diagnostic and the multi-mode examples below retain their
observable behavior. This fixes the public contract independently of any code generation work.

## Reproducing the conformance run

Host Zig 0.17.1, Gig 0.1.0-dev, Linux x86_64, GCC 15.2.0. Run from the repository root.

```sh
zig build -Dno-lib
zig test test/gig/runner.zig
zig build test-gig -Dno-lib
```

All three runner unit tests passed. The 390 fixtures comprise 28 behavior, 170 compile-error,
39 concurrency, 5 region, 2 tail-call, 47 memory-safety, 90 standard-library, 1 formatter and
8 compatibility cases. Each fixture counts once even when it contains several test blocks or
runs on multiple back ends.

Thirteen fixtures marked `// ALSO: release` ran in Debug, ReleaseSafe, ReleaseFast and
ReleaseSmall. They cover conditional and composite cleanup, ownership transfer, region
borrows, freezing, task completion, cancellation, continuation claims and tail calls.
The 42 fixtures marked `// ALSO: c-backend` also ran with the host C compiler at `-O2`.
No C cases were skipped.

The conclusions apply to the [documented language rules](../../README.md) and
[existing regression suite](../../test/gig). LLVM execution, aarch64 execution and
race-detector runs remain outside this verification. The [original remediation
plan](2026-12-16-memory-safety-fixes.md) records the design behind the historical cases.

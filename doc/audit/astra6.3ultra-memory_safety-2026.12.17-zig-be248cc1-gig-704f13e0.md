# Gig memory-safety conformance review

17 December 2026 · Linux x86_64

Gig revision `704f13e011bda4988f834a2ea285bee06327e73c` plus the runtime-safety
reporting fix and acceptance test described below. The Zig revision in the filename
identifies [Gig's upstream Zig 0.17.1 snapshot](../../PLAN.md),
`be248cc1fdc3cc654f9ec8ba68514bcb93b204fe`. The host compiler reported Zig 0.17.1.

## TL;DR

**Gig passed all tested memory-safety requirements on Linux x86_64, including its public
runtime-safety API.** All 391 project fixtures passed, including the regressions for all
32 items in the [16 December report](2026-12-16-memory-safety.md).
`std.lang.Optimize.runtimeSafety()` now reports the compiler's default correctly in all
four optimization modes. This conformance review found no additional memory-safety
issues in the programs and thread schedules it tested.

## Verification results

The [runner](../../test/gig/runner.zig) previously accepted any build failure or any normal
exit without a failure marker in `memory_safety/`. Each of its 47 fixtures now requires
one explicit outcome. The regular suite also includes the
[optimization-mode acceptance test](../../test/gig/behavior/optimize_runtime_safety.gig).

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

## Runtime safety across optimization modes

The previous revision failed the public reporting requirement. It passed 390 fixtures
while the separate acceptance test failed because `.fast` and `.small` reported checks off.
The corrected [`Optimize.runtimeSafety()`](../../lib/std/lang.gig) returns `true` for
every mode. The compiler's existing enforcement is unchanged. In [Sema](../../src/Sema.zig),
`Block.wantSafety` for ordinary runtime code and `Block.wantSafeTypes` default to
`block.want_safety orelse true`. `zirSetRuntimeSafety` requires `unsafe` to disable checks.
The method reports the mode default, which is independent of a local override.

The acceptance test enumerates every tag of `std.lang.Optimize`. It failed with
`TestUnexpectedResult` before the fix and passed in the regular suite afterward.
It also passed when compiled separately in each of Debug, ReleaseSafe, ReleaseFast and
ReleaseSmall. The shared `-O` help for `build-exe`, `build-obj`, `build-lib`, `test` and
`run` now states the same default.

The ReleaseFast and ReleaseSmall runtime regressions in item 1 checked execution
independently of the API. The `disable_runtime_safety` fixture also verified the compiler
diagnostic for an unauthorized override. In the earlier C back-end check, all four modes
emitted a length comparison and an `outOfBounds` branch before a dynamic slice read.

To reproduce the separate four-mode run, build Gig as described below, then run the loop.

```sh
for mode in Debug ReleaseSafe ReleaseFast ReleaseSmall; do
  ./zig-out/bin/gig test -O"$mode" --zig-lib-dir ./lib test/gig/behavior/optimize_runtime_safety.gig || exit 1
done
```

## Reproducing the conformance run

Host Zig 0.17.1, Gig 0.1.0-dev, Linux x86_64, GCC 15.2.0. Run from the repository root.

```sh
zig build -Dno-lib
zig build test -Dno-lib
zig test test/gig/runner.zig
zig build test-gig -Dno-lib
./zig-out/bin/gig test --zig-lib-dir ./lib lib/std/std.gig
```

All 27 compiler unit tests and all three runner unit tests passed. The compiler formatting
check also passed. The 391 Gig fixtures comprise 29 behavior, 170 compile-error,
39 concurrency, 5 region, 2 tail-call, 47 memory-safety, 90 standard-library, 1 formatter and
8 compatibility cases. Each fixture counts once even when it contains several test blocks or
runs on multiple back ends.

The unfiltered standard-library run also passed. Its four allocator diagnostics are
expected output from the [DebugAllocator tests](../../lib/std/heap/debug_allocator.gig)
for a leak, a double free, an invalid address and a size mismatch.

Thirteen fixtures marked `// ALSO: release` ran in Debug, ReleaseSafe, ReleaseFast and
ReleaseSmall. They cover conditional and composite cleanup, ownership transfer, region
borrows, freezing, task completion, cancellation, continuation claims and tail calls.
The 42 fixtures marked `// ALSO: c-backend` also ran with the host C compiler at `-O2`.
No C cases were skipped.

The conclusions apply to the [documented language rules](../../README.md) and
[existing regression suite](../../test/gig). LLVM execution, aarch64 execution and
race-detector runs remain outside this verification. The [original remediation
plan](2026-12-16-memory-safety-fixes.md) records the design behind the historical cases.

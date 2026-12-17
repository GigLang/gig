# Gig memory-safety conformance review and implementation plan

17 December 2026 · Source revision `279ac22e` plus the tests and runner changes in this review

**The selected tests support Gig's ownership, lifetime and cleanup rules on Linux x86_64.**
All 343 selected fixtures passed. One public API gives the wrong account of the compiler's
runtime-check defaults. The historical safety tests also accept some outcomes that give
too little information to establish which guarantee held. Both issues have a design below.

This review compares [Gig's promises](../../README.md) and [implementation plan](../../PLAN.md)
with compiler policy, documented examples and conformance tests. It does not establish that
arbitrary safe programs are memory-safe or data-race free. It did not search for new
vulnerabilities. The [16 December report](2026-12-16-memory-safety.md) and its
[proposed fixes](2026-12-16-memory-safety-fixes.md) predate `805e0ee7`, which reports
addressing all 32 items. This review did not independently revalidate those 32 fixes.

## TL;DR

**Gig demonstrates substantial but unverified conformance to its memory-safety promise.**

All 343 selected tests passed, providing evidence that ownership, borrowing, lifetime enforcement, deterministic cleanup, and structured concurrency work as intended in the tested scenarios. However, the public safety-reporting API contradicts the compiler’s actual defaults, 47 historical safety tests have overly permissive acceptance criteria, and the previous audit’s 32 findings remain independently unverified. No new memory-safety violation was established by this review. Gig’s memory-safety promise is therefore credible as a design goal and partially demonstrated in implementation, but full conformance cannot yet be certified.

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

## Next implementation

### 1. Make the public safety policy match compilation

**Observed discrepancy.** [`Optimize.runtimeSafety()`](../../lib/std/lang.gig) returned
`true` for `.debug` and `.safe`, and `false` for `.fast` and `.small`. Its enum comments
also describe checks as disabled in the last two modes. In [Sema](../../src/Sema.zig),
`Block.wantSafety` for ordinary runtime code and `Block.wantSafeTypes` default to
`block.want_safety orelse true`. `zirSetRuntimeSafety` requires `unsafe` to disable checks.
The discrepancy concerns reporting. The query does not demonstrate that a generated
program omitted a check.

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
   expected failure is separate from the 343 passing conformance fixtures.

```sh
./zig-out/bin/gig test --zig-lib-dir ./lib doc/audit/optimize_runtime_safety.gig
```

The change is complete when the query agrees in all four modes, `disable_runtime_safety`
still produces its specific diagnostic and the six multi-mode examples below retain their
observable behavior. This fixes the public contract independently of any code generation work.

### 2. Require a specific result for every historical regression

The [runner](../../test/gig/runner.zig) now requires a compiler exit code of 1, a nonempty
expectation and a matching error diagnostic for `compile_errors/` and `zero_zig_compat/`.
The standalone unit test distinguishes diagnostics from filenames, source snippets and notes.

The separate `runMemorySafetyTest` path still accepts **any** unsuccessful build. If the
program builds, it accepts **any** normal exit code provided no failure marker is printed.
For example, a stale API name or an unrelated error exit can count as success. This is a
test-quality issue. The 47 fixtures using this path are excluded from the results here.

Migrate those fixtures by expected outcome, retaining existing flags and marker checks.

| Intended outcome | Required evidence |
|---|---|
| Compiler rejection | Reuse the diagnostic matcher. Require the intended rule and a normal compiler rejection. |
| Successful execution | Require a clean build, exit zero and an assertion on the result or an expected completion message. |
| Safety panic | Require a clean build and the specific panic text and exit status. Gig's [default panic handler](../../lib/std/debug.gig) prints `panic: ` and exits with status 1. |

Use a single outcome per fixture unless the language explicitly permits two outcomes.
Record each allowed result separately in that case. Reject missing expectations, compiler
crashes, AIR verifier diagnostics, signals, unrelated errors and unexpected exit codes.
Keep the existing markers as additional failure conditions. Test the classifier with
synthetic process results before migrating fixtures. Report the count of each outcome and
any skipped backend separately. Finish when every historical fixture has an explicit
expectation and the permissive fallback can be removed.

### 3. Maintain coverage across the compiler and library boundary

Use the existing [remediation plan](2026-12-16-memory-safety-fixes.md) for historical
item numbers. Track each group by the invariant that future changes must preserve.

| Historical items | Where to maintain the invariant | Acceptance evidence |
|---|---|---|
| 1 | Sema defaults and `std.lang.Optimize` | Public policy and runtime expectations agree across optimization modes. |
| 2–4, 8, 10, 21 | Type checking, move analysis, drop lowering and collection element APIs | Legal transfers work and every owned resource has exactly one final disposition on each path. |
| 5–7, 14, 16, 20, 24, 28 | Sema's `unsafe` checks and library constructors | Trusted construction stays explicit. Supported public constructors and normal cleanup have positive examples. |
| 9, 11–13, 17–19 | Borrowed-result summaries, regions, view types and task captures | The lifetime of each returned view follows its backing owner through calls. Owned copies remain usable independently. |
| 15 | Thread-sharing rules and scheduler | Both task back ends preserve cleanup order. Shared mutable state uses the declared synchronization protocol. |
| 22–23 | Allocator identity and test allocation accounting | Each allocation has a matching release. Test accounting distinguishes success, a leak and an invalid release. |
| 25–27, 29–32 | Byte conversions, initialized lengths and library output sizing | Public conversion and sizing contracts specify valid input, returned length and errors. Tests assert the resulting bytes or the declared failure. |

For each supported target, record the compiler revision, target, backend, optimization mode
and outcomes. Keep native execution, generated C, compile-only checks and skipped tests
separate. LLVM execution, aarch64 execution and race-detector evidence remain outside this
run. Require target-specific evidence before extending the claims to those configurations.

## Reproducing the conformance run

Host Zig 0.17.1, Gig 0.1.0-dev, Linux x86_64, GCC 15.2.0. Run from the repository root.

```sh
zig test test/gig/runner.zig
zig build test-gig -Dno-lib \
  -Dtest-filter=behavior/ -Dtest-filter=compile_errors/ \
  -Dtest-filter=concurrency/ -Dtest-filter=regions/ -Dtest-filter=tailcalls/ \
  -Dtest-filter=stdlib/ -Dtest-filter=fmt/ -Dtest-filter=zero_zig_compat/
```

The runner unit test passed. The 343 fixtures comprise 28 behavior, 170 compile-error,
39 concurrency, 5 region, 2 tail-call, 90 standard-library, 1 formatter and 8 compatibility
cases. The count includes 12 new fixtures. Each fixture counts once even when it contains
several test blocks or runs on multiple back ends.

The six fixtures marked `// ALSO: release` are `drop_loop_exits`, `drop_try_existing_owners`,
`must_consume_mutex_branches`, `scope_borrow_then_freeze`, `return_region_two_sources` and
`caller_borrow_and_owner`. Each ran in Debug, ReleaseSafe, ReleaseFast and ReleaseSmall.
They also ran as part of the 42 cases marked `// ALSO: c-backend` with the host C compiler
at `-O2`. No C cases were skipped.

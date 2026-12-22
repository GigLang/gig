# Port notes: driver configuration, instrumentation, and linker leafs

Batch: `src/build_options.gig`, `src/dev.gig`, `src/tracy.gig`, `src/crash_report.gig`, `src/Compilation/Config.gig`, `src/link/table_section.gig`, `src/link/Queue.gig`, and `src/link/LdScript.gig`. Guide: [`../compiler-porting.md`](../compiler-porting.md) and [`../zig-to-gig.md`](../zig-to-gig.md).

Verify individual leaf modules with:

```sh
GIG=./zig-out/bin/gig0
$GIG fmt --check src/build_options.gig src/dev.gig src/tracy.gig src/crash_report.gig \
    src/Compilation/Config.gig src/link/table_section.gig src/link/Queue.gig src/link/LdScript.gig
for f in src/build_options.gig src/dev.gig src/tracy.gig src/crash_report.gig \
    src/Compilation/Config.gig src/link/table_section.gig src/link/Queue.gig src/link/LdScript.gig; do
    $GIG test -Werror --zig-lib-dir lib --cache-dir "$(mktemp -d)" "$f"
done
```

## Ported

| Gig file | Zig original | Covered | Deviations | Tests |
|---|---|---|---|---|
| `src/build_options.gig` | `build.zig` (`exe_options`) | `version` (`"0.2.0"`), `semver` (`0.2.0`), `mem_leak_frames`, `have_llvm` + `llvm_has_*` flags (`false`), `debug_gpa`, `DevEnv` + `dev` (`.full`), `IoMode` + `io_mode` (`.threaded`), `ValueInterpretMode` + `value_interpret_mode` (`.direct`), `enable_debug_extensions` (`true`), `enable_logging` (`true`), `enable_tracy*` (`false`), `tracy_callstack_depth` (`6`), `value_tracing` (`false`) | Pure-Gig static module replacing Zig's generated `@import("build_options")` step | 1 |
| `src/dev.gig` | `src/dev.zig` (395 lines) | `Env` (all 17 variants), `Feature` (all 55 variants), `Env.supports`, `Env.supportsAny`, `Env.supportsAll`, `check`, `checkAny`, `checkAll`, `env` | Imports `@import("build_options.gig")`; slice parameters use Gig's `[]Feature` | 1 (full matrix over `.full`, `.ast_gen`, `.sema`, `.cbe`, `.@"x86_64-linux"`, plus `check*`) |
| `src/tracy.gig` | `src/tracy.zig` (298 lines) | `enable`, `enable_allocation`, `enable_callstack`, `callstack_depth`, `Ctx` (`end`, `addText`, `addTextFmt`, `setName`, `setColor`, `setValue`), `trace`, `traceNamed`, `frameMark`, `frameMarkNamed`, `Frame`, `namedFrame`, `alloc`, `free`, `fiberEnter`, `fiberLeave`, `MessageSeverity`, `PlotConfig`, `plotConfig`, `plotInt`, `message`, `messageColor`, `messageCopy`, `messageColorCopy`, `Allocator` | Safe zero-cost no-op implementation when `enable_tracy == false`; removes global `var tracy_arena` and C++ `extern fn` declarations; `alloc`/`free` accept `anytype` so safe slices/references need no `unsafe` | 1 |
| `src/crash_report.gig` | `src/crash_report.zig` (222 lines) | `enabled`, `default_argv0`, `panic` (`std.debug.FullPanic`), `debug.handleSegfault`, `LinkSnapshotStatus`, `AnalyzeFrame`, `AnalyzeBody` (`push`, `setBodyIndex`, `pop`, `currentInst`), `CodegenFunc` (`start`, `stop`), `LinkerOp` (`start`, `stop`), `Context`, `writeCrashContext`, `dumpCrashContextToStderr` | Replaces forbidden global `pub var zig_argv0` and `threadlocal var current` pointer stacks (`V4`) with explicit value-typed `Context` descriptors formatted to `&std.Io.Writer` | 2 |
| `src/Compilation/Config.gig` | `src/Compilation/Config.zig` (590 lines) | `Config`, `ResolveOptions` (`Options` alias), `ResolveError`, `resolve`, `CFrontend`, `DwarfFormat`, `DebugFormat`, `SanitizeC`, `LtoMode`, `BackendFeature`, `ResolvedTarget`, plus local `std.Target` / backend validation helpers (`isDarwin`, `isGnuLibC`, `isMuslLibC`, `isFreeBSDLibC`, `isNetBSDLibC`, `isOpenBSDLibC`, `requiresLibC`, `targetRequiresLibC`, `ptrBitWidth`, `canDynamicLink`, `canStaticLinkExe`, `libCNeedsLibUnwind`, `libCxxNeedsLibUnwind`, `requiresPie`, `defaultPie`, `requiresPic`, `requiresPicForDynamicLink`, `defaultUnwindTables`, `resolveCodeModel`, `defaultSanitizeC`, `hasLlvmSupport`, `hasLldSupport`, `preferNewLinkerOverLld`, `hasNewLinker`, `selfHostedBackendIsAsRobustAsLlvm`, `hasDebugInfo`, `zigBackend`, `backendSupportsFeature`) | Self-contained leaf module: defines `SanitizeC`, `LtoMode`, `DwarfFormat`, and `ResolvedTarget` locally; reads `root.build_options.have_llvm` when present (`have_llvm` override on `ResolveOptions` for standalone testing); also resolves/validates `backend`, `root_pic`, `root_unwind_tables`, and `root_code_model` | 3 |
| `src/link/table_section.gig` | `src/link/table_section.zig` (59 lines) | `TableSection(Entry)`: `Index`, `init`, `allocateEntry`, `freeEntry`, `getIndex`, `contains`, `getEntry`, `count`, `liveCount`, `freeCount`, `format`, `Formatter` + `fmt()` | Consume-and-return `unique` struct over `std.ArrayList` and `std.AutoHashMap`; pre-reserves `free_list` capacity in `allocateEntry` so `freeEntry` is infallible without `catch {}` or `undefined` writes | 2 |
| `src/link/Queue.gig` | `src/link/Queue.zig` (235 lines) | `IndexedQueue(T)` generic index-cursor FIFO queue + two-phase linker `Queue` (`buffer_size`, `batch_size`, `PrelinkTask`, `ZcuTask`, `StepAction`, `init`, `initCapacity`, `enqueuePrelink`, `enqueuePrelinkOne`, `dequeuePrelink`, `finishPrelinkQueue`, `completePrelinkBarrier`, `enqueueZcu`, `dequeueZcu`, `finishZcuQueue`, `setIdleTasksRemaining`, `cancel`, `nextAction`) | Pure-Gig index-based queue (`PathIndex`, `NavIndex`, `CodegenTaskIndex`, `TypeIndex`, `TrackedInstIndex` as `u32` handles) without detached `std.Io.Future` or raw `*Compilation` pointers | 2 |
| `src/link/LdScript.gig` | `src/link/LdScript.zig` (450 lines) | `LdScript`, `Arg`, `Error`, `Diagnostic`, `ParseOutcome`, `parse`, `parseDetailed`, `deinit`, `argsSlice`, GNU ld `OUTPUT_FORMAT` (1-arg, 3-arg endian, brace form, quoted strings), `INPUT`, `GROUP`, `AS_NEEDED`, comments (`/* ... */`, including `/**/`), line/column diagnostics | Returns `unique LdScript` owning `unique OwnedSlice(Arg)` with automatic `deinit`; pure value `Tokenizer.next() -> (Tokenizer, Token)` and consume-and-return `unique Parser`; `parseDetailed` returns structured `ParseOutcome` instead of mutating `*link.Diags` | 3 |

## Deviations

1. **Zero global or `threadlocal` mutable state (`V4`):**
   * `src/tracy.zig` kept a global `var tracy_arena: std.heap.ArenaAllocator` for leaked frame-name strings and C++ `extern fn` hooks. `src/tracy.gig` enforces `enable == false` at `comptime` and provides pure inline no-ops plus a pass-through `tracy.Allocator`.
   * `src/crash_report.zig` relied on `pub var zig_argv0` and three `threadlocal var current` stacks (`AnalyzeBody`, `CodegenFunc`, `LinkerOp`). `src/crash_report.gig` models crash state as explicit copyable `Context` values passed to `writeCrashContext` / `dumpCrashContextToStderr`, while still exposing `pub const panic = std.debug.FullPanic(...)` for root-module installation.
2. **Self-contained leaf boundaries for standalone `gig0 test`:**
   * Running `gig0 test src/Compilation/Config.gig` sets the module root directory to `src/Compilation/`, so `@import("../build_options.gig")` is rejected as importing outside the module path. `Config.gig` instead inspects `@import("root").build_options.have_llvm` via `@hasDecl` (defaulting to `false`) and exposes `ResolveOptions.have_llvm` so both Stage-1 self-hosted (`have_llvm = false`) and LLVM/LLD (`have_llvm = true`) configurations are unit-tested standalone.
   * `std.Target` in `lib/std/Target.gig` intentionally omits target policy methods (`isDarwin`, `isGnuLibC`, `isMuslLibC`, `requiresLibC`, `ptrBitWidth`) and `Cpu.features`. `Config.gig` provides clean local helpers over `std.Target` and an explicit `wasm_has_atomics_and_bulk_memory` option on `ResolveOptions`.
3. **Structured linker queue & diagnostics without raw pointers or unstructured futures:**
   * Gig's `std.Io` intentionally omits detached `Future` handles in favor of lexical `scope { spawn ... join ... }`. `src/link/Queue.gig` expresses the two-phase prelink/ZCU task pipeline as a pure `unique` state machine backed by `IndexedQueue(T)` (`ArrayList(T)` + `head: usize` cursor with automatic compaction past `buffer_size`).
   * `src/link/table_section.gig` pre-reserves `free_list` capacity during `allocateEntry` so `freeEntry` can push recycled indices via `appendAssumeCapacity` without risking OOM consumption of `free_list` or writing `undefined` into `entries`.
   * `src/link/LdScript.gig` replaces `diags: *link.Diags` mutation with `parseDetailed(...) -> ParseOutcome` (preserving exact 0-based line, column, and offending token slice) and `parse(...) -> Error!unique LdScript`. It also fixes two edge cases in upstream `LdScript.zig`: empty `/**/` comments and scripts without a trailing newline or delimiter at EOF, plus support for quoted literals and 3-argument `OUTPUT_FORMAT(default, big, little)`.

## Findings

1. **`std.testing.expectError` cannot test functions returning `Error!unique T` (`WALL-STDLIB` / `WALL-LANGUAGE`):**
   `expectError` in `lib/std/testing.gig` unwraps `if (actual_error_union) |payload|` without `move`, which triggers *"a part of a value of type `Error!unique T` is destroyed on some control-flow paths before the value itself... write `move` where it is bound"*.
   ```gig
   // Workaround in tests for fallible constructors/transitions returning `unique T`:
   if (q.enqueueZcu(.files_ready)) |unexpected_q| {
       _ = move unexpected_q;
       return error.TestExpectedError;
   } else |err| {
       try std.testing.expectEqual(@as(EnqueueError, error.Closed), err);
   }
   ```
2. **Formatting `&unique T` with `{f}` fails in `std.Io.Writer.printValue` (`WALL-STDLIB`):**
   Passing `&ts` (where `ts: unique TableSection(u64)`) to `std.fmt.allocPrint(gpa, "{f}", .{&ts})` fails inside `lib/std/Io/Writer.gig` (`w.printValue(fmt, options, value.*, max_depth)`) because dereferencing `value.*` attempts to copy the `unique` struct before dispatching to `format(self: &Self, ...)`. Providing a lightweight copyable view (`pub const Formatter = struct { section: &Self, pub fn format(...) ... }; pub fn fmt(self: &Self) Formatter`) enables `{f}` formatting cleanly (`ts.fmt()`).
3. **Struct literal inference for composite structs holding `unique` fields:**
   Writing `var parser = Parser{ ... };` (where `Parser` has a `unique ArrayList(Arg)` field) gives `parser` the plain type `Parser` rather than `unique Parser`, causing method calls expecting `self: unique Parser` to report `'run' is not a member function`. Annotating `var parser: unique Parser = .{ ... };` (or returning `unique Parser` from `Parser.init`) resolves method dispatch immediately.
4. **Standalone `gig0 test` module-path root restriction:**
   Invoking `gig0 test src/Compilation/Config.gig` roots the anonymous module at `src/Compilation/`, rejecting `@import("../build_options.gig")` with `error: import of file outside module path`. Leaf modules nested in subdirectories can stay standalone-testable while still integrating with umbrella roots (`src/compiler.gig`, `src/main.gig`) by reading root-exposed options via `@hasDecl(@import("root"), "build_options")`.

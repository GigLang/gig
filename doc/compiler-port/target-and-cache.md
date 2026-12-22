# Port notes: content-addressed cache, target query layer, and CLI printers (`Cache`, `target`, `print_env`, `print_targets`)

Batch `target-and-cache`. Conventions follow [`../compiler-porting.md`](../compiler-porting.md) and [`../zig-to-gig.md`](../zig-to-gig.md).
Every module in this batch is 100% safe Gig (`0` `unsafe` blocks across all 4 `.gig` files) and carries inline unit tests verified with leak-checking `std.testing.allocator` and real `/tmp` filesystem sandboxes (`std.os.tmp.uniqueName`):

```sh
GIG=./zig-out/bin/gig0
for f in src/support/Cache.gig src/target.gig src/print_env.gig src/print_targets.gig; do
    $GIG fmt --check "$f"
    $GIG test -Werror --zig-lib-dir lib --cache-dir "$(mktemp -d)" "$f"
done
```

## Ported

| Gig file | Zig original | Covered | Deviations from Zig | Tests |
|---|---|---|---|---|
| `src/support/Cache.gig` | `std.Build.Cache` (`Cache.zig`, `Cache/Directory.zig`, `Cache/Path.zig`) | `bin_digest_len` (`16`), `hex_digest_len` (`32`), `BinDigest`, `HexDigest`, `binToHex`, `hexToBin`, `digestEql`, `Hasher` (`init`, `initKeyed`, `update`, `updateInt`, `updateBool`, `updateBytes`, `updateOptionalBytes`, `updateListOfBytes`, `peekBin`, `peekHex`, `finalResult`, `final`, `hashBytes`, `hashBytesHex`), `Directory` (`cwd`, `init`, `pathOrDot`, `pathOrEmpty`, `@"join"`, `joinZ`, `eql`, `format`), `Path` (`cwd`, `initCwd`, `subPathOpt`, `subPathOrDot`, `basename`, `stem`, `dirname`, `joinStringAlloc`, `joinStringZAlloc`, `joinSubPathAlloc`, `eql`, `format`), `Directories` (`withoutLocalCache`), `Manifest` (`init`, `addBytes`, `addInt`, `addBool`, `addDepFile`, `addDepFilePath`, `depCount`, `depPath`, `manifestKey`, `manifestSubPath`, `hit`, `writeManifest`, `peekBin`, `peekHex`, `finalBin`, `final`) | Backed by `std.crypto.hash.Blake3` instead of `SipHash128(1, 3)`; consume-and-return `Hasher` and `Manifest`; `Directory.@"join"` escapes the `join` keyword and returns `unique OwnedSlice(u8)`; `Manifest` omits `pub fn deinit` (owned `ArrayList` and `Hasher` fields drop automatically), annotates `region(self)` on slice-taking methods, and writes human-readable `<cache_dir>/h/<hex>.txt` atomically via temp-file rename | 6 test blocks + `refAllDecls`: hex round-trips & invalid inputs, Blake3 reference vector & length-prefixed framing + `std.hash.autoHash`, `Directory`/`Path`/`Directories` joins & `{f}` formatting, real `/tmp` manifest miss/write/hit/same-size edit/delete invalidation, transitive post-miss dependency discovery (including paths with spaces), and zero-file + corrupt-manifest fallback |
| `src/target.gig` | `src/target.zig` (999 lines) + `std.Target` / `std.zig.target` query helpers | `Alignment` / `TargetAlignment` (`enum(u6)` power-of-2 + `.none`, `toByteUnits`, `fromByteUnits`, `fromNonzeroByteUnits`, `toLog2Units`, `fromLog2Units`, `toMemAlignment`, `fromMemAlignment`, `order`, `compare`, `compareStrict`, `max`, `maxStrict`, `min`, `minStrict`, `offset`, `forward`, `backward`, `check`), `Feature`, `CType`, `ArchOsAbi`, `available_libcs`, `orderSemanticVersion`, `osArchName`, `zigTriple`, `linuxTriple`, `hurdTuple`, `standardDynamicLinkerPath`, `ptrBitWidth`, `ptrBitWidthArchAbi`, `stackAlignment`, `stackGrowth`, `cCharSignedness`, `cTypeBitSize`, `cTypeByteSize`, `cTypeAlignment`, `cTypePreferredAlignment`, `cMaxIntAlignment`, `intAlignment`, `intByteSize`, `isLibCLibName`, `isLibCxxLibName`, `canBuildLibC`, arch/OS/ABI/libc predicates (`isArm`, `isMIPS*`, `isPowerPC*`, `isSpirV`, `isNvptx`, `isDarwin`, `isBSD`, `isGnu`, `isMusl`, `isAndroid`, `isOpenHarmony`, `isMinGW`, `isGnuLibC`, `isMuslLibC`, `isWasiLibC`, `requiresLibC`, ...), `default_stack_protector_buffer_size`, `canDynamicLink`, `canStaticLinkExe`, `libCNeedsLibUnwind`, `libCxxNeedsLibUnwind`, `requiresPie`, `requiresPic`, `requiresPicForDynamicLink`, `picLevel`, `supports_fpic`, `defaultPie`, `alwaysSingleThreaded`, `defaultSingleThreaded`, `useEmulatedTls`, `hasValgrindSupport`, `hasLlvmSupport`, `hasLldSupport`, `preferNewLinkerOverLld`, `hasNewLinker`, `selfHostedBackendIsAsRobustAsLlvm`, `supportsStackProbing`, `supportsStackProtector`, `clangSupportsStackProtector`, `libcProvidesStackProtector`, `supportsReturnAddress`, `classifyCompilerRtLibName`, `hasDebugInfo`, `defaultCompilerRtOptimizeMode`, `canBuildLibCompilerRt`, `hasCompilerRt`, `canBuildLibUbsanRt`, `wantsZigC`, `hasRedZone`, `libcFullLinkFlags`, `clang*`, `dwarfSupportsUnwinding`, `defaultUnwindTables`, `defaultAddressSpace`, `supportsAddressSpace`, `addrSpaceCastIsValid`, `shouldBlockPointerOps`, `isDynamicAMDGCNFeature`, `llvmMachineAbi`, `defaultFunctionAlignment`, `minFunctionAlignment`, `supportsFunctionAlignment`, `functionPointerMask`, `supportsTailCall`, `supportsThreads`, `libcFloatPrefix`, `libcFloatSuffix`, `compilerRtFloatAbbrev`, `compilerRtIntAbbrev`, `fnCallConvAllowsZigTypes`, `zigBackend`, `defaultCompilerBackend`, `backendSupportsFeature` | Takes `&std.Target` instead of `*const std.Target`; `zigTriple`, `linuxTriple`, and `hurdTuple` return `unique OwnedSlice(u8)`; aligned to `lib/std/Target.gig` enum tags (`ObjectFormat.@"raw"`, `.goff`, `.xcoff`; `Os.Tag` `.solaris`/`.aix`; `Abi` `.gnuilp32`/`.glsl450`) and `Cpu.model_name: []u8`; self-contained `Alignment` and `Feature` enums avoid circular dependencies on `InternPool`/`Zcu` | 5 test blocks + `refAllDecls`: `Alignment` conversions/rounding, `ptrBitWidth`/`stackAlignment`/`cTypeBitSize`/`cTypeAlignment`/`cTypePreferredAlignment` across LP64/LLP64/x32/i386/m68k/AVR/OpenGL (verifying `preferred >= abi` invariant across all `CType`s), `zigTriple` & `osArchName`, PIC/PIE/linking/compiler-rt/backend feature matrix, and address spaces + dynamic linker + AMDGCN dynamic features |
| `src/print_env.gig` | `src/print_env.zig` (42 lines) | `default_version`, `EnvVar` (32 Gig/Zig compiler environment variables + `getFromProcess`), `EnvOverride`, `Options`, `cmdEnv`, `cmdEnvWithOptions`, `writeZonString` | Streams ZON directly to `&std.Io.Writer` without `std.zon.Serializer`; emits both `.gig_exe` and `.zig_exe` alongside `.lib_dir`, `.std_dir`, `.global_cache_dir`, `.version`, `.target`, and `.env`; reads `std.process.getenv` by default or deterministic `Options.env_overrides` in tests; defaults version to `builtin.gig_version_string` so standalone tests need no `@import("build_options")` | 3 test blocks + `refAllDecls`: ZON string escaping (quotes, backslashes, whitespace, NUL/`0xff`), deterministic `cmdEnvWithOptions` ZON verification, and empty cwd-relative paths + `WriteFailed` propagation without leaks |
| `src/print_targets.gig` | `src/print_targets.zig` (133 lines) | `cmdTargets`, `cmdTargetsWithArgs` | Streams ZON directly to `&std.Io.Writer` listing `.arch`, `.os`, `.abi`, `.ofmt`, `.libc` (`target.available_libcs`), and `.native` (`triple`, `cpu.{arch, name, features}`, `os`, `abi`, `ofmt`) without reading out-of-scope `libs/glibc.zig` `abilists` or per-arch CPU feature tables absent from `lib/std/Target.gig` | 2 test blocks + `refAllDecls`: cross-target (`aarch64-linux-musl`, `-ofmt=c`) ZON structure verification across all sections and `builtin.target` + `WriteFailed` error propagation without leaks |

## Deviations

1. **Content-addressed Blake3 manifests over `<cache_dir>/h/<hex>.txt` (`Cache.gig`):**
   * `Cache.Hasher` wraps `std.crypto.hash.Blake3` in consume-and-return style (`init`, `update`, `updateInt`, `updateBool`, `updateBytes`, `peekBin`/`peekHex`, `finalResult`/`final`) and satisfies `std.hash.autoHash`'s linear hasher interface directly.
   * `Cache.Manifest` separates its lookup key (`key_hasher`, locked when `hit()` runs) from its dependency table (`path_bytes: unique ArrayList(u8)` + `deps: unique ArrayList(DepFile)`). Dependencies registered *before* `hit()` contribute their path names to the lookup key, while transitive dependencies discovered *after* `hit()` (on a cache miss) are persisted into `<cache_dir>/h/<key_hex>.txt` and reloaded on subsequent `hit()` checks so `final()` produces identical 32-char hex artifact digests on both misses and hits.
   * `hit()` verifies both file size and Blake3 content digest on disk rather than relying on coarse filesystem `mtime` ticks, eliminating sub-millisecond `tmpfs` race windows without sleeping.
   * `Manifest` omits `pub fn deinit` because all owned fields (`unique ArrayList`s and `unique Hasher`) have automatic destructors, and annotates `region(self)` on methods accepting borrowed `[]u8` / `Path` slices so callers can pass short-lived stack slices without coupling lifetimes to `self.gpa`.
2. **Self-contained `target.gig` query layer over lean `lib/std/Target.gig`:**
   * Because `lib/std/Target.gig` intentionally defines pure immutable target data types (`Target`, `Cpu`, `Os`, `Abi`, `ObjectFormat`, `DynamicLinker`) without Zig's 3,800-line `Target.zig` method surface or per-architecture CPU feature tables, `src/target.gig` provides both the compiler policy functions of `src/target.zig` and the target ABI/layout/triple utilities (`ptrBitWidth`, `stackAlignment`, `cTypeBitSize`, `cTypeByteSize`, `cTypeAlignment`, `cTypePreferredAlignment`, `osArchName`, `zigTriple`, `available_libcs`, `canBuildLibC`, etc.).
   * `target.Alignment` mirrors `InternPool.Alignment` (`enum(u6)` log2 encoding + `.none`) with `toMemAlignment` / `fromMemAlignment` bridges to `std.mem.Alignment`, allowing `target.gig` to compile standalone before `InternPool` and `Zcu` are ported.
   * `Target.Os.version_range` in `lib/std/Target.gig` is already a safe tagged union (`VersionRange`), so `linuxAndroidApiLevel` and `canBuildLibC` pattern-match on active tags instead of accessing untagged union fields.
3. **Direct ZON emission in `print_env.gig` and `print_targets.gig`:**
   * `lib/std/std.gig` does not include `std.zon`; both CLI printers emit canonical 4-space-indented ZON directly to `&std.Io.Writer` with full string escaping.
   * `print_env.gig` emits both `.gig_exe` and `.zig_exe` for tool compatibility and accepts optional `EnvOverride` slices so tests remain 100% hermetic without mutating process state.

## Not ported

| Module or function | Size of original | Reason | Category |
|---|---|---|---|
| `std.Build.Cache.DepTokenizer` & binary `Manifest` flock/stat-granularity machinery | ~1,600 lines of `Cache.zig` | Replaced by deterministic Blake3 `<cache_dir>/h/<hex>.txt` manifests with atomic temp-file rename in `src/support/Cache.gig` | WALL-DESIGN |
| `glibc.abilists` loading (`glibc` tuple) and per-arch `cpus` / `cpu_features` tables in `print_targets.gig` | ~45 lines of `print_targets.zig` | `src/libs/glibc.zig` is out of scope for the Linux `x86_64` / `-ofmt=c` compiler port, and `lib/std/Target.gig` stores `Cpu.model_name: []u8` without per-arch CPU feature bitsets | OUT-OF-SCOPE (`libs/glibc`) / DEPENDS (`Target`) |

## Findings

1. **`with(move self, .{ .field = self.field.consume() })` partially moves `self` before `with` runs (`WALL-LANGUAGE`):**
   When `self` is a `unique` composite struct (without `pub fn deinit`) containing `unique` fields such as `key_hasher: unique Hasher` or `deps: unique ArrayList(DepFile)`, evaluating `self.key_hasher.updateBytes(bytes)` inside the update struct literal moves `self.key_hasher` out of `self` first, causing `move self` in `with(move self, ...)` to fail with `use of partially moved unique value ... a field of it was moved out earlier`. Destructuring/moving all fields into a fresh struct literal `.{ .gpa = self.gpa, .key_hasher = self.key_hasher.updateBytes(bytes), ... }` compiles cleanly.
   ```gig
   const std = @import("std");
   const Box = struct {
       list: unique std.ArrayList(u8),
       fn push(self: unique Box, b: u8) !unique Box {
           return .{ .list = try self.list.append(b) };
       }
   };
   test "reconstruct composite unique struct" {
       var b: Box = .{ .list = std.ArrayList(u8).init(std.testing.allocator) };
       b = try b.push('x');
       try std.testing.expectEqual(@as(usize, 1), b.list.len);
   }
   ```
2. **Accessing `self.gpa` inside `defer` in a method that moves `self` on return triggers use-after-move:**
   In `fn addDepFile(self: unique Manifest, ...)`, writing `defer self.gpa.free(u8, move joined); return self.addDepFilePath(...);` fails with `use of moved unique value` because `defer` executes after `self` has been consumed by `self.addDepFilePath(...)`. Copy `const gpa = self.gpa;` to a local scalar binding before `defer gpa.free(...)`.
3. **`lib/std/SemanticVersion.gig` currently omits `order`:**
   `lib/std/SemanticVersion.gig` defines `{ major, minor, patch, pre, build }` and a stub `parse`, without `SemanticVersion.order`. `src/target.gig` defines `pub fn orderSemanticVersion(a: std.SemanticVersion, b: std.SemanticVersion) std.math.Order` for OS and glibc minimum-version comparisons in `canBuildLibC`.
4. **Enum tag drift between `lib/std/Target.gig` and Stage-0 `std.Target`:**
   * `Target.ObjectFormat` in `lib/std/Target.gig` escapes `.@"raw"` (Gig keyword) and includes `.goff` and `.xcoff`.
   * `Target.Abi` includes `.gnuilp32`, `.code16`, `.cygnus`, `.macabi`, `.opencl`, `.glsl450`, `.vulkan` and omits Stage-0's `.x32`, `.abin32`, `.call0`.
   * `Target.Os.Tag` includes `.solaris` and `.aix` and omits Stage-0's `.maccatalyst`, `.managarm`, `.ashetos`, `.@"switch"`, `.@"3ds"`, `.wiiu`, `.gba`, `.psx`, `.psp`, `.vita`, `.tios`.
   All switches in `src/target.gig` are written against `lib/std/Target.gig`'s exact tag sets and verified via `std.testing.refAllDecls(@This())`.
5. **Borrowing comptime `Writer.failing` via a `const` local triggers the `!Sync` global-constant check (`WALL-DESIGN`):**
   `std.Io.Writer` contains raw pointer fields (`ctx: ?*raw anyopaque`, `_unsync: [0]*raw u8`). Binding `const fail_w = Writer.failing;` and passing `&fail_w` promotes the comptime-known `Writer` into an anonymous static constant and fails with `declaring a global constant that contains a raw pointer (not thread-safe / 'Sync') requires an 'unsafe' block or 'unsafe fn'`. Using a stack-allocated fixed buffer (`const tiny = Writer.Fixed(4).init(); const fail_w = tiny.writer();`) tests `error.WriteFailed` propagation in 100% safe code.

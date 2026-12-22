# Port notes: x86_64 ABI, Machine IR + emitter, register allocator, and constant pool

Batch: `src/codegen/x86_64/abi.gig`, `src/codegen/x86_64/Mir.gig`, `src/register_manager.gig`, and `src/link/ConstPool.gig`. Guide: [`../compiler-porting.md`](../compiler-porting.md) and [`../zig-to-gig.md`](../zig-to-gig.md).

Verify formatting and unit tests with:

```sh
GIG=./zig-out/bin/gig0
$GIG fmt --check \
    src/codegen/x86_64/abi.gig \
    src/codegen/x86_64/Mir.gig \
    src/register_manager.gig \
    src/link/ConstPool.gig

for f in \
    src/register_manager.gig \
    src/codegen/x86_64/Mir.gig \
    src/link/ConstPool.gig; do
    $GIG test -Werror --zig-lib-dir lib --cache-dir "$(mktemp -d)" "$f"
done
```

(`src/codegen/x86_64/abi.gig` imports `../../register_manager.gig` and `../../target.gig`, so test it via an umbrella root inside `src/`.)

## Ported

| Gig file | Zig original | Covered | Deviations | Tests |
|---|---|---|---|---|
| `src/codegen/x86_64/abi.gig` | `src/codegen/x86_64/abi.zig` (651 lines) | `Class` (`integer`, `sse`, `sseup`, `x87`, `x87up`, `complex_x87`, `none`, `memory`, `win_i128`, `float`, `float_combine`, Clang vector split classes, `isX87`, `isSse`, `canonicalSystemV`, `combineSystemV`), `Context`, `ContainerLayout`, `TargetFeatures`, `TypeLayoutDesc` (`void_val`, `bool_val`, `int`, `enumBits`, `errorSetBits`, `float`, `ptr`, `slice`, `externStruct`, `externStructExplicit`, `packedStruct`, `externUnion`, `packedUnion`, `array`, `vector`, `optionalPtr`, `optionalValue`, `complex_f80`), `classifySystemV`, `classifySystemVTarget`, `classifyWin64` (`classifyWindows`), `classifyWin64Target`, `zigcc`, `SysV`, `Win64`, `getCalleePreservedRegs`, `getCallerPreservedRegs`, `getCAbiIntParamRegs`, `getCAbiX87ParamRegs`, `getCAbiSseParamRegs`, `getCAbiIntReturnRegs`, `getCAbiX87ReturnRegs`, `getCAbiSseReturnRegs`, `getCAbiLinkerScratchReg`, `gp_regs`, `x87_regs`, `sse_avx_regs`, `allocatable_regs`, `RegisterManager`, `RegisterManagerFor`, `RegisterBitSet`, `RegisterClass` (`gp`, `gphi`, `x87`, `sse`) | Decouples System V AMD64 eightbyte merger and Win64 classification from `Zcu`/`InternPool` via `TypeLayoutDesc` and explicit `TargetFeatures` (`soft_float`, `avx`, `avx512f`); adds `Class.complex_x87` tag and `Class.canonicalSystemV` helper alongside `complex_x87_slots`; enforces unaligned C struct field -> `MEMORY` per System V Section 3.2.3 | 3 |
| `src/codegen/x86_64/Mir.gig` | `src/codegen/x86_64/Mir.zig` (2,130 lines) + `Lower.zig` (687 lines) + `Emit.zig` local/symbol emission | `Mir` (`instructions: unique OwnedSlice(Inst)`, `extra: unique OwnedSlice(u32)`, `string_bytes`, `locals`, `table`, `frame_locs`, `deinit`, `instCount`, `getInst`), `Inst` (`Index`, all 231 `Fixes` + `fromCond`, all 251 `Tag`, `Ops` including `.pseudo_label_none` & `.sym`, safe tagged `Data`), `RegisterList`, `NullTerminatedString`, `Local`, `FrameLoc`, `Imm32`, `Imm64`, `Memory` (`Info`, `encode`, `decode`), `readImm32Extra`, `readImm64Extra`, `readMemoryExtra`, `resolveFrameAddr`, `resolveMemoryExtra`, `Reloc` (`Kind`, `Target`), `EmitOptions`, `EmitError`, `EmitResult`, `emit`, `emitWithOptions`, `Builder` (`init`, `addInst`, `addLabel`, `patchBranchTarget`, `addMemoryExtra`, `addImm32AndMemoryExtra`, `addImm64Extra`, `addString`, `addFrameLoc`, `finish`) | Combines `Mir.zig` IR storage with `Lower.zig` instruction lowering (`mnemonic_table`, `fixes_prefix_table`, stack-probe/IEEE-754 parity/callee-saved register-list pseudos) and two-pass machine-code emission (`emit` / `emitWithOptions`) over `encoder.Instruction.encode`; replaces untagged `Inst.Data` union and `undefined` extra decoding with 100% safe tagged unions (`0` `unsafe` blocks); verifies round-trip decoding with `Disassembler.gig` | 3 |
| `src/register_manager.gig` | `src/register_manager.zig` (759 lines) | `AllocationError`, `RegisterManager(tracked_regs, InstIndex)` (`registers`, `free_registers`, `allocated_registers`, `locks`, `RegisterLock`, `Spilled`, `AllocResult`, `AllocRegsResult`, `indexOfReg`, `indexOfRegIntoTracked`, `indexOfKnownRegIntoTracked`, `regAtTrackedIndex`, `isRegIndexFree`, `isRegFree`, `isKnownRegFree`, `isRegAllocated`, `isRegIndexLocked`, `isRegLocked`, `isKnownRegLocked`, `lockedRegsExist`, `findReg`, `instInReg`, `lockReg`, `lockRegAssumeUnused`, `lockKnownRegAssumeUnused`, `lockRegs`, `lockRegsAssumeUnused`, `unlockReg`, `unlockRegs`, `freezeRegs`, `unfreezeRegs`, `freezeRegSet`, `tryAllocRegs`, `tryAllocReg`, `allocRegs`, `allocReg`, `getRegIndex`, `getReg`, `getKnownReg`, `getRegIndexAssumeFree`, `getRegAssumeFree`, `freeRegIndex`, `freeReg`) | Value-threaded state (`0` `*Self` mutations, `0` `@fieldParentPtr` callbacks, `0` `undefined`, `0` `unsafe`): `allocReg` / `allocRegs` / `getReg` return evicted `Spilled` (`{ reg, inst }`) descriptors directly alongside the updated `RegisterManager`; `registers` stores `[N]?InstIndex = @splat(null)` enabling safe O(1)/O(N) `instInReg` and `findReg` queries | 3 |
| `src/link/ConstPool.gig` | `src/link/ConstPool.zig` (319 lines) + `.rodata` constant pool | `Alignment`, `ConstPool` (`Index`, `ValId`, `Entry`, `Section`, `init`, `count`, `byteLen`, `bytes`/`rodataBytes`, `maxAlignment`/`sectionAlignment`, `getEntry`, `getBytes`, `get`, `getById`, `put`, `putWithId`, `putInt`, `toOwnedBytes`, `toOwnedSection`), `TypeConstPool` (`Index`, `GetResult`, `UpdateEvent`, `init`, `count`, `valAt`, `getIfExists`, `isComplete`, `get`, `flushPending`, `updateContainerType`) | Provides both a deduplicated binary/ELF `.rodata` constant pool keyed by `(Alignment, []u8)` + `u32` IDs (with automatic alignment zero-padding, section `max_alignment` tracking, and offset-based open-addressing hash lookup that never invalidates slices on growth) and `TypeConstPool` porting `ConstPool.zig`'s container-layout dependency state machine with value-typed `UpdateEvent` slices instead of raw pointer `User` callbacks | 2 |

## Deviations

1. **Value-threaded `RegisterManager` with explicit `Spilled` victim results instead of `@fieldParentPtr`:**
   `src/register_manager.zig` embedded `RegisterManager` inside `CodeGen` and invoked `@fieldParentPtr("register_manager", self).spillInstruction(reg, prev_inst)` on spill. `src/register_manager.gig` eliminates all parent-pointer coupling and `*Self` mutation: `registers` holds `[N]?InstIndex = @splat(null)`, and `allocReg`, `allocRegs`, and `getReg` return `(Self, AllocResult)` / `(Self, ?Spilled)` so code generators emit stack spills explicitly while threading `RegisterManager` as a plain value.
2. **Zcu-decoupled `TypeLayoutDesc` + `TargetFeatures` for x86_64 System V and Win64 ABI classification:**
   `src/codegen/x86_64/abi.zig` queried `*Zcu` (`ty.abiSize(zcu)`, `zcu.typeToStruct(ty)`, etc.) and `target.cpu.has(.x86, ...)`. Because `lib/std/Target.gig` omits mutable CPU feature bitsets and `Type.gig` / `Zcu.gig` are layered higher, `abi.gig` introduces `TypeLayoutDesc` (computing natural C `extern struct` / `extern union` / vector sizes and alignments automatically) and `TargetFeatures` (`soft_float`, `avx`, `avx512f`). When `Type.gig` is integrated, lowering any `Type` to `TypeLayoutDesc` feeds directly into `classifySystemV` and `classifyWin64`.
3. **Safe tagged `Mir.Inst.Data` and self-contained two-pass `Mir.emit`:**
   * Untagged `union` field reads require `unsafe` in Gig 0.2 (`doc/gig-vs-zig.md`). Converting `Mir.Inst.Data` to `union(enum)` preserves identical field ergonomics (`inst.data.rr.r1`, `.{ .ri = .{ .r1 = .rcx, .i = 1 } }`) with runtime tag safety and zero `unsafe` blocks.
   * `Mir.gig` integrates `Lower.zig`'s comptime `(Tag, Fixes) -> Mnemonic` table and pseudo-instruction expansion directly with `Emit.zig`'s instruction-offset mapping, PIC symbol instruction rewriting (`call`/`jmp` `.branch_rel`, `lea`/`mov` `.rip_rel32` / `.got_pcrel32` / `.abs_32s`), and local `.inst` `rel8`/`rel32` displacement patching over `encoder.Instruction.encode`.
4. **Dual `.rodata` byte pool (`ConstPool`) + container-dependency pool (`TypeConstPool`) in `src/link/ConstPool.gig`:**
   `ConstPool` handles binary/ELF `.rodata` constant deduplication keyed by `(Alignment, []u8)` and `u32` constant/UAV IDs, padding entries to power-of-two alignments and tracking section `max_alignment`, while `TypeConstPool` preserves `ConstPool.zig`'s container-resolution dependency graph without `InternPool` imports or raw `*Dwarf`/`*C` pointer unions.

## Findings

1. **Narrow-integer peer-type overflow in `indexOfReg` array length (`[max_id - min_id + 1]`):**
   In `src/register_manager.zig` line 90, `comptime var map: [max_id - min_id + 1]...` evaluates `max_id - min_id + 1` in `Id` (`@TypeOf(reg.id())`) in Gig 0.2 before coercing to `usize` for the array length. When `reg.id()` returns `u2` (`0..3`) or `u3` (`0..7`), `max_id - min_id + 1` overflows (`4` in `u2`, `8` in `u3`). Widening `const map_len: usize = @as(usize, max_id - min_id) + 1;` handles narrow unsigned register ID types cleanly.
2. **Value-returning `std.mem.writeInt(T, value, endian) -> [@sizeOf(T)]u8`:**
   In Gig's `lib/std/mem.gig`, `mem.writeInt` is a pure function returning a fixed byte array `[@divExact(@typeInfo(T).int.bits, 8)]u8` rather than mutating a destination byte pointer. Both `ConstPool.putInt` and `Mir.emit`'s 4-byte `rel32` relocation patching become concise, bounds-checked value expressions with zero pointer casts.
3. **`packed struct(u32)` bit-width check catches widened `bits.Memory.Base` tag in `Mir.Memory.Info`:**
   Because `bits.gig` added `.rip` and `.sym` variants to `bits.Memory.Base` (10 variants -> `u4` tag instead of `u3` in `bits.zig`), `Mir.Memory.Info`'s trailing padding is `u13` (`4 + 1 + 4 + 8 + 2 + 13 = 32` bits), verified at compile time by `packed struct(u32)`.

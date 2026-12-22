# Port notes: linker binary I/O and x86_64 ISA encoding/disassembly layer

Batch: `src/link/StringTable.gig`, `src/link/MappedFile.gig`, `src/codegen/x86_64/bits.gig`, `src/codegen/x86_64/Encoding.gig`, `src/codegen/x86_64/encoder.gig`, and `src/codegen/x86_64/Disassembler.gig`. Guide: [`../compiler-porting.md`](../compiler-porting.md) and [`../zig-to-gig.md`](../zig-to-gig.md).

Verify formatting and unit tests with:

```sh
GIG=./zig-out/bin/gig0
$GIG fmt --check \
    src/link/StringTable.gig \
    src/link/MappedFile.gig \
    src/codegen/x86_64/bits.gig \
    src/codegen/x86_64/Encoding.gig \
    src/codegen/x86_64/encoder.gig \
    src/codegen/x86_64/Disassembler.gig

for f in \
    src/link/MappedFile.gig \
    src/codegen/x86_64/bits.gig \
    src/codegen/x86_64/Encoding.gig \
    src/codegen/x86_64/encoder.gig \
    src/codegen/x86_64/Disassembler.gig; do
    $GIG test -Werror --zig-lib-dir lib --cache-dir "$(mktemp -d)" "$f"
done
```

(`src/link/StringTable.gig` imports `../support.gig`, so test it via an umbrella root inside `src/`.)

## Ported

| Gig file | Zig original | Covered | Deviations | Tests |
|---|---|---|---|---|
| `src/link/StringTable.gig` | `src/link/StringTable.zig` (50 lines) | `StringTable`, `Error`, `init`, `insert`, `getOffset`, `get`, `getAssumeExists`, `bytes`, `len`, `toOwnedBytes` | Built cleanly as a consume-and-return `unique` wrapper over `src/support/StringTable.gig`; offset `0` is pre-populated with `\x00` (`""`) per ELF `.strtab`/`.shstrtab` convention; `get` returns safe `?[:0]u8` via `mem.findScalar` + sentinel slicing with zero `unsafe` | 2 |
| `src/link/MappedFile.gig` | `src/link/MappedFile.zig` (559 lines) | `MappedFile`, `Alignment`, `Node` (`Index`, `Index.Optional`, `Align`, `Location`, `ChildrenIterator`, `AddOptions`, `ChildOptions`), `init`, `getNode`, `nodeCount`, `nodeParent`, `nodeAlignment`, `children`, `nodeOffset`, `nodeLocation`, `nodeSlice`, `fileBytes`, `writeNodeBytes`, `addNode`, `addOnlyChildNode`, `addLastChildNode`, `resizeNode`, `realignNode`, `nextUpdate`, `writeToWriter`, `writeToFile` | Pure-Gig buffer-backed hierarchical tree layout without `mmap`/`mremap`/`fallocate` raw-pointer UB (`0` `unsafe` blocks); `writeNodeBytes` uses consume-and-return `region(mf)` updates; `ChildrenIterator` is a copyable index cursor (`next(it, &mf) -> (ChildrenIterator, ?Index)`); supports both floating-node gap reuse/relocation and `fixed`-node ordered sibling shifting | 3 |
| `src/codegen/x86_64/bits.gig` | `src/codegen/x86_64/bits.zig` (913 lines) | `Condition` (all 32 variants + `fromCompareOperatorSigned`, `fromCompareOperatorUnsigned`, `fromCompareOperator`, `negate`, `commute`, `format`), `RoundMode`, `SseFloatPredicate`, `VexFloatPredicate`, `Register` (all 64/32/16/8-bit GP, `ah`..`bh`, `zmm0`..`31`, `ymm0`..`31`, `xmm0`..`31`, `k0`..`7`, `mm0`..`7`, `st0`..`7`, `es`..`gs`, `rip`/`eip`/`ip`, `eflags`/`rflags`, `cr0`..`15`, `dr0`..`15`, `none`; `Class`, `class`, `isClass`, `id`, `enc`, `lowEnc`, `highEnc`, `isExtended`, `size`, `bitSize`, `toBitSize`, `toSize`, `to64`, `to32`, `to16`, `to8`, `toLo8`, `toHi8`, `to80`, `to128`, `to256`, `to512`, `dwarfNum`, `dwarfLocOp`, `format`), `FrameIndex`, `FrameAddr`, `RegisterOffset`, `NavOffset`, `Memory` (`Base`, `ScaleIndex`, `Mod`, `Size`/`PtrSize`, `Scale`, `sib`, `rip`, `moffs`, `scaleIndex`, `bitSize`, `format`), `Immediate` (`u`, `s`, `signed`, `unsigned`, `asSigned`, `asUnsigned`, `format`) | Self-contained leaf module: represents symbol/IR relocation targets (`MirInstIndex`, `NavIndex`, `UavIndex`, `SymbolIndex`, `StringIndex`, `LazySymbol`) with clean `u32` IDs instead of importing `InternPool.zig` or `link.zig`; unifies `Memory.sib`/`Memory.rip`/`Memory.moffs` constructors cleanly without `undefined` fields | 3 |
| `src/codegen/x86_64/Encoding.gig` | `src/codegen/x86_64/Encoding.zig` (1,073 lines) | `Encoding`, `Data`, `Ops`, `Mnemonic` (all GP/x87/MMX/SSE/SSE2/SSE3/SSSE3/SSE4/ABM/AES/SHA/AVX/BMI/FMA/AVX2/ADX/KL mnemonics + `setcc`, `cmovcc`, `jcc`), `OpEn`, `Op`, `Mode`, `Feature`, `PrefixState`, `findByMnemonic`, `findByMnemonicTarget`, `findByMnemonicArch`, `findByOpcode`, `encodingsForMnemonic`, `opcode`, `mandatoryPrefix`, `modRmExt`, `format` | Indexes all 2,700+ entries from `encodings.zon` at `comptime` into flat `indexed_table` value arrays with zero `undefined`, zero `@memcpy`, zero raw pointers, and zero `unsafe`; canonicalizes `shl` over `sal` and filters 32-bit-only encodings on `x86_64` in `findByOpcode` | 1 |
| `src/codegen/x86_64/encoder.gig` | `src/codegen/x86_64/encoder.zig` (LowEncoder + `Instruction`) | `Instruction` (`Prefix`, `Mnemonic`, `Immediate`, `Memory`, `ByteSliceRef`, `Operand`, `new`, `newTarget`, `newArch`, `encode`, `encodeWithOptions`, `format`), `LegacyPrefixes`, `Options`, `LowEncoder`, `Rex`, `Vex` | `Instruction.encode(inst, writer: &Writer)` takes 2 arguments directly (with `encodeWithOptions` for relocation/length estimation); `Operand` stores `ByteSliceRef` (`{ off: u32, len: u32 }`) instead of `[]u8` so `Instruction` is a plain POD value with no embedded lifetimes; omits text-parser test `Assembler` | 2 |
| `src/codegen/x86_64/Disassembler.gig` | `src/codegen/x86_64/Disassembler.zig` (507 lines) | `Disassembler`, `Error`, `init`, `next` | Value-typed cursor (`next(dis) -> Error!(Disassembler, ?Instruction)`) with zero `unsafe`; fixes three upstream bugs in `Disassembler.zig` (`REX.R` vs `REX.X` in direct ModR/M, `.mri`/`.mrc` 3rd operand parsing in direct mode, and SSE/SSE2 `0x66`/`0xF2`/`0xF3` mandatory prefixes + `XMM`/`YMM`/`MMX`/`x87`/`SREG`/`CR`/`DR` register decoding) | 2 |

## Deviations

1. **Buffer-backed `MappedFile` without `mmap` / `mremap` pointer invalidation:**
   `src/link/MappedFile.zig` relied on OS-specific `mmap`/`mremap`/`CreateFileMappingW`/`fallocate` and handed out raw mutable slices into a mapping that could move on growth. `src/link/MappedFile.gig` maintains the exact hierarchical `Node` tree, power-of-two `Node.Align` propagation, alignment gap reuse, floating-node relocation, and `fixed`-node ordered sibling shifting over a zero-filled `unique ArrayList(u8)` with zero `unsafe` blocks, exposing borrowed read views (`nodeSlice`, `fileBytes`), consume-and-return writes (`writeNodeBytes`), and streaming/disk emission (`writeToWriter`, `writeToFile`).
2. **Value-typed POD `Instruction` and `Operand` (`ByteSliceRef` instead of `[]u8`):**
   In `encoder.zig`, `Instruction.Operand` carried `bytes: []const u8` solely for `.cfi_escape` directives (which in `Mir.zig` already live as `{ payload: u32, len: u32 }` in `mir.extra`). Replacing `bytes: []u8` with `bytes_ref: ByteSliceRef` makes `Operand` and `Instruction` 100% borrow-free POD values, so `Instruction.new(.none, mnemonic, &[_]Operand{ ... })` accepts temporary stack operand slices and returns `Instruction` freely across scopes without lifetime coupling.
3. **Zero-`unsafe` `comptime` encoding index over `encodings.zon`:**
   `Encoding.zig` constructed its `Mnemonic -> []const Data` lookup map at `comptime` using `undefined` storage, `@memcpy`, and `.ptr` slice surgery. `Encoding.gig` imports `encodings.zon` directly (`[]RawEntry`) and bucket-sorts all entries at `comptime` into flat value arrays (`ranges: [mnemonic_count]Range` + `storage: [raw_encodings.len]Data`), eliminating all `unsafe` blocks and static pointer relocations.
4. **Upstream `Disassembler.zig` bug fixes for full x86_64 GP + SSE2 round-tripping:**
   * Fixed `prefixes.rex.x` typo -> `prefixes.rex.r` when decoding `modrm.op1` in direct register-to-register `.mr`/`.mri`/`.mrc` and `.rm`/`.rmi` modes (`mov rax, r12` previously decoded `r12` as `rsp`).
   * Added missing `op3` (`imm` / `.cl`) decoding on direct `.mri` / `.mrc` paths.
   * Added SSE/SSE2 mandatory prefix (`0xF2`, `0xF3`, `0x66`, including `F2/F3/66 + REX + 0F ...`) and non-GP register class decoding (`XMM`/`YMM`, `MMX`, `x87`, segment, `CR`, `DR`), plus x86_64 filtering against 32-bit-only opcodes (`FF /2` `call rm64`) and canonical `shl` disambiguation over `sal`.

## Findings

1. **`@typeInfo(Enum).@"enum"` uses parallel `field_names` and `field_values` slices in Gig 0.2:**
   Unlike Zig 0.14's `.fields` array of `EnumField` structs, Gig 0.2's `std.lang.Type.Enum` exposes `field_names: [][]u8` and `field_values: []comptime_int`. Comptime iteration over enum tags works cleanly via `inline for (@typeInfo(E).@"enum".field_values) |val| { const tag: E = @fromBackingInt(val); ... }`.
2. **Safe sentinel slicing (`rest[0..nul_rel :0]`) works without `unsafe` after `mem.findScalar(u8, rest, 0)`:**
    Gig 0.2's runtime sentinel verification checks `rest[nul_rel] == 0` in safe code, allowing `src/link/StringTable.gig` to return `?[:0]u8` from `get` and `[:0]u8` from `getAssumeExists` with zero `unsafe` blocks while still coercing seamlessly to `[]u8`.
3. **`encodings.zon` imports directly into pure Gig 0.2 with zero syntax changes:**
   `@import("encodings.zon")` coerces directly to `[](Mnemonic, OpEn, []Op, []u8, u3, Mode, Feature)` at `comptime` in `gig0`, and none of its 500+ x86_64 mnemonics or feature tags collide with Gig's reserved keywords (`move`, `unique`, `raw`, `region`, `with`, `unsafe`, `scope`, `spawn`, `tail`).

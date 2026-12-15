# compiler_rt: integer and memory functions

Batch `rt-int-mem`: `lib/compiler_rt/int.gig` and `lib/compiler_rt/mem.gig` (exported from `lib/compiler_rt.gig`).
Everything is exported with `@export(&fn, .{ .name = ..., .linkage = .strong })` and `callconv(.c)`.

## What programs actually need

Found by compiling small programs that use each operation on run-time values and reading the `undefined symbol`
errors of the linker (x86_64), and by reading the symbol names the backends emit (`src/codegen/x86_64/CodeGen.zig`,
`src/codegen/aarch64/Select.zig`):

| Operation | Symbol(s) the compiler calls |
|---|---|
| `u128`/`i128` `/`, `%`, `@divTrunc`, `@divFloor`, `@rem`, `@mod`, `@divExact` | `__udivti3`, `__umodti3`, `__divti3`, `__modti3` |
| the same on `u129` ... `u65535`, `i129` ... | `__udivei4`, `__umodei4`, `__divei4`, `__modei4` |
| `@memcpy`, `@memmove` with a run-time length | `memcpy`, `memmove` |
| `@memset`, copying or zeroing big aggregates | nothing on x86_64 (inline); the aarch64 backend calls `memcpy` for aggregate copies |
| 128-bit `+ - *`, shifts, comparisons, `@clz`, `@ctz`, `@popCount`, `@byteSwap`, `@bitReverse`, `@abs`, `-x`, `@mulWithOverflow`/`@addWithOverflow` on `i128`/`u128`, 64-bit division | nothing (native) |
| `__multi3`, `__udivmoddi4`, `__divdi3`, `__moddi3`, `__mulodi4`, `__muloti4`, `__mulosi4` | not emitted on x86_64 or aarch64 |
| `f128` arithmetic, int/float conversions (`__floatuntidf`, `__fixdfti`, ...) | other batches (`float.gig`) |

`memcmp` and `bcmp` are not emitted either (Gig has no `==` on arrays and `std.mem.eql` is a loop), but C code calls
them, so they are exported as asked.

## Ported

| Gig file | Original | Covered | Deviations | Tests (`test/gig/stdlib/`) |
|---|---|---|---|---|
| `lib/compiler_rt/int.gig` | `udivmod.zig`, `int.zig` | `__udivti3`, `__umodti3`, `__divti3`, `__modti3`, `__udivmodti4`, `__divmodti4` | Zig's `udivmod` made loop-free: both operands in 64 bits use the CPU's 64-bit divide; a 64-bit divisor takes one or two 128-by-64 steps (`divq` on x86_64, Hacker's Delight `divlu` elsewhere); a larger divisor takes Knuth's normalized estimate plus one correction. Only quotients are computed; a remainder is `a - q * b` (one 128-bit multiply) except when both operands fit in 64 bits (CPU remainder). Returning a quotient/remainder struct made the aarch64 backend call `memcpy` for each division. A zero divisor traps (SIGFPE) as in Zig. `__divmodti4` stores the remainder via `*raw`. `minInt / -1` wraps to `minInt`, remainder 0. | `compiler_rt_udivti3`, `_umodti3`, `_udivmodti4`, `_divti3`, `_modti3`, `_divmodti4`: Python tables (170 pairs: edge values, every size combination, quotient estimates that need the correction), a property loop (`q*b + r == a`, `r < b`), `minInt` corners, `@divTrunc`/`@divFloor`/`@rem`/`@mod` lowering |
| `lib/compiler_rt/int.gig` | `divmodei4.zig`, `udivmodei4.zig` | `__udivei4`, `__umodei4`, `__divei4`, `__modei4` (division of integers wider than 128 bits) | Knuth's Algorithm D over 32-bit limbs, written as tail recursion and **without scratch memory**: the normalized dividend lives in the result buffer (its extra top limb in a scalar passed along the steps), the normalized divisor is recomputed limb by limb where it is used, quotient digit `j` is stored in the dividend limb it just cleared and moved down at the end. (Zig uses two `[2048]u32` stack arrays; the aarch64 backend crashes on array `@splat`s above 16 elements, see below.) The `__...ei5` variants with a temporary buffer (wasm) are not exported. Limb count is `ceil(bits / 128) * 4` (ABI size of wide integers on x86_64 and aarch64). Signed variants negate their operands in place, as the compiler permits for these (`to_mut_mem`). | `compiler_rt_udivei4`, `_umodei4`, `_divei4`, `_modei4`: widths 129, 130, 192, 256, 257, 512, 1000, about 40 Python-computed pairs per width including Knuth's "add back" vectors, plus property loops at 192/256/257/513/1000 bits |
| `lib/compiler_rt/int.gig` | `negv.zig`, `absv.zig`, `cmp.zig`, `count0bits.zig`, `parity.zig`, `popcount.zig`, `bswap.zig`, `shift.zig`, `mulo.zig`, `addo`/`subo` | `__negti2`, `__absvti2`, `__cmpti2`, `__ucmpti2`, `__clzti2`, `__ctzti2`, `__popcountti2`, `__paritydi2`, `__parityti2`, `__bswapti2`, `__ashlti3`, `__ashrti3`, `__lshrti3`, `__mulosi4`, `__mulodi4`, `__muloti4`, `__addoti4`, `__suboti4` | The compiler does all of these inline, so they exist for C objects. Written with the native operators instead of Zig's generic bit tricks. Shift counts are reduced modulo 128. `__muloti4` uses Zig's division check, not `@mulWithOverflow` (unimplemented for 128 bits on aarch64). `__popcountti2`/`__parityti2`/`__bswapti2` work on the two 64-bit halves (aarch64 backend: "too big popcount u128", "too big byte_swap u128"). `__absvti2` of `minInt` panics (not tested: the harness expects exit code 0). | one file per symbol, `compiler_rt_<name>`: Python-computed tables (75 to 280 rows each; overflow functions also all pairs of the 11 edge values), each called directly through an `extern fn` declaration |
| `lib/compiler_rt/mem.gig` | `memcpy.zig`, `memmove.zig`, `compiler_rt.zig` (`memset`, `memcmp`, `bcmp`) | `memcpy`, `memmove`, `memset`, `memcmp`, `bcmp` | Zig's tuning (vector `Element`, `copyRange4`) replaced by: 1 to 64 bytes with a few overlapping loads then stores of 1/4/8/16 bytes (all loads before all stores, so the same path is correct for overlapping `memmove`); above 64 bytes `rep movsb`/`rep stosb` on x86_64 and a 32-byte block loop elsewhere (`const have_rep`). `memmove` goes backwards exactly when `0 < dest - src < len` (wrapping). Null pointers are accepted when `len == 0`. `memcmp` returns the difference of the first differing bytes (as Zig does), compares 8 bytes at a time; `bcmp` returns 0 or 1. `memset` uses 8-byte stores (no vector splat: aarch64). No function uses an operation the compiler lowers to a `mem*` call (the disassembly of both targets has no `memcpy`/`memset` call inside `mem.gig`). `@setRuntimeSafety(false)` in the helpers (needs `unsafe fn`). | `compiler_rt_memcpy`, `_memmove`, `_memset`, `_memcmp`, `_bcmp`: every length 0 to 200 against 13 x 13 source/destination offsets (memmove: every overlap from -39 to +39 bytes; plus lengths up to 4097 and deltas up to 4097), guard bytes around every block, returned pointer, `@memcpy`/`@memmove` lowering, Python-computed FNV-1a hashes of results, sign/difference values of `memcmp` with bytes above 127 |

All tests were run on x86_64 in Debug, ReleaseSafe, ReleaseFast and ReleaseSmall. The portable paths (`have_rep = false`,
`divWideGeneric`) were also run on x86_64 by temporarily switching the constants. Each test was mutation-checked (a
deliberately broken implementation makes it fail).

## Not ported

| Function | Original | Reason | Category |
|---|---|---|---|
| `__udivmoddi4`, `__divdi3`, `__moddi3`, `__udivdi3`, `__umoddi3`, `__divmoddi4`, `__divsi3`, `__udivsi3`, `__modsi3`, `__umodsi3`, `__divmodsi4`, `__udivmodsi4`, `__aeabi_*` | `int.zig` (about 800 lines with tests) | not emitted on x86_64/aarch64 (native 64-bit division); needed by 32-bit targets only | OUT-OF-SCOPE |
| `__multi3`, `__mulvsi3`, `__addvsi3`, `__addvdi3`, `__subvsi3`, `__subvdi3`, `__negvsi2`, `__negvdi2`, `__negvti2` | `mulXi3.zig`, `mulvsi3.zig`, ... (small) | `*` on 128-bit is native; the trapping `v` variants are used by `-ftrapv` C only | EFFORT |
| 32/64-bit `__negsi2`, `__negdi2`, `__absvsi2`, `__absvdi2`, `__cmpsi2`, `__cmpdi2`, `__ucmpsi2`, `__ucmpdi2`, `__clzsi2`, `__clzdi2`, `__ctzsi2`, `__ctzdi2`, `__ffs*`, `__popcountsi2`, `__popcountdi2`, `__paritysi2`, `__bswapsi2`, `__bswapdi2`, `__bitreverse*`, `__ashlsi3`... | `count0bits.zig`, `cmp.zig`, `bswap.zig`, ... | native on x86_64/aarch64; libgcc ABI for C only; same pattern as the `ti` versions | EFFORT |
| `__divei5`, `__modei5`, `__udivei5`, `__umodei5`, `__addo_limb64` and the other `limb64.zig` helpers | `divmodei4.zig`, `udivmodei4.zig`, `limb64.zig` | used by the wasm backend only | OUT-OF-SCOPE |
| aarch64: running anything | | aarch64 executables cannot be built at all yet (see findings 5): the aarch64 code of this batch is compile-checked (object disassembled, no `bl memcpy`, no unresolved calls) but was never executed | WALL-COMPILER |
| `strlen` and the rest of libc string functions | `compiler_rt.zig`, `lib/c/string.zig` | not part of this batch | EFFORT |

## Compiler findings (aarch64 backend, `-target aarch64-linux`; each compiles on x86_64)

Minimal reproductions; build with `gig build-obj -target aarch64-linux file.gig`.

1. **Crash with more than 8 integer registers of arguments** (`Select.zig:987`, "attempt to use null value"). The
   original `__udivti3` helper had nine and made every aarch64 build crash, because compiler_rt is always built:
   ```gig
   export fn nine_registers(a: u128, b: u128, c: u128, d: u128, e: u32) u128 {
       return a +% b +% c +% d +% e;
   }
   ```
2. **Crash on `@splat` of an array with more than 16 elements** (`Select.zig:10309`, "index out of bounds: index 16, len 16"):
   ```gig
   export fn array_splat(len: usize) u32 {
       const zero: u32 = @truncate(len -% len);
       const cell: struct { items: [17]u32 } = .{ .items = @splat(zero) };
       return cell.items[len];
   }
   ```
   (16 elements work, and so does a struct with several 16-element array fields.) This is the guide's recipe for
   scratch memory, so it cannot be used for anything larger on aarch64.
3. **`@splat` to a vector**: `error: unimplemented splat`:
   ```gig
   export fn vector_splat(p: *align(1) raw @Vector(16, u8), b: u8) void {
       unsafe {
           const v: @Vector(16, u8) = @splat(b);
           p.* = v;
       }
   }
   ```
   (Loads and stores of `@Vector(16, u8)` through `*align(1) raw` pointers do compile and are used by `memcpy`.)
4. **128-bit operations**: `@mulWithOverflow` on `u128`/`i128` gives `unimplemented mul_with_overflow`; `@popCount` and
   `@byteSwap` on `u128` give `too big popcount u128` / `too big byte_swap u128`; checked `i64` multiplication gives
   `too big mul_safe i64`, a checked `@intCast` from `usize` to `i128` gives `too big int_cast_safe i128 usize`.
   ```gig
   export fn mulo(a: u128, b: u128) bool {
       return @mulWithOverflow(a, b)[1] != 0;
   }
   ```
5. **`lib/std/start.gig` (not in this batch) cannot be built for aarch64**: `error: invalid constraint: 'X'` on the
   `asm` of `_start`, so no aarch64 executable can be produced; only objects.
6. The aarch64 backend lowers copies of aggregates larger than a few registers (here a 32-byte struct return) to calls
   of `memcpy`, so `memcpy` must not be implemented with such copies (it is not).

## Language and toolchain facts learned (add to the guide's table)

| Operation | Symptom | Instead |
|---|---|---|
| calling an `extern fn` (to test an exported symbol directly) | `calling an 'extern' function requires an 'unsafe' block` | `unsafe blk: { break :blk f(x); }` |
| `@setRuntimeSafety(false)` in a safe function | `requires an 'unsafe' block or 'unsafe fn'` | put it in an `unsafe fn` (not in the exported `callconv(.c)` wrapper) |
| `inline fn` containing `@ptrCast` | pointer cast requires `unsafe` | `unsafe inline fn` |
| `unsafe asm (...)` as an expression | `expected block, found 'asm'` | `unsafe blk: { break :blk asm volatile (...); }` |
| `==` on arrays or structs | `operator == not allowed` | compare field by field or with a loop |
| a `const` scratch struct initialised with a comptime value | `&s.field` points to read-only data | initialise from a run-time value (`len -% len`) |
| signed `/` and `%` | `signed integers must use @divTrunc, ...` | `@divTrunc`, `@rem`, `@divFloor`, `@mod` |
| `a + b` of two `u7` popcounts | overflow panic at 128 | widen first (`@as(i32, @popCount(x))`) |
| compiler_rt is built in the mode of the program (Debug has overflow/bounds checks), and it is always built, also when no symbol is needed | a bug in it breaks every build, on aarch64 even `fn main() void {}` | verify with `gig build-obj -target aarch64-linux lib/compiler_rt.gig` and a test program per symbol |
| a division by zero reaching an exported `__udivti3` etc. | SIGFPE (hardware divide), as in Zig; the compiler's own check in safe modes panics earlier | none needed |

# Batch: floating point (`compiler_rt/float`, `compiler_rt/libm`, `std.math`)

Branch `worktree-agent-ad593fdf9958846f0`. Status of the port of Zig's float runtime and the float side of
`std.math` to Gig. Conventions and limitations are in [../stdlib-porting.md](../stdlib-porting.md).

What now links that did not: every float builtin the compiler lowers to a library call (`@sin @cos @tan @exp
@exp2 @log @log2 @log10 @round @rem @mod` on `f16`/`f32`/`f64`, `f128` arithmetic and comparison, `f16`/`f128`/
`f80` conversions, 128-bit integer to and from float).

## How the pieces fit

* `lib/compiler_rt/libm.gig` exports the C names (`f64` plain, `f32` with an `f`, `f16` as `__<name>h`,
  `f80` as `__<name>x`, `f128` as `<name>f128`). The algorithms are in `lib/compiler_rt/libm/*.gig`.
* The generic ones (`asin acos atan atan2 sinh cosh tanh asinh acosh atanh expm1 log1p cbrt hypot pow`, and
  `frexp ldexp ...` they use) live in `lib/std/math/*.gig` exactly as in Zig, and `libm.gig` exports them. A
  file under `lib/compiler_rt` cannot import a `lib/std/...` file by path (a file belongs to one module, and
  the compiler runtime sees the library as the module `std`): it uses `@import("std")` and `std.math.x`.
* `lib/compiler_rt/float.gig` exports the soft-float symbols; the algorithms are in `float/core.gig`
  (rounding/packing, `f128` add, sub, mul, div, sqrt, compare) and `float/convert.gig` (width and integer
  conversions).
* `lib/std/math.gig` re-exports the files of `lib/std/math/` under Zig's names and keeps the existing core
  (`Order order compare min max clamp maxInt minInt Log2Int log2_int divCeil ceilPowerOfTwoAssert isPowerOfTwo
  absCast sign add sub mul`) unchanged. Tests of the sub-files are found because `math.gig` has one `test`
  that references every file (`lib/std/math.gig`, `test "math submodules"`): Zig-style discovery only reaches
  files that something analyzed refers to.

## Ported

| Gig file | Zig original | Covers | Deviations | Tests |
|---|---|---|---|---|
| `lib/compiler_rt/libm/round.gig` | `compiler_rt/{trunc,floor_ceil,round,fabs,fmin,fmax}.zig` | `trunc floor ceil round fabs fmin fmax` for f16/f32/f64/f80/f128 | one bit-exact `trunc` and exact corrections instead of per-width musl code | `compiler_rt_libm_round`, 0 ulp against Python |
| `.../libm/fmod.gig` | `compiler_rt/fmod.zig` | `fmod`, `fmodf` (the `@rem`/`@mod` target) | one reduction plus doubling steps instead of the bit loop; same results (0 ulp) | `compiler_rt_libm_round` |
| `.../libm/exp.gig`, `tables.gig` | `exp.zig`, `exp2.zig` | `exp exp2` (f32, f64; f16 through f32) | tables generated from the Zig source | `compiler_rt_libm_exp_log`, max 1 ulp |
| `.../libm/log.gig` | `log.zig log2.zig log10.zig` | `log log2 log10` (f32, f64; f16 through f32) | uses the scaled bits for subnormal `log2`/`log10` (see below) | `compiler_rt_libm_exp_log`, max 1 ulp |
| `.../libm/trig.gig rem_pio2.gig trigfn.gig` | `trig.zig rem_pio2.zig rem_pio2f.zig rem_pio2_large.zig sin.zig cos.zig tan.zig sincos.zig` | `sin cos tan sincos` (f32, f64; f16 through f32), full argument reduction including `rem_pio2_large` | the large reduction keeps the C structure: a scratch struct updated through a raw pointer by self-recursive loops | `compiler_rt_libm_trig`, `compiler_rt_libm_sincos_f16`, max 1 ulp up to 1e300 |
| `.../libm/fma.gig` | `fma.zig` | `fma fmaf`, `__fmah` | none | `compiler_rt_libm_round` (via `@mulAdd`), 0 ulp |
| `lib/compiler_rt/libm.gig` | `lib/c/math.zig` | exports of `asin acos atan atan2 sinh cosh tanh asinh acosh atanh expm1 log1p cbrt hypot pow` (+`f`), `sqrt`, `copysign` | `pow` is Zig's multiplication based algorithm: up to ~13 ulp for f64 | `compiler_rt_libm_*` |
| `lib/compiler_rt/float.gig`, `float/core.gig`, `float/convert.gig` | `addf3 mulf3 divtf3 comparef extendf truncf float_from_int int_from_float` | `__addtf3 __subtf3 __multf3 __divtf3 __negtf2 __cmptf2 __eqtf2 __netf2 __lttf2 __letf2 __gttf2 __getf2 __unordtf2`, `__extend{h,s,d,x}ftf2`, `__trunctf{h,s,d,x}f2`, `__truncdfhf2 __truncsfhf2 __extendhfsf2`, `__float{si,di,ti,unsi,undi,unti}tf`, `__floatti{df,sf,hf}` and `__floatunti*`, `__fix{,uns}tf{si,di,ti}`, `__fix{,uns}{df,sf,hf}ti`, plus `sqrtf128` and the `f128` rounding functions | all results are correctly rounded (nearest even); subnormal results are rounded (the original `__addtf3` truncates them); one pure `pack` does rounding for every operation; NaN operands come back quieted; no exception flags | `compiler_rt_float_f128_arith`, `compiler_rt_float_convert`, `compiler_rt_float_f128_libm`; checked against exact rational arithmetic for 500 random and special inputs per operation (add sub mul div sqrt, 6 comparisons, all conversions) |
| `lib/std/math/float.gig` | `math/float.zig` | `floatExponentBits floatMantissaBits floatFractionalBits floatExponentMin floatExponentMax floatTrueMin floatMin floatMax floatEps floatEpsAt inf nan snan long_double` | `FloatRepr` not ported | `math.float.test.*` |
| `lib/std/math/{isnan,isinf,isfinite,isnormal,iszero,signbit,copysign}.gig` | same names | `isNan isSignalNan isInf isPositiveInf isNegativeInf isFinite isNormal isPositiveZero isNegativeZero signbit copysign` | none | all original tests, f16 to f128 |
| `.../{frexp,ldexp,scalbn,modf,ilogb,nextafter}.gig` | same names | `frexp Frexp ldexp scalbn modf Modf ilogb nextAfter` (`F80`, `raise*` in `math.gig`) | `frexp(nan)` has exponent 0 (undefined in Zig); `var` results of the tests are consts | original tests |
| `.../{sqrt,cbrt,hypot,pow,powi,gcd,lcm,log,log2,log10,log_int,log1p,expm1}.gig` | same names | `sqrt Sqrt cbrt hypot pow powi gcd lcm log log2 log10 log10_int log_int log1p expm1` | loops are tail-recursive functions; `log2` of a `comptime_int` recurses to depth O(log bits) | original tests; `log10`/`log_int` wide-integer cases up to `u128` |
| `.../{sinh,cosh,tanh,asinh,acosh,atanh,asin,acos,atan,atan2,expo2,gamma}.gig` | same names | those functions and `gamma lgamma` | vector versions not ported; the `f80`/`f128` branches of `asin acos atan` are verbatim | original tests |
| `lib/std/math.gig` | `math.zig` | constants (`pi e tau phi ln2 ln10 log2e log10e sqrt2 sqrt1_2 two_sqrtpi rad_per_deg deg_per_rad`), `Sign`, `approxEqAbs approxEqRel`, `sin cos tan exp exp2 round trunc floor ceil fma` wrappers, `radiansToDegrees degreesToRadians`, `shl shr shlExact rotl rotr`, `Min wrap negate Log2IntCeil IntFittingRange divTrunc divFloor divExact mod rem negateCast cast lossyCast ByteAlignedInt floorPowerOfTwo ceilPowerOfTwo ceilPowerOfTwoPromote log2_int_ceil lerp mulWide boolMask comptimeMod signExtend absInt`, `raise*`, `F80` | no vectors; `divCeil` keeps the existing signature (returns `T`, not an error union) | original tests |
| `lib/std/math/test_util.gig` | none | `expectEqual`, `expectApproxEqAbs`, `expectApproxEqRel` that convert a literal operand to the other operand's type | test helper: `std.testing` needs equal types, Zig's accept a `comptime_float` literal against a run-time value | |
| `test/gig/stdlib/math_float.gig` | none | runs `gig test --test-filter math lib/std/std.gig` | | |
| `test/gig/stdlib/compiler_rt_*.gig` | none | program tests; each `// EXPECT-STDOUT:` line is a `label=<integer>` computed with Python's `math` module (or exact rational arithmetic for `f128`), scaled to 1e6, 1e3 or 1 | | |

## Not ported

| Module or function | Size of the original | Reason | Class |
|---|---|---|---|
| `f80` and `f128` transcendental functions (`__sinx`, `sinf128`, `expf128`, `logf128`, `fmodf128`, `fmaf128`, ...) | `exp_f128.zig log_f128.zig`, the `_f80`/`_f128` halves of `sin cos tan exp ...` (~1500 lines) | a program that uses `@sin` on `f80` or `f128` still fails to link; `f128` floor/ceil/trunc/round/abs/min/max/sqrt are done | EFFORT |
| `trig.cosx/sinx/tanx/cosq/sinq/tanq`, `rem_pio2l.zig` | 250 lines | only used by the `f80`/`f128` functions above | EFFORT |
| `std.math.complex`, `std.math.big` | ~5000 lines | out of scope for this batch | OUT-OF-SCOPE |
| vector (`@Vector`) versions of `atan acos asin` and vector `shl shr rotl rotr lerp` | ~500 lines | `std.testing.expectEqual` has no vector support and Gig has no use for them yet | EFFORT |
| `__udivei4` and friends needed by `log10_int` on `u256` and wider | tests only | the tests of `log10_int`/`log10` for `u256`, `u512` were cut to `u128`; they need `lib/compiler_rt/int.gig` to export the wide-integer division | DEPENDS (batch owning `compiler_rt/int.gig`) |
| `__addhf3`, `__mulsf3`, `__adddf3`, ... (`f16`/`f32`/`f64` soft-float arithmetic), `__aeabi_*`, `_Qp_*`, `__extendhfdf2` | 1500 lines | the x86_64 backend does these natively; only `f128` is soft | EFFORT |
| `exp10 lrint rint nearbyint fdim frexp ldexp modf` as C symbols | `lib/c/math.zig` | nothing in the compiler or `std` needs them yet | EFFORT |
| signalling NaN and exception flags | everywhere | `want_float_exceptions` is off in Zig's compiler runtime as well | OUT-OF-SCOPE |

## Verified limitations and compiler findings

Each was met while porting; the first two are compiler bugs.

1. **Deep comptime recursion aborts the compiler** (`WALL-COMPILER`). No error message, the process aborts:

   ```gig
   fn lg(comptime x: comptime_int) comptime_int {
       if (x <= 1) return 0;
       return 1 + lg(x >> 1);
   }
   pub fn main() void { const r = comptime lg(1 << 4073); _ = r; }   // "Compiler crash context: Analyzing ..."
   ```

   Zig reports the branch quota or the call depth. `std.math.log2` of a large `comptime_int` (its own test
   uses `1 << 4073`) therefore halves the shift in two phases of depth O(log bits) instead of one loop.
2. **`inline fn` with `@mulAdd` called from two places in one function crashes code generation**
   (`WALL-COMPILER`, `src/Air/Liveness.zig:180: assert(data.live_set.count() == 0)`). Removing `inline` or
   `@mulAdd` avoids it:

   ```gig
   inline fn fused(comptime F: type, x: F, y: F) F {
       const r = @sqrt(@mulAdd(F, x, x, y * y));
       return r - y / (2 * r);
   }
   fn hs(x: f64, y: f64) f64 {
       if (y > 1e100) return fused(f64, x * 2, y * 2) / 2;
       return fused(f64, x, y);
   }
   ```

   `std.math.hypot` has no `inline` helpers for that reason.
3. `x += 1`, `var`, `while` that mutates: absent by design. The loops of `fmod`, `log10_int`, `powi`, `gcd`,
   `pow`, `series` (gamma), `longDivide`, `sqrt` and of `rem_pio2_large` are tail-recursive functions; the
   large argument reduction keeps the C code's shape with a scratch struct updated through `*raw` (the
   scratch rule of the guide: the struct is initialised from a run-time value, and results are read back
   through the pointer).
4. A local constant may not shadow a declaration of the file (`const max`, `const min`, `const e`, `const
   sign_bit` all clash with `std.math` or module level names). Ports from Zig hit this often.
5. `std.builtin.Signedness`, `std.mem.doNotOptimizeAway` and `c_longdouble` do not exist; the first became
   `@TypeOf(@typeInfo(i8).int.signedness)`, the second was dropped (no exception flags), the third removed
   from the tests.
6. `std.testing.expectEqual(expected, actual)` requires equal types and `[]const T` is spelled `[]T`;
   `lib/std/math/test_util.gig` makes the original tests compile unchanged otherwise.
7. `test` blocks of a file are only analyzed when something references the file; `--test-filter` matches
   the full name (`math.float.test.inf`), so each test file whose tests should run under the filter `math`
   has `math` in its path.
8. A compiler runtime file must not import a library file by path (`file exists in modules 'std' and 'root'`);
   use `@import("std")`.
9. `libm`/soft-float functions are compiled into `libcompiler_rt.a` and linked on demand; compiling the
   whole of `libm.gig` takes about 5 s the first time the library sources change, later builds reuse the
   cached archive.

Probable bug in Zig's source (read, not run): `log2_f64` and `log10_f64` in `lib/compiler_rt/log2.zig` and
`log10.zig` scale a subnormal `x` by `2^54` but then rebuild the argument from the low word of the *unscaled*
`ix` (musl re-reads the bits after scaling). The port uses the scaled bits, and `log2(5e-324)` and
`log10(5e-324)` agree with Python to 1 ulp.

## Reproducing the checks

* Library tests: `gig test --test-filter math --zig-lib-dir lib --cache-dir "$(mktemp -d)" lib/std/std.gig`
  (about 4 s for the whole of `std`).
* Every libm export was also compared with Python's `math` module (`sin cos tan asin acos atan atan2 sinh cosh
  tanh asinh acosh atanh exp exp2 expm1 log log2 log10 log1p pow fmod cbrt hypot fabs floor ceil trunc round
  fma fmin fmax sqrt` and the `f` variants) on ~450 inputs each including zeros, infinities, NaN, subnormals and
  arguments up to 1e300: at most 1 ulp (2 for `tan`, `log10`, `cbrt`, the hyperbolic functions), 13 ulp for
  `pow`, exact for the rounding functions, `fmod`, `fma`, `sqrt`.
* The soft-float runtime was compared bit for bit with an exact rational implementation of IEEE-754 binary128
  (add, sub, mul, div, sqrt, six comparisons, negation, extend from f16/f32/f64, truncate to f16/f32/f64, every
  integer width to f128, 128-bit integers to f16/f32/f64, f32/f64/f128 to integers, `f80` both ways).

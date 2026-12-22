# Zig Keywords Retained in Gig: Reference & C Translation

Gig (forked from Zig `0.17.1` in `src/frontend/tokenizer.zig`) has **53 reserved keywords** in total:
- **12 new Gig keywords** (`unique`, `move`, `with`, `freeze`, `frozen`, `region`, `scope`, `spawn`, `join`, `tail`, `unsafe`, `raw`), documented in [gig-keywords.md](gig-keywords.md).
- **41 keywords inherited from Zig `0.17.1`** (including function-local `var`), documented in this file.
- **5 removed Zig keywords** (`threadlocal`, `anyframe`, `nosuspend`, `resume`, `suspend`), which are no longer reserved tokens and are rejected as legacy constructs or ordinary identifiers.

*(Note: Builtin primitive type and value names such as `bool`, `void`, `noreturn`, `type`, `anyerror`, `anyopaque`, `comptime_int`, `comptime_float`, `u0`..`u65535`, `i1`..`i65535`, `f16`..`f128`, `usize`, `isize`, `c_int`, `true`, `false`, `null`, and `undefined` are resolved as builtin identifiers in `src/frontend/AstGen.zig` (`primitive_instrs`), not lexer keywords in `Token.keywords`.)*

---

## Summary of All 41 Retained Zig Keywords

| Keyword | Section | Category | Key Gig Differences vs. Original Zig `0.17.1` |
|---|---|---|---|
| `const` | [1.1](#11-const) | Binding & ptr modifier | Default binding form (local & global); shallow on values (use `frozen` for deep immutability); redundant on safe `[]T` |
| `var` | [1.1b](#11b-var) | Local mutable binding | **Function/test-local only** (`= init` mandatory, unused `var` is an error); supports `comptime var`, 17 `op=`, place writes, and `@ptrCast(&place)` (`U1`); forbidden at container scope |
| `pub` | [1.2](#12-pub) | Visibility modifier | Unchanged; exposes container declarations across files/modules |
| `fn` | [1.3](#13-fn) | Function decl & type | Supports `unsafe fn` and `region(...)` return clauses (with `F12` single-source fn-ptr coercion); runtime fn pointers are spelled `&fn (...) R` |
| `return` | [1.4](#14-return) | Control flow | Implicitly `move`s bare affine identifiers; runs `gig_drop`/`region`/`scope` cleanups; checked for borrow escapes |
| `struct` | [2.1](#21-struct) | Composite type | Affine if any field is affine; supports header options `struct(.must_consume, .wipe_on_drop, .unsafe_init, ...)` and file-root `struct(...);`; updated via `with` or local `var` |
| `enum` | [2.2](#22-enum) | Sum tag type | Copyable scalar tag; supports exhaustive and `_` non-exhaustive forms with methods and `enum(..., .must_consume)` |
| `union` | [2.3](#23-union) | Sum / overlay type | Tagged `union(enum)` is safe, supports header options (including `.wipe_on_drop`), and drops affine payloads; untagged/extern `union` field access requires `unsafe` |
| `opaque` | [2.4](#24-opaque) | Unsized type | Used behind `&T` or `*raw T` handles; cannot be instantiated by value |
| `packed` | [2.5](#25-packed) | Layout modifier | Bit-packed integer-backed `packed struct` / `packed union` (supports `packed struct(Int, .opt)`); bit-range pointers use `*align(N:lo:hi) raw T` |
| `if` | [3.1](#31-if) | Conditional | `Check.zig` refines null/error states per branch, tracks conditional moves via drop flags, and scopes capture drops |
| `else` | [3.2](#32-else) | Fallback branch | Used in `if`, `while`, `for` (including `F3` fold `for`), and `switch`; `else \|_\|` on error unions is rejected |
| `switch` | [3.3](#33-switch) | Pattern match | Exhaustive value/tag matching, ranges `a...b`, labeled `lbl: switch` with `continue :lbl val`; tracks per-prong moves |
| `while` | [3.4](#34-while) | Conditional loop | Supports `: (continue_expr)` step clause; moving an outer affine binding across iterations without reinitialization is rejected |
| `for` | [3.5](#35-for) | Loop, array map & fold | Supports statement `for`, array-producing `for (xs) \|x\| expr` (`F1`), and stateful fold `for (acc = init; xs) \|x\| expr` (`F3`); safe `*` captures yield `&T` |
| `break` | [3.6](#36-break) | Block/loop exit | Implicitly `move`s bare affine identifiers; enforces lexical `region` and `scope` non-escape rules |
| `continue` | [3.7](#37-continue) | Next iteration / dispatch | Runs per-iteration `defer` and `gig_drop` cleanups; supports `continue :sw expr` on labeled switches |
| `error` | [4.1](#41-error) | Error set & literal | Declares `error{...}` sets and `error.Name` values |
| `try` | [4.2](#42-try) | Error propagation | On error, triggers `errdefer`, `Scope.cancel`, `Scope.drain`, `Region.deinit`, and `gig_drop` in LIFO order |
| `catch` | [4.3](#43-catch) | Error handler | Binary fallback (`x catch val` / `x catch \|err\| expr`); `catch \|*e\|` and `catch \|_\|` are rejected |
| `orelse` | [4.4](#44-orelse) | Optional handler | Unwraps `?T` or evaluates fallback/diverging RHS; marks optional `.empty` on null path |
| `defer` | [4.5](#45-defer) | Unconditional cleanup | Interleaves in strict LIFO order with automatic `gig_drop`, `region`, and `scope` cleanups; blocks `tail return` |
| `errdefer` | [4.6](#46-errdefer) | Error-path cleanup | Runs on error return/`try` failure; takes no `\|err\|` capture in Gig; blocks `tail return` |
| `comptime` | [5.1](#51-comptime) | Compile-time eval | Supports `comptime var` and `F1`/`F3` loops; rejects runtime-only constructs (`region`, `scope`, `spawn`, `join`); `comptime const` diagnosed as redundant |
| `anytype` | [5.2](#52-anytype) | Generic param type | Bare `anytype` token only (`unique anytype` and `&anytype` do not parse; pass `unique T` or `&T` at call site) |
| `inline` | [5.3](#53-inline) | Forced unroll/inline | Applies to `inline fn`, `inline for`, `inline while`, and `switch` prongs |
| `noinline` | [5.4](#54-noinline) | Inlining barrier | Prevents Sema/backend inlining; may combine with `unsafe` (`noinline unsafe fn` / `unsafe noinline fn`) |
| `and` | [6.1](#61-and) | Short-circuit AND | Strict `bool` operands; RHS evaluated conditionally |
| `or` | [6.2](#62-or) | Short-circuit OR | Strict `bool` operands (`\|\|` merges error sets, `or` is boolean disjunction) |
| `unreachable` | [6.3](#63-unreachable) | Diverging assertion | `noreturn` expression; panics in safety-checked modes and marks branch diverging in `Check.zig` |
| `align` | [7.1](#71-align) | Alignment specifier | Valid on `const` decls, fields, `fn` protos, `*raw` pointers, and `[]` slices (not on `&T` or `fn` types) |
| `addrspace` | [7.2](#72-addrspace) | Address-space spec | Valid on globals, `fn` protos, `*raw` pointers, and `[]` slices |
| `allowzero` | [7.3](#73-allowzero) | Zero-address ptr mod | Valid on `*raw` / `[*]raw` / `[]` pointer modifiers; disables null-pointer optional optimization |
| `volatile` | [7.4](#74-volatile) | MMIO / side-effect ptr | Valid on `*raw` / `[*]raw` / `[]` pointer modifiers; discarding requires `@volatileCast` inside `unsafe` |
| `noalias` | [7.5](#75-noalias) | Parameter aliasing | Parameter prefix (`noalias p: ...`) asserting non-overlapping pointer access |
| `extern` | [8.1](#81-extern) | Foreign ABI / linkage | Calling an `extern fn` or accessing an `extern union` field requires `unsafe` |
| `export` | [8.2](#82-export) | Symbol export | Exports `fn` or global `const` to object symbol table (note: `@export` builtin requires `unsafe`) |
| `callconv` | [8.3](#83-callconv) | Calling convention | Function ABI specifier (`.c`, `.naked`, `.auto`, etc.) |
| `linksection` | [8.4](#84-linksection) | Object section | Places `fn` or global `const` into a named ELF/Mach-O/COFF section |
| `asm` | [8.5](#85-asm) | Inline assembly | **Requires `unsafe`** (`unsafe { asm volatile (...) }`); container-level `comptime { asm (...); }` supported |
| `test` | [8.6](#86-test) | Unit test block | Compiled into `std.lang.TestFn` entries (`&fn () anyerror!void`) with leak checking via `std.testing.allocator` |

---

## Overview of the Gig-to-C Pipeline for Retained Keywords

When compiling with `-ofmt=c`, every retained Zig keyword passes through five stages:
1. **`src/frontend/Parse.zig` & `src/frontend/AstGen.zig`:** Enforces Gig's surface syntax (e.g., container-level `const` only, checked local `var` places, `&fn` pointers, container header options, tuple types) and lowers AST control flow (`if`, `while`, `for`, `switch`, `try`, `catch`, `orelse`, `and`, `or`, `defer`, `errdefer`) into `Gir` blocks, loops, conditional branches, and LIFO cleanup chains interleaved with `gig_drop`.
2. **`src/Sema.zig`:** Evaluates `comptime` code, monomorphizes `anytype` and `comptime` generics, unrolls `inline for` / `inline while` / `inline fn`, enforces `unsafe` gates (`extern fn` calls, `asm`, untagged/extern `union` access), and emits typed `Air`.
3. **`src/Gig/Check.zig` & `src/Gig/Lower.zig`:** Verifies affine moves, loans, lexical regions, and tail calls across `Air` control-flow joins (`cond_br`, `switch_br`, `loop`, `try_ptr`), synthesizes `bool` drop flags where branches disagree on moves, and elaborates `gig_drop` into `deinit` calls.
4. **`src/codegen/c/type.zig` & `src/codegen/c/type/render_defs.zig`:** Lowers runtime `Air` types to C11 typedefs and struct/union definitions (erasing `unique`/`frozen`/`pub`/`comptime`, turning `enum` and `packed` containers into integer typedefs, and wrapping slices, arrays, optionals, error unions, and auto-layout unions in C structs).
5. **`src/codegen/c.zig` & `lib/gig.h`:** Emits C11 functions using SSA-like mutable local temporaries (`t0`, `t1`, ...), `const` parameter variables (`a0`, `a1`, ...), and explicit `if` + `goto zig_block_N` / `goto zig_loop_N` control flow (never C `while` or `for` loops) backed by portable compiler-attribute macros in `lib/gig.h`.

---

## 1. Bindings, Visibility & Functions

### 1.1 `const`

#### Syntax

`const` appears in **three** grammatical positions (`src/frontend/Parse.zig`):

1. **Local binding** (`parseVarDeclProto` + `expectVarAssignStatement`, including tuple/array destructuring):
   ```gig
   const <ident> [: <TypeExpr>] [align(<Expr>)] = <Expr>;
   const <ident1>, const <ident2> = <Expr>;
   ```
2. **Container-level / global constant** (`parseGlobalVarDecl`):
   ```gig
   [pub] [export | extern ["lib"]] const <ident> [: <TypeExpr>] [align(<Expr>)] [addrspace(<Expr>)] [linksection(<Expr>)] [= <Expr>];
   ```
3. **Raw pointer read-only modifier** (`parsePtrModifiers`):
   ```gig
   *raw const <TypeExpr>
   [*]raw const <TypeExpr>
   [:<sentinel>]raw const <TypeExpr>
   []raw const <TypeExpr>
   ```
   *(Gig syntax restrictions: `_` cannot be declared with `const _ = ...` or `var _ = ...`—use bare `_ = expr;`; `&const T` does not parse because `&T` is unconditionally read-only; and `[]const T` without `raw` is rejected with `"safe slices '[]T' are always immutable in Gig"`.)*

#### Semantics

- **Immutable Binding (`AstGen.varDecl`):** Every global/container declaration in Gig is a `const` binding (`V4`), and local `const` bindings are single-assignment. Local bindings **must** have an initializer (`= expr`); only `extern const` declarations may omit `= expr`. Reassigning a `const` binding (`x = y`) or mutating its fields (`x.f = y`) is a compile error; local mutable state uses `var` (see [1.1b `var`](#11b-var)) or functional reconstruction (`with(move x, .{ ... })`).
- **Shallow vs. Deep Immutability:** Like Zig's `const`, Gig's `const` is **shallow** on the binding slot itself:
  - A `const s: unique State = ...` binding cannot be reassigned, yet ownership of `s` can still be transferred via `move s` or consumed by `with(move s, ...)`.
  - A `const p: *raw u32 = ...` binding holds a fixed pointer address whose pointee `p.*` can still be mutated inside `unsafe` unless `const` appears in the pointer modifier (`*raw const u32`).
  - Transitive deep immutability across indirections is provided by `frozen T` (`freeze(move x)`), not `const`.
- **No Mutable Globals:** Because `var` and `threadlocal` are removed, Gig has **zero mutable global variables** in safe or unsafe surface syntax (process-wide runtime tables in `lib/std/` use fixed-address `mmap` pages instead).
- **Redundant `comptime const`:** Writing `comptime const x = ...;` inside a function emits a compile error (`"'comptime const' is redundant; instead wrap the initialization expression with 'comptime'"`).
- **Automatic Scope-Exit Drops:** When a local `const` binds a type that may own resources (`bindingMayOwnValue`), `AstGen.varDecl` registers an automatic `gig_drop` cleanup (`Scope.Defer` with `is_drop = true`) executed in reverse declaration order at scope exit unless moved.

#### Translation into C Code

- **Local `const` bindings (`src/codegen/c.zig`):**
  - Pure `comptime`-known `const` bindings (types, constants, inline values) are completely folded away before codegen.
  - Runtime local `const` bindings lower either directly to the SSA temporary (`tN`) holding their initializer or to an `Air.alloc` local slot. Notably, `c.zig` declares local `tN` variables **without** C `const` at the top of the C function so they can be assigned inside initialization/branch blocks (`renderTypeAndName` passes `.{}`).
- **Global `const` declarations (`src/codegen/c.zig`):**
  - Internal runtime-addressed constants emit `static <CType> const <mangled_name> = <init>;` (with optional `zig_align(N)` and `zig_linksection(...)`).
  - `extern const` emits `zig_extern <CType> const <name>;`.
- **Pointer `const` modifier (`src/codegen/c/type.zig`):**
  - Both `*raw const T` and safe `&T` set `ptr.flags.is_const = true`, rendering in C as `T const *` (except function pointers, where C forbids `const` on the function target).

```gig
// Gig
pub const magic: u32 = 42;

pub unsafe fn readConst(p: *raw const u32) u32 {
    const local = p.* + magic;
    return local;
}
```
```c
/* Generated C (simplified) */
static uint32_t const root_magic = 42u;

uint32_t readConst(uint32_t const * const a0) {
    uint32_t t0;
    uint32_t t1;
    t0 = *a0;
    t1 = t0 + 42u;
    return t1;
}
```

---

### 1.1b `var`

#### Syntax

Function- and `test`-local mutable variable declaration and destructuring (`src/frontend/Parse.zig`):
```gig
[comptime] var <ident> [: <TypeExpr>] [align(<Expr>)] = <Expr>;
[comptime] (var <ident1> | const <ident2> | <PlaceExpr>), ... = <Expr>;
```
*(Container-level `var`, `pub var`, `extern var`, `comptime var` at container scope, and `threadlocal` are rejected with `.gig_global_var_forbidden` / `.gig_threadlocal_var_forbidden`, `V4`.)*

#### Semantics

- **Mandatory Initializer & Unused-Mutability Check (`V2`, `V3`):** Every `var` must have an `= <Expr>` initializer (`undefined` requires `unsafe`), and declaring a `var` that is never reassigned or passed to `@ptrCast(&place)` in `unsafe` is a compile error (`local variable is never mutated; consider using 'const'`).
- **Place Expressions & Assignment (`P1`–`P5`, `A1`–`A3`):**
  - Safe place paths consist of a local `var` identifier followed by `.field` (non-`frozen` struct or tuple) and `[i]` (array, vector, or `comptime` tuple index; sentinel index `N` on `[N:s]T` is forbidden even in `unsafe`). Stepping through `frozen`, unions, slices, or safe `&T` is rejected (inside `unsafe`, mutable raw pointer `var`s also project through `*raw T` / `[*]raw T` / `[]raw T`).
  - Supports `=` and all 17 compound assignment operators (`+=`, `+%=`, `+|=` , `-=`, `-%=`, `-|=`, `*=`, `*%=`, `*|=` , `/=`, `%=`, `<<=`, `<<|=`, `>>=`, `&=`, `^=`, `|=`), evaluating place indices once left-to-right before RHS evaluation.
  - `&v` produces an immutable shared reference `&T` (there is no `&mut` / safe `*T`).
- **Exclusivity, Owned `var`s, Concurrency, and Raw Door (`X3a`–`X3c`, `O1`–`O6`, `C1`, `U1`–`U3`):**
  - `Check.zig` rejects assigning to a place while any overlapping borrow (`&v`, `v[a..b]`) is live (`X3a`), when RHS borrows from the assigned place (`X3b`), or while a second name of an owned value is live (`X3c`). Array element borrows coarsen to the whole array (`P5`).
  - Owned `var`s (`var l = List.init(gpa);`) track moves dynamically across branches/loops (`O1`–`O5`), drop live values before whole-variable overwrite (`O3`), reject partial assignment to affine sub-fields (`P4`), and enforce `.must_consume` before overwrite or scope exit (`O6`).
  - `spawn` tasks cannot borrow a local `var` (`C1`).
  - Inside `unsafe`, `@ptrCast(&place)` yields `*raw U` / `[*]raw U` / `[]raw U` / `?*raw U` directly without `@constCast` (`U1`) while tracking the loan on `place` (`U2`).

#### Translation into C Code

- Lowered via `Air.alloc` to a mutable C stack variable `<CType> tN;`, updated in place via `tN = ...;` or `tN.field = ...;` (with `Lower.zig` inserting pre-overwrite destructor and `.wipe_on_drop` calls where required).

---

### 1.2 `pub`

#### Syntax

Prefix visibility modifier on container-level declarations (`parseContainerMembers` in `src/frontend/Parse.zig`):
```gig
pub const <ident> ...;
pub [unsafe] [extern ["lib"] | export | inline | noinline] [unsafe] fn <ident>(...) ...
```
`pub` is valid at file root (which is an implicit `struct`) and inside `struct`, `enum`, `union`, and `opaque` bodies. It is rejected inside function blocks, `comptime { ... }` blocks, and `test` blocks.

#### Semantics

- **Namespace Visibility:** Marks a declaration as visible outside its enclosing file or container namespace (including through `@import("...")` and type-level member access `T.decl`). Declarations without `pub` are private to their enclosing file/container.
- **Special `pub` Protocol Declarations in Gig:**
  - `pub fn deinit(self: unique Self) void`: Recognized by `Sema` as the automatic scope-exit destructor for `unique Self`.
  - `pub fn main(...)`: Entry point discovered by `lib/std/start.gig`.
  - *(Note: Type metadata and concurrency contracts are now declared via container header options `struct(.must_consume, .unsafe_init, .interior_mutable, .unsafe_send, .unsafe_sync, .wipe_on_drop)` (`F14`); the legacy body declarations `pub const must_consume = true;` and `pub unsafe fn unsafeSend()` / `unsafeSync()` are deprecated and emit warnings / fail `-Werror`.)*

#### Translation into C Code

- **Completely erased from C linkage (`src/codegen/c.zig`):** `pub` controls Gig module visibility only, **not** C object symbol visibility. A `pub fn` that is not marked `export` (and is not `main` when building an executable without libc/start wrapper) is still emitted as a file-local `static` function in the generated `.c` translation unit:
  ```c
  static uint32_t my_module_helper(uint32_t const a0) { ... }
  ```
  To expose a symbol in the C/ELF symbol table with external linkage, use `export` (see [8.2 `export`](#82-export)).

---

### 1.3 `fn`

#### Syntax

`fn` declares functions, methods, extern prototypes, and function types (`expectTopLevelDecl`, `parseFnProto`, `parsePrimaryTypeExpr` in `src/frontend/Parse.zig`):

1. **Function declaration / prototype:**
   ```gig
   [pub] [unsafe] [extern ["lib"] | export | inline | noinline] [unsafe]
   fn <ident>([comptime | noalias] <param>: (<TypeExpr> | anytype), ...)
       [align(<Expr>)] [addrspace(<Expr>)] [linksection(<Expr>)] [callconv(<Expr>)]
       [region(<param_or_deref>, ...)]
       [!] <ReturnTypeExpr>
   { ... } // or `;` for `extern fn`
   ```
2. **Function type & safe function pointer type:**
   ```gig
   fn (<ParamTypes...>) [callconv(<Expr>)] [region(...)] [!] <ReturnTypeExpr>
   &fn (<ParamTypes...>) [callconv(<Expr>)] [region(...)] [!] <ReturnTypeExpr>
   &unsafe fn (<ParamTypes...>) [callconv(<Expr>)] [!] <ReturnTypeExpr>
   ```
   *(Note: `AstGen.fnProtoExpr` rejects `align`, `addrspace`, and `linksection` on function **types**; those belong on `fn` declarations.)*

#### Semantics

- **Immutable Parameters:** All function parameters are immutable (`const`). Methods are ordinary container `fn` declarations whose first parameter has the container type (`Self`, `&Self`, `unique Self`, `frozen Self`, or `*raw Self`); dot-call syntax `x.foo(y)` auto-borrows `x` as `&x` when the parameter expects `&Self`, or implicitly moves `x` when `x` is a bare identifier and the parameter expects `unique Self`.
- **Function Bodies vs. Runtime Function Pointers:**
  - A bare `fn (...) R` type is a zero-bit `comptime`-only function body type (just as in Zig).
  - Because Gig forbids bare `*const fn (...) R`, runtime function pointers in safe Gig are written **`&fn (...) R`** (as seen throughout `lib/std/Io.gig`, `lib/std/mem.gig`, and `std.lang.TestFn`), or `*raw const fn (...) R` in `unsafe` FFI contexts. Taking `&myFn` produces `&fn (...) R`.
- **Generic Functions:** Any `fn` with a `comptime` parameter, an `anytype` parameter, or a `comptime`-only parameter/return type (such as `type`) is monomorphized per distinct compile-time argument tuple in `Sema` (`ip.getFuncInstance`), remapping `region(...)` parameter indices onto the surviving runtime parameters.
- **Safety & Lifetime Integration:**
  - `unsafe fn` requires `unsafe` at call/`spawn` sites; safe `&fn` coerces to `&unsafe fn`, never the reverse.
  - A `region(...)` clause is part of the function's type and of a pointer to the function (`&f`, `&@TypeOf(f)`), including function **type** expressions (`&fn (a: []u8, b: []u8) region(a) []u8`). When the return type can hold a borrow, a function coerces to a pointer type that carries a clause if its own clause lists no more, or—when unannotated—if it satisfies the single-source rule (`F12`, see [`region`](gig-keywords.md#31-region)).
  - Unmoved affine parameters (such as `b: unique Buf`) are automatically dropped at the end of the callee body (or trigger a compile error if `must_consume`).

#### Translation into C Code

- **C Function Definition (`src/codegen/c.zig` `renderFunctionSignature`):**
  - Internal functions emit `static [zig_noreturn] <RetCType> <mangled_name>(<ParamCType> const a0, <ParamCType> const a1, ...)`.
  - Functions with zero runtime parameters emit `(void)`; C variadic `extern` functions emit `, ...`.
  - Parameters are `const`-qualified in C function definitions (`uint32_t const a0`) and stripped of `comptime`-only arguments.
  - Functions returning `noreturn` carry `zig_noreturn` (`[[noreturn]]` / `_Noreturn` / `__attribute__((noreturn))` in `lib/gig.h`).
- **Function Pointers (`src/codegen/c/type.zig`, `render_defs.zig`):**
  - `&fn (u8) bool` lowers to a C function pointer `bool (*)(uint8_t)` (or `typedef bool zig_F_<id>(uint8_t); zig_F_<id> *` when types require forward resolution). Unlike data pointers, C function pointers never receive a `const` target qualifier.

```gig
// Gig
fn apply(x: u32, f: &fn (u32) u32) u32 {
    return f(x);
}
```
```c
/* Generated C (simplified) */
static uint32_t apply(uint32_t const a0, uint32_t (* const a1)(uint32_t)) {
    uint32_t t0;
    t0 = a1(a0);
    return t0;
}
```

---

### 1.4 `return`

#### Syntax

Prefix control-flow jump expression (`parsePrefixExpr` in `src/frontend/Parse.zig`), optionally preceded by `tail`:
```gig
return
return <Expr>
tail return <CalleeExpr>(<Args...>)
```

#### Semantics

- **Type & Divergence:** Evaluates `<Expr>` coerced to the enclosing function's declared return type (or `void` for bare `return`) and exits the function. The `return` expression itself has type `noreturn`, so it may appear as the RHS of `orelse return`, `catch return err`, or a `switch` prong.
- **Forbidden Inside `defer` / `errdefer`:** `AstGen.ret` (`src/frontend/AstGen.zig:8358`) rejects `return` inside any `defer` or `errdefer` expression (`"cannot return from defer expression"`).
- **Implicit `move` Sugar:** When `<Expr>` is a bare local/parameter identifier (`return buf;`), `AstGen` wraps it in `moveIfBindingIdent` so affine values are moved into the return slot rather than triggering their local scope-exit drop.
- **LIFO Scope-Exit Cleanup (`AstGen.genDefers`):** Before returning, `AstGen` emits all active cleanups back to the function boundary in reverse registration order:
  - Always-non-error return: runs `defer`, `gig_scope_end` (`Scope.drain`), `gig_region_end` (`Region.deinit`), and `gig_drop` (`deinit`) hooks.
  - Error return (`return error.Foo`): additionally runs `errdefer` and `gig_scope_cancel` (`Scope.cancel`) before draining scopes and dropping owned locals.
  - Maybe-error return (`return fallibleCall();`) when `errdefer`s or `scope`s are active: branches at runtime on `ret_is_non_err` so error-only cleanups run iff the returned error union holds an error.
- **Borrow & Escape Verification (`src/Gig/Check.zig`):** `Check.checkOriginValidAt(..., is_fn_return)` rejects returning any reference/slice backed by `.local_stack`, an inner `.named_region`, a `.task_handle`, any value with an active local loan, or a parameter borrow omitted from an explicit `region(...)` clause.

#### Translation into C Code

- **`airRet` (`src/codegen/c.zig:3432`):**
  - All LIFO `defer`/`errdefer`/`gig_drop`/`region`/`scope` cleanups are already expanded as ordinary C calls and branches immediately preceding the return instruction.
  - `void` (or zero-bit) return emits `return;` (omitted inside `callconv(.naked)` functions).
  - Value return emits `return <c_value>;`.
  - Cross-function `tail return` emits `zig_always_tail return <call>;`, while self `tail return` is rewritten by `Gig/Lower.zig` into parameter slot assignments + `goto zig_loop_0;` (see [gig-keywords.md](gig-keywords.md)).

---

## 2. Composite & User-Defined Types

### 2.1 `struct`

#### Syntax

Container type expression (`expectContainerDeclAuto` in `src/frontend/Parse.zig`):
```gig
[packed | extern] struct [([<BackingIntType>,] [.opt [= <Expr>], ...])] {
    [comptime] [<field_name>:] <TypeExpr> [align(<Expr>)] [= <DefaultExpr>],
    ...
    // followed by container declarations (`pub`, `const`, `fn`, `test`, `comptime { ... }`)
}
// File-root struct options (at top of file after `//!` doc comments):
struct(.opt1, .opt2 = <Expr>);
// Tuple type sugar (`F9`):
()            // 0-tuple
(A,)          // 1-tuple (trailing comma required; `(A)` is grouping)
(A, B)        // N-tuple
```
*(Fields without `name:` define a tuple struct; all fields must precede all declarations, and C-style `struct Foo { ... }` is rejected with a diagnostic pointing to `const Foo = struct { ... };`.)*

#### Semantics

- **Value Semantics & Affine Propagation:** Plain structs (without `unique` or affine fields) are freely copyable values passed by value or read-only borrow (`&S`). If **any** field is `unique` or otherwise affine (`Type.isAffine`), the struct itself becomes affine.
- **Field Updates (`var` Places & `with`):** Safe `&S` references and `const` bindings are read-only. Non-`frozen`, non-affine fields of a local `var s: S` can be updated in place (`s.field = v;`, subject to `Build`/`Change` invariants `P3` and borrow exclusivity `X3a`–`X3c`), while `unique S` structs also support update-first functional reconstruction `with(move s, .{ .field = s.field + 1 })` (`F7`).
- **Destructors, Header Options (`F14`), `.wipe_on_drop` (`F11`), & Partial Moves (`src/Gig/Check.zig`):**
  - If `S` defines `pub fn deinit(self: unique S) void`, `unique S` runs `S.deinit` automatically when going out of scope or overwritten in a `var`. Moving an individual field out of a struct that defines `deinit` is rejected (`"cannot move a field out ... it has a destructor ('deinit') that needs the whole value"`).
  - If `S` has **no** `deinit`, individual `unique` fields *can* be moved out (`const f = move s.field;`), transitioning `s` to partially moved; disjoint sibling fields remain usable and any remaining unmoved owned fields are dropped individually at scope exit. A field that is moved on some paths only gets its own drop flag.
  - **Container header options (`F14`):** `struct(.must_consume, .interior_mutable, .unsafe_init, .unsafe_send, .unsafe_send_if_send = T, .unsafe_sync, .unsafe_sync_if_sync = T, .unsafe_sync_if_send = T, .wipe_on_drop)` (inspected via `@typeInfo(S).@"struct".options`). `.must_consume` requires explicit consumption on every path; `.wipe_on_drop` (`F11`, non-`packed`, without `deinit`) volatile-zeros local `const`/`var` stack slots on drop and before `var` overwrite.
  - An owned struct must have a size at run time: a value of type `unique S` where `S` has no fields, or only zero-bit fields, is rejected, because the compiler knows such a value completely and cannot track its owner (give a token type one field, e.g. `pad: u8 = 0`). For the same reason a struct or a tuple type cannot hold an owned value together with compile-time-only data such as a `type` field; a value of it is rejected in run-time code. A `comptime` field cannot have an owned type. A default value of an owned field is evaluated once at compile time; each literal that uses it gets its own copy and owns it.
- **Layout Modes:**
  - Plain `struct`: compiler-chosen field order and padding; zero-bit (`comptime` / `void`) fields take 0 bytes at runtime.
  - `extern struct`: C ABI field order and alignment (`extern` structs cannot be tuples or contain `comptime` fields).
  - `packed struct` / `struct(BackingInt)`: exact bit-packed integer layout (see [2.5 `packed`](#25-packed)).

#### Translation into C Code

- **Auto and `extern` structs (`src/codegen/c/type/render_defs.zig` `defineStruct`):**
  - Both lower to `struct <Name>_<id> { <fields...> };` (with `typedef struct <Name>_<id> <Name>_<id>;`).
  - Zero-sized fields are omitted; if the entire struct has zero runtime bits, no C struct is emitted and values lower to `void`.
  - Tuple fields are named `f0`, `f1`, ... (`struct { uint32_t f0; bool f1; }`).
  - When auto layout packs or over/under-aligns fields relative to natural C ABI padding, `defineStruct` inserts explicit `uint8_t zig_pad_N[M];` fields or wraps the definition in `zig_packed(struct ... { ... })` (`__attribute__((packed))`).
- **`unique S` and `frozen S` erasure:** `unwrapGigQual` maps `unique S`, `frozen S`, and `S` to the **exact same** C `struct` typedef.

```gig
// Gig
const Point = extern struct {
    x: i32,
    y: i32 = 0,
};

pub fn originX(p: Point) i32 {
    return p.x;
}
```
```c
/* Generated C (simplified) */
struct root_Point_1 {
    int32_t x;
    int32_t y;
};

int32_t originX(struct root_Point_1 const a0) {
    return a0.x;
}
```

---

### 2.2 `enum`

#### Syntax

Tagged integer enumeration type (`expectContainerDeclAuto` in `src/frontend/Parse.zig`):
```gig
[extern] enum [(<TagIntType>)] {
    <tag_name> [= <IntExpr>],
    ...,
    [_] // optional trailing `_` makes a tagged `enum(Int)` non-exhaustive
    // followed by `const`, `fn`, `pub`, `test`, `comptime` declarations
}
```
*(Enum fields cannot carry `align(...)`, and `_` cannot have an `= value` initializer.)*

#### Semantics

- **Copyable Tag Type:** Enums are always plain copyable scalar values (never affine). Enum literals `.foo` coerce via result-location type inference (`decl_literal`).
- **Exhaustive vs. Non-Exhaustive:**
  - Exhaustive `enum`: `switch` must cover every named tag (or provide `else`); `@enumFromInt` checks validity in safety-enabled modes (`int_cast_safe` -> `.invalid_enum_value` panic).
  - Non-exhaustive `enum(T) { a = 0, _ }`: requires an explicit integer tag type `T` (or `extern enum` default `c_int`), can represent any integer value of `T`, and permits switching with a `_ =>` prong (handling unnamed values) as well as `else =>` (handling all unmatched values).
  - `extern enum`: uses C ABI-compatible integer tag width (`c_int` by default) and is non-exhaustive unless tags are closed.
- **Namespace Members:** Like `struct` and `union`, an `enum` has its own declaration namespace supporting methods (`fn isOk(self: Status) bool`), associated constants, and `test` blocks.

#### Translation into C Code

- **Integer `typedef`, NOT C `enum` (`src/codegen/c/type.zig:901`, `render_defs.zig:230`):**
  - Because C `enum` underlying types and signedness are implementation-defined before C23 and cannot represent arbitrary bit-widths (`u1`, `u8`, `u64`, `u128`), Gig lowers every runtime `enum` directly to a `typedef` of its backing C integer type:
    ```c
    typedef uint8_t enum_root_Mode_12;
    ```
  - Zero-bit / single-variant enums have zero runtime bits and are erased (`void`).
  - Enum tag values appear in C as plain integer literals (`0u`, `1u`, ...) inside comparisons and `switch (a0) { case 0u: ... }`.
  - If `@tagName(e)` is used at runtime, `c.zig` synthesizes a lookup helper `static zig_S_slice_const_u8 zig_tagName_<Name>__<id>(<TagCType> tag)`.

---

### 2.3 `union`

#### Syntax

Sum / overlay container type (`expectContainerDeclAuto` in `src/frontend/Parse.zig`):
```gig
// 1. Tagged union (inferred enum tag, explicit enum type, or auto enum with backing int):
[packed] union(enum) { <field>: <TypeExpr> [align(<Expr>)], ... }
[packed] union(enum(<IntType>)) { <field>: <TypeExpr> [= <IntExpr>], ... }
[packed] union(<EnumType>) { <field>: <TypeExpr>, ... }

// 2. Untagged or C-ABI union:
[packed | extern] union { <field>: <TypeExpr> [align(<Expr>)], ... }
```

#### Semantics

- **Tagged Unions (`union(enum)` / `union(Tag)`) — Safe in Gig:**
  - Track the active variant tag at runtime. Safe Gig code constructs variants (`Value{ .int = 5 }`), inspects tags (`std.meta.activeTag` or `switch`), and extracts payloads via `switch (u) { .int => |v| ... }` (or direct field read `u.int`, which inserts an active-tag safety check in safe builds).
  - **Affine & Automatic Drop Support:** If any variant payload is `unique` or `must_consume`, the tagged union is affine (`Type.isAffine`). When an owned tagged union goes out of scope without its own `deinit`, `Gig/Lower.zig` emits a tag switch to run `deinit` on whichever active variant owns a destructor!
- **Untagged & `extern` Unions — Gated by `unsafe` (`src/Sema.zig:27440, 27541`):**
  - Untagged `union { ... }` and `extern union { ... }` store no runtime tag (or do not track it across C FFI). Reading or writing any field of an untagged or `extern` union calls `sema.requireUnsafe(block, src, "accessing a field of an untagged or extern union")`, failing outside `unsafe { ... }` or `unsafe fn`.

#### Translation into C Code

- **Tagged `union(enum)` & Auto-Layout Unions (`src/codegen/c/type/render_defs.zig` `defineUnionAuto`):**
  - Lower to a C **`struct`** pairing an inner anonymous C `union` (`payload`) with the integer `tag` field (omitting zero-bit fields or `tag` when zero-sized):
    ```c
    struct root_Token_4 {
        union {
            uint64_t number;
            zig_S_slice_const_u8 ident;
        } payload;
        uint8_t tag;
    };
    ```
- **`extern union` (`defineUnionExtern`):**
  - Lowers directly to a native C **`union`** matching the platform C ABI:
    ```c
    union root_RawWord_5 {
        uint64_t u;
        double f;
    };
    ```
- **`packed union`:** Lowers to a backing integer `typedef` (see [2.5 `packed`](#25-packed)).

---

### 2.4 `opaque`

#### Syntax

Unsized opaque container type (`expectContainerDeclAuto` in `src/frontend/Parse.zig`):
```gig
[extern] opaque {
    // declarations only (`pub`, `const`, `fn`, `test`, `comptime { ... }`) — NO fields allowed
}
```

#### Semantics

- **No Known Size or Alignment (`AstGen.zig:5958`):** Adding any field to an `opaque {}` body is a compile error. Because its size is unknown, an `opaque` type cannot be passed by value, stored by value in a variable/struct/array, or dereferenced directly.
- **Type-Safe FFI & Handle Pointers:** Used behind pointers (`&Handle`, `*raw Handle`, `?*raw Handle`) to give distinct static types and method namespaces (`pub fn close(self: *raw Handle) ...`) to incomplete C structs or type-erased runtime allocations (as opposed to builtin `anyopaque`, which has no methods and acts like `void` behind `*raw anyopaque`).

#### Translation into C Code

- **Lowers to `void` behind pointers (`src/codegen/c/type.zig:426-430`):**
  - Both user-defined `opaque {}` types and builtin `anyopaque` lower to C `void`.
  - Consequently, `*raw MyOpaque` lowers to `void *`, and `&MyOpaque` / `*raw const MyOpaque` lowers to `void const *`, while any methods declared inside `opaque { ... }` compile to standalone C functions `MyOpaque_method(...)`.

---

### 2.5 `packed`

#### Syntax

Layout modifier immediately preceding `struct` or `union` (`parsePrimaryTypeExpr` in `src/frontend/Parse.zig`):
```gig
packed struct [(<BackingIntType>)] {
    <field1>: <BitSizedType>,
    ...
}

packed union {
    <field1>: <BitSizedType>,
    ...
}
```

#### Semantics

- **Exact Bit-Level Representation:** Every field of a `packed struct` must have a fixed bit width (`bool` = 1 bit, `u3`/`i5`, enums with fixed-bit integer tags, nested `packed` types, etc.), laid out contiguously from least-significant bit to most-significant bit with **zero** implicit padding. If `<BackingIntType>` is specified (e.g., `packed struct(u32)`), the sum of field bit widths must equal `@bitSizeOf(u32)` exactly; otherwise the compiler synthesizes `uN` where `N` is the total bit width.
- **`@bitCast` Interoperability:** Because a `packed struct` has a canonical integer representation, `@bitCast` between a POD `packed struct(u32)` and `u32` is safe in Gig (requiring `unsafe` only if pointers or `unique` values are involved).
- **Bit-Range Pointers:** Taking a raw pointer to a non-byte-aligned field inside `unsafe` produces a bit-range raw pointer `*align(A:bit_start:host_size) raw FieldT`.

#### Translation into C Code

- **Integer `typedef` + Shift/Mask Bit Operations (`src/codegen/c/type/render_defs.zig` `defineBitpack`):**
  - Unlike C bitfields (whose bit ordering and straddling layout are ABI- and compiler-dependent), Gig **never** emits C `int x : 3;` bitfields for `packed struct` or `packed union`!
  - Instead, `CType` classifies `packed` types as `.bitpack` and emits a `typedef` of the backing integer C type:
    ```c
    typedef uint16_t root_Flags_7;
    ```
  - Field reads and `with(...)` / raw-pointer updates compile to deterministic unsigned bitwise shifts (`>>`, `<<`) and masks (`&`, `|`) on that backing integer!

```gig
// Gig
const Header = packed struct(u8) {
    kind: u3,
    urgent: bool,
    len: u4,
};

pub fn getLen(h: Header) u4 {
    return h.len;
}
```
```c
/* Generated C (simplified) */
typedef uint8_t root_Header_1;

uint8_t getLen(root_Header_1 const a0) {
    return (uint8_t)(a0 >> 4u);
}
```

---

## 3. Conditionals, Pattern Matching & Loops

### 3.1 `if`

#### Syntax

Conditional statement or expression (`expectIfStatement`, `parseIfExpr`, `parseTypeExpr` in `src/frontend/Parse.zig`), usable at value, statement, and type level:
```gig
// 1. Boolean condition:
if (<BoolExpr>) <ThenBody> [else <ElseBody>]

// 2. Optional unwrap condition (`|v|` by value/move, `|*v|` by pointer/borrow, or `|_|` discard):
if (<OptionalExpr>) |[*]<ident>| <ThenBody> [else <ElseBody>]

// 3. Error-union unwrap condition:
if (<ErrorUnionExpr>) |[*]<ident>| <ThenBody> else |<err_ident>| <ElseBody>
```

#### Semantics

- **Strict Condition Types:** `<BoolExpr>` must have type `bool` (no C-style integer/pointer truthiness). When a payload `|v|` is written, the condition must be an optional `?T` or error union `E!T` (and an error union with `if` **must** have an `else` branch handling or propagating the error).
- **Ownership, Borrows & Drop Flags Across Branches (`src/Gig/Check.zig`):**
  - **Value capture (`|v|`):** If `x` has type `?unique T` or `!unique T`, `if (move x) |v|` moves the payload into `v` and schedules `captureDropScope` so `v` is automatically dropped at the end of `<ThenBody>` (or fails compilation if `T` is `must_consume` and `v` goes unconsumed). Without `move`, `v` is a second name for the payload, which is then destroyed at the end of `<ThenBody>`: that is accepted when the `if` stands directly in the block that declares `x` and the payload is a single owned value, and rejected when the `if` itself runs on some paths only or inside a loop, or when the payload is a struct with owned fields (see [`move`](gig-keywords.md#12-move)).
  - **Pointer/borrow capture (`|*v|`):** Borrows the payload in place (`&T` on safe values, `*raw T` when unwrapping through a mutable raw pointer inside `unsafe`, or `&frozen T` on `frozen` optionals via `Sema.analyzeOptionalPayloadPtr`). `|*_|` is rejected (`"pointer modifier invalid on discard"`).
  - **Null / Error State Refinement (`Check.markEmpty`):** When branching on `if (x) |...|` where `x` holds an optional or error union of an affine type, `Check.zig` refines `x`'s state to `.empty` on the null/error branch so its destructor is elided on that path.
  - **Conditional Moves (`PlaceState.join`):** If an outer `unique` binding with `deinit` is moved in `<ThenBody>` but not `<ElseBody>`, `Check.zig` joins its state to `maybe_moved` and allocates a runtime `bool` drop flag (one for each place that is dropped on its own, so a partly moved struct has one per owned field); if it is `must_consume`, asymmetric consumption across branches is a hard compile error.
- **Comptime Fold:** If the condition is `comptime`-known, `Sema` analyzes **only** the taken branch (enabling platform/type-specific branches in generic code).

#### Translation into C Code

- **`airCondBr` (`src/codegen/c.zig:4689-4719`):**
  - Runtime `if` expressions are wrapped in an `Air.block` holding a result temporary `t_res` (if non-`void`).
  - `airCondBr` emits `if (<cond>) { <then_stmts>; goto zig_block_N; }` followed immediately by `<else_stmts>;` and the join label `zig_block_N:;` (no C `else` keyword is needed because every `Air.cond_br` arm terminates with `goto` or `return`):

```gig
// Gig
pub fn absDiff(a: u32, b: u32) u32 {
    return if (a >= b) a - b else b - a;
}
```
```c
/* Generated C (simplified) */
uint32_t absDiff(uint32_t const a0, uint32_t const a1) {
    uint32_t t0;
    if (a0 >= a1) {
        t0 = a0 - a1;
        goto zig_block_0;
    }
    t0 = a1 - a0;
zig_block_0:;
    return t0;
}
```

---

### 3.2 `else`

#### Syntax

Fallback clause in four constructs (`src/frontend/Parse.zig`):
```gig
if (<Cond>) <Then> else [|<err>|] <Else>
while (<Cond>) [|<val>|] <Body> else [|<err>|] <Else>
for (<Inputs...>) |<Captures...>| <Body> else <Else>
switch (<Expr>) { ..., else => [|[*]<val> [, <tag>]|] <ProngExpr> }
```

#### Semantics

- **In `if`:** Runs when the condition is `false`, `null`, or an error (`else |err|` captures the error value; note that `else |_|` on an error capture is **rejected** in `AstGen.zig:6298` with `"discard of error capture; omit it instead"`, so write bare `else` when ignoring the error!).
- **In `while` and `for`:** Executes when the loop terminates **naturally** (because the `while` condition became `false`/`null`/error, or `for` exhausted all elements) **without** executing an unlabeled/loop-targeting `break`. This allows `while` and `for` to act as value-producing expressions where `break val` supplies the found value and `else fallback` supplies the default value!
- **In `switch`:** Catches all unmatched cases (`AstGen` forbids multiple `else` prongs in a single `switch`).

#### Translation into C Code

- `else` has no standalone IR instruction:
  - In `if`, `else` becomes the fallthrough body after `if (cond) { ... goto zig_block_N; }`.
  - In `while` and `for`, a natural loop-condition exit branches past the loop body into the `else` block, whereas `break` jumps directly to the outer `zig_block_N` join label, bypassing the `else` code.
  - In `switch`, `else =>` emits C `default: { ... }`.

---

### 3.3 `switch`

#### Syntax

Exhaustive multi-way branch expression (`switchExpr` in `src/frontend/Parse.zig`, `src/frontend/AstGen.zig`):
```gig
[<label>:] switch (<TargetExpr>) {
    [inline] <ItemOrRange>, ... => [|[*]<payload> [, <tag>]|] <ProngExpr>,
    [inline] else => [|[*]<payload> [, <tag>]|] <ProngExpr>,
    _ => <ProngExpr>, // for non-exhaustive enums only
}
```
where `<ItemOrRange>` is a `comptime` value expression or inclusive range `<LoExpr> ... <HiExpr>`. *(Switching directly on string literals/slices is rejected with `"cannot switch on strings"`.)*

#### Semantics

- **Exhaustiveness:** Every possible value of `<TargetExpr>` (integers, `bool`, enums, tagged unions, error sets, types at `comptime`) must be handled exactly once; missing or duplicate cases fail compilation.
- **Tagged Union & Error Unwrapping:**
  - Switching on a `union(enum)` unwraps the active variant's payload via `|v|` (moving `unique` payloads with automatic prong-end drop via `captureDropScope`) or `|*v|` (borrowing as `&FieldT`, or `*raw FieldT` through a mutable raw pointer in `unsafe`). Optional second capture `|v, tag|` binds the active enum tag, and `inline` on a prong unrolls that prong per matched tag so `tag` and `@FieldType` are `comptime`-known! When only some prongs capture an owned payload, write `switch (move u)`: with a plain `switch (u)` the payload is destroyed in those prongs while `u` is still alive after the others, which is rejected.
  - `expr catch |err| switch (err) { ... }` is specially fused in `AstGen.zig:955` into an error-handling switch (`_ =>` is disallowed when switching on errors; use `else =>`).
- **Labeled State-Machine `switch` (`lbl: switch`):** Combining `<label>: switch (init_state) { ... }` with `continue :lbl next_state` inside prongs creates a zero-overhead finite state machine without needing mutable `var` state! The operand of `continue :lbl` must not hold a reference to a variable declared in the prong that it leaves; it is checked like the operand of `break`.
- **Ownership Join (`src/Gig/Check.zig`):** `Check.zig` clones `PathState` into every `switch_br` prong and joins all non-diverging prongs (`joinArm`), synthesizing conditional drop flags if an affine local is moved in some prongs and kept in others. Each prong is a scope of its own for the escape check.

#### Translation into C Code

`airSwitchBr` (`src/codegen/c.zig:4721`) translates `switch` according to target type and features:
- **Standard scalar/enum/tagged-union `switch`:** Emits a native C `switch (<target_or_tag>)`:
  ```c
  switch (a0.tag) {
      case 0u: { ... goto zig_block_0; }
      case 1u:
      case 2u: { ... goto zig_block_0; }
      default: { zig_unreachable(); }
  }
  zig_block_0:;
  ```
- **Range prongs (`'a'...'z'`) & >64-bit integers:** Wide integers (>128-bit) and range-heavy switches lower via `lowerSwitchToConditions` into C `if ((x >= lo) && (x <= hi))` chains (128-bit scalar switches use `zig_switch_int128` helpers).
- **Labeled `switch` + `continue :lbl next` (`airSwitchDispatch`):** Emits a loop label `zig_switch_N_loop:` above the C `switch` (or direct `goto zig_switch_N_dispatch_M;` when the next prong target is statically known!), turning state-machine transitions into direct C `goto` jumps!

---

### 3.4 `while`

#### Syntax

Conditional loop statement or expression (`parseWhileStatement`, `parseWhileExpr`, `parseWhileTypeExpr` in `src/frontend/Parse.zig`):
```gig
[<label>:] [inline] while (<CondExpr>) [|[*]<ident>|] [: (<ContinueAssignExpr>)] <Body> [else [|<err>|] <ElseBody>]
```
*(Proposal 2 restores `: (<ContinueAssignExpr>)` step clauses such as `while (i < n) : (i += 1)` and block steps `while (i < n) : ({ i += 1; j -= 1; })`.)*

#### Semantics

- **Loop Forms:**
  - `while (bool_cond) [: (step)] { ... }`: Repeats while `bool_cond` evaluates to `true`, running `step` after each body iteration and on `continue`.
  - `while (opt_expr) |v| [: (step)] { ... }`: Repeats while `opt_expr` yields non-`null`.
  - `while (err_union_expr) |v| [: (step)] { ... } else |err| { ... }`: Repeats until an error occurs, at which point `else |err|` runs once.
- **Fixed-Point Loop Ownership Verification (`src/Gig/Check.zig`):**
  - `Check.zig` iterates loop body analysis until `PathState` reaches a fixed point across back-edges (`Air.repeat`).
  - Consequently, moving an outer `unique` binding inside a reachable `while` loop *without* reassigning that `var` on every path before the next iteration (`O5`) is caught as `"use of moved value"`, whereas reassigning `v = next;` or creating/dropping values local to each iteration is valid.
  - Repeating a loop with an undrained `scope` is also rejected.

#### Translation into C Code

- **Label + `goto`, NEVER C `while` (`src/codegen/c.zig:4684` `airLoop`):**
  - `AstGen` and `Sema` lower `while` into an outer `Air.block` (the `break` target `zig_block_N`) enclosing an `Air.loop` (`zig_loop_M:`), an `Air.cond_br` testing the condition, the body, and an `Air.repeat` (`goto zig_loop_M;`).
  - `c.zig` emits flat labels and `goto`s:

```gig
// Gig
pub unsafe fn spinUntilNonZero(p: *raw volatile u32) u32 {
    while (true) {
        const v = p.*;
        if (v != 0) return v;
    }
}
```
```c
/* Generated C (simplified) */
uint32_t spinUntilNonZero(uint32_t volatile * const a0) {
    uint32_t t0;
zig_loop_0:
    t0 = *a0;
    if (t0 != 0u) {
        return t0;
    }
    goto zig_loop_0;
}
```

---

### 3.5 `for`

#### Syntax

Multi-sequence loop, array comprehension (`F1`), and stateful fold (`F3`) (`parseFor` in `src/frontend/Parse.zig`):
```gig
// 1. Statement `for` (when result is unused) or Array-producing `for` (`F1`, when result is used):
[<label>:] [inline] for (<Input1>, [<Input2>, ...]) |[*]<cap1>, [[*]<cap2>, ...]| <Body> [else <ElseBody>]

// 2. Stateful fold `for` (`F3`):
[<label>:] for (<st1> [: <T1>] = <Init1>, ...; <Input1>, [<Input2>, ...]) |[*]<cap1>, ...| <Body> [else <ElseBody>]
```
where each `<Input>` is a slice (`[]T` / `[]raw T`), array/`&[N]T`, or integer range `<StartExpr> .. [<EndExpr>]` (unbounded `0..` is valid alongside at least one bounded input).

#### Semantics

- **Three Forms of `for` in Gig:**
  1. **Statement `for` (`void` result):** Iterates in lockstep over slices, arrays, and ranges (`inline for` unrolls at compile time). Mutates local `var` bindings or performs I/O/side effects.
  2. **Array-producing `for` (`F1`, value-used without `;`):** Requires `comptime`-known equal input lengths (`[N]T`, `&[N]T`, `a..b`; no slices, no `else`, no `inline`, no `|*x|`, and no unlabeled `break`/`continue` targeting the `for`) and evaluates to `[N]E`. Plain element types with `N > 64` emit a runtime loop with no upper limit (`Stage 2a`); non-plain or affine-input loops unroll up to `N <= 256` at runtime and have no limit at `comptime`.
  3. **Stateful fold `for` (`F3`, with `;`):** Threads one or more plain or `unique` state accumulators (state types cannot contain borrows or task handles, `S1`) across slices, arrays, or ranges. Unlabeled `break val` exits early with `val`; optional `else fallback` transforms the final state on exhaustion; unlabeled `continue` is rejected. Unrolls up to `64` iterations (`256` when moving an owned input array, unlimited at `comptime`) and lowers to a zero-drop-flag runtime slot loop otherwise (`Stages 2a/2b`).
- **Immutability & Capture Ownership Rules:**
  - Safe slices `[]T` and shared array refs `&[N]T` are **always read-only**: `for (slice) |*elem|` binds `elem` as `&T` (not `*T`).
  - Capturing `unique` elements by value requires moving a fixed-size array (`for (move arr) |elem|`), which destructures `arr` up front and drops unconsumed elements on iteration exit or early unwind.

#### Translation into C Code

- **Index Temporary + `zig_loop_N` + `goto` (`AstGen` -> `src/codegen/c.zig`):**
  - `AstGen` desugars runtime `for` into a hidden `usize` index slot initialized to `0` (or `<StartExpr>`), a `zig_loop_N:` label comparing `idx < len`, element pointer/load projections (`slice.ptr[idx]`), the loop body, `idx = idx + 1` (unchecked wrapping/in-bounds increment), and `goto zig_loop_N;`.
  - `inline for` is completely unrolled in `Sema` before C codegen runs, emitting straight-line code per element with zero loop index in C.

```gig
// Gig
pub unsafe fn zeroRaw(buf: []raw u8) void {
    for (0..buf.len) |i| {
        buf[i] = 0;
    }
}
```
```c
/* Generated C (simplified) */
void zeroRaw(zig_S_slice_raw_u8 const a0) {
    uintptr_t t0;   /* hidden loop index */
    uintptr_t t1;
    t0 = 0ull;
zig_loop_0:
    t1 = t0;
    if (t1 < a0.len) {
        a0.ptr[t1] = 0u;
        t0 = t1 + 1ull;
        goto zig_loop_0;
    }
    return;
}
```

---

### 3.6 `break`

#### Syntax

Loop Exit or Labeled Block Value Yield (`parsePrefixExpr` in `src/frontend/Parse.zig`):
```gig
break
break :<label>
break <Expr>
break :<label> <Expr>
```

#### Semantics

- **Targets (`AstGen.breakExpr`, `src/frontend/AstGen.zig:2527`):**
  - Unlabeled `break [expr]`: exits the innermost enclosing `while` or `for` loop (bypassing any `else` clause on that loop).
  - Labeled `break :lbl [expr]`: exits a labeled block (`lbl: { ... }`, including `unsafe lbl: { ... }`), labeled `while`, or labeled `for`, supplying `<Expr>` as that block/loop expression's value (multiple `break :lbl` sites undergo peer type resolution in `Sema`).
- **Implicit `move` & LIFO Cleanups:**
  - If `<Expr>` is a bare identifier (`break :blk res;`), `AstGen` applies `moveIfBindingIdent` so affine values transfer cleanly out of the block without running their inner `gig_drop`.
  - Before jumping, `genDefers(..., .normal_only)` runs all `defer`, `gig_scope_end` (`Scope.drain`), `gig_region_end` (`Region.deinit`), and unmoved `gig_drop` hooks registered inside the exited scopes.
- **Region & Task Escape Enforcement (`src/Gig/Check.zig`):**
  - Breaking out of a `region r { ... }` or inner labeled block with a value that borrows from `r` (when `lbl` is outside `r`) is rejected as `"borrowed value escapes lexical region"`.
  - Breaking out of a `scope { ... }` with an unjoined `Task` handle is rejected as `"task handle cannot escape its enclosing 'scope' block"`.

#### Translation into C Code

- **`airBr` (`src/codegen/c.zig:4390`):**
  - After emitting any inlined scope-exit cleanups, assigns `<Expr>` to the target `Air.block`'s C local temporary (if the block produces a runtime value) and emits `goto zig_block_N;`.

---

### 3.7 `continue`

#### Syntax

Loop Next-Iteration Jump or Labeled Switch Dispatch (`parsePrefixExpr` in `src/frontend/Parse.zig`):
```gig
continue
continue :<loop_label>
continue :<switch_label> <Expr>
```
*(Validation in `AstGen.continueExpr` (`src/frontend/AstGen.zig:2621`): an unlabeled `continue` or loop-targeting `continue :loop_lbl` **cannot** take `<Expr>`, whereas `continue :switch_lbl <Expr>` targeting a labeled `switch` **must** provide `<Expr>`.)*

#### Semantics

- **In `while` / `for` Loops:** Runs all normal `defer`, `gig_scope_end`, `gig_region_end`, and `gig_drop` cleanups registered *inside* the loop body up to the target loop boundary, advances the hidden `for` index (if `for`), and starts the next iteration.
- **In Labeled `switch` (`lbl: switch`):** Evaluates `<Expr>` coerced to the switch operand's type, cleans up any resources local to the current switch prong, and re-dispatches the switch on the new value. `<Expr>` must not hold a reference to a variable of the current prong (*"reference to local stack allocation escapes its enclosing scope"*): that variable ends with the prong.

#### Translation into C Code

- **Loop `continue` (`airRepeat`, `src/codegen/c.zig:4395`):** Emits `goto zig_loop_N;` (after inlined body cleanups and `for` counter increment).
- **Switch `continue :sw expr` (`airSwitchDispatch`, `src/codegen/c.zig:4425-4437`):** Updates the switch operand temporary and emits `goto zig_switch_N_loop;` (or `goto zig_switch_N_dispatch_M;` when `<Expr>` resolves to a known prong at compile time).

---

## 4. Error Handling, Optionals & Scope Cleanup

### 4.1 `error`

#### Syntax

`error` has **two** syntactic forms (`parsePrimaryTypeExpr` / `parseErrorSetDecl` in `src/frontend/Parse.zig`):
```gig
// 1. Error set type declaration:
error { <Ident1>, <Ident2>, ... }
error {}   // empty error set

// 2. Single error value / singleton error set expression:
error.<Ident>
```
*(Related operators: `E1 || E2` merges two error sets; `[E]!<PayloadType>` constructs an error union type—with inferred error set when `E` is omitted on a `fn` return type.)*

#### Semantics

- **Global Error Table Interning:** Every distinct `error.<Ident>` name across the entire compilation unit is assigned a unique non-zero unsigned integer code in the global error table (`0` means "no error").
- **Subtyping & Coercion:** Smaller error sets (`error{FileNotFound}`) coerce implicitly to larger supersets (`error{FileNotFound, AccessDenied}` or `anyerror`), and `E!T` coerces to `SupersetE!T` (preserving `unique` / `frozen` qualifiers on `T`). `error{}` has zero possible error values, so `error{}!T` is isomorphic to `T`.

#### Translation into C Code

- **Error sets (`src/codegen/c/type.zig:434-441`):** Both named `error{...}` sets and `anyerror` lower directly to the compilation's unsigned error integer type (`pt.errorIntType()`, typically `uint16_t`). `error.OutOfMemory` compiles to an integer literal constant such as `1u`.
- **Error unions `E!T` (`src/codegen/c/type/render_defs.zig:96-112`):**
  - Non-zero-sized payload `T` (including `!unique T`, which erases `unique`):
    ```c
    struct errunion_u32_9 {
        uint32_t payload;
        uint16_t error;    /* 0 == ok, non-zero == active error code */
    };
    ```
  - Zero-sized payload (`!void`): emits a **one-field struct** (not a bare integer):
    ```c
    struct errunion_void_10 {
        uint16_t error;
    };
    ```
  - If `@errorName` is referenced at runtime, `c.zig` emits `static zig_S_slice_const_u8 const zig_errorName[N]` string tables.

---

### 4.2 `try`

#### Syntax

Prefix unary error-unwrapping operator (`parsePrefixExpr` in `src/frontend/Parse.zig`):
```gig
try <PrefixExpr>
```
Equivalent to `<PrefixExpr> catch |err| return err` (without shadowing any user identifier).

#### Semantics

- **Unwrap or Early Return:** `<PrefixExpr>` must have an error-union type `E!T`, and the enclosing function must return an error union `RetE!U` where `E` coerces to `RetE`. If `<PrefixExpr>` succeeds, `try` yields the `T` payload (preserving `unique` / `frozen` qualifiers); if it fails, `try` immediately returns the error from the current function.
- **Full Structured Unwinding in Gig:** On the error branch, `AstGen` and `Sema` run **every** active cleanup in strict LIFO order before returning:
  1. Active `errdefer` and `defer` statements;
  2. `gig_scope_cancel` (`Scope.cancel`) followed by `gig_scope_end` (`Scope.drain`), ensuring sibling `spawn`ed tasks are canceled and joined before any borrowed memory dies;
  3. `gig_region_end` (`Region.deinit`), unmapping overflow arena chunks;
  4. `gig_drop` (`deinit`) on all live `unique` local bindings declared earlier in the function.
- **Checker Verification (`src/Gig/Check.zig:2682`):** `Check.zig` clones `PathState` at `.try_ptr` / `.try_err` to verify drops on the early-error return path independently from the happy path (so a `must_consume` local still unconsumed when an earlier `try` fails will be flagged as leaked unless cleaned up in an `errdefer`!).

#### Translation into C Code

- **`lowerTry` (`src/codegen/c.zig:4303`):** Evaluates the error-union expression into `t_ev`, emits `if (t_ev.error) { <errdefers + drops + scope cancel/drain>; return (<RetErrUnion>){ .error = t_ev.error }; }`, and continues on the fallthrough path reading `t_ev.payload`:

```gig
// Gig
pub fn doubleFallible(io_res: error{Bad}!u32) error{Bad}!u32 {
    const v = try io_res;
    return v * 2;
}
```
```c
/* Generated C (simplified) */
zig_E_u32 doubleFallible(zig_E_u32 const a0) {
    if (a0.error) {
        return (zig_E_u32){ .error = a0.error };
    }
    return (zig_E_u32){ .payload = a0.payload * 2u, .error = 0u };
}
```

---

### 4.3 `catch`

#### Syntax

Infix binary operator at precedence 40 (`parseExprPrecedence` in `src/frontend/Parse.zig`):
```gig
<ErrorUnionExpr> catch <FallbackExpr>
<ErrorUnionExpr> catch |<err_ident>| <FallbackExpr>
```
*(Gig/Zig restrictions: pointer capture `catch |*err|` is a syntax error because errors are copyable integer tags, and `catch |_|` is rejected in `AstGen.zig:6298, 7519` with `"discard of error capture; omit it instead"`—write `x catch fallback` without `|_|`.)*

#### Semantics

- **Inline Error Recovery:** Evaluates `<ErrorUnionExpr>` (`E!T`). If non-error, yields the `T` payload; if error, binds `<err_ident>: E` (when present) and evaluates `<FallbackExpr>`.
- **Peer Type & Divergence:** `<FallbackExpr>` either coerces with `T` to a common result type (including `unique T` when recovering with a fresh owned value) or diverges (`noreturn`, e.g., `return`, `break`, `continue`, `unreachable`).
- **Loan Lifetime Note:** If `<ErrorUnionExpr>` borrows a `unique` container (e.g., `self.op() catch |err| ...`), any active borrow captured before the `catch` remains live inside `<FallbackExpr>` until its last use (`Check.zig`).

#### Translation into C Code

- **`airIsErr` + `airCondBr` (`src/codegen/c.zig:5851, 5649, 5675`):**
  - Evaluates `<ErrorUnionExpr>` into `t0`, tests `t0.error == 0u`, copies `t0.payload` into the result slot on success (`goto zig_block_N;`), or binds `t0.error` and evaluates `<FallbackExpr>` on failure before `zig_block_N:;`.

---

### 4.4 `orelse`

#### Syntax

Infix binary operator at precedence 40 (`parseExprPrecedence` in `src/frontend/Parse.zig`):
```gig
<OptionalExpr> orelse <FallbackExpr>
```
*(Unlike `catch`, `orelse` never takes a `|...|` capture because the null case carries no payload.)*

#### Semantics

- **Optional Unwrapping:** `<OptionalExpr>` must have optional type `?T`. Yields `T` when non-`null`, or evaluates `<FallbackExpr>` (coerced with `T`, or diverging `noreturn` such as `opt orelse return null`) when `null`.
- **Affine Optionals (`?unique T`):** Unwrapping `(move opt) orelse initDefault()` moves the `unique T` out on the non-null path, refines `opt` to `.empty` on the null path (`Check.markEmpty`), and yields a unified `unique T`.

#### Translation into C Code

`CType` and `airIsNull` (`src/codegen/c/type.zig:583`, `render_defs.zig:278-294`, `src/codegen/c.zig:5281`) optimize optional representations in C by payload category:

| Gig Optional Type | C Representation | Null Test Emitted for `orelse` |
|---|---|---|
| `?&T`, `?*raw T`, `?&fn (...) R` *(non-`allowzero` single/many ptr)* | `T const *` / `T *` *(same size!)* | `t0 != NULL` |
| `?[]T` / `?[]raw T` | `struct opt_slice { slice payload; bool is_null; }` *(or `.ptr != NULL` when classified slice-like)* | `t0.payload.ptr != NULL` / `!t0.is_null` |
| `?ErrorSet` | `uint16_t` *(0 == `null`)* | `t0 != 0u` |
| `?void` *(one-possible-value)* | `struct { bool is_null; }` | `!t0.is_null` |
| `?Scalar` / `?Struct` *(general value)* | `struct { T payload; bool is_null; }` | `!t0.is_null` |

---

### 4.5 `defer`

#### Syntax

Block-level unconditional cleanup statement (`expectStatement` in `src/frontend/Parse.zig:987-991`):
```gig
defer <BlockOrAssignExprStmt>
```
Examples: `defer unsafe { closeFd(fd); };`, `defer { step1(); step2(); }`. *(Valid only directly inside a `{ ... }` block, never as the bare body of `if (c) defer ...` without braces.)*

#### Semantics

- **Strict LIFO Interleaving with Gig Ownership (`AstGen.genDefers`):**
  - Runs on **every** lexical exit from its enclosing block (fallthrough, `break`, `continue`, `return`, `try` error propagation), in exact reverse order of declaration **interleaved** with synthetic `gig_drop` (`const` destructors), `region` (`gig_region_end`), and `scope` (`gig_scope_end`) cleanups!
  - Example: if `const a: unique A` is declared *before* `defer log()`, and `const b: unique B` is declared *after* `defer log()`, scope exit runs `b.deinit()`, then `log()`, then `a.deinit()`.
- **Control-Flow Restrictions:**
  - `return`, `break` (out of the `defer`), and `continue` (out of the `defer`) are compile errors inside `defer`.
  - Any active `defer` in the enclosing function **forbids `tail return`** (`AstGen.zig:1611`: `"cannot perform guaranteed tail call ('tail return') with active defer, errdefer, or lexical region cleanup"`). Wrap the `defer` in an inner `{ ... }` block that finishes *before* `tail return` if cleanup is needed first.
  - Because the `defer` body runs at scope exit, any `&x` borrow used inside `defer` stays live until the end of the enclosing block (`Check.zig`), preventing `x` from being moved earlier in that block.

#### Translation into C Code

- **Inlined at Every Exit Edge Before Codegen:** C has no `defer` construct (and Gig does not rely on GNU `__attribute__((cleanup))`). Instead, `AstGen.genDefers` duplicates/inlines the `defer` body GIR onto every normal, `break`, `continue`, `return`, and error-exit path of the enclosing block. By the time `src/codegen/c.zig` runs, `defer` statements are plain sequential C statements emitted right before each `goto` or `return`.

---

### 4.6 `errdefer`

#### Syntax

Block-level error-unwind cleanup statement (`expectStatement` in `src/frontend/Parse.zig:992-996`):
```gig
errdefer <BlockOrAssignExprStmt>
```
*(**Gig syntax note:** Unlike Zig's `errdefer |err| { ... }`, Gig's parser (`Parse.zig:992-996`) does **not** accept an `|err|` payload capture after `errdefer`—`errdefer` takes `<BlockOrAssignExprStmt>` directly.)*

#### Semantics

- **Runs Only on Error Return:** Registered on the same LIFO defer stack as `defer` (`Scope.Tag.defer_error`), executing **only** when the enclosing block is exited via an error-returning `return` or `try` error propagation out of the enclosing function (`break` out of a inner block with an error value is a normal block break unless propagated out of the function).
- **Interaction with `unique` & `must_consume`:**
  - In Gig, ordinary `unique` types with `deinit` rarely need manual `errdefer x.deinit()` because `gig_drop` already runs `deinit` automatically on `try` error unwinds!
  - `errdefer` remains essential for **linear `must_consume` types** (which have no implicit `deinit`, e.g., `errdefer conn.abort();`), raw resources managed in `unsafe` (`errdefer unsafe { munmap(...); }`), and custom rollback logic.
  - Like `defer`, an active `errdefer` blocks `tail return` until its enclosing block closes.

#### Translation into C Code

- **Inlined on Error-Exit Branches (`AstGen.ret` & `try`):**
  - On `try` error branches and statically-known `return error.X`, `AstGen` emits the `errdefer` statements directly inside the `if (t_ev.error) { ... }` block before `return`.
  - When a function with active `errdefer`s executes `return expr;` where `expr` may or may not be an error at runtime (`AstGen.zig:8453-8477`), `AstGen` emits a runtime `if (t_res.error == 0)` split: the success arm runs only `defer`s + drops, while the error arm runs `errdefer`s + `defer`s + drops!


---

## 5. Compile-Time Evaluation, Generics & Inlining

### 5.1 `comptime`

#### Syntax

`comptime` appears in **six** grammatical positions (`src/frontend/Parse.zig`):
```gig
// 1. Container-level compile-time block:
comptime { ... }

// 2. Container comptime field (must have `= default`):
comptime <field_name>: <TypeExpr> = <DefaultExpr>,

// 3. Function comptime parameter:
fn <name>(comptime <param>: <TypeExpr>, ...) ...

// 4. Block-level comptime block or statement:
comptime { ... }
comptime <AssignOrExprStmt>;

// 5. Primary value expression:
comptime <Expr>

// 6. Type expression:
comptime <TypeExpr>
```
*(Writing `comptime const x = expr;` inside a function is diagnosed as redundant in `AstGen.zig:3507`: wrap the initializer as `const x = comptime expr;` instead.)*

#### Semantics

- **Compile-Time Interpreter (`src/Sema.zig`):** Forces evaluation during semantic analysis using the compiler's internal value interpreter (subject to `@setEvalBranchQuota`). Types (`type`), `comptime_int`, and `comptime_float` are first-class values at `comptime`.
- **Zero-Bit `comptime` Fields:** A `comptime` struct field stores no runtime bits; reading it yields its compile-time constant, and initializing the struct with any other value fails compilation.
- **Gig-Specific `comptime` Restrictions:**
  - **Runtime-only Gig constructs banned at `comptime` (`src/Sema.zig:36698-36947`):** `region` blocks (`"lexical arenas and cannot be evaluated at comptime"`), `scope` blocks, `spawn`, and `join` are strictly runtime constructs and fail compilation if evaluated at `comptime`.
  - **`comptime` tables, `comptime var`, and `F1`/`F3` loops:** Inside functions and `comptime` blocks, `comptime var` (checked so pointers to mutable `comptime var` allocations never leak into runtime code), local `var` inside functions called at `comptime`, array-producing `for (0..N) |i| ...` (`F1`), and fold `for` (`F3`) all evaluate directly at `comptime` without any unrolling cap!
  - **`move` and `freeze` at `comptime`:** Treated as pure value-level operations in `Sema` when folded at compile time.
  - **Owned values and `comptime` positions:** A `comptime` parameter cannot take a value of an owned type and a `comptime` field cannot have one (each read would be another owner of the same value). Inside a `comptime` block owned values are used freely; a value that leaves it into run-time code gets exactly one owner there, and it cannot be read out of compile-time memory through a pointer or a slice, also not by a capture by value of a `switch` (see [`unique`](gig-keywords.md#11-unique)). A `comptime` parameter must be one of the first 32 parameters.

#### Translation into C Code

- **100% Erased Before Codegen (`src/codegen/c/type.zig:420-430`):**
  - The C backend never sees `comptime` blocks, `comptime` parameters, `comptime` struct fields, or `comptime`-only types (`type`, `comptime_int`, `comptime_float` all classify as zero-bit `void`).
  - `comptime` expressions inline directly into generated C as folded integer/float/struct/array constants or `static ... const` read-only globals.

---

### 5.2 `anytype`

#### Syntax

Function parameter type placeholder (`expectParamDecl` in `src/frontend/Parse.zig:2794`):
```gig
fn <name>([comptime] [noalias] <param>: anytype, ...) ...
```
*(**Gig syntax rule:** `anytype` is parsed only as a **bare** parameter type token. Prefixed forms like `unique anytype`, `frozen anytype`, or `&anytype` are syntax errors; instead, declare `x: anytype` and pass `move owned_val` (`unique T`), `frozen_val` (`frozen T`), or `&val` (`&T`) at the call site!)*

#### Semantics

- **Call-Site Monomorphization (`src/Sema.zig:7058-7151`):** Makes the function generic, instantiating a specialized copy for every distinct tuple of argument types.
- **Preserves Full Gig Qualifiers:** Inside the generic body, `@TypeOf(param)` reflects the exact Gig type passed by the caller—including `unique T`, `frozen T`, `&T`, or `[]T`—and `Gig/Check.zig` runs full affine move, borrow, destructor, and region checks on each monomorphized instance!
- **Restrictions:** Valid only on `fn` declaration parameters (never on `extern fn`, `export fn`, `&fn` runtime function pointers, struct fields, or return types).

#### Translation into C Code

- **Monomorphized `static` C Functions:** A generic `fn` itself emits nothing until called; each concrete runtime instantiation emits a dedicated `static` C function (e.g., `static bool eql__anon_18(uint32_t const a0, uint32_t const a1)`) with concrete C parameter types (omitting any `anytype` argument whose deduced type is zero-sized/`comptime`-only).

---

### 5.3 `inline`

#### Syntax

`inline` appears in **four** syntactic positions (`src/frontend/Parse.zig:638, 1235, 1964, 2832`):
```gig
// 1. Forced-inline function (may combine with `unsafe` in either order):
[pub] [unsafe] inline [unsafe] fn <name>(...) ... { ... }

// 2. Compile-time unrolled `for` loop:
[<label>:] inline for (<Inputs...>) |<Captures...>| <Body> [else <ElseBody>]

// 3. Compile-time unrolled `while` loop:
[<label>:] inline while (<ComptimeBoolOrOpt>) [|<cap>|] <Body> [else <ElseBody>]

// 4. Unrolled `switch` prong:
switch (<Expr>) {
    inline .a, .b => |payload, tag| ...,
    inline else => |payload, tag| ...,
}
```
*(`inline _ =>` on a non-exhaustive enum is rejected in `AstGen.zig:7623`.)*

#### Semantics

- **Semantic Inlining, Not an Optimizer Hint:**
  - **`inline fn`:** Expanded directly into the caller during `Sema`, propagating `comptime`-known arguments, stack frame context, and return-origin tracking without creating a separate stack frame.
  - **`inline for` & `inline while`:** Unrolled at compile time by `Sema`. Loop bounds/conditions must be `comptime`-known, and each unrolled iteration may yield different types (essential for iterating over tuple elements, `@typeInfo(T).@"struct".field_names`, or `comptime` type arrays).
  - **`inline` switch prong:** Splice-unrolls a multi-item or `else` prong into separate specialized prongs per case so the captured `tag` is `comptime`-known inside the prong body.

#### Translation into C Code

- **Unrolled/Inlined Before `Air` Reaches `c.zig`:**
  - `src/codegen/c.zig` has no special handling for `inline fn`, `inline for`, `inline while`, or `inline` prongs because `Sema` expands all four into flat runtime `Air` instructions inside the caller!
  - In generated C, an `inline for` over 3 struct fields simply emits 3 sequential blocks of straight-line C statements with zero loop counter or `goto`.

---

### 5.4 `noinline`

#### Syntax

Function declaration modifier (`expectTopLevelDecl` in `src/frontend/Parse.zig:638`):
```gig
[pub] [unsafe] noinline [unsafe] fn <name>(...) ... { ... }
```

#### Semantics

- **Hard Inlining Barrier:** Sets `is_noinline = true` on `InternPool.Key.FuncType`, forbidding both `Sema` semantic inlining and backend codegen inlining (used in `lib/std/` for cold panic handlers, fiber context-switch boundaries, and benchmark targets).

#### Translation into C Code

- **`zig_never_inline` (`src/codegen/c.zig:1811, 3088, 4157`, `lib/gig.h:230-235`):**
  - Emits `zig_never_inline` on the C function definition:
    ```c
    #define zig_never_inline __attribute__((noinline)) zig_maybe_flatten /* or __declspec(noinline) */
    ```
  - Calls using `@call(.never_inline, callee, args)` on a statically known function emit a dedicated `zig_never_inline_<name>__<nav>` C wrapper (`runtime` function-pointer callees with `.never_inline` are rejected by the C backend).

---

## 6. Boolean Logic & Control-Flow Divergence

### 6.1 `and`

#### Syntax

Left-associative binary infix operator at precedence 20 (`operTable` in `src/frontend/Parse.zig:1520`—tighter than `or` at 10, looser than `==`/`<` at 30):
```gig
<BoolLhs> and <BoolRhs>
```

#### Semantics

- **Strict `bool` Short-Circuit Conjunction:** Both `<BoolLhs>` and `<BoolRhs>` must have type `bool` (`Sema.zig:19861`). Evaluates `<BoolLhs>` first: if `false`, yields `false` immediately without evaluating `<BoolRhs>`; if `true`, evaluates and yields `<BoolRhs>`. If `<BoolLhs>` is `comptime`-known `false`, `<BoolRhs>` is not even semantically analyzed.
- **Ownership Tracking:** `Gig/Check.zig` checks `<BoolRhs>` on the conditional `true` branch and joins its move/borrow state with the short-circuited `false` path.

#### Translation into C Code

- **`bool_br_and` -> `if` + `bool` Temporary + `goto` (`AstGen` -> `src/codegen/c.zig`):**
  - Rather than emitting C's `&&` operator (which cannot contain multi-statement blocks, `try` unwinds, or destructor drops in `<BoolRhs>`), `AstGen` lowers `a and b` into a short-circuit conditional block:

```gig
// Gig
pub fn bothPositive(a: i32, b: i32) bool {
    return a > 0 and b > 0;
}
```
```c
/* Generated C (simplified) */
bool bothPositive(int32_t const a0, int32_t const a1) {
    bool t0;
    if (a0 > 0) {
        t0 = a1 > 0;
        goto zig_block_0;
    }
    t0 = false;
zig_block_0:;
    return t0;
}
```

---

### 6.2 `or`

#### Syntax

Left-associative binary infix operator at precedence 10 (`operTable` in `src/frontend/Parse.zig:1520`):
```gig
<BoolLhs> or <BoolRhs>
```
*(Note: In Gig, `or` is boolean disjunction, whereas `||` at precedence 70 merges two error sets—`Sema.zig:7858`.)*

#### Semantics

- **Strict `bool` Short-Circuit Disjunction:** Both operands must have type `bool`. Evaluates `<BoolLhs>`: if `true`, yields `true` without evaluating `<BoolRhs>`; if `false`, evaluates and yields `<BoolRhs>`.

#### Translation into C Code

- **`bool_br_or` -> `if` + `bool` Temporary + `goto` (`AstGen` -> `src/codegen/c.zig`):**
  ```c
  bool t0;
  if (lhs) {
      t0 = true;
      goto zig_block_0;
  }
  t0 = rhs;
  zig_block_0:;
  ```

---

### 6.3 `unreachable`

#### Syntax

Primary diverging expression (`parsePrimaryTypeExpr` in `src/frontend/Parse.zig:2242`):
```gig
unreachable
```

#### Semantics

- **Bottom Type (`noreturn`):** `unreachable` asserts that the current control-flow point can never be reached. Because its type is `noreturn`, it coerces to **any** expected type (including `unique T` and `must_consume` types, e.g., `opt orelse unreachable` or `fallible() catch unreachable`).
- **Compile-Time & Runtime Behavior (`src/Sema.zig:18189`):**
  - At `comptime`: reaching `unreachable` is an immediate compile error (`"reached unreachable code"`).
  - At runtime (default across all build modes, including `Debug`, `ReleaseSafe`, `ReleaseFast`, and `ReleaseSmall`): `Sema` emits a panic call (`reached unreachable code`) before emitting `Air.unreach`.
  - At runtime inside `unsafe` after `@setRuntimeSafety(false)`: reaching `unreachable` is undefined behavior, allowing the backend to prune the entire branch.
- **Divergence in `Gig/Check.zig` (`Check.zig:2791`):** Marks the current branch as diverging so `joinArm` ignores it when merging `if`/`switch` move states.

#### Translation into C Code

- **`airUnreach` (`src/codegen/c.zig:4670-4673`, `lib/gig.h:337-341`):**
  - In safety-checked builds, emits the C call to the safety panic handler followed by `zig_unreachable();`.
  - In unchecked builds, emits `zig_unreachable();` directly (omitted in `naked` functions):
    ```c
    #if defined(__GNUC__) || defined(__clang__)
    #define zig_unreachable() __builtin_unreachable()
    #elif defined(_MSC_VER)
    #define zig_unreachable() __assume(0)
    #else
    #define zig_unreachable()
    #endif
    ```

---

## 7. Pointer & Memory Type Qualifiers

### 7.1 `align`

#### Syntax

`align` appears in **four** syntactic contexts (`src/frontend/Parse.zig:726, 829, 919, 1679, 2899, 3236`):
```gig
// 1. Local or global `const` declaration:
const buf align(64) = [4]u8{ 0, 0, 0, 0 };

// 2. Struct / union field (not allowed on `enum` fields):
data: u64 align(16),

// 3. Function prototype (not allowed on `fn` types):
fn handler() align(16) void { ... }

// 4. Pointer and slice modifiers (including bit-range alignment on `*raw` single pointers):
*align(16) raw u8
*align(4:0:4) raw u3          // bit-packed field pointer
[*]align(32) raw const f32
[]align(16) u8
```
*(Note: Safe single-item borrows `&T` are parsed directly by `shared_ref_type` (`Parse.zig:1672`) without `parsePtrModifiers`, so explicit alignment modifiers apply to `[]align(N) T` slices and `*align(N) raw T` / `[*]align(N) raw T` pointers.)*

#### Semantics

- **Power-of-Two Byte Alignment:** `<Expr>` must evaluate at `comptime` to a positive power-of-two byte count.
- **Variance & Safety:** A pointer or slice with stricter alignment (`[]align(16) u8`) coerces implicitly to one with weaker alignment (`[]align(1) u8` or natural `[]u8`). Narrowing alignment from weaker to stricter requires `@alignCast` inside `unsafe` (`Sema.zig:21971`). Under-aligned pointers (`*align(1) raw u64`) instruct the backend to emit unaligned-safe memory accesses.

#### Translation into C Code

In `src/codegen/c.zig` (`1840, 1893-1894, 2418, 2503`) and `lib/gig.h` (`279-309`):
- **Over-aligned variables & globals:** Prefixed with `zig_align(N)` (`alignas(N)` / `_Alignas(N)` / `__attribute__((aligned(N)))`). If a stack local requires alignment exceeding the ABI stack alignment, `c.zig:2422` also emits a stack-realignment inline-asm anchor when supported.
- **Under-aligned pointers & fields:** Use `zig_under_align(N)` (`__attribute__((aligned(N)))`) or `zig_packed(...)` struct wrappers so the C compiler never assumes natural alignment and never emits faulting aligned SIMD instructions!
- **Aligned functions:** Forward declarations emit `zig_align_fn(N)` (`__attribute__((aligned(N)))`).

---

### 7.2 `addrspace`

#### Syntax

Address-space qualifier (`src/frontend/Parse.zig:727, 830, 2905`):
```gig
// 1. Global `const` declaration (rejected on local bindings):
extern const per_cpu_id: u64 addrspace(.gs);

// 2. Function prototype (rejected on `fn` types):
fn entry() addrspace(.flash) void { ... }

// 3. Pointer and slice modifiers:
*addrspace(.gs) raw u64
[]addrspace(.global) u8
```

#### Semantics

- **Hardware Address Space Tagging:** `<Expr>` evaluates at `comptime` to `std.lang.AddressSpace` (`.generic`, `.gs`, `.fs`, `.ss`, `.global`, `.constant`, `.local`, `.shared`, `.flash`, etc.), validated against the target architecture.
- **No Implicit Cross-Space Coercion (`Sema.zig:29346`):** Pointers in different address spaces never implicitly coerce; `@addrSpaceCast` requires `unsafe`.

#### Translation into C Code

- **Generic Only in C11 (`src/codegen/c.zig:2953`):** Standard C11 has no portable address-space qualifier; `.generic` lowers to ordinary C pointers/declarations, while `@addrSpaceCast` / non-generic address-space casts fail at compile time on the C backend with `"TODO: C backend: implement addrspace_cast"` (non-generic address spaces target the LLVM/native backends).

---

### 7.3 `allowzero`

#### Syntax

Pointer modifier in `parsePtrModifiers` (`src/frontend/Parse.zig:2914`):
```gig
*allowzero raw T
*allowzero raw const T
[*]allowzero raw T
[]allowzero T
[]allowzero raw T
```

#### Semantics

- **Valid Zero Address:** Normally in Gig and Zig, address `0` is never a valid live object address for `*raw T`, `[*]raw T`, or `[]T` (dereferencing address `0` triggers a safety check in safe modes and undefined behavior otherwise). `allowzero` permits address `0` as a legitimate memory address (e.g., bare-metal interrupt tables at `0x0000_0000`).
- **Coercion & Optional Layout (`Sema.zig:29368`, `lib/std/meta.gig:983`):** `*raw T` coerces to `*allowzero raw T`, but `*allowzero raw T` **cannot** coerce to `*raw T`. Because `0` is a valid payload value, `?*allowzero raw T` cannot use `NULL` to represent `null`!

#### Translation into C Code

- **Non-optional `*allowzero raw T` (`src/codegen/c/type.zig:502-516`):** Lowers to a normal C pointer `T *` (the C type carries no special attribute, while `Sema` suppresses null-pointer safety checks).
- **Optional `?*allowzero raw T` (`src/codegen/c/type/render_defs.zig:290`):** Instead of collapsing to `T *` with `NULL`, lowers to an explicit tagged struct:
  ```c
  struct opt_ptr_allowzero_u32 {
      uint32_t *payload;
      bool is_null;
  };
  ```

---

### 7.4 `volatile`

#### Syntax

Pointer modifier in `parsePtrModifiers` (`src/frontend/Parse.zig:2913`):
```gig
*raw volatile T
*raw const volatile T
[*]raw volatile T
[]volatile T
[]raw volatile T
```

#### Semantics

- **Side-Effecting Memory Access:** Instructs the compiler that every load or store through the pointer has observable hardware or external side effects (MMIO registers, DMA rings, signal pages) and must execute in program order with exact access width.
- **Qualifier Preservation & `unsafe`:**
  - Non-`volatile` pointers coerce to `volatile` when mutability matches; discarding `volatile` is rejected (`"cast discards volatile qualifier"`, `Sema.zig:29395`) unless `@volatileCast` is used inside `unsafe`.
  - Dereferencing or mutating through `*raw volatile T` requires `unsafe` (as with all `raw` pointers).

#### Translation into C Code

- **Native C `volatile` (`src/codegen/c/type.zig:504, 934`, `src/codegen/c.zig:1897`):**
  - `*raw volatile T` lowers to `T volatile *`.
  - `*raw const volatile T` and `[]volatile T`'s `.ptr` lower to `T const volatile *`.
  - Every dereference `*a0` in the generated C is therefore a genuine C11 `volatile` lvalue access.

---

### 7.5 `noalias`

#### Syntax

Function parameter prefix (`expectParamDecl` in `src/frontend/Parse.zig:2788`):
```gig
fn transform(noalias dst: *raw f32, noalias src: *raw const f32, len: usize) void { ... }
```

#### Semantics

- **Non-Overlapping Pointer Guarantee:** Valid only on pointer/slice parameters; sets the parameter's bit in `noalias_bits` on `InternPool.Key.FuncType`. Asserts that memory accessed via `dst` does not alias memory accessed via any other pointer during the call (violating this at runtime is undefined behavior).
- **Type Identity (`Sema.zig:29297`):** `noalias` is part of the function's type—a function with a `noalias` parameter cannot implicitly coerce to or from a function pointer without `noalias` on that parameter. *(In safe Gig, `unique` ownership and immutable `&T`/`[]T` borrows already provide strong aliasing guarantees; `noalias` mainly benefits `unsafe` raw-pointer kernels on LLVM, which emits `noalias` IR attributes in `src/codegen/llvm.zig:2388`.)*

#### Translation into C Code

- **Erased in Current C Backend (`src/codegen/c.zig:1823, 2076`):** Although `lib/gig.h:251` defines `zig_restrict` (`restrict` / `__restrict`), `renderFunctionSignature` in `src/codegen/c.zig` does not currently set `qualifiers.restrict` from `noalias_bits`, so `noalias` pointer parameters emit as ordinary `T * const a0` in C.

---

## 8. ABI, Linkage, Inline Assembly & Testing

### 8.1 `extern`

#### Syntax

`extern` appears in **three** declaration/type forms (`src/frontend/Parse.zig:389, 646, 2269`):
```gig
// 1. Foreign function prototype (body `{ ... }` is forbidden; variadic `...` allowed):
[pub] [unsafe] extern ["library_name"] fn <name>(<params...> [, ...]) [align(...)] [addrspace(...)] [linksection(...)] [callconv(...)] <ReturnType>;

// 2. Foreign read-only global symbol:
[pub] extern ["library_name"] const <name>: <TypeExpr> [align(...)] [addrspace(...)] [linksection(...)];

// 3. C-ABI layout container types:
extern struct { ... }
extern union { ... }
extern enum [(<IntType>)] { ... }
extern opaque {}
```

#### Semantics

- **Foreign Function Interface (`extern fn`):**
  - Resolves `<name>` against linked object files or `"library_name"`, defaulting to `callconv(.c)`.
  - **Mandatory `unsafe` at Call Sites (`src/Sema.zig:6762`):** Because foreign code is outside Gig's borrow, region, and affine ownership prover, **calling any `extern fn` always requires an `unsafe` block or `unsafe fn`** (`"calling an extern function requires an 'unsafe' block or 'unsafe fn'"`), even if the `extern fn` declaration itself omitted the `unsafe` keyword! (Similarly, the `@extern` builtin requires `unsafe` at `Sema.zig:25494`.)
  - Because `[*c]T` C pointers were removed in Gig, foreign pointer parameters use `*raw T`, `?*raw T`, `[*:0]raw const u8`, or `[*]raw T`.
- **C-ABI Containers:** `extern struct` fixes field order and C ABI alignment/padding; `extern union` overlays fields with C ABI layout (reading/writing fields requires `unsafe`); `extern enum` defaults to `c_int` tag width.

#### Translation into C Code

- **`zig_extern` (`src/codegen/c.zig:2530, 2641`, `lib/gig.h:345-347`):**
  - `extern fn` emits a top-level C declaration using `zig_extern` (`extern` under C11, `extern "C"` under C++) and the exact unmangled symbol name:
    ```c
    zig_extern int write(int, uint8_t const *, uintptr_t);
    ```
  - `extern const` emits `zig_extern <CType> const <name>;`.
  - `extern struct` emits `struct <Name>_<id> { ... };`, and `extern union` emits a native C `union <Name>_<id> { ... };`.

---

### 8.2 `export`

#### Syntax

Container-level symbol-export modifier (`expectTopLevelDecl` in `src/frontend/Parse.zig:654`):
```gig
[pub] [unsafe] export fn <name>(<params...>) [align(...)] [addrspace(...)] [linksection(...)] [callconv(...)] <ReturnType> { ... }
[pub] export const <name> [: <TypeExpr>] [align(...)] [addrspace(...)] [linksection(...)] = <InitExpr>;
```

#### Semantics

- **External Linker Symbol:** Emits the function or read-only global into the object file's public symbol table under `<name>` (so C code, assembly startup stubs like `_start`, or runtime `compiler_rt` callers can link against it).
- **Default C Calling Convention:** An `export fn` without an explicit `callconv(...)` defaults to `callconv(.c)`, requiring ABI-compatible parameter and return types.
- **`unsafe` Interaction:** Declaring a safe `export fn` (such as `lib/compiler_rt` integer helpers) does **not** require `unsafe`, whereas the programmatic `@export(&sym, .{ .name = "..." })` builtin **does** require `unsafe` (`Sema.zig:5662`).

#### Translation into C Code

- **Non-`static` Symbol + `zig_export` Alias (`src/codegen/c.zig:1848-1862, 2641, 2677-2687`, `lib/gig.h:365-384`):**
  - Unlike internal Gig functions (which emit `static`), exported symbols emit with external C linkage (`zig_extern` prototype + non-`static` definition) or attach `zig_export(internal_fn, "name")` (`__attribute__((alias(...)))` on ELF/Clang/GCC):

```gig
// Gig
pub export fn gig_add(a: u32, b: u32) u32 {
    return a + b;
}
```
```c
/* Generated C (simplified) */
zig_extern uint32_t gig_add(uint32_t a0, uint32_t a1);

uint32_t gig_add(uint32_t const a0, uint32_t const a1) {
    return a0 + a1;
}
```

---

### 8.3 `callconv`

#### Syntax

Function prototype or function type ABI clause (`parseCallconv` in `src/frontend/Parse.zig:729, 2766`):
```gig
fn <name>(<params...>) callconv(<CallingConventionExpr>) <ReturnType> { ... }
&fn (<ParamTypes...>) callconv(.c) <ReturnType>
```

#### Semantics

- **ABI Selection:** `<CallingConventionExpr>` evaluates at `comptime` to `std.lang.CallingConvention` (`lib/std/lang.gig`):
  - `.auto`: Gig's default internal calling convention (allows register/ABI freedom for `static` functions).
  - `.c`: Target platform C ABI (default for `extern fn` and `export fn`).
  - `.@"inline"`: Forces compile-time inlining (equivalent to `inline fn`).
  - `.naked`: Emits zero prologue or epilogue (used in `lib/std/start.gig` `_start` and `lib/std/Io/fiber.gig` context switching; only `asm` is permitted inside).
  - Target-specific variants (`.x86_64_sysv`, `.x86_64_win`, `.aarch64_aapcs`, etc.).
- **Strict Type Checking (`Sema.zig:29330`):** Function pointers with different calling conventions do not implicitly coerce to one another.

#### Translation into C Code

In `src/codegen/c.zig` (`1774-1805`), `src/codegen/c/type.zig` (`947`), and `lib/gig.h` (`202-209`):
- `.auto` and `.c`: Emit standard C function signatures with no extra attribute.
- `.@"inline"`: Inlined in `Sema` before C codegen.
- `.naked`: Emits `zig_naked_decl` on forward declarations and `zig_naked` (`__attribute__((naked))` / `__declspec(naked)`) on definitions, and omits the trailing `return;` statement (`c.zig:3460`).
- Target-specific conventions: Emit `zig_callconv(cc)` (`__attribute__((cc))` on GCC/Clang, `__cc` on MSVC).

---

### 8.4 `linksection`

#### Syntax

ELF / Mach-O / COFF object section attribute (`parseLinkSection` in `src/frontend/Parse.zig:728, 831, 2758`):
```gig
fn bootEntry() linksection(".text.boot") callconv(.naked) noreturn { ... }
pub export const header linksection(".rodata.hdr") = Header{ ... };
```
*(Valid on `fn` declarations and global `const` declarations; rejected on local `const` bindings and `fn` types in `AstGen.zig:1659, 3491`.)*

#### Semantics

- `<Expr>` must evaluate at `comptime` to a byte slice (`[]u8` / string literal) naming the target object section where the function or constant data will be emitted.

#### Translation into C Code

- **`zig_linksection` / `zig_linksection_fn` (`src/codegen/c.zig:2382, 2497, 2663`, `lib/gig.h:317-324`):**
  - Global data emits `zig_linksection("<section>")` and functions emit `zig_linksection_fn("<section>")`, expanding to `__attribute__((section("<section>")))` on GCC/Clang (and `#pragma section` + `__declspec(allocate(...))` on MSVC).

---

### 8.5 `asm`

#### Syntax

Extended or basic inline assembly expression (`parseAsmExpr` in `src/frontend/Parse.zig:2581`):
```gig
asm [volatile] (
    <TemplateStringExpr>
    [: [ [<out_ident>] "<constraint>" (<target_ident> | -> <ReturnTypeExpr>), ... ]
    [: [ [<in_ident>] "<constraint>" (<InputExpr>), ... ]
    [: <ClobbersStructExpr> ]]]
)
```
Global module-level assembly is written inside a container-level `comptime` block:
```gig
comptime {
    asm (".globl custom_sym\n...");
}
```

#### Semantics

- **Gated by `unsafe` (`src/Sema.zig:15480`):** Every `asm` expression inside a function calls `sema.requireUnsafe(block, src, "inline assembly")`. Using `asm` outside `unsafe { ... }` or `unsafe fn` is a compile error (`"inline assembly requires an 'unsafe' block or 'unsafe fn'"`).
- **Value-Returning `-> Type` Outputs:** Because Gig has no `var` locals to mutate via output lvalues, inline assembly in Gig idiomatically uses the `-> <Type>` return-output form (up to one `-> <Type>` output, or `void` when no `->` output is present):
  ```gig
  pub unsafe fn syscall1(nr: usize, arg1: usize) usize {
      return asm volatile ("syscall"
          : [ret] "={rax}" (-> usize),
          : [nr] "{rax}" (nr),
            [arg1] "{rdi}" (arg1),
          : .{ .rcx = true, .r11 = true, .memory = true });
  }
  ```
- **Volatile & Clobbers:** `asm volatile` (or an `asm` with zero outputs) cannot be dead-code eliminated or hoisted; `<ClobbersStructExpr>` declares clobbered registers, condition codes (`.cc = true`), and memory barriers (`.memory = true`).

#### Translation into C Code

- **Module-level `asm` (`src/codegen/c.zig:2147`):** Emits top-level `__asm("<template>");` at file scope.
- **Function-level `asm` (`src/codegen/c.zig:5050-5165`):**
  - Emits GCC/Clang extended inline assembly `__asm [volatile] ("<template>" : <outputs> : <inputs> : <clobbers>);`.
  - Explicit hardware-register constraints such as `"={rax}"` or `"{rdi}"` are translated into GCC local register-pinned variables (`uintptr_t t0 __asm("rax"); uintptr_t const t1 __asm("rdi") = a1;`) and `"=r"` / `"r"` operands so C compilers lacking Zig's `{reg}` constraint syntax accept the generated C cleanly!

---

### 8.6 `test`

#### Syntax

Container-level unit test declaration (`expectTestDecl` in `src/frontend/Parse.zig:609`):
```gig
test "<test description>" {
    ...
}

test <identifier> {
    ...
}

test {
    ...
}
```

#### Semantics

- **Zero-Cost in Production Builds:** `test` blocks are parsed in all files (so syntax errors inside `test` blocks are still caught!) but are semantically analyzed and compiled **only** when building in test mode (`gig test ...`).
- **Test Function Signature & Ownership Safety:**
  - Each reachable `test` block compiles as an implicit safe function returning `anyerror!void` (`std.lang.TestFn` in `lib/std/lang.gig:1373` holds `{ name: []u8, func: &fn () anyerror!void }`).
  - `try` inside a `test` block propagates any failure error directly to the test runner.
  - Full Gig safety rules apply inside `test` bodies: `const`-only bindings, `unique` automatic `deinit` drops at block end, `must_consume` checks, borrow/region escape checking, and `unsafe` gating (use `unsafe { ... }` inside a `test` when testing raw pointers or FFI).
  - When `std.testing.allocator` is used, the test runner (`lib/compiler/test_runner.gig`) calls `std.heap.checkTestAllocator()` after each test and fails the test on any leaked allocation or invalid free.

#### Translation into C Code

- **Normal (`gig build-exe` / `gig build-obj`) `-ofmt=c` builds:** `test` blocks are completely omitted from the generated C file.
- **Test (`gig test ... -ofmt=c`) builds:** Each discovered `test` block is emitted as an ordinary C function returning the `!void` error-union struct:
  ```c
  static zig_E_void root_test_0(void) {
      /* test body + automatic gig_drop cleanups */
      return (zig_E_void){ .error = 0u };
  }
  ```
  and registered by function pointer (`&root_test_0`) in the static `TestFn` slice table driven by the test runner's `main`.

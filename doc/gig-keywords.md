# Gig New Keywords Reference (vs. Original Zig `0.17.1`)

Gig (forked from Zig `0.17.1` in `src/frontend/tokenizer.zig`) introduces **12 new reserved keywords** to enforce compile-time memory safety, affine ownership, deep immutability, lexical arenas, structured stackful concurrency, guaranteed tail calls, and an explicit `unsafe` boundary—without a garbage collector, mutable references (`&mut`), global mutable state, or lifetime sigils:

| Keyword | Category | Role in Gig |
|---|---|---|
| `unique` | Type qualifier | Marks an affine, exclusively owned type (`unique T`) |
| `move` | Prefix operator | Explicitly transfers ownership of an affine value (`move x`, `..move xs`) |
| `with` | Primary expression | Update-first functional field update consuming a `unique` struct (`with(move s, .{ ... })`) |
| `freeze` | Prefix expression | Permanently seals a `unique T` value into a deeply immutable `frozen T` (`freeze(move x)`) |
| `frozen` | Type qualifier | Transitive deep-immutability type qualifier (`frozen T`), safe to share across tasks; auto-borrows on `&T` method calls |
| `region` | Block & `fn` clause | Scoped lexical arena (`region r { ... }`) and return-lifetime annotation (`region(a, b.*)`) |
| `scope` | Block expression | Structured concurrency nursery (`scope { ... }` / `scope(io) { ... }`) |
| `spawn` | Prefix operator | Spawns a child fiber or OS thread inside an enclosing `scope` (`spawn f(args)`) |
| `join` | Prefix operator | Consumes a task handle, tuple of handles, or `[N]Task(R)` array and awaits results (`join task`, `join .{ a, b }`) |
| `tail` | Return modifier | Guaranteed $O(1)$-stack tail-call return (`tail return f(args)`) |
| `unsafe` | Block, expr & `fn` modifier | Unlocks raw pointers, FFI, inline `asm`, and unchecked casts (`unsafe { ... }`, `unsafe(expr)`, `unsafe fn`) |
| `raw` | Pointer modifier | Declares unchecked mutable or `const` raw pointers (`*raw T`, `[*]raw T`, `[]raw T`) |

*(Note: Gig deliberately has **no** `mut` keyword and no safe mutable references. It removes 5 original Zig keywords—`threadlocal`, `anyframe`, `nosuspend`, `resume`, and `suspend`—along with C pointers `[*c]T`, while keeping **41 keywords inherited from Zig `0.17.1`** including function-local `var` (`53` reserved keywords total). None of the 12 new keywords may be used as plain identifiers; escape them with `@"..."`, e.g. `@"join"`. See [zig-keywords.md](zig-keywords.md) and [gig-migration.md](gig-migration.md).)*

---

## How Gig Lowers Keywords to C Code

Understanding C translation requires looking at Gig's multi-stage pipeline:
1. **Frontend (`src/frontend/Parse.zig`, `src/frontend/AstGen.zig`):** Parses surface syntax and emits extended `Gir` instructions (`gig_unique_type`, `gig_move`, `gig_region_begin`, `gig_scope_begin`, `gig_spawn`, `gig_drop`, etc.), expanding LIFO scope-exit cleanups onto every control-flow exit edge.
2. **Type System & `Sema` (`src/Sema.zig`, `src/InternPool.zig`):** Resolves `unique`/`frozen`/`raw`/`unsafe` types, enforces `Block.unsafe_ctx`, expands `with(...)`, and emits runtime calls to `std.lang.Scope` / `Task` alongside annotated `Air` safety markers.
3. **Post-`Sema` Safety Checker (`src/Gig/Check.zig`):** Verifies affine moves, partial moves, shared-borrow exclusivity, `freeze` alias freedom, lexical `region` escapes, `scope`/`spawn`/`join` lifetimes, and `tail return` safety, and allocates runtime drop flags for conditionally moved values.
4. **Post-Check Lowering (`src/Gig/Lower.zig`):** Strips compile-time markers, rewrites `gig_drop` into `deinit` calls (with optional `bool` drop-flag guards), lowers `region` blocks to inline stack-first arenas, and rewrites self-tail-recursive `tail return` calls into `Air.loop` + `Air.repeat`.
5. **C Backend (`src/codegen/c.zig`, `src/codegen/c/type.zig`, `lib/gig.h`):** Emits C11-compatible source code (`-ofmt=c`) including `gig.h`. By this stage, `unique`, `frozen`, `unsafe`, and `region(...)` annotations are completely erased from C types.

---

## 1. Ownership, Affine Moves & Functional Updates

### 1.1 `unique`

#### Syntax

Prefix unary type qualifier in `parseTypeExpr` (`src/frontend/Parse.zig`):
```gig
unique <TypeExpr>
```
Examples: `unique Connection`, `unique Buffer`, `!unique Packet`, `?unique Box(u32)`.

#### Semantics

- **Affine Exclusive Ownership:** `unique T` represents sole ownership of a `T` value (`InternPool.Key.GigQual.unique`). `Sema.girGigQualifierType` rejects `unique` on scalars and vectors (`int`, `comptime_int`, `float`, `comptime_float`, `bool`, `@Vector`), safe `&T` references, `*raw T` pointers, `[]T` slices, and function types. Any struct, tuple, array, optional, or error union containing a `unique` (or otherwise affine) element becomes **affine** (`Type.isAffine`) and cannot be implicitly copied.
- **Permitted Operations:**
  - **Immutable shared borrow (`&T`):** A `unique T` bound to a `const` or local `var` can be borrowed read-only via `&val` or auto-borrowed in method calls (`val.inspect()` where `fn inspect(self: &T)`), provided no move, `freeze`, reassignment, or drop occurs while the borrow is live. Borrowing an unnamed owned temporary (`makeOwned().inspect()`, `(&makeOwned()).field`) without binding or moving it is rejected (`"an owned temporary of type '...' is only borrowed and would never be destroyed; bind it to a 'const'"`).
  - **Transfer (`move`) & Owned Local `var`s:** Ownership is transferred to a new binding, call argument, array spread (`..move arr`), or return value, transitioning the old binding to `moved`. On a local `var v: unique T`, `move v` leaves `v` in the moved state until reinitialized by a whole-variable assignment `v = next;`; overwriting a live owned `var` drops its previous value first.
  - **Functional update (`with`)** or **Deep sealing (`freeze`)**.
- **Deterministic Scope-Exit Drops, `.wipe_on_drop`, & Linear Types (`src/Sema.zig`, `src/Gig/Lower.zig`):**
  - **Automatic destructors (`deinit`):** If `T` defines `pub fn deinit(self: unique T) void`, `AstGen` and `Sema` schedule an automatic `gig_drop` on every scope-exit path (normal fallthrough, `break`, `return`, `try` error propagation, and `var` overwrite) in strict reverse declaration order, unless the binding was already moved. Structs/tuples without their own `deinit`, optionals, error unions, arrays, and tagged unions recursively drop their owned fields/payloads.
  - **Zeroing on drop (`.wipe_on_drop`, `F11`):** Non-`packed` structs and unions without `deinit` may declare `struct(.wipe_on_drop) { ... }` or `union(..., .wipe_on_drop) { ... }`. `Lower.emitWipePlace` volatile-zeros pointer-backed `const` and `var` stack slots on drop and before `var` overwrite (after running destructors of any owned fields; plain `struct(.wipe_on_drop)` remains copyable, while unnamed rvalue temporaries/parameters without a local slot are not wiped).
  - **An owned value of an interior-mutable type is one object.** A `const` binding or a parameter is a value, and `&x` gives the address of a slot that holds it. For an owned value whose type holds `.interior_mutable` state in place, methods that take `&self` write that slot. The compiler therefore treats the slot as the value from the first `&x` on: a second name of the value shares the slot, the destructor runs on what the slot holds, and every instruction that hands the value on (`move`, a `return`, an argument, a field of a literal) reads the slot at that point (`Sema.gig_owner_slots`, `Check.Flags.reloads`). A value that is not owned is copied as the value it was bound with: a copy of a `const` of a copyable interior-mutable type does not include later writes through `&self`.
  - **Linear `.must_consume` types (`F14`):** If `T` (or an owned field) declares `.must_consume` in its container header (`struct(.must_consume) { ... }`, `packed struct(u32, .must_consume)`, `enum(.must_consume)`, `union(..., .must_consume)`, or file-root `struct(.must_consume);`; the deprecated body constant `pub const must_consume = true;` emits a warning and fails `-Werror`), silently dropping an unmoved `unique T` at scope exit or overwriting an unconsumed `var` is a compile error; it must be explicitly consumed (e.g., `conn.close(io)`).
- **Owned Values Are Tracked As Instructions (`src/Sema.zig` `gigOwnComptimeValue`):** `Check.zig` tracks AIR instructions, so every owned value in run-time code has to be one.
  - An owned value that is known at compile time (`const t: unique Token = .{ .id = 1 };`) is wrapped in a `gig_move` where it enters run-time code. It then has one owner like any other value: a second use is *"use of moved unique value"* and its destructor runs once.
  - An owned value cannot be passed to a `comptime` parameter and cannot be the value of a `comptime` field: every read of such a parameter or field would be another owner of the same value.
  - An owned value cannot be read out of memory that is known at compile time. `s[0]`, `p[1]` or `p.field` through a slice or a pointer that was made at compile time is rejected like the same read at run time (*"cannot move or copy unique value … through a shared reference"*); Sema would fold the read, and every read would be a new owner. A capture by value in a `switch` on such memory (`switch (p.*) { .a => |v| …, .b => |*r| … }`) is the same read and is rejected in the same way. Fields that are not owned can be read through such a pointer, and a payload can be captured by pointer.
  - The slot of an owned `const` is a run-time slot, also when its initializer is a `comptime` expression: `const a, const b = comptime .{ make(1), make(2) };` gives two run-time constants, each with one owner.
  - A default value of a field with an owned type is evaluated once, at compile time. Each struct literal that leaves the field out gets its own copy and owns it, as if the initializer were written in the literal.
  - A `unique` struct, union or enum must have a size at run time. A value of an owned type without fields, or with only zero-bit fields, is rejected (*"has no size at run time, so its ownership cannot be tracked; give the type a field"*), so a token type needs one field such as `pad: u8 = 0`. An array of such values (`[1]unique Token`) is rejected in the same way. `unique void` and `[0]unique T` have nothing to track and stay valid. For the same reason an owned value cannot share a struct or a tuple with compile-time-only data: a value of `struct { p: unique P, T: type }` is known at compile time everywhere, and it is rejected where it enters run-time code (*"also holds compile-time-only data, so its ownership cannot be tracked at run time"*). Keep the owned part in a value of its own. A tuple literal such as `.{ make(1), u32 }` is not affected (its `type` element is a `comptime` field), and such a struct can still be looked at through a pointer that was made at compile time.

#### Translation into C Code

- **Zero-overhead type erasure:** `CType.lowerInner` (`src/codegen/c/type.zig`) and `fieldLocation` (`src/codegen/c.zig`) call `unwrapGigQual(zcu)`. `unique T` generates the **exact same C type and ABI layout** as `T`, and `!unique T` shares the exact same C error-union struct as `!T` (including tuples containing `unique` elements).
- **Destructor elaboration:** `Gig/Lower.zig` replaces live `gig_drop` instructions with direct `Air.call`s to `T.deinit` (or `if` / loop guards for composite optionals, error unions, tagged unions, and arrays).

```gig
// Gig
const Buf = struct {
    ptr: *raw u8,
    pub fn deinit(self: unique Buf) void { ... }
};

pub fn example(b: unique Buf) void {
    const local = move b;
} // `local` is still live here -> `Buf.deinit` inserted
```
```c
/* Generated C (simplified) */
void example(example_Buf a0) {
    Buf_deinit(a0);
    return;
}
```

---

### 1.2 `move`

#### Syntax

Prefix unary operator in `parsePrefixExpr` (`src/frontend/Parse.zig`), with the same precedence as `try` and `&`:
```gig
move <PrefixExpr>
```
*(Implicit `move` sugar: In `src/frontend/AstGen.zig`, `moveIfBindingIdent` automatically wraps a bare identifier in `.gig_move` when used directly as a `return` value, `break` value, `spawn` call argument, or `join` operand, or when passed to an affine function parameter.)*

#### Semantics

- **Place State Transition:** Emits `Gir.Inst.Extended.gig_move` -> `Air.Inst.Tag.gig_move` (at `comptime` or inside `@TypeOf`, `move` is a pure identity operation). `Gig/Check.zig` Pass A tracks every allocation/parameter place across `initialized | moved | maybe_moved | empty`:
  - Consuming a place transitions it to `moved` (or marks a parent struct partially moved when moving `move s.field`; disjoint sibling fields like `&s.a` and `move s.b` do not conflict).
  - Reading, borrowing, or moving an already `moved` or `maybe_moved` place is a compile error.
  - Moving a place while **any** overlapping shared borrow (`&T` or `[]T`) is still live is a compile error.
  - Moving an outer affine binding inside a `while`/`for` loop body is rejected on the loop back-edge check (*"value moved in previous iteration"*).
- **Conditional Moves & Drop Flags:**
  - If a value with a `deinit` destructor is moved in only one arm of an `if` or `switch`, its merged state becomes `maybe_moved`. `Check.zig` allocates a 1-byte runtime drop flag for each place that is dropped on its own (the binding, or each owned field of a struct without `deinit`) and requires every consumer of a flagged place, and of a place that encloses it, to write an explicit `move`.
  - **A store is a consumer.** Storing an owned value into a result location moves it: in `const x: unique T = if (c) .{ ... } else b;` the `else` arm copies `b` into `x`, so `b` is moved on one path only and the arm must be written `else move b`. (`Sema` records the slots that it creates only to take an address in `gig_spill_allocs`; a store into such a slot stays an alias.)
  - **A second name is not a move, and a destructor sets no flag.** `const b = a;`, a by-value capture (`if (opt) |v|`, `switch (u) { .x => |v| ... }`) and destructuring (`const x, const y = pair;`) give the value a second name; it is destroyed when the block of that name ends. That is fine when it happens on every path, as with a second name in the block of the first one, or with `if (opt) |v|` directly in that block when the payload is one owned value (on the other path `opt` is `null`). A payload that is a struct is destroyed field by field under the capture and then again with `opt`, so its capture always needs `if (move opt) |v|`. It is a compile error when the value is destroyed under the second name on some paths and is still alive on others (*"…is destroyed on some control-flow paths before its scope ends, because it is bound to another name in an inner block…"*), or in a loop that it was created outside of (*"…created outside the loop is destroyed inside it…"*). Typical cases are a second name inside an `if` or a loop body, and a `switch` on a union in which only some prongs capture an owned payload. Write the transfer instead: `const b = move a;`, `const v = move h.buf;`, `if (move opt) |v|`, `switch (move u)`, `const x, const y = move pair;`.
  - **A value that is destroyed as a whole must be whole.** A struct with `deinit`, an optional, a tagged union and an error union are destroyed by one drop. On a path where a part of such a value was moved out (`move o.p`), or destroyed under a capture or another second name, that drop would destroy the part again. `Check.zig` records this per path (`PathState.parted`), because after a join the place states cannot tell it: a part also counts as moved where the whole value was moved. The drop is then an error, also when another path moves the whole value (*"cannot move a field out of a value …: it has a destructor ('deinit') that needs the whole value"*, *"a part of a value … is destroyed on some control-flow paths before the value itself…"*). Take the whole value first: `if (move opt) |pair| take(move pair.a);`.
  - If a `must_consume` linear value is moved on only some paths without being consumed on the others, compilation fails immediately.

#### Translation into C Code

- **Unconditional `move` (zero instructions):** In `Gig/Lower.zig`, `gig_move` maps the instruction's `Air.Inst.Index` directly to its operand in `forward_map` and removes the instruction. In C, **no extra copy, wrapper, or statement is emitted**—the underlying C local or argument variable is passed directly.
- **Conditional `move` (stack `bool` drop flag):** When `Check.zig` assigns a drop flag (`Lower.zig`), the function prologue allocates `bool flag = false;`, the `move` site becomes `flag = true;` (one store for each flag when the `move` covers several flagged fields), and the scope-exit drop checks `!flag` before calling `deinit`:

```gig
// Gig
pub fn maybeConsume(cond: bool, b: unique Buf) void {
    if (cond) {
        take(move b);
    }
}
```
```c
/* Generated C (simplified) */
void maybeConsume(bool a0, Buf a1) {
    bool t0;           /* synthesized drop flag */
    bool t1;
    t0 = false;
    if (a0) {
        t0 = true;     /* lowered from `move b` */
        take(a1);
        goto zig_block_0;
    }
zig_block_0:;
    t1 = t0;           /* lowered from conditional `gig_drop` */
    t0 = false;
    if (t1) goto zig_block_1;
    Buf_deinit(a1);
zig_block_1:;
    return;
}
```

---

### 1.3 `with`

#### Syntax

Primary functional-update expression in `parsePrimaryExpr` (`src/frontend/Parse.zig`), allowing an optional trailing comma:
```gig
with(<TargetExpr>, <UpdatesExpr>)
with(<TargetExpr>, <UpdatesExpr>,)
```
Example: `const s1 = with(move s0, .{ .count = s0.count + 1, .active = true });`

#### Semantics

- **Update-First Functional Struct Update (`F7`):** `with` updates fields of an owned struct by evaluating `<UpdatesExpr>` **first** (left-to-right), then consuming `<TargetExpr>` and returning a reconstructed `unique` struct (`AstGen.gigWithExpr` + `Sema.girGigUniqueUpdate` in `src/Sema.zig`).
  - Because `<UpdatesExpr>` runs *before* `<TargetExpr>` is moved, update expressions may freely read or borrow `<TargetExpr>` (`with(move s, .{ .count = s.count + 1 })`) as long as no borrow of `<TargetExpr>` escapes inside the resulting struct.
  - If an update expression exits early via `try` or `return`, `<TargetExpr>` has not yet been moved and is cleaned up normally by its owning binding's drop scope.
- **Type Rules:**
  - `<TargetExpr>` must have type `unique S` where `S` is a non-tuple `struct` (consumed as an affine move by `Check.zig`; in safe code `S` must satisfy `Build` and `Change` invariants—not `.unsafe_init` and no raw pointers on external structs).
  - `<UpdatesExpr>` must evaluate to an anonymous struct literal `.{ .field = val, ... }` whose field names all exist on `S`; each updated field is coerced to `S`'s declared field type, and any replaced affine field on `<TargetExpr>` is dropped automatically.
  - Unmentioned fields are moved/copied directly from `<TargetExpr>` into the result.
  - If all resulting fields are `comptime`-known, `with` folds to a `comptime` aggregate constant.

#### Translation into C Code

- **Field-by-field struct reconstruction:** In-place storage reuse (FBIP) is not yet implemented for `with`. Instead, `Sema.girGigUniqueUpdate` (`src/Sema.zig`) lowers runtime `with(...)` directly to standard `Air`: an `alloc` of `S`, a `struct_field_ptr` + `store` for each runtime-bit field (selecting the new value from `<UpdatesExpr>` or the old field from `<TargetExpr>`), and a `load` of the new `S`.
- In `src/codegen/c.zig`, this emits a local C struct variable populated field-by-field:

```gig
// Gig
const State = struct { a: u32, b: u32 };

pub fn bump(s: unique State) unique State {
    return with(move s, .{ .a = 10 });
}
```
```c
/* Generated C (simplified) */
State bump(State a0) {
    State t0;          /* Air.alloc for reconstructed struct */
    State t1;
    t0.a = 10u;        /* updated field */
    t0.b = a0.b;       /* preserved field from `a0` */
    t1 = t0;
    return t1;
}
```

---

## 2. Deep Immutability

### 2.1 `freeze`

#### Syntax

Parenthesized prefix keyword expression in `parsePrefixExpr` (`src/frontend/Parse.zig`—parentheses are mandatory):
```gig
freeze(<Expr>)
```
Example: `const req = freeze(move raw_req);`

#### Semantics

- **Unique-to-Frozen Sealing (`Sema.girGigFreeze`):**
  - `<Expr>` **must** have a `unique T` type (passing a non-`unique` type or an already-`frozen` type is a compile error).
  - Consumes `<Expr>` (transitioning its source place to `moved`) and yields a value of type `frozen T`.
- **Zero-Alias Verification (`src/Gig/Check.zig`):**
  - `<Expr>` must be fully `initialized` (not moved or partially moved).
  - There must be **zero active overlapping borrows/loans** (`LoanSet.containsOverlap`) on `<Expr>` or any projection of it at the point of `freeze`. Once sealed, no writable handle to any transitively reachable memory can exist.

#### Translation into C Code

- **Zero-cost erasure or C pointer cast (`src/Gig/Lower.zig`):**
  - When freezing a value/aggregate type (`unique Struct` -> `frozen Struct`), `Lower.zig` forwards the operand in `forward_map` and deletes `gig_freeze`—emitting **zero C code**.
  - When freezing a runtime pointer-backed type, `Lower.zig` rewrites `gig_freeze` into `Air.ptr_cast`, which `src/codegen/c.zig` renders as a `const`-qualifying C cast (e.g., `(Request const *)t0`).

---

### 2.2 `frozen`

#### Syntax

Prefix unary type qualifier in `parseTypeExpr` (`src/frontend/Parse.zig`):
```gig
frozen <TypeExpr>
```
Examples: `frozen Request`, `frozen []u8`, `&frozen Config`.

#### Semantics

- **Transitive Deep Immutability (`Sema.projectFrozenType`):** Unlike `const` in Zig or C (which is shallow and stops at the first pointer indirection), `frozen T` (`InternPool.Key.GigQual.frozen`) is **transitively read-only**:
  - Projecting any struct field, array/slice element, optional/error-union payload, or pointer dereference from a `frozen` base automatically wraps any pointer- or `unique`-containing child type in `frozen`, sets `is_const = true` and `gig_flags.is_frozen = true` on derived pointers, and strips `unique` write capability.
  - Neither `move` (for mutation) nor `with` is permitted on projections through `frozen`. Coercing `frozen T` back to `unique T` is forbidden.
- **Copyable, Receiver Auto-Borrow (`F10`), & Concurrency-Safe (`Sync`-Verified):**
  - `frozen T` is **not** affine—it can be freely copied across bindings.
  - **Auto-borrow on method calls (`F10`, `Sema.fieldCallBind`):** Calling `fn inspect(self: &T)` on a `frozen T` value or `&frozen T` reference (`cfg.inspect()`) automatically borrows and coerces the receiver to `&T` without `(&cfg).inspect()` (`&T` does *not* coerce in reverse to `&frozen T`).
  - `frozen T` can be shared across concurrent `spawn` tasks (`Sema.gigValidateSpawnParamType`) without locks or atomic operations whenever `T` is `Sync` (no raw pointers and not `.interior_mutable` unless `T` declares `.unsafe_sync` / `.unsafe_sync_if_sync = Inner` / `.unsafe_sync_if_send = Inner` in its container header `F14`, or the `spawn` is inside `unsafe`).

#### Translation into C Code

- **Type-erased on values, `const` on pointers (`src/codegen/c/type.zig`):**
  - `CType.lowerInner` strips `frozen` via `unwrapGigQual(zcu)`, so `frozen Request` has the exact same C `struct` typedef as `Request`.
  - Any pointer or slice projected out of a `frozen` value has `ptr.flags.is_const == true`, lowering in C to `T const *` (or a slice struct whose `.ptr` field is `T const *`).

---

## 3. Lexical Lifetimes & Scoped Arenas

### 3.1 `region`

#### Syntax

`region` has **two** distinct grammatical forms (`src/frontend/Parse.zig`):

1. **Named lexical region block** (valid both as a block statement and as a labeled value-producing expression):
   ```gig
   region <identifier> {
       ...
   }

   const val = region <identifier> blk: {
       ...
       break :blk owned_result;
   };
   ```
2. **Function return-region annotation** (in `fn` prototypes, after `align`/`addrspace`/`linksection`/`callconv` and before `!`/return type, referencing up to the first 15 parameters):
   ```gig
   fn <name>(<params>) region() <ReturnType>
   fn <name>(a: []u8, b: &Holder) region(a, b.*) <ReturnType>
   ```

#### Semantics

1. **Named Region Block (`region name { ... }`):**
   - Runtime-only (rejected at `comptime`). Binds `<identifier>` as an immutable local constant of type `std.lang.Region` (`lib/std/lang.gig`)—a chunked arena providing `.alloc(T, n)`, `.create(T, val)` and `.dupe(T, slice)`. `dupe` copies the elements bit by bit, so it rejects an affine `T` at compile time (as `Allocator.dupe` does), and a copy of elements that are borrows keeps borrowing what they borrow.
   - `AstGen.gigRegionBlockExpr` registers a LIFO `.gig_region_end` cleanup on **every** exit path out of the block (normal completion, `break :blk val`, early `return`, or `try` error unwind).
   - **Escape checking (`src/Gig/Check.zig` Pass B):** Every reference/slice allocated from `<identifier>` is tagged with `.named_region = { region_id, depth }`. Returning such a reference from the function or breaking/storing it into an outer scope that outlives `region <identifier>`—including via a labeled `region r blk: { break :blk ...; }` result—is a compile error (*"borrowed value escapes lexical region (dangling reference)"*). Performing `tail return` inside an active `region` block is also rejected.
   - Outer regions **can** allocate values inside inner blocks and return them outward (e.g., `region conn { const id = parse: { ... break :parse try conn.dupe(u8, hdr); }; }`).
2. **Function Return-Region Annotation (`region(...)`):**
   - Encoded as `Gir.ReturnRegionDeps` (`direct: u15`, `deref: u15`, `is_explicit: bool`) on `InternPool.Key.FuncType`.
   - **Without `region(...)`:** If a function returns a borrowed type (`&T`, `[]T`, or a struct containing borrows), callers conservatively tie the result's lifetime to the **shortest** lifetime among all borrowed arguments.
   - **With `region(a, b.*)`:**
     - `a` (`direct` bit): The returned borrow may directly alias/slice parameter `a` (or allocate from `a` if `a` is a `std.lang.Region` handle).
     - `b.*` (`deref` bit): The returned borrow is copied out of `b`'s pointee (`pointeeValueOrigin`), decoupling its lifetime from a short-lived `&Holder` pointer `b` itself while keeping it tied to the lifetime of the data stored inside `b.*`. It stands for the borrows stored in `b.*`, never for a pointer into `b`'s own memory (that is `b`), and it adds nothing when the pointee type holds no borrow: `Allocator.dupe(T, m)` is `region(self, m.*)`, so a copy of bytes depends on the allocator only and a copy of slices also on what those slices borrow.
     - `region()` (empty): The returned borrow may only reference `.static` data, independent of all parameters.
   - Verified both inside the callee body (`Check.checkOriginValidAt`) and at every call site.
   - **The result type must be able to carry the dependency.** The checker attaches an origin to a value whose type holds a borrow (`&T`, `[]T`, a `Region`) or a task handle. A struct or union that holds a raw pointer and no borrow (a view that `unsafe` code made from a reference) has no origin, so a clause on a function that returns one would be ignored on both sides of the call and the view could outlive what it points to. Such a clause is a compile error (*"'region(...)' cannot tie a result of type … to a parameter"*), at the function and at a call through a function pointer type that carries the clause. Give the type a borrow field; a zero-length one is enough (`_borrowed: [0]&T = .{}`), and it is what `std.mem.OwnedSlice`, `std.lang.TaskWith` and `std.sync.LockToken` use. A result that holds no pointer at all (a generic `Key` that happens to be `u64`) and a bare raw pointer (every use of it is `unsafe`) are not affected.
   - **Function pointers & single-source coercion (`F12`, `Sema.coerceInMemoryAllowedFns`):** The clause is part of a function's type, and a pointer to the function carries it (`&pickA`, `&@TypeOf(pickA)`). When the return type can hold a borrow, a function coerces to a pointer type that carries a clause if:
     1. The function itself declares a `region(...)` clause listing no more than the pointer type's (a `.*` entry is also covered by a direct one), **or**
     2. **Unannotated single-source rule (`F12`):** The function has no `region(...)` clause, has **exactly one** parameter `p` (at index `< 15`) whose type can carry an origin (`Type.canCarryOrigin`: `containsBorrow` or `containsRawPtr`, `R1`), `p` is listed in the target pointer's `region(...)` (`R2`), and `p.*` is also listed whenever `p` transitively points to a borrow or raw pointer (`R3`).
     A pointer type without a clause accepts every function, and a call through it ties the result to all borrowed arguments. Two function pointers with different clauses have no common type, so `if (c) &pickA else &pickB` needs a result type. A function type expression carries its clause in the same way: `&fn (a: []u8, b: []u8) region(a) []u8` is the type of `&pickA`, and `region()` there accepts only functions whose result borrows from no argument. The clause names parameters, so the parameters of such a type need names (*"unknown parameter 'a' in return region annotation"*).

#### Translation into C Code

1. **Named Region Block -> Stack-First Inline Arena (`src/Gig/Lower.zig` + `lib/std/lang.gig`):**
   - `Lower.zig` rewrites `.gig_region_begin(id)` into a 16-byte-aligned **2,048-byte stack buffer** (`Air.alloc` of `[2048]u8 align(16)`) passed to `std.lang.Region.initInline(id, &buf, 2048)`. Small regions that fit in 2 KiB never invoke `mmap`; larger allocations overflow into `mmap` chunks managed by `Region.State`.
   - Every `.gig_region_end(id)` exit edge lowers to `std.lang.Region.deinit(handle)`, which unmaps any overflow chunks.
   ```gig
   // Gig
   pub fn work(input: []u8) usize {
       region scratch {
           const copy = scratch.dupe(u8, input) catch unreachable;
           return copy.len;
       }
   }
   ```
   ```c
   /* Generated C (simplified) */
   uintptr_t work(zig_S_slice_const_u8 a0) {
       zig_align(16) zig_A_2048_u8 t0;      /* 2 KiB inline stack chunk */
       std_lang_Region t1;
       zig_S_slice_const_u8 t2;
       /* region_begin */
       t1 = std_lang_Region_initInline(1u, &t0.array[0], 2048ull);
       t2 = /* scratch.dupe(u8, a0) ... */;
       /* region_end on return path */
       std_lang_Region_deinit(t1);
       return t2.len;
   }
   ```
2. **Function `region(...)` Annotation -> Completely Erased:**
   - `src/codegen/c/type.zig` ignores `func_type.return_region_deps`. `pub fn pick(a: []u8, b: []u8) region(a) []u8` emits the exact same C prototype as an unannotated function:
     ```c
     zig_S_slice_const_u8 pick(zig_S_slice_const_u8 a0, zig_S_slice_const_u8 a1);
     ```

---

## 4. Structured Concurrency

### 4.1 `scope`

#### Syntax

Block statement or labeled value-producing block expression in `expectScopeBlock` (`src/frontend/Parse.zig`), with an optional `<IoExpr>` argument:
```gig
scope {
    ...
}

scope(<IoExpr>) {
    ...
}

const val = scope(io) blk: {
    const t = spawn work(io);
    break :blk try join t; // targets the scope's own label: drains without canceling
};
```
*(Value-producing scopes: `break :blk value` targeting the `scope`'s own block label `scope(io) blk: { ... }` is a normal exit and **drains** remaining tasks without canceling. A `break :outer value` targeting a label outside the `scope`, a `return`, or an unhandled `try` error is an early exit that **cancels and then drains** the scope.)*

*(Ownership of `for` captures vs `catch` captures: across statement `for`, array-producing `for`, and fold `for`, capturing an owned (`unique` / `must_consume`) element by value requires moving a fixed-size array input (`for (move arr) |x| ...`), destructuring `arr` once and dropping unconsumed elements on iteration exit or early unwind; slices and references cannot yield owned elements by value — use `|*x|` in statement/fold `for` or index `&arr[i]` in array-producing `for`. By contrast, `catch |err|` binds only the plain error tag when no payload exists, carrying no ownership or borrow origin.)*

#### Semantics

- **Structured Task Nursery (`AstGen.gigScopeBlockExpr`, `Sema.girGigScopeBegin`):**
  - Runtime-only (compile error at `comptime`). Every `spawn` expression must be lexically enclosed by a `scope`.
  - **Execution models (`lib/std/lang.gig`):**
    - `scope { ... }` calls `std.lang.Scope.init()` and `Scope.enter(&scope)`: defaults to single-threaded **cooperative stackful fibers** (1 MiB guard-page-protected stacks switched via `std.Io.fiber.contextSwitch` at `join`, `std.lang.yieldNow()`, or scope exit), or inherits OS-thread mode if opened inside an already-parallel task.
    - `scope(io) { ... }` requires `io` to be a `std.Io` handle and calls `std.lang.Scope.initIo(io)` + `Scope.enter(&scope)`: if `io` is backed by `std.Io.Threaded`, spawns tasks onto OS threads (`clone` + `CLONE_SETTLS` + futexes on freestanding Linux, or `pthread_create` when linked with `-lc`, using pooled 256-slot `RangeBlock` guarded stack ranges and falling back cooperatively on OS resource exhaustion); also links external `io.requestCancel()` into the scope.
  - **Unskippable Cancel-and-Drain Barrier:** `AstGen` registers two LIFO scope-exit hooks:
    1. An early-exit hook (`gig_scope_cancel` -> `Scope.cancel(&scope)`), which atomically marks the scope canceled on **any** early exit that jumps out past the scope (`return`, `break`/`continue` to an outer label, or `try` error unwind). Unstarted tasks that own no destructors/`must_consume` values (`skippable == true`) are skipped; running tasks (and any nested inner `scope`s on the same flow or inside child tasks) observe `error.Canceled` at `std.lang.checkCancel()`. Normal fallthrough at the closing `}` — or `break :blk value` targeting the `scope`'s own block label `scope blk: { ... }` — omits `Scope.cancel` and drains remaining tasks to completion.
    2. An unconditional exit hook (`gig_scope_end` -> `Scope.drain(&scope)`), which runs/waits for **all** spawned tasks (running cooperative fallback tasks before blocking on OS threads) and releases their task blocks **before** any outer `defer`, `errdefer`, drop, or `region` cleanup executes.
  - **Checker Invariants (`src/Gig/Check.zig` Pass C & D):** Task handles carry a type-directed `TaskScopeOrigin` (`std.lang.TaskRef`) that propagates through function calls, structs, tuples, arrays, optionals, and error unions and is verified at scope exit, block breaks, stores, calls, and returns so handles can never escape their `scope` or be captured inside another `spawn`; borrows returned through `join` inherit the lifetimes/loans of the `spawn` arguments; memory borrowed by spawned tasks must strictly outlive `scope`; and `tail return` is forbidden inside `scope`. Finished fibers immediately return their pooled stack slots, and dropped unjoined `Task` handles mark their task detached (`TaskRef.deinit`) so long-lived scopes reclaim completed task blocks during execution.

#### Translation into C Code

- `Sema.zig` emits ordinary `Air` stack allocation and calls to `std.lang.Scope`, while `Gig/Lower.zig` strips the `gig_scope_begin` / `gig_scope_end` verification markers:

```gig
// Gig
pub fn runBoth(x: u32) !u32 {
    scope {
        const t = spawn fallibleWork(x);
        return try join t;
    }
}
```
```c
/* Generated C (simplified) */
zig_E_u32 runBoth(uint32_t a0) {
    std_lang_Scope t0;                 /* local Scope slot */
    std_lang_Task t1;
    zig_E_u32 t2;
    t0 = std_lang_Scope_init();
    t1 = std_lang_Scope_spawnTask__anon_1(&t0, (Tuple_u32){ .f0 = a0 });
    t2 = std_lang_Task_join(t1);
    if (t2.error) {                    /* error exit: cancel first, then drain */
        std_lang_Scope_cancel(&t0);
        std_lang_Scope_drain(&t0);
        return (zig_E_u32){ .error = t2.error };
    }
    std_lang_Scope_drain(&t0);         /* normal exit: drain all children */
    return (zig_E_u32){ .error = 0u, .payload = t2.payload };
}
```

---

### 4.2 `spawn`

#### Syntax

Prefix unary operator applied to a direct function call expression (`src/frontend/Parse.zig`, `src/frontend/AstGen.zig`):
```gig
spawn <CalleeExpr>(<Args...>)
```
Example: `const profile = spawn loadProfile(io, req);`

#### Semantics

- **Lexical Scope Requirement:** Compile error if used outside an active `scope { ... }` block or at `comptime`.
- **Callee Rules (`Sema.girGigSpawn`):** Supports ordinary, generic (`comptime T: type`), `anytype`, method (`obj.method(...)`), slice-returning, and `noreturn` functions as long as the instantiated callee is `comptime`-known (non-`inline`, non-`extern`). Spawning an `unsafe fn` requires an enclosing `unsafe` block or `unsafe fn`.
- **Strict Fail-Closed `Send` / `Sync` & Lifetime Safety (`Sema.gigValidateSpawnParamType` & `Check.zig` Pass C):**
  - Bare identifier arguments of affine types are implicitly moved (`moveIfBindingIdent`), and arguments receive full parameter result-location coercion (e.g. `spawn f(@intCast(x))`).
  - Task handles (`std.lang.TaskWith`) can never be captured inside another `spawn` (even wrapped in structs/optionals).
  - Every parameter passed to the spawned function is checked fail-closed for thread safety (`Send`, and `Sync` behind shared indirections or `frozen`):
    1. **Plain copyable `Send` value** with no unverified raw pointers (scalars, POD structs, `std.Io`);
    2. **Exclusively owned `unique T` value** transferred by `move` where `T` is `Send` (raw pointers inside `unique T` are rejected unless `T` declares `.unsafe_send` or `.unsafe_send_if_send = Inner` in its container header `F14`);
    3. **Deeply immutable `frozen T` or shared borrow `&T`/`[]T`** where `T` is `Sync` (no unfrozen affine state, no interior raw pointers and no `.interior_mutable` type unless `T` declares `.unsafe_sync`, `.unsafe_sync_if_sync = Inner`, or `.unsafe_sync_if_send = Inner`, such as `std.sync.Mutex(T)`) and whose backing region or stack allocation **strictly outlives** the enclosing `scope`.
  - **No borrowing mutable local `var`s (`C1`, `Check.zig`):** A spawned task **cannot** borrow a mutable local `var` (`spawn f(&my_var)` is rejected even when `my_var` is declared outside `scope`); pass a copy, `move` it, or bind an immutable `const` / `frozen` snapshot outside `scope`.
  - Container-level `const` declarations (`static: Sync`) and unnamed `comptime` static references (`.uav`) are checked under the same `Sync` discipline so non-thread-safe state (e.g. `Io.Writer.Fixed`, `Io.Writer.Discarding`) cannot reach spawned threads through globals without `unsafe`; `Sync` types with interior mutability (`interior_mutable` / `unsafeSync`) are placed in writable `.data`/`.bss` and never constant-folded.
  - **`.interior_mutable` alone is not `Sync`.** A type that is written through `&self` is shared between tasks, or declared as a container-level `const`, only if it also declares `.unsafe_sync` (or one of its conditional forms); otherwise the `spawn` or the declaration requires `unsafe` (*"sharing a value of interior-mutable type … across tasks requires an 'unsafe' block"*). This holds whether or not the type has a raw pointer field. A copy of such a value can be handed to a task.
  - **Fields of a concurrent interior-mutable type.** Outside the file that declares the type, reading a compound field and borrowing a plain field require `unsafe`, and a scalar field is read with an atomic load. These rules apply to a type that declares its markers in the header and to one that still uses the deprecated declarations in its body (`pub const interior_mutable = true;`, `pub unsafe fn unsafeSync() void {}`).
  - Non-`frozen` shared borrows of affine data fail with a compile error suggesting `freeze(move ...)`; raw pointers anywhere in a `spawn` argument (or types nested > 128 levels deep) require `unsafe`.
- **Return Handle, Borrow Origins & Skippability:**
  - Evaluates to `std.lang.TaskWith(ReturnType, must_join)`, an affine handle (`unsafe_init = true`) whose `TaskScopeOrigin` tracks `scope_id` across calls and containers and whose borrow origin records the lifetimes/loans of the `spawn` arguments for `join`. If `ReturnType` is `must_consume`, `must_join` is `true` so leaving the task unjoined is a compile error.
  - `Sema` computes `comptime skippable: bool` (`false` if any argument owns a `deinit` destructor or `must_consume` resource, ensuring owned arguments are never leaked even if the scope cancels before the task starts).

#### Translation into C Code

- `Sema.girGigSpawn` packs all runtime arguments into a synthesized tuple type `TupleArgs` and emits a monomorphized call to `std.lang.Scope.spawnTask(&scope, callee, skippable, must_join, args_tuple)` (`lib/std/lang.gig`). `Gig/Lower.zig` forwards `gig_spawn` directly to that call's return value.
- In C, `spawn f(a, b)` compiles to constructing the C tuple struct for `(a, b)` and calling the monomorphized C function `std_lang_Scope_spawnTask__anon_N(&t_scope, tuple_val)`—which `mmap`s a page-aligned `TaskHeader + Args + Result` block, stores `args`, links it onto `t_scope`, and (if `t_scope.parallel` is true) starts an OS thread or (if cooperative) queues it for lazy fiber execution.

---

### 4.3 `join`

#### Syntax

Prefix unary operator in `parsePrefixExpr` (`src/frontend/Parse.zig`):
```gig
join <PrefixExpr>
```
Examples:
```gig
const u = try join profile;
const a, const b = try join .{ spawn fetchA(io), spawn fetchB(io) };
const batch = try join (for (0..4) |i| spawn work(i));
```

#### Semantics

- **Single & Aggregate Affine Await (`F6`, `AstGen.gigJoinExpr`, `Sema.girGigJoin`):**
  - Runtime-only (compile error at `comptime`).
  - `<PrefixExpr>` may evaluate to:
    1. A single un-frozen `std.lang.TaskWith(R, ...)` handle -> returns `R`.
    2. A tuple of task handles (`.{ t0, t1, ... }`, up to `256` handles) -> evaluates the entire tuple **first** (so every `spawn` starts before index `0` is joined), joins handles in index order `0..k`, and returns `(R0, R1, ...)` — or `MergedError!(P0, P1, ...)` if any task returns an error union!
    3. A fixed-size array `[N]TaskWith(R, ...)` (`N <= 256`) -> evaluates the array first, joins elements `0..N` in order, and returns `[N]R` (or `E![N]P` when `R = E!P`). If an earlier handle returns an error, remaining handles in the tuple/array are still awaited/dropped cleanly in index order.
  - **`join` itself never cancels the scope:** Propagating an error out of `scope` via `try` triggers `Scope.cancel` + `Scope.drain`; catching the error inside `scope` (`join ... catch ...`) leaves sibling tasks un-canceled to drain normally.
  - Consumes every task handle by move (inserting an implicit `move` for bare identifiers); joining the same handle twice is rejected at compile time. For bounded-wave parallel map/reduce over arbitrary counts, see `std.Io.reduceWaves`.
  - At runtime (`TaskWith.@"join"` in `lib/std/lang.gig`), cooperative fiber tasks are started or driven via `Scope.joinLoop` (switching stacks on `yieldNow()` to run sibling tasks), while OS-thread tasks wait on the child thread's futex, copy out the result `R`, unlink, and unmap the task block.

#### Translation into C Code

- `Sema.girGigJoin` resolves the `"join"` method (`pub fn @"join"(self: unique @This()) R`) in the task handle's struct namespace and emits an ordinary `Air.call`.
- In `src/codegen/c.zig`, `join task` translates directly into a standard C function call passing the `TaskWith` struct by value:
  ```c
  t_res = std_lang_TaskWith__anon_N_join(t_task);
  ```

---

## 5. Guaranteed Tail Calls

### 5.1 `tail`

#### Syntax

Primary return statement/expression in `parsePrimaryExpr` (`src/frontend/Parse.zig`); `tail` **must** be followed immediately by `return` and a direct function call:
```gig
tail return <CalleeExpr>(<Args...>)
```
Example: `tail return sumTail(n - 1, acc + n);`

#### Semantics

- **Guaranteed $O(1)$-Stack Tail Calls:** Alongside function-local `var`, `while (cond) : (step)`, and `F3` fold `for (acc = init; ...)`, `tail return` provides verified zero-stack-growth tail recursion for state machines and recursive walks.
- **Compile-Time Safety Invariants (`AstGen.gigTailReturnExpr`, `Sema`, `Gig/Check.zig` Pass D):**
  1. Must appear inside a function body and **not** inside a `defer` or `errdefer`.
  2. **No pending frame cleanups:** Rejected inside an active `scope { ... }` or `region name { ... }`, or when any `defer` / `errdefer` is active in the current function.
  3. **No unmoved local owned resources (`gig_tail_drops`):** Between evaluating the last call argument and performing the call, `AstGen` emits tail-marked drop checks for all local bindings; if any binding with a `deinit` destructor or `must_consume` obligation has not yet been moved/consumed, `Check.zig` rejects the tail call (since destructors cannot run after a tail call reuses the stack frame).
  4. **No dangling local borrows:** Rejected if any call argument carries an origin referencing a local stack allocation of the current frame (`.local_stack`).
  5. **Backend support:** Self-tail calls work on **all** backends; tail calls to *other* functions are supported on the **C** and **LLVM** backends (and rejected with a compile error on native `x86_64`/`aarch64`/`wasm` backends).

#### Translation into C Code

Gig uses **two distinct C translations** depending on whether the tail call is self-recursive or cross-function:

1. **Self-Tail Recursion (`tail return sameFn(...)`) -> C Label + `goto` Loop:**
   - Before C codegen runs, `Gig/Lower.zig` (`setupSelfTailLoop` + `rewriteBody`) rewrites self-tail-recursive functions into mutable parameter stack slots (`Air.alloc`), a loop header (`Air.loop`), and parameter stores + `Air.repeat`.
   - `src/codegen/c.zig` (`airLoop` / `airRepeat`) emits a C label and `goto`, guaranteeing $O(1)$ stack space on **every** C compiler (even without `musttail`):
   ```gig
   // Gig
   pub fn sumTail(n: u64, acc: u64) u64 {
       if (n == 0) return acc;
       tail return sumTail(n - 1, acc + n);
   }
   ```
   ```c
   /* Generated C (simplified) */
   uint64_t sumTail(uint64_t a0, uint64_t a1) {
       uint64_t t0;   /* slot for `n` */
       uint64_t t1;   /* slot for `acc` */
       uint64_t t2;
       uint64_t t3;
       t0 = a0;
       t1 = a1;
   zig_loop_0:
       t2 = t0;
       t3 = t1;
       if (t2 == 0ull) return t3;
       t0 = t2 - 1ull;
       t1 = t3 + t2;
       goto zig_loop_0;
   }
   ```

2. **Cross-Function Tail Call (`tail return otherFn(...)`) -> `zig_always_tail return` (`__attribute__((musttail))`):**
   - Non-self tail calls reach `src/codegen/c.zig` (`airRet` -> `airCall` with `.always_tail`), which emits:
   ```c
   zig_always_tail return otherFn(t0, t1);
   ```
   - In `lib/gig.h`:
   ```c
   #if zig_has_attribute(musttail)
   #define zig_always_tail __attribute__((musttail))
   #else
   #define zig_always_tail zig_always_tail_unavailable
   #endif
   ```
   On Clang and GCC versions supporting `musttail`, this forces hardware tail-call frame reuse; on a C compiler lacking `musttail`, `zig_always_tail_unavailable` triggers a hard C compile error rather than silently overflowing the stack.

---

## 6. Explicit Unsafety & Raw Pointers

### 6.1 `unsafe`

#### Syntax

`unsafe` appears in **three** syntactic positions (`src/frontend/Parse.zig`):

1. **Unsafe block or delimited expression (`F8`):**
   ```gig
   unsafe {
       ...
   }

   const x = unsafe(raw_ptr.*);

   const y = unsafe blk: {
       ...
       break :blk res;
   };
   ```
   *(Note: Brace-less `unsafe expr` without parentheses is rejected with `"expected '{' or '(' after 'unsafe'"`; `gig fmt` preserves `unsafe(expr)` verbatim.)*
2. **Unsafe function declaration** (`unsafe` may precede or follow `extern`/`export`/`inline`/`noinline`):
   ```gig
   pub unsafe fn rawHelper(p: *raw u32) u32 { ... }
   unsafe extern "c" fn puts(s: [*:0]raw const u8) c_int;
   pub export unsafe fn entry() void { ... }
   ```
3. **Unsafe function type expression:**
   ```gig
   const Callback = &unsafe fn (*raw anyopaque) void;
   ```

#### Semantics

- **Lexical `unsafe_ctx` Boundary (`src/Sema.zig`):**
  - Entering an `unsafe { ... }` block or the body of an `unsafe fn` sets `Block.unsafe_ctx = true`; nested safe `fn` bodies reset `unsafe_ctx = false`.
  - `unsafe fn` sets `is_unsafe = true` on `InternPool.Key.FuncType`. A safe `fn` coerces to an `unsafe fn` pointer, **never** `unsafe fn` to safe `fn` (`Sema.coerceInMemoryAllowedFns`).
  - **Implicit drops disabled:** Inside an `unsafe` context (`Sema.girGigDrop`), automatic scope-exit `deinit` drops and `must_consume` drop checks are suppressed—`unsafe` code manages resource lifetimes manually (though affine move/borrow rules on safe types still run in `Check.zig`).
  - **No exemption for `@TypeOf`:** The operand of `@TypeOf` is analyzed with the `unsafe_ctx` of the code around it. An operation from the list below needs `unsafe` there as well, and so does everything the operand evaluates (a function it calls at `comptime`, a generic type it instantiates). The parameter types and the return type of an `unsafe fn` are outside the function's `unsafe` context, so `unsafe fn get(p: *raw const T) @TypeOf(p.*)` is rejected; name the type instead.
- **Operations Gated by `sema.requireUnsafe`:**
  - Calling or `spawn`ing an `unsafe fn` or `extern` function;
  - Dereferencing (`p.*`), writing through (`p.* = val`), indexing (`p[i]`), slicing (`p[a..b]`), or performing pointer arithmetic (`p + i`, `p - i`) on raw pointers (`*raw T`, `[*]raw T`, `[]raw T`), and capturing non-`unique` raw pointers in `spawn`;
  - Evaluating `undefined`;
  - Accessing fields of untagged or `extern` unions;
  - Inline assembly (`asm` / `asm volatile`);
  - Provenance/representation builtins: `@ptrFromInt`, `@intFromPtr`, `@ptrCast` (including Proposal 2's **`U1` raw door** `@ptrCast(&var_place)` to `*raw U` / `[*]raw U` / `[]raw U` / `?*raw U` without `@constCast`; bare `@constCast(&x)` on a safe reference without ending in `raw` is rejected even in `unsafe`, `W2`), `@volatileCast`, `@alignCast`, `@addrSpaceCast`, `@fieldParentPtr`, and `@bitCast` when either type contains pointers or `unique` values;
  - Raw memory & concurrency builtins: `@memcpy`, `@memmove`, `@memset`, `@atomicLoad`, `@atomicStore`, `@atomicRmw`, `@cmpxchgWeak`, `@cmpxchgStrong`;
  - Low-level/ABI builtins: `@export`, `@extern`, `@setRuntimeSafety(false)`, `@returnAddress`, `@frameAddress`, `@wasmMemorySize`, `@wasmMemoryGrow`, `@cVaArg`/`@cVaCopy`/`@cVaEnd` (`@cVaStart()` is permitted in safe variadic functions via `var ap = @cVaStart();`).
  - `@errorReturnTrace()` itself is not gated, but its result is `?*raw std.lang.StackTrace`: the trace lives in the frame of the nearest caller with a calling convention of its own (the program entry, a task entry, a function with `callconv`), the compiler knows no lifetime for it, and so every access through the pointer is a raw-pointer access. No expression has a mutable pointer type that is not raw.

#### Translation into C Code

- **`unsafe { ... }` -> Zero-cost C block:** `Sema.girGigUnsafeBlock` lowers the body as a normal `Air.block`. In `src/codegen/c.zig` (`lowerBlock`), it emits flat C statements followed by a jump target `zig_block_N:;` (if reachable) and assigns to a temporary local if the labeled block yields a value—no runtime check or wrapper function is generated.
- **`unsafe fn` -> Standard C function:** `CType.lowerInner` and `render_defs.zig` ignore `func_type.is_unsafe`. An `unsafe fn` compiles to an ordinary C function prototype/definition identical to a safe `fn`.
- **Guarded operations -> Direct C equivalents:** Raw pointer stores (`p.* = 7;`) emit `*a0 = 7u;`, pointer casts emit `(TargetType *)p`, and inline `asm` emits GCC/Clang `__asm`.

---

### 6.2 `raw`

#### Syntax

Pointer modifier keyword parsed in `parsePtrModifiers` (`src/frontend/Parse.zig`), mandatory on `*` and `[*]` pointers and optional on `[]` slices:
```gig
*raw T                  *raw const T
[*]raw T                [*]raw const T
[:sentinel]raw T        [:sentinel]raw const T
[]raw T                 []raw const T
```
`raw` can be combined in any order with `align(...)`, `addrspace(...)`, `allowzero`, and `volatile` (e.g., `*raw volatile u32`, `[*]align(16) raw u8`).  
*(Bare `*T`, `*const T`, `[*]T`, and `[*c]T` are syntax errors in Gig; safe single-item borrows must be spelled `&T`, and safe slices are spelled `[]T` where `[]const T` without `raw` is rejected as redundant.)*

#### Semantics

- **Unchecked Raw Pointer Capability (`gig_flags.is_raw = true`):**
  - **Mutability rule (`src/frontend/AstGen.zig:4150`, `src/Sema.zig:18713`):** Unlike safe `&T` and `[]T` (which are **always** deeply/shallowly `const`), `*raw T`, `[*]raw T`, and `[]raw T` are **mutable by default** (`is_const = false`) unless `const` is explicitly written (`*raw const T`, `[*]raw const T`, `[]raw const T`).
  - **Type-level vs. use-level gating:** Naming a `*raw T` type in struct fields (such as `Region.state: *raw State`), function parameters, or return types is legal in safe code so opaque handles can wrap raw pointers cleanly; actually dereferencing, mutating through, indexing, slicing, doing arithmetic on, or forging (`@ptrFromInt`) a raw pointer requires `unsafe`.
  - **No implicit safe/raw coercion (`Sema.coerceInMemoryAllowedPtrs`):** `*raw T` / `*raw const T` never implicitly coerces to or from `&T` (nor `[]raw T` to/from `[]T`); crossing the boundary requires `@ptrCast` inside `unsafe`.
  - **`U1`–`U3` Raw Door on Local `var` Places (`Sema.girGigVarPtrCast`):** Inside `unsafe`, `@ptrCast(&place)` (where `place` is a mutable local `var` or valid `.field`/`[i]` projection of a `var`) directly yields `*raw U`, `[*]raw U`, `[]raw U`, or optional `?*raw U` **without** `@constCast` (`U1`), counts as mutating the `var`, and still records a borrow loan on `place` in `Check.zig` while the raw pointer is live (`U2`). On a `const` binding, `@ptrCast(&const_x)` to mutable `*raw U` fails without `@constCast` (`U3`).
  - **Bypassed region tracking:** Raw pointers themselves carry no lexical region lifetime in `Gig/Check.zig` and allow arbitrary aliasing and mutation inside `unsafe` (note that safe sentinel indices `[N:s]T` remain read-only on `var` places even in `unsafe`).

#### Translation into C Code

In `src/codegen/c/type.zig` and `src/codegen/c/type/render_defs.zig`, `CType` lowers `raw` pointers directly to native C pointers and slice structs according to `is_const`, `is_volatile`, and pointer `size`:

| Gig Type | Generated C Type |
|---|---|
| `*raw T` | `T *` |
| `*raw const T` *(and safe `&T`)* | `T const *` |
| `*raw volatile T` | `T volatile *` |
| `[*]raw T` / `[*:0]raw T` | `T *` *(with `zig_nonstring` on non-NUL byte pointers)* |
| `[*]raw const T` | `T const *` |
| `[]raw T` | `struct { T *ptr; uintptr_t len; }` |
| `[]raw const T` *(and safe `[]T`)* | `struct { T const *ptr; uintptr_t len; }` |

```gig
// Gig
pub unsafe fn rawHelper(p: *raw u32, ro: *raw const u32) u32 {
    p.* = ro.* + 7;
    return p.*;
}
```
```c
/* Generated C (simplified) */
uint32_t rawHelper(uint32_t *a0, uint32_t const *a1) {
    uint32_t t0;
    uint32_t t1;
    t0 = *a1;
    *a0 = t0 + 7u;
    t1 = *a0;
    return t1;
}
```
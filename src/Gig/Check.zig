//! Gig Post-Sema Safety Verifier (Phases 4 & 5).
//!
//! Runs on every monomorphized runtime function's Annotated AIR immediately after
//! `Sema.analyzeFnBody` and before `Gig/Lower.zig` strips safety markers.
//!
//! Passes:
//!   Pass A: Place & Affine Move Analysis (use-after-move, branch merge, loop back-edge,
//!           borrow-vs-move and borrow-vs-freeze exclusivity)
//!   Pass B: Lexical Region & Borrow Escape Checker (named `region`, local stack allocs,
//!           shorter-lifetime call inference, explicit `region(a, b)` return verification)
//!   Pass C: Structured Concurrency Verifier (`scope` dominance, spawn capture lifetime
//!           >= enclosing scope lifetime, no escaping task handles, single-join affine tasks)
//!   Pass D: Guaranteed Tail-Call Safety Verifier (no active `scope`, no active `region`,
//!           no local stack references passed to `call_always_tail`)

const std = @import("std");
const Allocator = std.mem.Allocator;
const Air = @import("../Air.zig");
const InternPool = @import("../InternPool.zig");
const Sema = @import("../Sema.zig");
const Type = @import("../Type.zig");
const Zcu = @import("../Zcu.zig");

const Origin = union(enum) {
    /// Static comptime/global data (lives forever).
    static,
    /// Borrowed from one or more function parameters (bitmask of param indices 0..31).
    param_mask: u32,
    /// Reference to a local stack `alloc` at lexical block depth `depth`.
    local_stack: u32,
    /// Reference allocated inside named `region` with `region_id` at lexical depth `depth`.
    named_region: struct {
        region_id: u32,
        depth: u32,
    },
    /// Structured concurrency task handle belonging to `scope_id`.
    task_handle: u32,

    /// Combines two origins conservatively by selecting the shortest-lived (innermost) lifetime.
    fn merge(a: Origin, b: Origin) Origin {
        if (a == .static) return b;
        if (b == .static) return a;
        if (a == .task_handle) return a;
        if (b == .task_handle) return b;
        const a_depth: u32 = switch (a) {
            .static, .param_mask => 0,
            .local_stack => |d| d,
            .named_region => |r| r.depth,
            .task_handle => std.math.maxInt(u32),
        };
        const b_depth: u32 = switch (b) {
            .static, .param_mask => 0,
            .local_stack => |d| d,
            .named_region => |r| r.depth,
            .task_handle => std.math.maxInt(u32),
        };
        if (a == .param_mask and b == .param_mask) {
            return .{ .param_mask = a.param_mask | b.param_mask };
        }
        return if (a_depth >= b_depth) a else b;
    }
};

const PlaceState = enum {
    initialized,
    /// Moved out on every path that reaches this point.
    moved,
    /// Moved out on some paths only (e.g. consumed in one branch of an `if`). Reading such a
    /// place is an error just like a moved one, and it cannot be dropped or leak-checked.
    maybe_moved,
    /// An optional or error union that is known to hold no payload on this path (the `else` side of
    /// `if (opt) |v|`): it can still be read, but it owns nothing, so there is nothing to drop or consume.
    empty,

    fn join(a: PlaceState, b: PlaceState) PlaceState {
        if (a == b) return a;
        if ((a == .moved and b == .empty) or (a == .empty and b == .moved)) return .moved;
        if ((a == .initialized and b == .empty) or (a == .empty and b == .initialized)) return .initialized;
        return .maybe_moved;
    }
};

const BorrowRecord = struct {
    target_root: Air.Inst.Index,
    borrow_inst: Air.Inst.Index,
};

const RegionFrame = struct {
    region_id: u32,
    handle_inst: Air.Inst.Index,
    depth: u32,
};

const ScopeFrame = struct {
    scope_id: u32,
    depth: u32,
};

const PathState = struct {
    places: std.AutoHashMapUnmanaged(Air.Inst.Index, PlaceState) = .empty,
    /// Maps an `alloc` or SSA inst to the affine root it came from (for move/borrow tracking).
    aliases: std.AutoHashMapUnmanaged(Air.Inst.Index, Air.Inst.Index) = .empty,
    /// Active shared borrows (`&x`, field ptrs, slices) referencing an affine root.
    borrows: std.ArrayListUnmanaged(BorrowRecord) = .empty,
    /// Borrow/region origin of every pointer, slice, or aggregate containing borrows.
    origins: std.AutoHashMapUnmanaged(Air.Inst.Index, Origin) = .empty,
    /// Origin of the VALUE stored inside a stack `alloc` slot (distinct from the slot's own `.local_stack` address!).
    slot_origins: std.AutoHashMapUnmanaged(Air.Inst.Index, Origin) = .empty,
    /// Active named lexical regions in LIFO stack order.
    region_stack: std.ArrayListUnmanaged(RegionFrame) = .empty,
    /// Active structured concurrency scopes in LIFO stack order.
    scope_stack: std.ArrayListUnmanaged(ScopeFrame) = .empty,
    /// Current lexical block depth (1 = function root).
    depth: u32 = 1,

    fn clone(self: *const PathState, gpa: Allocator) Allocator.Error!PathState {
        var copy: PathState = .{ .depth = self.depth };
        errdefer copy.deinit(gpa);
        copy.places = try self.places.clone(gpa);
        copy.aliases = try self.aliases.clone(gpa);
        try copy.borrows.appendSlice(gpa, self.borrows.items);
        copy.origins = try self.origins.clone(gpa);
        copy.slot_origins = try self.slot_origins.clone(gpa);
        try copy.region_stack.appendSlice(gpa, self.region_stack.items);
        try copy.scope_stack.appendSlice(gpa, self.scope_stack.items);
        return copy;
    }

    fn deinit(self: *PathState, gpa: Allocator) void {
        self.places.deinit(gpa);
        self.aliases.deinit(gpa);
        self.borrows.deinit(gpa);
        self.origins.deinit(gpa);
        self.slot_origins.deinit(gpa);
        self.region_stack.deinit(gpa);
        self.scope_stack.deinit(gpa);
    }

    /// Takes over the place states of `other` for every place both states know about
    /// (used when `other` is the only path that reaches the merge point).
    fn adoptPlaces(self: *PathState, other: *const PathState) void {
        var it = self.places.iterator();
        while (it.next()) |kv| {
            if (other.places.get(kv.key_ptr.*)) |ps| kv.value_ptr.* = ps;
        }
    }

    /// Joins the place states of a second incoming path into `self`.
    fn joinPlaces(self: *PathState, other: *const PathState) void {
        var it = self.places.iterator();
        while (it.next()) |kv| {
            if (other.places.get(kv.key_ptr.*)) |ps| kv.value_ptr.* = kv.value_ptr.*.join(ps);
        }
    }

    fn mergeOrigins(self: *PathState, gpa: Allocator, other: *const PathState) Allocator.Error!void {
        var oit = other.origins.iterator();
        while (oit.next()) |kv| {
            if (self.origins.getPtr(kv.key_ptr.*)) |existing| {
                existing.* = Origin.merge(existing.*, kv.value_ptr.*);
            } else {
                try self.origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
            }
        }
        var soit = other.slot_origins.iterator();
        while (soit.next()) |kv| {
            if (self.slot_origins.getPtr(kv.key_ptr.*)) |existing| {
                existing.* = Origin.merge(existing.*, kv.value_ptr.*);
            } else {
                try self.slot_origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
            }
        }
    }

    /// Merges a path that joins a state which already holds the other paths' effects.
    fn mergeFrom(self: *PathState, gpa: Allocator, other: *const PathState) Allocator.Error!void {
        self.joinPlaces(other);
        try self.mergeOrigins(gpa, other);
    }

    fn resolveRoot(self: *const PathState, start: Air.Inst.Index) Air.Inst.Index {
        var cur = start;
        var steps: usize = 0;
        while (steps < 32) : (steps += 1) {
            if (self.aliases.get(cur)) |next| {
                if (next == cur) break;
                cur = next;
            } else break;
        }
        return cur;
    }

    fn isRegionActive(self: *const PathState, region_id: u32) bool {
        for (self.region_stack.items) |rf| {
            if (rf.region_id == region_id) return true;
        }
        return false;
    }

    fn isScopeActive(self: *const PathState, scope_id: u32) bool {
        for (self.scope_stack.items) |sf| {
            if (sf.scope_id == scope_id) return true;
        }
        return false;
    }

    fn activeRegionForHandle(self: *const PathState, inst: Air.Inst.Index) ?RegionFrame {
        const root = self.resolveRoot(inst);
        for (self.region_stack.items) |rf| {
            if (rf.handle_inst == inst or rf.handle_inst == root) return rf;
        }
        return null;
    }

    fn activeScopeDepth(self: *const PathState, scope_id: u32) ?u32 {
        for (self.scope_stack.items) |sf| {
            if (sf.scope_id == scope_id) return sf.depth;
        }
        return null;
    }
};

/// What the checker hands to lowering besides the verified AIR: the runtime drop flags it decided to need.
pub const Flags = struct {
    /// Number of flags (each guards one place that is moved on some paths only).
    count: u32 = 0,
    /// `gig_move` marker -> index of the flag it must set.
    moves: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,

    pub fn deinit(f: *Flags, gpa: Allocator) void {
        f.moves.deinit(gpa);
    }
};

const FieldKey = struct {
    parent: Air.Inst.Index,
    index: u32,
};

const BlockTarget = struct {
    block_inst: Air.Inst.Index,
    target_depth: u32,
    active_regions_at_entry: []const u32,
    active_scopes_at_entry: []const u32,
    merged_origin: Origin = .static,
    exit_state: ?PathState = null,
};

const LoopTarget = struct {
    loop_inst: Air.Inst.Index,
    repeat_state: ?PathState = null,
};

const Checker = struct {
    pt: Zcu.PerThread,
    sema: *Sema,
    root_block: *Sema.Block,
    func_index: InternPool.Index,
    func_ty: Type,
    return_region_deps: u32,
    air: Air,
    gpa: Allocator,
    arena: Allocator,
    /// Exact instruction position in linear traversal order for last-use borrow liveness.
    last_use_order: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
    inst_order: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
    block_targets: std.ArrayListUnmanaged(BlockTarget) = .empty,
    loop_targets: std.ArrayListUnmanaged(LoopTarget) = .empty,
    /// Number of runtime `arg` instructions seen so far (for parameter index mapping).
    param_indices: std.AutoHashMapUnmanaged(Air.Inst.Index, u5) = .empty,
    /// Tracks which instructions are spawned task handles.
    task_handles: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
    /// Every instruction that consumed a place (for places that end up needing a drop flag).
    consumers: std.AutoHashMapUnmanaged(Air.Inst.Index, std.ArrayListUnmanaged(Air.Inst.Index)) = .empty,
    /// Places that need a runtime drop flag -> flag index.
    flag_of_place: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
    /// The type of each flagged place, for diagnostics.
    flag_place_ty: std.ArrayListUnmanaged(Type) = .empty,
    flags: *Flags,
    /// Canonical place id of every `struct_field_ptr*` instruction (all pointers to the same
    /// field of the same parent place share one id, so moving `a.x` twice is detected).
    ptr_place: std.AutoHashMapUnmanaged(Air.Inst.Index, Air.Inst.Index) = .empty,
    /// (parent place, field index) -> canonical field place id.
    field_canon: std.AutoHashMapUnmanaged(FieldKey, Air.Inst.Index) = .empty,
    /// Field place -> the place it is a projection of.
    place_parent: std.AutoHashMapUnmanaged(Air.Inst.Index, Air.Inst.Index) = .empty,
    /// Place -> its known field projections (for partial-move detection on whole-value uses).
    place_children: std.AutoHashMapUnmanaged(Air.Inst.Index, std.ArrayListUnmanaged(Air.Inst.Index)) = .empty,

    fn srcLoc(c: *const Checker) Zcu.LazySrcLoc {
        return .{
            .baseline = c.root_block.src_baseline,
            .offset = Zcu.LazySrcLoc.Offset.nodeOffset(.zero),
        };
    }

    fn fail(c: *Checker, comptime fmt: []const u8, args: anytype) Sema.CompileError {
        return c.sema.fail(c.root_block, c.srcLoc(), fmt, args);
    }

    fn precomputeOrder(c: *Checker, body: []const Air.Inst.Index, counter: *u32) Allocator.Error!void {
        const tags = c.air.instructions.items(.tag);
        const datas = c.air.instructions.items(.data);
        for (body) |inst| {
            const ord = counter.*;
            counter.* += 1;
            try c.inst_order.put(c.arena, inst, ord);
            try c.recordOperandUses(inst, ord);
            switch (tags[@backingInt(inst)]) {
                .block => {
                    const sub = c.air.extraData(Air.Block, datas[@backingInt(inst)].ty_pl.payload);
                    const sub_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[sub.end..][0..sub.data.body_len]);
                    try c.precomputeOrder(sub_body, counter);
                },
                .dbg_inline_block => {
                    const sub = c.air.unwrapDbgBlock(inst);
                    try c.precomputeOrder(sub.body, counter);
                },
                .loop => {
                    const sub = c.air.extraData(Air.Block, datas[@backingInt(inst)].ty_pl.payload);
                    const sub_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[sub.end..][0..sub.data.body_len]);
                    try c.precomputeOrder(sub_body, counter);
                },
                .cond_br => {
                    const extra = c.air.extraData(Air.CondBr, datas[@backingInt(inst)].pl_op.payload);
                    const then_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.then_body_len]);
                    const else_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end + extra.data.then_body_len ..][0..extra.data.else_body_len]);
                    try c.precomputeOrder(then_body, counter);
                    try c.precomputeOrder(else_body, counter);
                },
                .@"try", .try_cold => {
                    const extra = c.air.extraData(Air.Try, datas[@backingInt(inst)].pl_op.payload);
                    const err_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.body_len]);
                    try c.precomputeOrder(err_body, counter);
                },
                .try_ptr, .try_ptr_cold => {
                    const extra = c.air.extraData(Air.TryPtr, datas[@backingInt(inst)].ty_pl.payload);
                    const err_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.body_len]);
                    try c.precomputeOrder(err_body, counter);
                },
                .switch_br, .loop_switch_br => {
                    const sb = c.air.unwrapSwitch(inst);
                    var it = sb.iterateCases();
                    while (it.next()) |case| {
                        try c.precomputeOrder(case.body, counter);
                    }
                    try c.precomputeOrder(it.elseBody(), counter);
                },
                else => {},
            }
        }
    }

    fn noteUse(c: *Checker, ref: Air.Inst.Ref, ord: u32) Allocator.Error!void {
        if (ref.toIndex()) |idx| {
            const gop = try c.last_use_order.getOrPut(c.arena, idx);
            if (!gop.found_existing or ord > gop.value_ptr.*) {
                gop.value_ptr.* = ord;
            }
        }
    }

    fn recordOperandUses(c: *Checker, inst: Air.Inst.Index, ord: u32) Allocator.Error!void {
        const tags = c.air.instructions.items(.tag);
        const datas = c.air.instructions.items(.data);
        const data = datas[@backingInt(inst)];
        switch (tags[@backingInt(inst)]) {
            .load,
            .gig_move,
            .gig_freeze,
            .gig_join,
            .bit_cast,
            .bit_cast_safe,
            .ptr_cast,
            .optional_payload,
            .optional_payload_ptr,
            .optional_payload_ptr_set,
            .wrap_optional,
            .unwrap_errunion_payload,
            .unwrap_errunion_err,
            .unwrap_errunion_payload_ptr,
            .unwrap_errunion_err_ptr,
            .wrap_errunion_payload,
            .wrap_errunion_err,
            .errunion_payload_ptr_set,
            .slice_ptr,
            .slice_len,
            .ptr_slice_len_ptr,
            .ptr_slice_ptr_ptr,
            .array_to_slice,
            .array_to_vector,
            .int_cast,
            .int_cast_safe,
            .trunc,
            .fptrunc,
            .fpext,
            .float_from_int,
            .int_from_float,
            .int_from_float_optimized,
            .int_from_float_safe,
            .int_from_float_optimized_safe,
            .int_from_ptr,
            .ptr_from_int,
            .error_cast,
            .error_from_int,
            .int_from_error,
            .union_from_enum,
            .struct_field_ptr_index_0,
            .struct_field_ptr_index_1,
            .struct_field_ptr_index_2,
            .struct_field_ptr_index_3,
            .get_union_tag,
            .not,
            .clz,
            .ctz,
            .popcount,
            .byte_swap,
            .bit_reverse,
            .abs,
            .splat,
            .error_set_has_value,
            .addrspace_cast,
            => try c.noteUse(data.ty_op.operand, ord),

            .ret,
            .ret_safe,
            .ret_load,
            .is_null,
            .is_non_null,
            .is_null_ptr,
            .is_non_null_ptr,
            .is_err,
            .is_non_err,
            .is_err_ptr,
            .is_non_err_ptr,
            .is_named_enum_value,
            .tag_name,
            .error_name,
            .sqrt,
            .sin,
            .cos,
            .tan,
            .exp,
            .exp2,
            .log,
            .log2,
            .log10,
            .floor,
            .ceil,
            .round,
            .trunc_float,
            .neg,
            .neg_optimized,
            .cmp_lte_errors_len,
            .set_err_return_trace,
            .c_va_end,
            => try c.noteUse(data.un_op, ord),
            .br => try c.noteUse(data.br.operand, ord),

            .store,
            .store_safe,
            .add,
            .add_optimized,
            .add_safe,
            .add_wrap,
            .add_sat,
            .sub,
            .sub_optimized,
            .sub_safe,
            .sub_wrap,
            .sub_sat,
            .mul,
            .mul_optimized,
            .mul_safe,
            .mul_wrap,
            .mul_sat,
            .div_float,
            .div_float_optimized,
            .div_trunc,
            .div_trunc_optimized,
            .div_floor,
            .div_floor_optimized,
            .div_ceil,
            .div_ceil_optimized,
            .div_exact,
            .div_exact_optimized,
            .rem,
            .rem_optimized,
            .mod,
            .mod_optimized,
            .bit_and,
            .bit_or,
            .xor,
            .shl,
            .shl_exact,
            .shl_sat,
            .shr,
            .shr_exact,
            .cmp_lt,
            .cmp_lte,
            .cmp_eq,
            .cmp_gte,
            .cmp_gt,
            .cmp_neq,
            .cmp_lt_optimized,
            .cmp_lte_optimized,
            .cmp_eq_optimized,
            .cmp_gte_optimized,
            .cmp_gt_optimized,
            .cmp_neq_optimized,
            .max,
            .min,
            .array_elem_val,
            .slice_elem_val,
            .ptr_elem_val,
            .memcpy,
            .memmove,
            .memset,
            .memset_safe,
            .set_union_tag,
            => {
                try c.noteUse(data.bin_op.lhs, ord);
                try c.noteUse(data.bin_op.rhs, ord);
            },

            .struct_field_ptr, .agg_field_val => {
                const sf = c.air.extraData(Air.StructField, data.ty_pl.payload).data;
                try c.noteUse(sf.struct_operand, ord);
            },
            .slice_elem_ptr,
            .ptr_elem_ptr,
            .slice,
            .ptr_add,
            .ptr_sub,
            .add_with_overflow,
            .sub_with_overflow,
            .mul_with_overflow,
            .shl_with_overflow,
            => {
                const bin = c.air.extraData(Air.Bin, data.ty_pl.payload).data;
                try c.noteUse(bin.lhs, ord);
                try c.noteUse(bin.rhs, ord);
            },
            .aggregate_init => {
                const ty = data.ty_pl.ty;
                const zcu = c.pt.zcu;
                const len = ty.arrayLen(zcu);
                const elems: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[data.ty_pl.payload..][0..len]);
                for (elems) |e| try c.noteUse(e, ord);
            },
            .call, .call_always_tail, .call_never_tail, .call_never_inline => {
                const extra = c.air.extraData(Air.Call, data.pl_op.payload);
                try c.noteUse(data.pl_op.operand, ord);
                const args: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.args_len]);
                for (args) |a| try c.noteUse(a, ord);
            },
            .gig_spawn => {
                const extra = c.air.extraData(Air.GigSpawn, data.ty_pl.payload);
                try c.noteUse(extra.data.callee, ord);
                const args: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.args_len]);
                for (args) |a| try c.noteUse(a, ord);
            },
            .cond_br, .@"try", .try_cold => try c.noteUse(data.pl_op.operand, ord),
            .try_ptr, .try_ptr_cold => {
                const extra = c.air.extraData(Air.TryPtr, data.ty_pl.payload).data;
                try c.noteUse(extra.ptr, ord);
            },
            .switch_br, .loop_switch_br => {
                const sb = c.air.unwrapSwitch(inst);
                try c.noteUse(sb.operand, ord);
            },
            else => {},
        }
    }

    fn originOf(c: *const Checker, state: *const PathState, ref: Air.Inst.Ref) Origin {
        const idx = ref.toIndex() orelse return .static;
        if (state.origins.get(idx)) |o| return o;
        const root = state.resolveRoot(idx);
        if (state.origins.get(root)) |o| {
            // An `alloc`'s `.local_stack` origin only applies to pointer/slice values
            // (taking the address of the slot), never to by-value loads/wraps/moves.
            if (o == .local_stack and c.air.typeOf(ref, &c.pt.zcu.intern_pool).zigTypeTag(c.pt.zcu) != .pointer) {
                return .static;
            }
            return o;
        }
        if (c.task_handles.get(idx)) |sid| return .{ .task_handle = sid };
        return .static;
    }

    /// Canonical place of `ref`: the canonical field place for field pointers, else the alias root.
    fn placeOf(c: *const Checker, state: *const PathState, idx: Air.Inst.Index) Air.Inst.Index {
        if (c.ptr_place.get(idx)) |p| return p;
        return state.resolveRoot(idx);
    }

    /// Returns the canonical place for field `index` of `parent`, registering it on first use.
    fn fieldPlace(c: *Checker, parent: Air.Inst.Index, index: u32, first_inst: Air.Inst.Index) Allocator.Error!Air.Inst.Index {
        const gop = try c.field_canon.getOrPut(c.gpa, .{ .parent = parent, .index = index });
        if (gop.found_existing) return gop.value_ptr.*;
        gop.value_ptr.* = first_inst;
        try c.place_parent.put(c.gpa, first_inst, parent);
        const kids = try c.place_children.getOrPut(c.gpa, parent);
        if (!kids.found_existing) kids.value_ptr.* = .empty;
        try kids.value_ptr.append(c.gpa, first_inst);
        return first_inst;
    }

    fn isMoved(state: *const PathState, place: Air.Inst.Index) bool {
        if (state.places.get(place)) |ps| return ps == .moved or ps == .maybe_moved;
        return false;
    }

    fn hasMovedDescendant(c: *const Checker, state: *const PathState, place: Air.Inst.Index) bool {
        const kids = c.place_children.get(place) orelse return false;
        for (kids.items) |kid| {
            if (isMoved(state, kid) or c.hasMovedDescendant(state, kid)) return true;
        }
        return false;
    }

    /// True if `a` and `b` are the same place or one is a projection of the other.
    fn placesOverlap(c: *const Checker, a: Air.Inst.Index, b: Air.Inst.Index) bool {
        var cur = a;
        while (true) {
            if (cur == b) return true;
            cur = c.place_parent.get(cur) orelse break;
        }
        cur = b;
        while (true) {
            if (cur == a) return true;
            cur = c.place_parent.get(cur) orelse break;
        }
        return false;
    }

    fn isTrackedPlace(c: *const Checker, state: *const PathState, place: Air.Inst.Index) bool {
        var cur = place;
        while (true) {
            if (state.places.contains(cur)) return true;
            cur = c.place_parent.get(cur) orelse return false;
        }
    }

    const UseKind = enum {
        /// The whole value is read, moved or borrowed: no part of it may have been moved out.
        whole,
        /// A field of the value is being projected: only the value itself (or an enclosing
        /// value) may not have been moved; sibling fields moved earlier are fine.
        projection,
    };

    fn checkNotMovedKind(c: *Checker, state: *const PathState, ref: Air.Inst.Ref, comptime kind: UseKind) Sema.CompileError!void {
        const idx = ref.toIndex() orelse return;
        const root = c.placeOf(state, idx);
        const raw_ty = c.air.typeOf(ref, &c.pt.zcu.intern_pool);
        const ty = if (raw_ty.zigTypeTag(c.pt.zcu) == .pointer) raw_ty.childType(c.pt.zcu) else raw_ty;
        var cur = root;
        while (true) {
            if (isMoved(state, cur)) {
                if (c.task_handles.contains(cur)) {
                    return c.fail("task handle has already been joined (use after move)", .{});
                }
                if (cur != root) {
                    return c.fail("use of a field of a moved unique value (the enclosing value of type '{f}' was moved)", .{ty.fmt(c.pt.zcu)});
                }
                return c.fail("use of moved unique value of type '{f}'", .{ty.fmt(c.pt.zcu)});
            }
            cur = c.place_parent.get(cur) orelse break;
        }
        if (kind == .whole and c.hasMovedDescendant(state, root)) {
            return c.fail("use of partially moved unique value of type '{f}': a field of it was moved out earlier", .{ty.fmt(c.pt.zcu)});
        }
    }

    fn checkNotMoved(c: *Checker, state: *const PathState, ref: Air.Inst.Ref) Sema.CompileError!void {
        return c.checkNotMovedKind(state, ref, .whole);
    }

    fn checkNotMovedProjection(c: *Checker, state: *const PathState, ref: Air.Inst.Ref) Sema.CompileError!void {
        return c.checkNotMovedKind(state, ref, .projection);
    }

    fn checkNoLiveBorrow(c: *Checker, state: *const PathState, root: Air.Inst.Index, cur_inst: Air.Inst.Index, comptime action: []const u8) Sema.CompileError!void {
        const cur_ord = c.inst_order.get(cur_inst) orelse return;
        for (state.borrows.items) |br| {
            if (!c.placesOverlap(br.target_root, root)) continue;
            if (c.last_use_order.get(br.borrow_inst)) |last_ord| {
                if (last_ord > cur_ord) {
                    return c.fail("cannot {s} unique value while a shared borrow is still active", .{action});
                }
            }
        }
    }

    fn propagateBorrows(c: *Checker, state: *PathState, src_ref: Air.Inst.Ref, derived_inst: Air.Inst.Index) Allocator.Error!void {
        const src_idx = src_ref.toIndex() orelse return;
        // Propagate any existing borrow records attached to `src_idx` onto `derived_inst`.
        const cur_len = state.borrows.items.len;
        for (0..cur_len) |i| {
            const br = state.borrows.items[i];
            if (br.borrow_inst == src_idx) {
                try state.borrows.append(c.gpa, .{
                    .target_root = br.target_root,
                    .borrow_inst = derived_inst,
                });
            }
        }
    }

    fn consumeIfAffine(c: *Checker, state: *PathState, ref: Air.Inst.Ref, cur_inst: Air.Inst.Index, comptime action: []const u8) Sema.CompileError!void {
        const idx = ref.toIndex() orelse return;
        const zcu = c.pt.zcu;
        const ty = c.air.typeOf(ref, &zcu.intern_pool);
        const is_task = c.task_handles.contains(idx);
        if (!is_task and !ty.isAffine(zcu)) return;

        try c.checkNotMoved(state, ref);
        const root = c.placeOf(state, idx);
        try c.checkNoLiveBorrow(state, root, cur_inst, action);
        try state.places.put(c.gpa, root, .moved);
        const gop = try c.consumers.getOrPut(c.gpa, root);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (gop.value_ptr.items) |known| {
            if (known == cur_inst) break;
        } else try gop.value_ptr.append(c.gpa, cur_inst);
    }

    fn checkOriginValidAt(
        c: *Checker,
        origin: Origin,
        dest_depth: u32,
        active_regions: []const u32,
        active_scopes: []const u32,
        is_fn_return: bool,
    ) Sema.CompileError!void {
        switch (origin) {
            .static => {},
            .param_mask => |mask| {
                if (is_fn_return and c.return_region_deps != 0) {
                    if ((mask & ~c.return_region_deps) != 0) {
                        return c.fail("returned borrow depends on parameter not listed in function's 'region(...)' annotation", .{});
                    }
                }
            },
            .local_stack => |alloc_depth| {
                if (is_fn_return or alloc_depth > dest_depth) {
                    return c.fail("reference to local stack allocation escapes its enclosing scope", .{});
                }
            },
            .named_region => |nr| {
                if (is_fn_return) {
                    return c.fail("borrowed value escapes lexical region (dangling reference)", .{});
                }
                for (active_regions) |rid| {
                    if (rid == nr.region_id) return;
                }
                return c.fail("borrowed value escapes lexical region (dangling reference)", .{});
            },
            .task_handle => |sid| {
                if (is_fn_return) {
                    return c.fail("task handle cannot escape its enclosing 'scope' block", .{});
                }
                for (active_scopes) |asid| {
                    if (asid == sid) return;
                }
                return c.fail("task handle cannot escape its enclosing 'scope' block", .{});
            },
        }
    }

    /// Folds the end state of one non-diverging arm into the merge state: the first arm replaces the
    /// pre-branch place states, later arms join with them.
    fn joinArm(c: *Checker, state: *PathState, arm: *const PathState, first: bool) Allocator.Error!void {
        if (first) state.adoptPlaces(arm) else state.joinPlaces(arm);
        try state.mergeOrigins(c.gpa, arm);
    }

    /// Records that the optional / error union `ref` is known to hold no payload on this path.
    fn markEmpty(c: *Checker, state: *PathState, ref: Air.Inst.Ref) Allocator.Error!void {
        const idx = ref.toIndex() orelse return;
        if (!c.air.typeOf(ref, &c.pt.zcu.intern_pool).isAffine(c.pt.zcu)) return;
        const place = c.placeOf(state, idx);
        if (state.places.getPtr(place)) |ps| {
            if (ps.* == .initialized) ps.* = .empty;
        }
    }

    /// Turns a proven-unnecessary marker into a no-op so later passes never see it.
    fn eraseMarker(c: *Checker, inst: Air.Inst.Index) void {
        c.sema.air_instructions.items(.tag)[@backingInt(inst)] = .dbg_empty_stmt;
        c.sema.air_instructions.items(.data)[@backingInt(inst)] = .{ .no_op = {} };
    }

    fn checkBody(c: *Checker, body: []const Air.Inst.Index, state: *PathState) Sema.CompileError!bool {
        const zcu = c.pt.zcu;
        const ip = &zcu.intern_pool;
        const tags = c.air.instructions.items(.tag);
        const datas = c.air.instructions.items(.data);

        for (body) |inst| {
            const tag = tags[@backingInt(inst)];
            const data = datas[@backingInt(inst)];
            switch (tag) {
                .arg => {
                    const param_idx = data.arg.zir_param_index;
                    if (std.math.cast(u5, param_idx)) |pi| {
                        try c.param_indices.put(c.arena, inst, pi);
                        const ty = data.arg.ty;
                        if (ty.isAffine(zcu)) {
                            try state.places.put(c.gpa, inst, .initialized);
                        }
                        if (ty.containsBorrow(zcu)) {
                            try state.origins.put(c.gpa, inst, .{ .param_mask = @as(u32, 1) << pi });
                        }
                    }
                },

                .alloc => {
                    try state.origins.put(c.gpa, inst, .{ .local_stack = state.depth });
                    const elem_ty = data.ty.childType(zcu);
                    if (elem_ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                    }
                },

                .ret_ptr => {
                    // Caller-supplied destination storage outlives the function.
                    try state.origins.put(c.gpa, inst, .static);
                },

                .store, .store_safe => {
                    const dst_ptr = data.bin_op.lhs;
                    const val_ref = data.bin_op.rhs;
                    // When AstGen/Sema spills an immutable `const` SSA value into a fresh local `alloc`
                    // (e.g. so `val.method()` or `&val.field` can take its address), treat the alloc as
                    // an alias of the original SSA value rather than consuming it as a move.
                    const is_const_spill = blk: {
                        const d_idx = dst_ptr.toIndex() orelse break :blk false;
                        const v_idx = val_ref.toIndex() orelse break :blk false;
                        if (tags[@backingInt(d_idx)] != .alloc) break :blk false;
                        const v_tag = tags[@backingInt(v_idx)];
                        if (v_tag == .gig_move or v_tag == .gig_freeze) break :blk false;
                        break :blk true;
                    };
                    if (is_const_spill) {
                        const d_idx = dst_ptr.toIndex().?;
                        const v_idx = val_ref.toIndex().?;
                        const v_root = state.resolveRoot(v_idx);
                        try state.aliases.put(c.gpa, d_idx, v_root);
                        if (c.air.typeOf(val_ref, ip).isAffine(zcu) and !state.places.contains(v_root)) {
                            try state.places.put(c.gpa, v_root, .initialized);
                        }
                    } else {
                        try c.consumeIfAffine(state, val_ref, inst, "move");
                    }
                    if (dst_ptr.toIndex()) |dst_idx| {
                        try c.propagateBorrows(state, val_ref, dst_idx);
                        const val_origin = c.originOf(state, val_ref);
                        // Record the origin of the VALUE stored inside `dst_idx` separately
                        // from `dst_idx`'s own `.local_stack` address origin.
                        if (state.slot_origins.getPtr(dst_idx)) |existing| {
                            existing.* = Origin.merge(existing.*, val_origin);
                        } else if (val_origin != .static) {
                            try state.slot_origins.put(c.gpa, dst_idx, val_origin);
                        }
                        if (val_ref.toIndex()) |val_idx| {
                            if (!is_const_spill and c.air.typeOf(val_ref, ip).isAffine(zcu)) {
                                try state.places.put(c.gpa, dst_idx, .initialized);
                            }
                            if (c.task_handles.get(val_idx)) |sid| {
                                try c.task_handles.put(c.arena, dst_idx, sid);
                                try state.places.put(c.gpa, dst_idx, .initialized);
                            }
                        }
                    }
                },

                .load => {
                    const ptr_ref = data.ty_op.operand;
                    try c.checkNotMoved(state, ptr_ref);
                    if (data.ty_op.ty.containsBorrow(zcu)) {
                        try c.propagateBorrows(state, ptr_ref, inst);
                    }
                    if (ptr_ref.toIndex()) |ptr_idx| {
                        const root = state.resolveRoot(ptr_idx);
                        if (data.ty_op.ty.isAffine(zcu)) {
                            // Destructured tuple/struct fields get independent affine places so
                            // moving one field (e.g. `raw_req`) does not falsely conflict with
                            // sibling fields (e.g. `conn1`).
                            const place_id = c.ptr_place.get(ptr_idx) orelse root;
                            try state.aliases.put(c.gpa, inst, place_id);
                            if (!state.places.contains(place_id)) {
                                try state.places.put(c.gpa, place_id, .initialized);
                            }
                        }
                        if (c.task_handles.get(ptr_idx)) |sid| {
                            try c.task_handles.put(c.arena, inst, sid);
                            try state.aliases.put(c.gpa, inst, root);
                        }
                        // Propagate the origin of the VALUE stored inside `ptr_idx` (preserving
                        // `.named_region`/`.param_mask`, while clearing `ptr_idx`'s own `.local_stack` address).
                        const loaded_origin = state.slot_origins.get(ptr_idx) orelse
                            state.slot_origins.get(root) orelse blk: {
                            const o = c.originOf(state, ptr_ref);
                            break :blk if (o == .local_stack) Origin.static else o;
                        };
                        try state.origins.put(c.gpa, inst, loaded_origin);
                    }
                },

                .gig_move => {
                    const src_ref = data.ty_op.operand;
                    try c.consumeIfAffine(state, src_ref, inst, "move");
                    const res_ty = data.ty_op.ty;
                    if (res_ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                    }
                    const orig = c.originOf(state, src_ref);
                    if (orig != .static) try state.origins.put(c.gpa, inst, orig);
                },

                .gig_freeze => {
                    const src_ref = data.ty_op.operand;
                    try c.consumeIfAffine(state, src_ref, inst, "freeze");
                    const orig = c.originOf(state, src_ref);
                    if (orig != .static) try state.origins.put(c.gpa, inst, orig);
                },

                .gig_drop => {
                    const extra = c.air.extraData(Air.GigDrop, data.pl_op.payload).data;
                    const operand_ref = data.pl_op.operand;
                    const is_must = extra.kind == Air.GigDrop.must_consume;
                    const raw_ty = c.air.typeOf(operand_ref, ip);
                    const ty = if (extra.operand_is_ptr != 0) raw_ty.childType(zcu) else raw_ty;
                    const idx = operand_ref.toIndex() orelse {
                        c.eraseMarker(inst);
                        continue;
                    };
                    const place = c.placeOf(state, idx);
                    if (!isMoved(state, place) and c.hasMovedDescendant(state, place)) {
                        if (is_must) {
                            return c.fail("unique value of type '{f}' must be consumed as a whole, but a field of it was moved out", .{ty.fmt(zcu)});
                        }
                        return c.fail("cannot move a field out of a value of type '{f}': it has a destructor ('deinit') that needs the whole value", .{ty.fmt(zcu)});
                    }
                    const place_state: PlaceState = state.places.get(place) orelse .initialized;
                    switch (place_state) {
                        .moved, .empty => c.eraseMarker(inst),
                        .maybe_moved => {
                            if (is_must) {
                                return c.fail("unique value of type '{f}' is moved on some control-flow paths but not on others; a 'must_consume' value has to be consumed on every path", .{ty.fmt(zcu)});
                            }
                            // A value with a destructor that is moved on some paths only is dropped under a
                            // runtime flag that the explicit moves set (see `Flags`).
                            const gop = try c.flag_of_place.getOrPut(c.gpa, place);
                            if (!gop.found_existing) {
                                gop.value_ptr.* = c.flags.count;
                                c.flags.count += 1;
                                try c.flag_place_ty.append(c.gpa, ty);
                            }
                            c.sema.air_extra.items[data.pl_op.payload + @typeInfo(Air.GigDrop).@"struct".field_names.len - 1] = gop.value_ptr.*;
                            c.sema.air_extra.items[data.pl_op.payload] = Air.GigDrop.conditional;
                            try state.places.put(c.gpa, place, .moved);
                        },
                        .initialized => {
                            if (is_must) {
                                return c.fail("unique value of type '{f}' is marked 'must_consume' but is still owned when its scope ends; pass it on with 'move' (e.g. to its close function)", .{ty.fmt(zcu)});
                            }
                            if (extra.in_tail != 0) {
                                return c.fail("cannot 'tail return' while a value of type '{f}' is still owned by this frame: its destructor would have to run after the call; move it into the call or end its scope first", .{ty.fmt(zcu)});
                            }
                            try c.checkNoLiveBorrow(state, place, inst, "drop");
                            try state.places.put(c.gpa, place, .moved);
                        },
                    }
                },

                .gig_region_begin => {
                    state.depth += 1;
                    const region_id = data.ty_pl.payload;
                    try state.region_stack.append(c.gpa, .{
                        .region_id = region_id,
                        .handle_inst = inst,
                        .depth = state.depth,
                    });
                    try state.origins.put(c.gpa, inst, .{ .named_region = .{
                        .region_id = region_id,
                        .depth = state.depth,
                    } });
                },

                .gig_region_end => {
                    const region_id = data.pl_op.payload;
                    var i: usize = state.region_stack.items.len;
                    while (i > 0) {
                        i -= 1;
                        if (state.region_stack.items[i].region_id == region_id) {
                            _ = state.region_stack.orderedRemove(i);
                            if (state.depth > 1) state.depth -= 1;
                            break;
                        }
                    }
                },

                .gig_scope_begin => {
                    state.depth += 1;
                    const scope_id = data.pl_op.payload;
                    try state.scope_stack.append(c.gpa, .{
                        .scope_id = scope_id,
                        .depth = state.depth,
                    });
                },

                .gig_scope_end => {
                    const scope_id = data.pl_op.payload;
                    var i: usize = state.scope_stack.items.len;
                    while (i > 0) {
                        i -= 1;
                        if (state.scope_stack.items[i].scope_id == scope_id) {
                            _ = state.scope_stack.orderedRemove(i);
                            if (state.depth > 1) state.depth -= 1;
                            break;
                        }
                    }
                },

                .gig_spawn => {
                    // The task was queued by an ordinary call of `std.lang.Scope.spawnTask` just before this
                    // marker: affine arguments were consumed when they were packed into its argument tuple.
                    // What is left to verify is where the task may read from and where its handle may go.
                    const extra = c.air.extraData(Air.GigSpawn, data.ty_pl.payload);
                    const scope_id = extra.data.scope_id;
                    const scope_depth = state.activeScopeDepth(scope_id) orelse {
                        return c.fail("'spawn' must appear inside an active 'scope' block", .{});
                    };
                    const args: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.args_len]);
                    for (args) |arg_ref| {
                        const arg_ty = c.air.typeOf(arg_ref, ip);
                        if (!arg_ty.isAffine(zcu) and !arg_ty.isFrozen(zcu) and arg_ty.containsBorrow(zcu)) {
                            // Central Concurrency-Lifetime Rule: any borrowed capture must outlive the scope!
                            const arg_origin = c.originOf(state, arg_ref);
                            switch (arg_origin) {
                                .static, .param_mask => {},
                                .local_stack => |d| if (d > scope_depth) {
                                    return c.fail("spawned task borrows local memory that does not outlive the enclosing 'scope' block", .{});
                                },
                                .named_region => |nr| if (nr.depth > scope_depth) {
                                    return c.fail("spawned task borrows memory from a region shorter than the enclosing 'scope' block", .{});
                                },
                                .task_handle => return c.fail("cannot capture a task handle inside another 'spawn'", .{}),
                            }
                        }
                    }
                    // The queued task's handle becomes this marker's value: an affine handle tied to `scope_id`.
                    try c.consumeIfAffine(state, extra.data.handle, inst, "move");
                    try c.task_handles.put(c.arena, inst, scope_id);
                    try state.places.put(c.gpa, inst, .initialized);
                    try state.origins.put(c.gpa, inst, .{ .task_handle = scope_id });
                },

                .gig_join => {
                    const task_ref = data.ty_op.operand;
                    try c.consumeIfAffine(state, task_ref, inst, "join");
                    if (data.ty_op.ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                    }
                },

                .call, .call_always_tail, .call_never_tail, .call_never_inline => {
                    const extra = c.air.extraData(Air.Call, data.pl_op.payload);
                    const callee_ref = data.pl_op.operand;
                    const args: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.args_len]);

                    // Pass D: Guaranteed Tail-Call Safety Verifier.
                    if (tag == .call_always_tail) {
                        if (state.scope_stack.items.len > 0) {
                            return c.fail("cannot perform guaranteed tail call inside an active 'scope' block", .{});
                        }
                        if (state.region_stack.items.len > 0) {
                            return c.fail("cannot perform guaranteed tail call inside an active 'region' block", .{});
                        }
                        for (args) |arg_ref| {
                            if (c.originOf(state, arg_ref) == .local_stack) {
                                return c.fail("cannot pass reference to local stack variable to a guaranteed tail call", .{});
                            }
                        }
                    }

                    // Determine callee's explicit `region(...)` return-dependency mask if present.
                    const callee_ty = c.air.typeOf(callee_ref, ip);
                    const explicit_deps = callee_ty.fnReturnRegionDeps(zcu);

                    var ret_origin: Origin = .static;
                    for (args, 0..) |arg_ref, arg_i| {
                        try c.checkNotMoved(state, arg_ref);
                        const arg_ty = c.air.typeOf(arg_ref, ip);
                        if (arg_ty.isAffine(zcu)) {
                            try c.consumeIfAffine(state, arg_ref, inst, "move");
                        }
                        // Check if this argument is a Region handle or borrowed value contributing to return lifetime.
                        const arg_contributes = if (explicit_deps != 0) blk: {
                            const bit = std.math.cast(u5, arg_i) orelse break :blk false;
                            break :blk (explicit_deps & (@as(u32, 1) << bit)) != 0;
                        } else true;

                        if (arg_contributes) {
                            if (arg_ref.toIndex()) |arg_idx| {
                                if (state.activeRegionForHandle(arg_idx)) |rf| {
                                    ret_origin = Origin.merge(ret_origin, .{ .named_region = .{
                                        .region_id = rf.region_id,
                                        .depth = rf.depth,
                                    } });
                                    continue;
                                }
                            }
                            const ao = c.originOf(state, arg_ref);
                            if (ao != .static and ao != .task_handle) {
                                ret_origin = Origin.merge(ret_origin, ao);
                            }
                        }
                    }

                    const ret_ty = c.air.typeOfIndex(inst, ip);
                    if (ret_ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                    }
                    if (ret_origin != .static and ret_ty.containsBorrow(zcu)) {
                        try state.origins.put(c.gpa, inst, ret_origin);
                    }
                },

                .struct_field_ptr,
                .struct_field_ptr_index_0,
                .struct_field_ptr_index_1,
                .struct_field_ptr_index_2,
                .struct_field_ptr_index_3,
                => {
                    const parent_ref: Air.Inst.Ref = if (tag == .struct_field_ptr)
                        c.air.extraData(Air.StructField, data.ty_pl.payload).data.struct_operand
                    else
                        data.ty_op.operand;
                    try c.checkNotMovedProjection(state, parent_ref);
                    try c.propagateBorrows(state, parent_ref, inst);
                    if (parent_ref.toIndex()) |p_idx| {
                        const parent_place = c.placeOf(state, p_idx);
                        const field_index: u32 = switch (tag) {
                            .struct_field_ptr => c.air.extraData(Air.StructField, data.ty_pl.payload).data.field_index,
                            .struct_field_ptr_index_0 => 0,
                            .struct_field_ptr_index_1 => 1,
                            .struct_field_ptr_index_2 => 2,
                            .struct_field_ptr_index_3 => 3,
                            else => unreachable,
                        };
                        const field_place = try c.fieldPlace(parent_place, field_index, inst);
                        try c.ptr_place.put(c.gpa, inst, field_place);
                        if (c.isTrackedPlace(state, parent_place)) {
                            try state.borrows.append(c.gpa, .{ .target_root = field_place, .borrow_inst = inst });
                        }
                    }
                    const orig = c.originOf(state, parent_ref);
                    if (orig != .static) try state.origins.put(c.gpa, inst, orig);
                },

                .agg_field_val => {
                    const sf = c.air.extraData(Air.StructField, data.ty_pl.payload).data;
                    try c.checkNotMovedProjection(state, sf.struct_operand);
                    const orig = c.originOf(state, sf.struct_operand);
                    if (orig != .static) try state.origins.put(c.gpa, inst, orig);
                    if (data.ty_pl.ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                    }
                },

                .slice_ptr, .array_to_slice, .bit_cast, .ptr_cast, .optional_payload, .optional_payload_ptr, .wrap_optional, .unwrap_errunion_payload, .unwrap_errunion_payload_ptr, .wrap_errunion_payload => {
                    const op_ref = data.ty_op.operand;
                    try c.checkNotMoved(state, op_ref);
                    try c.propagateBorrows(state, op_ref, inst);
                    if (op_ref.toIndex()) |op_idx| {
                        const root = state.resolveRoot(op_idx);
                        const res_ty = data.ty_op.ty;
                        const op_ty = c.air.typeOf(op_ref, ip);
                        // Do not treat `AstGen.makePtrConst` (`*T -> &T` on the binding's own `alloc`)
                        // as an aliasing user borrow; it is just the const container for the binding.
                        const is_make_ptr_const = tag == .ptr_cast and tags[@backingInt(op_idx)] == .alloc and
                            op_ty.zigTypeTag(zcu) == .pointer and res_ty.zigTypeTag(zcu) == .pointer and
                            op_ty.childType(zcu).eql(res_ty.childType(zcu));
                        if (!is_make_ptr_const and res_ty.containsBorrow(zcu) and state.places.contains(root)) {
                            try state.borrows.append(c.gpa, .{ .target_root = root, .borrow_inst = inst });
                        }
                        if (is_make_ptr_const or res_ty.isAffine(zcu)) {
                            try state.aliases.put(c.gpa, inst, root);
                        }
                        if (state.slot_origins.get(op_idx)) |so| {
                            try state.slot_origins.put(c.gpa, inst, so);
                        }
                    }
                    const orig = c.originOf(state, op_ref);
                    if (orig != .static) try state.origins.put(c.gpa, inst, orig);
                },

                .slice, .slice_elem_ptr, .ptr_elem_ptr => {
                    const bin = c.air.extraData(Air.Bin, data.ty_pl.payload).data;
                    try c.checkNotMoved(state, bin.lhs);
                    if (bin.lhs.toIndex()) |lhs_idx| {
                        const root = state.resolveRoot(lhs_idx);
                        if (state.places.contains(root)) {
                            try state.borrows.append(c.gpa, .{ .target_root = root, .borrow_inst = inst });
                        }
                    }
                    const orig = c.originOf(state, bin.lhs);
                    if (orig != .static) try state.origins.put(c.gpa, inst, orig);
                },

                .aggregate_init => {
                    const ty = data.ty_pl.ty;
                    const len = ty.arrayLen(zcu);
                    const elems: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[data.ty_pl.payload..][0..len]);
                    var merged_orig: Origin = .static;
                    for (elems) |e| {
                        try c.consumeIfAffine(state, e, inst, "move");
                        merged_orig = Origin.merge(merged_orig, c.originOf(state, e));
                    }
                    if (ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                    }
                    if (merged_orig != .static) {
                        try state.origins.put(c.gpa, inst, merged_orig);
                    }
                },

                .block, .dbg_inline_block => {
                    const sub_body: []const Air.Inst.Index = if (tag == .block) blk: {
                        const sub = c.air.extraData(Air.Block, data.ty_pl.payload);
                        break :blk @ptrCast(c.air.extra.items[sub.end..][0..sub.data.body_len]);
                    } else c.air.unwrapDbgBlock(inst).body;

                    const active_r = try c.arena.alloc(u32, state.region_stack.items.len);
                    for (state.region_stack.items, 0..) |rf, ri| active_r[ri] = rf.region_id;
                    const active_s = try c.arena.alloc(u32, state.scope_stack.items.len);
                    for (state.scope_stack.items, 0..) |sf, si| active_s[si] = sf.scope_id;

                    try c.block_targets.append(c.gpa, .{
                        .block_inst = inst,
                        .target_depth = state.depth,
                        .active_regions_at_entry = active_r,
                        .active_scopes_at_entry = active_s,
                    });

                    state.depth += 1;
                    const body_div = try c.checkBody(sub_body, state);
                    state.depth -= 1;

                    var bt = c.block_targets.pop().?;
                    defer if (bt.exit_state) |*es| es.deinit(c.gpa);
                    if (bt.exit_state) |*es| {
                        // Paths leaving through `br` are the only ones reaching the block's end if the
                        // body itself diverged; otherwise the fallthrough path joins them.
                        if (body_div) state.adoptPlaces(es) else state.joinPlaces(es);
                        try state.mergeOrigins(c.gpa, es);
                    } else if (body_div) {
                        // Block never breaks cleanly and its body diverged.
                        return true;
                    }
                    if (bt.merged_origin != .static) {
                        try state.origins.put(c.gpa, inst, bt.merged_origin);
                    }
                    if (data.ty_pl.ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                    }
                },

                .br => {
                    const op_ref = data.br.operand;
                    try c.consumeIfAffine(state, op_ref, inst, "move");
                    const op_ty = c.air.typeOf(op_ref, ip);
                    const op_orig = c.originOf(state, op_ref);
                    if (op_orig == .task_handle or op_ty.containsBorrow(zcu)) {
                        for (c.block_targets.items) |*bt| {
                            if (bt.block_inst == data.br.block_inst) {
                                try c.checkOriginValidAt(
                                    op_orig,
                                    bt.target_depth,
                                    bt.active_regions_at_entry,
                                    bt.active_scopes_at_entry,
                                    false,
                                );
                                bt.merged_origin = Origin.merge(bt.merged_origin, op_orig);
                                break;
                            }
                        }
                    }
                    for (c.block_targets.items) |*bt| {
                        if (bt.block_inst == data.br.block_inst) {
                            if (bt.exit_state) |*es| {
                                try es.mergeFrom(c.gpa, state);
                            } else {
                                bt.exit_state = try state.clone(c.gpa);
                            }
                            break;
                        }
                    }
                    return true;
                },

                .ret, .ret_safe, .ret_load => {
                    const op_ref = data.un_op;
                    try c.checkNotMoved(state, op_ref);
                    if (tag != .ret_load) {
                        try c.consumeIfAffine(state, op_ref, inst, "move");
                    }
                    const op_ty = if (tag == .ret_load) c.air.typeOf(op_ref, ip).childType(zcu) else c.air.typeOf(op_ref, ip);
                    const op_orig = if (tag == .ret_load) blk: {
                        const idx = op_ref.toIndex() orelse break :blk Origin.static;
                        const root = state.resolveRoot(idx);
                        if (state.slot_origins.get(idx)) |so| break :blk so;
                        if (state.slot_origins.get(root)) |so| break :blk so;
                        const o = c.originOf(state, op_ref);
                        break :blk if (o == .local_stack) Origin.static else o;
                    } else c.originOf(state, op_ref);
                    if (op_orig == .task_handle or op_ty.containsBorrow(zcu)) {
                        try c.checkOriginValidAt(op_orig, 0, &.{}, &.{}, true);
                    }
                    return true;
                },

                .cond_br => {
                    const cond_ref = data.pl_op.operand;
                    try c.checkNotMoved(state, cond_ref);
                    const extra = c.air.extraData(Air.CondBr, data.pl_op.payload);
                    const then_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.then_body_len]);
                    const else_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end + extra.data.then_body_len ..][0..extra.data.else_body_len]);

                    var then_state = try state.clone(c.gpa);
                    defer then_state.deinit(c.gpa);
                    var else_state = try state.clone(c.gpa);
                    defer else_state.deinit(c.gpa);

                    // `if (opt) |v|` / `if (eu) |v| ... else |e|`: on the branch where the optional is null (or the
                    // error union holds an error) there is no payload, hence nothing left to consume or drop.
                    if (cond_ref.toIndex()) |cond_idx| {
                        const cond_data = datas[@backingInt(cond_idx)];
                        switch (tags[@backingInt(cond_idx)]) {
                            .is_non_null, .is_non_err => try c.markEmpty(&else_state, cond_data.un_op),
                            .is_null, .is_err => try c.markEmpty(&then_state, cond_data.un_op),
                            else => {},
                        }
                    }

                    const then_div = try c.checkBody(then_body, &then_state);
                    const else_div = try c.checkBody(else_body, &else_state);

                    if (!then_div and !else_div) {
                        state.adoptPlaces(&then_state);
                        state.joinPlaces(&else_state);
                        try state.mergeOrigins(c.gpa, &then_state);
                        try state.mergeOrigins(c.gpa, &else_state);
                    } else if (!then_div) {
                        state.adoptPlaces(&then_state);
                        try state.mergeOrigins(c.gpa, &then_state);
                    } else if (!else_div) {
                        state.adoptPlaces(&else_state);
                        try state.mergeOrigins(c.gpa, &else_state);
                    }
                    return then_div and else_div;
                },

                .@"try", .try_cold => {
                    const eu_ref = data.pl_op.operand;
                    try c.checkNotMoved(state, eu_ref);
                    const extra = c.air.extraData(Air.Try, data.pl_op.payload);
                    const err_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.body_len]);

                    var err_state = try state.clone(c.gpa);
                    defer err_state.deinit(c.gpa);
                    _ = try c.checkBody(err_body, &err_state);

                    const orig = c.originOf(state, eu_ref);
                    if (orig != .static) try state.origins.put(c.gpa, inst, orig);
                    const payload_ty = c.air.typeOfIndex(inst, ip);
                    if (payload_ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                    }
                },

                .try_ptr, .try_ptr_cold => {
                    const extra = c.air.extraData(Air.TryPtr, data.ty_pl.payload);
                    try c.checkNotMoved(state, extra.data.ptr);
                    const err_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.body_len]);

                    var err_state = try state.clone(c.gpa);
                    defer err_state.deinit(c.gpa);
                    _ = try c.checkBody(err_body, &err_state);

                    const orig = c.originOf(state, extra.data.ptr);
                    if (orig != .static) try state.origins.put(c.gpa, inst, orig);
                },

                .switch_br, .loop_switch_br => {
                    const sb = c.air.unwrapSwitch(inst);
                    try c.checkNotMoved(state, sb.operand);
                    var it = sb.iterateCases();
                    var all_div = true;
                    while (it.next()) |case| {
                        var case_state = try state.clone(c.gpa);
                        defer case_state.deinit(c.gpa);
                        const div = try c.checkBody(case.body, &case_state);
                        if (!div) {
                            try c.joinArm(state, &case_state, all_div);
                            all_div = false;
                        }
                    }
                    const else_body = it.elseBody();
                    if (else_body.len > 0) {
                        var else_state = try state.clone(c.gpa);
                        defer else_state.deinit(c.gpa);
                        const div = try c.checkBody(else_body, &else_state);
                        if (!div) {
                            try c.joinArm(state, &else_state, all_div);
                            all_div = false;
                        }
                    }
                    return all_div;
                },

                .loop => {
                    const sub = c.air.extraData(Air.Block, data.ty_pl.payload);
                    const sub_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[sub.end..][0..sub.data.body_len]);

                    try c.loop_targets.append(c.gpa, .{ .loop_inst = inst });
                    state.depth += 1;
                    _ = try c.checkBody(sub_body, state);
                    var lt = c.loop_targets.pop().?;
                    defer if (lt.repeat_state) |*rs| rs.deinit(c.gpa);
                    // If any path inside the loop hit `repeat`, re-run the loop body with
                    // the merged back-edge state to catch moving an outer unique value across iterations!
                    if (lt.repeat_state) |*rs| {
                        try c.loop_targets.append(c.gpa, .{ .loop_inst = inst });
                        _ = try c.checkBody(sub_body, rs);
                        var lt2 = c.loop_targets.pop().?;
                        if (lt2.repeat_state) |*rs2| rs2.deinit(c.gpa);
                    }
                    state.depth -= 1;
                    return true;
                },

                .repeat => {
                    const target_loop = data.repeat.loop_inst;
                    for (c.loop_targets.items) |*lt| {
                        if (lt.loop_inst == target_loop) {
                            if (lt.repeat_state) |*rs| {
                                try rs.mergeFrom(c.gpa, state);
                            } else {
                                lt.repeat_state = try state.clone(c.gpa);
                            }
                            break;
                        }
                    }
                    return true;
                },

                .unreach, .trap => return true,

                else => {},
            }
        }
        return false;
    }
};

pub fn run(
    pt: Zcu.PerThread,
    sema: *Sema,
    root_block: *Sema.Block,
    func_index: InternPool.Index,
    air: Air,
    flags: *Flags,
) Sema.CompileError!void {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const func_ty: Type = .fromInterned(zcu.funcInfo(func_index).ty);
    const fn_info = zcu.typeToFunc(func_ty).?;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    var checker: Checker = .{
        .pt = pt,
        .sema = sema,
        .root_block = root_block,
        .func_index = func_index,
        .func_ty = func_ty,
        .return_region_deps = fn_info.return_region_deps,
        .air = air,
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .flags = flags,
    };
    defer checker.block_targets.deinit(gpa);
    defer checker.loop_targets.deinit(gpa);
    defer checker.ptr_place.deinit(gpa);
    defer {
        var cit = checker.consumers.valueIterator();
        while (cit.next()) |list| list.deinit(gpa);
        checker.consumers.deinit(gpa);
    }
    defer checker.flag_of_place.deinit(gpa);
    defer checker.flag_place_ty.deinit(gpa);
    defer checker.field_canon.deinit(gpa);
    defer checker.place_parent.deinit(gpa);
    defer {
        var kit = checker.place_children.valueIterator();
        while (kit.next()) |kids| kids.deinit(gpa);
        checker.place_children.deinit(gpa);
    }

    const main_body = air.getMainBody();
    var ord: u32 = 0;
    try checker.precomputeOrder(main_body, &ord);

    var state: PathState = .{};
    defer state.deinit(gpa);

    _ = try checker.checkBody(main_body, &state);

    // Every move of a flagged place has to be an explicit `move`: that is the marker lowering turns into
    // the flag update.
    var fit = checker.flag_of_place.iterator();
    while (fit.next()) |kv| {
        const place = kv.key_ptr.*;
        const flag = kv.value_ptr.*;
        const tags = air.instructions.items(.tag);
        for (checker.consumers.get(place).?.items) |consumer| {
            if (tags[@backingInt(consumer)] != .gig_move) {
                return checker.fail("a value of type '{f}' is moved on some control-flow paths but not on others, and one of its moves is not an explicit 'move': write 'move x' wherever it is handed on so that the compiler can track it", .{checker.flag_place_ty.items[flag].fmt(zcu)});
            }
            try flags.moves.put(gpa, consumer, flag);
        }
    }
}

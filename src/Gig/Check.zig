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
const frontend = @import("../frontend.zig");
const Air = @import("../Air.zig");
const InternPool = @import("../InternPool.zig");
const Sema = @import("../Sema.zig");
const Type = @import("../Type.zig");
const Zcu = @import("../Zcu.zig");

const LoanSet = struct {
    inline_bits: u64 = 0,
    extra: []const u64 = &.{},

    fn isEmpty(self: LoanSet) bool {
        if (self.inline_bits != 0) return false;
        for (self.extra) |w| {
            if (w != 0) return false;
        }
        return true;
    }

    fn eql(a: LoanSet, b: LoanSet) bool {
        if (a.inline_bits != b.inline_bits) return false;
        const min_len = @min(a.extra.len, b.extra.len);
        if (!std.mem.eql(u64, a.extra[0..min_len], b.extra[0..min_len])) return false;
        for (a.extra[min_len..]) |w| if (w != 0) return false;
        for (b.extra[min_len..]) |w| if (w != 0) return false;
        return true;
    }

    fn singleton(arena: Allocator, id: u32) Allocator.Error!LoanSet {
        if (id < 64) {
            return .{ .inline_bits = @as(u64, 1) << @intCast(id) };
        }
        const word_idx = (id - 64) / 64;
        const bit_idx: u6 = @intCast((id - 64) % 64);
        const words = try arena.alloc(u64, word_idx + 1);
        @memset(words, 0);
        words[word_idx] = @as(u64, 1) << bit_idx;
        return .{ .extra = words };
    }

    fn merge(arena: Allocator, a: LoanSet, b: LoanSet) Allocator.Error!LoanSet {
        if (a.isEmpty()) return b;
        if (b.isEmpty()) return a;
        if (a.extra.len == 0 and b.extra.len == 0) {
            return .{ .inline_bits = a.inline_bits | b.inline_bits };
        }
        if (LoanSet.eql(a, b)) return a;
        const max_len = @max(a.extra.len, b.extra.len);
        const words = try arena.alloc(u64, max_len);
        for (0..max_len) |i| {
            const aw: u64 = if (i < a.extra.len) a.extra[i] else 0;
            const bw: u64 = if (i < b.extra.len) b.extra[i] else 0;
            words[i] = aw | bw;
        }
        return .{
            .inline_bits = a.inline_bits | b.inline_bits,
            .extra = words,
        };
    }

    fn containsOverlap(self: LoanSet, c: *const Checker, target_place: Air.Inst.Index) bool {
        var bits = self.inline_bits;
        while (bits != 0) : (bits &= bits - 1) {
            const id: usize = @ctz(bits);
            const place = c.id_to_place.items[id];
            if (c.placesOverlap(place, target_place)) return true;
        }
        for (self.extra, 0..) |w, wi| {
            var wbits = w;
            while (wbits != 0) : (wbits &= wbits - 1) {
                const id: usize = (wi + 1) * 64 + @ctz(wbits);
                const place = c.id_to_place.items[id];
                if (c.placesOverlap(place, target_place)) return true;
            }
        }
        return false;
    }

    fn containsVarSlot(self: LoanSet, c: *const Checker) bool {
        var bits = self.inline_bits;
        while (bits != 0) : (bits &= bits - 1) {
            const id: usize = @ctz(bits);
            if (c.isVarPlace(c.id_to_place.items[id])) return true;
        }
        for (self.extra, 0..) |w, wi| {
            var wbits = w;
            while (wbits != 0) : (wbits &= wbits - 1) {
                const id: usize = (wi + 1) * 64 + @ctz(wbits);
                if (c.isVarPlace(c.id_to_place.items[id])) return true;
            }
        }
        return false;
    }

    fn isSubsetOfU15(self: LoanSet, allowed: u15) bool {
        if ((self.inline_bits & ~@as(u64, allowed)) != 0) return false;
        for (self.extra) |w| {
            if (w != 0) return false;
        }
        return true;
    }

    fn overlapsU15(self: LoanSet, mask: u15) bool {
        return (self.inline_bits & @as(u64, mask)) != 0;
    }

    fn hasBitGe64(self: LoanSet) bool {
        for (self.extra) |w| {
            if (w != 0) return true;
        }
        return false;
    }
};

const LexicalOrigin = union(enum) {
    /// Static comptime/global data (lives forever).
    static,
    /// Reference to a local stack `alloc` at lexical block depth `depth`.
    local_stack: u32,
    /// Reference allocated inside named `region` with `region_id` at lexical depth `depth`.
    named_region: struct {
        region_id: u32,
        depth: u32,
    },
    fn eql(a: LexicalOrigin, b: LexicalOrigin) bool {
        return switch (a) {
            .static => b == .static,
            .local_stack => |da| switch (b) {
                .local_stack => |db| da == db,
                else => false,
            },
            .named_region => |ra| switch (b) {
                .named_region => |rb| ra.region_id == rb.region_id and ra.depth == rb.depth,
                else => false,
            },
        };
    }

    /// Combines two lexical origins conservatively by selecting the shortest-lived (innermost) lifetime.
    fn merge(a: LexicalOrigin, b: LexicalOrigin) LexicalOrigin {
        if (a == .static) return b;
        if (b == .static) return a;
        const a_depth: u32 = switch (a) {
            .static => 0,
            .local_stack => |d| d,
            .named_region => |r| r.depth,
        };
        const b_depth: u32 = switch (b) {
            .static => 0,
            .local_stack => |d| d,
            .named_region => |r| r.depth,
        };
        return if (a_depth >= b_depth) a else b;
    }
};

const TaskScopeOrigin = struct {
    scope_id: u32 = 0,
    depth: u32 = 0,

    fn isNone(self: TaskScopeOrigin) bool {
        return self.scope_id == 0;
    }

    fn merge(a: TaskScopeOrigin, b: TaskScopeOrigin) TaskScopeOrigin {
        if (a.isNone()) return b;
        if (b.isNone()) return a;
        return if (a.depth >= b.depth) a else b;
    }
};

const Origin = struct {
    lexical: LexicalOrigin = .static,
    /// Structured concurrency scope owning a task handle (tracked orthogonally to borrow `lexical`).
    task_scope: TaskScopeOrigin = .{},
    /// Borrowed directly from one or more runtime function parameters.
    param_mask: LoanSet = .{},
    /// Borrowed from safe references/slices copied out of a parameter's pointee (`region(param.*)`).
    deref_param_mask: LoanSet = .{},
    /// Runtime parameters whose task-handle provenance may flow into this value.
    task_param_mask: LoanSet = .{},
    /// Affine places (roots or field projections) borrowed by this value.
    loans: LoanSet = .{},

    const static: Origin = .{};

    fn isStatic(self: Origin) bool {
        return self.lexical == .static and self.task_scope.isNone() and self.param_mask.isEmpty() and self.deref_param_mask.isEmpty() and self.task_param_mask.isEmpty() and self.loans.isEmpty();
    }

    fn hasTask(self: Origin) bool {
        return !self.task_scope.isNone() or !self.task_param_mask.isEmpty();
    }

    fn withoutTask(self: Origin) Origin {
        return .{
            .lexical = self.lexical,
            .task_scope = .{},
            .param_mask = self.param_mask,
            .deref_param_mask = self.deref_param_mask,
            .task_param_mask = .{},
            .loans = self.loans,
        };
    }

    fn onlyTask(self: Origin) Origin {
        return .{
            .task_scope = self.task_scope,
            .task_param_mask = self.task_param_mask,
        };
    }

    fn eql(a: Origin, b: Origin) bool {
        return LexicalOrigin.eql(a.lexical, b.lexical) and
            a.task_scope.scope_id == b.task_scope.scope_id and
            a.task_scope.depth == b.task_scope.depth and
            LoanSet.eql(a.param_mask, b.param_mask) and
            LoanSet.eql(a.deref_param_mask, b.deref_param_mask) and
            LoanSet.eql(a.task_param_mask, b.task_param_mask) and
            LoanSet.eql(a.loans, b.loans);
    }

    fn promoteDirectParamsToDeref(self: Origin, arena: Allocator) Allocator.Error!Origin {
        return .{
            .lexical = self.lexical,
            .task_scope = self.task_scope,
            .param_mask = .{},
            .deref_param_mask = try LoanSet.merge(arena, self.deref_param_mask, self.param_mask),
            .task_param_mask = self.task_param_mask,
            .loans = self.loans,
        };
    }

    fn merge(arena: Allocator, a: Origin, b: Origin) Allocator.Error!Origin {
        return .{
            .lexical = LexicalOrigin.merge(a.lexical, b.lexical),
            .task_scope = TaskScopeOrigin.merge(a.task_scope, b.task_scope),
            .param_mask = try LoanSet.merge(arena, a.param_mask, b.param_mask),
            .deref_param_mask = try LoanSet.merge(arena, a.deref_param_mask, b.deref_param_mask),
            .task_param_mask = try LoanSet.merge(arena, a.task_param_mask, b.task_param_mask),
            .loans = try LoanSet.merge(arena, a.loans, b.loans),
        };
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
    /// Unified region/parameter/loan origin of every pointer, slice, or aggregate containing borrows.
    origins: std.AutoHashMapUnmanaged(Air.Inst.Index, Origin) = .empty,
    /// Origin of the VALUE stored inside a stack `alloc` slot (distinct from the slot's own `.local_stack` address!).
    slot_origins: std.AutoHashMapUnmanaged(Air.Inst.Index, Origin) = .empty,
    /// Origin of borrows stored inside the pointee of a pointer SSA instruction (for `region(param.*)`).
    pointee_origins: std.AutoHashMapUnmanaged(Air.Inst.Index, Origin) = .empty,
    /// Active named lexical regions in LIFO stack order.
    region_stack: std.ArrayListUnmanaged(RegionFrame) = .empty,
    /// Active structured concurrency scopes in LIFO stack order.
    scope_stack: std.ArrayListUnmanaged(ScopeFrame) = .empty,
    /// Current lexical block depth (1 = function root).
    depth: u32 = 1,
    /// Current AIR SSA body nesting depth (1 = `main_body`).
    body_depth: u32 = 1,
    /// Places whose value was destroyed by a `gig_drop` on some path that reaches this point (and not
    /// handed on by a move) -> the `gig_drop` instruction that destroyed it.
    dropped: std.AutoHashMapUnmanaged(Air.Inst.Index, Air.Inst.Index) = .empty,
    /// Places that lost a part on some path that reaches this point: a place inside them was moved out or
    /// destroyed while they were alive. A drop of such a place would destroy that part a second time.
    parted: std.AutoHashMapUnmanaged(Air.Inst.Index, void) = .empty,
    /// Local `var` `alloc` slots whose initialization has completed (`.gig_var_init` seen on this path).
    inited_vars: std.AutoHashMapUnmanaged(Air.Inst.Index, void) = .empty,

    fn clone(self: *const PathState, gpa: Allocator) Allocator.Error!PathState {
        var copy: PathState = .{ .depth = self.depth, .body_depth = self.body_depth };
        errdefer copy.deinit(gpa);
        copy.dropped = try self.dropped.clone(gpa);
        copy.parted = try self.parted.clone(gpa);
        copy.inited_vars = try self.inited_vars.clone(gpa);
        copy.places = try self.places.clone(gpa);
        copy.aliases = try self.aliases.clone(gpa);
        copy.origins = try self.origins.clone(gpa);
        copy.slot_origins = try self.slot_origins.clone(gpa);
        copy.pointee_origins = try self.pointee_origins.clone(gpa);
        try copy.region_stack.appendSlice(gpa, self.region_stack.items);
        try copy.scope_stack.appendSlice(gpa, self.scope_stack.items);
        return copy;
    }

    fn deinit(self: *PathState, gpa: Allocator) void {
        self.dropped.deinit(gpa);
        self.parted.deinit(gpa);
        self.inited_vars.deinit(gpa);
        self.places.deinit(gpa);
        self.aliases.deinit(gpa);
        self.origins.deinit(gpa);
        self.slot_origins.deinit(gpa);
        self.pointee_origins.deinit(gpa);
        self.region_stack.deinit(gpa);
        self.scope_stack.deinit(gpa);
    }

    /// Takes over the place states of `other` (used when `other` is the only path that reaches the
    /// merge point). A place that only `self` knew was touched on a path that ended.
    fn adoptPlaces(self: *PathState, gpa: Allocator, other: *const PathState) Allocator.Error!void {
        self.places.clearRetainingCapacity();
        var it = other.places.iterator();
        while (it.next()) |kv| {
            try self.places.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
        }
        self.dropped.clearRetainingCapacity();
        var dit = other.dropped.iterator();
        while (dit.next()) |kv| try self.dropped.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
        self.parted.clearRetainingCapacity();
        var pit = other.parted.keyIterator();
        while (pit.next()) |k| try self.parted.put(gpa, k.*, {});
        self.inited_vars.clearRetainingCapacity();
        var ivit = other.inited_vars.keyIterator();
        while (ivit.next()) |k| try self.inited_vars.put(gpa, k.*, {});
    }

    /// Joins the place states of a second incoming path into `self`. Every place that either path knows
    /// is joined, and each side contributes its effective state (a field of a moved value is moved).
    /// Returns true if a state in `self` changed.
    fn joinPlaces(self: *PathState, c: *const Checker, gpa: Allocator, other: *const PathState) Allocator.Error!bool {
        const Update = struct { place: Air.Inst.Index, ps: PlaceState };
        var updates: std.ArrayListUnmanaged(Update) = .empty;
        defer updates.deinit(gpa);
        var it = self.places.iterator();
        while (it.next()) |kv| {
            const k = kv.key_ptr.*;
            const joined = c.effectiveState(self, k).join(c.effectiveState(other, k));
            if (joined != kv.value_ptr.*) try updates.append(gpa, .{ .place = k, .ps = joined });
        }
        var oit = other.places.iterator();
        while (oit.next()) |kv| {
            const k = kv.key_ptr.*;
            if (self.places.contains(k)) continue;
            const joined = c.effectiveState(self, k).join(c.effectiveState(other, k));
            try updates.append(gpa, .{ .place = k, .ps = joined });
        }
        var changed = false;
        for (updates.items) |u| {
            const gop = try self.places.getOrPut(gpa, u.place);
            if (!gop.found_existing) {
                if (u.ps != .initialized) changed = true;
            } else if (gop.value_ptr.* != u.ps) changed = true;
            gop.value_ptr.* = u.ps;
        }
        var dit = other.dropped.iterator();
        while (dit.next()) |kv| {
            const gop = try self.dropped.getOrPut(gpa, kv.key_ptr.*);
            if (!gop.found_existing) {
                gop.value_ptr.* = kv.value_ptr.*;
                changed = true;
            }
        }
        var pit = other.parted.keyIterator();
        while (pit.next()) |k| {
            const gop = try self.parted.getOrPut(gpa, k.*);
            if (!gop.found_existing) changed = true;
        }
        var ivit = other.inited_vars.keyIterator();
        while (ivit.next()) |k| {
            const gop = try self.inited_vars.getOrPut(gpa, k.*);
            if (!gop.found_existing) changed = true;
        }
        return changed;
    }

    fn adoptOrigins(self: *PathState, gpa: Allocator, other: *const PathState) Allocator.Error!void {
        self.origins.clearRetainingCapacity();
        var oit = other.origins.iterator();
        while (oit.next()) |kv| {
            try self.origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
        }
        self.slot_origins.clearRetainingCapacity();
        var soit = other.slot_origins.iterator();
        while (soit.next()) |kv| {
            try self.slot_origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
        }
        self.pointee_origins.clearRetainingCapacity();
        var poit = other.pointee_origins.iterator();
        while (poit.next()) |kv| {
            try self.pointee_origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
        }
    }

    fn mergeOrigins(self: *PathState, gpa: Allocator, arena: Allocator, other: *const PathState) Allocator.Error!void {
        var oit = other.origins.iterator();
        while (oit.next()) |kv| {
            if (self.origins.getPtr(kv.key_ptr.*)) |existing| {
                existing.* = try Origin.merge(arena, existing.*, kv.value_ptr.*);
            } else {
                try self.origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
            }
        }
        var soit = other.slot_origins.iterator();
        while (soit.next()) |kv| {
            if (self.slot_origins.getPtr(kv.key_ptr.*)) |existing| {
                existing.* = try Origin.merge(arena, existing.*, kv.value_ptr.*);
            } else {
                try self.slot_origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
            }
        }
        var poit = other.pointee_origins.iterator();
        while (poit.next()) |kv| {
            if (self.pointee_origins.getPtr(kv.key_ptr.*)) |existing| {
                existing.* = try Origin.merge(arena, existing.*, kv.value_ptr.*);
            } else {
                try self.pointee_origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
            }
        }
    }

    /// Merges a path that joins a state which already holds the other paths' effects.
    fn mergeFrom(self: *PathState, c: *const Checker, gpa: Allocator, arena: Allocator, other: *const PathState) Allocator.Error!void {
        _ = try self.joinPlaces(c, gpa, other);
        try self.mergeOrigins(gpa, arena, other);
    }

    /// Merges `other` into `self` and returns true if any place state or origin grew.
    fn mergeChanged(self: *PathState, c: *const Checker, gpa: Allocator, arena: Allocator, other: *const PathState) Allocator.Error!bool {
        var changed = try self.joinPlaces(c, gpa, other);
        var oit = other.origins.iterator();
        while (oit.next()) |kv| {
            if (self.origins.getPtr(kv.key_ptr.*)) |existing| {
                const merged = try Origin.merge(arena, existing.*, kv.value_ptr.*);
                if (!Origin.eql(existing.*, merged)) {
                    existing.* = merged;
                    changed = true;
                }
            } else if (!kv.value_ptr.*.isStatic()) {
                try self.origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
                changed = true;
            }
        }
        var soit = other.slot_origins.iterator();
        while (soit.next()) |kv| {
            if (self.slot_origins.getPtr(kv.key_ptr.*)) |existing| {
                const merged = try Origin.merge(arena, existing.*, kv.value_ptr.*);
                if (!Origin.eql(existing.*, merged)) {
                    existing.* = merged;
                    changed = true;
                }
            } else if (!kv.value_ptr.*.isStatic()) {
                try self.slot_origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
                changed = true;
            }
        }
        var poit = other.pointee_origins.iterator();
        while (poit.next()) |kv| {
            if (self.pointee_origins.getPtr(kv.key_ptr.*)) |existing| {
                const merged = try Origin.merge(arena, existing.*, kv.value_ptr.*);
                if (!Origin.eql(existing.*, merged)) {
                    existing.* = merged;
                    changed = true;
                }
            } else if (!kv.value_ptr.*.isStatic()) {
                try self.pointee_origins.put(gpa, kv.key_ptr.*, kv.value_ptr.*);
                changed = true;
            }
        }
        return changed;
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
    /// `gig_move` marker -> the flags it must set: one for every flagged place that the move takes with it
    /// (the place itself, or a field of the value that is moved as a whole).
    moves: std.AutoHashMapUnmanaged(Air.Inst.Index, std.ArrayListUnmanaged(u32)) = .empty,
    /// Root/redefinition instruction -> the flags it must clear when the place becomes new (O2).
    resets: std.AutoHashMapUnmanaged(Air.Inst.Index, std.ArrayListUnmanaged(u32)) = .empty,
    /// Flags of parameters (and their field projections), cleared at each iteration of a self-tail loop.
    param_flags: std.ArrayListUnmanaged(u32) = .empty,

    pub fn deinit(f: *Flags, gpa: Allocator) void {
        var it = f.moves.valueIterator();
        while (it.next()) |list| list.deinit(gpa);
        f.moves.deinit(gpa);
        var rit = f.resets.valueIterator();
        while (rit.next()) |list| list.deinit(gpa);
        f.resets.deinit(gpa);
        f.param_flags.deinit(gpa);
    }
};

const DropRecord = struct {
    place: ?Air.Inst.Index,
    ty: Type,
    state: PlaceState,
    payload: u32,
};

const FieldKey = struct {
    parent: Air.Inst.Index,
    index: u32,
};

const BlockTarget = struct {
    block_inst: Air.Inst.Index,
    target_depth: u32,
    target_body_depth: u32,
    active_regions_at_entry: []const u32,
    active_scopes_at_entry: []const u32,
    merged_origin: Origin = .static,
    merged_pointee_origin: Origin = .static,
    exit_state: ?PathState = null,
};

const LoopTarget = struct {
    loop_inst: Air.Inst.Index,
    active_scopes_at_entry: []const u32,
    /// Lexical depth and active regions at the labeled switch (for `continue :sw` escape checks).
    target_depth: u32 = 0,
    target_body_depth: u32 = 0,
    active_regions_at_entry: []const u32 = &.{},
    has_target_env: bool = false,
    repeat_state: ?PathState = null,
    dispatch_origin: Origin = .static,
};

const ConcurrentArgs = struct {
    slice: []const Air.Inst.Ref,
    self_idx: usize,
};

const LivePair = struct {
    normal: []u64,
    drop: []u64,
};

const SlotEnv = struct {
    is_ret_ptr: bool,
    depth: u32,
    active_regions: []const u32,
    active_scopes: []const u32,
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
    /// Dense IDs (`0..num_holders-1`) for borrow-capable instructions in CFG backward liveness.
    holder_index: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
    num_holders: u32 = 0,
    words_per_set: usize = 0,
    live_after_normal: []u64 = &.{},
    live_after_drop: []u64 = &.{},
    /// Holders that a destructor projection reads (see `analyzeLivenessBackward`), as a bit set.
    drop_proj_operands: []u64 = &.{},
    scope_spawns: std.AutoHashMapUnmanaged(u32, std.ArrayListUnmanaged(u32)) = .empty,
    block_exit_normal: std.AutoHashMapUnmanaged(Air.Inst.Index, []u64) = .empty,
    block_exit_drop: std.AutoHashMapUnmanaged(Air.Inst.Index, []u64) = .empty,
    loop_head_normal: std.AutoHashMapUnmanaged(Air.Inst.Index, []u64) = .empty,
    loop_head_drop: std.AutoHashMapUnmanaged(Air.Inst.Index, []u64) = .empty,
    /// Dense `PlaceId` mapping for compact `LoanSet` bitsets.
    place_to_id: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
    id_to_place: std.ArrayListUnmanaged(Air.Inst.Index) = .empty,
    /// Maps a local `.alloc` / `.ret_ptr` and any direct projection of it to the root slot instruction.
    local_slot_root: std.AutoHashMapUnmanaged(Air.Inst.Index, Air.Inst.Index) = .empty,
    /// Scope/region environment where each `.alloc` or `.ret_ptr` slot was created.
    slot_env: std.AutoHashMapUnmanaged(Air.Inst.Index, SlotEnv) = .empty,
    /// Lexical depth at which each SSA instruction was defined.
    inst_depth: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
    /// AIR SSA body depth at which each instruction was defined.
    inst_body_depth: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
    /// Resolved diagnostic source location recorded when visiting each instruction.
    inst_src: std.AutoHashMapUnmanaged(Air.Inst.Index, Zcu.LazySrcLoc) = .empty,
    /// Root owned SSA temporaries created in safe code without a binding/discard drop marker (F5).
    temp_places: std.AutoArrayHashMapUnmanaged(Air.Inst.Index, void) = .empty,
    /// Non-zero while checking the synthetic error-unwind body of `.@"try"` / `.try_ptr`.
    in_try_err_body: u32 = 0,
    /// `.alloc` instructions and their `make_ptr_const` containers (not standalone user borrows of themselves).
    binding_ptrs: std.AutoHashMapUnmanaged(Air.Inst.Index, void) = .empty,
    /// Owned local storage slots (`.alloc`, `.ret_ptr`, `make_ptr_const`, and direct field/payload
    /// projections of owned local slots) from which moving/loading a `unique` value is permitted.
    owned_slot_ptrs: std.AutoHashMapUnmanaged(Air.Inst.Index, void) = .empty,
    /// Merged origin of every value returned by this function (used to infer `Zcu.GigReturnSummary`).
    return_origin: Origin = .static,
    /// True if the function touches a raw pointer, atomic, asm, or bulk memory operation, in which case
    /// SSA borrow dataflow alone cannot prove an argument's borrows were not converted or stored behind
    /// a raw pointer, so no narrowed `GigReturnSummary` is published.
    has_raw_ops: bool = false,
    block_targets: std.ArrayListUnmanaged(BlockTarget) = .empty,
    loop_targets: std.ArrayListUnmanaged(LoopTarget) = .empty,
    /// Runtime parameter index of each `.arg` instruction.
    param_indices: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
    /// Every instruction that consumed a place (for places that end up needing a drop flag).
    consumers: std.AutoHashMapUnmanaged(Air.Inst.Index, std.ArrayListUnmanaged(Air.Inst.Index)) = .empty,
    /// Places that need a runtime drop flag -> flag index.
    flag_of_place: std.AutoHashMapUnmanaged(Air.Inst.Index, u32) = .empty,
    /// `gig_drop` instructions that run a destructor on some path.
    drops_run: std.AutoHashMapUnmanaged(Air.Inst.Index, void) = .empty,
    /// Joined `PlaceState` observed at each reachable `gig_drop` marker across fixed-point rounds (L3).
    drop_records: std.AutoArrayHashMapUnmanaged(Air.Inst.Index, DropRecord) = .empty,
    /// Instructions where a place becomes new -> the place whose subtree flags must be cleared there (O2).
    place_reset_sites: std.AutoArrayHashMapUnmanaged(Air.Inst.Index, Air.Inst.Index) = .empty,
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
    /// Memoized types whose transitive raw/safe pointee struct/union layouts have been resolved.
    resolved_pointee_tys: std.AutoHashMapUnmanaged(InternPool.Index, void) = .empty,
    /// Most recent instruction source location or `dbg_stmt` `(rel_line, column)` for precise diagnostics.
    cur_baseline: ?Zcu.LazySrcLoc.Baseline = null,
    cur_src: ?Zcu.LazySrcLoc = null,
    cur_dbg: ?struct { line: u32, column: u32 } = null,

    fn activeBaseline(c: *const Checker) Zcu.LazySrcLoc.Baseline {
        return c.cur_baseline orelse c.root_block.src_baseline;
    }

    fn resolveDbgByteAbs(c: *const Checker, rel_line: u32, col: u32) ?u32 {
        const zcu = c.pt.zcu;
        const file_idx, const base_node = c.activeBaseline().resolve(zcu) orelse return null;
        const file = zcu.fileByIndex(file_idx);
        const tree = file.getTree(zcu) catch return null;
        const src = tree.source;
        const lbrace_tok = switch (tree.nodeTag(base_node)) {
            .fn_decl => tree.firstToken(tree.nodeData(base_node).node_and_node[1]),
            else => tree.firstToken(base_node),
        };
        const lbrace_line = tree.tokenLocation(0, lbrace_tok).line;
        const target_line: usize = lbrace_line + rel_line;
        var cur_line: usize = 0;
        var i: usize = 0;
        while (i < src.len and cur_line < target_line) : (i += 1) {
            if (src[i] == '\n') cur_line += 1;
        }
        const offset = @min(i + col, src.len);
        return @intCast(offset);
    }

    fn srcLoc(c: *const Checker) Zcu.LazySrcLoc {
        if (c.cur_src) |exact| return exact;
        const baseline = c.activeBaseline();
        if (c.cur_dbg) |dbg| {
            if (c.resolveDbgByteAbs(dbg.line, dbg.column)) |byte_abs| {
                return .{
                    .baseline = baseline,
                    .offset = .{ .byte_abs = byte_abs },
                };
            }
        }
        return .{
            .baseline = baseline,
            .offset = Zcu.LazySrcLoc.Offset.nodeOffset(.zero),
        };
    }

    fn fail(c: *Checker, comptime fmt: []const u8, args: anytype) Sema.CompileError {
        return c.sema.fail(c.root_block, c.srcLoc(), fmt, args);
    }

    fn failAt(c: *Checker, inst: Air.Inst.Index, comptime fmt: []const u8, args: anytype) Sema.CompileError {
        const loc = c.sema.gig_inst_src.get(inst) orelse c.inst_src.get(inst) orelse c.srcLoc();
        return c.sema.fail(c.root_block, loc, fmt, args);
    }

    fn getOrCreatePlaceId(c: *Checker, place: Air.Inst.Index) Allocator.Error!u32 {
        const gop = try c.place_to_id.getOrPut(c.arena, place);
        if (gop.found_existing) return gop.value_ptr.*;
        const id: u32 = @intCast(c.id_to_place.items.len);
        gop.value_ptr.* = id;
        try c.id_to_place.append(c.arena, place);
        return id;
    }

    fn localSlotRoot(c: *const Checker, idx: Air.Inst.Index) ?Air.Inst.Index {
        return c.local_slot_root.get(idx);
    }

    fn collectHoldersAndScopes(c: *Checker, body: []const Air.Inst.Index) Sema.CompileError!void {
        const zcu = c.pt.zcu;
        const ip = &zcu.intern_pool;
        const tags = c.air.instructions.items(.tag);
        const datas = c.air.instructions.items(.data);
        for (body) |inst| {
            const tag = tags[@backingInt(inst)];
            const data = datas[@backingInt(inst)];
            const inst_ty = c.air.typeOfIndex(inst, ip);
            try c.ensurePointeeLayoutsResolved(inst_ty);
            if (tag == .alloc or tag == .ret_ptr or inst_ty.containsBorrow(zcu) or inst_ty.containsTaskHandle(zcu) or inst_ty.isAffine(zcu)) {
                const gop = try c.holder_index.getOrPut(c.arena, inst);
                if (!gop.found_existing) {
                    gop.value_ptr.* = c.num_holders;
                    c.num_holders += 1;
                }
            }
            switch (tag) {
                .gig_spawn => {
                    const extra = c.air.extraData(Air.GigSpawn, data.ty_pl.payload);
                    const scope_id = extra.data.scope_id;
                    const args: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.args_len]);
                    for (args) |arg_ref| {
                        const arg_idx = arg_ref.toIndex() orelse continue;
                        const arg_ty = c.air.typeOf(arg_ref, ip);
                        try c.ensurePointeeLayoutsResolved(arg_ty);
                        if (arg_ty.containsBorrow(zcu)) {
                            if (c.holder_index.get(arg_idx)) |hid| {
                                const gop = try c.scope_spawns.getOrPut(c.arena, scope_id);
                                if (!gop.found_existing) gop.value_ptr.* = .empty;
                                try gop.value_ptr.append(c.arena, hid);
                            }
                        }
                    }
                },
                .block => {
                    const sub = c.air.extraData(Air.Block, data.ty_pl.payload);
                    const sub_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[sub.end..][0..sub.data.body_len]);
                    try c.collectHoldersAndScopes(sub_body);
                },
                .dbg_inline_block => {
                    const sub = c.air.unwrapDbgBlock(inst);
                    try c.collectHoldersAndScopes(sub.body);
                },
                .loop => {
                    const sub = c.air.extraData(Air.Block, data.ty_pl.payload);
                    const sub_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[sub.end..][0..sub.data.body_len]);
                    try c.collectHoldersAndScopes(sub_body);
                },
                .cond_br => {
                    const extra = c.air.extraData(Air.CondBr, data.pl_op.payload);
                    const then_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.then_body_len]);
                    const else_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end + extra.data.then_body_len ..][0..extra.data.else_body_len]);
                    try c.collectHoldersAndScopes(then_body);
                    try c.collectHoldersAndScopes(else_body);
                },
                .@"try", .try_cold => {
                    const extra = c.air.extraData(Air.Try, data.pl_op.payload);
                    const err_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.body_len]);
                    try c.collectHoldersAndScopes(err_body);
                },
                .try_ptr, .try_ptr_cold => {
                    const extra = c.air.extraData(Air.TryPtr, data.ty_pl.payload);
                    const err_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.body_len]);
                    try c.collectHoldersAndScopes(err_body);
                },
                .switch_br, .loop_switch_br => {
                    const sb = c.air.unwrapSwitch(inst);
                    var it = sb.iterateCases();
                    while (it.next()) |case| {
                        try c.collectHoldersAndScopes(case.body);
                    }
                    try c.collectHoldersAndScopes(it.elseBody());
                },
                else => {},
            }
        }
    }

    fn computeLiveness(c: *Checker, main_body: []const Air.Inst.Index) Sema.CompileError!void {
        try c.collectHoldersAndScopes(main_body);
        if (c.num_holders == 0) return;
        const w = (c.num_holders + 63) / 64;
        c.words_per_set = w;
        const total_words = c.air.instructions.len * w;
        c.live_after_normal = try c.arena.alloc(u64, total_words);
        @memset(c.live_after_normal, 0);
        c.live_after_drop = try c.arena.alloc(u64, total_words);
        @memset(c.live_after_drop, 0);
        c.drop_proj_operands = try c.arena.alloc(u64, w);
        @memset(c.drop_proj_operands, 0);

        const zeros = try c.arena.alloc(u64, w);
        @memset(zeros, 0);
        const entry = try c.analyzeLivenessBackward(main_body, .{ .normal = zeros, .drop = zeros }, zeros);
        c.gpa.free(entry.normal);
        c.gpa.free(entry.drop);
    }

    fn saveLiveAfter(c: *Checker, inst: Air.Inst.Index, normal: []const u64, drop: []const u64) void {
        const w = c.words_per_set;
        const off = @as(usize, @backingInt(inst)) * w;
        @memcpy(c.live_after_normal[off..][0..w], normal);
        @memcpy(c.live_after_drop[off..][0..w], drop);
    }

    fn setHolderBit(words: []u64, hid: u32) void {
        words[hid / 64] |= @as(u64, 1) << @intCast(hid % 64);
    }

    fn markHolderRef(c: *const Checker, words: []u64, ref: Air.Inst.Ref) void {
        if (ref == .none) return;
        const idx = ref.toIndex() orelse return;
        if (c.holder_index.get(idx)) |hid| {
            setHolderBit(words, hid);
        }
        // Keep the underlying stack `alloc` slot live whenever a pointer projection (`ptr_cast`,
        // `struct_field_ptr*`, `ptr_elem_ptr`) derived from it is used later.
        const tags = c.air.instructions.items(.tag);
        const datas = c.air.instructions.items(.data);
        var cur = idx;
        var steps: usize = 0;
        while (steps < 32) : (steps += 1) {
            const next_ref: Air.Inst.Ref = switch (tags[@backingInt(cur)]) {
                .ptr_cast,
                .addrspace_cast,
                .optional_payload_ptr,
                .optional_payload_ptr_set,
                .unwrap_errunion_payload_ptr,
                .errunion_payload_ptr_set,
                .ptr_slice_ptr_ptr,
                .struct_field_ptr_index_0,
                .struct_field_ptr_index_1,
                .struct_field_ptr_index_2,
                .struct_field_ptr_index_3,
                => datas[@backingInt(cur)].ty_op.operand,
                .struct_field_ptr => c.air.extraData(Air.StructField, datas[@backingInt(cur)].ty_pl.payload).data.struct_operand,
                .ptr_elem_ptr => c.air.extraData(Air.Bin, datas[@backingInt(cur)].ty_pl.payload).data.lhs,
                .alloc, .ret_ptr => {
                    if (c.holder_index.get(cur)) |ahid| setHolderBit(words, ahid);
                    break;
                },
                else => break,
            };
            cur = next_ref.toIndex() orelse break;
        }
    }

    fn clearHolderInst(c: *const Checker, normal: []u64, drop: []u64, inst: Air.Inst.Index) void {
        if (c.holder_index.get(inst)) |hid| {
            const mask = ~(@as(u64, 1) << @intCast(hid % 64));
            normal[hid / 64] &= mask;
            drop[hid / 64] &= mask;
        }
    }

    fn bitOrInto(dst: []u64, src: []const u64) void {
        for (dst, src) |*d, s| d.* |= s;
    }

    fn bitMergeChanged(head: []u64, incoming: []const u64) bool {
        var changed = false;
        for (head, incoming) |*h, inc| {
            if ((inc & ~h.*) != 0) {
                h.* |= inc;
                changed = true;
            }
        }
        return changed;
    }

    fn isLiveAfterNormal(c: *const Checker, cur_inst: Air.Inst.Index, holder: Air.Inst.Index) bool {
        if (c.words_per_set == 0) return false;
        const hid = c.holder_index.get(holder) orelse return false;
        const off = @as(usize, @backingInt(cur_inst)) * c.words_per_set;
        return (c.live_after_normal[off + hid / 64] & (@as(u64, 1) << @intCast(hid % 64))) != 0;
    }

    fn isLiveAfterDrop(c: *const Checker, cur_inst: Air.Inst.Index, holder: Air.Inst.Index) bool {
        if (c.words_per_set == 0) return false;
        const hid = c.holder_index.get(holder) orelse return false;
        const off = @as(usize, @backingInt(cur_inst)) * c.words_per_set;
        return (c.live_after_drop[off + hid / 64] & (@as(u64, 1) << @intCast(hid % 64))) != 0;
    }

    fn analyzeLivenessBackward(
        c: *Checker,
        body: []const Air.Inst.Index,
        exit_live: LivePair,
        zeros: []const u64,
    ) Allocator.Error!LivePair {
        const w = c.words_per_set;
        const cur_normal = try c.gpa.alloc(u64, w);
        errdefer c.gpa.free(cur_normal);
        const cur_drop = try c.gpa.alloc(u64, w);
        errdefer c.gpa.free(cur_drop);
        @memcpy(cur_normal, exit_live.normal);
        @memcpy(cur_drop, exit_live.drop);

        const tags = c.air.instructions.items(.tag);
        const datas = c.air.instructions.items(.data);

        var idx: usize = body.len;
        while (idx > 0) {
            idx -= 1;
            const inst = body[idx];
            const tag = tags[@backingInt(inst)];
            const data = datas[@backingInt(inst)];

            switch (tag) {
                .ret, .ret_safe, .ret_load => {
                    c.saveLiveAfter(inst, zeros, zeros);
                    @memset(cur_normal, 0);
                    @memset(cur_drop, 0);
                    c.markHolderRef(cur_normal, data.un_op);
                },
                .unreach, .trap => {
                    c.saveLiveAfter(inst, zeros, zeros);
                    @memset(cur_normal, 0);
                    @memset(cur_drop, 0);
                },
                .br => {
                    const b_norm = c.block_exit_normal.get(data.br.block_inst) orelse zeros;
                    const b_drop = c.block_exit_drop.get(data.br.block_inst) orelse zeros;
                    c.saveLiveAfter(inst, b_norm, b_drop);
                    @memcpy(cur_normal, b_norm);
                    @memcpy(cur_drop, b_drop);
                    c.markHolderRef(cur_normal, data.br.operand);
                },
                .repeat => {
                    const l_norm = c.loop_head_normal.get(data.repeat.loop_inst) orelse zeros;
                    const l_drop = c.loop_head_drop.get(data.repeat.loop_inst) orelse zeros;
                    c.saveLiveAfter(inst, l_norm, l_drop);
                    @memcpy(cur_normal, l_norm);
                    @memcpy(cur_drop, l_drop);
                },
                .switch_dispatch => {
                    const l_norm = c.loop_head_normal.get(data.br.block_inst) orelse zeros;
                    const l_drop = c.loop_head_drop.get(data.br.block_inst) orelse zeros;
                    c.saveLiveAfter(inst, l_norm, l_drop);
                    @memcpy(cur_normal, l_norm);
                    @memcpy(cur_drop, l_drop);
                    c.markHolderRef(cur_normal, data.br.operand);
                },
                .block, .dbg_inline_block => {
                    c.saveLiveAfter(inst, cur_normal, cur_drop);
                    c.clearHolderInst(cur_normal, cur_drop, inst);
                    const sub_body: []const Air.Inst.Index = if (tag == .block) blk: {
                        const sub = c.air.extraData(Air.Block, data.ty_pl.payload);
                        break :blk @ptrCast(c.air.extra.items[sub.end..][0..sub.data.body_len]);
                    } else c.air.unwrapDbgBlock(inst).body;

                    const exit_norm = try c.arena.dupe(u64, cur_normal);
                    const exit_drp = try c.arena.dupe(u64, cur_drop);
                    try c.block_exit_normal.put(c.arena, inst, exit_norm);
                    try c.block_exit_drop.put(c.arena, inst, exit_drp);

                    const sub_entry = try c.analyzeLivenessBackward(sub_body, .{ .normal = exit_norm, .drop = exit_drp }, zeros);
                    defer {
                        c.gpa.free(sub_entry.normal);
                        c.gpa.free(sub_entry.drop);
                    }
                    @memcpy(cur_normal, sub_entry.normal);
                    @memcpy(cur_drop, sub_entry.drop);
                },
                .loop => {
                    c.saveLiveAfter(inst, zeros, zeros);
                    const sub = c.air.extraData(Air.Block, data.ty_pl.payload);
                    const sub_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[sub.end..][0..sub.data.body_len]);

                    const head_norm = try c.arena.alloc(u64, w);
                    @memset(head_norm, 0);
                    const head_drop = try c.arena.alloc(u64, w);
                    @memset(head_drop, 0);
                    try c.loop_head_normal.put(c.arena, inst, head_norm);
                    try c.loop_head_drop.put(c.arena, inst, head_drop);

                    while (true) {
                        const entry = try c.analyzeLivenessBackward(sub_body, .{ .normal = @constCast(zeros), .drop = @constCast(zeros) }, zeros);
                        const c1 = bitMergeChanged(head_norm, entry.normal);
                        const c2 = bitMergeChanged(head_drop, entry.drop);
                        if (!c1 and !c2) {
                            @memcpy(cur_normal, entry.normal);
                            @memcpy(cur_drop, entry.drop);
                            c.gpa.free(entry.normal);
                            c.gpa.free(entry.drop);
                            break;
                        }
                        c.gpa.free(entry.normal);
                        c.gpa.free(entry.drop);
                    }
                },
                .cond_br => {
                    c.saveLiveAfter(inst, cur_normal, cur_drop);
                    const extra = c.air.extraData(Air.CondBr, data.pl_op.payload);
                    const then_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.then_body_len]);
                    const else_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end + extra.data.then_body_len ..][0..extra.data.else_body_len]);

                    const then_e = try c.analyzeLivenessBackward(then_body, .{ .normal = cur_normal, .drop = cur_drop }, zeros);
                    defer {
                        c.gpa.free(then_e.normal);
                        c.gpa.free(then_e.drop);
                    }
                    const else_e = try c.analyzeLivenessBackward(else_body, .{ .normal = cur_normal, .drop = cur_drop }, zeros);
                    defer {
                        c.gpa.free(else_e.normal);
                        c.gpa.free(else_e.drop);
                    }
                    @memcpy(cur_normal, then_e.normal);
                    bitOrInto(cur_normal, else_e.normal);
                    @memcpy(cur_drop, then_e.drop);
                    bitOrInto(cur_drop, else_e.drop);
                    c.markHolderRef(cur_normal, data.pl_op.operand);
                },
                .@"try", .try_cold => {
                    c.saveLiveAfter(inst, cur_normal, cur_drop);
                    c.clearHolderInst(cur_normal, cur_drop, inst);
                    const extra = c.air.extraData(Air.Try, data.pl_op.payload);
                    const err_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.body_len]);
                    const err_e = try c.analyzeLivenessBackward(err_body, .{ .normal = @constCast(zeros), .drop = @constCast(zeros) }, zeros);
                    defer {
                        c.gpa.free(err_e.normal);
                        c.gpa.free(err_e.drop);
                    }
                    bitOrInto(cur_normal, err_e.normal);
                    bitOrInto(cur_drop, err_e.drop);
                    c.markHolderRef(cur_normal, data.pl_op.operand);
                },
                .try_ptr, .try_ptr_cold => {
                    c.saveLiveAfter(inst, cur_normal, cur_drop);
                    c.clearHolderInst(cur_normal, cur_drop, inst);
                    const extra = c.air.extraData(Air.TryPtr, data.ty_pl.payload);
                    const err_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.body_len]);
                    const err_e = try c.analyzeLivenessBackward(err_body, .{ .normal = @constCast(zeros), .drop = @constCast(zeros) }, zeros);
                    defer {
                        c.gpa.free(err_e.normal);
                        c.gpa.free(err_e.drop);
                    }
                    bitOrInto(cur_normal, err_e.normal);
                    bitOrInto(cur_drop, err_e.drop);
                    c.markHolderRef(cur_normal, extra.data.ptr);
                },
                .switch_br => {
                    c.saveLiveAfter(inst, cur_normal, cur_drop);
                    const sb = c.air.unwrapSwitch(inst);
                    const acc_norm = try c.gpa.alloc(u64, w);
                    defer c.gpa.free(acc_norm);
                    @memset(acc_norm, 0);
                    const acc_drop = try c.gpa.alloc(u64, w);
                    defer c.gpa.free(acc_drop);
                    @memset(acc_drop, 0);

                    var it = sb.iterateCases();
                    while (it.next()) |case| {
                        const ce = try c.analyzeLivenessBackward(case.body, .{ .normal = cur_normal, .drop = cur_drop }, zeros);
                        bitOrInto(acc_norm, ce.normal);
                        bitOrInto(acc_drop, ce.drop);
                        c.gpa.free(ce.normal);
                        c.gpa.free(ce.drop);
                    }
                    const ee = try c.analyzeLivenessBackward(it.elseBody(), .{ .normal = cur_normal, .drop = cur_drop }, zeros);
                    bitOrInto(acc_norm, ee.normal);
                    bitOrInto(acc_drop, ee.drop);
                    c.gpa.free(ee.normal);
                    c.gpa.free(ee.drop);

                    @memcpy(cur_normal, acc_norm);
                    @memcpy(cur_drop, acc_drop);
                    c.markHolderRef(cur_normal, sb.operand);
                },
                .loop_switch_br => {
                    c.saveLiveAfter(inst, cur_normal, cur_drop);
                    const sb = c.air.unwrapSwitch(inst);
                    const head_norm = try c.arena.alloc(u64, w);
                    @memset(head_norm, 0);
                    const head_drop = try c.arena.alloc(u64, w);
                    @memset(head_drop, 0);
                    try c.loop_head_normal.put(c.arena, inst, head_norm);
                    try c.loop_head_drop.put(c.arena, inst, head_drop);

                    const acc_norm = try c.gpa.alloc(u64, w);
                    defer c.gpa.free(acc_norm);
                    const acc_drop = try c.gpa.alloc(u64, w);
                    defer c.gpa.free(acc_drop);

                    while (true) {
                        @memset(acc_norm, 0);
                        @memset(acc_drop, 0);
                        var it = sb.iterateCases();
                        while (it.next()) |case| {
                            const ce = try c.analyzeLivenessBackward(case.body, .{ .normal = cur_normal, .drop = cur_drop }, zeros);
                            bitOrInto(acc_norm, ce.normal);
                            bitOrInto(acc_drop, ce.drop);
                            c.gpa.free(ce.normal);
                            c.gpa.free(ce.drop);
                        }
                        const ee = try c.analyzeLivenessBackward(it.elseBody(), .{ .normal = cur_normal, .drop = cur_drop }, zeros);
                        bitOrInto(acc_norm, ee.normal);
                        bitOrInto(acc_drop, ee.drop);
                        c.gpa.free(ee.normal);
                        c.gpa.free(ee.drop);
                        c.markHolderRef(acc_norm, sb.operand);

                        const c1 = bitMergeChanged(head_norm, acc_norm);
                        const c2 = bitMergeChanged(head_drop, acc_drop);
                        if (!c1 and !c2) {
                            @memcpy(cur_normal, acc_norm);
                            @memcpy(cur_drop, acc_drop);
                            break;
                        }
                    }
                },
                .gig_drop => {
                    c.saveLiveAfter(inst, cur_normal, cur_drop);
                    c.markHolderRef(cur_drop, data.pl_op.operand);
                },
                .gig_scope_end => {
                    c.saveLiveAfter(inst, cur_normal, cur_drop);
                    if (c.scope_spawns.get(data.pl_op.payload)) |hids| {
                        for (hids.items) |hid| setHolderBit(cur_normal, hid);
                    }
                    c.markHolderRef(cur_normal, data.pl_op.operand);
                },
                .dbg_var_ptr, .dbg_var_val, .dbg_arg_inline, .dbg_stmt, .dbg_empty_stmt => {
                    c.saveLiveAfter(inst, cur_normal, cur_drop);
                },
                else => {
                    c.saveLiveAfter(inst, cur_normal, cur_drop);
                    c.clearHolderInst(cur_normal, cur_drop, inst);
                    // A projection that Sema made only to feed a destructor uses its operand like the
                    // drop itself does: the use counts only if that drop still runs.
                    if (c.sema.gig_drop_projs.contains(inst)) {
                        c.markInstOperands(cur_drop, inst);
                        c.markInstOperands(c.drop_proj_operands, inst);
                    } else {
                        c.markInstOperands(cur_normal, inst);
                    }
                },
            }
        }

        return .{ .normal = cur_normal, .drop = cur_drop };
    }

    fn markInstOperands(c: *const Checker, words: []u64, inst: Air.Inst.Index) void {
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
            .c_va_arg,
            .c_va_copy,
            => c.markHolderRef(words, data.ty_op.operand),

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
            => c.markHolderRef(words, data.un_op),

            .store,
            .store_safe,
            .atomic_store_unordered,
            .atomic_store_monotonic,
            .atomic_store_release,
            .atomic_store_seq_cst,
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
                c.markHolderRef(words, data.bin_op.lhs);
                c.markHolderRef(words, data.bin_op.rhs);
            },

            .struct_field_ptr, .agg_field_val, .spirv_runtime_array_len => {
                const sf = c.air.extraData(Air.StructField, data.ty_pl.payload).data;
                c.markHolderRef(words, sf.struct_operand);
            },
            .field_parent_ptr => {
                const fp = c.air.extraData(Air.FieldParentPtr, data.ty_pl.payload).data;
                c.markHolderRef(words, fp.field_ptr);
            },
            .union_init => {
                const ui = c.air.extraData(Air.UnionInit, data.ty_pl.payload).data;
                c.markHolderRef(words, ui.init);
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
                c.markHolderRef(words, bin.lhs);
                c.markHolderRef(words, bin.rhs);
            },
            .select, .mul_add, .legalize_vec_store_elem => {
                const bin = c.air.extraData(Air.Bin, data.pl_op.payload).data;
                c.markHolderRef(words, data.pl_op.operand);
                c.markHolderRef(words, bin.lhs);
                c.markHolderRef(words, bin.rhs);
            },
            .cmp_vector, .cmp_vector_optimized => {
                const vc = c.air.extraData(Air.VectorCmp, data.ty_pl.payload).data;
                c.markHolderRef(words, vc.lhs);
                c.markHolderRef(words, vc.rhs);
            },
            .reduce, .reduce_optimized => {
                c.markHolderRef(words, data.reduce.operand);
            },
            .shuffle_one => {
                const unwrapped = c.air.unwrapShuffleOne(c.pt.zcu, inst);
                c.markHolderRef(words, unwrapped.operand);
            },
            .shuffle_two => {
                const unwrapped = c.air.unwrapShuffleTwo(c.pt.zcu, inst);
                c.markHolderRef(words, unwrapped.operand_a);
                c.markHolderRef(words, unwrapped.operand_b);
            },
            .prefetch => c.markHolderRef(words, data.prefetch.ptr),
            .atomic_load => c.markHolderRef(words, data.atomic_load.ptr),
            .atomic_rmw => {
                const rmw = c.air.extraData(Air.AtomicRmw, data.pl_op.payload).data;
                c.markHolderRef(words, data.pl_op.operand);
                c.markHolderRef(words, rmw.operand);
            },
            .cmpxchg_strong, .cmpxchg_weak => {
                const cx = c.air.extraData(Air.Cmpxchg, data.ty_pl.payload).data;
                c.markHolderRef(words, cx.ptr);
                c.markHolderRef(words, cx.expected_value);
                c.markHolderRef(words, cx.new_value);
            },
            .assembly => {
                const unwrapped = c.air.unwrapAsm(inst);
                for (unwrapped.outputs) |out| {
                    if (out != .none) c.markHolderRef(words, out);
                }
                for (unwrapped.inputs) |in_ref| c.markHolderRef(words, in_ref);
            },
            .aggregate_init => {
                const ty = data.ty_pl.ty;
                const zcu = c.pt.zcu;
                const len = ty.arrayLen(zcu);
                const elems: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[data.ty_pl.payload..][0..len]);
                for (elems) |e| c.markHolderRef(words, e);
            },
            .call, .call_always_tail, .call_never_tail, .call_never_inline => {
                const extra = c.air.extraData(Air.Call, data.pl_op.payload);
                c.markHolderRef(words, data.pl_op.operand);
                const args: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.args_len]);
                for (args) |a| c.markHolderRef(words, a);
            },
            .gig_spawn => {
                const extra = c.air.extraData(Air.GigSpawn, data.ty_pl.payload);
                c.markHolderRef(words, extra.data.callee);
                c.markHolderRef(words, extra.data.handle);
                const args: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.args_len]);
                for (args) |a| c.markHolderRef(words, a);
            },
            .wasm_memory_grow, .gig_scope_begin, .gig_region_end => c.markHolderRef(words, data.pl_op.operand),
            else => {},
        }
    }

    fn originOf(c: *const Checker, state: *const PathState, ref: Air.Inst.Ref) Origin {
        const idx = ref.toIndex() orelse return .static;
        if (state.origins.get(idx)) |o| return o;
        const root = state.resolveRoot(idx);
        const zcu = c.pt.zcu;
        if (c.localSlotRoot(root)) |sr| {
            if (c.air.typeOf(ref, &zcu.intern_pool).zigTypeTag(zcu) != .pointer) {
                return state.slot_origins.get(sr) orelse .static;
            }
        }
        if (state.origins.get(root)) |o| {
            if (o.lexical == .local_stack and c.air.typeOf(ref, &zcu.intern_pool).zigTypeTag(zcu) != .pointer) {
                return .{
                    .lexical = .static,
                    .task_scope = o.task_scope,
                    .param_mask = o.param_mask,
                    .deref_param_mask = o.deref_param_mask,
                    .task_param_mask = o.task_param_mask,
                    .loans = o.loans,
                };
            }
            return o;
        }
        return .static;
    }

    /// Returns the origin of borrows stored INSIDE the pointee of `ptr_ref` (excluding the pointer's own direct loan).
    fn pointeeValueOrigin(c: *const Checker, state: *const PathState, ptr_ref: Air.Inst.Ref) Allocator.Error!Origin {
        const idx = ptr_ref.toIndex() orelse return .static;
        if (c.localSlotRoot(idx)) |sr| {
            return state.slot_origins.get(idx) orelse state.slot_origins.get(sr) orelse .static;
        }
        if (state.pointee_origins.get(idx)) |po| return po;
        const root = state.resolveRoot(idx);
        if (state.pointee_origins.get(root)) |po| return po;
        return c.originOf(state, ptr_ref).promoteDirectParamsToDeref(c.arena);
    }

    /// Returns true if `ty` directly (without crossing a safe `&`/`[]` borrow) holds a typed `*raw`/`[*]raw`
    /// backing buffer pointer (as opposed to opaque `?*raw anyopaque` in `mem.Allocator`).
    fn hasBackingRawPtr(ty: Type, zcu: *const Zcu) bool {
        return hasBackingRawPtrDepth(ty, zcu, 0);
    }

    fn hasBackingRawPtrDepth(ty: Type, zcu: *const Zcu, depth: u8) bool {
        if (depth > 8) return true;
        const ip = &zcu.intern_pool;
        const base = ip.unwrapGigQual(ty.toIntern());
        return switch (ip.indexToKey(base)) {
            .ptr_type => |p| p.gig_flags.is_raw and ip.unwrapGigQual(p.child) != .anyopaque_type,
            .opt_type => |child| hasBackingRawPtrDepth(.fromInterned(child), zcu, depth + 1),
            .error_union_type => |eu| hasBackingRawPtrDepth(.fromInterned(eu.payload_type), zcu, depth + 1),
            .array_type => |arr| hasBackingRawPtrDepth(.fromInterned(arr.child), zcu, depth + 1),
            .vector_type => |vec| hasBackingRawPtrDepth(.fromInterned(vec.child), zcu, depth + 1),
            .tuple_type => |tup| blk: {
                for (tup.types.get(ip)) |ft| {
                    if (hasBackingRawPtrDepth(.fromInterned(ft), zcu, depth + 1)) break :blk true;
                }
                break :blk false;
            },
            .struct_type => blk: {
                const st = ip.loadStructType(base);
                for (st.field_types.get(ip)) |ft| {
                    if (ft == .none) continue;
                    if (hasBackingRawPtrDepth(.fromInterned(ft), zcu, depth + 1)) break :blk true;
                }
                break :blk false;
            },
            .union_type => blk: {
                const un = ip.loadUnionType(base);
                for (un.field_types.get(ip)) |ft| {
                    if (ft == .none) continue;
                    if (hasBackingRawPtrDepth(.fromInterned(ft), zcu, depth + 1)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }

    fn ensurePointeeLayoutsResolved(c: *Checker, ty: Type) Sema.CompileError!void {
        const zcu = c.pt.zcu;
        const ip = &zcu.intern_pool;
        if (ty.isGenericPoison()) return;
        const base = ip.unwrapGigQual(ty.toIntern());
        const gop = try c.resolved_pointee_tys.getOrPut(c.arena, base);
        if (gop.found_existing) return;

        switch (ip.indexToKey(base)) {
            .ptr_type => |p| try c.ensurePointeeLayoutsResolved(.fromInterned(p.child)),
            .opt_type => |child| try c.ensurePointeeLayoutsResolved(.fromInterned(child)),
            .error_union_type => |eu| try c.ensurePointeeLayoutsResolved(.fromInterned(eu.payload_type)),
            .array_type => |arr| try c.ensurePointeeLayoutsResolved(.fromInterned(arr.child)),
            .vector_type => |vec| try c.ensurePointeeLayoutsResolved(.fromInterned(vec.child)),
            .tuple_type => |tup| {
                for (tup.types.get(ip)) |ft| {
                    try c.ensurePointeeLayoutsResolved(.fromInterned(ft));
                }
            },
            .struct_type => {
                const st = ip.loadStructType(base);
                if (st.field_types.len > 0 and !zcu.analysis_in_progress.contains(.wrap(.{ .type_layout = base }))) {
                    try c.sema.ensureLayoutResolved(.fromInterned(base), c.srcLoc(), .field_queried);
                }
                const st_resolved = ip.loadStructType(base);
                for (st_resolved.field_types.get(ip)) |ft| {
                    if (ft == .none) continue;
                    try c.ensurePointeeLayoutsResolved(.fromInterned(ft));
                }
            },
            .union_type => {
                const un = ip.loadUnionType(base);
                if (un.field_types.len > 0 and !zcu.analysis_in_progress.contains(.wrap(.{ .type_layout = base }))) {
                    try c.sema.ensureLayoutResolved(.fromInterned(base), c.srcLoc(), .field_queried);
                }
                const un_resolved = ip.loadUnionType(base);
                for (un_resolved.field_types.get(ip)) |ft| {
                    if (ft == .none) continue;
                    try c.ensurePointeeLayoutsResolved(.fromInterned(ft));
                }
            },
            else => {},
        }
    }

    fn unwrapErrOpt(ty: Type, zcu: *const Zcu) Type {
        const ip = &zcu.intern_pool;
        var cur = ty;
        while (true) {
            switch (ip.indexToKey(ip.unwrapGigQual(cur.toIntern()))) {
                .error_union_type => |eu| cur = .fromInterned(eu.payload_type),
                .opt_type => |child| cur = .fromInterned(child),
                else => return cur,
            }
        }
    }

    /// Canonical place of `ref`: the canonical field place for field pointers, else the alias root
    /// (resolved again through `ptr_place` so a link chain ending on `.agg_field_val` reaches the field id).
    fn placeOf(c: *const Checker, state: *const PathState, idx: Air.Inst.Index) Air.Inst.Index {
        if (c.ptr_place.get(idx)) |p| return p;
        const root = state.resolveRoot(idx);
        return c.ptr_place.get(root) orelse root;
    }

    fn putAlias(c: *const Checker, state: *PathState, inst: Air.Inst.Index, target: Air.Inst.Index) Allocator.Error!void {
        if (c.ptr_place.get(target)) |canon| {
            if (canon != target) {
                @panic("internal compiler error: alias target is a non-canonical field projection (I1b)");
            }
        }
        try state.aliases.put(c.gpa, inst, target);
    }

    fn collectSubtreeFlags(c: *const Checker, gpa: Allocator, place: Air.Inst.Index, out: *std.ArrayListUnmanaged(u32)) Allocator.Error!void {
        if (c.flag_of_place.get(place)) |flag| {
            for (out.items) |existing| {
                if (existing == flag) break;
            } else try out.append(gpa, flag);
        }
        if (c.place_children.get(place)) |kids| {
            for (kids.items) |kid| {
                try c.collectSubtreeFlags(gpa, kid, out);
            }
        }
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

    /// The state of `place` on this path, taking the enclosing places into account: a field of a moved
    /// value is moved (and a field of a value that is moved on some paths is at least maybe moved),
    /// whatever was last recorded for the field itself.
    fn effectiveState(c: *const Checker, state: *const PathState, place: Air.Inst.Index) PlaceState {
        var result: PlaceState = state.places.get(place) orelse .initialized;
        if (result == .moved or result == .empty) return result;
        var cur = place;
        while (c.place_parent.get(cur)) |parent| {
            cur = parent;
            if (state.places.get(cur)) |ps| switch (ps) {
                .moved, .empty => return ps,
                .maybe_moved => result = .maybe_moved,
                .initialized => {},
            };
        }
        return result;
    }

    /// If `place`, or a value that contains it, was destroyed by a drop on a path that reaches here,
    /// returns that `gig_drop` instruction.
    fn wasDropped(c: *const Checker, state: *const PathState, place: Air.Inst.Index) ?Air.Inst.Index {
        var cur = place;
        while (true) {
            if (state.dropped.get(cur)) |drop_inst| return drop_inst;
            cur = c.place_parent.get(cur) orelse return null;
        }
    }

    /// Forgets what is recorded for the fields of `place`: the instruction that defines `place` runs
    /// again (a later round of a loop), so it is a new value and its fields are whole again.
    fn forgetDescendants(c: *const Checker, state: *PathState, place: Air.Inst.Index) void {
        const kids = c.place_children.get(place) orelse return;
        for (kids.items) |kid| {
            _ = state.places.remove(kid);
            _ = state.dropped.remove(kid);
            _ = state.parted.remove(kid);
            c.forgetDescendants(state, kid);
        }
    }

    /// `place` holds a new value: what was recorded for the old value and for its parts no longer applies.
    fn placeRedefined(c: *const Checker, state: *PathState, place: Air.Inst.Index) void {
        _ = state.dropped.remove(place);
        _ = state.parted.remove(place);
        c.forgetDescendants(state, place);
    }

    /// `place` was moved out or destroyed on its own: every value that contains it has lost a part.
    fn noteParted(c: *const Checker, state: *PathState, place: Air.Inst.Index) Allocator.Error!void {
        var cur = place;
        while (c.place_parent.get(cur)) |parent| {
            try state.parted.put(c.gpa, parent, {});
            cur = parent;
        }
    }

    /// If a place inside `place` was destroyed by a drop on a path that reaches here, returns that `gig_drop`.
    fn hasDroppedDescendant(c: *const Checker, state: *const PathState, place: Air.Inst.Index) ?Air.Inst.Index {
        const kids = c.place_children.get(place) orelse return null;
        for (kids.items) |kid| {
            if (state.dropped.get(kid)) |drop_inst| return drop_inst;
            if (c.hasDroppedDescendant(state, kid)) |drop_inst| return drop_inst;
        }
        return null;
    }

    fn registerOwnedTemp(c: *Checker, state: *const PathState, inst: Air.Inst.Index) Allocator.Error!void {
        if (c.sema.gig_unsafe_insts.contains(inst)) return;
        if (c.sema.gig_bound_drops.contains(inst)) return;
        if (c.place_parent.contains(inst)) return;
        if (c.placeOf(state, inst) != inst) return;
        try c.temp_places.put(c.arena, inst, {});
    }

    fn isTempFullyConsumed(c: *const Checker, state: *const PathState, place: Air.Inst.Index) bool {
        const zcu = c.pt.zcu;
        const ip = &zcu.intern_pool;
        if (c.sema.gig_bound_drops.contains(place)) return true;
        const ps = state.places.get(place) orelse return true;
        if (ps == .moved or ps == .empty) return true;

        // An unqualified struct, tuple, or array without its own destructor (including inside a non-`unique`
        // optional or error union, e.g. `if (move opt) |pair|` or `const a, const n = try mkTuple()`)
        // is consumed when every affine field or element has been consumed or bound (even if one branch
        // consumed the aggregate whole and another consumed each affine child, leaving `place` as `.maybe_moved`).
        var inner = c.air.typeOfIndex(place, ip);
        while (true) {
            if (inner.isUnique(zcu)) return false;
            const b = inner.unwrapGigQual(zcu);
            switch (b.zigTypeTag(zcu)) {
                .optional => inner = b.optionalChild(zcu),
                .error_union => inner = b.errorUnionPayload(zcu),
                else => break,
            }
        }
        const base = inner.unwrapGigQual(zcu);
        if (base.zigTypeTag(zcu) == .array) {
            const elem_ty = base.childType(zcu);
            if (!elem_ty.isAffine(zcu)) return false;
            const len: usize = @intCast(base.arrayLen(zcu));
            if (len == 0) return true;
            for (0..len) |ei| {
                const ep = c.field_canon.get(.{ .parent = place, .index = @intCast(ei) }) orelse return false;
                if (!c.isTempFullyConsumed(state, ep)) return false;
            }
            return true;
        }
        if (base.zigTypeTag(zcu) != .@"struct") return false;
        const field_count = base.structFieldCount(zcu);
        var any_affine = false;
        for (0..field_count) |fi| {
            const fty = base.fieldType(fi, zcu);
            if (!fty.isAffine(zcu)) continue;
            any_affine = true;
            const fp = c.field_canon.get(.{ .parent = place, .index = @intCast(fi) }) orelse return false;
            if (!c.isTempFullyConsumed(state, fp)) return false;
        }
        return any_affine;
    }

    fn checkExitedTemps(c: *Checker, state: *PathState, min_body_depth: u32) Sema.CompileError!void {
        const zcu = c.pt.zcu;
        const ip = &zcu.intern_pool;
        for (c.temp_places.keys()) |tmp| {
            const d = c.inst_body_depth.get(tmp) orelse continue;
            if (d < min_body_depth or d > state.body_depth) continue;
            if (!state.places.contains(tmp)) continue;
            if (!c.isTempFullyConsumed(state, tmp)) {
                const ty = c.air.typeOfIndex(tmp, ip);
                return c.failAt(
                    tmp,
                    "an owned temporary of type '{f}' is only borrowed and would never be destroyed; bind it to a 'const'",
                    .{ty.fmt(zcu)},
                );
            }
        }
        for (c.temp_places.keys()) |tmp| {
            const d = c.inst_body_depth.get(tmp) orelse continue;
            if (d < min_body_depth) continue;
            _ = state.places.remove(tmp);
            _ = state.dropped.remove(tmp);
            _ = state.parted.remove(tmp);
            c.forgetDescendants(state, tmp);
        }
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
                if (cur == root and ty.isDirectTaskHandle(c.pt.zcu)) {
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

    fn holderDropStillActive(c: *const Checker, state: *const PathState, holder: Air.Inst.Index) bool {
        const place = c.placeOf(state, holder);
        if (!state.places.contains(place)) {
            // Nothing is recorded for the holder. If destructors of its fields read it, assume that
            // they still run.
            const hid = c.holder_index.get(holder) orelse return false;
            return (c.drop_proj_operands[hid / 64] & (@as(u64, 1) << @intCast(hid % 64))) != 0;
        }
        // A holder inside a value that was moved away is gone with it: its destructor will not run here.
        const ps = c.effectiveState(state, place);
        return ps == .initialized or ps == .maybe_moved;
    }

    fn isVarPlace(c: *const Checker, place: Air.Inst.Index) bool {
        var cur = place;
        while (true) {
            if (c.sema.gig_var_slots.contains(cur)) return true;
            cur = c.place_parent.get(cur) orelse return false;
        }
    }

    fn failLiveBorrow(c: *Checker, cur_inst: Air.Inst.Index, comptime action: []const u8) Sema.CompileError {
        if (comptime std.mem.eql(u8, action, "assign")) {
            return c.failAt(cur_inst, "cannot assign to variable while a shared borrow is still active", .{});
        }
        return c.failAt(cur_inst, "cannot {s} unique value while a shared borrow is still active", .{action});
    }

    fn checkNoLiveBorrow(
        c: *Checker,
        state: *const PathState,
        root: Air.Inst.Index,
        cur_inst: Air.Inst.Index,
        concurrent: ?ConcurrentArgs,
        comptime action: []const u8,
    ) Sema.CompileError!void {
        if (concurrent) |conc| {
            for (conc.slice, 0..) |other_ref, oi| {
                if (oi == conc.self_idx) continue;
                const other_orig = c.originOf(state, other_ref);
                if (other_orig.loans.containsOverlap(c, root)) {
                    return c.failLiveBorrow(cur_inst, action);
                }
            }
        }
        if (c.words_per_set == 0) return;

        var oit = state.origins.iterator();
        while (oit.next()) |kv| {
            const holder = kv.key_ptr.*;
            if (c.binding_ptrs.contains(holder)) continue;
            const orig = kv.value_ptr.*;
            if (!orig.loans.containsOverlap(c, root)) continue;
            if (c.isLiveAfterNormal(cur_inst, holder) or
                (c.isLiveAfterDrop(cur_inst, holder) and c.holderDropStillActive(state, holder)))
            {
                return c.failLiveBorrow(cur_inst, action);
            }
        }

        var soit = state.slot_origins.iterator();
        while (soit.next()) |kv| {
            const holder = kv.key_ptr.*;
            const orig = kv.value_ptr.*;
            if (!orig.loans.containsOverlap(c, root)) continue;
            if (c.isLiveAfterNormal(cur_inst, holder) or
                (c.isLiveAfterDrop(cur_inst, holder) and c.holderDropStillActive(state, holder)))
            {
                return c.failLiveBorrow(cur_inst, action);
            }
        }
    }

    /// X3c: at a commit to `target_place` of the variable with slot `var_slot`, reject if any
    /// second name (`aliases` or `ptr_place`) overlapping `target_place` is still live after the
    /// commit (in normal use or by a drop marker).
    fn checkNoLiveSecondName(
        c: *Checker,
        state: *const PathState,
        target_place: Air.Inst.Index,
        var_slot: Air.Inst.Index,
        cur_inst: Air.Inst.Index,
    ) Sema.CompileError!void {
        var ait = state.aliases.iterator();
        while (ait.next()) |kv| {
            try c.checkSecondNameCandidate(state, kv.key_ptr.*, target_place, var_slot, cur_inst);
        }
        var pit = c.ptr_place.iterator();
        while (pit.next()) |kv| {
            try c.checkSecondNameCandidate(state, kv.key_ptr.*, target_place, var_slot, cur_inst);
        }
    }

    fn checkSecondNameCandidate(
        c: *Checker,
        state: *const PathState,
        cand: Air.Inst.Index,
        target_place: Air.Inst.Index,
        var_slot: Air.Inst.Index,
        cur_inst: Air.Inst.Index,
    ) Sema.CompileError!void {
        if (cand == var_slot) return;
        // Pointers into `var_slot` not exempted from X3a are checked by X3a (I2).
        if (c.localSlotRoot(cand) == var_slot and !c.binding_ptrs.contains(cand)) return;
        const cand_place = c.placeOf(state, cand);
        if (!c.placesOverlap(cand_place, target_place)) return;
        if (!c.holder_index.contains(cand)) {
            @panic("internal compiler error: instruction naming a variable place is not tracked by liveness (X3c)");
        }
        if (c.isLiveAfterNormal(cur_inst, cand) or c.isLiveAfterDrop(cur_inst, cand)) {
            return c.failAt(cur_inst, "cannot assign to variable while another binding or capture still refers to its old value; use 'move' where that binding is created or end its scope first", .{});
        }
    }

    fn consumeIfAffine(
        c: *Checker,
        state: *PathState,
        ref: Air.Inst.Ref,
        cur_inst: Air.Inst.Index,
        concurrent: ?ConcurrentArgs,
        comptime action: []const u8,
    ) Sema.CompileError!void {
        const idx = ref.toIndex() orelse return;
        const zcu = c.pt.zcu;
        const ty = c.air.typeOf(ref, &zcu.intern_pool);
        if (!ty.isAffine(zcu)) return;

        try c.checkNotMoved(state, ref);
        const root = c.placeOf(state, idx);
        try c.checkNoLiveBorrow(state, root, cur_inst, concurrent, action);
        try state.places.put(c.gpa, root, .moved);
        try c.noteParted(state, root);
        const gop = try c.consumers.getOrPut(c.gpa, root);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (gop.value_ptr.items) |known| {
            if (known == cur_inst) break;
        } else try gop.value_ptr.append(c.gpa, cur_inst);
        if (!c.sema.gig_inst_src.contains(cur_inst)) {
            if (c.sema.gig_inst_src.get(idx)) |ref_src| {
                try c.inst_src.put(c.arena, cur_inst, ref_src);
            }
        }
    }

    fn checkOriginValidAt(
        c: *Checker,
        origin: Origin,
        dest_depth: u32,
        active_regions: []const u32,
        active_scopes: []const u32,
        is_fn_return: bool,
    ) Sema.CompileError!void {
        const rdeps = frontend.Gir.ReturnRegionDeps.fromU32(c.return_region_deps);
        if (is_fn_return and rdeps.hasAnnotation()) {
            const allowed_direct: u15 = rdeps.direct;
            const allowed_deref: u15 = rdeps.direct | rdeps.deref;
            if (!origin.param_mask.isSubsetOfU15(allowed_direct)) {
                if (origin.param_mask.overlapsU15(rdeps.deref) and origin.param_mask.isSubsetOfU15(allowed_deref)) {
                    return c.fail("returned borrow borrows parameter directly, not just inner borrows of 'param.*'", .{});
                }
                return c.fail("returned borrow depends on parameter not listed in function's 'region(...)' annotation", .{});
            }
            if (!origin.deref_param_mask.isSubsetOfU15(allowed_deref)) {
                return c.fail("returned borrow depends on parameter not listed in function's 'region(...)' annotation", .{});
            }
        }
        if (!origin.task_scope.isNone()) {
            if (is_fn_return) {
                return c.fail("task handle cannot escape its enclosing 'scope' block", .{});
            }
            var found = false;
            for (active_scopes) |asid| {
                if (asid == origin.task_scope.scope_id) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                return c.fail("task handle cannot escape its enclosing 'scope' block", .{});
            }
        }
        switch (origin.lexical) {
            .static => {},
            .local_stack => |alloc_depth| {
                if (is_fn_return or alloc_depth > dest_depth) {
                    return c.fail("reference to local stack allocation escapes its enclosing scope", .{});
                }
            },
            .named_region => |nr| {
                if (is_fn_return) {
                    return c.fail("borrowed value escapes lexical region (dangling reference)", .{});
                }
                var found = false;
                for (active_regions) |rid| {
                    if (rid == nr.region_id) {
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    return c.fail("borrowed value escapes lexical region (dangling reference)", .{});
                }
            },
        }
        if (is_fn_return and !origin.loans.isEmpty()) {
            return c.fail("reference to local stack allocation escapes its enclosing scope", .{});
        }
    }

    fn checkOriginValidInState(
        c: *Checker,
        state: *const PathState,
        origin: Origin,
    ) Sema.CompileError!void {
        if (!origin.task_scope.isNone()) {
            if (state.activeScopeDepth(origin.task_scope.scope_id) == null) {
                return c.fail("task handle cannot escape its enclosing 'scope' block", .{});
            }
        }
        switch (origin.lexical) {
            .static => {},
            .local_stack => |alloc_depth| {
                if (alloc_depth > state.depth) {
                    return c.fail("reference to local stack allocation escapes its enclosing scope", .{});
                }
            },
            .named_region => |nr| {
                for (state.region_stack.items) |rf| {
                    if (rf.region_id == nr.region_id) break;
                } else {
                    return c.fail("borrowed value escapes lexical region (dangling reference)", .{});
                }
            },
        }
    }

    fn recordReturnOrigin(c: *Checker, origin: Origin, ty: Type) Allocator.Error!void {
        const zcu = c.pt.zcu;
        const effective = if (ty.containsTaskHandle(zcu)) origin else origin.withoutTask();
        if (!effective.isStatic()) {
            c.return_origin = try Origin.merge(c.arena, c.return_origin, effective);
        }
    }

    /// Origins are attached to values whose type holds a borrow or a task handle. A struct or union
    /// that holds only raw pointers (a view that `unsafe` code made from a reference) has no origin, so
    /// a `region(...)` clause on a function that returns one would be ignored on both sides of the call
    /// and the view could outlive what it points to. Such a clause is an error; the type has to hold a
    /// borrow (a zero-length field is enough) for the clause to mean something.
    fn checkRegionClauseHasCarrier(c: *Checker, callee_ty: Type, ret_ty: Type, call_inst: ?Air.Inst.Index) Sema.CompileError!void {
        const zcu = c.pt.zcu;
        const deps = callee_ty.fnReturnRegionDeps(zcu);
        if (deps.direct == 0 and deps.deref == 0) return;
        if (ret_ty.toIntern() == .none or ret_ty.isGenericPoison()) return;
        if (ret_ty.containsBorrow(zcu) or ret_ty.containsTaskHandle(zcu)) return;
        if (!ret_ty.containsEncapsulatedRawPtr(zcu)) return;
        const fmt = "'region(...)' cannot tie a result of type '{f}' to a parameter: the type holds a raw pointer but no borrow that the compiler can track; give it a borrow field (a zero-length one such as '_borrowed: [0]&T = .{{}}' is enough)";
        if (call_inst) |inst| return c.failAt(inst, fmt, .{ret_ty.fmt(zcu)});
        return c.fail(fmt, .{ret_ty.fmt(zcu)});
    }

    fn resolveCalleeSummary(
        c: *Checker,
        inst: Air.Inst.Index,
        callee_ref: Air.Inst.Ref,
    ) Sema.CompileError!?Zcu.GigReturnSummary {
        const zcu = c.pt.zcu;
        const ip = &zcu.intern_pool;
        const callee_ip = callee_ref.toInterned() orelse return null;
        const fn_ip: InternPool.Index = switch (ip.indexToKey(callee_ip)) {
            .func => ip.unwrapCoercedFunc(callee_ip),
            .ptr => |ptr| blk: {
                if (ptr.base_addr != .nav) return null;
                const nav = ip.getNav(ptr.base_addr.nav);
                const resolved = nav.resolved orelse return null;
                if (resolved.value == .none or !ip.isFuncBody(resolved.value)) return null;
                break :blk ip.unwrapCoercedFunc(resolved.value);
            },
            else => return null,
        };
        if (!ip.isFuncBody(fn_ip)) return null;
        if (zcu.gig_return_summaries.get(fn_ip)) |summary| return summary;

        const fn_info = zcu.funcInfo(fn_ip);
        if (fn_info.ty != fn_info.uncoerced_ty) return null;
        if (!Type.fromInterned(fn_info.ty).fnHasRuntimeBits(zcu)) return null;

        const unit: InternPool.AnalUnit = .wrap(.{ .func = fn_ip });
        if (zcu.analysis_in_progress.contains(unit) or
            zcu.failed_analysis.contains(unit) or
            zcu.transitive_failed_analysis.contains(unit))
        {
            return null;
        }

        const reason: Zcu.DependencyReason = .{
            .src = c.sema.gig_inst_src.get(inst) orelse c.srcLoc(),
            .type_layout_reason = undefined,
        };
        c.pt.ensureFuncBodyUpToDate(fn_ip, &reason) catch |err| switch (err) {
            error.AnalysisFail, error.Canceled => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return zcu.gig_return_summaries.get(fn_ip);
    }

    fn computeCallReturnOrigin(
        c: *Checker,
        inst: Air.Inst.Index,
        state: *const PathState,
        callee_ref: Air.Inst.Ref,
        callee_ty: Type,
        ret_ty: Type,
        args: []const Air.Inst.Ref,
    ) Sema.CompileError!Origin {
        const zcu = c.pt.zcu;
        const ip = &zcu.intern_pool;
        const ret_has_task = ret_ty.containsTaskHandle(zcu);
        const ret_has_borrow = ret_ty.containsBorrow(zcu);
        if (!ret_has_task and !ret_has_borrow) {
            try c.checkRegionClauseHasCarrier(callee_ty, ret_ty, inst);
            return .static;
        }

        const explicit_deps = callee_ty.fnReturnRegionDeps(zcu);
        const inferred_summary: ?Zcu.GigReturnSummary = if (!explicit_deps.hasAnnotation())
            try c.resolveCalleeSummary(inst, callee_ref)
        else
            null;
        const ret_payload_ty = unwrapErrOpt(ret_ty, zcu);
        const vtable_only_unique_ret = ret_payload_ty.isUnique(zcu) and !ret_ty.containsDataBorrow(zcu) and !ret_has_task;

        var ret_origin: Origin = .static;
        for (args, 0..) |arg_ref, arg_i| {
            const arg_ty = c.air.typeOf(arg_ref, ip);
            // A task handle's owning scope can NEVER be erased by omitting a parameter from `region(...)`.
            if (ret_has_task and arg_ty.containsTaskHandle(zcu)) {
                const arg_task_contributes: bool = if (inferred_summary) |sum|
                    if (arg_i >= 64) sum.overflow else (sum.task_mask & (@as(u64, 1) << @intCast(arg_i))) != 0
                else
                    true;
                if (arg_task_contributes) {
                    const task_part = c.originOf(state, arg_ref).onlyTask();
                    if (!task_part.isStatic()) {
                        ret_origin = try Origin.merge(c.arena, ret_origin, task_part);
                    }
                }
            }

            if (!ret_has_borrow) continue;

            var has_direct = false;
            var has_deref = false;
            if (explicit_deps.hasAnnotation()) {
                if (arg_i < 15) {
                    const bit: u4 = @intCast(arg_i);
                    const mask: u15 = @as(u15, 1) << bit;
                    has_direct = (explicit_deps.direct & mask) != 0;
                    has_deref = (explicit_deps.deref & mask) != 0;
                }
            } else if (inferred_summary) |sum| {
                if (arg_i >= 64) {
                    has_direct = sum.overflow;
                } else {
                    const bit: u6 = @intCast(arg_i);
                    const mask: u64 = @as(u64, 1) << bit;
                    has_direct = (sum.direct_mask & mask) != 0;
                    has_deref = (sum.deref_mask & mask) != 0;
                }
            } else if (arg_ty.canCarryOrigin(zcu)) {
                has_direct = true;
            }

            // `region(p.*)`: the result takes the borrows that are stored in what `p` points to. When the
            // pointee type cannot hold a borrow there is nothing to take.
            if (has_deref and !has_direct and arg_ty.zigTypeTag(zcu) == .pointer and
                !arg_ty.childType(zcu).containsBorrow(zcu)) continue;

            if (has_direct or has_deref) {
                if (arg_ref.toIndex()) |arg_idx| {
                    if (state.activeRegionForHandle(arg_idx)) |rf| {
                        ret_origin = try Origin.merge(c.arena, ret_origin, .{ .lexical = .{ .named_region = .{
                            .region_id = rf.region_id,
                            .depth = rf.depth,
                        } } });
                        continue;
                    }
                }
                const ao: Origin = if (has_direct and has_deref)
                    (try Origin.merge(
                        c.arena,
                        c.originOf(state, arg_ref),
                        try c.pointeeValueOrigin(state, arg_ref),
                    )).withoutTask()
                else if (has_deref)
                    (try c.pointeeValueOrigin(state, arg_ref)).withoutTask()
                else if (inferred_summary != null or explicit_deps.hasAnnotation()) blk: {
                    var o = c.originOf(state, arg_ref);
                    if (explicit_deps.hasAnnotation() and arg_ty.zigTypeTag(zcu) == .pointer and
                        arg_ty.childType(zcu).containsBorrow(zcu))
                    {
                        o = try Origin.merge(c.arena, o, try c.pointeeValueOrigin(state, arg_ref));
                    }
                    break :blk o.withoutTask();
                } else if (vtable_only_unique_ret) blk: {
                    if (arg_ty.zigTypeTag(zcu) == .pointer) {
                        const child_ty = arg_ty.childType(zcu);
                        if (child_ty.containsRawPtr(zcu) or child_ty.containsFnOrVTableBorrow(zcu) or child_ty.containsVTableStructByValue(zcu)) {
                            break :blk (try Origin.merge(
                                c.arena,
                                c.originOf(state, arg_ref),
                                try c.pointeeValueOrigin(state, arg_ref),
                            )).withoutTask();
                        }
                        break :blk .static;
                    }
                    if (arg_ty.containsFnOrVTableBorrow(zcu) or arg_ty.containsRawPtr(zcu)) {
                        break :blk c.originOf(state, arg_ref).withoutTask();
                    }
                    break :blk .static;
                } else c.originOf(state, arg_ref).withoutTask();

                if (!ao.isStatic()) {
                    ret_origin = try Origin.merge(c.arena, ret_origin, ao);
                }
            }
        }

        if (!ret_has_borrow) {
            return ret_origin.onlyTask();
        }
        if (!ret_has_task) {
            return ret_origin.withoutTask();
        }
        return ret_origin;
    }

    /// Folds the end state of one non-diverging arm into the merge state: the first arm replaces the
    /// pre-branch place and origin states, later arms join with them.
    fn joinArm(c: *Checker, state: *PathState, arm: *const PathState, first: bool) Allocator.Error!void {
        if (first) {
            try state.adoptPlaces(c.gpa, arm);
            try state.adoptOrigins(c.gpa, arm);
        } else {
            _ = try state.joinPlaces(c, c.gpa, arm);
            try state.mergeOrigins(c.gpa, c.arena, arm);
        }
    }

    /// Records that the optional / error union `ref` is known to hold no payload on this path.
    fn markEmpty(c: *Checker, state: *PathState, ref: Air.Inst.Ref) Allocator.Error!void {
        const idx = ref.toIndex() orelse return;
        const place = c.placeOf(state, idx);
        if (!c.air.typeOfIndex(place, &c.pt.zcu.intern_pool).isAffine(c.pt.zcu)) return;
        if (state.places.getPtr(place)) |ps| {
            if (ps.* == .initialized) ps.* = .empty;
        }
    }

    /// Turns a proven-unnecessary marker into a no-op so later passes never see it.
    fn eraseMarker(c: *Checker, inst: Air.Inst.Index) void {
        c.sema.air_instructions.items(.tag)[@backingInt(inst)] = .dbg_empty_stmt;
        c.sema.air_instructions.items(.data)[@backingInt(inst)] = .{ .no_op = {} };
    }

    /// Fail-closed origin merge for any unhandled AIR instruction whose result can carry a borrow.
    fn conservativeOperandOrigin(c: *Checker, state: *const PathState, inst: Air.Inst.Index) Allocator.Error!Origin {
        const tags = c.air.instructions.items(.tag);
        const datas = c.air.instructions.items(.data);
        const tag = tags[@backingInt(inst)];
        const data = datas[@backingInt(inst)];
        var acc: Origin = .static;
        switch (tag) {
            .arg,
            .alloc,
            .inferred_alloc,
            .inferred_alloc_comptime,
            .ret_ptr,
            .breakpoint,
            .dbg_empty_stmt,
            .dbg_stmt,
            .unreach,
            .trap,
            .repeat,
            .wasm_memory_size,
            .err_return_trace,
            .save_err_return_trace_index,
            .c_va_end,
            .work_item_id,
            .work_group_size,
            .work_group_id,
            .wrap_errunion_err,
            .gig_var_init,
            => {},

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
            .ret_addr,
            .frame_addr,
            => acc = try Origin.merge(c.arena, acc, c.originOf(state, data.un_op)),

            .gig_join,
            .slice_len,
            .ptr_slice_len_ptr,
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
            .ptr_from_int,
            .error_cast,
            .error_from_int,
            .int_from_error,
            .union_from_enum,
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
            .c_va_arg,
            .c_va_copy,
            .unwrap_errunion_err,
            .unwrap_errunion_err_ptr,
            => acc = try Origin.merge(c.arena, acc, c.originOf(state, data.ty_op.operand)),

            .field_parent_ptr => {
                const fp = c.air.extraData(Air.FieldParentPtr, data.ty_pl.payload).data;
                acc = try Origin.merge(c.arena, acc, c.originOf(state, fp.field_ptr));
            },

            .select, .mul_add, .legalize_vec_store_elem => {
                const bin = c.air.extraData(Air.Bin, data.pl_op.payload).data;
                acc = try Origin.merge(c.arena, acc, c.originOf(state, data.pl_op.operand));
                acc = try Origin.merge(c.arena, acc, c.originOf(state, bin.lhs));
                acc = try Origin.merge(c.arena, acc, c.originOf(state, bin.rhs));
            },

            .add_with_overflow,
            .sub_with_overflow,
            .mul_with_overflow,
            .shl_with_overflow,
            => {
                const bin = c.air.extraData(Air.Bin, data.ty_pl.payload).data;
                acc = try Origin.merge(c.arena, acc, c.originOf(state, bin.lhs));
                acc = try Origin.merge(c.arena, acc, c.originOf(state, bin.rhs));
            },

            .cmp_vector, .cmp_vector_optimized => {
                const vc = c.air.extraData(Air.VectorCmp, data.ty_pl.payload).data;
                acc = try Origin.merge(c.arena, acc, c.originOf(state, vc.lhs));
                acc = try Origin.merge(c.arena, acc, c.originOf(state, vc.rhs));
            },

            .reduce, .reduce_optimized => {
                acc = try Origin.merge(c.arena, acc, c.originOf(state, data.reduce.operand));
            },

            .shuffle_one => {
                const unwrapped = c.air.unwrapShuffleOne(c.pt.zcu, inst);
                acc = try Origin.merge(c.arena, acc, c.originOf(state, unwrapped.operand));
            },

            .shuffle_two => {
                const unwrapped = c.air.unwrapShuffleTwo(c.pt.zcu, inst);
                acc = try Origin.merge(c.arena, acc, c.originOf(state, unwrapped.operand_a));
                acc = try Origin.merge(c.arena, acc, c.originOf(state, unwrapped.operand_b));
            },

            .cmpxchg_strong, .cmpxchg_weak => {
                const cx = c.air.extraData(Air.Cmpxchg, data.ty_pl.payload).data;
                acc = try Origin.merge(c.arena, acc, c.originOf(state, cx.ptr));
                acc = try Origin.merge(c.arena, acc, c.originOf(state, cx.expected_value));
                acc = try Origin.merge(c.arena, acc, c.originOf(state, cx.new_value));
            },

            .atomic_load => acc = try Origin.merge(c.arena, acc, c.originOf(state, data.atomic_load.ptr)),

            .atomic_rmw => {
                const rmw = c.air.extraData(Air.AtomicRmw, data.pl_op.payload).data;
                acc = try Origin.merge(c.arena, acc, c.originOf(state, data.pl_op.operand));
                acc = try Origin.merge(c.arena, acc, c.originOf(state, rmw.operand));
            },

            .assembly => {
                const unwrapped = c.air.unwrapAsm(inst);
                for (unwrapped.inputs) |in_ref| {
                    acc = try Origin.merge(c.arena, acc, c.originOf(state, in_ref));
                }
            },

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
            => {
                acc = try Origin.merge(c.arena, acc, c.originOf(state, data.bin_op.lhs));
                acc = try Origin.merge(c.arena, acc, c.originOf(state, data.bin_op.rhs));
            },

            else => {},
        }
        return acc;
    }

    fn checkBody(c: *Checker, body: []const Air.Inst.Index, state: *PathState) Sema.CompileError!bool {
        const zcu = c.pt.zcu;
        const ip = &zcu.intern_pool;
        const tags = c.air.instructions.items(.tag);
        const datas = c.air.instructions.items(.data);

        for (body) |inst| {
            _ = try c.inst_depth.getOrPutValue(c.arena, inst, state.depth);
            _ = try c.inst_body_depth.getOrPutValue(c.arena, inst, state.body_depth);
            const tag = tags[@backingInt(inst)];
            if (!c.place_parent.contains(inst)) {
                c.placeRedefined(state, inst);
                if (tag != .arg and tag != .store and tag != .store_safe) {
                    try c.place_reset_sites.put(c.gpa, inst, inst);
                }
            }
            const data = datas[@backingInt(inst)];
            if (tag == .dbg_stmt) {
                c.cur_src = null;
                c.cur_dbg = .{
                    .line = data.dbg_stmt.line,
                    .column = data.dbg_stmt.column,
                };
                continue;
            }
            c.cur_src = c.sema.gig_inst_src.get(inst);
            if (!c.inst_src.contains(inst)) {
                try c.inst_src.put(c.arena, inst, c.srcLoc());
            }
            if (c.air.typeOfIndex(inst, ip).hasExposedRawPtr(zcu)) {
                c.has_raw_ops = true;
            }
            switch (tag) {
                .arg => {
                    const func = zcu.funcInfo(c.func_index);
                    const gir_pi = data.arg.gir_param_index;
                    const rt_pi: u32 = if (func.comptime_args.len != 0) blk: {
                        var count: u32 = 0;
                        const ct_args = func.comptime_args.get(ip);
                        for (ct_args[0..@min(gir_pi, ct_args.len)]) |ca| {
                            if (ca == .none) count += 1;
                        }
                        break :blk count;
                    } else gir_pi;
                    try c.param_indices.put(c.arena, inst, rt_pi);
                    const ty = data.arg.ty;
                    try c.ensurePointeeLayoutsResolved(ty);
                    if (ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                    }
                    if (ty.containsBorrow(zcu) or ty.containsTaskHandle(zcu)) {
                        const pset = try LoanSet.singleton(c.arena, rt_pi);
                        var arg_orig: Origin = .{};
                        if (ty.containsBorrow(zcu)) {
                            arg_orig.param_mask = pset;
                            if (ty.zigTypeTag(zcu) == .pointer) {
                                try state.pointee_origins.put(c.gpa, inst, .{ .deref_param_mask = pset });
                            }
                        }
                        if (ty.containsTaskHandle(zcu)) {
                            arg_orig.task_param_mask = pset;
                        }
                        if (!arg_orig.isStatic()) {
                            try state.origins.put(c.gpa, inst, arg_orig);
                        }
                    }
                },

                .alloc => {
                    try c.local_slot_root.put(c.gpa, inst, inst);
                    try c.binding_ptrs.put(c.gpa, inst, {});
                    try c.owned_slot_ptrs.put(c.gpa, inst, {});
                    if (!c.slot_env.contains(inst)) {
                        const active_r = try c.arena.alloc(u32, state.region_stack.items.len);
                        for (state.region_stack.items, 0..) |rf, ri| active_r[ri] = rf.region_id;
                        const active_s = try c.arena.alloc(u32, state.scope_stack.items.len);
                        for (state.scope_stack.items, 0..) |sf, si| active_s[si] = sf.scope_id;
                        try c.slot_env.put(c.arena, inst, .{
                            .is_ret_ptr = false,
                            .depth = state.depth,
                            .active_regions = active_r,
                            .active_scopes = active_s,
                        });
                    }
                    try state.origins.put(c.gpa, inst, .{ .lexical = .{ .local_stack = state.depth } });
                    const elem_ty = data.ty.childType(zcu);
                    try c.ensurePointeeLayoutsResolved(elem_ty);
                    if (elem_ty.isAffine(zcu) or zcu.gigTypeHasWipeOnDrop(elem_ty, 0) or c.sema.gig_var_slots.contains(inst)) {
                        try state.places.put(c.gpa, inst, .initialized);
                    }
                    _ = state.inited_vars.remove(inst);
                },

                .ret_ptr => {
                    // Caller-supplied destination storage outlives the function.
                    try c.local_slot_root.put(c.gpa, inst, inst);
                    try c.binding_ptrs.put(c.gpa, inst, {});
                    try c.owned_slot_ptrs.put(c.gpa, inst, {});
                    if (!c.slot_env.contains(inst)) {
                        try c.slot_env.put(c.arena, inst, .{
                            .is_ret_ptr = true,
                            .depth = 0,
                            .active_regions = &.{},
                            .active_scopes = &.{},
                        });
                    }
                    try state.origins.put(c.gpa, inst, .static);
                },

                .store, .store_safe => {
                    const dst_ptr = data.bin_op.lhs;
                    const val_ref = data.bin_op.rhs;
                    const dst_is_raw = c.air.typeOf(dst_ptr, ip).isRawPtr(zcu);
                    if (dst_is_raw) {
                        c.has_raw_ops = true;
                    }
                    if (!dst_is_raw) {
                        if (dst_ptr.toIndex()) |dst_idx| {
                            const slot_root = c.localSlotRoot(dst_idx) orelse dst_idx;
                            if (c.sema.gig_commit_stores.get(inst)) |commit| {
                                const target_place = c.placeOf(state, commit.place_ptr);
                                // O4: assigning to a part of a moved variable is rejected.
                                if (commit.is_partial) {
                                    try c.checkNotMovedProjection(state, commit.place_ptr.toRef());
                                }
                                // X3a: no live borrow overlapping the committed place.
                                try c.checkNoLiveBorrow(state, target_place, inst, null, "assign");
                                // X3b: the assigned value must not carry a loan overlapping the committed place.
                                const rhs_orig = c.originOf(state, val_ref);
                                if (rhs_orig.loans.containsOverlap(c, target_place)) {
                                    return c.failAt(inst, "cannot assign value that borrows from the assigned variable", .{});
                                }
                                if (val_ref.toIndex()) |v_idx| {
                                    if (state.pointee_origins.get(v_idx)) |po| {
                                        if (po.loans.containsOverlap(c, target_place)) {
                                            return c.failAt(inst, "cannot assign value that borrows from the assigned variable", .{});
                                        }
                                    }
                                }
                                // X3c: no live second name (alias / capture / projection) overlapping the committed place.
                                try c.checkNoLiveSecondName(state, target_place, commit.slot, inst);
                            } else if (c.sema.gig_var_slots.contains(slot_root) and state.inited_vars.contains(slot_root)) {
                                @panic("internal compiler error: unrecorded store into local variable slot after initialization");
                            }
                        }
                    }
                    // When AstGen/Sema spills an immutable `const` SSA value into a fresh local `alloc`
                    // (e.g. so `val.method()` or `&val.field` can take its address), treat the alloc as
                    // an alias of the original SSA value rather than consuming it as a move. The result of
                    // `move` is such a value too: `const b = move x;` is a place of its own. A store that
                    // consumed it would leave `b` moved: never destroyed, and rejected by a later `move b`.
                    const is_const_spill = blk: {
                        const d_idx = dst_ptr.toIndex() orelse break :blk false;
                        if (val_ref.toIndex() == null) break :blk false;
                        if (tags[@backingInt(d_idx)] != .alloc) break :blk false;
                        break :blk c.sema.gig_spill_allocs.contains(d_idx);
                    };
                    if (is_const_spill) {
                        const d_idx = dst_ptr.toIndex().?;
                        const v_idx = val_ref.toIndex().?;
                        try c.checkNotMoved(state, val_ref);
                        const v_root = c.placeOf(state, v_idx);
                        try c.putAlias(state, d_idx, v_root);
                        if (c.inst_depth.get(v_root)) |vd| {
                            try state.origins.put(c.gpa, d_idx, .{ .lexical = .{ .local_stack = vd } });
                        }
                        if (c.air.typeOf(val_ref, ip).isAffine(zcu) and !state.places.contains(v_root)) {
                            try state.places.put(c.gpa, v_root, .initialized);
                        }
                    } else {
                        try c.consumeIfAffine(state, val_ref, inst, null, "move");
                    }
                    if (dst_ptr.toIndex()) |dst_idx| {
                        const val_ty = c.air.typeOf(val_ref, ip);
                        const val_origin = c.originOf(state, val_ref);
                        const slot_root = c.localSlotRoot(dst_idx) orelse dst_idx;
                        if (c.slot_env.get(slot_root)) |senv| {
                            if (senv.is_ret_ptr) {
                                try c.recordReturnOrigin(val_origin, val_ty);
                            }
                            if (!val_origin.task_scope.isNone() or val_ty.containsTaskHandle(zcu) or val_ty.containsBorrow(zcu)) {
                                try c.checkOriginValidAt(
                                    val_origin,
                                    senv.depth,
                                    senv.active_regions,
                                    senv.active_scopes,
                                    senv.is_ret_ptr,
                                );
                            }
                        }
                        // Record the origin of the VALUE stored inside `slot_root` (and `dst_idx`)
                        // separately from `slot_root`'s own `.local_stack` address origin.
                        const is_whole_var_commit = if (c.sema.gig_commit_stores.get(inst)) |cm| !cm.is_partial else false;
                        if (is_whole_var_commit) {
                            if (val_origin.isStatic()) {
                                _ = state.slot_origins.remove(slot_root);
                            } else {
                                try state.slot_origins.put(c.gpa, slot_root, val_origin);
                            }
                        } else if (!val_origin.isStatic()) {
                            if (state.slot_origins.getPtr(slot_root)) |existing| {
                                existing.* = try Origin.merge(c.arena, existing.*, val_origin);
                            } else {
                                try state.slot_origins.put(c.gpa, slot_root, val_origin);
                            }
                            if (dst_idx != slot_root) {
                                if (state.slot_origins.getPtr(dst_idx)) |existing| {
                                    existing.* = try Origin.merge(c.arena, existing.*, val_origin);
                                } else {
                                    try state.slot_origins.put(c.gpa, dst_idx, val_origin);
                                }
                            }
                            // Propagate to any pointer projection of `slot_root` formed before this store.
                            var lsr_it = c.local_slot_root.iterator();
                            while (lsr_it.next()) |kv| {
                                const proj = kv.key_ptr.*;
                                if (proj == slot_root or kv.value_ptr.* != slot_root) continue;
                                if (c.binding_ptrs.contains(proj)) {
                                    if (state.slot_origins.getPtr(proj)) |existing| {
                                        existing.* = try Origin.merge(c.arena, existing.*, val_origin);
                                    } else {
                                        try state.slot_origins.put(c.gpa, proj, val_origin);
                                    }
                                }
                                if (state.origins.getPtr(proj)) |existing| {
                                    existing.* = try Origin.merge(c.arena, existing.*, val_origin);
                                }
                                if (state.pointee_origins.getPtr(proj)) |existing| {
                                    existing.* = try Origin.merge(c.arena, existing.*, val_origin);
                                } else {
                                    try state.pointee_origins.put(c.gpa, proj, val_origin);
                                }
                            }
                        }
                        if (!is_const_spill and !c.air.typeOf(dst_ptr, ip).isRawPtr(zcu) and (val_ty.isAffine(zcu) or zcu.gigTypeHasWipeOnDrop(val_ty, 0))) {
                            // The slot holds a new value (the operand slot of a labeled switch is
                            // stored again by `continue :sw`, including when the stored value is an
                            // interned constant): the place and its parts are whole again (O2).
                            const dst_place = c.placeOf(state, dst_idx);
                            if (c.sema.gig_fold_slot_stores.contains(inst)) {
                                // Stage 2b (L1/L2): store is always into an empty fold slot; no drop flag needed.
                                std.debug.assert(state.places.get(dst_place) == .moved);
                                c.placeRedefined(state, dst_place);
                                try state.places.put(c.gpa, dst_place, .initialized);
                            } else {
                                c.placeRedefined(state, dst_place);
                                try state.places.put(c.gpa, dst_place, .initialized);
                                if (val_ty.isAffine(zcu)) {
                                    try c.place_reset_sites.put(c.gpa, inst, dst_place);
                                }
                            }
                        }
                    }
                },

                .load => {
                    const ptr_ref = data.ty_op.operand;
                    const res_ty = data.ty_op.ty;
                    const ptr_ty = c.air.typeOf(ptr_ref, ip);
                    if (ptr_ty.isRawPtr(zcu)) {
                        c.has_raw_ops = true;
                    }
                    try c.checkNotMoved(state, ptr_ref);
                    if (res_ty.isAffine(zcu) and !ptr_ty.isRawPtr(zcu)) {
                        const is_owned_slot = if (ptr_ref.toIndex()) |p_idx|
                            c.owned_slot_ptrs.contains(p_idx)
                        else
                            !res_ty.hasRuntimeBits(zcu);
                        if (!is_owned_slot) {
                            return c.fail("cannot move or copy unique value of type '{f}' through a shared reference", .{res_ty.fmt(zcu)});
                        }
                    }
                    if (ptr_ref.toIndex()) |ptr_idx| {
                        if (res_ty.isAffine(zcu)) {
                            if (!ptr_ty.isRawPtr(zcu)) {
                                const p_tag = tags[@backingInt(ptr_idx)];
                                const is_slot_or_param = p_tag == .alloc or p_tag == .ret_ptr or p_tag == .arg;
                                if (!is_slot_or_param and !state.aliases.contains(ptr_idx) and !c.ptr_place.contains(ptr_idx)) {
                                    @panic("internal compiler error: load of owned value through unlinked pointer (I1a)");
                                }
                            }
                            if (c.sema.gig_fold_slot_loads.contains(inst)) {
                                // Stage 2b (L1/L3): move the fold slot into an independent immutable iteration binding.
                                const slot_place = c.placeOf(state, ptr_idx);
                                try state.places.put(c.gpa, slot_place, .moved);
                                try state.places.put(c.gpa, inst, .initialized);
                            } else {
                                // Destructured tuple/struct fields get independent affine places so
                                // moving one field (e.g. `raw_req`) does not falsely conflict with
                                // sibling fields (e.g. `conn1`).
                                const place_id = c.placeOf(state, ptr_idx);
                                try c.putAlias(state, inst, place_id);
                                if (!state.places.contains(place_id)) {
                                    try state.places.put(c.gpa, place_id, .initialized);
                                }
                                if (c.sema.gig_bound_drops.contains(inst)) {
                                    try c.sema.gig_bound_drops.put(c.sema.gpa, place_id, {});
                                }
                                if (c.sema.gig_with_targets.get(inst)) |with_target| {
                                    if (with_target.toIndex()) |wt_idx| {
                                        const wt_ty = c.air.typeOf(with_target, ip);
                                        if (wt_ty.isAffine(zcu)) {
                                            const wt_root = c.placeOf(state, wt_idx);
                                            if (!state.parted.contains(wt_root)) {
                                                try c.checkNotMoved(state, with_target);
                                            } else if (state.places.get(wt_root)) |ps| {
                                                if (ps == .moved or ps == .maybe_moved) {
                                                    return c.fail("use of moved value of type '{f}'", .{wt_ty.fmt(zcu)});
                                                }
                                            }
                                            try c.checkNoLiveBorrow(state, wt_root, inst, null, "move");
                                            try state.places.put(c.gpa, wt_root, .moved);
                                            try c.noteParted(state, wt_root);
                                            const gop = try c.consumers.getOrPut(c.gpa, wt_root);
                                            if (!gop.found_existing) gop.value_ptr.* = .empty;
                                            for (gop.value_ptr.items) |known| {
                                                if (known == inst) break;
                                            } else try gop.value_ptr.append(c.gpa, inst);
                                            if (!c.sema.gig_inst_src.contains(inst)) {
                                                if (c.sema.gig_inst_src.get(wt_idx)) |ref_src| {
                                                    try c.inst_src.put(c.arena, inst, ref_src);
                                                }
                                            }
                                        }
                                    }
                                    try c.registerOwnedTemp(state, place_id);
                                }
                            }
                        } else if (state.activeRegionForHandle(ptr_idx)) |rf| {
                            try c.putAlias(state, inst, rf.handle_inst);
                        }
                        var loaded_origin: Origin = if (state.activeRegionForHandle(ptr_idx)) |rf|
                            .{ .lexical = .{ .named_region = .{ .region_id = rf.region_id, .depth = rf.depth } } }
                        else if (!res_ty.containsBorrow(zcu) and !res_ty.containsTaskHandle(zcu))
                            .static
                        else if (c.localSlotRoot(ptr_idx)) |sr|
                            state.slot_origins.get(ptr_idx) orelse state.slot_origins.get(sr) orelse .static
                        else
                            c.originOf(state, ptr_ref);

                        if (!res_ty.containsTaskHandle(zcu)) {
                            loaded_origin = loaded_origin.withoutTask();
                        }

                        if (!loaded_origin.isStatic() and c.localSlotRoot(ptr_idx) == null and !hasBackingRawPtr(res_ty, zcu)) {
                            loaded_origin = try loaded_origin.promoteDirectParamsToDeref(c.arena);
                        }

                        if (!loaded_origin.isStatic()) {
                            try state.origins.put(c.gpa, inst, loaded_origin);
                        }
                    }
                },

                .gig_move => {
                    const src_ref = data.ty_op.operand;
                    try c.consumeIfAffine(state, src_ref, inst, null, "move");
                    const res_ty = data.ty_op.ty;
                    if (res_ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                        try c.registerOwnedTemp(state, inst);
                    }
                    const orig = c.originOf(state, src_ref);
                    const eff = if (res_ty.containsTaskHandle(zcu)) orig else orig.withoutTask();
                    if (!eff.isStatic() and (res_ty.containsBorrow(zcu) or eff.hasTask() or res_ty.containsTaskHandle(zcu))) {
                        try state.origins.put(c.gpa, inst, eff);
                    }
                },

                .gig_freeze => {
                    const src_ref = data.ty_op.operand;
                    const res_ty = data.ty_op.ty;
                    try c.consumeIfAffine(state, src_ref, inst, null, "freeze");
                    const orig = c.originOf(state, src_ref);
                    const eff = if (res_ty.containsTaskHandle(zcu)) orig else orig.withoutTask();
                    if (!eff.isStatic() and (res_ty.containsBorrow(zcu) or eff.hasTask())) {
                        try state.origins.put(c.gpa, inst, eff);
                    }
                },

                .gig_drop => {
                    const extra = c.air.extraData(Air.GigDrop, data.pl_op.payload).data;
                    const operand_ref = data.pl_op.operand;
                    const is_must = extra.kind == Air.GigDrop.must_consume;
                    const raw_ty = c.air.typeOf(operand_ref, ip);
                    const ty = if (extra.operand_is_ptr != 0) raw_ty.childType(zcu) else raw_ty;
                    const idx = operand_ref.toIndex() orelse {
                        try c.drop_records.put(c.gpa, inst, .{
                            .place = null,
                            .ty = ty,
                            .state = .moved,
                            .payload = data.pl_op.payload,
                        });
                        continue;
                    };
                    const place = c.placeOf(state, idx);
                    // One flag for each place that is dropped under a condition. Every move that takes the
                    // place with it (a move of the place or of a value that contains it) sets the flag.
                    const place_state = c.effectiveState(state, place);
                    // This drop destroys the whole value. On a path where a part of it was already moved
                    // out or destroyed, that part would be destroyed twice. The recorded states cannot
                    // tell this after a join (a part also counts as moved where the whole was moved), so
                    // the fact is kept per path in `parted`.
                    if (place_state != .moved and place_state != .empty and state.parted.contains(place)) {
                        if (is_must) {
                            return c.fail("unique value of type '{f}' must be consumed as a whole, but a field of it was moved out", .{ty.fmt(zcu)});
                        }
                        if (c.hasDroppedDescendant(state, place)) |prev_drop| {
                            return c.failAt(prev_drop, "a part of a value of type '{f}' is destroyed on some control-flow paths before the value itself, because it is bound to another name in an inner block (a capture or a second 'const'); write 'move' where it is bound so that the compiler can track it", .{ty.fmt(zcu)});
                        }
                        if (ty.unwrapGigQual(zcu).zigTypeTag(zcu) == .@"struct") {
                            return c.fail("cannot move a field out of a value of type '{f}': it has a destructor ('deinit') that needs the whole value", .{ty.fmt(zcu)});
                        }
                        return c.fail("cannot move a part out of a value of type '{f}': the value is destroyed as a whole; move the whole value instead", .{ty.fmt(zcu)});
                    }
                    switch (place_state) {
                        .moved, .empty => {
                            // The same drop in a later round of a loop: the value was created outside the
                            // loop and this drop destroyed it in an earlier round.
                            if (place_state == .moved and c.drops_run.contains(inst)) {
                                if (c.wasDropped(state, place)) |prev_drop| {
                                    return c.failAt(prev_drop, "a value of type '{f}' that was created outside the loop is destroyed inside it, because it is bound to another name there; write 'move' where it is bound", .{ty.fmt(zcu)});
                                }
                            }
                        },
                        .maybe_moved => {
                            if (is_must) {
                                return c.fail("unique value of type '{f}' is moved on some control-flow paths but not on others; a 'must_consume' value has to be consumed on every path", .{ty.fmt(zcu)});
                            }
                            if (extra.in_tail != 0) {
                                return c.fail("cannot 'tail return' while a value of type '{f}' is still owned by this frame: its destructor would have to run after the call; move it into the call or end its scope first", .{ty.fmt(zcu)});
                            }
                            // A drop does not set a drop flag. A value that an inner block destroyed
                            // through another name (a capture, `const b = a`) would be destroyed again.
                            if (c.wasDropped(state, place)) |prev_drop| {
                                return c.failAt(prev_drop, "a value of type '{f}' is destroyed on some control-flow paths before its scope ends, because it is bound to another name in an inner block (a capture or a second 'const'); write 'move' where it is bound so that the compiler can track it", .{ty.fmt(zcu)});
                            }
                            try c.checkNoLiveBorrow(state, place, inst, null, "drop");
                            try state.places.put(c.gpa, place, .moved);
                            try state.dropped.put(c.gpa, place, inst);
                            try c.noteParted(state, place);
                            try c.drops_run.put(c.gpa, inst, {});
                        },
                        .initialized => {
                            if (is_must) {
                                return c.fail("unique value of type '{f}' is marked 'must_consume' but is still owned when its scope ends; pass it on with 'move' (e.g. to its close function)", .{ty.fmt(zcu)});
                            }
                            if (extra.in_tail != 0) {
                                return c.fail("cannot 'tail return' while a value of type '{f}' is still owned by this frame: its destructor would have to run after the call; move it into the call or end its scope first", .{ty.fmt(zcu)});
                            }
                            try c.checkNoLiveBorrow(state, place, inst, null, "drop");
                            try state.places.put(c.gpa, place, .moved);
                            try state.dropped.put(c.gpa, place, inst);
                            try c.noteParted(state, place);
                            try c.drops_run.put(c.gpa, inst, {});
                        },
                    }
                    const rec_gop = try c.drop_records.getOrPut(c.gpa, inst);
                    if (rec_gop.found_existing) {
                        rec_gop.value_ptr.state = rec_gop.value_ptr.state.join(place_state);
                    } else {
                        rec_gop.value_ptr.* = .{
                            .place = place,
                            .ty = ty,
                            .state = place_state,
                            .payload = data.pl_op.payload,
                        };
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
                    try state.origins.put(c.gpa, inst, .{ .lexical = .{ .named_region = .{
                        .region_id = region_id,
                        .depth = state.depth,
                    } } });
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
                    if (data.pl_op.operand != .none) {
                        const res_ref = data.pl_op.operand;
                        const res_ty = c.air.typeOf(res_ref, ip);
                        const res_orig = c.originOf(state, res_ref);
                        if (!res_orig.task_scope.isNone() or res_ty.containsTaskHandle(zcu) or res_ty.containsBorrow(zcu)) {
                            try c.checkOriginValidInState(state, res_orig);
                            if (res_ty.zigTypeTag(zcu) == .pointer) {
                                try c.checkOriginValidInState(state, try c.pointeeValueOrigin(state, res_ref));
                            }
                        }
                    }
                    var oit = state.origins.iterator();
                    while (oit.next()) |kv| {
                        if (kv.value_ptr.lexical == .named_region and kv.value_ptr.lexical.named_region.region_id == region_id) {
                            if (c.isLiveAfterNormal(inst, kv.key_ptr.*) or c.isLiveAfterDrop(inst, kv.key_ptr.*)) {
                                return c.fail("borrowed value escapes lexical region (dangling reference)", .{});
                            }
                        }
                    }
                    var soit = state.slot_origins.iterator();
                    while (soit.next()) |kv| {
                        if (kv.value_ptr.lexical == .named_region and kv.value_ptr.lexical.named_region.region_id == region_id) {
                            if (c.isLiveAfterNormal(inst, kv.key_ptr.*) or c.isLiveAfterDrop(inst, kv.key_ptr.*)) {
                                return c.fail("borrowed value escapes lexical region (dangling reference)", .{});
                            }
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
                    if (data.pl_op.operand != .none) {
                        const res_ref = data.pl_op.operand;
                        const res_ty = c.air.typeOf(res_ref, ip);
                        const res_orig = c.originOf(state, res_ref);
                        if (!res_orig.task_scope.isNone() or res_ty.containsTaskHandle(zcu) or res_ty.containsBorrow(zcu)) {
                            try c.checkOriginValidInState(state, res_orig);
                            if (res_ty.zigTypeTag(zcu) == .pointer) {
                                try c.checkOriginValidInState(state, try c.pointeeValueOrigin(state, res_ref));
                            }
                        }
                    }
                    var oit = state.origins.iterator();
                    while (oit.next()) |kv| {
                        if (!kv.value_ptr.task_scope.isNone() and kv.value_ptr.task_scope.scope_id == scope_id) {
                            if (c.isLiveAfterNormal(inst, kv.key_ptr.*) or c.isLiveAfterDrop(inst, kv.key_ptr.*)) {
                                return c.fail("task handle cannot escape its enclosing 'scope' block", .{});
                            }
                        }
                    }
                    var soit = state.slot_origins.iterator();
                    while (soit.next()) |kv| {
                        if (!kv.value_ptr.task_scope.isNone() and kv.value_ptr.task_scope.scope_id == scope_id) {
                            if (c.isLiveAfterNormal(inst, kv.key_ptr.*) or c.isLiveAfterDrop(inst, kv.key_ptr.*)) {
                                return c.fail("task handle cannot escape its enclosing 'scope' block", .{});
                            }
                        }
                    }
                },

                .gig_var_init => {
                    if (data.un_op.toIndex()) |slot_idx| {
                        try state.inited_vars.put(c.gpa, slot_idx, {});
                    }
                },

                .gig_spawn => {
                    // The task was queued by an ordinary call of `std.lang.Scope.spawnTask` just before this
                    // marker: affine arguments were consumed when they were packed into its argument tuple.
                    // What is left to verify is where the task may read from and where its handle and result may go.
                    const extra = c.air.extraData(Air.GigSpawn, data.ty_pl.payload);
                    const scope_id = extra.data.scope_id;
                    const scope_depth = state.activeScopeDepth(scope_id) orelse {
                        return c.fail("'spawn' must appear inside an active 'scope' block", .{});
                    };
                    const args: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.args_len]);
                    for (args) |arg_ref| {
                        const arg_ty = c.air.typeOf(arg_ref, ip);
                        const arg_origin = c.originOf(state, arg_ref);
                        if (arg_origin.hasTask() or arg_ty.containsTaskHandle(zcu)) {
                            return c.fail("cannot capture a task handle inside another 'spawn'", .{});
                        }
                        // C1: an argument of `spawn` must not carry a loan on a mutable local `var`.
                        const borrows_var = arg_origin.loans.containsVarSlot(c) or
                            if (arg_ref.toIndex()) |ai|
                                (if (state.pointee_origins.get(ai)) |po| po.loans.containsVarSlot(c) else false)
                            else
                                false;
                        if (borrows_var) {
                            return c.failAt(inst, "spawned task cannot borrow a mutable local 'var'; pass a copy, move it, or borrow a 'const' or 'frozen' value instead", .{});
                        }
                        if (arg_ty.containsBorrow(zcu)) {
                            // Central Concurrency-Lifetime Rule: any borrowed capture must strictly outlive the scope!
                            switch (arg_origin.lexical) {
                                .static => {},
                                .local_stack => |d| if (d >= scope_depth) {
                                    return c.fail("spawned task borrows local memory that does not outlive the enclosing 'scope' block", .{});
                                },
                                .named_region => |nr| if (nr.depth >= scope_depth) {
                                    return c.fail("spawned task borrows memory from a region shorter than the enclosing 'scope' block", .{});
                                },
                            }
                        }
                    }

                    // Propagate the spawned callee's return-borrow origin onto the `Task` handle so `join`
                    // inherits the exact lifetimes/loans of the spawn arguments, while `task_scope` pins the
                    // handle itself to `scope_id`.
                    const callee_ty = c.air.typeOf(extra.data.callee, ip);
                    const spawned_ret_ty: Type = .fromInterned(zcu.typeToFunc(callee_ty).?.return_type);
                    try c.ensurePointeeLayoutsResolved(spawned_ret_ty);
                    var spawn_orig = try c.computeCallReturnOrigin(inst, state, extra.data.callee, callee_ty, spawned_ret_ty, args);
                    spawn_orig.task_scope = TaskScopeOrigin.merge(spawn_orig.task_scope, .{
                        .scope_id = scope_id,
                        .depth = scope_depth,
                    });

                    try c.consumeIfAffine(state, extra.data.handle, inst, null, "move");
                    try state.places.put(c.gpa, inst, .initialized);
                    try c.registerOwnedTemp(state, inst);
                    try state.origins.put(c.gpa, inst, spawn_orig);
                },

                .gig_join => {
                    if (c.sema.gig_join_tasks.get(inst)) |orig_task_ref| {
                        const task_orig = c.originOf(state, orig_task_ref);
                        if (!task_orig.task_scope.isNone() and state.activeScopeDepth(task_orig.task_scope.scope_id) == null) {
                            return c.fail("task handle cannot escape its enclosing 'scope' block", .{});
                        }
                    }
                    const call_res_ref = data.ty_op.operand;
                    const res_ty = data.ty_op.ty;
                    try c.consumeIfAffine(state, call_res_ref, inst, null, "join");
                    if (res_ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                        try c.registerOwnedTemp(state, inst);
                    }
                    var res_orig = c.originOf(state, call_res_ref);
                    if (!res_ty.containsTaskHandle(zcu)) {
                        res_orig = res_orig.withoutTask();
                    }
                    if (!res_orig.isStatic() and (res_ty.containsBorrow(zcu) or res_orig.hasTask())) {
                        try state.origins.put(c.gpa, inst, res_orig);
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
                            if (c.originOf(state, arg_ref).lexical == .local_stack) {
                                return c.fail("cannot pass reference to local stack variable to a guaranteed tail call", .{});
                            }
                        }
                    }

                    const callee_ty = c.air.typeOf(callee_ref, ip);
                    const ret_ty = c.air.typeOfIndex(inst, ip);
                    try c.ensurePointeeLayoutsResolved(ret_ty);

                    for (args, 0..) |arg_ref, arg_i| {
                        try c.checkNotMoved(state, arg_ref);
                        const arg_ty = c.air.typeOf(arg_ref, ip);
                        try c.ensurePointeeLayoutsResolved(arg_ty);
                        const arg_orig = c.originOf(state, arg_ref);
                        if (!arg_orig.task_scope.isNone() or arg_ty.containsTaskHandle(zcu) or arg_ty.containsBorrow(zcu)) {
                            try c.checkOriginValidInState(state, arg_orig);
                        }
                        if (arg_ty.hasExposedRawPtr(zcu)) {
                            c.has_raw_ops = true;
                        }
                        if (arg_ty.isAffine(zcu)) {
                            try c.consumeIfAffine(state, arg_ref, inst, .{ .slice = args, .self_idx = arg_i }, "move");
                        }
                    }

                    const ret_origin = try c.computeCallReturnOrigin(inst, state, callee_ref, callee_ty, ret_ty, args);

                    if (ret_ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                        try c.registerOwnedTemp(state, inst);
                    }
                    if (!ret_origin.isStatic() and (ret_ty.containsBorrow(zcu) or ret_origin.hasTask())) {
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
                    const res_ty: Type = if (tag == .struct_field_ptr) data.ty_pl.ty else data.ty_op.ty;
                    if (!c.sema.gig_drop_projs.contains(inst)) {
                        try c.checkNotMovedProjection(state, parent_ref);
                    }

                    var orig = if (res_ty.containsTaskHandle(zcu)) c.originOf(state, parent_ref) else c.originOf(state, parent_ref).withoutTask();
                    if (parent_ref.toIndex()) |p_idx| {
                        if (c.owned_slot_ptrs.contains(p_idx)) {
                            try c.owned_slot_ptrs.put(c.gpa, inst, {});
                        }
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

                        if (c.localSlotRoot(p_idx)) |sr| {
                            try c.local_slot_root.put(c.gpa, inst, sr);
                            if (state.slot_origins.get(p_idx) orelse state.slot_origins.get(sr)) |so| {
                                try state.pointee_origins.put(c.gpa, inst, so);
                            }
                            if (c.isTrackedPlace(state, parent_place) and res_ty.containsBorrow(zcu)) {
                                // Direct projection of a local affine variable: borrow only `field_place`
                                // (enabling disjoint sibling field moves!) plus any borrows stored in `sr`.
                                const slot_lex: Origin = state.origins.get(sr) orelse .static;
                                const slot_val: Origin = state.slot_origins.get(sr) orelse .static;
                                orig = try Origin.merge(c.arena, slot_lex, slot_val);
                                const fpid = try c.getOrCreatePlaceId(field_place);
                                orig.loans = try LoanSet.merge(c.arena, orig.loans, try LoanSet.singleton(c.arena, fpid));
                            } else if (state.slot_origins.get(sr)) |so| {
                                orig = try Origin.merge(c.arena, orig, so);
                            }
                        } else {
                            if (state.pointee_origins.get(p_idx)) |po| {
                                try state.pointee_origins.put(c.gpa, inst, po);
                            }
                            if (c.isTrackedPlace(state, parent_place) and res_ty.containsBorrow(zcu)) {
                                const fpid = try c.getOrCreatePlaceId(field_place);
                                orig.loans = try LoanSet.merge(c.arena, orig.loans, try LoanSet.singleton(c.arena, fpid));
                            }
                        }
                    }
                    // A projection that Sema made only to run a destructor is not a borrow: it cannot
                    // escape, and it must not block the destructors of the sibling fields.
                    if (!orig.isStatic() and (res_ty.containsBorrow(zcu) or orig.hasTask()) and !c.sema.gig_drop_projs.contains(inst)) {
                        try state.origins.put(c.gpa, inst, orig);
                    }
                },

                .agg_field_val => {
                    const sf = c.air.extraData(Air.StructField, data.ty_pl.payload).data;
                    const res_ty = data.ty_pl.ty;
                    if (!c.sema.gig_drop_projs.contains(inst)) {
                        try c.checkNotMovedProjection(state, sf.struct_operand);
                    }
                    const orig = c.originOf(state, sf.struct_operand);
                    const eff_orig = if (res_ty.containsTaskHandle(zcu)) orig else orig.withoutTask();
                    if (!eff_orig.isStatic() and (res_ty.containsBorrow(zcu) or eff_orig.hasTask())) {
                        try state.origins.put(c.gpa, inst, eff_orig);
                    }
                    if (res_ty.isAffine(zcu)) {
                        if (sf.struct_operand.toIndex()) |agg_idx| {
                            const agg_ty = c.air.typeOf(sf.struct_operand, ip);
                            const parent_place = c.placeOf(state, agg_idx);
                            if (agg_ty.zigTypeTag(zcu) == .@"union") {
                                try c.putAlias(state, inst, parent_place);
                            } else {
                                if (!state.places.contains(parent_place) and agg_ty.isAffine(zcu)) {
                                    try state.places.put(c.gpa, parent_place, .initialized);
                                }
                                const field_place = try c.fieldPlace(parent_place, sf.field_index, inst);
                                try c.ptr_place.put(c.gpa, inst, field_place);
                                if (!state.places.contains(field_place)) {
                                    try state.places.put(c.gpa, field_place, .initialized);
                                }
                            }
                        } else {
                            try state.places.put(c.gpa, inst, .initialized);
                        }
                    }
                },

                .slice_ptr,
                .array_to_slice,
                .bit_cast,
                .bit_cast_safe,
                .ptr_cast,
                .addrspace_cast,
                .error_cast,
                .optional_payload,
                .optional_payload_ptr,
                .optional_payload_ptr_set,
                .wrap_optional,
                .unwrap_errunion_payload,
                .unwrap_errunion_payload_ptr,
                .errunion_payload_ptr_set,
                .wrap_errunion_payload,
                .ptr_slice_ptr_ptr,
                => {
                    const op_ref = data.ty_op.operand;
                    const res_ty = data.ty_op.ty;
                    const is_var_ref = c.sema.gig_var_refs.contains(inst);
                    if (is_var_ref) {
                        try c.checkNotMovedProjection(state, op_ref);
                    } else {
                        try c.checkNotMoved(state, op_ref);
                    }
                    var orig = c.originOf(state, op_ref);
                    if (op_ref.toIndex()) |op_idx| {
                        const root = c.placeOf(state, op_idx);
                        const op_ty = c.air.typeOf(op_ref, ip);
                        // Do not treat a `const` binding's canonical container (`makePtrConst` or `AstGen.ref_table`
                        // spill `*T -> &T` with identical child type) as a standalone user borrow of itself;
                        // borrows derived from it still inherit `orig.loans` through calls, fields, and aggregates.
                        // X2: references produced by `gig_var_ref` are NOT exempt (`binding_ptrs`) so every
                        // borrow of a local `var` is checked by X3a and C1.
                        const is_make_ptr_const = !is_var_ref and tag == .ptr_cast and tags[@backingInt(op_idx)] == .alloc and
                            op_ty.zigTypeTag(zcu) == .pointer and res_ty.zigTypeTag(zcu) == .pointer and
                            res_ty.isConstPtr(zcu) and !res_ty.isRawPtr(zcu) and
                            op_ty.childType(zcu).eql(res_ty.childType(zcu));
                        if (is_make_ptr_const or is_var_ref) {
                            if (is_make_ptr_const) {
                                try c.binding_ptrs.put(c.gpa, inst, {});
                            }
                            if (c.owned_slot_ptrs.contains(op_idx)) {
                                try c.owned_slot_ptrs.put(c.gpa, inst, {});
                            }
                        } else if ((tag == .optional_payload_ptr or tag == .optional_payload_ptr_set or
                            tag == .unwrap_errunion_payload_ptr or tag == .errunion_payload_ptr_set) and
                            c.owned_slot_ptrs.contains(op_idx))
                        {
                            try c.owned_slot_ptrs.put(c.gpa, inst, {});
                        }
                        if (op_ty.zigTypeTag(zcu) == .pointer and res_ty.zigTypeTag(zcu) == .pointer) {
                            if (c.localSlotRoot(op_idx)) |sr| {
                                try c.local_slot_root.put(c.gpa, inst, sr);
                                if (state.slot_origins.get(op_idx) orelse state.slot_origins.get(sr)) |so| {
                                    try state.pointee_origins.put(c.gpa, inst, so);
                                    if (is_make_ptr_const or is_var_ref) {
                                        try state.slot_origins.put(c.gpa, inst, so);
                                    }
                                    orig = try Origin.merge(c.arena, orig, so);
                                }
                            } else if (state.pointee_origins.get(op_idx)) |po| {
                                try state.pointee_origins.put(c.gpa, inst, po);
                            }
                        }
                        if (res_ty.containsBorrow(zcu) and op_ty.zigTypeTag(zcu) == .pointer) {
                            const place = c.placeOf(state, op_idx);
                            if (c.isTrackedPlace(state, place)) {
                                const pid = try c.getOrCreatePlaceId(place);
                                orig.loans = try LoanSet.merge(c.arena, orig.loans, try LoanSet.singleton(c.arena, pid));
                            }
                        }
                        const is_linked_safe_ptr = (tag == .ptr_cast or tag == .addrspace_cast or
                            tag == .optional_payload_ptr or tag == .optional_payload_ptr_set or
                            tag == .unwrap_errunion_payload_ptr or tag == .errunion_payload_ptr_set) and
                            op_ty.zigTypeTag(zcu) == .pointer and res_ty.zigTypeTag(zcu) == .pointer and
                            !res_ty.isRawPtr(zcu);
                        const is_qual_unwrap_bitcast = tag == .bit_cast and op_ty.isAffine(zcu) and
                            op_ty.unwrapGigQual(zcu).eql(res_ty.unwrapGigQual(zcu));
                        if (is_make_ptr_const or is_linked_safe_ptr or is_qual_unwrap_bitcast) {
                            try c.putAlias(state, inst, root);
                        } else if (res_ty.isAffine(zcu)) {
                            if (op_ty.isAffine(zcu) or state.places.contains(root)) {
                                try c.putAlias(state, inst, root);
                            } else {
                                try state.places.put(c.gpa, inst, .initialized);
                            }
                        }
                    }
                    const eff_orig = if (res_ty.containsTaskHandle(zcu)) orig else orig.withoutTask();
                    if (!eff_orig.isStatic() and (res_ty.containsBorrow(zcu) or eff_orig.hasTask())) {
                        try state.origins.put(c.gpa, inst, eff_orig);
                    }
                },

                .ptr_add, .ptr_sub, .slice, .slice_elem_ptr, .ptr_elem_ptr => {
                    const bin = c.air.extraData(Air.Bin, data.ty_pl.payload).data;
                    const res_ty = data.ty_pl.ty;
                    try c.checkNotMoved(state, bin.lhs);
                    try c.checkNotMoved(state, bin.rhs);
                    var orig = c.originOf(state, bin.lhs).withoutTask();
                    if (bin.lhs.toIndex()) |lhs_idx| {
                        if (tag == .ptr_elem_ptr) {
                            if (c.localSlotRoot(lhs_idx)) |sr| {
                                try c.local_slot_root.put(c.gpa, inst, sr);
                                if (state.slot_origins.get(sr)) |so| {
                                    try state.pointee_origins.put(c.gpa, inst, so);
                                    orig = try Origin.merge(c.arena, orig, so.withoutTask());
                                }
                            } else if (state.pointee_origins.get(lhs_idx)) |po| {
                                try state.pointee_origins.put(c.gpa, inst, po);
                            }
                        } else if (c.localSlotRoot(lhs_idx)) |sr| {
                            if (state.slot_origins.get(sr)) |so| {
                                orig = try Origin.merge(c.arena, orig, so.withoutTask());
                            }
                        } else if (state.pointee_origins.get(lhs_idx)) |po| {
                            try state.pointee_origins.put(c.gpa, inst, po);
                        }
                        if (res_ty.containsBorrow(zcu)) {
                            const place = c.placeOf(state, lhs_idx);
                            if (c.isTrackedPlace(state, place)) {
                                const pid = try c.getOrCreatePlaceId(place);
                                orig.loans = try LoanSet.merge(c.arena, orig.loans, try LoanSet.singleton(c.arena, pid));
                            }
                        }
                    }
                    if (!orig.isStatic() and res_ty.containsBorrow(zcu)) {
                        try state.origins.put(c.gpa, inst, orig);
                    }
                },

                .slice_elem_val, .ptr_elem_val, .array_elem_val => {
                    const destructure_idx = if (tag == .array_elem_val) c.sema.gig_destructure_elems.get(inst) else null;
                    if (destructure_idx != null) {
                        try c.checkNotMovedProjection(state, data.bin_op.lhs);
                    } else {
                        try c.checkNotMoved(state, data.bin_op.lhs);
                    }
                    try c.checkNotMoved(state, data.bin_op.rhs);
                    const res_ty = c.air.typeOfIndex(inst, ip);
                    if (res_ty.isAffine(zcu)) {
                        if (destructure_idx) |elem_idx| {
                            if (data.bin_op.lhs.toIndex()) |lhs_idx| {
                                const lhs_ty = c.air.typeOf(data.bin_op.lhs, ip);
                                const parent_place = c.placeOf(state, lhs_idx);
                                if (!state.places.contains(parent_place) and lhs_ty.isAffine(zcu)) {
                                    try state.places.put(c.gpa, parent_place, .initialized);
                                }
                                const elem_place = try c.fieldPlace(parent_place, elem_idx, inst);
                                try c.ptr_place.put(c.gpa, inst, elem_place);
                                if (!state.places.contains(elem_place)) {
                                    try state.places.put(c.gpa, elem_place, .initialized);
                                }
                            } else {
                                try state.places.put(c.gpa, inst, .initialized);
                            }
                        } else {
                            const lhs_ty = c.air.typeOf(data.bin_op.lhs, ip);
                            const is_raw_indexing = tag == .ptr_elem_val and lhs_ty.isRawPtr(zcu);
                            if (!is_raw_indexing) {
                                return c.fail("cannot move or copy unique value of type '{f}' out of array or slice by index; borrow the element with '&' instead", .{res_ty.fmt(zcu)});
                            }
                            try state.places.put(c.gpa, inst, .initialized);
                        }
                    }
                    if (res_ty.containsBorrow(zcu) or res_ty.containsTaskHandle(zcu)) {
                        var is_local_slot = false;
                        var orig: Origin = if (tag == .ptr_elem_val) blk: {
                            if (data.bin_op.lhs.toIndex()) |lhs_idx| {
                                if (c.localSlotRoot(lhs_idx)) |sr| {
                                    is_local_slot = true;
                                    break :blk state.slot_origins.get(lhs_idx) orelse state.slot_origins.get(sr) orelse .static;
                                }
                            }
                            break :blk c.originOf(state, data.bin_op.lhs);
                        } else c.originOf(state, data.bin_op.lhs);
                        if (!orig.isStatic() and !is_local_slot and tag != .array_elem_val and !hasBackingRawPtr(res_ty, zcu)) {
                            orig = try orig.promoteDirectParamsToDeref(c.arena);
                        }
                        const eff_orig = if (res_ty.containsTaskHandle(zcu)) orig else orig.withoutTask();
                        if (!eff_orig.isStatic() and (res_ty.containsBorrow(zcu) or eff_orig.hasTask())) {
                            try state.origins.put(c.gpa, inst, eff_orig);
                        }
                    }
                },

                .int_from_ptr => {
                    try c.checkNotMoved(state, data.ty_op.operand);
                },

                .aggregate_init => {
                    const ty = data.ty_pl.ty;
                    const len = ty.arrayLen(zcu);
                    const elems: []const Air.Inst.Ref = @ptrCast(c.air.extra.items[data.ty_pl.payload..][0..len]);
                    var merged_orig: Origin = .static;
                    for (elems, 0..) |e, ei| {
                        try c.checkNotMoved(state, e);
                        try c.consumeIfAffine(state, e, inst, .{ .slice = elems, .self_idx = ei }, "move");
                        merged_orig = try Origin.merge(c.arena, merged_orig, c.originOf(state, e));
                    }
                    if (ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                        try c.registerOwnedTemp(state, inst);
                    }
                    const eff_merged = if (ty.containsTaskHandle(zcu)) merged_orig else merged_orig.withoutTask();
                    if (!eff_merged.isStatic() and (ty.containsBorrow(zcu) or eff_merged.hasTask())) {
                        try state.origins.put(c.gpa, inst, eff_merged);
                    }
                },

                .union_init => {
                    const ui = c.air.extraData(Air.UnionInit, data.ty_pl.payload).data;
                    const ty = data.ty_pl.ty;
                    try c.checkNotMoved(state, ui.init);
                    try c.consumeIfAffine(state, ui.init, inst, null, "move");
                    const orig = c.originOf(state, ui.init);
                    if (ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                        try c.registerOwnedTemp(state, inst);
                    }
                    const eff_orig = if (ty.containsTaskHandle(zcu)) orig else orig.withoutTask();
                    if (!eff_orig.isStatic() and (ty.containsBorrow(zcu) or eff_orig.hasTask())) {
                        try state.origins.put(c.gpa, inst, eff_orig);
                    }
                },

                .block, .dbg_inline_block => {
                    const prev_baseline = c.cur_baseline;
                    const prev_src = c.cur_src;
                    const prev_dbg = c.cur_dbg;
                    const sub_body: []const Air.Inst.Index = if (tag == .block) blk: {
                        const sub = c.air.extraData(Air.Block, data.ty_pl.payload);
                        break :blk @ptrCast(c.air.extra.items[sub.end..][0..sub.data.body_len]);
                    } else blk: {
                        const sub = c.air.unwrapDbgBlock(inst);
                        if (ip.isFuncBody(sub.func)) {
                            const fn_nav = ip.getNav(zcu.funcInfo(sub.func).owner_nav);
                            if (fn_nav.analysis) |an| {
                                c.cur_baseline = .{ .inst = an.gir_index, .node = .main };
                                c.cur_src = null;
                                c.cur_dbg = null;
                            }
                        }
                        break :blk sub.body;
                    };
                    defer if (tag == .dbg_inline_block) {
                        c.cur_baseline = prev_baseline;
                        c.cur_src = prev_src;
                        c.cur_dbg = prev_dbg;
                    };

                    const active_r = try c.arena.alloc(u32, state.region_stack.items.len);
                    for (state.region_stack.items, 0..) |rf, ri| active_r[ri] = rf.region_id;
                    const active_s = try c.arena.alloc(u32, state.scope_stack.items.len);
                    for (state.scope_stack.items, 0..) |sf, si| active_s[si] = sf.scope_id;

                    try c.block_targets.append(c.gpa, .{
                        .block_inst = inst,
                        .target_depth = state.depth,
                        .target_body_depth = state.body_depth,
                        .active_regions_at_entry = active_r,
                        .active_scopes_at_entry = active_s,
                    });

                    state.depth += 1;
                    state.body_depth += 1;
                    const body_div = try c.checkBody(sub_body, state);
                    if (!body_div and c.in_try_err_body == 0) {
                        try c.checkExitedTemps(state, state.body_depth);
                    }
                    state.body_depth -= 1;
                    state.depth -= 1;

                    var bt = c.block_targets.pop().?;
                    defer if (bt.exit_state) |*es| es.deinit(c.gpa);
                    if (bt.exit_state) |*es| {
                        // Paths leaving through `br` are the only ones reaching the block's end if the
                        // body itself diverged; otherwise the fallthrough path joins them.
                        if (body_div) {
                            try state.adoptPlaces(c.gpa, es);
                            try state.adoptOrigins(c.gpa, es);
                        } else {
                            _ = try state.joinPlaces(c, c.gpa, es);
                            try state.mergeOrigins(c.gpa, c.arena, es);
                        }
                    } else if (body_div) {
                        // Block never breaks cleanly and its body diverged.
                        return true;
                    }
                    if (!bt.merged_origin.isStatic()) {
                        try state.origins.put(c.gpa, inst, bt.merged_origin);
                    }
                    if (!bt.merged_pointee_origin.isStatic()) {
                        try state.pointee_origins.put(c.gpa, inst, bt.merged_pointee_origin);
                    }
                    if (data.ty_pl.ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                        try c.registerOwnedTemp(state, inst);
                    }
                },

                .br => {
                    const op_ref = data.br.operand;
                    try c.checkNotMoved(state, op_ref);
                    try c.consumeIfAffine(state, op_ref, inst, null, "move");
                    const op_ty = c.air.typeOf(op_ref, ip);
                    const op_orig = c.originOf(state, op_ref);
                    if (op_orig.hasTask() or op_ty.containsTaskHandle(zcu) or op_ty.containsBorrow(zcu)) {
                        for (c.block_targets.items) |*bt| {
                            if (bt.block_inst == data.br.block_inst) {
                                if (!op_orig.task_scope.isNone() or op_ty.containsTaskHandle(zcu) or op_ty.containsBorrow(zcu)) {
                                    try c.checkOriginValidAt(
                                        op_orig,
                                        bt.target_depth,
                                        bt.active_regions_at_entry,
                                        bt.active_scopes_at_entry,
                                        false,
                                    );
                                }
                                bt.merged_origin = try Origin.merge(c.arena, bt.merged_origin, op_orig);
                                if (op_ty.zigTypeTag(zcu) == .pointer) {
                                    bt.merged_pointee_origin = try Origin.merge(c.arena, bt.merged_pointee_origin, try c.pointeeValueOrigin(state, op_ref));
                                }
                                break;
                            }
                        }
                    }
                    for (c.block_targets.items) |*bt| {
                        if (bt.block_inst == data.br.block_inst) {
                            // Pass C: verify no active `scope` was bypassed without `gig_scope_end`.
                            for (state.scope_stack.items) |sf| {
                                var was_active = false;
                                for (bt.active_scopes_at_entry) |asid| {
                                    if (asid == sf.scope_id) {
                                        was_active = true;
                                        break;
                                    }
                                }
                                if (!was_active) {
                                    return c.fail("control flow exits 'scope' block without draining spawned tasks", .{});
                                }
                            }
                            if (c.in_try_err_body == 0) {
                                try c.checkExitedTemps(state, bt.target_body_depth + 1);
                            }
                            if (bt.exit_state) |*es| {
                                try es.mergeFrom(c, c.gpa, c.arena, state);
                            } else {
                                bt.exit_state = try state.clone(c.gpa);
                            }
                            break;
                        }
                    }
                    return true;
                },

                .ret, .ret_safe, .ret_load => {
                    if (state.scope_stack.items.len > 0) {
                        return c.fail("control flow exits function without draining active 'scope' block", .{});
                    }
                    const op_ref = data.un_op;
                    try c.checkNotMoved(state, op_ref);
                    if (tag != .ret_load) {
                        try c.consumeIfAffine(state, op_ref, inst, null, "move");
                    }
                    if (c.in_try_err_body == 0) {
                        try c.checkExitedTemps(state, 1);
                    }
                    const op_ty = if (tag == .ret_load) c.air.typeOf(op_ref, ip).childType(zcu) else c.air.typeOf(op_ref, ip);
                    const op_orig: Origin = if (tag == .ret_load) blk: {
                        const idx = op_ref.toIndex() orelse break :blk Origin.static;
                        if (c.localSlotRoot(idx)) |sr| {
                            break :blk state.slot_origins.get(idx) orelse state.slot_origins.get(sr) orelse .static;
                        }
                        const root = state.resolveRoot(idx);
                        if (state.slot_origins.get(idx)) |so| break :blk so;
                        if (state.slot_origins.get(root)) |so| break :blk so;
                        break :blk c.originOf(state, op_ref);
                    } else c.originOf(state, op_ref);
                    try c.recordReturnOrigin(op_orig, op_ty);
                    if (!op_orig.task_scope.isNone() or op_ty.containsTaskHandle(zcu) or op_ty.containsBorrow(zcu)) {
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

                    then_state.depth += 1;
                    then_state.body_depth += 1;
                    else_state.depth += 1;
                    else_state.body_depth += 1;
                    const then_div = try c.checkBody(then_body, &then_state);
                    if (!then_div and c.in_try_err_body == 0) {
                        try c.checkExitedTemps(&then_state, then_state.body_depth);
                    }
                    const else_div = try c.checkBody(else_body, &else_state);
                    if (!else_div and c.in_try_err_body == 0) {
                        try c.checkExitedTemps(&else_state, else_state.body_depth);
                    }

                    if (!then_div and !else_div) {
                        try c.joinArm(state, &then_state, true);
                        try c.joinArm(state, &else_state, false);
                    } else if (!then_div) {
                        try c.joinArm(state, &then_state, true);
                    } else if (!else_div) {
                        try c.joinArm(state, &else_state, true);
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
                    {
                        c.in_try_err_body += 1;
                        defer c.in_try_err_body -= 1;
                        _ = try c.checkBody(err_body, &err_state);
                    }

                    const eu_ty = c.air.typeOf(eu_ref, ip);
                    const payload_ty = c.air.typeOfIndex(inst, ip);
                    if (payload_ty.isAffine(zcu) or eu_ty.isAffine(zcu)) {
                        try c.consumeIfAffine(state, eu_ref, inst, null, "move");
                    }
                    const orig = c.originOf(state, eu_ref);
                    const eff_orig = if (payload_ty.containsTaskHandle(zcu)) orig else orig.withoutTask();
                    if (!eff_orig.isStatic() and (payload_ty.containsBorrow(zcu) or eff_orig.hasTask())) {
                        try state.origins.put(c.gpa, inst, eff_orig);
                    }
                    if (payload_ty.isAffine(zcu) or eu_ty.isAffine(zcu)) {
                        try state.places.put(c.gpa, inst, .initialized);
                        try c.registerOwnedTemp(state, inst);
                    }
                },

                .try_ptr, .try_ptr_cold => {
                    const extra = c.air.extraData(Air.TryPtr, data.ty_pl.payload);
                    const res_ty = data.ty_pl.ty;
                    try c.checkNotMoved(state, extra.data.ptr);
                    const err_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[extra.end..][0..extra.data.body_len]);

                    var err_state = try state.clone(c.gpa);
                    defer err_state.deinit(c.gpa);
                    {
                        c.in_try_err_body += 1;
                        defer c.in_try_err_body -= 1;
                        _ = try c.checkBody(err_body, &err_state);
                    }

                    var orig = c.originOf(state, extra.data.ptr).withoutTask();
                    if (extra.data.ptr.toIndex()) |ptr_idx| {
                        const root = c.placeOf(state, ptr_idx);
                        if (c.owned_slot_ptrs.contains(ptr_idx)) {
                            try c.owned_slot_ptrs.put(c.gpa, inst, {});
                        }
                        if (!res_ty.isRawPtr(zcu)) {
                            try c.putAlias(state, inst, root);
                        }
                        if (c.localSlotRoot(ptr_idx)) |sr| {
                            try c.local_slot_root.put(c.gpa, inst, sr);
                            if (state.slot_origins.get(ptr_idx) orelse state.slot_origins.get(sr)) |so| {
                                try state.pointee_origins.put(c.gpa, inst, so);
                                orig = try Origin.merge(c.arena, orig, so.withoutTask());
                            }
                        } else if (state.pointee_origins.get(ptr_idx)) |po| {
                            try state.pointee_origins.put(c.gpa, inst, po);
                        }
                        if (res_ty.containsBorrow(zcu)) {
                            if (c.isTrackedPlace(state, root)) {
                                const pid = try c.getOrCreatePlaceId(root);
                                orig.loans = try LoanSet.merge(c.arena, orig.loans, try LoanSet.singleton(c.arena, pid));
                            }
                        }
                    }
                    if (!orig.isStatic() and res_ty.containsBorrow(zcu)) {
                        try state.origins.put(c.gpa, inst, orig);
                    }
                },

                .switch_br => {
                    const sb = c.air.unwrapSwitch(inst);
                    try c.checkNotMoved(state, sb.operand);
                    var it = sb.iterateCases();
                    var all_div = true;
                    while (it.next()) |case| {
                        var case_state = try state.clone(c.gpa);
                        defer case_state.deinit(c.gpa);
                        // Sema leaves out the block of a prong that nothing breaks to. The variables of the
                        // prong still end with the prong.
                        case_state.depth += 1;
                        case_state.body_depth += 1;
                        const div = try c.checkBody(case.body, &case_state);
                        if (!div) {
                            if (c.in_try_err_body == 0) {
                                try c.checkExitedTemps(&case_state, case_state.body_depth);
                            }
                            try c.joinArm(state, &case_state, all_div);
                            all_div = false;
                        }
                    }
                    const else_body = it.elseBody();
                    {
                        var else_state = try state.clone(c.gpa);
                        defer else_state.deinit(c.gpa);
                        else_state.depth += 1;
                        else_state.body_depth += 1;
                        const div = try c.checkBody(else_body, &else_state);
                        if (!div) {
                            if (c.in_try_err_body == 0) {
                                try c.checkExitedTemps(&else_state, else_state.body_depth);
                            }
                            try c.joinArm(state, &else_state, all_div);
                            all_div = false;
                        }
                    }
                    return all_div;
                },

                .loop_switch_br => {
                    const sb = c.air.unwrapSwitch(inst);
                    try c.checkNotMoved(state, sb.operand);

                    const active_s = try c.arena.alloc(u32, state.scope_stack.items.len);
                    for (state.scope_stack.items, 0..) |sf, si| active_s[si] = sf.scope_id;

                    var entry_state = try state.clone(c.gpa);
                    defer entry_state.deinit(c.gpa);

                    var all_div = true;
                    var final_out = try state.clone(c.gpa);
                    defer final_out.deinit(c.gpa);

                    // Fixed-point loop over `switch_dispatch` back-edges so moves and borrows
                    // flowing from one prong to another via `continue :sw ...` are checked soundly.
                    const active_r_sw = try c.arena.alloc(u32, state.region_stack.items.len);
                    for (state.region_stack.items, 0..) |rf, ri| active_r_sw[ri] = rf.region_id;
                    const max_loop_iters: usize = 1024;
                    var converged = false;
                    var iter: usize = 0;
                    while (iter < max_loop_iters) : (iter += 1) {
                        try c.loop_targets.append(c.gpa, .{
                            .loop_inst = inst,
                            .active_scopes_at_entry = active_s,
                            .target_depth = state.depth,
                            .target_body_depth = state.body_depth,
                            .active_regions_at_entry = active_r_sw,
                            .has_target_env = true,
                        });
                        all_div = true;
                        var pass_out = try entry_state.clone(c.gpa);
                        defer pass_out.deinit(c.gpa);

                        var it = sb.iterateCases();
                        while (it.next()) |case| {
                            var case_state = try entry_state.clone(c.gpa);
                            defer case_state.deinit(c.gpa);
                            // A prong is its own scope: what it declares ends at `continue :sw`.
                            case_state.depth += 1;
                            case_state.body_depth += 1;
                            const div = try c.checkBody(case.body, &case_state);
                            if (!div) {
                                if (c.in_try_err_body == 0) {
                                    try c.checkExitedTemps(&case_state, case_state.body_depth);
                                }
                                try c.joinArm(&pass_out, &case_state, all_div);
                                all_div = false;
                            }
                        }
                        const else_body = it.elseBody();
                        {
                            var else_state = try entry_state.clone(c.gpa);
                            defer else_state.deinit(c.gpa);
                            else_state.depth += 1;
                            else_state.body_depth += 1;
                            const div = try c.checkBody(else_body, &else_state);
                            if (!div) {
                                if (c.in_try_err_body == 0) {
                                    try c.checkExitedTemps(&else_state, else_state.body_depth);
                                }
                                try c.joinArm(&pass_out, &else_state, all_div);
                                all_div = false;
                            }
                        }

                        var lt = c.loop_targets.pop().?;
                        defer if (lt.repeat_state) |*rs| rs.deinit(c.gpa);

                        var changed = false;
                        if (lt.repeat_state) |*rs| {
                            if (try entry_state.mergeChanged(c, c.gpa, c.arena, rs)) {
                                changed = true;
                            }
                            if (sb.operand.toIndex()) |op_idx| {
                                if (!lt.dispatch_origin.isStatic()) {
                                    if (entry_state.origins.getPtr(op_idx)) |existing| {
                                        const merged = try Origin.merge(c.arena, existing.*, lt.dispatch_origin);
                                        if (!Origin.eql(existing.*, merged)) {
                                            existing.* = merged;
                                            changed = true;
                                        }
                                    } else {
                                        try entry_state.origins.put(c.gpa, op_idx, lt.dispatch_origin);
                                        changed = true;
                                    }
                                }
                            }
                        }

                        if (!changed) {
                            converged = true;
                            if (!all_div) {
                                try final_out.adoptPlaces(c.gpa, &pass_out);
                                try final_out.adoptOrigins(c.gpa, &pass_out);
                            }
                            break;
                        }
                    }
                    if (!converged) {
                        return c.fail("labeled switch borrow/ownership analysis did not converge within {d} iterations", .{max_loop_iters});
                    }

                    if (!all_div) {
                        try state.adoptPlaces(c.gpa, &final_out);
                        try state.adoptOrigins(c.gpa, &final_out);
                    }
                    return all_div;
                },

                .switch_dispatch => {
                    const target_switch = data.br.block_inst;
                    const op_ref = data.br.operand;
                    try c.checkNotMoved(state, op_ref);
                    try c.consumeIfAffine(state, op_ref, inst, null, "move");
                    const op_orig = c.originOf(state, op_ref);
                    for (c.loop_targets.items) |*lt| {
                        if (lt.loop_inst == target_switch) {
                            for (state.scope_stack.items) |sf| {
                                var was_active = false;
                                for (lt.active_scopes_at_entry) |asid| {
                                    if (asid == sf.scope_id) {
                                        was_active = true;
                                        break;
                                    }
                                }
                                if (!was_active) {
                                    return c.fail("control flow repeats labeled switch without draining active 'scope' block", .{});
                                }
                            }
                            for (state.region_stack.items) |rf| {
                                var was_active = false;
                                for (lt.active_regions_at_entry) |arid| {
                                    if (arid == rf.region_id) {
                                        was_active = true;
                                        break;
                                    }
                                }
                                if (!was_active) {
                                    return c.fail("control flow repeats labeled switch without closing active 'region' block", .{});
                                }
                            }
                            if (lt.has_target_env) {
                                const op_ty = c.air.typeOf(op_ref, ip);
                                if (!op_orig.task_scope.isNone() or op_ty.containsTaskHandle(zcu) or op_ty.containsBorrow(zcu)) {
                                    try c.checkOriginValidAt(op_orig, lt.target_depth, lt.active_regions_at_entry, lt.active_scopes_at_entry, false);
                                    if (op_ty.zigTypeTag(zcu) == .pointer) {
                                        try c.checkOriginValidAt(try c.pointeeValueOrigin(state, op_ref), lt.target_depth, lt.active_regions_at_entry, lt.active_scopes_at_entry, false);
                                    }
                                }
                            }
                            if (!op_orig.isStatic()) {
                                lt.dispatch_origin = try Origin.merge(c.arena, lt.dispatch_origin, op_orig);
                            }
                            if (c.in_try_err_body == 0) {
                                try c.checkExitedTemps(state, lt.target_body_depth + 1);
                            }
                            if (lt.repeat_state) |*rs| {
                                try rs.mergeFrom(c, c.gpa, c.arena, state);
                            } else {
                                lt.repeat_state = try state.clone(c.gpa);
                            }
                            break;
                        }
                    }
                    return true;
                },

                .loop => {
                    const sub = c.air.extraData(Air.Block, data.ty_pl.payload);
                    const sub_body: []const Air.Inst.Index = @ptrCast(c.air.extra.items[sub.end..][0..sub.data.body_len]);

                    const active_s = try c.arena.alloc(u32, state.scope_stack.items.len);
                    for (state.scope_stack.items, 0..) |sf, si| active_s[si] = sf.scope_id;
                    const active_r = try c.arena.alloc(u32, state.region_stack.items.len);
                    for (state.region_stack.items, 0..) |rf, ri| active_r[ri] = rf.region_id;

                    var head_state = try state.clone(c.gpa);
                    defer head_state.deinit(c.gpa);
                    head_state.depth += 1;
                    head_state.body_depth += 1;

                    const max_loop_iters: usize = 1024;
                    var converged = false;
                    var iter: usize = 0;
                    while (iter < max_loop_iters) : (iter += 1) {
                        var iter_state = try head_state.clone(c.gpa);
                        defer iter_state.deinit(c.gpa);

                        try c.loop_targets.append(c.gpa, .{
                            .loop_inst = inst,
                            .target_body_depth = head_state.body_depth,
                            .active_scopes_at_entry = active_s,
                            .active_regions_at_entry = active_r,
                        });
                        _ = try c.checkBody(sub_body, &iter_state);
                        var lt = c.loop_targets.pop().?;
                        defer if (lt.repeat_state) |*rs| rs.deinit(c.gpa);

                        var changed = false;
                        if (lt.repeat_state) |*rs| {
                            if (try head_state.mergeChanged(c, c.gpa, c.arena, rs)) {
                                changed = true;
                            }
                        }
                        if (!changed) {
                            converged = true;
                            break;
                        }
                    }
                    if (!converged) {
                        return c.fail("loop borrow/ownership analysis did not converge within {d} iterations", .{max_loop_iters});
                    }
                    return true;
                },

                .repeat => {
                    const target_loop = data.repeat.loop_inst;
                    for (c.loop_targets.items) |*lt| {
                        if (lt.loop_inst == target_loop) {
                            for (state.scope_stack.items) |sf| {
                                var was_active = false;
                                for (lt.active_scopes_at_entry) |asid| {
                                    if (asid == sf.scope_id) {
                                        was_active = true;
                                        break;
                                    }
                                }
                                if (!was_active) {
                                    return c.fail("control flow repeats loop without draining active 'scope' block", .{});
                                }
                            }
                            for (state.region_stack.items) |rf| {
                                var was_active = false;
                                for (lt.active_regions_at_entry) |arid| {
                                    if (arid == rf.region_id) {
                                        was_active = true;
                                        break;
                                    }
                                }
                                if (!was_active) {
                                    return c.fail("control flow repeats loop without closing active 'region' block", .{});
                                }
                            }
                            if (c.in_try_err_body == 0) {
                                try c.checkExitedTemps(state, lt.target_body_depth);
                            }
                            if (lt.repeat_state) |*rs| {
                                try rs.mergeFrom(c, c.gpa, c.arena, state);
                            } else {
                                lt.repeat_state = try state.clone(c.gpa);
                            }
                            break;
                        }
                    }
                    return true;
                },

                .unreach, .trap => return true,

                else => {
                    switch (tag) {
                        .memcpy, .memmove, .memset, .memset_safe, .atomic_rmw, .cmpxchg_strong, .cmpxchg_weak, .atomic_store_unordered, .atomic_store_monotonic, .atomic_store_release, .atomic_store_seq_cst, .assembly => c.has_raw_ops = true,
                        .atomic_load => {
                            try c.checkNotMoved(state, data.atomic_load.ptr);
                            if (c.air.typeOf(data.atomic_load.ptr, ip).isRawPtr(zcu)) {
                                c.has_raw_ops = true;
                            }
                        },
                        else => {},
                    }
                    const res_ty = c.air.typeOfIndex(inst, ip);
                    // I1: an owned value must come from an instruction that links it to the place of its
                    // operand or makes a new place. An instruction without a handler does neither: if it
                    // passed an owned operand through, the value would be owned twice. So each instruction
                    // that may yield an owned value with parts is named here, with the reason it is sound.
                    // A scalar or a vector has no parts, and an instruction that yields one computes it.
                    if (res_ty.isAffine(zcu)) switch (res_ty.unwrapGigQual(zcu).zigTypeTag(zcu)) {
                        .@"struct", .@"union", .optional, .error_union, .array => switch (tag) {
                            // No owned operand.
                            .wrap_errunion_err, .union_from_enum => {},
                            // A number and the overflow bit, computed from the operands.
                            .add_with_overflow, .sub_with_overflow, .mul_with_overflow, .shl_with_overflow => {},
                            // Sema allows these only in `unsafe` code, which answers for the value as it
                            // does for a load through a raw pointer.
                            .atomic_load, .atomic_rmw, .cmpxchg_weak, .cmpxchg_strong, .assembly, .c_va_arg => {},
                            else => @panic("internal compiler error: unhandled instruction yields an owned value (I1)"),
                        },
                        else => {},
                    };
                    if (res_ty.containsBorrow(zcu)) {
                        const orig = (try c.conservativeOperandOrigin(state, inst)).withoutTask();
                        if (!orig.isStatic()) {
                            try state.origins.put(c.gpa, inst, orig);
                        }
                    }
                },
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
        .func_ty = func_ty,
        .func_index = func_index,
        .return_region_deps = fn_info.return_region_deps,
        .air = air,
        .gpa = gpa,
        .arena = arena_state.allocator(),
        .flags = flags,
    };
    defer checker.local_slot_root.deinit(gpa);
    defer checker.binding_ptrs.deinit(gpa);
    defer checker.owned_slot_ptrs.deinit(gpa);
    defer checker.block_targets.deinit(gpa);
    defer checker.loop_targets.deinit(gpa);
    defer checker.ptr_place.deinit(gpa);
    defer {
        var cit = checker.consumers.valueIterator();
        while (cit.next()) |list| list.deinit(gpa);
        checker.consumers.deinit(gpa);
    }
    defer checker.flag_of_place.deinit(gpa);
    defer checker.drops_run.deinit(gpa);
    defer checker.drop_records.deinit(gpa);
    defer checker.place_reset_sites.deinit(gpa);
    defer checker.flag_place_ty.deinit(gpa);
    defer checker.field_canon.deinit(gpa);
    defer checker.place_parent.deinit(gpa);
    defer {
        var kit = checker.place_children.valueIterator();
        while (kit.next()) |kids| kids.deinit(gpa);
        checker.place_children.deinit(gpa);
    }

    // An explicit `region(...)` clause promises that the result borrows from the listed parameters. The
    // checker can only keep that promise for a result type that holds a borrow.
    try checker.checkRegionClauseHasCarrier(func_ty, .fromInterned(fn_info.return_type), null);

    const main_body = air.getMainBody();
    try checker.computeLiveness(main_body);

    var state: PathState = .{};
    defer state.deinit(gpa);

    const main_div = try checker.checkBody(main_body, &state);
    if (!main_div) {
        try checker.checkExitedTemps(&state, 1);
    }

    // Apply `gig_drop` rewrites and flag allocation once, from the converged joined states (L3).
    for (checker.drop_records.keys(), checker.drop_records.values()) |drop_inst, rec| {
        switch (rec.state) {
            .moved, .empty => checker.eraseMarker(drop_inst),
            .maybe_moved => {
                const place = rec.place.?;
                const gop = try checker.flag_of_place.getOrPut(gpa, place);
                if (!gop.found_existing) {
                    gop.value_ptr.* = flags.count;
                    flags.count += 1;
                    try checker.flag_place_ty.append(gpa, rec.ty);
                }
                sema.air_extra.items[rec.payload + @typeInfo(Air.GigDrop).@"struct".field_names.len - 1] = gop.value_ptr.*;
                sema.air_extra.items[rec.payload] = Air.GigDrop.conditional;
            },
            .initialized => {},
        }
    }

    // Every move of a flagged place has to be an explicit `move`: that is the marker lowering turns into
    // the flag update.
    var fit = checker.flag_of_place.iterator();
    while (fit.next()) |kv| {
        const place = kv.key_ptr.*;
        const flag = kv.value_ptr.*;
        const tags = air.instructions.items(.tag);
        var cur = place;
        while (true) {
            if (checker.consumers.get(cur)) |list| {
                for (list.items) |consumer| {
                    if (tags[@backingInt(consumer)] != .gig_move) {
                        return checker.failAt(consumer, "a value of type '{f}' is moved on some control-flow paths but not on others, and one of its moves is not an explicit 'move': write 'move x' wherever it is handed on so that the compiler can track it", .{checker.flag_place_ty.items[flag].fmt(zcu)});
                    }
                    const gop = try flags.moves.getOrPut(gpa, consumer);
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    for (gop.value_ptr.items) |known| {
                        if (known == flag) break;
                    } else try gop.value_ptr.append(gpa, flag);
                }
            }
            cur = checker.place_parent.get(cur) orelse break;
        }
    }

    // Populate O2 drop-flag reset sites (root instructions and re-initializing stores) and parameter flags.
    if (flags.count > 0) {
        for (checker.place_reset_sites.keys(), checker.place_reset_sites.values()) |reset_inst, target_place| {
            if (reset_inst == target_place and checker.place_parent.contains(target_place)) continue;
            var reset_list: std.ArrayListUnmanaged(u32) = .empty;
            errdefer reset_list.deinit(gpa);
            try checker.collectSubtreeFlags(gpa, target_place, &reset_list);
            if (reset_list.items.len > 0) {
                try flags.resets.put(gpa, reset_inst, reset_list);
            } else {
                reset_list.deinit(gpa);
            }
        }
        var pit = checker.param_indices.keyIterator();
        while (pit.next()) |arg_inst_ptr| {
            try checker.collectSubtreeFlags(gpa, arg_inst_ptr.*, &flags.param_flags);
        }
    }

    if (!checker.has_raw_ops) {
        const summary: Zcu.GigReturnSummary = .{
            .direct_mask = checker.return_origin.param_mask.inline_bits,
            .deref_mask = checker.return_origin.deref_param_mask.inline_bits,
            .task_mask = checker.return_origin.task_param_mask.inline_bits,
            .overflow = checker.return_origin.param_mask.hasBitGe64() or
                checker.return_origin.deref_param_mask.hasBitGe64() or
                checker.return_origin.task_param_mask.hasBitGe64(),
        };
        try zcu.gig_return_summaries.put(gpa, func_index, summary);
    }
}

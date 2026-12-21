//! Gig Post-Verification AIR Lowering (Phase 6).
//!
//! Runs immediately after `Gig/Check.zig` succeeds, lowering all pre-lowered
//! `gig_*` AIR markers into pure backend-ready AIR so `Air.Legalize`,
//! `Air.Liveness`, and every codegen backend never encounter Gig markers:
//!   - `gig_move`         -> zero-cost forwarding / `.bit_cast`
//!   - `gig_freeze`       -> zero-cost `.bit_cast` (`unique T` -> `frozen T`)
//!   - `gig_region_begin` -> `.call` to `std.lang.Region.init(region_id)`
//!   - `gig_region_end`   -> `.call` to `std.lang.Region.deinit(handle)`
//!   - `gig_drop`         -> call of the type's `deinit` (or erased: already moved / `must_consume`)
//!   - `gig_scope_begin`  -> no-op (stripped after verification)
//!   - `gig_scope_end`    -> no-op (stripped after verification); the runtime calls that create, cancel and
//!                           drain the scope's `std.lang.Scope` are ordinary calls emitted by Sema
//!   - `gig_spawn`        -> its value is the task handle returned by the preceding `Scope.spawnTask` call
//!   - `gig_join`         -> zero-cost forwarding of the preceding `TaskWith.join` call result

const std = @import("std");
const Allocator = std.mem.Allocator;
const Air = @import("../Air.zig");
const InternPool = @import("../InternPool.zig");
const Sema = @import("../Sema.zig");
const Type = @import("../Type.zig");
const Value = @import("../Value.zig");
const Zcu = @import("../Zcu.zig");
const Check = @import("Check.zig");

const Lowerer = struct {
    pt: Zcu.PerThread,
    sema: *Sema,
    root_block: *Sema.Block,
    gpa: Allocator,
    /// Maps `region_id -> Air.Inst.Index` of the lowered `Region.init` call result.
    region_handles: std.AutoHashMapUnmanaged(u32, Air.Inst.Index) = .empty,
    /// Cached `std.lang.Region.init` and `std.lang.Region.deinit` function refs.
    region_init_fn: ?Air.Inst.Ref = null,
    region_deinit_fn: ?Air.Inst.Ref = null,
    /// Instruction-to-replacement ref forwarding map (`gig_move`, `gig_join`).
    forward_map: std.AutoHashMapUnmanaged(Air.Inst.Index, Air.Inst.Ref) = .empty,
    /// Where `remapRef` puts the reads it makes for the instruction that is being rewritten: an owned value
    /// that lives in a slot (`Sema.gig_owner_slots`) is read from the slot at each use. Null while the
    /// instruction at hand must see the value the slot was made from (the store that fills the slot).
    slot_reads: ?*std.ArrayListUnmanaged(SlotRead) = null,
    /// The runtime drop flags the checker asked for, and the `alloc` of each one.
    flags: *const Check.Flags,
    flag_allocs: []Air.Inst.Index = &.{},
    /// Current function index (for self-tail-recursion -> `loop` + `repeat` lowering).
    func_index: InternPool.Index,
    /// Self-tail-call lowering state (active only when rewriting a self-tail-recursive fn).
    tail_loop_inst: ?Air.Inst.Index = null,
    tail_param_slots: []const Air.Inst.Index = &.{},

    fn resolveRegionFn(l: *Lowerer, comptime fn_name: []const u8) Sema.CompileError!Air.Inst.Ref {
        const zcu = l.pt.zcu;
        const ip = &zcu.intern_pool;
        const src: Zcu.LazySrcLoc = .{
            .baseline = l.root_block.src_baseline,
            .offset = Zcu.LazySrcLoc.Offset.nodeOffset(.zero),
        };
        const region_ty = try l.sema.getStdLangType(src, .Region);
        const ns = region_ty.getNamespaceIndex(zcu);
        const name_ip = try ip.getOrPutString(l.gpa, zcu.comp.io, l.pt.tid, fn_name, .no_embedded_nulls);
        const fn_ref = (try l.sema.namespaceLookupVal(l.root_block, src, ns, name_ip)).?;
        if (fn_ref.toInterned()) |fn_ip| {
            switch (ip.indexToKey(fn_ip)) {
                .func => {
                    const orig_fn = ip.unwrapCoercedFunc(fn_ip);
                    try l.sema.addReferenceEntry(l.root_block, src, .wrap(.{ .func = orig_fn }));
                    try zcu.ensureFuncBodyAnalysisQueued(orig_fn);
                },
                else => {},
            }
        }
        return fn_ref;
    }

    fn getRegionInitFn(l: *Lowerer) Sema.CompileError!Air.Inst.Ref {
        if (l.region_init_fn) |f| return f;
        const f = try l.resolveRegionFn("initInline");
        l.region_init_fn = f;
        return f;
    }

    fn getRegionDeinitFn(l: *Lowerer) Sema.CompileError!Air.Inst.Ref {
        if (l.region_deinit_fn) |f| return f;
        const f = try l.resolveRegionFn("deinit");
        l.region_deinit_fn = f;
        return f;
    }

    fn appendAirInst(l: *Lowerer, inst: Air.Inst) Allocator.Error!Air.Inst.Index {
        const idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
        try l.sema.air_instructions.append(l.gpa, inst);
        return idx;
    }

    fn projectChildQual(l: *Lowerer, parent_ty: Type, child_ty: Type) Allocator.Error!Type {
        const zcu = l.pt.zcu;
        const ip = &zcu.intern_pool;
        if (!parent_ty.isUnique(zcu) or child_ty.isUnique(zcu) or child_ty.isFrozen(zcu)) return child_ty;
        return switch (child_ty.unwrapGigQual(zcu).zigTypeTag(zcu)) {
            .@"struct", .@"union", .@"enum", .@"opaque", .array, .optional, .error_union => .fromInterned(
                try ip.getGigQualType(l.gpa, zcu.comp.io, l.pt.tid, .unique, child_ty.toIntern()),
            ),
            else => child_ty,
        };
    }

    fn typeNeedsRuntimeDrop(l: *const Lowerer, ty: Type) bool {
        return l.typeNeedsRuntimeDropImpl(ty, ty.isUnique(l.pt.zcu));
    }

    fn typeNeedsRuntimeDropImpl(l: *const Lowerer, ty: Type, inherited_unique: bool) bool {
        const zcu = l.pt.zcu;
        const ip = &zcu.intern_pool;
        if (ty.isFrozen(zcu)) return false;
        const is_uniq = inherited_unique or ty.isUnique(zcu);
        if (!is_uniq and !ty.isAffine(zcu)) return false;
        const base = ty.unwrapGigQual(zcu);
        if (is_uniq and l.sema.gig_deinit_fns.contains(base.toIntern())) return true;
        return switch (base.zigTypeTag(zcu)) {
            .optional => l.typeNeedsRuntimeDropImpl(base.optionalChild(zcu), is_uniq),
            .error_union => l.typeNeedsRuntimeDropImpl(base.errorUnionPayload(zcu), is_uniq),
            .array => base.arrayLen(zcu) > 0 and l.typeNeedsRuntimeDropImpl(base.childType(zcu), is_uniq),
            .@"struct" => blk: {
                for (0..base.structFieldCount(zcu)) |fi| {
                    if (l.typeNeedsRuntimeDropImpl(base.fieldType(fi, zcu), is_uniq)) break :blk true;
                }
                break :blk false;
            },
            .@"union" => blk: {
                if (base.unionTagType(zcu) == null) break :blk false;
                const uo = zcu.typeToUnion(base).?;
                for (uo.field_types.get(ip)) |ft| {
                    if (l.typeNeedsRuntimeDropImpl(.fromInterned(ft), is_uniq)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }

    fn emitGuardedSubBody(
        l: *Lowerer,
        out_insts: *std.ArrayListUnmanaged(Air.Inst.Index),
        cond_ref: Air.Inst.Ref,
        then_body: []const Air.Inst.Index,
    ) Allocator.Error!void {
        const blk_idx = try l.appendAirInst(.{ .tag = .block, .data = undefined });
        try out_insts.append(l.gpa, blk_idx);
        const then_br = try l.appendAirInst(.{
            .tag = .br,
            .data = .{ .br = .{ .block_inst = blk_idx, .operand = .void_value } },
        });
        const else_br = try l.appendAirInst(.{
            .tag = .br,
            .data = .{ .br = .{ .block_inst = blk_idx, .operand = .void_value } },
        });
        try l.sema.air_extra.ensureUnusedCapacity(
            l.gpa,
            @typeInfo(Air.CondBr).@"struct".field_names.len + then_body.len + 2 +
                @typeInfo(Air.Block).@"struct".field_names.len + 1,
        );
        const cb_payload = l.sema.addExtraAssumeCapacity(Air.CondBr{
            .then_body_len = @intCast(then_body.len + 1),
            .else_body_len = 1,
            .branch_hints = .{},
        });
        for (then_body) |ti| l.sema.air_extra.appendAssumeCapacity(@backingInt(ti));
        l.sema.air_extra.appendAssumeCapacity(@backingInt(then_br));
        l.sema.air_extra.appendAssumeCapacity(@backingInt(else_br));
        const cb_idx = try l.appendAirInst(.{
            .tag = .cond_br,
            .data = .{ .pl_op = .{ .operand = cond_ref, .payload = cb_payload } },
        });
        const blk_payload = l.sema.addExtraAssumeCapacity(Air.Block{ .body_len = 1 });
        l.sema.air_extra.appendAssumeCapacity(@backingInt(cb_idx));
        l.sema.air_instructions.set(@backingInt(blk_idx), .{
            .tag = .block,
            .data = .{ .ty_pl = .{ .ty = .void, .payload = blk_payload } },
        });
    }

    fn emitWipePlace(
        l: *Lowerer,
        out_insts: *std.ArrayListUnmanaged(Air.Inst.Index),
        operand: Air.Inst.Ref,
        operand_is_ptr: bool,
        val_ty: Type,
    ) Sema.CompileError!void {
        const zcu = l.pt.zcu;
        const ip = &zcu.intern_pool;
        if (!operand_is_ptr) return;
        const place_ptr: Air.Inst.Ref = blk: {
            if (operand.toIndex()) |op_idx| {
                if (l.sema.air_instructions.items(.tag)[@backingInt(op_idx)] == .ptr_cast) {
                    const inner = l.sema.air_instructions.items(.data)[@backingInt(op_idx)].ty_op.operand;
                    if (inner.toIndex()) |in_idx| {
                        if (l.sema.air_instructions.items(.tag)[@backingInt(in_idx)] == .alloc) {
                            const inner_ty: Type = l.sema.air_instructions.items(.data)[@backingInt(in_idx)].ty;
                            if (inner_ty.zigTypeTag(zcu) == .pointer and inner_ty.childType(zcu).eql(val_ty)) {
                                break :blk inner;
                            }
                        }
                    }
                }
            }
            break :blk operand;
        };

        const base = val_ty.unwrapGigQual(zcu);
        if (zcu.gigTypeIsWipeOnDrop(base)) {
            const abi_size = base.abiSize(zcu);
            if (abi_size == 0) return;
            const byte_arr_ty = try l.pt.arrayType(.{ .len = abi_size, .child = .u8_type });
            const vol_ptr_ty = try l.pt.ptrType(.{
                .child = byte_arr_ty.toIntern(),
                .flags = .{ .size = .one, .is_volatile = true },
                .gig_flags = .{ .is_raw = true },
            });
            const cast_idx = try l.appendAirInst(.{
                .tag = .ptr_cast,
                .data = .{ .ty_op = .{ .ty = vol_ptr_ty, .operand = place_ptr } },
            });
            try out_insts.append(l.gpa, cast_idx);
            const memset_idx = try l.appendAirInst(.{
                .tag = .memset,
                .data = .{ .bin_op = .{ .lhs = cast_idx.toRef(), .rhs = .zero_u8 } },
            });
            try out_insts.append(l.gpa, memset_idx);
            return;
        }

        switch (base.zigTypeTag(zcu)) {
            .optional => {
                const child_ty = base.optionalChild(zcu);
                if (!zcu.gigTypeHasWipeOnDrop(child_ty, 0)) return;
                const is_nn = try l.appendAirInst(.{ .tag = .is_non_null_ptr, .data = .{ .un_op = place_ptr } });
                try out_insts.append(l.gpa, is_nn);
                var then_insts: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                defer then_insts.deinit(l.gpa);
                const child_ptr_ty = try l.pt.singleMutPtrType(child_ty);
                const pl_ptr = try l.appendAirInst(.{
                    .tag = .optional_payload_ptr,
                    .data = .{ .ty_op = .{ .ty = child_ptr_ty, .operand = place_ptr } },
                });
                try then_insts.append(l.gpa, pl_ptr);
                try l.emitWipePlace(&then_insts, pl_ptr.toRef(), true, child_ty);
                try l.emitGuardedSubBody(out_insts, is_nn.toRef(), then_insts.items);
            },
            .error_union => {
                const pl_ty = base.errorUnionPayload(zcu);
                if (!zcu.gigTypeHasWipeOnDrop(pl_ty, 0)) return;
                const is_ok = try l.appendAirInst(.{ .tag = .is_non_err_ptr, .data = .{ .un_op = place_ptr } });
                try out_insts.append(l.gpa, is_ok);
                var then_insts: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                defer then_insts.deinit(l.gpa);
                const pl_ptr_ty = try l.pt.singleMutPtrType(pl_ty);
                const pl_ptr = try l.appendAirInst(.{
                    .tag = .unwrap_errunion_payload_ptr,
                    .data = .{ .ty_op = .{ .ty = pl_ptr_ty, .operand = place_ptr } },
                });
                try then_insts.append(l.gpa, pl_ptr);
                try l.emitWipePlace(&then_insts, pl_ptr.toRef(), true, pl_ty);
                try l.emitGuardedSubBody(out_insts, is_ok.toRef(), then_insts.items);
            },
            .array => {
                const elem_ty = base.childType(zcu);
                const len = base.arrayLen(zcu);
                if (len == 0 or !zcu.gigTypeHasWipeOnDrop(elem_ty, 0)) return;
                const elem_ptr_ty = try l.pt.singleMutPtrType(elem_ty);
                var i: u64 = len;
                while (i > 0) {
                    i -= 1;
                    const idx_ref = Air.internedToRef((try l.pt.intValue(.usize, i)).toIntern());
                    try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Bin).@"struct".field_names.len);
                    const bin_pl = l.sema.addExtraAssumeCapacity(Air.Bin{ .lhs = place_ptr, .rhs = idx_ref });
                    const ep_idx = try l.appendAirInst(.{
                        .tag = .ptr_elem_ptr,
                        .data = .{ .ty_pl = .{ .ty = elem_ptr_ty, .payload = bin_pl } },
                    });
                    try out_insts.append(l.gpa, ep_idx);
                    try l.emitWipePlace(out_insts, ep_idx.toRef(), true, elem_ty);
                }
            },
            .@"struct" => {
                var fi: usize = base.structFieldCount(zcu);
                while (fi > 0) {
                    fi -= 1;
                    const fty = base.fieldType(fi, zcu);
                    if (!zcu.gigTypeHasWipeOnDrop(fty, 0)) continue;
                    const field_ptr_ty = try l.pt.singleMutPtrType(fty);
                    try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.StructField).@"struct".field_names.len);
                    const sf_pl = l.sema.addExtraAssumeCapacity(Air.StructField{
                        .struct_operand = place_ptr,
                        .field_index = @intCast(fi),
                    });
                    const fp_idx = try l.appendAirInst(.{
                        .tag = .struct_field_ptr,
                        .data = .{ .ty_pl = .{ .ty = field_ptr_ty, .payload = sf_pl } },
                    });
                    try out_insts.append(l.gpa, fp_idx);
                    try l.emitWipePlace(out_insts, fp_idx.toRef(), true, fty);
                }
            },
            .@"union" => {
                const tag_ty = base.unionTagType(zcu) orelse return;
                const uo = zcu.typeToUnion(base).?;
                const ftypes = uo.field_types.get(ip);
                if (!uo.has_runtime_tag) {
                    if (ftypes.len == 1) {
                        const fty: Type = .fromInterned(ftypes[0]);
                        if (zcu.gigTypeHasWipeOnDrop(fty, 0)) {
                            const fptr_ty = try l.pt.singleMutPtrType(fty);
                            try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.StructField).@"struct".field_names.len);
                            const sf_pl = l.sema.addExtraAssumeCapacity(Air.StructField{
                                .struct_operand = place_ptr,
                                .field_index = 0,
                            });
                            const fptr_idx = try l.appendAirInst(.{
                                .tag = .struct_field_ptr,
                                .data = .{ .ty_pl = .{ .ty = fptr_ty, .payload = sf_pl } },
                            });
                            try out_insts.append(l.gpa, fptr_idx);
                            try l.emitWipePlace(out_insts, fptr_idx.toRef(), true, fty);
                        }
                    }
                    return;
                }
                const uval_idx = try l.appendAirInst(.{
                    .tag = .load,
                    .data = .{ .ty_op = .{ .ty = base, .operand = place_ptr } },
                });
                try out_insts.append(l.gpa, uval_idx);
                const tag_idx = try l.appendAirInst(.{
                    .tag = .get_union_tag,
                    .data = .{ .ty_op = .{ .ty = tag_ty, .operand = uval_idx.toRef() } },
                });
                try out_insts.append(l.gpa, tag_idx);
                for (ftypes, 0..) |ft_ip, fi| {
                    const fty: Type = .fromInterned(ft_ip);
                    if (!zcu.gigTypeHasWipeOnDrop(fty, 0)) continue;
                    const want_tag = try l.pt.enumValueFieldIndex(tag_ty, @intCast(fi));
                    const eq_idx = try l.appendAirInst(.{
                        .tag = .cmp_eq,
                        .data = .{ .bin_op = .{ .lhs = tag_idx.toRef(), .rhs = Air.internedToRef(want_tag.toIntern()) } },
                    });
                    try out_insts.append(l.gpa, eq_idx);
                    var then_insts: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                    defer then_insts.deinit(l.gpa);
                    const fptr_ty = try l.pt.singleMutPtrType(fty);
                    try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.StructField).@"struct".field_names.len);
                    const sf_pl = l.sema.addExtraAssumeCapacity(Air.StructField{
                        .struct_operand = place_ptr,
                        .field_index = @intCast(fi),
                    });
                    const fptr_idx = try l.appendAirInst(.{
                        .tag = .struct_field_ptr,
                        .data = .{ .ty_pl = .{ .ty = fptr_ty, .payload = sf_pl } },
                    });
                    try then_insts.append(l.gpa, fptr_idx);
                    try l.emitWipePlace(&then_insts, fptr_idx.toRef(), true, fty);
                    try l.emitGuardedSubBody(out_insts, eq_idx.toRef(), then_insts.items);
                }
            },
            else => {},
        }
    }

    fn emitDropOfValue(
        l: *Lowerer,
        out_insts: *std.ArrayListUnmanaged(Air.Inst.Index),
        val_ref: Air.Inst.Ref,
        val_ty: Type,
        explicit_deinit: Air.Inst.Ref,
    ) Sema.CompileError!void {
        const zcu = l.pt.zcu;
        const ip = &zcu.intern_pool;
        if (!val_ty.isAffine(zcu)) return;
        const base = val_ty.unwrapGigQual(zcu);

        const direct_fn: Air.Inst.Ref = if (explicit_deinit != .none)
            explicit_deinit
        else
            (l.sema.gig_deinit_fns.get(base.toIntern()) orelse .none);

        if (direct_fn != .none) {
            try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Call).@"struct".field_names.len + 1);
            const call_payload = l.sema.addExtraAssumeCapacity(Air.Call{ .args_len = 1 });
            l.sema.air_extra.appendAssumeCapacity(@backingInt(val_ref));
            const call_idx = try l.appendAirInst(.{
                .tag = .call,
                .data = .{ .pl_op = .{ .operand = direct_fn, .payload = call_payload } },
            });
            try out_insts.append(l.gpa, call_idx);
            return;
        }

        switch (base.zigTypeTag(zcu)) {
            .optional => {
                const raw_child_ty = base.optionalChild(zcu);
                const child_ty = try l.projectChildQual(val_ty, raw_child_ty);
                if (!l.typeNeedsRuntimeDrop(child_ty)) return;
                const is_nn = try l.appendAirInst(.{ .tag = .is_non_null, .data = .{ .un_op = val_ref } });
                try out_insts.append(l.gpa, is_nn);
                var then_insts: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                defer then_insts.deinit(l.gpa);
                const pl_idx = try l.appendAirInst(.{
                    .tag = .optional_payload,
                    .data = .{ .ty_op = .{ .ty = child_ty, .operand = val_ref } },
                });
                try then_insts.append(l.gpa, pl_idx);
                try l.emitDropOfValue(&then_insts, pl_idx.toRef(), child_ty, .none);
                try l.emitGuardedSubBody(out_insts, is_nn.toRef(), then_insts.items);
            },
            .error_union => {
                const raw_pl_ty = base.errorUnionPayload(zcu);
                const pl_ty = try l.projectChildQual(val_ty, raw_pl_ty);
                if (!l.typeNeedsRuntimeDrop(pl_ty)) return;
                const is_ok = try l.appendAirInst(.{ .tag = .is_non_err, .data = .{ .un_op = val_ref } });
                try out_insts.append(l.gpa, is_ok);
                var then_insts: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                defer then_insts.deinit(l.gpa);
                const pl_idx = try l.appendAirInst(.{
                    .tag = .unwrap_errunion_payload,
                    .data = .{ .ty_op = .{ .ty = pl_ty, .operand = val_ref } },
                });
                try then_insts.append(l.gpa, pl_idx);
                try l.emitDropOfValue(&then_insts, pl_idx.toRef(), pl_ty, .none);
                try l.emitGuardedSubBody(out_insts, is_ok.toRef(), then_insts.items);
            },
            .array => {
                const raw_elem_ty = base.childType(zcu);
                const elem_ty = try l.projectChildQual(val_ty, raw_elem_ty);
                const len = base.arrayLen(zcu);
                if (len == 0 or !l.typeNeedsRuntimeDrop(elem_ty)) return;
                var i: u64 = len;
                while (i > 0) {
                    i -= 1;
                    const idx_ref = Air.internedToRef((try l.pt.intValue(.usize, i)).toIntern());
                    const elem_idx = try l.appendAirInst(.{
                        .tag = .array_elem_val,
                        .data = .{ .bin_op = .{ .lhs = val_ref, .rhs = idx_ref } },
                    });
                    try out_insts.append(l.gpa, elem_idx);
                    try l.emitDropOfValue(out_insts, elem_idx.toRef(), elem_ty, .none);
                }
            },
            .@"struct" => {
                var fi: usize = base.structFieldCount(zcu);
                while (fi > 0) {
                    fi -= 1;
                    const raw_fty = base.fieldType(fi, zcu);
                    const fty = try l.projectChildQual(val_ty, raw_fty);
                    if (!l.typeNeedsRuntimeDrop(fty)) continue;
                    try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.StructField).@"struct".field_names.len);
                    const sf_payload = l.sema.addExtraAssumeCapacity(Air.StructField{
                        .struct_operand = val_ref,
                        .field_index = @intCast(fi),
                    });
                    const fv_idx = try l.appendAirInst(.{
                        .tag = .agg_field_val,
                        .data = .{ .ty_pl = .{ .ty = fty, .payload = sf_payload } },
                    });
                    try out_insts.append(l.gpa, fv_idx);
                    try l.emitDropOfValue(out_insts, fv_idx.toRef(), fty, .none);
                }
            },
            .@"union" => {
                const tag_ty = base.unionTagType(zcu) orelse return;
                const uo = zcu.typeToUnion(base).?;
                const ftypes = uo.field_types.get(ip);
                const tag_idx = try l.appendAirInst(.{
                    .tag = .get_union_tag,
                    .data = .{ .ty_op = .{ .ty = tag_ty, .operand = val_ref } },
                });
                try out_insts.append(l.gpa, tag_idx);
                for (ftypes, 0..) |ft_ip, fi| {
                    const raw_fty: Type = .fromInterned(ft_ip);
                    const fty = try l.projectChildQual(val_ty, raw_fty);
                    if (!l.typeNeedsRuntimeDrop(fty)) continue;
                    const want_tag = try l.pt.enumValueFieldIndex(tag_ty, @intCast(fi));
                    const eq_idx = try l.appendAirInst(.{
                        .tag = .cmp_eq,
                        .data = .{ .bin_op = .{ .lhs = tag_idx.toRef(), .rhs = .fromValue(want_tag) } },
                    });
                    try out_insts.append(l.gpa, eq_idx);
                    var then_insts: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                    defer then_insts.deinit(l.gpa);
                    try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.StructField).@"struct".field_names.len);
                    const sf_payload = l.sema.addExtraAssumeCapacity(Air.StructField{
                        .struct_operand = val_ref,
                        .field_index = @intCast(fi),
                    });
                    const fv_idx = try l.appendAirInst(.{
                        .tag = .agg_field_val,
                        .data = .{ .ty_pl = .{ .ty = fty, .payload = sf_payload } },
                    });
                    try then_insts.append(l.gpa, fv_idx);
                    try l.emitDropOfValue(&then_insts, fv_idx.toRef(), fty, .none);
                    try l.emitGuardedSubBody(out_insts, eq_idx.toRef(), then_insts.items);
                }
            },
            else => {},
        }
    }

    const SlotRead = struct {
        /// The value as it was when its slot was made.
        value: Air.Inst.Index,
        /// The `load` of the slot that stands for it in the instruction being rewritten.
        load: Air.Inst.Index,
    };

    fn remapRef(l: *Lowerer, ref: Air.Inst.Ref) Allocator.Error!Air.Inst.Ref {
        var cur = ref;
        var steps: usize = 0;
        while (steps < 32) : (steps += 1) {
            const idx = cur.toIndex() orelse return cur;
            if (l.slot_reads) |pending| {
                // An owned value of an interior-mutable type whose address was taken lives in its slot:
                // `&self` methods write the slot, so a use of the value reads the slot as it is now. The
                // checker has made sure that the value is still owned here and, where it is handed on, that
                // no borrow of it is alive.
                if (l.sema.gig_owner_slots.get(idx)) |slot_ptr| {
                    for (pending.items) |r| {
                        if (r.value == idx) return r.load.toRef();
                    }
                    const air_view: Air = .{
                        .instructions = l.sema.air_instructions.slice(),
                        .extra = l.sema.air_extra,
                    };
                    const zcu = l.pt.zcu;
                    // The type comes from the slot: the instruction that made the value may have been
                    // rewritten by now (a flagged `move` becomes the store of its flag).
                    const val_ty = air_view.typeOf(slot_ptr, &zcu.intern_pool).childType(zcu);
                    // Capacity was reserved by `rewriteSlice`, so this does not move the instruction list.
                    if (l.sema.air_instructions.len == l.sema.air_instructions.capacity) {
                        @panic("internal compiler error: no capacity reserved for the read of an owner slot");
                    }
                    const ld: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
                    l.sema.air_instructions.appendAssumeCapacity(.{
                        .tag = .load,
                        .data = .{ .ty_op = .{ .ty = val_ty, .operand = slot_ptr } },
                    });
                    try pending.append(l.gpa, .{ .value = idx, .load = ld });
                    return ld.toRef();
                }
            }
            if (l.forward_map.get(idx)) |next| {
                cur = next;
            } else {
                return cur;
            }
        }
        return cur;
    }

    /// Whether `inst` reads owned values from their slots. The store that fills a slot does not (the slot
    /// is empty before it), and neither does debug information.
    fn readsOwnerSlots(l: *const Lowerer, inst: Air.Inst.Index) bool {
        const tag = l.sema.air_instructions.items(.tag)[@backingInt(inst)];
        switch (tag) {
            .dbg_var_val, .dbg_var_ptr, .dbg_arg_inline, .dbg_stmt, .dbg_empty_stmt => return false,
            .store, .store_safe => {
                const dst = l.sema.air_instructions.items(.data)[@backingInt(inst)].bin_op.lhs;
                if (dst.toIndex()) |dst_idx| {
                    if (l.sema.gig_spill_allocs.contains(dst_idx)) return false;
                }
                return true;
            },
            else => return true,
        }
    }

    fn insertSlotReads(
        l: *Lowerer,
        kept: *std.ArrayListUnmanaged(Air.Inst.Index),
        at: usize,
        reads: []const SlotRead,
    ) Allocator.Error!void {
        const loads = try l.gpa.alloc(Air.Inst.Index, reads.len);
        defer l.gpa.free(loads);
        for (reads, loads) |r, *ld| ld.* = r.load;
        try kept.insertSlice(l.gpa, at, loads);
    }

    fn rewriteSlice(
        l: *Lowerer,
        body_offset: u32,
        body_len: u32,
        kept: *std.ArrayListUnmanaged(Air.Inst.Index),
    ) Sema.CompileError!void {
        const zcu = l.pt.zcu;
        const ip = &zcu.intern_pool;

        // Copy body slice before mutating `air_extra` (appending new payloads may reallocate `air_extra`).
        const insts_copy = try l.gpa.alloc(Air.Inst.Index, body_len);
        defer l.gpa.free(insts_copy);
        @memcpy(insts_copy, @as([]const Air.Inst.Index, @ptrCast(l.sema.air_extra.items[body_offset..][0..body_len])));

        try kept.ensureTotalCapacity(l.gpa, body_len);

        const has_owner_slots = l.sema.gig_owner_slots.count() != 0;
        var pending: std.ArrayListUnmanaged(SlotRead) = .empty;
        defer pending.deinit(l.gpa);
        const outer_slot_reads = l.slot_reads;
        defer l.slot_reads = outer_slot_reads;
        var mark: usize = kept.items.len;

        for (insts_copy) |inst| {
            // Reads of owned values from their slots that the previous instruction needed go before it.
            if (pending.items.len != 0) {
                try l.insertSlotReads(kept, mark, pending.items);
                pending.clearRetainingCapacity();
            }
            mark = kept.items.len;
            l.slot_reads = if (has_owner_slots and l.readsOwnerSlots(inst)) &pending else null;
            // `remapRef` appends at most one `load` for each such value while this instruction is rewritten.
            // Reserve them now: the code below holds pointers into the instruction list across those calls.
            if (l.slot_reads != null) {
                try l.sema.air_instructions.ensureUnusedCapacity(l.gpa, l.sema.gig_owner_slots.count());
            }
            if (l.flags.resets.get(inst)) |reset_list| {
                for (reset_list.items) |flag_index| {
                    const st = try l.appendAirInst(.{
                        .tag = .store,
                        .data = .{ .bin_op = .{
                            .lhs = l.flag_allocs[flag_index].toRef(),
                            .rhs = .bool_false,
                        } },
                    });
                    try kept.append(l.gpa, st);
                }
            }
            const tag = l.sema.air_instructions.items(.tag)[@backingInt(inst)];
            const data = l.sema.air_instructions.items(.data)[@backingInt(inst)];
            switch (tag) {
                .gig_move => {
                    const op = try l.remapRef(data.ty_op.operand);
                    try l.forward_map.put(l.gpa, inst, op);
                    if (l.flags.moves.get(inst)) |flag_list| {
                        // This move hands a flagged value on: the marker's slot becomes `flag = true`
                        // (the value itself keeps flowing through `forward_map`). A move of a whole value
                        // sets the flag of each of its flagged fields: the slot becomes a block of stores.
                        if (flag_list.items.len == 1) {
                            l.sema.air_instructions.set(@backingInt(inst), .{
                                .tag = .store,
                                .data = .{ .bin_op = .{ .lhs = l.flag_allocs[flag_list.items[0]].toRef(), .rhs = .bool_true } },
                            });
                        } else {
                            var stores: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                            defer stores.deinit(l.gpa);
                            for (flag_list.items) |flag_index| {
                                const st = try l.appendAirInst(.{
                                    .tag = .store,
                                    .data = .{ .bin_op = .{ .lhs = l.flag_allocs[flag_index].toRef(), .rhs = .bool_true } },
                                });
                                try stores.append(l.gpa, st);
                            }
                            const end_br = try l.appendAirInst(.{ .tag = .br, .data = .{ .br = .{ .block_inst = inst, .operand = .void_value } } });
                            try stores.append(l.gpa, end_br);
                            try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Block).@"struct".field_names.len + stores.items.len);
                            const blk_payload = l.sema.addExtraAssumeCapacity(Air.Block{ .body_len = @intCast(stores.items.len) });
                            for (stores.items) |si| l.sema.air_extra.appendAssumeCapacity(@backingInt(si));
                            l.sema.air_instructions.set(@backingInt(inst), .{
                                .tag = .block,
                                .data = .{ .ty_pl = .{ .ty = .void, .payload = blk_payload } },
                            });
                        }
                        try kept.append(l.gpa, inst);
                    }
                },

                .gig_freeze => {
                    const op = try l.remapRef(data.ty_op.operand);
                    const air_view: Air = .{
                        .instructions = l.sema.air_instructions.slice(),
                        .extra = l.sema.air_extra,
                    };
                    const op_ty = air_view.typeOf(op, ip);
                    if (op_ty.isPtrAtRuntime(zcu) or data.ty_op.ty.isPtrAtRuntime(zcu)) {
                        l.sema.air_instructions.set(@backingInt(inst), .{
                            .tag = .ptr_cast,
                            .data = .{ .ty_op = .{
                                .ty = data.ty_op.ty,
                                .operand = op,
                            } },
                        });
                        try kept.append(l.gpa, inst);
                    } else {
                        // `unique T` and `frozen T` share identical ABI layout; zero-cost forward!
                        try l.forward_map.put(l.gpa, inst, op);
                    }
                },

                .gig_join => {
                    const op = try l.remapRef(data.ty_op.operand);
                    try l.forward_map.put(l.gpa, inst, op);
                },

                .gig_drop => {
                    // The checker erased every marker whose value was already moved and rejected every
                    // `must_consume` value that is still live; what is left is a real destructor call
                    // (direct `deinit_fn` or composite optional/error-union/array/union drop).
                    const air_view: Air = .{
                        .instructions = l.sema.air_instructions.slice(),
                        .extra = l.sema.air_extra,
                    };
                    const drop = air_view.extraData(Air.GigDrop, data.pl_op.payload).data;
                    if (drop.kind == Air.GigDrop.must_consume) continue;
                    const operand = try l.remapRef(data.pl_op.operand);
                    const val_ty = if (drop.operand_is_ptr != 0)
                        air_view.typeOf(operand, ip).childType(zcu)
                    else
                        air_view.typeOf(operand, ip);

                    if (drop.kind == Air.GigDrop.conditional) {
                        // The value may or may not have been moved: its flag says. The slot becomes
                        //   B: { moved = load flag; flag = false; if (moved) {} else { drop(value) } }
                        const flag = l.flag_allocs[drop.flag].toRef();
                        const ld_flag = try l.appendAirInst(.{ .tag = .load, .data = .{ .ty_op = .{ .ty = .bool, .operand = flag } } });
                        const reset = try l.appendAirInst(.{ .tag = .store, .data = .{ .bin_op = .{ .lhs = flag, .rhs = .bool_false } } });
                        const then_br = try l.appendAirInst(.{ .tag = .br, .data = .{ .br = .{ .block_inst = inst, .operand = .void_value } } });

                        var else_insts: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                        defer else_insts.deinit(l.gpa);
                        var drop_val = operand;
                        if (drop.operand_is_ptr != 0) {
                            const ld_val = try l.appendAirInst(.{ .tag = .load, .data = .{ .ty_op = .{ .ty = val_ty, .operand = operand } } });
                            try else_insts.append(l.gpa, ld_val);
                            drop_val = ld_val.toRef();
                        }
                        try l.emitDropOfValue(&else_insts, drop_val, val_ty, drop.deinit_fn);
                        if (zcu.gigTypeHasWipeOnDrop(val_ty, 0)) {
                            try l.emitWipePlace(&else_insts, operand, drop.operand_is_ptr != 0, val_ty);
                        }
                        const else_br = try l.appendAirInst(.{ .tag = .br, .data = .{ .br = .{ .block_inst = inst, .operand = .void_value } } });
                        try else_insts.append(l.gpa, else_br);

                        try l.sema.air_extra.ensureUnusedCapacity(
                            l.gpa,
                            @typeInfo(Air.CondBr).@"struct".field_names.len + 1 + else_insts.items.len +
                                @typeInfo(Air.Block).@"struct".field_names.len + 3,
                        );
                        const cb_payload = l.sema.addExtraAssumeCapacity(Air.CondBr{
                            .then_body_len = 1,
                            .else_body_len = @intCast(else_insts.items.len),
                            .branch_hints = .{},
                        });
                        l.sema.air_extra.appendAssumeCapacity(@backingInt(then_br));
                        for (else_insts.items) |ei| l.sema.air_extra.appendAssumeCapacity(@backingInt(ei));
                        const cond_br = try l.appendAirInst(.{
                            .tag = .cond_br,
                            .data = .{ .pl_op = .{ .operand = ld_flag.toRef(), .payload = cb_payload } },
                        });
                        const blk_payload = l.sema.addExtraAssumeCapacity(Air.Block{ .body_len = 3 });
                        l.sema.air_extra.appendAssumeCapacity(@backingInt(ld_flag));
                        l.sema.air_extra.appendAssumeCapacity(@backingInt(reset));
                        l.sema.air_extra.appendAssumeCapacity(@backingInt(cond_br));
                        l.sema.air_instructions.set(@backingInt(inst), .{
                            .tag = .block,
                            .data = .{ .ty_pl = .{ .ty = .void, .payload = blk_payload } },
                        });
                        try kept.append(l.gpa, inst);
                        continue;
                    }

                    const has_wipe = zcu.gigTypeHasWipeOnDrop(val_ty, 0);
                    if (drop.operand_is_ptr == 0 and drop.deinit_fn != .none and !has_wipe) {
                        try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Call).@"struct".field_names.len + 1);
                        const call_payload = l.sema.addExtraAssumeCapacity(Air.Call{ .args_len = 1 });
                        l.sema.air_extra.appendAssumeCapacity(@backingInt(operand));
                        l.sema.air_instructions.set(@backingInt(inst), .{
                            .tag = .call,
                            .data = .{ .pl_op = .{ .operand = drop.deinit_fn, .payload = call_payload } },
                        });
                    } else {
                        var body_insts: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                        defer body_insts.deinit(l.gpa);
                        var drop_val = operand;
                        if (drop.operand_is_ptr != 0 and val_ty.isAffine(zcu)) {
                            const load_idx = try l.appendAirInst(.{
                                .tag = .load,
                                .data = .{ .ty_op = .{ .ty = val_ty, .operand = operand } },
                            });
                            try body_insts.append(l.gpa, load_idx);
                            drop_val = load_idx.toRef();
                        }
                        try l.emitDropOfValue(&body_insts, drop_val, val_ty, drop.deinit_fn);
                        if (has_wipe) {
                            try l.emitWipePlace(&body_insts, operand, drop.operand_is_ptr != 0, val_ty);
                        }
                        const br_idx = try l.appendAirInst(.{
                            .tag = .br,
                            .data = .{ .br = .{ .block_inst = inst, .operand = .void_value } },
                        });
                        try body_insts.append(l.gpa, br_idx);
                        try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Block).@"struct".field_names.len + body_insts.items.len);
                        const blk_payload = l.sema.addExtraAssumeCapacity(Air.Block{ .body_len = @intCast(body_insts.items.len) });
                        for (body_insts.items) |bi| l.sema.air_extra.appendAssumeCapacity(@backingInt(bi));
                        l.sema.air_instructions.set(@backingInt(inst), .{
                            .tag = .block,
                            .data = .{ .ty_pl = .{ .ty = .void, .payload = blk_payload } },
                        });
                    }
                    try kept.append(l.gpa, inst);
                },

                .gig_region_begin => {
                    // A region starts in 2 KiB lent by this function's stack frame, so small regions never touch
                    // the kernel (`Region.initInline`); the marker's slot becomes
                    //   { buf = alloc [2048]u8 align(16); region = initInline(id, buf, 2048); br region }
                    const region_id = data.ty_pl.payload;
                    const init_fn = try l.getRegionInitFn();
                    const inline_bytes: u64 = 2048;
                    const arr_ty = try l.pt.arrayType(.{ .len = inline_bytes, .child = .u8_type });
                    const buf_ptr_ty = try l.pt.ptrType(.{
                        .child = arr_ty.toIntern(),
                        .flags = .{ .size = .one, .alignment = .fromByteUnits(16) },
                    });
                    const many_ptr_ty = try l.pt.ptrType(.{
                        .child = .u8_type,
                        .flags = .{ .size = .many },
                        .gig_flags = .{ .is_raw = true },
                    });
                    const id_ref = Air.internedToRef((try l.pt.intValue(.u32, region_id)).toIntern());
                    const len_ref = Air.internedToRef((try l.pt.intValue(.usize, inline_bytes)).toIntern());

                    const alloc_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
                    try l.sema.air_instructions.append(l.gpa, .{ .tag = .alloc, .data = .{ .ty = buf_ptr_ty } });
                    const cast_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
                    try l.sema.air_instructions.append(l.gpa, .{
                        .tag = .ptr_cast,
                        .data = .{ .ty_op = .{ .ty = many_ptr_ty, .operand = alloc_idx.toRef() } },
                    });

                    try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Call).@"struct".field_names.len + 3 + @typeInfo(Air.Block).@"struct".field_names.len + 4);
                    const call_payload = l.sema.addExtraAssumeCapacity(Air.Call{ .args_len = 3 });
                    l.sema.air_extra.appendAssumeCapacity(@backingInt(id_ref));
                    l.sema.air_extra.appendAssumeCapacity(@backingInt(cast_idx.toRef()));
                    l.sema.air_extra.appendAssumeCapacity(@backingInt(len_ref));
                    const call_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
                    try l.sema.air_instructions.append(l.gpa, .{
                        .tag = .call,
                        .data = .{ .pl_op = .{ .operand = init_fn, .payload = call_payload } },
                    });
                    const br_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
                    try l.sema.air_instructions.append(l.gpa, .{
                        .tag = .br,
                        .data = .{ .br = .{ .block_inst = inst, .operand = call_idx.toRef() } },
                    });
                    const blk_payload = l.sema.addExtraAssumeCapacity(Air.Block{ .body_len = 4 });
                    l.sema.air_extra.appendAssumeCapacity(@backingInt(alloc_idx));
                    l.sema.air_extra.appendAssumeCapacity(@backingInt(cast_idx));
                    l.sema.air_extra.appendAssumeCapacity(@backingInt(call_idx));
                    l.sema.air_extra.appendAssumeCapacity(@backingInt(br_idx));
                    l.sema.air_instructions.set(@backingInt(inst), .{
                        .tag = .block,
                        .data = .{ .ty_pl = .{ .ty = data.ty_pl.ty, .payload = blk_payload } },
                    });
                    try l.region_handles.put(l.gpa, region_id, inst);
                    try kept.append(l.gpa, inst);
                },

                .gig_region_end => {
                    const region_id = data.pl_op.payload;
                    if (l.region_handles.get(region_id)) |handle_inst| {
                        const deinit_fn = try l.getRegionDeinitFn();
                        try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Call).@"struct".field_names.len + 1);
                        const payload = l.sema.addExtraAssumeCapacity(Air.Call{ .args_len = 1 });
                        l.sema.air_extra.appendAssumeCapacity(@backingInt(handle_inst.toRef()));

                        l.sema.air_instructions.set(@backingInt(inst), .{
                            .tag = .call,
                            .data = .{ .pl_op = .{
                                .operand = deinit_fn,
                                .payload = payload,
                            } },
                        });
                        try kept.append(l.gpa, inst);
                    }
                },

                .gig_scope_begin, .gig_scope_end, .gig_var_init => {
                    // Scope cancellation barriers and local var init markers are verified by `Gig/Check.zig`;
                    // strip marker instructions so backends see pure AIR.
                },

                .gig_spawn => {
                    // The task was queued by the runtime call that precedes the marker; the marker's
                    // value is that call's result (the task handle).
                    const air_view: Air = .{
                        .instructions = l.sema.air_instructions.slice(),
                        .extra = l.sema.air_extra,
                    };
                    const extra = air_view.extraData(Air.GigSpawn, data.ty_pl.payload);
                    try l.forward_map.put(l.gpa, inst, try l.remapRef(extra.data.handle));
                },

                .bit_cast => {
                    const op = try l.remapRef(data.ty_op.operand);
                    const air_view: Air = .{
                        .instructions = l.sema.air_instructions.slice(),
                        .extra = l.sema.air_extra,
                    };
                    const op_ty = air_view.typeOf(op, ip);
                    const dest_ty = data.ty_op.ty;
                    if (op_ty.unwrapGigQual(zcu).eql(dest_ty.unwrapGigQual(zcu)) and !op_ty.eql(dest_ty)) {
                        try l.forward_map.put(l.gpa, inst, op);
                    } else {
                        l.sema.air_instructions.items(.data)[@backingInt(inst)].ty_op.operand = op;
                        try kept.append(l.gpa, inst);
                    }
                },

                else => {
                    // Self-tail-recursion lowering: replace `call_always_tail(self, args...)`
                    // followed by `ret` with parameter slot stores + `repeat(tail_loop_inst)`
                    // so guaranteed O(1) stack reuse works on EVERY backend!
                    if (tag == .call_always_tail and l.tail_loop_inst != null and l.isSelfTailCall(inst)) {
                        const call_payload = data.pl_op.payload;
                        const args_len = l.sema.air_extra.items[call_payload];
                        const args_copy = try l.gpa.alloc(Air.Inst.Ref, args_len);
                        defer l.gpa.free(args_copy);
                        for (0..args_len) |ai| {
                            const raw_arg: Air.Inst.Ref = @fromBackingInt(@intCast(l.sema.air_extra.items[call_payload + 1 + ai]));
                            args_copy[ai] = try l.remapRef(raw_arg);
                        }
                        // Emit a `block` containing stores to all parameter slots followed by `repeat(tail_loop_inst)`.
                        var tail_seq: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                        defer tail_seq.deinit(l.gpa);
                        for (l.tail_param_slots, 0..) |slot_inst, pi| {
                            if (pi < args_copy.len) {
                                const store_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
                                try l.sema.air_instructions.append(l.gpa, .{
                                    .tag = .store,
                                    .data = .{ .bin_op = .{
                                        .lhs = slot_inst.toRef(),
                                        .rhs = args_copy[pi],
                                    } },
                                });
                                try tail_seq.append(l.gpa, store_idx);
                            }
                        }
                        const rep_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
                        try l.sema.air_instructions.append(l.gpa, .{
                            .tag = .repeat,
                            .data = .{ .repeat = .{ .loop_inst = l.tail_loop_inst.? } },
                        });
                        try tail_seq.append(l.gpa, rep_idx);

                        try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Block).@"struct".field_names.len + tail_seq.items.len);
                        const blk_payload = l.sema.addExtraAssumeCapacity(Air.Block{
                            .body_len = @intCast(tail_seq.items.len),
                        });
                        l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(tail_seq.items));
                        l.sema.air_instructions.set(@backingInt(inst), .{
                            .tag = .block,
                            .data = .{ .ty_pl = .{
                                .ty = .noreturn,
                                .payload = blk_payload,
                            } },
                        });
                        try kept.append(l.gpa, inst);
                        // Stop emitting unreachable instructions (like the trailing `ret` after `call_always_tail`) in this body!
                        break;
                    }

                    try l.remapOperands(inst);
                    try kept.append(l.gpa, inst);

                    // Recurse into nested control-flow bodies.
                    const cur_data = l.sema.air_instructions.items(.data)[@backingInt(inst)];
                    switch (tag) {
                        .block, .loop => {
                            const new_payload = try l.rewriteBlockPayload(cur_data.ty_pl.payload, 0);
                            l.sema.air_instructions.items(.data)[@backingInt(inst)].ty_pl.payload = new_payload;
                        },
                        .dbg_inline_block => {
                            const sub_payload = cur_data.ty_pl.payload;
                            const func_ip: InternPool.Index = @fromBackingInt(l.sema.air_extra.items[sub_payload]);
                            const sub_len = l.sema.air_extra.items[sub_payload + 1];
                            var sub_kept: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                            defer sub_kept.deinit(l.gpa);
                            try l.rewriteSlice(sub_payload + 2, sub_len, &sub_kept);
                            if (sub_kept.items.len <= sub_len) {
                                try l.writeBackInPlace(sub_payload + 2, sub_len, sub_kept.items);
                            } else {
                                try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.DbgInlineBlock).@"struct".field_names.len + sub_kept.items.len);
                                const new_payload = l.sema.addExtraAssumeCapacity(Air.DbgInlineBlock{
                                    .func = func_ip,
                                    .body_len = @intCast(sub_kept.items.len),
                                });
                                l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(sub_kept.items));
                                l.sema.air_instructions.items(.data)[@backingInt(inst)].ty_pl.payload = new_payload;
                            }
                        },
                        .cond_br => {
                            const cb_payload = cur_data.pl_op.payload;
                            const air_before: Air = .{
                                .instructions = l.sema.air_instructions.slice(),
                                .extra = l.sema.air_extra,
                            };
                            const cb_extra = air_before.extraData(Air.CondBr, cb_payload);
                            const then_len = cb_extra.data.then_body_len;
                            const else_len = cb_extra.data.else_body_len;
                            const hints = cb_extra.data.branch_hints;
                            const then_start: u32 = @intCast(cb_extra.end);

                            var then_kept: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                            defer then_kept.deinit(l.gpa);
                            var else_kept: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                            defer else_kept.deinit(l.gpa);
                            try l.rewriteSlice(then_start, then_len, &then_kept);
                            try l.rewriteSlice(then_start + then_len, else_len, &else_kept);

                            if (then_kept.items.len <= then_len and else_kept.items.len <= else_len) {
                                try l.writeBackInPlace(then_start, then_len, then_kept.items);
                                try l.writeBackInPlace(then_start + then_len, else_len, else_kept.items);
                            } else {
                                try l.sema.air_extra.ensureUnusedCapacity(
                                    l.gpa,
                                    @typeInfo(Air.CondBr).@"struct".field_names.len + then_kept.items.len + else_kept.items.len,
                                );
                                const new_cb = l.sema.addExtraAssumeCapacity(Air.CondBr{
                                    .then_body_len = @intCast(then_kept.items.len),
                                    .else_body_len = @intCast(else_kept.items.len),
                                    .branch_hints = hints,
                                });
                                l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(then_kept.items));
                                l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(else_kept.items));
                                l.sema.air_instructions.items(.data)[@backingInt(inst)].pl_op.payload = new_cb;
                            }
                        },
                        .@"try", .try_cold => {
                            const tr_payload = cur_data.pl_op.payload;
                            const err_len = l.sema.air_extra.items[tr_payload];
                            var err_kept: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                            defer err_kept.deinit(l.gpa);
                            try l.rewriteSlice(tr_payload + 1, err_len, &err_kept);
                            if (err_kept.items.len <= err_len) {
                                try l.writeBackInPlace(tr_payload + 1, err_len, err_kept.items);
                            } else {
                                try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Try).@"struct".field_names.len + err_kept.items.len);
                                const new_tr = l.sema.addExtraAssumeCapacity(Air.Try{
                                    .body_len = @intCast(err_kept.items.len),
                                });
                                l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(err_kept.items));
                                l.sema.air_instructions.items(.data)[@backingInt(inst)].pl_op.payload = new_tr;
                            }
                        },
                        .try_ptr, .try_ptr_cold => {
                            const tp_payload = cur_data.ty_pl.payload;
                            const ptr_raw: Air.Inst.Ref = @fromBackingInt(l.sema.air_extra.items[tp_payload]);
                            const err_len = l.sema.air_extra.items[tp_payload + 1];
                            var err_kept: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
                            defer err_kept.deinit(l.gpa);
                            try l.rewriteSlice(tp_payload + 2, err_len, &err_kept);
                            if (err_kept.items.len <= err_len) {
                                try l.writeBackInPlace(tp_payload + 2, err_len, err_kept.items);
                            } else {
                                try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.TryPtr).@"struct".field_names.len + err_kept.items.len);
                                const new_tp = l.sema.addExtraAssumeCapacity(Air.TryPtr{
                                    .ptr = ptr_raw,
                                    .body_len = @intCast(err_kept.items.len),
                                });
                                l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(err_kept.items));
                                l.sema.air_instructions.items(.data)[@backingInt(inst)].ty_pl.payload = new_tp;
                            }
                        },
                        .switch_br, .loop_switch_br => {
                            try l.rewriteSwitchBodies(inst);
                        },
                        else => {},
                    }
                },
            }
        }
        // The reads of the last instruction (the loop is also left early, after a lowered self tail call).
        if (pending.items.len != 0) try l.insertSlotReads(kept, mark, pending.items);
    }

    fn rewriteSwitchBodies(l: *Lowerer, inst: Air.Inst.Index) Sema.CompileError!void {
        const CaseMeta = struct {
            items_offset: u32,
            items_len: u32,
            ranges_offset: u32,
            ranges_len: u32,
            body_offset: u32,
            body_len: u32,
            kept: std.ArrayListUnmanaged(Air.Inst.Index) = .empty,
        };
        const air_view: Air = .{
            .instructions = l.sema.air_instructions.slice(),
            .extra = l.sema.air_extra,
        };
        const sb = air_view.unwrapSwitch(inst);
        const hint_bag_count: u32 = @divCeil(sb.cases_len + 1, 10);
        const hints_offset = sb.branch_hints_start;

        const cases_meta = try l.gpa.alloc(CaseMeta, sb.cases_len);
        defer {
            for (cases_meta) |*cm| cm.kept.deinit(l.gpa);
            l.gpa.free(cases_meta);
        }
        @memset(cases_meta, .{
            .items_offset = 0,
            .items_len = 0,
            .ranges_offset = 0,
            .ranges_len = 0,
            .body_offset = 0,
            .body_len = 0,
        });

        var it = sb.iterateCases();
        while (it.next()) |case| {
            const items_offset: u32 = @intCast((@intFromPtr(case.items.ptr) - @intFromPtr(l.sema.air_extra.items.ptr)) / @sizeOf(u32));
            const ranges_offset: u32 = @intCast((@intFromPtr(case.ranges.ptr) - @intFromPtr(l.sema.air_extra.items.ptr)) / @sizeOf(u32));
            const body_offset: u32 = @intCast((@intFromPtr(case.body.ptr) - @intFromPtr(l.sema.air_extra.items.ptr)) / @sizeOf(u32));
            cases_meta[case.idx] = .{
                .items_offset = items_offset,
                .items_len = @intCast(case.items.len),
                .ranges_offset = ranges_offset,
                .ranges_len = @intCast(case.ranges.len),
                .body_offset = body_offset,
                .body_len = @intCast(case.body.len),
            };
        }
        const eb = it.elseBody();
        const else_offset: u32 = if (eb.len > 0)
            @intCast((@intFromPtr(eb.ptr) - @intFromPtr(l.sema.air_extra.items.ptr)) / @sizeOf(u32))
        else
            0;
        const else_len: u32 = @intCast(eb.len);

        var any_grew = false;
        for (cases_meta) |*cm| {
            try l.rewriteSlice(cm.body_offset, cm.body_len, &cm.kept);
            if (cm.kept.items.len > cm.body_len) any_grew = true;
        }
        var else_kept: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
        defer else_kept.deinit(l.gpa);
        if (else_len > 0) {
            try l.rewriteSlice(else_offset, else_len, &else_kept);
            if (else_kept.items.len > else_len) any_grew = true;
        }

        if (!any_grew) {
            for (cases_meta) |*cm| {
                try l.writeBackInPlace(cm.body_offset, cm.body_len, cm.kept.items);
            }
            if (else_len > 0) {
                try l.writeBackInPlace(else_offset, else_len, else_kept.items);
            }
            return;
        }

        var total_words: usize = @typeInfo(Air.SwitchBr).@"struct".field_names.len + hint_bag_count + else_kept.items.len;
        for (cases_meta) |*cm| {
            total_words += @typeInfo(Air.SwitchBr.Case).@"struct".field_names.len + cm.items_len + cm.ranges_len * 2 + cm.kept.items.len;
        }
        try l.sema.air_extra.ensureUnusedCapacity(l.gpa, total_words);

        const new_sw = l.sema.addExtraAssumeCapacity(Air.SwitchBr{
            .cases_len = sb.cases_len,
            .else_body_len = @intCast(else_kept.items.len),
        });
        for (0..hint_bag_count) |hi| {
            l.sema.air_extra.appendAssumeCapacity(l.sema.air_extra.items[hints_offset + hi]);
        }
        for (cases_meta) |*cm| {
            _ = l.sema.addExtraAssumeCapacity(Air.SwitchBr.Case{
                .items_len = cm.items_len,
                .ranges_len = cm.ranges_len,
                .body_len = @intCast(cm.kept.items.len),
            });
            for (0..cm.items_len) |ii| {
                l.sema.air_extra.appendAssumeCapacity(l.sema.air_extra.items[cm.items_offset + ii]);
            }
            for (0..(cm.ranges_len * 2)) |ri| {
                l.sema.air_extra.appendAssumeCapacity(l.sema.air_extra.items[cm.ranges_offset + ri]);
            }
            l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(cm.kept.items));
        }
        l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(else_kept.items));
        l.sema.air_instructions.items(.data)[@backingInt(inst)].pl_op.payload = new_sw;
    }

    fn rewriteBlockPayload(l: *Lowerer, payload: u32, skip_prefix: u32) Sema.CompileError!u32 {
        const total_len = l.sema.air_extra.items[payload];
        const body_offset = payload + 1 + skip_prefix;
        const body_len = total_len - skip_prefix;

        var kept: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
        defer kept.deinit(l.gpa);
        try l.rewriteSlice(body_offset, body_len, &kept);
        if (kept.items.len <= body_len) {
            try l.writeBackInPlace(body_offset, body_len, kept.items);
            return payload;
        }

        const new_total = skip_prefix + @as(u32, @intCast(kept.items.len));
        try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Block).@"struct".field_names.len + new_total);
        const new_payload = l.sema.addExtraAssumeCapacity(Air.Block{ .body_len = new_total });
        for (0..skip_prefix) |pi| {
            l.sema.air_extra.appendAssumeCapacity(l.sema.air_extra.items[payload + 1 + pi]);
        }
        l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(kept.items));
        return new_payload;
    }

    fn writeBackInPlace(
        l: *Lowerer,
        body_offset: u32,
        body_len: u32,
        kept_items: []const Air.Inst.Index,
    ) Allocator.Error!void {
        const zcu = l.pt.zcu;
        const ip = &zcu.intern_pool;

        if (kept_items.len == body_len) {
            @memcpy(@as([]Air.Inst.Index, @ptrCast(l.sema.air_extra.items[body_offset..][0..body_len])), kept_items);
        } else {
            // Check if the last kept instruction is noreturn (e.g. lowered self-tail `block(noreturn)`):
            // We must NOT append `dbg_empty_stmt` after a `noreturn` terminator!
            const last_is_noreturn = if (kept_items.len > 0) blk: {
                const air_view: Air = .{
                    .instructions = l.sema.air_instructions.slice(),
                    .extra = l.sema.air_extra,
                };
                break :blk air_view.typeOfIndex(kept_items[kept_items.len - 1], ip).isNoReturn(zcu);
            } else false;

            if (last_is_noreturn) {
                // Put `dbg_empty_stmt` BEFORE the noreturn terminator so the terminator stays the final instruction!
                const pad_count = body_len - kept_items.len;
                var write_i: usize = 0;
                for (kept_items[0 .. kept_items.len - 1]) |k| {
                    l.sema.air_extra.items[body_offset + write_i] = @backingInt(k);
                    write_i += 1;
                }
                for (0..pad_count) |_| {
                    const nop_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
                    try l.sema.air_instructions.append(l.gpa, .{
                        .tag = .dbg_empty_stmt,
                        .data = .{ .no_op = {} },
                    });
                    l.sema.air_extra.items[body_offset + write_i] = @backingInt(nop_idx);
                    write_i += 1;
                }
                l.sema.air_extra.items[body_offset + write_i] = @backingInt(kept_items[kept_items.len - 1]);
            } else {
                var write_i: usize = 0;
                for (kept_items) |k| {
                    l.sema.air_extra.items[body_offset + write_i] = @backingInt(k);
                    write_i += 1;
                }
                while (write_i < body_len) : (write_i += 1) {
                    const nop_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
                    try l.sema.air_instructions.append(l.gpa, .{
                        .tag = .dbg_empty_stmt,
                        .data = .{ .no_op = {} },
                    });
                    l.sema.air_extra.items[body_offset + write_i] = @backingInt(nop_idx);
                }
            }
        }
    }

    fn isSelfTailCall(l: *const Lowerer, inst: Air.Inst.Index) bool {
        const ip = &l.pt.zcu.intern_pool;
        const callee_ref = l.sema.air_instructions.items(.data)[@backingInt(inst)].pl_op.operand;
        const callee_ip = callee_ref.toInterned() orelse return false;
        const self_orig = ip.unwrapCoercedFunc(l.func_index);
        return switch (ip.indexToKey(callee_ip)) {
            .func => ip.unwrapCoercedFunc(callee_ip) == self_orig,
            .ptr => |p| switch (p.base_addr) {
                .nav => |nav_idx| blk: {
                    const resolved = ip.getNav(nav_idx).resolved orelse break :blk false;
                    break :blk resolved.value != .none and ip.isFuncBody(resolved.value) and ip.unwrapCoercedFunc(resolved.value) == self_orig;
                },
                else => false,
            },
            else => false,
        };
    }

    fn setupSelfTailLoop(l: *Lowerer, main_block_index: u32) Allocator.Error!void {
        const zcu = l.pt.zcu;
        const main_len = l.sema.air_extra.items[main_block_index];
        const orig_main = try l.gpa.alloc(Air.Inst.Index, main_len);
        defer l.gpa.free(orig_main);
        @memcpy(orig_main, @as([]const Air.Inst.Index, @ptrCast(l.sema.air_extra.items[main_block_index + 1 ..][0..main_len])));

        // Partition leading `arg` instructions from the rest of the body.
        var leading_args: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
        defer leading_args.deinit(l.gpa);
        var rest_start: usize = 0;
        while (rest_start < orig_main.len and l.sema.air_instructions.items(.tag)[@backingInt(orig_main[rest_start])] == .arg) : (rest_start += 1) {
            try leading_args.append(l.gpa, orig_main[rest_start]);
        }

        // Allocate stack slots for each runtime parameter, store initial arg values,
        // and create a `loop` wrapping the body with fresh `load`s mapped in `forward_map`.
        var new_main: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
        defer new_main.deinit(l.gpa);
        try new_main.appendSlice(l.gpa, leading_args.items);

        const slots = try l.gpa.alloc(Air.Inst.Index, leading_args.items.len);
        var loop_body: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
        defer loop_body.deinit(l.gpa);

        for (leading_args.items, 0..) |arg_inst, pi| {
            const param_ty = l.sema.air_instructions.items(.data)[@backingInt(arg_inst)].arg.ty;
            const ptr_ty = try l.pt.ptrType(.{
                .child = param_ty.toIntern(),
                .flags = .{ .size = .one, .is_const = false },
            });
            const slot_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
            try l.sema.air_instructions.append(l.gpa, .{
                .tag = .alloc,
                .data = .{ .ty = ptr_ty },
            });
            slots[pi] = slot_idx;
            try new_main.append(l.gpa, slot_idx);

            const store_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
            try l.sema.air_instructions.append(l.gpa, .{
                .tag = .store,
                .data = .{ .bin_op = .{
                    .lhs = slot_idx.toRef(),
                    .rhs = arg_inst.toRef(),
                } },
            });
            try new_main.append(l.gpa, store_idx);

            const load_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
            try l.sema.air_instructions.append(l.gpa, .{
                .tag = .load,
                .data = .{ .ty_op = .{
                    .ty = param_ty,
                    .operand = slot_idx.toRef(),
                } },
            });
            try loop_body.append(l.gpa, load_idx);
            try l.forward_map.put(l.gpa, arg_inst, load_idx.toRef());
        }
        for (l.flags.param_flags.items) |flag_index| {
            const reset_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
            try l.sema.air_instructions.append(l.gpa, .{
                .tag = .store,
                .data = .{ .bin_op = .{
                    .lhs = l.flag_allocs[flag_index].toRef(),
                    .rhs = .bool_false,
                } },
            });
            try loop_body.append(l.gpa, reset_idx);
        }

        try loop_body.appendSlice(l.gpa, orig_main[rest_start..]);

        try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Block).@"struct".field_names.len + loop_body.items.len);
        const loop_payload = l.sema.addExtraAssumeCapacity(Air.Block{
            .body_len = @intCast(loop_body.items.len),
        });
        l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(loop_body.items));

        const loop_idx: Air.Inst.Index = @fromBackingInt(@intCast(l.sema.air_instructions.len));
        try l.sema.air_instructions.append(l.gpa, .{
            .tag = .loop,
            .data = .{ .ty_pl = .{
                .ty = .noreturn,
                .payload = loop_payload,
            } },
        });
        try new_main.append(l.gpa, loop_idx);

        try l.sema.air_extra.ensureUnusedCapacity(l.gpa, @typeInfo(Air.Block).@"struct".field_names.len + new_main.items.len);
        const new_main_idx = l.sema.addExtraAssumeCapacity(Air.Block{
            .body_len = @intCast(new_main.items.len),
        });
        l.sema.air_extra.appendSliceAssumeCapacity(@ptrCast(new_main.items));
        l.sema.air_extra.items[@backingInt(Air.ExtraIndex.main_block)] = new_main_idx;

        l.tail_loop_inst = loop_idx;
        l.tail_param_slots = slots;
        _ = zcu;
    }

    fn remapOperands(l: *Lowerer, inst: Air.Inst.Index) Allocator.Error!void {
        if (l.forward_map.count() == 0 and l.slot_reads == null) return;
        const tag = l.sema.air_instructions.items(.tag)[@backingInt(inst)];
        const data_ptr = &l.sema.air_instructions.items(.data)[@backingInt(inst)];
        const zcu = l.pt.zcu;

        switch (tag) {
            .load,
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
            .int_from_float,
            .int_from_float_optimized,
            .int_from_float_safe,
            .int_from_float_optimized_safe,
            .float_from_int,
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
            => {
                data_ptr.ty_op.operand = try l.remapRef(data_ptr.ty_op.operand);
            },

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
            => {
                data_ptr.un_op = try l.remapRef(data_ptr.un_op);
            },

            .br => {
                data_ptr.br.operand = try l.remapRef(data_ptr.br.operand);
            },

            .dbg_var_ptr, .dbg_var_val, .dbg_arg_inline => {
                data_ptr.pl_op.operand = try l.remapRef(data_ptr.pl_op.operand);
            },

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
                data_ptr.bin_op.lhs = try l.remapRef(data_ptr.bin_op.lhs);
                data_ptr.bin_op.rhs = try l.remapRef(data_ptr.bin_op.rhs);
            },

            .struct_field_ptr, .agg_field_val => {
                const off = data_ptr.ty_pl.payload;
                const old_ref: Air.Inst.Ref = @fromBackingInt(@intCast(l.sema.air_extra.items[off]));
                l.sema.air_extra.items[off] = @backingInt(try l.remapRef(old_ref));
            },

            .slice,
            .slice_elem_ptr,
            .ptr_elem_ptr,
            .ptr_add,
            .ptr_sub,
            .add_with_overflow,
            .sub_with_overflow,
            .mul_with_overflow,
            .shl_with_overflow,
            => {
                const off = data_ptr.ty_pl.payload;
                const lhs: Air.Inst.Ref = @fromBackingInt(@intCast(l.sema.air_extra.items[off]));
                const rhs: Air.Inst.Ref = @fromBackingInt(@intCast(l.sema.air_extra.items[off + 1]));
                l.sema.air_extra.items[off] = @backingInt(try l.remapRef(lhs));
                l.sema.air_extra.items[off + 1] = @backingInt(try l.remapRef(rhs));
            },

            .aggregate_init => {
                const ty = data_ptr.ty_pl.ty;
                const len = ty.arrayLen(zcu);
                const off = data_ptr.ty_pl.payload;
                for (0..len) |ei| {
                    const old_ref: Air.Inst.Ref = @fromBackingInt(@intCast(l.sema.air_extra.items[off + ei]));
                    l.sema.air_extra.items[off + ei] = @backingInt(try l.remapRef(old_ref));
                }
            },

            .union_init => {
                const off = data_ptr.ty_pl.payload;
                const old_ref: Air.Inst.Ref = @fromBackingInt(@intCast(l.sema.air_extra.items[off + 1]));
                l.sema.air_extra.items[off + 1] = @backingInt(try l.remapRef(old_ref));
            },

            .call, .call_always_tail, .call_never_tail, .call_never_inline => {
                data_ptr.pl_op.operand = try l.remapRef(data_ptr.pl_op.operand);
                const off = data_ptr.pl_op.payload;
                const args_len = l.sema.air_extra.items[off];
                for (0..args_len) |ai| {
                    const old_ref: Air.Inst.Ref = @fromBackingInt(@intCast(l.sema.air_extra.items[off + 1 + ai]));
                    l.sema.air_extra.items[off + 1 + ai] = @backingInt(try l.remapRef(old_ref));
                }
            },

            .cond_br, .@"try", .try_cold => {
                data_ptr.pl_op.operand = try l.remapRef(data_ptr.pl_op.operand);
            },

            .try_ptr, .try_ptr_cold => {
                const off = data_ptr.ty_pl.payload;
                const old_ref: Air.Inst.Ref = @fromBackingInt(@intCast(l.sema.air_extra.items[off]));
                l.sema.air_extra.items[off] = @backingInt(try l.remapRef(old_ref));
            },

            .switch_br, .loop_switch_br => {
                data_ptr.pl_op.operand = try l.remapRef(data_ptr.pl_op.operand);
            },

            else => {},
        }
    }
};

pub fn run(
    pt: Zcu.PerThread,
    sema: *Sema,
    root_block: *Sema.Block,
    func_index: InternPool.Index,
    flags: *const Check.Flags,
) Sema.CompileError!void {
    const tags = sema.air_instructions.items(.tag);
    var has_gig = false;
    var has_self_tail = false;

    var lowerer: Lowerer = .{
        .pt = pt,
        .sema = sema,
        .root_block = root_block,
        .gpa = pt.zcu.gpa,
        .func_index = func_index,
        .flags = flags,
    };
    defer if (lowerer.flag_allocs.len > 0) pt.zcu.gpa.free(lowerer.flag_allocs);
    defer lowerer.region_handles.deinit(pt.zcu.gpa);
    defer lowerer.forward_map.deinit(pt.zcu.gpa);
    defer if (lowerer.tail_param_slots.len > 0) pt.zcu.gpa.free(lowerer.tail_param_slots);

    for (tags, 0..) |t, idx| {
        switch (t) {
            .gig_move,
            .gig_freeze,
            .gig_drop,
            .gig_region_begin,
            .gig_region_end,
            .gig_scope_begin,
            .gig_scope_end,
            .gig_var_init,
            .gig_spawn,
            .gig_join,
            => has_gig = true,
            .bit_cast => {
                const ty_op = sema.air_instructions.items(.data)[idx].ty_op;
                const air_view: Air = .{
                    .instructions = sema.air_instructions.slice(),
                    .extra = sema.air_extra,
                };
                const op_ty = air_view.typeOf(ty_op.operand, &pt.zcu.intern_pool);
                if (op_ty.unwrapGigQual(pt.zcu).eql(ty_op.ty.unwrapGigQual(pt.zcu)) and !op_ty.eql(ty_op.ty)) {
                    has_gig = true;
                }
            },
            .call_always_tail => {
                if (lowerer.isSelfTailCall(@fromBackingInt(@intCast(idx)))) {
                    has_self_tail = true;
                }
            },
            else => {},
        }
    }
    if (!has_gig and !has_self_tail and sema.gig_owner_slots.count() == 0) return;

    // Drop flags: one `bool` slot per flagged value, cleared at the top of the function.
    var prologue: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
    defer prologue.deinit(pt.zcu.gpa);
    if (flags.count > 0) {
        lowerer.flag_allocs = try pt.zcu.gpa.alloc(Air.Inst.Index, flags.count);
        const flag_ptr_ty = try pt.ptrType(.{ .child = .bool_type, .flags = .{ .size = .one } });
        for (lowerer.flag_allocs) |*slot| {
            const alloc_idx: Air.Inst.Index = @fromBackingInt(@intCast(sema.air_instructions.len));
            try sema.air_instructions.append(pt.zcu.gpa, .{ .tag = .alloc, .data = .{ .ty = flag_ptr_ty } });
            const store_idx: Air.Inst.Index = @fromBackingInt(@intCast(sema.air_instructions.len));
            try sema.air_instructions.append(pt.zcu.gpa, .{
                .tag = .store,
                .data = .{ .bin_op = .{ .lhs = alloc_idx.toRef(), .rhs = .bool_false } },
            });
            slot.* = alloc_idx;
            try prologue.append(pt.zcu.gpa, alloc_idx);
            try prologue.append(pt.zcu.gpa, store_idx);
        }
    }

    if (has_self_tail) {
        const orig_main_idx = sema.air_extra.items[@backingInt(Air.ExtraIndex.main_block)];
        try lowerer.setupSelfTailLoop(orig_main_idx);
        const loop_inst = lowerer.tail_loop_inst.?;
        const loop_payload = sema.air_instructions.items(.data)[@backingInt(loop_inst)].ty_pl.payload;
        // Rewrite only the body inside the loop (skipping the leading parameter `load`s and parameter flag resets)!
        const skip_prefix: u32 = @intCast(lowerer.tail_param_slots.len + flags.param_flags.items.len);
        const new_loop_payload = try lowerer.rewriteBlockPayload(loop_payload, skip_prefix);
        sema.air_instructions.items(.data)[@backingInt(loop_inst)].ty_pl.payload = new_loop_payload;
    } else {
        const main_block_index = sema.air_extra.items[@backingInt(Air.ExtraIndex.main_block)];
        const new_main_payload = try lowerer.rewriteBlockPayload(main_block_index, 0);
        sema.air_extra.items[@backingInt(Air.ExtraIndex.main_block)] = new_main_payload;
    }

    if (prologue.items.len > 0) {
        // Splice the flag slots in right after the leading `arg` instructions.
        const gpa = pt.zcu.gpa;
        const main_block_index = sema.air_extra.items[@backingInt(Air.ExtraIndex.main_block)];
        const main_len = sema.air_extra.items[main_block_index];
        const old_body: []const Air.Inst.Index = @ptrCast(sema.air_extra.items[main_block_index + 1 ..][0..main_len]);
        var keep_args: usize = 0;
        while (keep_args < old_body.len and sema.air_instructions.items(.tag)[@backingInt(old_body[keep_args])] == .arg) : (keep_args += 1) {}

        var new_body: std.ArrayListUnmanaged(Air.Inst.Index) = .empty;
        defer new_body.deinit(gpa);
        try new_body.appendSlice(gpa, old_body[0..keep_args]);
        try new_body.appendSlice(gpa, prologue.items);
        try new_body.appendSlice(gpa, old_body[keep_args..]);

        try sema.air_extra.ensureUnusedCapacity(gpa, @typeInfo(Air.Block).@"struct".field_names.len + new_body.items.len);
        const new_index = sema.addExtraAssumeCapacity(Air.Block{ .body_len = @intCast(new_body.items.len) });
        sema.air_extra.appendSliceAssumeCapacity(@ptrCast(new_body.items));
        sema.air_extra.items[@backingInt(Air.ExtraIndex.main_block)] = new_index;
    }
}

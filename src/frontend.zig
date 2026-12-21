//! Decoupled Gig language frontend umbrella module.
//!
//! Isolates the Stage 0 compiler frontend (`src/frontend/`) from host Zig's
//! `std.zig` so that `lib/std/` can be written 100% in pure Gig while the
//! Stage 0 compiler builds cleanly with host Zig 0.17.1.

const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;
const Dir = std.Io.Dir;
const Cache = std.Build.Cache;
const ErrorBundle = std.zig.ErrorBundle;
const Color = std.zig.Color;

pub const tokenizer = @import("frontend/tokenizer.zig");
pub const Token = tokenizer.Token;
pub const Tokenizer = tokenizer.Tokenizer;
pub const string_literal = @import("frontend/string_literal.zig");
pub const number_literal = @import("frontend/number_literal.zig");
pub const primitives = @import("frontend/primitives.zig");
pub const isPrimitive = primitives.isPrimitive;
pub const Ast = @import("frontend/Ast.zig");
pub const Parse = @import("frontend/Parse.zig");
pub const AstGen = @import("frontend/AstGen.zig");
pub const Gir = @import("frontend/Gir.zig");
pub const Zoir = @import("frontend/Zoir.zig");
pub const ZonGen = @import("frontend/ZonGen.zig");
pub const BuiltinFn = @import("frontend/BuiltinFn.zig");
pub const AstRlAnnotate = @import("frontend/AstRlAnnotate.zig");

pub const ParsedCharLiteral = string_literal.ParsedCharLiteral;
pub const parseCharLiteral = string_literal.parseCharLiteral;
pub const parseNumberLiteral = number_literal.parseNumberLiteral;

pub const default_local_gig_cache_basename = ".gig-cache";
pub const build_gig_basename = "build.gig";

pub const SrcHasher = std.zig.SrcHasher;
pub const SrcHash = std.zig.SrcHash;
pub const max_src_size = std.zig.max_src_size;
pub const hashSrc = std.zig.hashSrc;
pub const srcHashEql = std.zig.srcHashEql;
pub const hashName = std.zig.hashName;
pub const Loc = std.zig.Loc;
pub const findLineColumn = std.zig.findLineColumn;
pub const lineDelta = std.zig.lineDelta;
pub const stringEscape = std.zig.stringEscape;
pub const charEscape = std.zig.charEscape;
pub const fmtString = std.zig.fmtString;
pub const fmtChar = std.zig.fmtChar;
pub const isUnderscore = std.zig.isUnderscore;
pub const readSourceFileToEndAlloc = std.zig.readSourceFileToEndAlloc;

pub fn isValidId(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    for (bytes, 0..) |c, i| {
        switch (c) {
            '_', 'a'...'z', 'A'...'Z' => {},
            '0'...'9' => if (i == 0) return false,
            else => return false,
        }
    }
    return Token.getKeyword(bytes) == null;
}

pub fn fmtId(bytes: []const u8) FormatId {
    return .{ .bytes = bytes, .flags = .{} };
}

pub fn fmtIdFlags(bytes: []const u8, flags: FormatId.Flags) FormatId {
    return .{ .bytes = bytes, .flags = flags };
}

pub fn fmtIdPU(bytes: []const u8) FormatId {
    return .{ .bytes = bytes, .flags = .{ .allow_primitive = true, .allow_underscore = true } };
}

pub fn fmtIdP(bytes: []const u8) FormatId {
    return .{ .bytes = bytes, .flags = .{ .allow_primitive = true } };
}

pub const FormatId = struct {
    bytes: []const u8,
    flags: Flags,
    pub const Flags = struct {
        allow_primitive: bool = false,
        allow_underscore: bool = false,
    };

    pub fn format(ctx: FormatId, writer: *Writer) Writer.Error!void {
        const bytes = ctx.bytes;
        if (isValidId(bytes) and
            (ctx.flags.allow_primitive or !isPrimitive(bytes)) and
            (ctx.flags.allow_underscore or !isUnderscore(bytes)))
        {
            return writer.writeAll(bytes);
        }
        try writer.writeAll("@\"");
        try stringEscape(bytes, writer);
        try writer.writeByte('"');
    }
};

pub const SimpleComptimeReason = enum(u32) {
    operand_setEvalBranchQuota,
    operand_setFloatMode,
    operand_branchHint,
    operand_setRuntimeSafety,
    operand_embedFile,
    operand_shuffle_mask,
    operand_atomicRmw_operation,
    operand_reduce_operation,

    export_target,
    export_options,
    extern_options,
    prefetch_options,
    call_modifier,
    compile_error_string,
    inline_assembly_code,
    atomic_order,
    slice_cat_operand,
    array_mul_factor,
    inline_call_target,
    generic_call_target,
    wasm_memory_index,
    work_group_dim_index,
    clobber,

    type,
    int_signedness,
    int_bit_width,
    array_sentinel,
    array_length,
    pointer_size,
    pointer_attrs,
    pointer_sentinel,
    slice_sentinel,
    vector_length,
    fn_ret_ty,
    fn_param_types,
    fn_param_attrs,
    fn_attrs,
    struct_layout,
    struct_field_names,
    struct_field_types,
    struct_field_attrs,
    union_layout,
    union_field_names,
    union_field_types,
    union_field_attrs,
    tuple_field_types,
    enum_field_names,
    enum_field_values,
    union_enum_tag_type,
    enum_int_tag_type,
    packed_struct_backing_int_type,
    packed_union_backing_int_type,

    decl_name,
    field_name,
    tuple_field_index,

    container_var_init,
    @"callconv",
    @"align",
    @"addrspace",
    @"linksection",

    comptime_keyword,
    comptime_call_modifier,
    inline_loop_operand,
    switch_item,
    tuple_field_default_value,
    struct_field_default_value,
    enum_field_tag_value,
    slice_single_item_ptr_bounds,
    stored_to_comptime_field,
    stored_to_comptime_var,
    casted_to_comptime_int,
    casted_to_comptime_float,
    std_lang_decl,

    pub fn message(r: SimpleComptimeReason) []const u8 {
        return switch (r) {
            .operand_setEvalBranchQuota => "operand to '@setEvalBranchQuota' must be comptime-known",
            .operand_setFloatMode => "operand to '@setFloatMode' must be comptime-known",
            .operand_branchHint => "operand to '@branchHint' must be comptime-known",
            .operand_setRuntimeSafety => "operand to '@setRuntimeSafety' must be comptime-known",
            .operand_embedFile => "operand to '@embedFile' must be comptime-known",
            .operand_shuffle_mask => "'@shuffle' mask must be comptime-known",
            .operand_atomicRmw_operation => "'@atomicRmw' operation must be comptime-known",
            .operand_reduce_operation => "'@reduce' operation must be comptime-known",

            .export_target => "export target must be comptime-known",
            .export_options => "export options must be comptime-known",
            .extern_options => "extern options must be comptime-known",
            .prefetch_options => "prefetch options must be comptime-known",
            .call_modifier => "call modifier must be comptime-known",
            .compile_error_string => "compile error string must be comptime-known",
            .inline_assembly_code => "inline assembly code must be comptime-known",
            .atomic_order => "atomic order must be comptime-known",
            .slice_cat_operand => "slice being concatenated must be comptime-known",
            .array_mul_factor => "array multiplication factor must be comptime-known",
            .inline_call_target => "function being called inline must be comptime-known",
            .generic_call_target => "generic function being called must be comptime-known",
            .wasm_memory_index => "wasm memory index must be comptime-known",
            .work_group_dim_index => "work group dimension index must be comptime-known",
            .clobber => "clobber must be comptime-known",

            .type => "types must be comptime-known",
            .int_signedness => "integer signedness must be comptime-known",
            .int_bit_width => "integer bit width must be comptime-known",
            .array_sentinel => "array sentinel value must be comptime-known",
            .array_length => "array length must be comptime-known",
            .pointer_size => "pointer size must be comptime-known",
            .pointer_attrs => "pointer attributes must be comptime-known",
            .pointer_sentinel => "pointer sentinel value must be comptime-known",
            .slice_sentinel => "slice sentinel value must be comptime-known",
            .vector_length => "vector length must be comptime-known",
            .fn_ret_ty => "function return type must be comptime-known",
            .fn_param_types => "function parameter types must be comptime-known",
            .fn_param_attrs => "function parameter attributes must be comptime-known",
            .fn_attrs => "function attributes must be comptime-known",
            .struct_layout => "struct layout must be comptime-known",
            .struct_field_names => "struct field names must be comptime-known",
            .struct_field_types => "struct field types must be comptime-known",
            .struct_field_attrs => "struct field attributes must be comptime-known",
            .union_layout => "union layout must be comptime-known",
            .union_field_names => "union field names must be comptime-known",
            .union_field_types => "union field types must be comptime-known",
            .union_field_attrs => "union field attributes must be comptime-known",
            .tuple_field_types => "tuple field types must be comptime-known",
            .enum_field_names => "enum field names must be comptime-known",
            .enum_field_values => "enum field values must be comptime-known",

            .union_enum_tag_type => "enum tag type of union must be comptime-known",
            .enum_int_tag_type => "integer tag type of enum must be comptime-known",
            .packed_struct_backing_int_type => "packed struct backing integer type must be comptime-known",
            .packed_union_backing_int_type => "packed union backing integer type must be comptime-known",

            .decl_name => "declaration name must be comptime-known",
            .field_name => "field name must be comptime-known",
            .tuple_field_index => "tuple field index must be comptime-known",

            .container_var_init => "initializer of container-level declaration must be comptime-known",
            .@"callconv" => "calling convention must be comptime-known",
            .@"align" => "alignment must be comptime-known",
            .@"addrspace" => "address space must be comptime-known",
            .@"linksection" => "linksection must be comptime-known",

            .comptime_keyword => "'comptime' keyword forces comptime evaluation",
            .comptime_call_modifier => "'.compile_time' call modifier forces comptime evaluation",
            .inline_loop_operand => "inline loop condition must be comptime-known",
            .switch_item => "switch prong values must be comptime-known",
            .tuple_field_default_value => "tuple field default value must be comptime-known",
            .struct_field_default_value => "struct field default value must be comptime-known",
            .enum_field_tag_value => "enum field tag value must be comptime-known",
            .slice_single_item_ptr_bounds => "slice of single-item pointer must have comptime-known bounds",
            .stored_to_comptime_field => "value stored to a comptime field must be comptime-known",
            .stored_to_comptime_var => "value stored to a comptime binding must be comptime-known",
            .casted_to_comptime_int => "value casted to 'comptime_int' must be comptime-known",
            .casted_to_comptime_float => "value casted to 'comptime_float' must be comptime-known",
            .std_lang_decl => "'std.lang' declaration values must be comptime-known",
        };
    }
};

pub fn addGirErrorMessages(
    eb: *ErrorBundle.Wip,
    gir: Gir,
    tree: Ast,
    source: [:0]const u8,
    src_path: []const u8,
) !void {
    const payload_index = gir.extra[@backingInt(Gir.ExtraIndex.compile_errors)];
    assert(payload_index != 0);

    const header = gir.extraData(Gir.Inst.CompileErrors, payload_index);
    const items_len = header.data.items_len;
    var extra_index = header.end;
    for (0..items_len) |_| {
        const item = gir.extraData(Gir.Inst.CompileErrors.Item, extra_index);
        extra_index = item.end;
        const err_span = blk: {
            if (item.data.node.unwrap()) |node| {
                break :blk tree.nodeToSpan(node);
            } else if (item.data.token.unwrap()) |token| {
                const start = tree.tokenStart(token) + item.data.byte_offset;
                const end = start + @as(u32, @intCast(tree.tokenSlice(token).len)) - item.data.byte_offset;
                break :blk Ast.Span{ .start = start, .end = end, .main = start };
            } else unreachable;
        };
        const err_loc = findLineColumn(source, err_span.main);

        {
            const msg = gir.nullTerminatedString(item.data.msg);
            try eb.addRootErrorMessage(.{
                .msg = try eb.addString(msg),
                .src_loc = try eb.addSourceLocation(.{
                    .src_path = try eb.addString(src_path),
                    .span_start = err_span.start,
                    .span_main = err_span.main,
                    .span_end = err_span.end,
                    .line = @intCast(err_loc.line),
                    .column = @intCast(err_loc.column),
                    .source_line = try eb.addString(err_loc.source_line),
                }),
                .notes_len = item.data.notesLen(gir),
            });
        }

        if (item.data.notes != 0) {
            const notes_start = try eb.reserveNotes(item.data.notesLen(gir));
            const block = gir.extraData(Gir.Inst.Block, item.data.notes);
            const body = gir.extra[block.end..][0..block.data.body_len];
            for (notes_start.., body) |note_i, body_elem| {
                const note_item = gir.extraData(Gir.Inst.CompileErrors.Item, body_elem);
                const msg = gir.nullTerminatedString(note_item.data.msg);
                const span = blk: {
                    if (note_item.data.node.unwrap()) |node| {
                        break :blk tree.nodeToSpan(node);
                    } else if (note_item.data.token.unwrap()) |token| {
                        const start = tree.tokenStart(token) + note_item.data.byte_offset;
                        const end = start + @as(u32, @intCast(tree.tokenSlice(token).len)) - item.data.byte_offset;
                        break :blk Ast.Span{ .start = start, .end = end, .main = start };
                    } else unreachable;
                };
                const loc = findLineColumn(source, span.main);

                const note_index = @backingInt(try eb.addErrorMessage(.{
                    .msg = try eb.addString(msg),
                    .src_loc = try eb.addSourceLocation(.{
                        .src_path = try eb.addString(src_path),
                        .span_start = span.start,
                        .span_main = span.main,
                        .span_end = span.end,
                        .line = @intCast(loc.line),
                        .column = @intCast(loc.column),
                        .source_line = if (loc.eql(err_loc))
                            0
                        else
                            try eb.addString(loc.source_line),
                    }),
                    .notes_len = 0,
                }));
                eb.extra.items[note_i] = note_index;
            }
        }
    }
}

pub fn addZoirErrorMessages(
    eb: *ErrorBundle.Wip,
    zoir: Zoir,
    tree: Ast,
    source: [:0]const u8,
    src_path: []const u8,
) !void {
    assert(zoir.hasCompileErrors());

    for (zoir.compile_errors) |err| {
        const err_span: Ast.Span = span: {
            if (err.token.unwrap()) |token| {
                const token_start = tree.tokenStart(token);
                const start = token_start + err.node_or_offset;
                const end = token_start + @as(u32, @intCast(tree.tokenSlice(token).len));
                break :span .{ .start = start, .end = end, .main = start };
            } else {
                break :span tree.nodeToSpan(@fromBackingInt(@intCast(err.node_or_offset)));
            }
        };
        const err_loc = findLineColumn(source, err_span.main);

        try eb.addRootErrorMessage(.{
            .msg = try eb.addString(err.msg.get(&zoir)),
            .src_loc = try eb.addSourceLocation(.{
                .src_path = try eb.addString(src_path),
                .span_start = err_span.start,
                .span_main = err_span.main,
                .span_end = err_span.end,
                .line = @intCast(err_loc.line),
                .column = @intCast(err_loc.column),
                .source_line = try eb.addString(err_loc.source_line),
            }),
            .notes_len = err.note_count,
        });

        const notes_start = try eb.reserveNotes(err.note_count);
        for (notes_start.., err.first_note.., 0..err.note_count) |eb_note_idx, zoir_note_idx, _| {
            const note = zoir.error_notes[zoir_note_idx];
            const note_span: Ast.Span = span: {
                if (note.token.unwrap()) |token| {
                    const token_start = tree.tokenStart(token);
                    const start = token_start + note.node_or_offset;
                    const end = token_start + @as(u32, @intCast(tree.tokenSlice(token).len));
                    break :span .{ .start = start, .end = end, .main = start };
                } else {
                    break :span tree.nodeToSpan(@fromBackingInt(@intCast(note.node_or_offset)));
                }
            };
            const note_loc = findLineColumn(source, note_span.main);

            const note_index = @backingInt(try eb.addErrorMessage(.{
                .msg = try eb.addString(note.msg.get(&zoir)),
                .src_loc = try eb.addSourceLocation(.{
                    .src_path = try eb.addString(src_path),
                    .span_start = note_span.start,
                    .span_main = note_span.main,
                    .span_end = note_span.end,
                    .line = @intCast(note_loc.line),
                    .column = @intCast(note_loc.column),
                    .source_line = if (note_loc.eql(err_loc))
                        0
                    else
                        try eb.addString(note_loc.source_line),
                }),
                .notes_len = 0,
            }));
            eb.extra.items[eb_note_idx] = note_index;
        }
    }
}

pub fn printAstErrorsToStderr(gpa: Allocator, io: Io, tree: Ast, path: []const u8, color: Color) !void {
    var wip_errors: ErrorBundle.Wip = try .init(gpa);
    defer wip_errors.deinit();

    try putAstErrorsIntoBundle(gpa, tree, path, &wip_errors);

    var error_bundle = try wip_errors.toOwnedBundle("");
    defer error_bundle.deinit(gpa);
    return error_bundle.renderToStderr(io, .{}, color);
}

pub fn putAstErrorsIntoBundle(
    gpa: Allocator,
    tree: Ast,
    path: []const u8,
    wip_errors: *ErrorBundle.Wip,
) Allocator.Error!void {
    switch (tree.mode) {
        .zig => {
            var gir = try AstGen.generate(gpa, tree);
            defer gir.deinit(gpa);

            try addGirErrorMessages(wip_errors, gir, tree, tree.source, path);
        },
        .zon => {
            var zoir = try ZonGen.generate(gpa, tree, .{});
            defer zoir.deinit(gpa);

            try addZoirErrorMessages(wip_errors, zoir, tree, tree.source, path);
        },
    }
}

pub fn findGigLibDir(gpa: Allocator, io: Io) !Cache.Directory {
    const cwd_path = try std.zig.getResolvedCwd(io, gpa);
    defer gpa.free(cwd_path);
    const self_exe_path = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(self_exe_path);

    return findGigLibDirFromSelfExe(gpa, io, cwd_path, self_exe_path);
}

pub fn findGigLibDirFromSelfExe(
    allocator: Allocator,
    io: Io,
    cwd_path: []const u8,
    self_exe_path: []const u8,
) error{ OutOfMemory, FileNotFound }!Cache.Directory {
    const cwd = Dir.cwd();
    var cur_path: []const u8 = self_exe_path;
    while (Dir.path.dirname(cur_path)) |dirname| : (cur_path = dirname) {
        var base_dir = cwd.openDir(io, dirname, .{}) catch continue;
        defer base_dir.close(io);

        const sub_directory = testGigInstallPrefix(io, base_dir) orelse continue;
        const p = try Dir.path.join(allocator, &.{ dirname, sub_directory.path.? });
        defer allocator.free(p);

        const resolved = try std.zig.resolvePath(allocator, cwd_path, &.{p});
        return .{
            .handle = sub_directory.handle,
            .path = if (resolved.len == 0) null else resolved,
        };
    }
    return error.FileNotFound;
}

fn testGigInstallPrefix(io: Io, base_dir: Dir) ?Cache.Directory {
    const test_index_file = "std" ++ Dir.path.sep_str ++ "std.gig";

    gig_dir: {
        // Try lib/gig/std/std.gig
        const lib_gig = "lib" ++ Dir.path.sep_str ++ "gig";
        var test_gig_dir = base_dir.openDir(io, lib_gig, .{}) catch break :gig_dir;
        const file = test_gig_dir.openFile(io, test_index_file, .{}) catch {
            test_gig_dir.close(io);
            break :gig_dir;
        };
        file.close(io);
        return .{ .handle = test_gig_dir, .path = lib_gig };
    }

    // Try lib/std/std.gig
    var test_gig_dir = base_dir.openDir(io, "lib", .{}) catch return null;
    const file = test_gig_dir.openFile(io, test_index_file, .{}) catch {
        test_gig_dir.close(io);
        return null;
    };
    file.close(io);
    return .{ .handle = test_gig_dir, .path = "lib" };
}

pub fn resolveGlobalCacheDir(arena: Allocator, environ_map: *const std.process.Environ.Map) ![]const u8 {
    if (environ_map.get("GIG_GLOBAL_CACHE_DIR")) |value| return value;

    const app_name = "gig";
    switch (builtin.os.tag) {
        .wasi => @compileError("on WASI the global cache dir must be resolved with preopens"),
        .windows => {
            const local_app_data_dir = environ_map.get("LOCALAPPDATA") orelse
                return error.AppDataDirUnavailable;
            return Dir.path.join(arena, &.{ local_app_data_dir, app_name });
        },
        else => {
            if (environ_map.get("XDG_CACHE_HOME")) |cache_root| {
                if (cache_root.len > 0) {
                    return Dir.path.join(arena, &.{ cache_root, app_name });
                }
            }
            if (environ_map.get("HOME")) |home| {
                if (home.len > 0) {
                    return Dir.path.join(arena, &.{ home, ".cache", app_name });
                }
            }
            return error.AppDataDirUnavailable;
        },
    }
}

pub fn resolveSuitableLocalCacheDir(arena: Allocator, io: Io, cwd: []const u8) Allocator.Error!?[]u8 {
    var cur_dir = cwd;
    while (true) {
        const joined = try Dir.path.join(arena, &.{ cur_dir, build_gig_basename });
        if (Dir.cwd().access(io, joined, .{})) |_| {
            return try Dir.path.join(arena, &.{ cur_dir, default_local_gig_cache_basename });
        } else |_| {}
        cur_dir = Dir.path.dirname(cur_dir) orelse return null;
    }
}

pub fn initDirectories(arena: Allocator, io: Io, options: std.zig.Directories.InitOptions) std.zig.Directories {
    const fatal = std.process.fatal;
    const wasi = builtin.target.os.tag == .wasi;
    const cwd = options.cwd;

    const gig_lib: Cache.Directory = d: {
        if (options.override_zig_lib) |path| break :d std.zig.Directories.openUnresolved(arena, io, cwd, path, .@"zig lib");
        if (options.environ_map.get("GIG_LIB_DIR")) |path| break :d std.zig.Directories.openUnresolved(arena, io, cwd, path, .@"zig lib");
        if (wasi) break :d std.zig.Directories.init(arena, io, options).zig_lib;
        break :d findGigLibDirFromSelfExe(arena, io, cwd, options.self_exe_path) catch |err| {
            fatal("unable to find gig lib directory (lib/std/std.gig) from executable path {q}: {t}", .{
                options.self_exe_path, err,
            });
        };
    };
    const build_root: Cache.Directory = if (options.build_root) |s|
        std.zig.Directories.openUnresolved(arena, io, cwd, s, .@"build root")
    else
        .cwd();

    const global_cache: Cache.Directory = d: {
        if (options.override_global_cache) |path| break :d std.zig.Directories.openUnresolved(arena, io, cwd, path, .@"global cache");
        if (wasi) break :d std.zig.Directories.init(arena, io, options).global_cache;
        const path = resolveGlobalCacheDir(arena, options.environ_map) catch |err| {
            fatal("unable to resolve gig cache directory: {t}", .{err});
        };
        break :d std.zig.Directories.openUnresolved(arena, io, cwd, path, .@"global cache");
    };

    const local_cache: Cache.Directory = switch (options.local_cache_strat) {
        .override => |path| std.zig.Directories.openUnresolved(arena, io, cwd, path, .@"local cache"),
        .search => d: {
            const maybe_path = resolveSuitableLocalCacheDir(arena, io, cwd) catch |err|
                fatal("unable to resolve gig local cache directory: {t}", .{err});
            const path = maybe_path orelse break :d global_cache;
            break :d std.zig.Directories.openUnresolved(arena, io, cwd, path, .@"local cache");
        },
        .global => global_cache,
    };

    if (mem.eql(u8, gig_lib.path orelse "", global_cache.path orelse "")) {
        fatal("gig lib directory '{f}' cannot be equal to global cache directory '{f}'", .{ gig_lib, global_cache });
    }
    if (mem.eql(u8, gig_lib.path orelse "", local_cache.path orelse "")) {
        fatal("gig lib directory '{f}' cannot be equal to local cache directory '{f}'", .{ gig_lib, local_cache });
    }

    return .{
        .cwd = cwd,
        .zig_lib = gig_lib,
        .global_cache = global_cache,
        .local_cache = local_cache,
        .build_root = build_root,
    };
}

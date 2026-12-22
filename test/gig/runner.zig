//! Gig compiler end-to-end test runner (`zig build test-gig`).
//!
//! Discovers and runs tests under `test/gig/`:
//! - `behavior/*.gig`, `regions/*.gig`, `concurrency/*.gig`, `tailcalls/*.gig`:
//!     Compiles with `gig build-exe`, executes the binary, checks exit code 0
//!     and any `// EXPECT-STDOUT: <substring>` lines. `// ALSO: release` repeats
//!     these checks in ReleaseSafe, ReleaseFast and ReleaseSmall.
//! - `compile_errors/*.gig`:
//!     Runs `gig build-exe -fno-emit-bin` (or `gig ast-check` if `// MODE: ast-check`),
//!     requires a normal rejection and an error diagnostic matching every `// EXPECT-ERROR: <substring>`
//!     and, for every `// EXPECT-ERROR-ANY: <a> | <b> | ...` line, at least one of its alternatives
//!     (for a hole that has more than one natural diagnostic).
//! - `memory_safety/*.gig`:
//!     Requires exactly one outcome: `// EXPECT-ERROR: <diagnostic substring>`, `// EXPECT-PANIC: <message>`
//!     (exit 1), or `// EXPECT-STDOUT: <completion line>` (exit 0). The runtime messages must match
//!     exactly. `MEMORY-UNSAFE` and any `// UNSAFE-MARKER: <substring>` always fail a run.
//!     `// FLAGS: ...` adds build flags (e.g. `-OReleaseFast`).
//! - `fmt/*.gig`:
//!     Runs `gig fmt --stdin` twice and asserts idempotency (and optional `// EXPECT-FMT`).
//! - `zero_zig_compat/*`:
//!     Tests both `.zig` extension rejection (`*.zig.in` fixtures are written out as `.zig`
//!     files at run time) and legacy Zig syntax rejection.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;

/// Fixtures that must be fed to the compiler as `.zig` files are stored as `<name>.zig.in`
/// and materialized under their real `.zig` name in the temp dir at run time, so that no
/// Zig-language source file is checked in under `test/gig/`.
const zig_fixture_suffix = ".zig.in";

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) {
        std.process.fatal("usage: gig-test-runner <gig-exe> <lib-dir> <test-dir> [--filter <pat>]...", .{});
    }

    const gig_exe = args[1];
    const lib_dir = args[2];
    const test_dir_path = args[3];

    var filters: std.ArrayList([]const u8) = .empty;
    var jobs_override: ?usize = null;
    var i: usize = 4;
    while (i < args.len) : (i += 1) {
        if (mem.eql(u8, args[i], "--filter") and i + 1 < args.len) {
            i += 1;
            try filters.append(arena, args[i]);
        } else if ((mem.eql(u8, args[i], "--jobs") or mem.eql(u8, args[i], "-j")) and i + 1 < args.len) {
            i += 1;
            jobs_override = try std.fmt.parseInt(usize, args[i], 10);
        }
    }

    var test_dir = try Io.Dir.cwd().openDir(io, test_dir_path, .{ .iterate = true });
    defer test_dir.close(io);

    var walker = try test_dir.walk(gpa);
    defer walker.deinit();

    var test_paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (mem.eql(u8, entry.basename, "runner.zig")) continue;
        if (!mem.endsWith(u8, entry.basename, ".gig") and !mem.endsWith(u8, entry.basename, zig_fixture_suffix)) continue;
        if (filters.items.len > 0) {
            var matched = false;
            for (filters.items) |f| {
                if (mem.indexOf(u8, entry.path, f) != null) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
        }
        try test_paths.append(arena, try arena.dupe(u8, entry.path));
    }

    mem.sort([]const u8, test_paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    // Temporary directory for compiled executables and per-worker caches.
    const tmp_dir_path = ".zig-cache/gig-test-tmp";
    try Io.Dir.cwd().createDirPath(io, tmp_dir_path);

    const cpu_count = std.Thread.getCpuCount() catch 8;
    const desired_jobs = jobs_override orelse cpu_count;
    const worker_count = @min(test_paths.items.len, @max(@as(usize, 1), desired_jobs));

    var worker_caches = try arena.alloc([]const u8, @max(@as(usize, 1), worker_count));
    for (0..worker_caches.len) |w| {
        const w_cache = try std.fmt.allocPrint(arena, "{s}/worker-cache-{d}", .{ tmp_dir_path, w });
        try Io.Dir.cwd().createDirPath(io, w_cache);
        worker_caches[w] = w_cache;
    }

    var shared: SharedQueue = .{
        .io = io,
        .gig_exe = gig_exe,
        .lib_dir = lib_dir,
        .test_dir_path = test_dir_path,
        .tmp_dir_path = tmp_dir_path,
        .test_paths = test_paths.items,
        .next_idx = .init(0),
        .passed = .init(0),
        .failed = .init(0),
    };

    if (worker_count <= 1) {
        if (worker_count == 1) workerMain(&shared, worker_caches[0]);
    } else {
        const threads = try arena.alloc(std.Thread, worker_count - 1);
        for (0..worker_count - 1) |w| {
            threads[w] = try std.Thread.spawn(.{}, workerMain, .{ &shared, worker_caches[w + 1] });
        }
        workerMain(&shared, worker_caches[0]);
        for (threads) |t| t.join();
    }

    const passed = shared.passed.load(.monotonic);
    const failed = shared.failed.load(.monotonic);
    std.debug.print("\nGig test summary: {d} passed, {d} failed ({d} total)\n", .{
        passed, failed, passed + failed,
    });
    if (failed > 0) std.process.exit(1);
}

const SharedQueue = struct {
    io: Io,
    gig_exe: []const u8,
    lib_dir: []const u8,
    test_dir_path: []const u8,
    tmp_dir_path: []const u8,
    test_paths: []const []const u8,
    next_idx: std.atomic.Value(usize),
    passed: std.atomic.Value(usize),
    failed: std.atomic.Value(usize),
};

fn workerMain(shared: *SharedQueue, worker_cache_dir: []const u8) void {
    var worker_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer worker_arena.deinit();

    while (true) {
        const idx = shared.next_idx.fetchAdd(1, .monotonic);
        if (idx >= shared.test_paths.len) break;
        _ = worker_arena.reset(.retain_capacity);
        const arena = worker_arena.allocator();
        const rel_path = shared.test_paths[idx];

        const ok = runSingleTest(
            arena,
            shared.io,
            shared.gig_exe,
            shared.lib_dir,
            shared.test_dir_path,
            shared.tmp_dir_path,
            worker_cache_dir,
            rel_path,
        ) catch |err| blk: {
            std.debug.print("FAIL [runner] {s}: unexpected runner error: {s}\n", .{ rel_path, @errorName(err) });
            break :blk false;
        };

        if (ok) {
            _ = shared.passed.fetchAdd(1, .monotonic);
        } else {
            _ = shared.failed.fetchAdd(1, .monotonic);
        }
    }
}

fn runSingleTest(
    arena: mem.Allocator,
    io: Io,
    gig_exe: []const u8,
    lib_dir: []const u8,
    test_dir_path: []const u8,
    tmp_dir_path: []const u8,
    worker_cache_dir: []const u8,
    rel_path: []const u8,
) !bool {
    const full_path = try std.fs.path.join(arena, &.{ test_dir_path, rel_path });
    const source = try Io.Dir.cwd().readFileAlloc(io, full_path, arena, .limited(4 * 1024 * 1024));

    return if (mem.startsWith(u8, rel_path, "compile_errors/") or mem.startsWith(u8, rel_path, "zero_zig_compat/"))
        try runCompileErrorTest(arena, io, gig_exe, lib_dir, worker_cache_dir, rel_path, full_path, source)
    else if (mem.startsWith(u8, rel_path, "fmt/"))
        try runFmtTest(arena, io, gig_exe, rel_path, full_path, source)
    else if (mem.startsWith(u8, rel_path, "memory_safety/"))
        try runMemorySafetyTest(arena, io, gig_exe, lib_dir, tmp_dir_path, worker_cache_dir, rel_path, full_path, source)
    else
        try runBehaviorTest(arena, io, gig_exe, lib_dir, tmp_dir_path, worker_cache_dir, rel_path, full_path, source);
}

fn runCompileErrorTest(
    arena: mem.Allocator,
    io: Io,
    gig_exe: []const u8,
    lib_dir: []const u8,
    worker_cache_dir: []const u8,
    rel_path: []const u8,
    full_path: []const u8,
    source: []const u8,
) !bool {
    const use_ast_check = mem.indexOf(u8, source, "// MODE: ast-check") != null;
    const is_zig_file = mem.endsWith(u8, rel_path, zig_fixture_suffix);
    var check_path = full_path;
    if (is_zig_file) {
        const tmp_dir_path = ".zig-cache/gig-test-tmp";
        const sanitized = try arena.dupe(u8, rel_path[0 .. rel_path.len - ".in".len]);
        mem.replaceScalar(u8, sanitized, '/', '_');
        check_path = try std.fs.path.join(arena, &.{ tmp_dir_path, sanitized });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = check_path, .data = source });
    } else if (!use_ast_check) {
        // Force full Sema + Gig/Check.zig verification of `bad` and `entry`
        // by appending a tiny comptime/runtime reference harness to a temp copy.
        const tmp_dir_path = ".zig-cache/gig-test-tmp";
        const sanitized = try arena.dupe(u8, rel_path);
        mem.replaceScalar(u8, sanitized, '/', '_');
        check_path = try std.fs.path.join(arena, &.{ tmp_dir_path, sanitized });
        const wrapped = try std.fmt.allocPrint(arena,
            \\{s}
            \\
            \\noinline fn __gig_touch__(p: *raw const anyopaque) void {{
            \\    _ = p;
            \\}}
            \\pub fn main() void {{
            \\    const __Self = @This();
            \\    if (@hasDecl(__Self, "bad")) {{
            \\        unsafe {{ __gig_touch__(@ptrCast(&__Self.bad)); }}
            \\    }}
            \\    if (@hasDecl(__Self, "entry")) {{
            \\        unsafe {{ __gig_touch__(@ptrCast(&__Self.entry)); }}
            \\    }}
            \\}}
            \\
        , .{source});
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = check_path, .data = wrapped });
    }
    var argv_list: std.ArrayList([]const u8) = .empty;
    if (use_ast_check) {
        try argv_list.appendSlice(arena, &.{ gig_exe, "ast-check", check_path });
    } else if (is_zig_file) {
        try argv_list.appendSlice(arena, &.{ gig_exe, "build-obj", "-fno-emit-bin", "--zig-lib-dir", lib_dir, "--cache-dir", worker_cache_dir });
        try appendSourceFlags(arena, &argv_list, source);
        try argv_list.append(arena, check_path);
    } else {
        try argv_list.appendSlice(arena, &.{ gig_exe, "build-exe", "-fno-emit-bin", "--zig-lib-dir", lib_dir, "--cache-dir", worker_cache_dir });
        try appendSourceFlags(arena, &argv_list, source);
        try argv_list.append(arena, check_path);
    }

    const res = try std.process.run(arena, io, .{
        .argv = argv_list.items,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });

    if (!isCompilerRejection(res.term, res.stderr)) {
        std.debug.print("FAIL [compile_error] {s}: expected a compiler rejection, got {any}\n{s}\n", .{ rel_path, res.term, res.stderr });
        return false;
    }

    var has_expectation = false;
    var lines = mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t\r");
        if (mem.cutPrefix(u8, trimmed, "// EXPECT-ERROR:")) |want_raw| {
            has_expectation = true;
            const want = mem.trim(u8, want_raw, " \t");
            if (!hasErrorDiagnostic(res.stderr, want)) {
                std.debug.print("FAIL [compile_error] {s}: no matching error diagnostic:\n  expected: {s}\n  actual stderr:\n{s}\n", .{
                    rel_path, want, res.stderr,
                });
                return false;
            }
        } else if (mem.cutPrefix(u8, trimmed, "// EXPECT-ERROR-ANY:")) |alts_raw| {
            has_expectation = true;
            var found = false;
            var alts = mem.splitSequence(u8, alts_raw, " | ");
            while (alts.next()) |alt_raw| {
                const alt = mem.trim(u8, alt_raw, " \t");
                if (hasErrorDiagnostic(res.stderr, alt)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                std.debug.print("FAIL [compile_error] {s}: stderr contained none of the alternatives:\n  expected one of: {s}\n  actual stderr:\n{s}\n", .{
                    rel_path, mem.trim(u8, alts_raw, " \t"), res.stderr,
                });
                return false;
            }
        }
    }

    if (!has_expectation) {
        std.debug.print("FAIL [compile_error] {s}: missing EXPECT-ERROR or EXPECT-ERROR-ANY\n", .{rel_path});
        return false;
    }
    std.debug.print("PASS [compile_error] {s}\n", .{rel_path});
    return true;
}

fn isCompilerRejection(term: std.process.Child.Term, stderr: []const u8) bool {
    return term == .exited and term.exited == 1 and mem.indexOf(u8, stderr, "air_verify") == null;
}

// A source excerpt, note or file name can contain the expected text too.
// Keep support for expectations that include a line and column.
fn hasErrorDiagnostic(stderr: []const u8, want: []const u8) bool {
    if (want.len == 0) return false;
    var lines = mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        if (mem.startsWith(u8, line, "error: ")) {
            if (mem.indexOf(u8, line, want) != null) return true;
            continue;
        }
        const pos = mem.indexOf(u8, line, ": error: ") orelse continue;
        var location = mem.splitBackwardsScalar(u8, line[0..pos], ':');
        _ = std.fmt.parseInt(u32, location.first(), 10) catch continue;
        _ = std.fmt.parseInt(u32, location.next() orelse continue, 10) catch continue;
        const file = location.rest();
        if (file.len == 0 or std.ascii.isWhitespace(file[0])) continue;
        if (mem.indexOf(u8, line[file.len..], want) != null) return true;
    }
    return false;
}

fn hasWarningDiagnostic(stderr: []const u8, want: []const u8) bool {
    if (want.len == 0) return false;
    var lines = mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        if (mem.startsWith(u8, line, "warning: ")) {
            if (mem.indexOf(u8, line, want) != null) return true;
            continue;
        }
        const pos = mem.indexOf(u8, line, ": warning: ") orelse continue;
        var location = mem.splitBackwardsScalar(u8, line[0..pos], ':');
        _ = std.fmt.parseInt(u32, location.first(), 10) catch continue;
        _ = std.fmt.parseInt(u32, location.next() orelse continue, 10) catch continue;
        const file = location.rest();
        if (file.len == 0 or std.ascii.isWhitespace(file[0])) continue;
        if (mem.indexOf(u8, line[file.len..], want) != null) return true;
    }
    return false;
}

fn appendSourceFlags(arena: mem.Allocator, argv: *std.ArrayList([]const u8), source: []const u8) !void {
    var lines = mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t\r");
        if (mem.cutPrefix(u8, trimmed, "// FLAGS:")) |flags_raw| {
            var flags = mem.tokenizeAny(u8, flags_raw, " \t");
            while (flags.next()) |flag| try argv.append(arena, flag);
        }
    }
}

fn validateBehaviorDirectives(rel_path: []const u8, source: []const u8) bool {
    var lines = mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t\r");
        if (mem.startsWith(u8, trimmed, "// EXPECT-")) {
            if (mem.startsWith(u8, trimmed, "// EXPECT-STDOUT:") or
                mem.startsWith(u8, trimmed, "// EXPECT-WARNING:"))
            {
                continue;
            }
            std.debug.print("FAIL [directive] {s}: unsupported expectation directive: {s}\n", .{ rel_path, trimmed });
            return false;
        }
    }
    return true;
}

test "compile error expectations match diagnostics, including optional locations" {
    const stderr =
        \\wrong.gig:8:20: error: use of moved unique value
        \\    const expected = item;
        \\    // example.gig:1:2: error: expected
        \\wrong.gig:2:4: note: declared here
        \\wrong.gig:3:4: note: error: expected
        \\error: unsupported input
    ;
    try std.testing.expect(hasErrorDiagnostic(stderr, "use of moved unique value"));
    try std.testing.expect(hasErrorDiagnostic(stderr, ":8:20: error: use of moved"));
    try std.testing.expect(hasErrorDiagnostic(stderr, "unsupported input"));
    try std.testing.expect(!hasErrorDiagnostic(stderr, "expected"));
    try std.testing.expect(!hasErrorDiagnostic(stderr, "wrong.gig"));
    try std.testing.expect(!hasErrorDiagnostic(stderr, "declared here"));
    try std.testing.expect(!hasErrorDiagnostic(stderr, ""));
}

const SafetyExpectation = union(enum) {
    rejection: []const u8,
    panic: []const u8,
    success: []const u8,

    fn parse(source: []const u8) ?SafetyExpectation {
        var result: ?SafetyExpectation = null;
        var lines = mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            const trimmed = mem.trim(u8, line, " \t\r");
            const expectation = mem.cutPrefix(u8, trimmed, "// EXPECT-") orelse continue;
            const directive, const value = mem.cutScalar(u8, expectation, ':') orelse return null;
            const text = mem.trim(u8, value, " \t");
            const next: SafetyExpectation = if (mem.eql(u8, directive, "ERROR"))
                .{ .rejection = text }
            else if (mem.eql(u8, directive, "PANIC"))
                .{ .panic = text }
            else if (mem.eql(u8, directive, "STDOUT"))
                .{ .success = text }
            else
                return null;
            if (result != null or text.len == 0) return null;
            result = next;
        }
        return result;
    }

    fn matches(self: SafetyExpectation, term: std.process.Child.Term, stdout: []const u8, stderr: []const u8) bool {
        if (term != .exited) return false;
        switch (self) {
            .rejection => |want| return isCompilerRejection(term, stderr) and hasErrorDiagnostic(stderr, want),
            .panic => |want| {
                const message = mem.cutPrefix(u8, stderr, "panic: ") orelse return false;
                return term.exited == 1 and stdout.len == 0 and mem.eql(u8, mem.trimEnd(u8, message, "\r\n"), want);
            },
            .success => |want| return term.exited == 0 and stderr.len == 0 and mem.eql(u8, mem.trimEnd(u8, stdout, "\r\n"), want),
        }
    }
};

test "safety fixtures must specify one nonempty outcome" {
    const parse = SafetyExpectation.parse;
    try std.testing.expect(parse("// FLAGS: -OReleaseFast") == null);
    try std.testing.expect(parse("// EXPECT-ERROR:  ") == null);
    try std.testing.expect(parse("// EXPECT-PANIC: first\n// EXPECT-STDOUT: second") == null);
    try std.testing.expect(parse("// EXPECT-ERROR: one\n// EXPECT-ERROR: two") == null);
    try std.testing.expect(parse("// EXPECT-PANCI: failed\n// EXPECT-STDOUT: done") == null);
    const expected = parse("// FLAGS: -OReleaseFast\r\n// EXPECT-PANIC: case: detail\r\n").?;
    try std.testing.expectEqualStrings("case: detail", expected.panic);
}

test "only the expected diagnosis, panic or successful completion passes" {
    const ok: std.process.Child.Term = .{ .exited = 0 };
    const failure: std.process.Child.Term = .{ .exited = 1 };
    const signal: std.process.Child.Term = .{ .signal = .ABRT };
    const reject = SafetyExpectation.parse("// EXPECT-ERROR: ownership rule").?;
    const diagnostic = "sample.gig:1:1: error: ownership rule\n";
    try std.testing.expect(reject.matches(failure, "", diagnostic));
    try std.testing.expect(!reject.matches(ok, "", diagnostic));
    try std.testing.expect(!reject.matches(signal, "", diagnostic));
    try std.testing.expect(!reject.matches(failure, "", diagnostic ++ "air_verify\n"));
    try std.testing.expect(!reject.matches(failure, "", "error: missing file"));
    const trap = SafetyExpectation.parse("// EXPECT-PANIC: checked operation").?;
    const message = "panic: checked operation\n";
    try std.testing.expect(trap.matches(failure, "", message));
    try std.testing.expect(!trap.matches(signal, "", message));
    try std.testing.expect(!trap.matches(ok, "", message));
    try std.testing.expect(!trap.matches(failure, "unexpected output", message));
    try std.testing.expect(!trap.matches(failure, "", "panic: unrelated\n"));
    try std.testing.expect(!trap.matches(failure, "", "error: checked operation\n"));
    const run = SafetyExpectation.parse("// EXPECT-STDOUT: done").?;
    try std.testing.expect(run.matches(ok, "done\n", ""));
    try std.testing.expect(!run.matches(ok, "", ""));
    try std.testing.expect(!run.matches(ok, "done\n", message));
    try std.testing.expect(!run.matches(.{ .exited = 2 }, "done\n", ""));
}

/// See the `memory_safety/*.gig` entry at the top of the file.
fn runMemorySafetyTest(
    arena: mem.Allocator,
    io: Io,
    gig_exe: []const u8,
    lib_dir: []const u8,
    tmp_dir_path: []const u8,
    worker_cache_dir: []const u8,
    rel_path: []const u8,
    full_path: []const u8,
    source: []const u8,
) !bool {
    const expected = SafetyExpectation.parse(source) orelse {
        std.debug.print("FAIL [memory_safety] {s}: specify one EXPECT-ERROR, EXPECT-PANIC or EXPECT-STDOUT\n", .{rel_path});
        return false;
    };
    const sanitized = try arena.dupe(u8, rel_path);
    mem.replaceScalar(u8, sanitized, '/', '_');
    const out_bin = try std.fs.path.join(arena, &.{ tmp_dir_path, sanitized });
    const emit_flag = try std.fmt.allocPrint(arena, "-femit-bin={s}", .{out_bin});

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ gig_exe, "build-exe", "--zig-lib-dir", lib_dir, "--cache-dir", worker_cache_dir, emit_flag });
    var markers: std.ArrayList([]const u8) = .empty;
    try markers.append(arena, "MEMORY-UNSAFE");
    var lines = mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t\r");
        if (mem.cutPrefix(u8, trimmed, "// FLAGS:")) |flags_raw| {
            var flags = mem.tokenizeAny(u8, flags_raw, " \t");
            while (flags.next()) |flag| try argv.append(arena, flag);
        } else if (mem.cutPrefix(u8, trimmed, "// UNSAFE-MARKER:")) |marker_raw| {
            const marker = mem.trim(u8, marker_raw, " \t");
            if (marker.len > 0) try markers.append(arena, marker);
        }
    }
    try argv.append(arena, full_path);

    const build_res = try std.process.run(arena, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    // Never execute a fixture that is required to fail compilation.
    if (expected == .rejection) {
        if (!expected.matches(build_res.term, build_res.stdout, build_res.stderr)) {
            std.debug.print("FAIL [memory_safety] {s}: expected compiler error '{s}', got {any}\n{s}\n", .{
                rel_path, expected.rejection, build_res.term, build_res.stderr,
            });
            return false;
        }
        std.debug.print("PASS [memory_safety] {s} (rejection: {s})\n", .{ rel_path, expected.rejection });
        return true;
    }
    if (!termIsZero(build_res.term) or mem.indexOf(u8, build_res.stderr, "air_verify") != null) {
        std.debug.print("FAIL [memory_safety] {s}: expected a clean build, got {any}\n{s}\n", .{
            rel_path, build_res.term, build_res.stderr,
        });
        return false;
    }

    const exec_res = try std.process.run(arena, io, .{
        .argv = &.{out_bin},
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    for (markers.items) |marker| {
        if (mem.indexOf(u8, exec_res.stdout, marker) != null or mem.indexOf(u8, exec_res.stderr, marker) != null) {
            std.debug.print("FAIL [memory_safety] {s}: the program reported \"{s}\"\nstdout:\n{s}\nstderr:\n{s}\n", .{
                rel_path, marker, exec_res.stdout, exec_res.stderr,
            });
            return false;
        }
    }
    const message = if (expected == .panic) expected.panic else expected.success;
    if (!expected.matches(exec_res.term, exec_res.stdout, exec_res.stderr)) {
        std.debug.print("FAIL [memory_safety] {s}: expected {s} '{s}', got {any}\nstdout:\n{s}\nstderr:\n{s}\n", .{
            rel_path, @tagName(expected), message, exec_res.term, exec_res.stdout, exec_res.stderr,
        });
        return false;
    }
    std.debug.print("PASS [memory_safety] {s} ({s}: {s})\n", .{ rel_path, @tagName(expected), message });
    return true;
}

fn runFmtTest(
    arena: mem.Allocator,
    io: Io,
    gig_exe: []const u8,
    rel_path: []const u8,
    full_path: []const u8,
    source: []const u8,
) !bool {
    _ = full_path;
    const pass1 = try runWithStdin(arena, io, &.{ gig_exe, "fmt", "--stdin" }, source);
    if (!termIsZero(pass1.term)) {
        std.debug.print("FAIL [fmt] {s}: fmt pass 1 failed:\n{s}\n", .{ rel_path, pass1.stderr });
        return false;
    }
    const pass2 = try runWithStdin(arena, io, &.{ gig_exe, "fmt", "--stdin" }, pass1.stdout);
    if (!termIsZero(pass2.term)) {
        std.debug.print("FAIL [fmt] {s}: fmt pass 2 failed:\n{s}\n", .{ rel_path, pass2.stderr });
        return false;
    }
    if (!mem.eql(u8, pass1.stdout, pass2.stdout)) {
        std.debug.print("FAIL [fmt] {s}: gig fmt is not idempotent!\n--- pass 1 ---\n{s}\n--- pass 2 ---\n{s}\n", .{
            rel_path, pass1.stdout, pass2.stdout,
        });
        return false;
    }

    // Also verify formatted output passes ast-check.
    const ast_res = try runWithStdin(arena, io, &.{ gig_exe, "ast-check" }, pass1.stdout);
    if (!termIsZero(ast_res.term)) {
        std.debug.print("FAIL [fmt] {s}: formatted output failed ast-check:\n{s}\n", .{ rel_path, ast_res.stderr });
        return false;
    }

    std.debug.print("PASS [fmt] {s}\n", .{rel_path});
    return true;
}

fn runBehaviorTest(
    arena: mem.Allocator,
    io: Io,
    gig_exe: []const u8,
    lib_dir: []const u8,
    tmp_dir_path: []const u8,
    worker_cache_dir: []const u8,
    rel_path: []const u8,
    full_path: []const u8,
    source: []const u8,
) !bool {
    if (!validateBehaviorDirectives(rel_path, source)) return false;

    const allow_warnings = mem.indexOf(u8, source, "// ALLOW-WARNINGS") != null or
        mem.indexOf(u8, source, "// EXPECT-WARNING:") != null;

    const is_ast_only = mem.indexOf(u8, source, "// MODE: ast-check") != null;
    if (is_ast_only) {
        const res = try std.process.run(arena, io, .{
            .argv = &.{ gig_exe, "ast-check", full_path },
            .stdout_limit = .limited(1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        });
        if (!termIsZero(res.term)) {
            std.debug.print("FAIL [ast-check] {s}:\n{s}\n", .{ rel_path, res.stderr });
            return false;
        }
        std.debug.print("PASS [ast-check] {s}\n", .{rel_path});
        return true;
    }

    const is_obj_only = mem.indexOf(u8, source, "// MODE: build-obj") != null;
    if (is_obj_only) {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ gig_exe, "build-obj", "-fno-emit-bin", "--zig-lib-dir", lib_dir, "--cache-dir", worker_cache_dir });
        if (!allow_warnings) try argv.append(arena, "-Werror");
        try appendSourceFlags(arena, &argv, source);
        try argv.append(arena, full_path);
        const res = try std.process.run(arena, io, .{
            .argv = argv.items,
            .stdout_limit = .limited(1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        });
        if (!termIsZero(res.term)) {
            std.debug.print("FAIL [build-obj] {s}:\n{s}\n", .{ rel_path, res.stderr });
            return false;
        }
        std.debug.print("PASS [build-obj] {s}\n", .{rel_path});
        return true;
    }

    const sanitized_cache = try arena.dupe(u8, rel_path);
    mem.replaceScalar(u8, sanitized_cache, '/', '_');

    // `// MODE: test-std <filter>`: runs the `test` blocks that live in the library itself, i.e. `gig test
    // --test-filter <filter> lib/std/std.gig`. The file only names the modules whose tests it stands for.
    if (mem.indexOf(u8, source, "// MODE: test-std ")) |at| {
        const rest = source[at + "// MODE: test-std ".len ..];
        const filter = mem.trim(u8, rest[0 .. mem.indexOfScalar(u8, rest, '\n') orelse rest.len], " \t\r");
        const std_root = try std.fmt.allocPrint(arena, "{s}/std/std.gig", .{lib_dir});
        const test_cache = try std.fmt.allocPrint(arena, "{s}/test-cache-{s}", .{ tmp_dir_path, sanitized_cache });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ gig_exe, "test", "--test-filter", filter, "--zig-lib-dir", lib_dir, "--cache-dir", test_cache });
        if (!allow_warnings) try argv.append(arena, "-Werror");
        try appendSourceFlags(arena, &argv, source);
        try argv.append(arena, std_root);
        const res = try std.process.run(arena, io, .{
            .argv = argv.items,
            .stdout_limit = .limited(1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        });
        if (!termIsZero(res.term)) {
            std.debug.print("FAIL [test-std] {s}: `gig test --test-filter {s}` failed:\n{s}{s}\n", .{ rel_path, filter, res.stdout, res.stderr });
            return false;
        }
        std.debug.print("PASS [test-std] {s}\n", .{rel_path});
        return true;
    }

    // `// MODE: test`: the file's `test` blocks are run by `gig test` and must all pass;
    // `// MODE: test-fail` expects `gig test` to report a failure (a guard for the test runner itself).
    const wants_test_pass = mem.indexOf(u8, source, "// MODE: test\n") != null;
    const wants_test_fail = mem.indexOf(u8, source, "// MODE: test-fail") != null;
    if (wants_test_pass or wants_test_fail) {
        const test_cache = try std.fmt.allocPrint(arena, "{s}/test-cache-{s}", .{ tmp_dir_path, sanitized_cache });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ gig_exe, "test", "--zig-lib-dir", lib_dir, "--cache-dir", test_cache });
        if (!allow_warnings) try argv.append(arena, "-Werror");
        try appendSourceFlags(arena, &argv, source);
        try argv.append(arena, full_path);
        const res = try std.process.run(arena, io, .{
            .argv = argv.items,
            .stdout_limit = .limited(1024 * 1024),
            .stderr_limit = .limited(1024 * 1024),
        });
        const passed = termIsZero(res.term);
        if (passed != wants_test_pass) {
            std.debug.print("FAIL [test] {s}: `gig test` {s}:\n{s}{s}\n", .{
                rel_path, if (passed) "passed but a failure was expected" else "failed", res.stdout, res.stderr,
            });
            return false;
        }
        std.debug.print("PASS [test] {s}\n", .{rel_path});
        return true;
    }

    const modes = [_][]const u8{ "-ODebug", "-OReleaseSafe", "-OReleaseFast", "-OReleaseSmall" };
    const all_modes = mem.indexOf(u8, source, "// ALSO: release") != null;
    for (modes[0..if (all_modes) modes.len else 1]) |mode| {
        if (!try runNativePass(arena, io, gig_exe, lib_dir, tmp_dir_path, worker_cache_dir, rel_path, full_path, source, mode, allow_warnings)) {
            std.debug.print("  native mode: {s}\n", .{mode});
            return false;
        }
    }
    if (mem.indexOf(u8, source, "// ALSO: c-backend") != null) {
        if (!try runCBackendPass(arena, io, gig_exe, lib_dir, tmp_dir_path, worker_cache_dir, rel_path, full_path, source, allow_warnings)) return false;
    }

    std.debug.print("PASS [behavior] {s}{s}\n", .{ rel_path, if (all_modes) " (all native modes)" else "" });
    return true;
}

fn runNativePass(
    arena: mem.Allocator,
    io: Io,
    gig_exe: []const u8,
    lib_dir: []const u8,
    tmp_dir_path: []const u8,
    worker_cache_dir: []const u8,
    rel_path: []const u8,
    full_path: []const u8,
    source: []const u8,
    mode: []const u8,
    allow_warnings: bool,
) !bool {
    const sanitized = try arena.dupe(u8, rel_path);
    mem.replaceScalar(u8, sanitized, '/', '_');
    const out_bin = try std.fs.path.join(arena, &.{ tmp_dir_path, sanitized });
    const emit_flag = try std.fmt.allocPrint(arena, "-femit-bin={s}", .{out_bin});

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ gig_exe, "build-exe", mode, "--zig-lib-dir", lib_dir, "--cache-dir", worker_cache_dir, emit_flag });
    if (!allow_warnings) try argv.append(arena, "-Werror");
    try appendSourceFlags(arena, &argv, source);
    try argv.append(arena, full_path);

    const build_res = try std.process.run(arena, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    if (!termIsZero(build_res.term)) {
        std.debug.print("FAIL [build] {s}:\n{s}\n", .{ rel_path, build_res.stderr });
        return false;
    }
    // The AIR verifier reports its findings without failing the compilation: a program that makes it
    // complain was lowered to malformed AIR, which a test must never let slide.
    if (mem.indexOf(u8, build_res.stderr, "air_verify") != null) {
        std.debug.print("FAIL [build] {s}: the AIR verifier reported errors:\n{s}\n", .{ rel_path, build_res.stderr });
        return false;
    }

    const exec_res = try std.process.run(arena, io, .{
        .argv = &.{out_bin},
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    if (!termIsZero(exec_res.term)) {
        std.debug.print("FAIL [run] {s}: exited with {any}\nstdout:\n{s}\nstderr:\n{s}\n", .{
            rel_path, exec_res.term, exec_res.stdout, exec_res.stderr,
        });
        return false;
    }

    var lines = mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t\r");
        if (mem.cutPrefix(u8, trimmed, "// EXPECT-STDOUT:")) |want_raw| {
            const want = mem.trim(u8, want_raw, " \t");
            if (mem.indexOf(u8, exec_res.stdout, want) == null) {
                std.debug.print("FAIL [stdout] {s}:\n  expected: {s}\n  actual:\n{s}\n", .{
                    rel_path, want, exec_res.stdout,
                });
                return false;
            }
        } else if (mem.cutPrefix(u8, trimmed, "// EXPECT-WARNING:")) |want_raw| {
            const want = mem.trim(u8, want_raw, " \t");
            if (!hasWarningDiagnostic(build_res.stderr, want)) {
                std.debug.print("FAIL [warning] {s}:\n  expected warning: {s}\n  actual stderr:\n{s}\n", .{
                    rel_path, want, build_res.stderr,
                });
                return false;
            }
        }
    }

    return true;
}

/// Builds the program again through the C backend (`-ofmt=c`), compiles the C with the system C compiler
/// and runs it: it must print the same lines as the native build. Skipped (not failed) without a `cc`.
fn runCBackendPass(
    arena: mem.Allocator,
    io: Io,
    gig_exe: []const u8,
    lib_dir: []const u8,
    tmp_dir_path: []const u8,
    worker_cache_dir: []const u8,
    rel_path: []const u8,
    full_path: []const u8,
    source: []const u8,
    allow_warnings: bool,
) !bool {
    _ = std.process.run(arena, io, .{
        .argv = &.{ "cc", "-v" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch {
        std.debug.print("SKIP [c-backend] {s}: no C compiler (`cc`) available\n", .{rel_path});
        return true;
    };

    const sanitized = try arena.dupe(u8, rel_path);
    mem.replaceScalar(u8, sanitized, '/', '_');
    const c_path = try std.fmt.allocPrint(arena, "{s}/{s}.c", .{ tmp_dir_path, sanitized });
    const bin_path = try std.fmt.allocPrint(arena, "{s}/{s}.cbin", .{ tmp_dir_path, sanitized });
    const emit_flag = try std.fmt.allocPrint(arena, "-femit-bin={s}", .{c_path});

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ gig_exe, "build-exe", "-lc", "-ofmt=c", "--zig-lib-dir", lib_dir, "--cache-dir", worker_cache_dir, emit_flag });
    if (!allow_warnings) try argv.append(arena, "-Werror");
    try appendSourceFlags(arena, &argv, source);
    try argv.append(arena, full_path);

    const gen = try std.process.run(arena, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    if (!termIsZero(gen.term)) {
        std.debug.print("FAIL [c-backend] {s}: generating C failed:\n{s}\n", .{ rel_path, gen.stderr });
        return false;
    }
    if (mem.indexOf(u8, gen.stderr, "air_verify") != null) {
        std.debug.print("FAIL [c-backend] {s}: the AIR verifier reported errors:\n{s}\n", .{ rel_path, gen.stderr });
        return false;
    }
    const include_flag = try std.fmt.allocPrint(arena, "-I{s}", .{lib_dir});
    const cc = std.process.run(arena, io, .{
        .argv = &.{ "cc", "-w", "-O2", include_flag, "-pthread", "-fno-strict-aliasing", "-o", bin_path, c_path },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    }) catch {
        std.debug.print("SKIP [c-backend] {s}: no C compiler (`cc`) available\n", .{rel_path});
        return true;
    };
    if (!termIsZero(cc.term)) {
        std.debug.print("FAIL [c-backend] {s}: the generated C does not compile:\n{s}\n", .{ rel_path, cc.stderr });
        return false;
    }
    const exec = try std.process.run(arena, io, .{
        .argv = &.{bin_path},
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    if (!termIsZero(exec.term)) {
        std.debug.print("FAIL [c-backend] {s}: exited with {any}\nstdout:\n{s}\nstderr:\n{s}\n", .{
            rel_path, exec.term, exec.stdout, exec.stderr,
        });
        return false;
    }
    var lines = mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t\r");
        if (mem.cutPrefix(u8, trimmed, "// EXPECT-STDOUT:")) |want_raw| {
            const want = mem.trim(u8, want_raw, " \t");
            if (mem.indexOf(u8, exec.stdout, want) == null) {
                std.debug.print("FAIL [c-backend] {s}:\n  expected: {s}\n  actual:\n{s}\n", .{ rel_path, want, exec.stdout });
                return false;
            }
        }
    }
    return true;
}

const RunResult = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,
};

fn runWithStdin(arena: mem.Allocator, io: Io, argv: []const []const u8, stdin_data: []const u8) !RunResult {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    if (child.stdin) |stdin_file| {
        try stdin_file.writeStreamingAll(io, stdin_data);
        stdin_file.close(io);
        child.stdin = null;
    }
    var mr_buf: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(arena, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();

    const out = try mr.reader(0).allocRemaining(arena, .limited(1024 * 1024));
    const err = try mr.reader(1).allocRemaining(arena, .limited(1024 * 1024));
    const term = try child.wait(io);
    return .{ .term = term, .stdout = out, .stderr = err };
}

fn termIsZero(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

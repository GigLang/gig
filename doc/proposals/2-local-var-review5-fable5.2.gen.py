#!/usr/bin/env python3
# Random Gig programs with owned local variables (`var`), for the fifth review of proposal 2.
#
# Each program has one function `scenario` with the variables x, y (unique Buf), p (Pair), o (?unique Buf),
# u (a union), e (an error union) and q (a nested struct). The body is a random sequence of assignments,
# moves, conditional moves, loops with labelled `break` and `continue`, `switch`, `try`, moves inside the
# right-hand side, and inner variables. The generator tracks for every place whether it holds a value
# (I), was moved (M) or was moved on some paths (?), and writes only statements that the rules of the
# checker allow in that state. So the compiler is expected to accept every program.
#
# `main` runs `scenario` with 48 seeds. A log counts every Buf that is created and destroyed. The
# program prints "ok" when every Buf was destroyed exactly once, and one "BAD" line per seed otherwise.
#
# Usage:  gen.py OUT_DIR FIRST_SEED END_SEED [--error-cast]
#   --error-cast  assigns `bumpF(...)` (an inferred error set) to `e` (`anyerror!unique Buf`). This
#                 needs the fix for finding F2: without it the compiler rejects the assignment in a loop.
#
# Run each program with:  gig build-exe -femit-bin=<exe> <file> && <exe>
import random, sys, os

PRE = r'''const std = @import("std");
const Log = struct { alive: [4096]bool, next: u32, double: u32 };
const LogRef = struct {
    p: *raw Log,
    pub fn create(self: LogRef) u32 {
        unsafe {
            const id = self.p.next;
            self.p.next += 1;
            self.p.alive[id] = true;
            return id;
        }
    }
    pub fn destroy(self: LogRef, id: u32) void {
        unsafe {
            if (!self.p.alive[id]) { self.p.double += 1; } else { self.p.alive[id] = false; }
        }
    }
};
const Buf = struct {
    id: u32,
    log: LogRef,
    pub fn init(log: LogRef) unique Buf { return .{ .id = log.create(), .log = log }; }
    pub fn deinit(self: unique Buf) void { self.log.destroy(self.id); }
    pub fn get(self: &Buf) u32 { return self.id; }
};
const Pair = struct { a: unique Buf, b: unique Buf };
const Outer = struct { p: Pair, n: u32 };
const UB = union(enum) { one: unique Buf, none: void };
fn mkq(log: LogRef) Outer { return .{ .p = mkp(log), .n = 0 }; }
fn mkp(log: LogRef) Pair { return .{ .a = Buf.init(log), .b = Buf.init(log) }; }
fn consume(b: unique Buf) void { b.deinit(); }
fn consumePair(p: Pair) void { _ = p; }
fn bump(b: unique Buf) unique Buf { const log = b.log; b.deinit(); return Buf.init(log); }
fn bumpF(b: unique Buf, f: bool) !unique Buf { if (f) return error.Boom; return bump(move b); }
fn bumpE(b: unique Buf, f: bool) anyerror!unique Buf { return bumpF(move b, f); }
fn fail(f: bool) !void { if (f) return error.Boom; }
fn sink(v: u32) void { _ = v; }
fn sumPair(p: &Pair) u32 { return p.a.get() +% p.b.get(); }
'''

MAIN = r'''
pub fn main() void {
    var bad: u32 = 0;
    var s: u32 = 0;
    while (s < 48) : (s += 1) {
        var log: Log = .{ .alive = @splat(false), .next = 0, .double = 0 };
        const lp: LogRef = unsafe blk: {
            break :blk .{ .p = @ptrCast(&log) };
        };
        scenario(lp, s) catch {};
        var leaks: u32 = 0;
        var k: usize = 0;
        while (k < log.next) : (k += 1) {
            if (log.alive[k]) leaks += 1;
        }
        if (leaks != 0 or log.double != 0) {
            bad += 1;
            std.debug.print(BAD_FORMAT, .{ s, leaks, log.double, log.next });
        }
    }
    if (bad == 0) std.debug.print("ok\n", .{});
}
'''.replace('BAD_FORMAT', r'"BAD seed={d} leaks={d} double={d} created={d}\n"')

I, M, Q = 'I', 'M', '?'
def join(a, b):
    if a == b: return a
    return Q

class Gen:
    def __init__(self, rnd, error_cast=False):
        self.r = rnd
        self.error_cast = error_cast
        self.lines = []
        self.nloop = 0
        self.nlab = 0
        self.loops = []   # stack of dict(entry=state, breaks=[states], label)
        self.budget = rnd.randint(25, 80)

    def cond(self):
        return "(blk: { seed = seed *% 1103515245 +% 12345; break :blk (seed >> 16) & 1 == 1; })"

    def emit(self, ind, s):
        self.lines.append("    " * ind + s)

    def repair_to(self, st, target, ind):
        # make every place that is I in target be I in st
        if target['x'] == I and st['x'] != I:
            self.emit(ind, "x = Buf.init(lp);"); st['x'] = I
        if target['y'] == I and st['y'] != I:
            self.emit(ind, "y = Buf.init(lp);"); st['y'] = I
        if (target['pa'] == I and st['pa'] != I) or (target['pb'] == I and st['pb'] != I):
            self.emit(ind, "p = mkp(lp);"); st['pa'] = I; st['pb'] = I
        if target['o'] == I and st['o'] != I:
            self.emit(ind, "o = Buf.init(lp);"); st['o'] = I
        if target['u'] == I and st['u'] != I:
            self.emit(ind, "u = .{ .one = Buf.init(lp) };"); st['u'] = I
        if target['e'] == I and st['e'] != I:
            self.emit(ind, "e = Buf.init(lp);"); st['e'] = I
        if (target['qa'] == I and st['qa'] != I) or (target['qb'] == I and st['qb'] != I):
            self.emit(ind, "q = mkq(lp);"); st['qa'] = I; st['qb'] = I

    def stmt(self, st, ind, depth):
        r = self.r
        self.budget -= 1
        choices = ['assign', 'assign', 'move', 'cmove', 'use', 'if', 'ifelse', 'while', 'swap', 'bump', 'bumpf',
                   'try', 'block', 'optnull', 'optcap', 'optcapmove', 'pairwhole', 'defer', 'copyfield',
                   'rhs_if', 'rhs_catch', 'rhs_block', 'inner_var', 'switch', 'u_assign', 'u_take', 'u_peek',
                   'e_assign', 'e_take', 'q_ops', 'q_ops', 'while']
        if self.loops:
            choices += ['break', 'continue', 'break', 'continue']
            choices += ['rhs_catch_break', 'rhs_else_break', 'rhs_catch_continue']
        if depth > 3: choices = [c for c in choices if c not in ('if', 'ifelse', 'while', 'block', 'switch')]
        c = r.choice(choices)
        v = r.choice(['x', 'y'])
        r.choice(['pa', 'pb'])  # not used; kept so that a seed gives the program of the reported runs
        fn = {'pa': 'p.a', 'pb': 'p.b'}
        if c == 'assign':
            t = r.choice(['x', 'y', 'p', 'o', 'o'])
            if t == 'p': self.emit(ind, "p = mkp(lp);"); st['pa'] = I; st['pb'] = I
            elif t == 'o': self.emit(ind, "o = Buf.init(lp);"); st['o'] = I
            else: self.emit(ind, f"{t} = Buf.init(lp);"); st[t] = I
        elif c == 'move':
            t = r.choice(['x', 'y', 'pa', 'pb'])
            if st[t] != I: return
            self.emit(ind, f"consume(move {fn.get(t, t)});"); st[t] = M
        elif c == 'cmove':
            t = r.choice(['x', 'y', 'pa', 'pb'])
            if st[t] != I: return
            self.emit(ind, f"if {self.cond()} consume(move {fn.get(t, t)});"); st[t] = Q
        elif c == 'use':
            t = r.choice(['x', 'y', 'pa', 'pb', 'p'])
            if t == 'p':
                if st['pa'] == I and st['pb'] == I: self.emit(ind, "sink(sumPair(&p));")
            elif st[t] == I:
                self.emit(ind, f"sink({fn.get(t, t)}.get());")
        elif c in ('if', 'ifelse'):
            self.emit(ind, f"if {self.cond()} {{")
            a = dict(st); self.block(a, ind + 1, depth + 1, r.randint(1, 4))
            if c == 'ifelse':
                self.emit(ind, "} else {")
                b = dict(st); self.block(b, ind + 1, depth + 1, r.randint(1, 4))
            else:
                b = dict(st)
            self.emit(ind, "}")
            for k in st:
                st[k] = join(a[k], b[k])
        elif c == 'while':
            self.nloop += 1
            n = self.nloop
            # places not I at entry are treated as '?' at the loop head
            for k in st:
                if st[k] != I: st[k] = Q
            entry = dict(st)
            self.emit(ind, f"var it{n}: u32 = 0;")
            self.emit(ind, f"l{n}: while (it{n} < {r.randint(1,3)}) : (it{n} += 1) {{")
            self.loops.append({'entry': entry, 'breaks': [], 'label': f"l{n}"})
            body = dict(st)
            self.emit(ind + 1, f"if (it{n} > 7) break :l{n};")
            self.block(body, ind + 1, depth + 1, r.randint(1, 5))
            self.repair_to(body, entry, ind + 1)
            self.emit(ind, "}")
            ctx = self.loops.pop()
            out = dict(entry)
            for bs in ctx['breaks']:
                for k in out: out[k] = join(out[k], bs[k])
            st.update(out)
        elif c == 'break' and self.loops:
            L = r.choice(self.loops)
            self.emit(ind, f"if {self.cond()} break :{L['label']};")
            L['breaks'].append(dict(st))
        elif c == 'continue' and self.loops:
            L = r.choice(self.loops)
            self.emit(ind, f"if {self.cond()} {{")
            tmp = dict(st)
            self.repair_to(tmp, L['entry'], ind + 1)
            self.emit(ind + 1, f"continue :{L['label']};")
            self.emit(ind, "}")
        elif c == 'swap':
            if st['x'] == I and st['y'] == I:
                self.emit(ind, "x, y = .{ move y, move x };")
        elif c == 'bump':
            if st[v] == I: self.emit(ind, f"{v} = bump(move {v});")
        elif c == 'bumpf':
            if st[v] == I: self.emit(ind, f"{v} = try bumpF(move {v}, {self.cond()});")
        elif c == 'try':
            self.emit(ind, f"try fail({self.cond()});")
        elif c == 'block':
            self.nlab += 1
            self.emit(ind, "{")
            self.block(st, ind + 1, depth + 1, r.randint(1, 4))
            self.emit(ind, "}")
        elif c == 'optnull':
            self.emit(ind, "o = null;"); st['o'] = I
        elif c == 'optcap':
            if st['o'] == I:
                self.emit(ind, "if (o) |*ov| { sink(ov.get()); }")
        elif c == 'optcapmove':
            if st['o'] == I:
                
                if r.random() < 0.5:
                    self.emit(ind, "if (move o) |ov| { consume(move ov); }"); st['o'] = M
                else:
                    self.emit(ind, "if (move o) |ov| { o = bump(move ov); }"); st['o'] = Q
        elif c == 'pairwhole':
            if st['pa'] == I and st['pb'] == I:
                self.emit(ind, "consumePair(move p);"); st['pa'] = M; st['pb'] = M
        elif c == 'defer':
            self.emit(ind, "defer sink(seed);")
        elif c == 'rhs_if':
            if st[v] == I: self.emit(ind, f"{v} = if {self.cond()} bump(move {v}) else Buf.init(lp);")
        elif c == 'rhs_catch':
            if st[v] == I: self.emit(ind, f"{v} = bumpF(move {v}, {self.cond()}) catch Buf.init(lp);")
        elif c == 'rhs_block':
            if st[v] == I: self.emit(ind, f"{v} = blk: {{ consume(move {v}); break :blk Buf.init(lp); }};")
        elif c == 'rhs_catch_break' and self.loops:
            if st[v] == I:
                L = r.choice(self.loops)
                self.emit(ind, f"{v} = bumpF(move {v}, {self.cond()}) catch break :{L['label']};")
                bs = dict(st); bs[v] = M; L['breaks'].append(bs)
        elif c == 'rhs_else_break' and self.loops:
            L = r.choice(self.loops)
            self.emit(ind, f"{v} = if {self.cond()} Buf.init(lp) else break :{L['label']};")
            L['breaks'].append(dict(st)); st[v] = I
        elif c == 'rhs_catch_continue' and self.loops:
            L = r.choice(self.loops)
            if st[v] == I:
                tmp = dict(st); tmp[v] = M
                self.emit(ind, f"{v} = bumpF(move {v}, {self.cond()}) catch {{")
                self.repair_to(tmp, L['entry'], ind + 1)
                self.emit(ind + 1, f"continue :{L['label']};")
                self.emit(ind, "};")
        elif c == 'inner_var':
            self.nlab += 1
            z = f"z{self.nlab}"
            self.emit(ind, "{")
            self.emit(ind + 1, f"var {z}: unique Buf = Buf.init(lp);")
            self.emit(ind + 1, f"{z} = bump(move {z});")
            zs = I
            for _ in range(r.randint(1, 4)):
                k = r.choice(['assign', 'move', 'cmove', 'try', 'use', 'swapx'])
                if k == 'assign': self.emit(ind + 1, f"{z} = Buf.init(lp);"); zs = I
                elif k == 'move' and zs == I: self.emit(ind + 1, f"consume(move {z});"); zs = M
                elif k == 'cmove' and zs == I:
                    self.emit(ind + 1, f"if {self.cond()} consume(move {z});"); zs = Q
                elif k == 'try': self.emit(ind + 1, f"try fail({self.cond()});")
                elif k == 'use' and zs == I: self.emit(ind + 1, f"sink({z}.get());")
                elif k == 'swapx' and zs == I and st['x'] == I:
                    self.emit(ind + 1, f"x, {z} = .{{ move {z}, move x }};")
            self.emit(ind, "}")
        elif c == 'switch':
            self.emit(ind, "switch (blk: { seed = seed *% 1103515245 +% 12345; "
                           "break :blk (seed >> 16) & 3; }) {")
            outs = []
            for arm in ['0', '1', 'else']:
                self.emit(ind + 1, f"{arm} => {{")
                a = dict(st); self.block(a, ind + 2, depth + 1, r.randint(0, 3)); outs.append(a)
                self.emit(ind + 1, "},")
            self.emit(ind, "}")
            for k in st:
                st[k] = outs[0][k]
                for a in outs[1:]: st[k] = join(st[k], a[k])
        elif c == 'u_assign':
            self.emit(ind, r.choice(["u = .{ .one = Buf.init(lp) };", "u = .none;"])); st['u'] = I
        elif c == 'u_take':
            if st['u'] == I:
                self.emit(ind, "switch (move u) { .one => |b| consume(move b), .none => {} }"); st['u'] = M
        elif c == 'u_peek':
            if st['u'] == I:
                self.emit(ind, "switch (u) { .one => |*b| sink(b.get()), .none => {} }")
        elif c == 'e_assign':
            k = r.choice([0, 1, 2])
            if k == 0: self.emit(ind, "e = Buf.init(lp);"); st['e'] = I
            elif k == 1: self.emit(ind, "e = error.Boom;"); st['e'] = I
            elif st['x'] == I:
                callee = "bumpF" if self.error_cast else "bumpE"
                self.emit(ind, f"e = {callee}(move x, {self.cond()});"); st['e'] = I; st['x'] = M
        elif c == 'e_take':
            if st['e'] == I:
                self.emit(ind, "if (move e) |b| { consume(move b); } else |_| {}"); st['e'] = M
        elif c == 'q_ops':
            k = r.choice(['n', 'move', 'whole', 'use'])
            g = r.choice(['qa', 'qb']); gn = {'qa': 'q.p.a', 'qb': 'q.p.b'}
            if k == 'n': self.emit(ind, "q.n += 1;")
            elif k == 'move' and st[g] == I: self.emit(ind, f"consume(move {gn[g]});"); st[g] = M
            elif k == 'whole': self.emit(ind, "q = mkq(lp);"); st['qa'] = I; st['qb'] = I
            elif k == 'use' and st[g] == I: self.emit(ind, f"sink({gn[g]}.get());")
        elif c == 'copyfield':
            if st['pa'] == I and st['pb'] == I:
                self.emit(ind, "p = .{ .a = move p.b, .b = move p.a };")

    def block(self, st, ind, depth, n):
        for _ in range(n):
            if self.budget <= 0: break
            self.stmt(st, ind, depth)

    def program(self):
        st = {'x': I, 'y': I, 'pa': I, 'pb': I, 'o': I, 'u': I, 'e': I, 'qa': I, 'qb': I}
        self.emit(0, "fn scenario(lp: LogRef, seed0: u32) !void {")
        self.emit(1, "var seed: u32 = seed0 *% 2654435761 +% 17;")
        self.emit(1, "seed +%= 1;")
        self.emit(1, "var x: unique Buf = Buf.init(lp);")
        self.emit(1, "var y: unique Buf = Buf.init(lp);")
        self.emit(1, "var p: Pair = mkp(lp);")
        self.emit(1, "var o: ?unique Buf = Buf.init(lp);")
        self.emit(1, "var u: UB = .{ .one = Buf.init(lp) };")
        self.emit(1, "var e: anyerror!unique Buf = Buf.init(lp);")
        self.emit(1, "var q: Outer = mkq(lp);")
        self.emit(1, "u = .none; e = error.Boom; q = mkq(lp); q.n += 1;")
        # make sure every var is assigned at least once (V3)
        self.emit(1, "x = Buf.init(lp); y = Buf.init(lp); p = mkp(lp); o = null; o = Buf.init(lp);")
        while self.budget > 0:
            self.stmt(st, 1, 0)
        self.emit(0, "}")
        return PRE + "\n".join(self.lines) + "\n" + MAIN

if __name__ == '__main__':
    out, lo, hi = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    error_cast = "--error-cast" in sys.argv[4:]
    for seed in range(lo, hi):
        g = Gen(random.Random(seed), error_cast)
        with open(os.path.join(out, f"fz{seed:04d}.gig"), 'w') as fh:
            fh.write(g.program())

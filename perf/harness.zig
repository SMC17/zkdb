//! Measurement binary for perf/gate.py. Inputs are generated from a fixed seed.
//!
//!   harness cases
//!   harness count <case> <iters>    run the join (measured under cachegrind)
//!   harness alloc <case>            allocator calls and bytes for one join
//!   harness time <case> <samples>   per-join latency: p50 p90 p99 (ns)

const std = @import("std");
const zkdb = @import("zkdb");

const Case = struct { name: []const u8, left: usize, right: usize, shuffled: bool = false };
const cases = [_]Case{
    .{ .name = "aj_10x1m", .left = 10, .right = 1_000_000 },
    .{ .name = "aj_10kx1m", .left = 10_000, .right = 1_000_000 },
    .{ .name = "aj_100kx100k", .left = 100_000, .right = 100_000 },
    .{ .name = "aj_unsorted", .left = 100_000, .right = 100_000, .shuffled = true },
};

const Input = struct { sym_l: []u32, ts_l: []i64, sym_r: []u32, ts_r: []i64 };

fn generate(gpa: std.mem.Allocator, case: Case) !Input {
    var prng = std.Random.DefaultPrng.init(20261229);
    const rand = prng.random();
    const in: Input = .{
        .sym_l = try gpa.alloc(u32, case.left),
        .ts_l = try gpa.alloc(i64, case.left),
        .sym_r = try gpa.alloc(u32, case.right),
        .ts_r = try gpa.alloc(i64, case.right),
    };
    var now: i64 = 1000;
    for (in.sym_r, in.ts_r) |*s, *t| {
        now += rand.intRangeAtMost(i64, 1, 19);
        s.* = rand.uintLessThan(u32, 100);
        t.* = now;
    }
    for (in.sym_l, in.ts_l) |*s, *t| {
        s.* = rand.uintLessThan(u32, 100);
        t.* = rand.intRangeAtMost(i64, 0, now);
    }
    if (!case.shuffled) std.mem.sort(i64, in.ts_l, {}, std.sort.asc(i64));
    return in;
}

/// Counts what the join asks its allocator for. Backed by a fixed buffer so
/// that in-place growth behaves the same on every run.
const Counting = struct {
    child: std.mem.Allocator,
    calls: usize = 0,
    bytes: usize = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const s: *Counting = @ptrCast(@alignCast(ctx));
        s.calls += 1;
        s.bytes += len;
        return s.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const s: *Counting = @ptrCast(@alignCast(ctx));
        const ok = s.child.rawResize(m, a, n, ra);
        if (ok and n > m.len) s.bytes += n - m.len;
        return ok;
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const s: *Counting = @ptrCast(@alignCast(ctx));
        const p = s.child.rawRemap(m, a, n, ra);
        if (p != null and n > m.len) s.bytes += n - m.len;
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const s: *Counting = @ptrCast(@alignCast(ctx));
        s.child.rawFree(m, a, ra);
    }
};

fn join(gpa: std.mem.Allocator, in: Input) !void {
    const result = try zkdb.asof.aj(gpa, in.sym_l, in.ts_l, in.sym_r, in.ts_r);
    std.mem.doNotOptimizeAway(result.ptr);
    gpa.free(result);
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_buf: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &stdout.interface;
    defer out.flush() catch {};

    if (args.len >= 2 and std.mem.eql(u8, args[1], "cases")) {
        for (cases) |c| try out.print("{s}\n", .{c.name});
        return;
    }
    if (args.len < 3) return error.Usage;
    const case = for (cases) |c| {
        if (std.mem.eql(u8, c.name, args[2])) break c;
    } else return error.UnknownCase;
    const in = try generate(init.arena.allocator(), case);

    if (std.mem.eql(u8, args[1], "count")) {
        for (0..try std.fmt.parseInt(usize, args[3], 10)) |_| try join(gpa, in);
    } else if (std.mem.eql(u8, args[1], "alloc")) {
        const mem = try gpa.alloc(u8, 128 << 20);
        defer gpa.free(mem);
        var fba = std.heap.FixedBufferAllocator.init(mem);
        var counting: Counting = .{ .child = fba.allocator() };
        try join(counting.allocator(), in);
        try out.print("{d} {d}\n", .{ counting.calls, counting.bytes });
    } else if (std.mem.eql(u8, args[1], "time")) {
        const n = try std.fmt.parseInt(usize, args[3], 10);
        const ns = try init.arena.allocator().alloc(u64, n);
        for (0..n / 10 + 1) |_| try join(gpa, in);
        for (ns) |*sample| {
            const t0 = std.Io.Clock.awake.now(io);
            try join(gpa, in);
            sample.* = @intCast(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
        }
        std.mem.sort(u64, ns, {}, std.sort.asc(u64));
        try out.print("{d} {d} {d}\n", .{ ns[n / 2], ns[n * 9 / 10], ns[n * 99 / 100] });
    } else return error.Usage;
}

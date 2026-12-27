//! Seeded crash-and-recover replay for single-writer column files (persist.zig).
//! Test only.
//!
//! What is real: every completed write goes through `writeColumn`, every
//! recovery check reads with `readColumn`, and the temp-file bytes left by an
//! interrupted write are prefixes of what `writeColumn` produces.
//!
//! What is modeled: interruption points are built by hand from the documented
//! lifecycle (temp file, fsync, rename), and power loss is a model in which a
//! rename survives only once the directory is synced (or, when it is not, if
//! the replay's branch draw says it survived). Nothing here tests a real
//! filesystem, device or power cut, and it cannot tell whether `writeColumn`
//! calls fsync.
//!
//! Two configurations replay the same draws: `reference` adds a directory sync
//! before the call returns, `omitted` is `writeColumn` as it is today.

const std = @import("std");
const persist = @import("persist.zig");
const K = @import("types.zig").K;

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

const Config = enum { reference, omitted };
const Stage = enum { none, s0, s1, s2, s3, s4, s5, s6, s8 };
const Restart = enum { process, power };

const default_seed: u64 = 0x5A17000C;
const paths = 3;
const generations = 8;

const Rng = struct {
    s: u64,
    fn next(self: *Rng) u64 {
        self.s +%= 0x9E3779B97F4A7C15;
        var z = self.s;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }
};

/// Stage bands are half-open ranges over 0..100.
fn stageFor(r: u64) Stage {
    return switch (r) {
        0...49 => .none,
        50...53 => .s0,
        54...59 => .s1,
        60...65 => .s2,
        66...76 => .s3,
        77...80 => .s4,
        81...85 => .s5,
        86...90 => .s6,
        else => .s8,
    };
}

const Call = struct {
    path: usize,
    gen: usize,
    len: usize,
    values: [8]i64,
    stage: Stage,
    restart: Restart,
    survives: bool,
};

/// Draw order per call: count, values, stage, restart, branch. All five are
/// drawn on every call so both configurations consume the same sequence.
fn schedule(seed: u64) [paths * generations]Call {
    var rng: Rng = .{ .s = seed };
    var out: [paths * generations]Call = undefined;
    for (&out, 0..) |*c, i| {
        c.path = i % paths;
        c.gen = i / paths + 1;
        c.len = @intCast(1 + rng.next() % 8);
        for (c.values[0..c.len]) |*v| v.* = @as(i64, @intCast(rng.next() % 2001)) - 1000;
        c.stage = stageFor(rng.next() % 100);
        c.restart = if (rng.next() % 2 == 0) .process else .power;
        c.survives = rng.next() % 2 == 1;
    }
    return out;
}

/// A column value in whichever of the three types its path holds.
const Column = struct {
    kj: [8]i64 = undefined,
    ki: [8]i32 = undefined,
    kf: [8]f64 = undefined,

    fn k(self: *Column, c: Call) K {
        for (c.values[0..c.len], 0..) |v, i| {
            self.kj[i] = v;
            self.ki[i] = @intCast(v);
            self.kf[i] = @as(f64, @floatFromInt(v)) / 8.0;
        }
        return switch (c.path) {
            0 => .{ .KJ = .{ .items = self.kj[0..c.len] } },
            1 => .{ .KI = .{ .items = self.ki[0..c.len] } },
            else => .{ .KF = .{ .items = self.kf[0..c.len] } },
        };
    }
};

fn sameColumn(a: K, b: K) bool {
    return switch (a) {
        .KJ => |v| b == .KJ and std.mem.eql(i64, v.items, b.KJ.items),
        .KI => |v| b == .KI and std.mem.eql(i32, v.items, b.KI.items),
        .KF => |v| b == .KF and std.mem.eql(f64, v.items, b.KF.items),
        else => false,
    };
}

fn freeColumn(k: K) void {
    switch (k) {
        .KJ => |v| gpa.free(v.items),
        .KI => |v| gpa.free(v.items),
        .KF => |v| gpa.free(v.items),
        else => {},
    }
}

const Disk = struct {
    dir: std.testing.TmpDir,
    buf: [paths + 1][128]u8 = undefined,

    fn path(self: *Disk, i: usize, suffix: []const u8) ![]const u8 {
        return std.fmt.bufPrint(&self.buf[i], ".zig-cache/tmp/{s}/c{d}.col{s}", .{ &self.dir.sub_path, i, suffix });
    }

    /// The exact bytes `writeColumn` produces for this value. Caller frees.
    fn encode(self: *Disk, value: K) ![]u8 {
        const p = try self.path(paths, "");
        try persist.writeColumn(io, p, value);
        return std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(1024));
    }

    fn remove(p: []const u8) !void {
        std.Io.Dir.cwd().deleteFile(io, p) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
};

const Result = struct {
    /// Checks where a fresh reader got no column although a write was acknowledged.
    r_failures: usize = 0,
    /// Checks where a fresh reader got something older than the last acknowledgment.
    a_failures: usize = 0,
};

const Sim = struct {
    config: Config,
    disk: Disk,
    /// Bytes a fresh reader would find after a power loss. null means no file.
    durable: [paths]?[]u8 = @splat(null),
    ack: [paths]usize = @splat(0),
    written: [paths][generations + 1]?Call = @splat(@splat(null)),
    result: Result = .{},

    fn init(config: Config) Sim {
        return .{ .config = config, .disk = .{ .dir = testing.tmpDir(.{}) } };
    }

    fn deinit(self: *Sim) void {
        for (self.durable) |d| if (d) |bytes| gpa.free(bytes);
        self.disk.dir.cleanup();
    }

    fn setDurable(self: *Sim, i: usize, bytes: []const u8) !void {
        const copy = try gpa.dupe(u8, bytes);
        if (self.durable[i]) |old| gpa.free(old);
        self.durable[i] = copy;
    }

    fn powerLoss(self: *Sim) !void {
        for (0..paths) |i| {
            try Disk.remove(try self.disk.path(i, persist.TMP_SUFFIX));
            const p = try self.disk.path(i, "");
            if (self.durable[i]) |bytes| {
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = bytes });
            } else try Disk.remove(p);
        }
    }

    fn step(self: *Sim, c: Call) !void {
        var col: Column = .{};
        const value = col.k(c);
        const bytes = try self.disk.encode(value);
        defer gpa.free(bytes);
        self.written[c.path][c.gen] = c;
        const target = try self.disk.path(c.path, "");

        switch (c.stage) {
            // The call returns, with or without an interruption right after.
            .none, .s8 => {
                try persist.writeColumn(io, target, value);
                self.ack[c.path] = c.gen;
                if (self.config == .reference) {
                    try self.setDurable(c.path, bytes);
                } else if (c.stage == .s8 and c.restart == .power and c.survives) {
                    try self.setDurable(c.path, bytes);
                }
            },
            // Renamed, but the call has not returned and nothing is synced.
            .s6 => {
                try persist.writeColumn(io, target, value);
                if (c.restart == .power and c.survives) try self.setDurable(c.path, bytes);
            },
            // Not renamed: at most a partial or complete temp file.
            .s0 => {},
            .s1, .s2, .s3, .s4, .s5 => {
                const n: usize = switch (c.stage) {
                    .s1 => 0,
                    .s2 => persist.HEADER_SIZE / 2,
                    .s3 => persist.HEADER_SIZE + (bytes.len - persist.HEADER_SIZE) / 2,
                    else => bytes.len,
                };
                const tmp = try self.disk.path(c.path, persist.TMP_SUFFIX);
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = bytes[0..n] });
            },
        }
        if (c.stage != .none and c.restart == .power) try self.powerLoss();
        try self.check();
    }

    /// R and A, asked of a fresh reader on every path.
    fn check(self: *Sim) !void {
        for (0..paths) |i| {
            const got = persist.readColumn(io, gpa, try self.disk.path(i, "")) catch |err| {
                // Any other error means a torn or damaged column: always a bug.
                if (err != error.FileNotFound) return err;
                if (self.ack[i] != 0) {
                    self.result.r_failures += 1;
                    self.result.a_failures += 1;
                }
                continue;
            };
            defer freeColumn(got);
            var newest: usize = 0;
            for (self.written[i], 0..) |maybe, gen| if (maybe) |c| {
                var col: Column = .{};
                if (sameColumn(col.k(c), got)) newest = gen;
            };
            // A column that was never written to this path is always a bug.
            try testing.expect(newest != 0);
            if (newest < self.ack[i]) self.result.a_failures += 1;
        }
    }
};

fn replay(config: Config, seed: u64) !Result {
    var sim: Sim = .init(config);
    defer sim.deinit();
    for (schedule(seed)) |c| try sim.step(c);
    return sim.result;
}

/// Seed coverage rule: every stage S0 to S6, S6 and S8 under both restart
/// kinds, and an interrupted first write to a path.
fn covers(seed: u64) bool {
    var stages: [2]std.EnumSet(Stage) = .{ .initEmpty(), .initEmpty() };
    var first_write_interrupted = false;
    for (schedule(seed)) |c| {
        stages[@intFromEnum(c.restart)].insert(c.stage);
        if (c.gen == 1 and c.stage != .none and c.stage != .s8) first_write_interrupted = true;
    }
    for ([_]Stage{ .s0, .s1, .s2, .s3, .s4, .s5 }) |s| {
        if (!stages[0].contains(s) and !stages[1].contains(s)) return false;
    }
    for (stages) |set| if (!set.contains(.s6) or !set.contains(.s8)) return false;
    return first_write_interrupted;
}

fn coveringSeed() u64 {
    var seed = default_seed;
    while (!covers(seed)) seed += 1;
    return seed;
}

test "crash sim: with a directory sync, acknowledged writes survive" {
    const first = coveringSeed();
    for (0..16) |n| {
        const result = try replay(.reference, first + n);
        errdefer std.debug.print("seed 0x{x}\n", .{first + n});
        try testing.expectEqual(@as(usize, 0), result.r_failures);
        try testing.expectEqual(@as(usize, 0), result.a_failures);
    }
}

test "crash sim: without it, the model loses acknowledged writes but never tears a column" {
    // readColumn returning anything but a whole written column, or FileNotFound,
    // fails inside check(). What is left is how old the column is.
    const result = try replay(.omitted, coveringSeed());
    try testing.expect(result.a_failures > 0);
}

/// One column written and made durable, then a second write interrupted.
fn directed(config: Config, baseline: bool, restart: Restart) !Result {
    var sim: Sim = .init(config);
    defer sim.deinit();
    var c: Call = .{ .path = 0, .gen = 1, .len = 2, .values = @splat(1), .stage = .none, .restart = .process, .survives = false };
    if (baseline) {
        sim.config = .reference;
        try sim.step(c);
        sim.config = config;
        c.gen = 2;
    }
    c.values = @splat(2);
    c.len = 3;
    c.stage = .s8;
    c.restart = restart;
    try sim.step(c);
    return sim.result;
}

test "crash sim: acknowledged write, power loss, rename rolled back" {
    // Earlier durable column: the reader recovers it, but it is too old.
    const older = try directed(.omitted, true, .power);
    try testing.expectEqual(@as(usize, 0), older.r_failures);
    try testing.expectEqual(@as(usize, 1), older.a_failures);
    // No earlier durable column: nothing to read at all.
    const gone = try directed(.omitted, false, .power);
    try testing.expectEqual(@as(usize, 1), gone.r_failures);
    try testing.expectEqual(@as(usize, 1), gone.a_failures);
    // A process restart is not a durability test: the same case passes.
    try testing.expectEqual(Result{}, try directed(.omitted, true, .process));
    // With the directory sync it passes under power loss too.
    try testing.expectEqual(Result{}, try directed(.reference, true, .power));
    try testing.expectEqual(Result{}, try directed(.reference, false, .power));
}

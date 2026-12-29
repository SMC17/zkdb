//! zkdb side of the DuckDB asof comparison. Driven by run.py.
//!
//! Usage: asof-bench <data_dir> <keyed|unkeyed> <warm_runs> <out_file>
//! Reads the columns written by run.py, times `asof.aj` or `asof.aj0`,
//! prints one line per run in nanoseconds, and writes the matched right row
//! per left row (-1 for no match) so run.py can compare it with DuckDB.

const std = @import("std");
const zkdb = @import("zkdb");

fn load(comptime T: type, io: std.Io, gpa: std.mem.Allocator, dir: []const u8, name: []const u8) ![]T {
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, name });
    defer gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(bytes);
    const out = try gpa.alloc(T, bytes.len / @sizeOf(T));
    @memcpy(std.mem.sliceAsBytes(out), bytes);
    return out;
}

fn nowNs(io: std.Io) i64 {
    return @intCast(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const dir = args[1];
    const keyed = std.mem.eql(u8, args[2], "keyed");
    const warm = try std.fmt.parseInt(usize, args[3], 10);
    const out_path = args[4];

    const l_sym = try load(u32, io, gpa, dir, "l_sym.bin");
    const l_ts = try load(i64, io, gpa, dir, "l_ts.bin");
    const r_sym = try load(u32, io, gpa, dir, "r_sym.bin");
    const r_ts = try load(i64, io, gpa, dir, "r_ts.bin");

    var stdout_buf: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);

    // Run 0 is the cold run, the rest are warm.
    var run: usize = 0;
    while (run <= warm) : (run += 1) {
        const t0 = nowNs(io);
        const result = if (keyed)
            try zkdb.asof.aj(gpa, l_sym, l_ts, r_sym, r_ts)
        else
            try zkdb.asof.aj0(gpa, l_ts, r_ts);
        const t1 = nowNs(io);
        try stdout.interface.print("{d}\n", .{t1 - t0});
        if (run == warm) {
            const ids = try gpa.alloc(i64, result.len);
            defer gpa.free(ids);
            for (result, ids) |m, *id| id.* = if (m == zkdb.asof.NO_MATCH) -1 else @intCast(m);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = std.mem.sliceAsBytes(ids) });
        }
        gpa.free(result);
    }
    try stdout.interface.flush();
}

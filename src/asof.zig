//! asof — time-series join primitives.
//!
//! aj (asof join): For each row in the left table, find the last row in
//! the right table where right.time <= left.time (and optionally keyed by
//! symbol). This is the core kdb+/q primitive for tick data.
//!
//! Complexity: aj0 is O(n + m); aj is one pass over each side (see below).
//!
//! wj (window join): For each left row, aggregate right rows in [t-w, t].
//!
//! Both assume right table is sorted ascending by timestamp.

const std = @import("std");

pub const NO_MATCH: usize = std.math.maxInt(usize);

/// asofSearch: last index i where right_ts[i] <= t. NO_MATCH if none.
pub fn asofSearch(right_ts: []const i64, t: i64) usize {
    if (right_ts.len == 0 or t < right_ts[0]) return NO_MATCH;
    var lo: usize = 0;
    var hi: usize = right_ts.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (right_ts[mid] <= t) lo = mid else hi = mid;
    }
    return lo;
}

/// aj0: Simple asof join (no keying by symbol). `right_ts` must be sorted
/// ascending; `left_ts` may be in any order. Sorted left input is one forward
/// pass (O(n + m)); each step back in time costs one binary search.
pub fn aj0(
    allocator: std.mem.Allocator,
    left_ts: []const i64,
    right_ts: []const i64,
) ![]usize {
    const result = try allocator.alloc(usize, left_ts.len);
    var r: usize = 0;
    var prev: i64 = std.math.minInt(i64);
    for (left_ts, 0..) |t, i| {
        if (t < prev) {
            // The cursor is past this row's time; find its place again.
            const found = asofSearch(right_ts, t);
            r = if (found == NO_MATCH) 0 else found;
        } else {
            while (r + 1 < right_ts.len and right_ts[r + 1] <= t) r += 1;
        }
        prev = t;
        result[i] = if (right_ts.len > 0 and right_ts[0] <= t) r else NO_MATCH;
    }
    return result;
}

const SymTsRow = struct { ts: i64, idx: usize };

/// aj: Keyed asof join by symbol.
///
/// For each left row, the last right row with the same symbol and
/// right.time <= left.time. Right rows must be time-ascending within each
/// symbol (globally sorted input satisfies this). Left rows may be in any order.
///
/// The work is organised around the left side: group the left rows by symbol,
/// then read the right table once. Nothing proportional to the right table is
/// allocated or copied, so a few trades against many quotes costs one scan.
/// O(n + m) when left rows are already time-ordered within each symbol,
/// plus a sort of any symbol group that is not.
pub fn aj(
    allocator: std.mem.Allocator,
    sym_l: []const u32,
    ts_l: []const i64,
    sym_r: []const u32,
    ts_r: []const i64,
) ![]usize {
    std.debug.assert(sym_l.len == ts_l.len);
    std.debug.assert(sym_r.len == ts_r.len);

    const result = try allocator.alloc(usize, sym_l.len);
    errdefer allocator.free(result);
    if (sym_l.len == 0) return result;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var groups = try Groups.init(aa, sym_l);

    // Counting sort of the left rows into one run per symbol.
    const group_of = try aa.alloc(u32, sym_l.len);
    const start = try aa.alloc(usize, groups.count + 1);
    @memset(start, 0);
    for (sym_l, group_of) |sym, *g| {
        g.* = groups.find(sym);
        start[g.* + 1] += 1;
    }
    for (1..start.len) |g| start[g] += start[g - 1];

    const rows = try aa.alloc(SymTsRow, sym_l.len);
    const cursor = try aa.alloc(usize, groups.count);
    @memcpy(cursor, start[0..groups.count]);
    for (group_of, ts_l, 0..) |g, t, i| {
        rows[cursor[g]] = .{ .ts = t, .idx = i };
        cursor[g] += 1;
    }
    for (0..groups.count) |g| {
        const run = rows[start[g]..start[g + 1]];
        if (!std.sort.isSorted(SymTsRow, run, {}, earlier)) std.sort.pdq(SymTsRow, run, {}, earlier);
    }

    // hit[k] is the latest right row whose first eligible left row is k.
    const hit = try aa.alloc(usize, sym_l.len);
    @memset(hit, NO_MATCH);
    @memcpy(cursor, start[0..groups.count]);
    for (sym_r, ts_r, 0..) |sym, t, i| {
        const g = groups.find(sym);
        if (g == Groups.none) continue;
        const end = start[g + 1];
        var k = cursor[g];
        // Right times only rise within a symbol, so the cursor never goes back.
        while (k < end and rows[k].ts < t) k += 1;
        cursor[g] = k;
        if (k < end) hit[k] = i;
    }

    // A left row with no newer quote of its own keeps the previous row's.
    for (0..groups.count) |g| {
        var last = NO_MATCH;
        for (start[g]..start[g + 1]) |k| {
            if (hit[k] != NO_MATCH) last = hit[k];
            result[rows[k].idx] = last;
        }
    }
    return result;
}

fn earlier(_: void, a: SymTsRow, b: SymTsRow) bool {
    return a.ts < b.ts;
}

/// Symbol id to dense group number for the symbols present on the left.
/// Small ids index a table directly; sparse ids fall back to a hash map.
const Groups = struct {
    const none: u32 = std.math.maxInt(u32);
    const table_limit: u32 = 1 << 20;

    table: []u32 = &.{},
    map: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    sparse: bool = false,
    count: u32 = 0,

    fn init(aa: std.mem.Allocator, syms: []const u32) !Groups {
        var max: u32 = 0;
        for (syms) |s| max = @max(max, s);
        var self: Groups = .{ .sparse = max >= table_limit };
        if (!self.sparse) {
            self.table = try aa.alloc(u32, @as(usize, max) + 1);
            @memset(self.table, none);
        }
        for (syms) |s| {
            if (self.find(s) != none) continue;
            if (self.sparse) try self.map.put(aa, s, self.count) else self.table[s] = self.count;
            self.count += 1;
        }
        return self;
    }

    inline fn find(self: *const Groups, sym: u32) u32 {
        if (self.sparse) return self.map.get(sym) orelse none;
        return if (sym < self.table.len) self.table[sym] else none;
    }
};

/// wjCount: Window join — count right rows in [t - window_ns, t] per left row.
pub fn wjCount(
    allocator: std.mem.Allocator,
    sym_l: []const u32,
    ts_l: []const i64,
    sym_r: []const u32,
    ts_r: []const i64,
    window_ns: i64,
) ![]usize {
    std.debug.assert(sym_l.len == ts_l.len);
    std.debug.assert(sym_r.len == ts_r.len);

    var sym_map = std.AutoHashMap(u32, std.array_list.Managed(SymTsRow)).init(allocator);
    defer {
        var it = sym_map.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit();
        sym_map.deinit();
    }

    for (sym_r, 0..) |sym, i| {
        const entry = try sym_map.getOrPut(sym);
        if (!entry.found_existing) {
            entry.value_ptr.* = std.array_list.Managed(SymTsRow).init(allocator);
        }
        try entry.value_ptr.append(.{ .ts = ts_r[i], .idx = i });
    }

    const result = try allocator.alloc(usize, sym_l.len);
    for (sym_l, 0..) |sym, i| {
        const t = ts_l[i];
        const lo_t = t - window_ns;
        if (sym_map.get(sym)) |rows| {
            const items = rows.items;
            var lo: usize = 0;
            var hi: usize = items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (items[mid].ts < lo_t) lo = mid + 1 else hi = mid;
            }
            const start = lo;
            hi = items.len;
            lo = start;
            while (lo + 1 < hi) {
                const mid = lo + (hi - lo) / 2;
                if (items[mid].ts <= t) lo = mid else hi = mid;
            }
            result[i] = if (items.len > start and items[start].ts <= t)
                lo - start + 1
            else
                0;
        } else {
            result[i] = 0;
        }
    }
    return result;
}

test "asofSearch" {
    const ts = [_]i64{ 100, 200, 300, 400, 500 };
    try std.testing.expectEqual(NO_MATCH, asofSearch(&ts, 50));
    try std.testing.expectEqual(@as(usize, 0), asofSearch(&ts, 100));
    try std.testing.expectEqual(@as(usize, 1), asofSearch(&ts, 250));
    try std.testing.expectEqual(@as(usize, 4), asofSearch(&ts, 999));
}

test "aj0 simple" {
    const left_ts = [_]i64{ 150, 250, 350, 50 };
    const right_ts = [_]i64{ 100, 200, 300 };
    const result = try aj0(std.testing.allocator, &left_ts, &right_ts);
    defer std.testing.allocator.free(result);

    try std.testing.expectEqual(@as(usize, 0), result[0]);
    try std.testing.expectEqual(@as(usize, 1), result[1]);
    try std.testing.expectEqual(@as(usize, 2), result[2]);
    try std.testing.expectEqual(NO_MATCH, result[3]);
}

test "aj0 unsorted left matches a per-row search" {
    const right_ts = [_]i64{ 100, 200, 200, 300, 400 };
    const left_ts = [_]i64{ 350, 150, 50, 500, 200, 200, 99, 100, 301 };
    const result = try aj0(std.testing.allocator, &left_ts, &right_ts);
    defer std.testing.allocator.free(result);

    for (left_ts, result) |t, got| {
        try std.testing.expectEqual(asofSearch(&right_ts, t), got);
    }
}

test "aj keyed by symbol" {
    const sym_l = [_]u32{ 0, 1, 0 };
    const ts_l = [_]i64{ 150, 250, 350 };
    const sym_r = [_]u32{ 0, 1, 0 };
    const ts_r = [_]i64{ 100, 200, 300 };

    const result = try aj(std.testing.allocator, &sym_l, &ts_l, &sym_r, &ts_r);
    defer std.testing.allocator.free(result);

    try std.testing.expectEqual(@as(usize, 0), result[0]);
    try std.testing.expectEqual(@as(usize, 1), result[1]);
    try std.testing.expectEqual(@as(usize, 2), result[2]);
}

test "wjCount window join" {
    const sym_l = [_]u32{ 0, 0 };
    const ts_l = [_]i64{ 300, 500 };
    const sym_r = [_]u32{ 0, 0, 0, 0 };
    const ts_r = [_]i64{ 100, 200, 300, 400 };

    const result = try wjCount(std.testing.allocator, &sym_l, &ts_l, &sym_r, &ts_r, 150);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqual(@as(usize, 2), result[0]);
    try std.testing.expectEqual(@as(usize, 1), result[1]);
}

/// The obvious O(n * m) answer, used only to check `aj`.
fn ajReference(sym_l: []const u32, ts_l: []const i64, sym_r: []const u32, ts_r: []const i64, row: usize) usize {
    var best: usize = NO_MATCH;
    for (sym_r, ts_r, 0..) |s, t, i| {
        if (s != sym_l[row] or t > ts_l[row]) continue;
        if (best == NO_MATCH or t >= ts_r[best]) best = i;
    }
    return best;
}

test "aj matches the reference on random tables" {
    var prng = std.Random.DefaultPrng.init(0x5ee_d0a5);
    const rand = prng.random();
    var sl: [64]u32 = undefined;
    var tl: [64]i64 = undefined;
    var sr: [128]u32 = undefined;
    var tr: [128]i64 = undefined;
    for (0..4000) |round| {
        const n = rand.uintAtMost(usize, sl.len);
        const m = rand.uintAtMost(usize, sr.len);
        const symbols = rand.intRangeAtMost(u32, 1, 9);
        // every third round uses ids far apart, to take the hash-map path
        const spread: u32 = if (round % 3 == 0) 400_000_000 else 1;
        for (sl[0..n], tl[0..n]) |*s, *t| {
            s.* = rand.uintLessThan(u32, symbols) * spread;
            t.* = rand.intRangeAtMost(i64, -5, 60); // unsorted, with ties
        }
        if (round % 2 == 0) std.mem.sort(i64, tl[0..n], {}, std.sort.asc(i64));
        var now: i64 = 0;
        for (sr[0..m], tr[0..m]) |*s, *t| {
            s.* = rand.uintLessThan(u32, symbols + 1) * spread; // one symbol may be unused on the left
            now += rand.intRangeAtMost(i64, 0, 2); // repeated quote times
            t.* = now;
        }
        const got = try aj(std.testing.allocator, sl[0..n], tl[0..n], sr[0..m], tr[0..m]);
        defer std.testing.allocator.free(got);
        for (got, 0..) |g, i| try std.testing.expectEqual(ajReference(sl[0..n], tl[0..n], sr[0..m], tr[0..m], i), g);
    }
}

test "aj only needs quotes ordered within each symbol" {
    const got = try aj(std.testing.allocator, &.{ 1, 0 }, &.{ 250, 250 }, &.{ 0, 0, 1, 1 }, &.{ 200, 300, 100, 260 });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(usize, &.{ 2, 0 }, got);
}

fn ajAndFree(allocator: std.mem.Allocator, spread: u32) !void {
    const got = try aj(allocator, &.{ 0, spread }, &.{ 5, 5 }, &.{ 0, spread }, &.{ 1, 2 });
    allocator.free(got);
}

test "aj leaks nothing when allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, ajAndFree, .{@as(u32, 1)});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, ajAndFree, .{@as(u32, 1 << 30)});
}

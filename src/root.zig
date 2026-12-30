//! zkdb — a small columnar time-series database in Zig, borrowing ideas from
//! q/kdb+. A prototype for learning and experiments, covering only part of q.
//!
//! What is here:
//!   - typed column vectors with SIMD aggregation
//!   - asof and window joins (see asof.zig for the sorted-input rules)
//!   - q IPC binary framing
//!   - a tick ring buffer and on-disk columns
//!   - a small q lexer, parser and evaluator
//!
//! No performance comparison with kdb+ has been made.

pub const types = @import("types.zig");
pub const symbol = @import("symbol.zig");
pub const vector = @import("vector.zig");
pub const asof = @import("asof.zig");
pub const verbs = @import("verbs.zig");
pub const query = @import("query.zig");
pub const ipc = @import("ipc.zig");
pub const persist = @import("persist.zig");
pub const tick = @import("tick.zig");
pub const wj = @import("wj.zig");
pub const lex = @import("lex.zig");
pub const parse = @import("parse.zig");
pub const eval = @import("eval.zig");

// Re-export core types
pub const K = types.K;
pub const Table = types.Table;
pub const Dict = types.Dict;
pub const SymTable = symbol.SymTable;

test {
    _ = @import("types.zig");
    _ = @import("symbol.zig");
    _ = @import("vector.zig");
    _ = @import("asof.zig");
    _ = @import("verbs.zig");
    _ = @import("query.zig");
    _ = @import("ipc.zig");
    _ = @import("persist.zig");
    _ = @import("tick.zig");
    _ = @import("wj.zig");
    _ = @import("lex.zig");
    _ = @import("parse.zig");
    _ = @import("eval.zig");
}

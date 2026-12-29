# zkdb

A small columnar time-series database in Zig, borrowing ideas from q/kdb+: typed column vectors, SIMD aggregates, and asof and window joins for lining up trades with quotes.

It is a prototype for learning and experiments. It is not a kdb+ replacement and covers only part of the q language.

## Run it

With Zig 0.16.0:

```sh
git clone https://github.com/SMC17/zkdb.git && cd zkdb
zig build test demo -Doptimize=ReleaseSafe --summary all
```

50/50 tests pass, then the demo writes four integers to `zig-out/fixture/ticks.kj`, closes the file, reopens it and sums the column:

```
COLUMN_TASK_OK rows=4 sum=17 write_close_reopen=true
```

Or try the q-style prompt:

```sh
zig build repl
```

```
q) x:1 2 3 4
1 2 3 4
q) sum x
10
q) avg x
2.5
```

## Asof join

For each trade, find the latest quote at or before its time. `aj0` in [`src/asof.zig`](src/asof.zig) assumes both sides are already sorted by time and walks them once with one cursor. `aj` does the same per symbol. Window joins are in [`src/wj.zig`](src/wj.zig).

## Files on disk

The reader rejects unknown versions, unsupported types, overflowing sizes and truncated data before allocating. Writes go through a temporary file, `fsync` and rename, and format v2 checks a CRC32 of the payload. Not covered: directory `fsync` across power loss, write-ahead-log recovery, concurrent writers.

## Architecture

```
┌─────────────────────────────────────────────────────────┐
│  q DSL  (lex → parse → eval → verbs)   REPL             │
├────────────────┬────────────────┬────────────────────────┤
│   asof.zig     │    wj.zig      │   query.zig            │
│  (aj / aj0)    │ (window join)  │ (typed predicates)     │
├────────────────┴────────────────┴────────────────────────┤
│              vector.zig   (SIMD aggregation)             │
│         types.zig + symbol.zig  (K / Table / SymTable)  │
├─────────────────────────────────────────────────────────┤
│   ipc.zig (q wire protocol)   persist.zig   tick.zig    │
└─────────────────────────────────────────────────────────┘
```

## Not yet

Full q grammar, a query planner, anything distributed. See [ROADMAP.md](ROADMAP.md).

## More

[Status](STATUS.md) · [Contributing](CONTRIBUTING.md) · License: Apache-2.0

# Asof join: zkdb vs DuckDB

For each trade, find the last quote at or before it. `keyed` also matches on
symbol (`asof.aj`), `unkeyed` matches on time only (`asof.aj0`). DuckDB runs
the same join with `ASOF LEFT JOIN`.

## Run it

From the repository root, with Zig 0.16.0:

```sh
pip install duckdb==1.5.6 numpy
python3 bench/asof_duckdb/run.py
```

The largest cases need about 2 GB of free memory. `--sizes` and `--mode` run
part of the table.

## How it is measured

- Both engines read the same generated columns (seed 20261229, 100 symbols,
  both tables sorted by time, unique quote times).
- Every run's answer is checked row for row against a separate numpy
  implementation. A mismatch stops the script.
- Loading is not timed. DuckDB uses an in-memory database with native tables.
- **Cold** is the first join in a fresh process with data already in memory
  (not a cold disk). **Warm** is the median of 7 later runs. Each cell uses
  several fresh processes, with the engines taking turns.
- zkdb is single-threaded and built with ReleaseFast. DuckDB is shown with 1
  thread and with all threads.
- zkdb returns the matched row index for each trade. DuckDB writes a two-column
  temp table (trade id, quote id). `--aggregate` has DuckDB return only totals
  instead; at 1M x 1M that moved its times by under 10%.

## Results

Measured 2026-12-29 on a small shared cloud VM: x86_64 Linux, 2 logical CPUs
(one core), 2 GB RAM, DuckDB 1.5.6, Zig 0.16.0. Warm medians in milliseconds,
cold in brackets. 5 processes per cell, 3 for the rows marked `*`.

| Query | Trades x quotes | zkdb, 1 thread | DuckDB, 1 thread | DuckDB, 2 threads |
|---|---|---|---|---|
| keyed | 10 x 10M * | 190 (190) | 100 (105) | **52** (54) |
| keyed | 10k x 10M | **198** (199) | 888 (948) | 493 (513) |
| keyed | 100k x 1M | **30** (31) | 125 (140) | 69 (82) |
| keyed | 1M x 1M | **79** (81) | 271 (298) | 135 (153) |
| keyed | 1M x 10M * | **292** (290) | 1099 (1174) | 597 (634) |
| unkeyed | 10 x 10M * | **5.8** (8.6) | 838 (838) | 420 (419) |
| unkeyed | 10k x 10M | **6.1** (10) | 606 (707) | 388 (433) |
| unkeyed | 100k x 1M | **1.9** (2.1) | 72 (93) | 50 (64) |
| unkeyed | 1M x 1M | **10** (11) | 168 (193) | 81 (102) |
| unkeyed | 1M x 10M * | **23** (23) | 833 (944) | 564 (608) |

One warm DuckDB run at unkeyed 1M x 10M (2 threads) took 9.0 s. The machine is
shared and short on memory, so treat it as noise until someone reproduces it.

## Where zkdb loses

- **A few trades against many quotes, keyed.** 10 trades against 10M quotes:
  DuckDB is about 2x faster on 1 thread and 3.7x on 2. `aj` regroups the whole
  quote table by symbol on every call and keeps nothing between calls.
- **Unsorted input.** `aj0` needs the trades sorted by time and does not check.
  Given `{350, 150}` against `{100, 200, 300}` it returns a later quote for
  150 instead of the first one. `aj` needs the quotes sorted. DuckDB sorts for
  you, and part of its time here is work zkdb skips by assuming order.
- **Everything around the join.** zkdb has one hard-wired asof function per
  case. DuckDB does this inside SQL, with other join conditions, spilling to
  disk, and more than one thread.

## What this does not show

One core is not a test of how DuckDB scales; on a machine with more cores its
lead or gap will change. It is one data shape (uniform symbols and times), one
operation, and says nothing about kdb+.

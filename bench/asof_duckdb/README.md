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
| keyed | 10 x 10M | **28** (29) | 99 (101) | 51 (52) |
| keyed | 10k x 10M | **30** (34) | 879 (938) | 484 (503) |
| keyed | 100k x 1M | **4.5** (5.0) | 123 (136) | 63 (74) |
| keyed | 1M x 1M | **34** (37) | 271 (285) | 137 (151) |
| keyed | 1M x 10M | **67** (76) | 1078 (1169) | 582 (610) |
| unkeyed | 10 x 10M | **3.4** (6.8) | 841 (842) | 424 (439) |
| unkeyed | 10k x 10M | **6.7** (10) | 589 (691) | 385 (433) |
| unkeyed | 100k x 1M | **1.7** (1.9) | 67 (92) | 51 (61) |
| unkeyed | 1M x 1M | **9.6** (10) | 169 (192) | 80 (102) |
| unkeyed | 1M x 10M † | **23** (23) | 833 (944) | 564 (608) |

3 processes per cell. † From the earlier run of the same day; `aj0` has not
changed since. On the rerun the operating system killed DuckDB for memory in
this cell.

## The keyed join before and after

`aj` used to copy and regroup the whole quote table by symbol on every call,
and lost to DuckDB when a few trades met many quotes. It now groups the trades
and reads the quote table once. Warm medians in milliseconds, old and new
binaries run side by side with `run.py --before <old asof-bench>`:

| Trades x quotes | before | after |
|---|---|---|
| 10 x 10M | 186 | 28 |
| 10k x 10M | 197 | 30 |
| 100k x 1M | 27 | 4.5 |
| 1M x 1M | 80 | 34 |
| 1M x 10M | 300 | 67 |

`run.py --check` fails if DuckDB wins any cell that is run.

## Where zkdb still falls short

- **Unsorted input.** `aj0` needs the trades sorted by time and does not check.
  Given `{350, 150}` against `{100, 200, 300}` it returns a later quote for
  150 instead of the first one. `aj` needs the quotes time-ordered within each
  symbol and does not check either. DuckDB sorts for you, and part of its time
  here is work zkdb skips by assuming order.
- **Repeated small lookups.** `aj` keeps nothing between calls, so every call
  reads the whole quote table.
- **Everything around the join.** zkdb has one hard-wired asof function per
  case. DuckDB does this inside SQL, with other join conditions, spilling to
  disk, and more than one thread.

## What this does not show

One core is not a test of how DuckDB scales; on a machine with more cores its
lead or gap will change. It is one data shape (uniform symbols and times), one
operation, and says nothing about kdb+.

#!/usr/bin/env python3
"""Asof join: zkdb vs DuckDB on the same generated data.

Run from the repository root:
    pip install duckdb==1.5.6 numpy
    python3 bench/asof_duckdb/run.py
"""
import argparse, json, os, platform, statistics, subprocess, sys, tempfile, time

import duckdb
import numpy as np

SIZES = [(10, 10_000_000), (10_000, 10_000_000), (100_000, 1_000_000), (1_000_000, 1_000_000), (1_000_000, 10_000_000)]
SYMBOLS = 100
SEED = 20261229


def generate(n_left, n_right, out):
    """Trades (left) and quotes (right), both sorted by time.

    Quote timestamps are unique, so every trade has exactly one right answer.
    Trades start before the first quote, so some have no match.
    """
    rng = np.random.default_rng(SEED)
    r_ts = np.cumsum(rng.integers(1, 20, n_right)).astype(np.int64) + 1_000
    l_ts = np.sort(rng.integers(0, r_ts[-1] + 1, n_left)).astype(np.int64)
    r_sym = rng.integers(0, SYMBOLS, n_right).astype(np.uint32)
    l_sym = rng.integers(0, SYMBOLS, n_left).astype(np.uint32)
    cols = dict(l_sym=l_sym, l_ts=l_ts, r_sym=r_sym, r_ts=r_ts)
    for name, col in cols.items():
        col.tofile(os.path.join(out, name + ".bin"))
    return cols


def query(keyed):
    on = "l.sym = r.sym AND l.ts >= r.ts" if keyed else "l.ts >= r.ts"
    return f"SELECT l.id AS lid, r.id AS rid FROM l ASOF LEFT JOIN r ON {on}"


def duck_worker(data_dir, keyed, threads, warm, aggregate, out_path):
    """One fresh process: load, then time 1 cold run and `warm` warm runs."""
    load = lambda name, dtype: np.fromfile(os.path.join(data_dir, name + ".bin"), dtype)
    con = duckdb.connect(config={"threads": threads})
    for table, p in (("l", "l"), ("r", "r")):
        ts = load(p + "_ts", np.int64)
        cols = {"id": np.arange(len(ts), dtype=np.int64), "sym": load(p + "_sym", np.uint32), "ts": ts}
        con.register("src", cols)
        con.execute(f"CREATE TABLE {table} AS SELECT * FROM src")
        con.unregister("src")
        del cols, ts  # DuckDB has its own copy now; give the memory back
    # Default: keep one output row per trade, as zkdb does. --aggregate skips
    # that and only totals the matches, the cheapest way to make DuckDB join.
    if aggregate:
        sql = f"SELECT count(rid), coalesce(sum(rid), 0) FROM ({query(keyed)})"
    else:
        sql = "CREATE OR REPLACE TEMP TABLE out AS " + query(keyed)
    times = []
    for _ in range(warm + 1):
        con.execute("DROP TABLE IF EXISTS out")
        t0 = time.perf_counter_ns()
        con.execute(sql)
        if aggregate:
            totals = con.fetchone()
        times.append(time.perf_counter_ns() - t0)
    if aggregate:
        np.array(totals, dtype=np.int64).tofile(out_path)
        print(json.dumps(times))
        return
    got = con.execute("SELECT coalesce(rid, -1) AS rid FROM out ORDER BY lid").fetchnumpy()["rid"]
    np.asarray(got, dtype=np.int64).tofile(out_path)
    print(json.dumps(times))


def brute_force(cols, keyed):
    """Independent reference answer with numpy, used to check both engines."""
    l_ts, r_ts = cols["l_ts"], cols["r_ts"]
    if not keyed:
        return np.searchsorted(r_ts, l_ts, side="right").astype(np.int64) - 1
    want = np.full(len(l_ts), -1, dtype=np.int64)
    for s in range(SYMBOLS):
        li = np.nonzero(cols["l_sym"] == s)[0]
        ri = np.nonzero(cols["r_sym"] == s)[0]
        pos = np.searchsorted(r_ts[ri], l_ts[li], side="right") - 1
        want[li] = np.where(pos >= 0, ri[np.maximum(pos, 0)], -1)
    return want


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--processes", type=int, default=5, help="fresh processes per cell")
    ap.add_argument("--warm", type=int, default=7, help="warm runs per process")
    ap.add_argument("--sizes", default=None, help="subset to run, e.g. 10000x10000000,100000x1000000")
    ap.add_argument("--mode", choices=["keyed", "unkeyed"], default=None, help="run only one query")
    ap.add_argument("--aggregate", action="store_true", help="DuckDB returns totals only, no output table")
    ap.add_argument("--json", default=None, help="write raw timings here")
    ap.add_argument("--before", default=None, help="an older asof-bench binary, run alongside as zkdb-old")
    ap.add_argument("--check", action="store_true", help="fail unless zkdb's warm median beats DuckDB in every cell run")
    args = ap.parse_args()

    subprocess.run(["zig", "build", "asof-bench"], check=True)
    exe = os.path.abspath("zig-out/bin/asof-bench")
    cpus = os.cpu_count()
    print(f"duckdb {duckdb.__version__}, {platform.machine()} {platform.system()}, {cpus} logical CPUs")
    engines = [("zkdb", 1), ("duckdb", 1)] + ([("duckdb", cpus)] if cpus > 1 else [])
    if args.before:
        engines.insert(1, ("zkdb-old", 1))
    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        sizes = [tuple(map(int, x.split("x"))) for x in args.sizes.split(",")] if args.sizes else SIZES
        for n_left, n_right in sizes:
            cols = generate(n_left, n_right, tmp)
            for keyed in (True, False):
                if args.mode and keyed != (args.mode == "keyed"):
                    continue
                mode = "keyed" if keyed else "unkeyed"
                want = brute_force(cols, keyed)
                cold = {e: [] for e in engines}
                warm = {e: [] for e in engines}
                # Interleave engines so a slow spell on the machine hits all of them.
                for _ in range(args.processes):
                    for engine, threads in engines:
                        out = os.path.join(tmp, "out.bin")
                        if engine.startswith("zkdb"):
                            cmd = [exe if engine == "zkdb" else os.path.abspath(args.before), tmp, mode, str(args.warm), out]
                        else:
                            cmd = [sys.executable, __file__, "--duck-worker", tmp, mode, str(threads), str(args.warm), str(int(args.aggregate)), out]
                        p = subprocess.run(cmd, check=True, capture_output=True, text=True)
                        t = [int(x) for x in p.stdout.split()] if engine.startswith("zkdb") else json.loads(p.stdout)
                        got = np.fromfile(out, np.int64)
                        if args.aggregate and engine == "duckdb":
                            expect = np.array([(want >= 0).sum(), want[want >= 0].sum()])
                        else:
                            expect = want
                        if not np.array_equal(got, expect):
                            sys.exit(f"MISMATCH: {engine} {mode} {n_left}x{n_right}: results differ")
                        cold[engine, threads].append(t[0] / 1e6)
                        warm[engine, threads].extend(x / 1e6 for x in t[1:])
                for e in engines:
                    row = dict(left=n_left, right=n_right, mode=mode, engine=e[0], threads=e[1],
                               cold_ms=statistics.median(cold[e]), warm_ms=statistics.median(warm[e]),
                               warm_min_ms=min(warm[e]), warm_max_ms=max(warm[e]),
                               unmatched=int((want < 0).sum()), cold_all=cold[e], warm_all=warm[e])
                    rows.append(row)
                    print(f"{mode:8} {n_left:>9,} x {n_right:>10,}  {e[0]:8} t={e[1]}  cold {row['cold_ms']:9.2f} ms  "
                          f"warm {row['warm_ms']:9.2f} ms  [{row['warm_min_ms']:.2f}-{row['warm_max_ms']:.2f}]", flush=True)
    print("All results matched the numpy reference row for row.")
    if args.check:
        cells = {(r["mode"], r["left"], r["right"]) for r in rows}
        lost = []
        for c in sorted(cells):
            here = [r for r in rows if (r["mode"], r["left"], r["right"]) == c]
            ours = next(r["warm_ms"] for r in here if r["engine"] == "zkdb")
            best = min(r["warm_ms"] for r in here if r["engine"] == "duckdb")
            if ours >= best:
                lost.append(f"{c}: zkdb {ours:.2f} ms, DuckDB {best:.2f} ms")
        if lost:
            sys.exit("zkdb does not win:\n  " + "\n  ".join(lost))
        print("zkdb beats DuckDB in every cell run.")
    if args.json:
        with open(args.json, "w") as f:
            json.dump(rows, f, indent=1)


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--duck-worker":
        d, mode, threads, warm, aggregate, out = sys.argv[2:]
        duck_worker(d, mode == "keyed", int(threads), int(warm), bool(int(aggregate)), out)
    else:
        main()

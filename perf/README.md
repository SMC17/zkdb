# Speed ratchet for zkdb joins

A change fails if a join makes more allocator calls or bytes, runs more than
0.5% more instructions, or is over 5% slower in paired wall time than the best
recorded floor. A slowdown under 5% that only shows in wall time passes. The
full standard is in SMC17/safetensors-zig pull request 13.

```sh
zig build perf               # the gate: needs python3, valgrind, full git history
python3 perf/gate.py ratchet # after a pass, lock in gains
python3 perf/prove.py        # does the gate still catch planted regressions?
python3 bench/asof_duckdb/run.py --check   # does zkdb still beat DuckDB?
```

A slowdown gets in only through a named entry in `perf/exceptions.json`
(case, metric, new_floor, reason, approved_by). Only `aj` is covered so far.
Workflow files are not changed; the gate has not run on hosted CI.

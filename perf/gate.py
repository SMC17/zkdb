#!/usr/bin/env python3
"""Speed ratchet for zkdb joins. See perf/README.md.

  gate.py check      fail if any case is worse than its best recorded floor
  gate.py ratchet    after a passing check, move floors down to real gains
  gate.py record     add floors for cases that have none (never overwrites)
  gate.py calibrate  compare the current library with itself to show the noise

Floors are read from --base (default origin/main) when that ref has them, so
a branch cannot loosen the gate by editing its own perf/baseline.json.
"""
import argparse, json, os, platform, random, re, shutil, statistics, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BASELINE = ROOT / "perf/baseline.json"
EXCEPTIONS = ROOT / "perf/exceptions.json"
CPU = "x86_64_v3"                      # fixed so the compiler emits the same code everywhere
TOL = {"instructions": 0.005, "alloc_calls": 0.0, "alloc_bytes": 0.0}
WALL_LIMIT, WALL_PAIRS, WALL_AGREE = 0.05, 15, 12
SAMPLES = {"aj_10x1m": 60, "aj_10kx1m": 60, "aj_100kx100k": 150, "aj_unsorted": 30}
VALGRIND = os.environ.get("VALGRIND", "valgrind")


def run(*cmd, **kw):
    p = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, **kw)
    if p.returncode:
        sys.exit(f"command failed: {' '.join(map(str, cmd))}\n{p.stderr[-3000:]}")
    return p


def environment():
    return {"zig": run("zig", "version").stdout.strip(),
            "valgrind": run(VALGRIND, "--version").stdout.strip(),
            "cpu": CPU, "libc": " ".join(platform.libc_ver())}


def build(src, out):
    """Always the CURRENT harness against the given library source."""
    flags = ["-OReleaseFast", f"-mcpu={CPU}", "-fstrip"]
    run("zig", "build-exe", *flags, "-lc", "--dep", "zkdb",
        f"-Mroot={ROOT / 'perf/harness.zig'}", *flags, f"-Mzkdb={src / 'root.zig'}",
        f"-femit-bin={out}")
    return out


def build_tree(tree, tmp):
    d = tmp / tree
    if not (d / "bin").exists():
        (d / "src").mkdir(parents=True, exist_ok=True)
        tar = subprocess.run(["git", "-C", ROOT, "archive", tree], capture_output=True)
        if tar.returncode:
            sys.exit(f"floor source {tree[:12]} is not in this clone (fetch full history)")
        subprocess.run(["tar", "-x", "-C", d / "src"], input=tar.stdout, check=True)
        build(d / "src", d / "bin")
    return d / "bin"


def counts(exe, case):
    def refs(iters):
        p = run(VALGRIND, "--tool=cachegrind", "--cache-sim=no",
                "--cachegrind-out-file=/dev/null", exe, "count", case, iters)
        return int(re.search(r"I\s+refs:\s+([\d,]+)", p.stderr)[1].replace(",", ""))
    calls, size = map(int, run(exe, "alloc", case).stdout.split())
    # difference of two runs removes process start-up and input generation
    return {"instructions": (refs(11) - refs(1)) // 10, "alloc_calls": calls, "alloc_bytes": size}


def wall(floor_exe, cur_exe, case):
    """Paired A/B on this machine, order shuffled within each pair."""
    pin = ["taskset", "-c", "0"] if shutil.which("taskset") else []
    ratios, lat = [], {}
    for _ in range(WALL_PAIRS):
        got = {}
        for name, exe in random.sample([("floor", floor_exe), ("cur", cur_exe)], 2):
            got[name] = list(map(int, run(*pin, exe, "time", case, SAMPLES[case]).stdout.split()))
        ratios.append(got["cur"][0] / got["floor"][0])
        lat.setdefault("p50", []).append(got["cur"][0])
        lat.setdefault("p99", []).append(got["cur"][2])
    return {"ratio": statistics.median(ratios),
            "slower": sum(r > 1 for r in ratios), "faster": sum(r < 1 for r in ratios),
            "p50": int(statistics.median(lat["p50"])), "p99": int(statistics.median(lat["p99"]))}


def reference(base):
    p = subprocess.run(["git", "-C", ROOT, "show", f"{base}:perf/baseline.json"],
                       capture_output=True, text=True)
    if p.returncode == 0:
        return json.loads(p.stdout), base
    if not BASELINE.exists():
        return {"env": environment(), "cases": {}}, "nothing"
    return json.loads(BASELINE.read_text()), "working copy (base has no floors yet)"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["check", "ratchet", "record", "calibrate"])
    ap.add_argument("--base", default="origin/main")
    ap.add_argument("--no-wall", action="store_true", help="counts only (partial gate)")
    args = ap.parse_args()
    env = environment()
    with tempfile.TemporaryDirectory() as t:
        tmp = Path(t)
        cur = build(ROOT / "src", tmp / "current")
        cases = run(cur, "cases").stdout.split()

        if args.cmd == "calibrate":
            other = build(ROOT / "src", tmp / "again")
            for c in cases:
                w, a, b = wall(other, cur, c), counts(other, c), counts(cur, c)
                print(f"{c:7} wall ratio {w['ratio']:.3f} ({w['slower']}/{WALL_PAIRS} slower)  "
                      f"instruction diff {b['instructions'] - a['instructions']}")
            return

        if args.cmd in ("record", "ratchet"):
            if subprocess.run(["git", "-C", ROOT, "diff", "--quiet", "HEAD", "--", "src"]).returncode:
                sys.exit("commit src/ first: a floor must point at committed source")
            tree = run("git", "-C", ROOT, "rev-parse", "HEAD:src").stdout.strip()

        if args.cmd == "record":
            data = json.loads(BASELINE.read_text()) if BASELINE.exists() else {"env": env, "cases": {}}
            if data["env"] != env:
                sys.exit("environment differs from the baseline's; do not mix floors")
            for c in [c for c in cases if c not in data["cases"]]:
                data["cases"][c] = {m: {"floor": v, "src": tree} for m, v in counts(cur, c).items()}
                data["cases"][c]["wall"] = {"src": tree}
                print("recorded", c)
            BASELINE.write_text(json.dumps(data, indent=2) + "\n")
            return

        ref, where = reference(args.base)
        mine = json.loads(BASELINE.read_text()) if BASELINE.exists() else ref
        exc = json.loads(EXCEPTIONS.read_text()) if EXCEPTIONS.exists() else []
        for e in exc:
            if not (e.get("reason") and e.get("approved_by")):
                sys.exit("every exception needs a reason and approved_by")

        def excepted(case, metric, value):
            for e in exc:
                if e["case"] == case and e["metric"] == metric:
                    limit = e["max_ratio"] if metric == "wall" else e["new_floor"] * (1 + TOL[metric])
                    if value <= limit:
                        return e
        failures, gains = [], []
        same_env = ref["env"] == env
        print(f"floors from: {where}")
        # a case the base has never seen takes its first floor from this branch
        for c, floors in mine["cases"].items():
            if c not in ref["cases"]:
                ref["cases"][c] = floors
                print(f"new case {c}: first floor comes from this branch, review it")
        if not same_env:
            print("environment changed: re-measuring floor sources with this toolchain")
        for c in sorted(set(cases) | set(ref["cases"])):
            if c not in cases or c not in ref["cases"]:
                failures.append(f"{c}: {'case was removed' if c not in cases else 'no floor, run record'}")
                continue
            now = counts(cur, c)
            for m, tol in TOL.items():
                floor = ref["cases"][c][m]["floor"]
                # a loosened floor in the branch's own file must be a named exception
                own = mine["cases"].get(c, {}).get(m, {}).get("floor", floor)
                if own > floor and not excepted(c, m, own):
                    failures.append(f"{c} {m}: baseline.json raised {floor} -> {own} with no exception")
                if not same_env:
                    old = counts(build_tree(ref["cases"][c][m]["src"], tmp), c)[m]
                    # a toolchain change must not hide a regression either
                    if old > floor * (1 + tol):
                        print(f"  note: toolchain alone moves {c} {m} {floor} -> {old}")
                    floor = old
                change = (now[m] - floor) / floor
                status = "ok"
                if now[m] > floor * (1 + tol):
                    e = excepted(c, m, now[m])
                    status = f"EXCEPTION ({e['reason']})" if e else "FAIL"
                    if e:
                        gains.append((c, m, now[m]))
                    else:
                        failures.append(f"{c} {m}: {now[m]} vs floor {floor} ({change:+.2%})")
                elif now[m] < floor * (1 - tol):
                    status = "better"
                    gains.append((c, m, now[m]))
                print(f"  {c:7} {m:13} {now[m]:>10}  floor {floor:>10}  {change:+7.2%}  {status}")
            if args.no_wall:
                continue
            w = wall(build_tree(ref["cases"][c]["wall"]["src"], tmp), cur, c)
            status = "ok"
            if w["ratio"] > 1 + WALL_LIMIT and w["slower"] >= WALL_AGREE:
                e = excepted(c, "wall", w["ratio"])
                status = f"EXCEPTION ({e['reason']})" if e else "FAIL"
                if e:
                    gains.append((c, "wall", None))
                else:
                    failures.append(f"{c} wall: {w['ratio']:.3f}x the floor build, "
                                    f"slower in {w['slower']}/{WALL_PAIRS} pairs")
            elif w["ratio"] < 1 - WALL_LIMIT and w["faster"] >= WALL_AGREE:
                status = "better"
                gains.append((c, "wall", None))
            print(f"  {c:7} wall ratio    {w['ratio']:10.3f}  pairs slower {w['slower']:>2}/{WALL_PAIRS}"
                  f"  p50 {w['p50']}ns p99 {w['p99']}ns  {status}")

        if args.no_wall:
            print("wall time NOT checked: this is a partial result")
        if failures:
            print("\nPERF GATE FAILED\n  " + "\n  ".join(failures))
            sys.exit(1)
        print("\nperf gate passed")
        if args.cmd == "ratchet":
            if not same_env:
                sys.exit("environment changed: review, then re-record floors by hand in one commit")
            data = ref
            for c, m, v in gains:
                if m == "wall":
                    data["cases"][c]["wall"] = {"src": tree}
                else:
                    data["cases"][c][m] = {"floor": v, "src": tree}
                print("new floor:", c, m, "" if v is None else v)
            BASELINE.write_text(json.dumps(data, indent=2) + "\n")


if __name__ == "__main__":
    main()

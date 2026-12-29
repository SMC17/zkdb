#!/usr/bin/env python3
"""Does the gate catch things? Plants regressions in a throwaway clone. The
first one is real: the join as it was before, copying the quote table."""
import subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OLD_AJ = "d50884b"  # main before the one-pass join
tmp = tempfile.TemporaryDirectory()
repo = Path(tmp.name) / "repo"
results = []


def git(*a):
    subprocess.run(["git", "-C", repo, *a], check=True, capture_output=True)


def expect(name, want_fail, *gate_args, must=""):
    p = subprocess.run([sys.executable, repo / "perf/gate.py", "check", "--base", "clean", *gate_args],
                       capture_output=True, text=True)
    out = p.stdout + p.stderr
    good = (p.returncode != 0) == want_fail and must in out
    results.append(good)
    print(f"{'ok ' if good else 'BAD'} {name}: gate {'failed' if p.returncode else 'passed'}")
    for line in out.splitlines():
        if line.rstrip().endswith("FAIL"):
            print("      " + line.strip())
    if not good:
        print(out)


def plant(old, new):
    f = repo / "src/asof.zig"
    text = f.read_text()
    assert text.count(old) == 1, f"planting point not found exactly once: {old!r}"
    f.write_text(text.replace(old, new))


subprocess.run(["git", "clone", "-q", ROOT, repo], check=True)
git("tag", "clean")
for i in range(3):
    expect(f"unchanged code, run {i + 1}", False)

git("checkout", "-q", OLD_AJ, "--", "src/asof.zig")
expect("the old join that copied the quote table", True, "--no-wall", must="instructions")
git("reset", "-q", "--hard", "clean")

POINT = "    var groups = try Groups.init(aa, sym_l);\n"
plant(POINT, POINT + "    std.mem.doNotOptimizeAway((try allocator.dupe(i64, ts_r)).ptr);\n")
# the copy is deliberately leaked inside the harness: only the gate matters here
expect("copy the quote times", True, "--no-wall", must="alloc_bytes")
git("reset", "-q", "--hard", "clean")

plant(POINT, "    var nap: std.os.linux.timespec = .{ .sec = 0, .nsec = 2_000_000 };\n"
             "    _ = std.os.linux.nanosleep(&nap, null);\n" + POINT)
expect("2 ms sleep per join", True, must="wall")

print(f"\n{sum(results)}/{len(results)} behaved as required")
sys.exit(0 if all(results) else 1)

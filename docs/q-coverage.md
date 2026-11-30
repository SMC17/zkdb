# q coverage

Which q verbs and functions zkdb implements, as of the commit that last changed this file. There are two ways in:

- **q text**, read by the lexer, parser and evaluator (`src/lex.zig`, `src/parse.zig`, `src/eval.zig`) and used by the REPL (`zig build repl`).
- **Zig functions** with q names (`aj`, `wj`, `select` and so on), called from Zig. These do not take q text.

## Status

| Status | Means |
|---|---|
| implemented | Gives q's result for every atom and vector type the REPL can build: long, float, boolean atom, symbol |
| partial | Works for some types or shapes. The note says which, and where the result differs from q |
| not yet | Returns an error from q text, or exists only as a Zig function |

The "Test" column names the `zig build test` test that exercises the entry. A test marked *Zig only* calls the Zig function directly and does not go through q text. "None" means no test covers it; the result in the "Observed" column comes from the probe below.

## Reproduce

Every "Observed" result is a line of [`q-probe.q`](q-probe.q) run through the REPL. The recorded output is [`q-probe.expected`](q-probe.expected).

```sh
zig build
./zig-out/bin/zkdb-repl < docs/q-probe.q | diff docs/q-probe.expected -
```

No output from `diff` means this page still matches the code. Recorded on Zig 0.16.0, Linux x86_64.

## Literals and assignment

| q | Status | Observed | Note | Test |
|---|---|---|---|---|
| long atom and vector | implemented | `42`, `1 2 3` | | `parse integer atom`, `parse vector` |
| float atom and vector | implemented | `1.5` | | `lex float`, `eval avg float vector` |
| boolean atom | implemented | `1b` | | None |
| boolean vector | not yet | `101b` gives `1b` | Read as a single boolean | None |
| symbol atom and vector | implemented | `` `a`b`c `` gives `` `a `b `c `` | | `lex symbols` |
| string | partial | `"abc"` gives `<KC>` | Parsed and stored; printed only as its type | None |
| int, real, timestamp, date, time literals | not yet | | The K types exist; the lexer has no suffixes for them | None |
| `:` assign | implemented | `x: 1 2 3` | | `eval assign and recall`, `parse assign` |
| `x[i]` index | not yet | `x[1]` gives `UnsupportedVerb` | Parsed, not evaluated | None |

## Verbs

| q | Status | Observed | Note | Test |
|---|---|---|---|---|
| `+` add | partial | `1 2 3 + 4 5 6` gives `5 7 9`; `10 + 1 2 3` gives `TypeMismatch` | Atom with atom (long and float mixed), and vector with an atom or vector of the same type. Atom on the left of a vector, and mixed long and float vectors, are refused | `eval 2 + 3 * 4 = 14`; `kAdd vectors` (Zig only) |
| `-` subtract | partial | `5 - 2` gives `3`; `1 2 3 - 1` gives `UnsupportedVerb`; `5-2` gives `5 -2` | Atoms only. Without spaces, `5-2` is read as the vector `5 -2`, not as a subtraction | None |
| `-` negate, `neg` | implemented | `- 1 2 3` gives `-1 -2 -3` | | None |
| `*` multiply | partial | `1 2 3 * 2` gives `2 4 6`; `2 * 1 2 3` and `1 2 3 * 1 2 3` give `TypeMismatch` | Atoms; long vector times long atom; float vector times float atom or vector | `eval 2 + 3 * 4 = 14` |
| `*` first | partial | `* 1 2 3` gives `1` | Long and float vectors. An empty vector gives `0` where q gives a null | None |
| `%` divide | partial | `7 % 2` gives `3.5`; `1 % 0` gives `DivisionByZero`; `1 2 3 % 2` gives `UnsupportedVerb` | Atoms of the same type only. q returns `0w` for `1 % 0` | None |
| `&` min | partial | `3 & 5` gives `3`; `3.0 & 5.0` gives `UnsupportedVerb` | Long atoms only | None |
| `&` monadic | partial | `& 3 1 2` gives `1` | **Differs from q:** computes the minimum. In q, monadic `&` is `where` | None |
| `\|` max | partial | `3 \| 5` gives `5` | Long atoms only | None |
| `\|` monadic | partial | `\| 3 1 2` gives `3` | **Differs from q:** computes the maximum. In q, monadic `\|` is `reverse` | None |
| `=` equal | partial | `3 = 3` gives `1b`; `1 2 3 = 2` gives `UnsupportedVerb` | Atoms of the same type only | None |
| `<` `>` | partial | `3 < 5` gives `1b` | Atoms of the same type only | None |
| `<>` `<=` `>=` | not yet | `3 <> 5` gives `UnsupportedVerb` | | None |
| `~` match | not yet | | | None |
| `#` count | partial | `# 1 2 3` gives `3`; `# 5` gives `0` | **Differs from q:** the count of an atom is 1 | `eval count takes` |
| `#` take | partial | `5 # 1 2 3` gives `1 2 3 1 2`; `-2 # 1 2 3` gives an empty vector | Long count on long or float vectors. A negative count gives an empty vector where q takes from the end. Taking from an empty vector panics (see below) | None |
| `,` join | partial | `1 2 3 , 4 5` gives `1 2 3 4 5`; `1 , 2` gives `UnsupportedVerb` | Long vectors only | None |
| `!` `?` `@` `$` `.` | not yet | | | None |
| `_` drop, floor | not yet | `2 _ 1 2 3` gives `2` | `_` is read as part of a name, and the rest of the line is dropped without an error | None |
| `^` fill | not yet | `0 ^ 1 2` gives `UnsupportedVerb` | `verbs.kFill` fills NaN in a float vector from Zig | `kFill NaN` (Zig only) |

## Named functions

| q | Status | Observed | Note | Test |
|---|---|---|---|---|
| `sum` | partial | `sum 1 2 3` gives `6`; `sum 5` gives `TypeMismatch` | Long and float vectors (also int and real vectors from Zig). Atoms are refused | `eval sum vector`; `kSum long vector` (Zig only) |
| `avg` | partial | `avg 1 2 3` gives `2` | Vectors only; result is a float | `eval avg float vector`; `kAvg float vector` (Zig only) |
| `min`, `max` | partial | `min 3 1 2` gives `1`; `min 5` gives `TypeMismatch` | Vectors only | `min max i32` (Zig only, the SIMD kernel) |
| `count` | partial | `count 1 2 3` gives `3`; `count 5` gives `0` | **Differs from q:** the count of an atom is 1 | None |
| `var`, `dev` | partial | `var 1.0 2.0 3.0 4.0` gives `1.6666666666666667`; `var 1 2 3 4` gives `TypeMismatch` | Float vectors only. **Differs from q:** these are sample variance and deviation (divide by n-1), which q calls `svar` and `sdev`. q's `var` gives `1.25` here | `kVar and kDev` (Zig only) |
| `prd` | not yet | `prd 1 2 3 4` gives `10` | **Wrong:** returns the sum. `vector.prd` exists but is not wired in | None |
| `abs` | partial | `abs -3` gives `3`; `abs -1 2` gives `TypeMismatch` | Atoms only | None |
| `first`, `last`, `til`, `reverse`, `distinct`, `where`, `asc`, `desc`, `sums`, `prds`, `mins`, `maxs`, `deltas`, `med`, `string`, `key`, `value`, `cols`, `meta` | not yet | `first 1 2 3` gives `UnknownName` | | None |

## Adverbs, functions and queries

| q | Status | Observed | Note | Test |
|---|---|---|---|---|
| `'` `/` `\` `':` `/:` `\:` | not yet | `+/ 1 2 3` gives a parse error | The lexer reads them; the parser does not | None |
| `{...}` lambda | not yet | `f: {x + 1}` gives `0`; `f 3` gives `UnsupportedVerb` | Parsed, then discarded; it cannot be called | None |
| `select` | partial | `select from t` gives `UnsupportedVerb` | Parsed from q text but not evaluated. From Zig, `query.selectFrom` takes typed predicates (`>`, `<`, `=` on long and float columns, `=` on symbol columns), joined with AND; no `by` | `select with predicate` (Zig only) |
| `delete` | partial | | Same: from Zig only, as `query.deleteFrom` | `delete with predicate` (Zig only) |
| `update`, `exec` | not yet | | | None |
| `aj` | partial | | Zig only: `asof.aj` takes symbol and time columns and returns right-row indices, not a joined table | `aj keyed by symbol` (Zig only) |
| `aj0` | partial | | Zig only: `asof.aj0` is an unkeyed asof join on pre-sorted times, returning indices. It is not q's `aj0`, which differs from `aj` in which time column it keeps | `aj0 simple` (Zig only) |
| `wj`, `wj1` | partial | | Zig only: `wj.wjAgg` aggregates right rows of the same symbol with time in `[t - w, t]` (sum, avg, first, last, count, min, max), and `asof.wjCount` counts them. One aggregate per call, returned as a column | `wjSumF64 basic`, `wjAvgF64 basic`, `wjLastF64 basic`, `wjCount window join` (Zig only) |
| `lj`, `ij`, `uj`, `ej`, `pj` | not yet | | | None |

## Known crash

Taking from an empty vector panics with an integer division by zero and ends the REPL:

```sh
printf 'y: 0 # 1 2 3\n3 # y\n' | ./zig-out/bin/zkdb-repl   # exits 134
```

It is left out of `q-probe.q` because it would stop the probe.

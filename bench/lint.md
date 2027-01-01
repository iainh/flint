# Flint 0.21.0 lint results

On the compiler project, **median repair time rose from 100 to 126 ms in Zig and from 125 to 155 ms in Flint** between 0.20 and 0.21. Both servers now reuse lint results. The compiler still has 25 default warnings, so the bootstrap suite tests lint behaviour without denying all warnings.

Both compilers produced identical JSON diagnostics on the compiler and all seven examples. The cold runs used optimized builds on the same machine with 279f684 as the baseline. The warm runs compare successive versions on each version’s own compiler sources, so they include changes in project size as well as lint costs.

## Findings by rule

`flint lint --warn pedantic` and `front lint --warn pedantic`:

| Project | `discarded_result` | `unused_import` | `wildcard_variant` | Other rules |
| --- | ---: | ---: | ---: | ---: |
| Self-hosted compiler | 23 | 2 | 30 | 0 |
| Standard library (27 modules, self-hosted rules) | 0 | 0 | 0 | 0 |
| Each of the 7 examples (`clock` with `--lib`) | 0 | 0 | 0 | 0 |

With the default rules only, the compiler reports the 25 `discarded_result` and `unused_import` warnings and exits with status 0.

## Every compiler finding is deliberate or real

- The 23 `discarded_result` findings are best-effort filesystem calls: 15 in `link.fl`, 7 in `build_cache.fl` and 1 in `cimport.fl`. They are `fs.remove` and `fs.close` during cleanup, `fs.mkdir` for a directory that may already exist, and one cache store whose failure only costs a later rebuild. None hides a bug, but each is indistinguishable from a forgotten error without `let _ =`. The rule stays at `warn`; writing `let _ =` at these 23 sites would make the intent explicit.
- Both `unused_import` findings are real: `flint/string` in `actions.fl` and `flint/result` in `fmt.fl`.
- The 30 `wildcard_variant` findings are catch-all arms. A new constructor may legitimately use the fallback, so the rule stays opt-in.

## The library audit caught two false positives

The [audit driver](lint_stdlib.fl) loads the standard library with the self-hosted compiler's own loader, checks its bodies and runs syntax and typed rules with `pedantic` enabled. It excludes the synthetic built-ins. Ordinary projects cannot declare the library's intrinsic functions or use the reserved `flint/` namespace.

The first run flagged the private `Branch` fallback in both `bytes_tree.to_bit_array` and `string_tree.to_string`. Both types are opaque. The rule now skips opaque types even in their defining module. It also skips matches with guards or partial payloads, even when a later arm covers the rest of that variant. The second run reported zero findings in 27 modules.

From the repository root, with `zig-out/bin/flint` built:

```sh
project=$(mktemp -d)
cp -R compiler/src compiler/flint.toml "$project/"
cp bench/lint_stdlib.fl "$project/src/main.fl"
flint="$PWD/zig-out/bin/flint"
(cd "$project" && "$flint" build) && "$project/build/front"
```

## Four candidate rules stay disabled

| Candidate | Evidence and exceptions |
| --- | --- |
| Library panics | The 27 library modules contain no explicit `panic` and 13 `let assert` bindings outside comments. Treating both as equivalent would flag internal invariants such as `list.sort_prefix` consuming a known non-empty prefix. A future rule should distinguish public input validation from internal invariants. |
| Check then assert | `uri.cut` finds an ASCII delimiter and then asserts that two byte slices are valid UTF-8. The checks establish different facts. Require the same operation and unchanged inputs, and exclude repeated reads with effects. |
| Redundant matches | `result.try_recover` reconstructs `Ok(x)` but changes the error type through a callback. Matching one unchanged arm is insufficient. Require all arms to return the original value and preserve evaluation and guard effects. |
| Naming conventions | All 431 public library function names and 19 public type names match lower snake case and upper camel case respectively. That corpus shows no mistakes for a default rule to catch. Exempt foreign names, exported ABI spellings and generated declarations. |

None of these observations measures allocation or runtime savings. They do not justify a performance rewrite or an assumption about callback purity or collection reuse.

## Cold lint costs the same as check

Median of five runs from the command line, with the peak RSS of those runs. The compiler project has 61 modules; the generated project has 257 modules and 16,641 lines.

| Project and command | Baseline check | Check | Lint |
| --- | ---: | ---: | ---: |
| Compiler, `flint` | 378 ms, 171 MB | 375 ms, 171 MB | 363 ms, 172 MB |
| Compiler, `front` | 1,424 ms, 67 MB | 1,309 ms, 67 MB | 1,444 ms, 67 MB |
| Generated, `flint` | 170 ms, 115 MB | 159 ms, 115 MB | 193 ms, 118 MB |
| Generated, `front` | 877 ms, 60 MB | 970 ms, 60 MB | 930 ms, 61 MB |

The first version of `front lint` took 23.5 s on the generated project because it filtered every checked function for each module. It now indexes them once.

## Both servers reuse lint results across edits

[Editor benchmark](editor.py), [0.20](editor.md) → 0.21, on x86-64 Linux with Zig 0.17.1 ReleaseFast and a self-built stage 2 `front`. Each timing uses 20 samples after warm-up, in milliseconds. Peak RSS is the maximum across sessions. Diagnostic times include publishing lint findings.

| Project and server | Repair median | Repair p95 | Error median | Unchanged median | Peak RSS (KiB) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Receipt, Zig | 5.20 → 5.09 | 5.65 → 6.17 | 1.73 → 1.69 | 5.24 → 4.95 | 17,908 → 18,344 |
| Receipt, Flint | 2.22 → 2.11 | 2.60 → 2.44 | 2.12 → 1.76 | 2.34 → 2.24 | 17,928 → 18,808 |
| Compiler, Zig | 99.65 → 126.16 | 112.32 → 146.47 | 38.45 → 52.65 | 92.02 → 118.89 | 282,224 → 297,068 |
| Compiler, Flint | 124.59 → 154.58 | 131.22 → 220.64 | 30.94 → 40.44 | 124.55 → 144.45 | 141,208 → 153,884 |
| Generated, Zig | 49.49 → 60.31 | 53.30 → 77.02 | 24.17 → 33.49 | 52.48 → 63.23 | 192,700 → 190,616 |
| Generated, Flint | 47.64 → 62.41 | 51.62 → 77.07 | 7.13 → 16.41 | 51.25 → 56.65 | 168,128 → 169,752 |

Zig reuses typed facts alongside cached checks. Flint keeps syntax and typed findings separately so a type error can clear typed warnings without losing syntax warnings. The generated project has the same sources in both runs. Its median repair cost grew by 11 ms in Zig and 15 ms in Flint.

Ordinary lint runs report only project sources under `src/`. The library audit above runs separately. Both servers offer [the same edits as the CLI](../LINT.md#use-lint-in-an-editor), but the benchmark measures diagnostics, not the time to apply a fix.

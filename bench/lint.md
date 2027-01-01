# Flint 0.21.0 lint results

A cold `flint lint` costs about the same as `flint check` in both compilers, but **lint makes warm editor checks on large projects two to four times slower**. On the compiler project, Zig's median repair rose from 100 to 277 ms and Flint's from 127 to 430 ms. Small projects barely change. Warnings should not become a CI gate until the compiler's 25 default warnings are resolved, and editors need incremental lint first.

The timing runs used optimized builds of both compilers on the same orb. The baseline is 279f684 plus the orb setup, built the same way. We repeated the findings audit after integrating the 0.20 editor changes. Both compilers report identical IDs, levels, paths and ranges on the compiler and examples.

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

## Warm edits slow down with lint on large projects

Matched runs of the [editor benchmark](editor.py), baseline → lint, in milliseconds. Both language servers now lint every check. The benchmark ignores lint diagnostics when it asserts the compiler result, but their time is included.

| Project and server | Repair median | Repair p95 | Error median | Unchanged median | Peak RSS (KiB) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Receipt, Zig | 4.46 → 6.86 | 5.09 → 7.12 | 1.58 → 3.19 | 4.26 → 6.49 | 17,776 → 18,224 |
| Receipt, Flint | 1.87 → 2.42 | 2.07 → 2.69 | 1.80 → 1.76 | 2.01 → 2.40 | 17,888 → 17,948 |
| Compiler, Zig | 99.53 → 276.72 | 118.06 → 332.34 | 40.49 → 173.18 | 95.74 → 274.39 | 292,212 → 277,224 |
| Compiler, Flint | 127.31 → 430.19 | 144.79 → 451.43 | 35.95 → 34.05 | 142.63 → 449.77 | 142,700 → 147,108 |
| Generated, Zig | 47.76 → 94.76 | 70.01 → 103.99 | 22.55 → 51.99 | 48.14 → 100.28 | 191,164 → 186,488 |
| Generated, Flint | 46.07 → 182.00 | 55.49 → 202.53 | 6.75 → 7.95 | 51.25 → 180.72 | 147,900 → 147,552 |

The Zig server gives up its incremental specialization path whenever lint is on, because typed facts are collected while the checker infers each body and cached bodies skip inference. It also pays for this after a type error. The Flint server reruns every rule over every active module after each successful check; it skips lint after an error, so its error latency is unchanged. Navigation, completion and rename latency did not change.

## Unsupported and unmeasured cases

- Lint does not report standard library or dependency modules, only project sources under `src/`.
- Both servers lint the whole project on each check. Caching typed facts per function in Zig and findings per unchanged module in Flint should remove most of the warm cost.
- Only **Remove unused import** in `flint lsp` shares the `--fix` edit. The inferred annotation action still uses the older refactoring, and `front --lsp` offers no lint actions.

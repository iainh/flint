# Gleam compatibility

Both compilers cover **19/19 focused examples and 61/63 tour behaviours** for 0.20.0. They run 59 complete lessons and the portable fallback in lesson 63. They prove lesson 60’s assertion false during checking. Lessons 61 and 62 require a foreign runtime.

`zig build test` runs the [offline suite](tests/gleam.py) with Zig and the stage 3 Flint compiler. `zig build test-arm64` runs the same corpus cross-compiled for `aarch64-linux-musl` under `qemu-aarch64`. Run `python3 tests/gleam.py zig-out/bin/flint [--release] [--arm64]` or `python3 tests/gleam.py compiler/build/front --front` for one target. Neither needs Gleam or a network connection.

## 0.20.0 release verification matrix

| Target / compiler | Focused examples | Tour executed | Compile-time proven | Foreign-only rejected | Failures |
|---|---:|---:|---:|---:|---:|
| `flint` x86-64 development | 19/19 | 60/60 | 1 (`60_bool_assert`) | 2 (`61`, `62`) | 0 |
| `flint` x86-64 release (`--release`) | 19/19 | 60/60 | 1 (`60_bool_assert`) | 2 (`61`, `62`) | 0 |
| `flint` ARM64 development (GNU/Linux, QEMU) | 19/19 | 60/60 | 1 (`60_bool_assert`) | 2 (`61`, `62`) | 0 |
| `flint` ARM64 static release (`--arm64`, QEMU) | 19/19 | 60/60 | 1 (`60_bool_assert`) | 2 (`61`, `62`) | 0 |
| Self-hosted stage 3 `front` x86-64 release | 19/19 | 60/60 | 1 (`60_bool_assert`) | 2 (`61`, `62`) | 0 |
| Self-hosted `front` ARM64 static release (`--front --arm64`, QEMU) | 19/19 | 60/60 | 1 (`60_bool_assert`) | 2 (`61`, `62`) | 0 |

Native boundaries and explicit exceptions:
- `--arm64` selects a static `aarch64-linux-musl` release build. Development builds target the host. For the ARM64 development run, we built the compiler with `zig build -Dtarget=aarch64-linux-gnu -Doptimize=fast`, ran it under `qemu-aarch64 -L /usr/aarch64-linux-gnu` with `aarch64-linux-gnu-gcc` as `cc`, then ran each generated program under the same emulator.
- Lessons 61 (`61_externals`) and 62 (`62_multi_target_externals`) declare Erlang/JavaScript externals and are rejected as expected; lesson 63 (`63_external_gleam_fallbacks`) rejects `@external` and passes when exercising its portable Flint body.
- Lesson 60 (`60_bool_assert`) is proven false during checking (`src/lesson.fl:8:3: assertion is always false`) rather than failing at runtime.
- `flint interpret` evaluates the portable standard-library suite and deterministic tour lessons without linking; `28_deprecations` also prints its compile-time deprecation warning to stderr.
- Both compilers passed `receipt`, `batch`, `directory`, `sales`, `lookup`, `clock` and `tiles` on x86-64 Linux. The `tiles` window test used raylib 5.5 and Xvfb (`zig build test-tiles`).

| Check | What must match |
|---|---|
| Syntax | [Parser probes](tests/bootstrap.py) use the formatter to isolate parsing from name resolution. Invalid literals, bindings and spreads must fail at the expected source location. |
| Types | A separately compiled client constrains the inferred result of each lesson. A four-module shipping project checks generic functions across imports and rejects three incorrectly typed clients. |
| Execution | The client calls each portable `main` once, or exercises the public functions and constants of lessons 27 and 46. It prints the result with `echo`. We check both output streams and exit status against [pinned outcomes](tests/tour/expected.json). |
| Diagnostics | Lessons 57–59 exercise native failure messages and status 70. Lesson 60 must fail during checking with `assertion is always false` at line 8, column 3. |
| Library | [Seven clients](tests/bootstrap.py) exercise the [portable library](#portable-standard-library) independently of the tour. |

Prefer an earlier diagnostic when Flint can prove the error. For example, a catch-all pattern makes the next arm unreachable. Add a guard and that proof no longer holds. The [paired test](tests/bootstrap.py) checks the rejection, then runs the guarded version with both inputs. When a new proof moves a failure to compile time, pin its diagnostic and keep a dynamic case for runtime coverage. An unrelated build error never counts as a pass.

The reference is Gleam 1.20.0 on JavaScript with `gleam_stdlib` 1.3.2. We have not run the tour on Erlang. Lesson 61 calls JavaScript’s `Date`; lesson 62 selects either that implementation or Erlang’s `calendar.local_time`. Lesson 63 selects Erlang’s `lists.reverse` or a portable recursive body on JavaScript. Flint rejects all three foreign declarations, then runs lesson 63 again without its `@external` line. Flint loads only `.fl` files.

## Additional execution comparisons

Before pinning the suite, we compared stdout and stderr separately from the return value. *Ints*, *Bools*, *Pipelines*, *List module* and *Result module* matched after stripping terminal colours and normalizing the filename extension.

*Case expressions*, *Multiple subjects* and *Alternative patterns* use `int.random`. In 100 runs per lesson per compiler, every draw was in range, every possible input occurred and each branch printed the expected message.

Imports, annotations, aliases and constants brought another 11 lessons into the accepted set. Both compilers matched Gleam’s output for *Modules*, *Unqualified imports*, *Discard patterns*, *Type annotations*, *Type imports*, *Type aliases*, *Generic functions*, *Generic custom types*, *Use* and *Option module*, including the record labels printed by `echo`. We added a caller to inspect the two constants in *Generic custom types*. Each compiler produced valid output in 50 runs of *Variable patterns*.

Labelled arguments and records added seven lessons. Both compilers matched Gleam’s output for *Labelled arguments*, *Records*, *Record accessors*, *Record pattern matching* and *Record updates*. In 100 runs each of *List patterns* and *Results* per compiler, every message matched the generated list and each purchase returned a valid success or error.

Both compilers matched Gleam’s output for *Floats*, *Number formats*, *Equality*, *Constants*, *Label shorthand syntax* and *Tuples*. Flint uses signed 64-bit integers and binary64 floats. It rejects equality on functions and native handles, including inside data structures. It compares `Bytes` by content. The compiler limits comparison layouts to 64 levels and 4,096 bytes. These limits apply to the type description, not the length of a list or recursive value.

Both compilers matched Gleam’s output for *Strings*, *Deprecations* and *Opaque types*. The *Bool assert* and *Let assert* programs intentionally fail at the same source lines as Gleam. Flint catches the former before execution. The latter reports the failing expression and optional message and exits with status 70.

*Dict module* produced the same key-value pairs as Gleam before and after the edits, in a different order. *Todo* and *Panic* printed the same preceding output and failed with the same messages on lines 2 and 13 respectively. Both Flint compilers warn about each `todo` and exit with status 70 when the program reaches either expression.

Both compilers matched Gleam’s output for *Bit arrays*. The [shared native tests](tests/bit_arrays.fl) also cover unaligned reads, signed fields with dynamic sizes, floating-point formats, UTF encodings and malformed inputs. Integer reads retain the low 64 bits. The [binary library tests](tests/stdlib_binary.fl) cover base16, base64, URL-safe base64, ordering and byte padding.

For a source-acceptance audit of a separate upstream checkout, append `--tour ../language-tour` to either command. That mode imports each lesson without running it. It counts lesson 63 as a rejection.

## Language semantics

Flint rejects [provably false checks](tests/bootstrap.py) earlier than Gleam. The [Zig](src/specialize.zig) and [Flint](compiler/src/proof.fl) checkers track local integers, booleans, strings and whether a list is empty. They check literal list and tuple patterns recursively, including string prefixes. They report the assertion, `let assert` or `if` that cannot succeed, even if a caller might never reach it.

For lesson 60’s `assert add(2, 2) == 5`, both checkers substitute the arguments into the helper’s body. They can follow nested direct calls across project modules and simple `let` bindings. They never execute user code. Recursion, indirect calls, effects such as printing, floating-point arithmetic and exhausted proof budgets can leave the result unknown.

Different variants cannot match, even through an alias or inside a narrowed case arm. Equal tags alone say nothing about the fields. Successful assertions and guards constrain signed integer ranges: after `n >= 2 && n < 8`, `assert n + 3 < 5` cannot succeed. A disjunction does not establish either bound on its own. If an intermediate might overflow, the checker drops that arithmetic result. These proofs leave runtime evaluation order and checks intact.

The [entry point tests](tests/bootstrap.py) run programs returning integers, generic lists, closures and owned data. A public `main` takes no arguments. The launcher discards its result and returns success unless the program calls `process.set_exit_status` or fails. Calling `main()` from Flint still returns its value.

The [call tests](tests/semantics_calls.fl) trace argument evaluation across captures, pipes and returned functions. They also exercise nested `use` callbacks that can escape, run repeatedly or never run. The [pattern tests](tests/semantics_patterns.fl) cover prefix and whole-string bindings, guard failure, shadowing and named discards. Flint rejects unreachable arms that Gleam reports as warnings.

Both editors show `////` module docs and `///` declaration docs on hover. `@internal` requires a public declaration and leaves it accessible to other modules in the project. Flint has no external package boundary to enforce.

## Portable standard library

All 353 public functions in the 19 modules of `gleam_stdlib` 1.3.2 have `flint/` counterparts with matching names, argument counts and labels. The [bootstrap test](tests/bootstrap.py) builds seven clients together and runs the same assertions through both native compilers and the interpreter. These checks sample behaviour; they don’t prove equivalence for every input.

- [Dynamic values](src/dynamic.fl) carry explicit tags. `1` and `1.0` stay distinct, as do strings and bit arrays. Construct values with `dynamic.int`, `dynamic.properties` and the other typed builders.
- Five [decoder](src/dynamic/decode.fl) signatures narrow generic keys to strings: `field`, `optional_field`, `subfield`, `at` and `optionally_at`. In `decode.at(["ages", "1"], decode.int)`, `"1"` selects the second list or array element, or the literal key `"1"` in a dictionary. Use `decode.dict` for non-string keys.
- [Strings](src/string.fl) use UTF-8 code units. `code_unit_size` counts bytes, whereas `length` and `slice` count extended grapheme clusters. Casing uses Unicode 17 default mappings without locale-specific rules.
- [URI](src/uri.fl) query escaping follows the JavaScript reference. Parsing separates host and port but does not validate every IP address. Native programs use Flint’s C interface for foreign calls.

## Historical audit: Flint 0.19.4

Flint 0.19.4 accepted **five of 63 complete lessons** from the [Gleam language tour](https://tour.gleam.run/everything/) after adapting standard library imports and public signatures. Gleam 1.20.0 accepted all 63 originals. Flint passed *Hello world*, *Type checking*, *Assignments*, *Documentation comments* and *Standard library package*.

The 58 rejected lessons don’t represent 58 missing features. For example, Flint accepts recursive functions, but the recursion lesson stops at `echo`. That was the first diagnostic in 14 lessons.

## The historical audit used two adaptations

1. In 26 lessons, the runner changes `import gleam/` to `import flint/`. It preserves function names and calls, so a missing API still counts as a gap. For example, `list.fold` checks, but `list.filter` and `result.map` don’t.
2. The runner uses `gleam export package-interface` to fill in missing public return types on 61 `main` functions and two helpers. The tour already annotates public parameters. Only 13 of the 63 missing return types are `Nil`.

The runner checks each lesson as an imported module with a separate Flint entry point. It leaves function bodies, existing signatures, strings and comments alone. Diagnostic locations refer to the adapted source.

## The six chapters cover 63 lessons

The audit found **20 shared topics, 17 partial matches, 23 gaps and 3 target differences**. Each row assesses the lesson topic separately from the complete example. The links open the live lessons. The [pinned source](https://github.com/gleam-lang/language-tour/tree/c033cc1fd8dbcad321e94011fa8faf5346fb5395/src/content) defines this audit.

- **Shared** means both checkers accept the central construct in isolation or after removing unrelated obstacles. It does not promise identical execution, warnings or tooling.
- **Partial** means Flint supports part of the lesson but rejects a demonstrated form or lacks a related API.
- **Gap** means Flint rejects the central form or lacks the module shown.
- **Different** means the lesson depends on a different runtime or foreign interface. These rows need a design decision before treating them as implementation tasks.

### Basics: imports and annotations affect even small programs

| # | Lesson | Topic | Evidence or boundary |
|---:|---|---|---|
| 1 | [Hello world](https://tour.gleam.run/basics/hello-world) | Shared | `io.println` accepts the greeting. |
| 2 | [Modules](https://tour.gleam.run/basics/modules) | Partial | Qualified calls work. `import flint/string as text` fails at `as`. |
| 3 | [Unqualified imports](https://tour.gleam.run/basics/unqualified-imports) | Gap | The parser rejects `import flint/io.{println}`. |
| 4 | [Type checking](https://tour.gleam.run/basics/type-checking) | Shared | The lesson passes. Uncommenting `io.println(4)` produces `expected String, got Int`. |
| 5 | [Ints](https://tour.gleam.run/basics/ints) | Partial | Integer arithmetic checks. Flint uses checked signed 64-bit arithmetic, unlike Gleam's target-dependent integers. See [arithmetic tests](tests/arithmetic.py). |
| 6 | [Floats](https://tour.gleam.run/basics/floats) | Gap | The floating-point expression `1.0 +. 2.0` fails to parse. |
| 7 | [Number formats](https://tour.gleam.run/basics/number-formats) | Gap | Separate tests rejected `1_000`, `0b101`, `0o10` and `0xff`. |
| 8 | [Equality](https://tour.gleam.run/basics/equality) | Partial | Integer and string comparisons check. `[1] == [1]` fails type checking. Gleam defines structural equality. |
| 9 | [Strings](https://tour.gleam.run/basics/strings) | Partial | UTF-8 and multiline literals check. `\u{1F600}` and `<>` fail. Flint provides [string.concat](src/string.fl). |
| 10 | [Bools](https://tour.gleam.run/basics/bools) | Partial | `True` and `False` work in `case`. Flint rejects `&&`, `\|\|` and `!`. The first two must short-circuit in Gleam. |
| 11 | [Assignments](https://tour.gleam.run/basics/assignments) | Shared | Rebinding `x` after assigning `y = x` checks. The adapted lesson passes. |
| 12 | [Discard patterns](https://tour.gleam.run/basics/discard-patterns) | Partial | `_score` checks with a following expression. Flint rejects a block ending in `let`. |
| 13 | [Type annotations](https://tour.gleam.run/basics/type-annotations) | Partial | Function signatures accept annotations. Local `let n: Int = 1` fails at `:`. |
| 14 | [Type imports](https://tour.gleam.run/basics/type-imports) | Partial | Qualified types work. Selective `.{type StringTree}` imports do not. |
| 15 | [Type aliases](https://tour.gleam.run/basics/type-aliases) | Gap | `type Number = Int` expects a constructor block instead. |
| 16 | [Blocks](https://tour.gleam.run/basics/blocks) | Shared | A block can contain bindings and supply a value in an arithmetic expression. |
| 17 | [Lists](https://tour.gleam.run/basics/lists) | Shared | List literals, `[1, ..xs]` and fixed-length patterns check. |
| 18 | [Constants](https://tour.gleam.run/basics/constants) | Gap | Flint rejects module-level `const`. |

### Functions: higher-order calls work, but labels and captures differ

| # | Lesson | Topic | Evidence or boundary |
|---:|---|---|---|
| 19 | [Functions](https://tour.gleam.run/functions/functions) | Shared | Typed definitions and positional calls check. |
| 20 | [Higher order functions](https://tour.gleam.run/functions/higher-order-functions) | Shared | Passing a named function and applying it twice checks. |
| 21 | [Anonymous functions](https://tour.gleam.run/functions/anonymous-functions) | Shared | A closure can capture a local and be called later. |
| 22 | [Function captures](https://tour.gleam.run/functions/function-captures) | Gap | `add(1, _)` treats `_` as an unknown name. `fn(x) { add(1, x) }` works. |
| 23 | [Generic functions](https://tour.gleam.run/functions/generic-functions) | Shared | One generic `twice` checks at both `Int` and `String`. The lesson also uses `<>`. |
| 24 | [Pipelines](https://tour.gleam.run/functions/pipelines) | Partial | First-argument pipes work. Placeholder-based argument reordering and `string.drop_start` do not. |
| 25 | [Labelled arguments](https://tour.gleam.run/functions/labelled-arguments) | Gap | General declaration labels and reordered calls fail. The [parser](src/parser.zig) handles `concurrency:` specially for task calls. |
| 26 | [Label shorthand syntax](https://tour.gleam.run/functions/label-shorthand-syntax) | Gap | `Item(n:)` fails even without the lesson's floating-point expressions. |
| 27 | [Documentation comments](https://tour.gleam.run/functions/documentation-comments) | Shared | The entire module checks unchanged. This does not verify extraction of `///` or `////` documentation. |
| 28 | [Deprecations](https://tour.gleam.run/functions/deprecations) | Gap | Flint rejects `@deprecated`. |

### Flow control: the main gaps are in pattern matching

| # | Lesson | Topic | Evidence or boundary |
|---:|---|---|---|
| 29 | [Case expressions](https://tour.gleam.run/flow-control/case-expressions) | Shared | Literal branches and a fallback check. The adapted lesson needs `int.random`. |
| 30 | [Variable patterns](https://tour.gleam.run/flow-control/variable-patterns) | Shared | A branch can bind and return the matched value. The lesson's `<>` fails separately. |
| 31 | [String patterns](https://tour.gleam.run/flow-control/string-patterns) | Partial | Literal patterns work. `"GET " <> path` cannot bind a suffix. |
| 32 | [List patterns](https://tour.gleam.run/flow-control/list-patterns) | Partial | `[1, ..rest]` checks, but `[1, ..]` requires a name. |
| 33 | [Recursion](https://tour.gleam.run/flow-control/recursion) | Shared | A recursive factorial with multiplication after the call checks. |
| 34 | [Tail calls](https://tour.gleam.run/flow-control/tail-calls) | Shared | The accumulator example's direct self-recursion checks. Flint's [tail-call pass](src/tail.zig) targets direct self-calls. |
| 35 | [List recursion](https://tour.gleam.run/flow-control/list-recursion) | Shared | Matching `[]` and `[x, ..rest]` and summing with an accumulator checks. |
| 36 | [Multiple subjects](https://tour.gleam.run/flow-control/multiple-subjects) | Gap | `case x, y` fails at the comma. |
| 37 | [Alternative patterns](https://tour.gleam.run/flow-control/alternative-patterns) | Gap | `1 \| 2 -> …` fails because the lexer expects a pipe operator. |
| 38 | [Pattern aliases](https://tour.gleam.run/flow-control/pattern-aliases) | Gap | `Box(_) as b` fails independently of the unnamed list tail in the lesson. |
| 39 | [Guards](https://tour.gleam.run/flow-control/guards) | Gap | `n if n > 1 -> n` fails even without list patterns. |

### Data types: positional constructors cover only part of Gleam records

| # | Lesson | Topic | Evidence or boundary |
|---:|---|---|---|
| 40 | [Tuples](https://tour.gleam.run/data-types/tuples) | Gap | `#(1, 2)` fails at `#`. |
| 41 | [Custom types](https://tour.gleam.run/data-types/custom-types) | Shared | Enumerated variants and exhaustive matches check. |
| 42 | [Records](https://tour.gleam.run/data-types/records) | Partial | `type Item { Item(n: Int) }` and `Item(3)` check. `Item(n: 3)` fails. |
| 43 | [Record accessors](https://tour.gleam.run/data-types/record-accessors) | Gap | Flint interprets `x.n` as a module reference even for a single-variant record. |
| 44 | [Record pattern matching](https://tour.gleam.run/data-types/record-pattern-matching) | Partial | Positional patterns work. `Item(n, ..)` and `let Box(x) = …` fail. |
| 45 | [Record updates](https://tour.gleam.run/data-types/record-updates) | Gap | `Item(..x, n: 2)` fails even when `x` was constructed positionally. |
| 46 | [Generic custom types](https://tour.gleam.run/data-types/generic-custom-types) | Shared | `type Opt(a) { Some(a) None }` checks. The original module also declares `pub const`. |
| 47 | [Nil](https://tour.gleam.run/data-types/nil) | Shared | `Nil` works as a value and a pattern. |
| 48 | [Results](https://tour.gleam.run/data-types/results) | Shared | `Result(Int, Nil)`, `Ok` and `Error` check. The original uses a labelled error constructor. |
| 49 | [Bit arrays](https://tour.gleam.run/data-types/bit-arrays) | Gap | `<<3>>` fails. [Bytes](src/bytes.fl) provides byte operations, not bit-pattern syntax. |

### Standard library: similar operations use different modules

| # | Lesson | Topic | Evidence or boundary |
|---:|---|---|---|
| 50 | [Standard library package](https://tour.gleam.run/standard-library/standard-library-package) | Shared | Both print calls check with `flint/io`. |
| 51 | [List module](https://tour.gleam.run/standard-library/list-module) | Partial | [flint/list](src/list.fl) has `map` and `fold`, but lacks `filter` and `find`. |
| 52 | [Result module](https://tour.gleam.run/standard-library/result-module) | Partial | [flint/result](src/result.fl) has `try` and `map_error`, but lacks `map` and `unwrap`. |
| 53 | [Dict module](https://tour.gleam.run/standard-library/dict-module) | Partial | [flint/dict](src/dict.fl) has `insert` and `delete`. Construction needs a key policy. No `from_list` or `to_list`. |
| 54 | [Option module](https://tour.gleam.run/standard-library/option-module) | Gap | No corresponding `flint/option` module. A local generic type can model `Some` and `None`. |

### Advanced features: native interop needs a separate policy

| # | Lesson | Topic | Evidence or boundary |
|---:|---|---|---|
| 55 | [Opaque types](https://tour.gleam.run/advanced-features/opaque-types) | Gap | `pub opaque type` fails at `opaque`. |
| 56 | [Use](https://tour.gleam.run/advanced-features/use) | Partial | `use n <- call(3)` checks. `use n <- call` fails because Flint requires a call on the right. |
| 57 | [Todo](https://tour.gleam.run/advanced-features/todo) | Gap | `todo` resolves as an unknown name. |
| 58 | [Panic](https://tour.gleam.run/advanced-features/panic) | Gap | `panic as "bad"` fails even without guards or numeric separators. |
| 59 | [Let assert](https://tour.gleam.run/advanced-features/let-assert) | Gap | `let assert [x] = …` fails to parse. |
| 60 | [Bool assert](https://tour.gleam.run/advanced-features/bool-assert) | Gap | `assert True` resolves `assert` as an unknown name. |
| 61 | [Externals](https://tour.gleam.run/advanced-features/externals) | Different | The constructorless `DateTime` declaration fails. Flint imports C headers rather than JavaScript modules. |
| 62 | [Multi target externals](https://tour.gleam.run/advanced-features/multi-target-externals) | Different | The same declaration fails. Flint has no corresponding Erlang or JavaScript target selection. |
| 63 | [External Gleam fallbacks](https://tour.gleam.run/advanced-features/external-gleam-fallbacks) | Different | The parser rejects `@external(erlang, …)` even when a portable body follows. |

## How to reproduce the audit

This snapshot uses [Flint 0.19.4](https://github.com/iainh/flint/commit/8602a3f2ab97b87bc7c23d49d7c6035811d48dfd), Zig 0.17.1, [Gleam 1.20.0](https://github.com/gleam-lang/gleam/releases/tag/v1.20.0) and [gleam_stdlib 1.3.2](https://github.com/gleam-lang/language-tour/blob/c033cc1fd8dbcad321e94011fa8faf5346fb5395/manifest.toml). All 63 `code.gleam` files matched the HTML-decoded runnable examples on the English tour page byte for byte. The tour's browser compiler is not the reference binary used here.

From the Flint repository, run these commands with Gleam on `PATH`. Gleam needs access to the standard library package.

```sh
zig build -Doptimize=fast
git clone https://github.com/gleam-lang/language-tour ../language-tour
git -C ../language-tour checkout c033cc1fd8dbcad321e94011fa8faf5346fb5395
python3 tests/gleam.py zig-out/bin/flint --gleam "$(command -v gleam)" --annotate --tour ../language-tour --strict
```

Strict mode exits with status 1 for any rejected lesson. Omit `--strict` to report rejections as gaps. Omit `--tour ../language-tour` to run the [19 focused examples](tests/gleam.py) instead. Gleam accepted all 19 and Flint accepted five. Another 48 one-off probes isolated features that the originals combined, such as positional versus named construction. Gleam accepted all 48 and Flint accepted 23. These are diagnostic samples, not additional lessons or an estimate of language coverage. The audit checks source acceptance, not generated code, runtime equivalence, warnings or every suggested edit in the lesson text.

## What to test next

Test `echo` separately from the features it obscures. For flatter routing code, start with single-variant `let` patterns, multiple subjects and guards. Keep the native target boundary explicit: accepting a foreign declaration and providing its implementation are separate decisions.

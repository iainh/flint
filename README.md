# Flint

Flint 0.2 compiles a small, typed language to native Linux x86-64 executables. It reuses checked declarations and machine code across builds, emits ELF objects directly and uses `cc` to link them with an embedded runtime. The [design](DESIGN.md) describes the longer-term language. The [roadmap](ROADMAP.md) tracks what works today.

## Run the receipt calculator

Install [Zig 0.17.1](https://ziglang.org/download/), a system C compiler available as `cc` and the libc development files. Start at the repository root:

```sh
zig build -Doptimize=fast
export PATH="$PWD/zig-out/bin:$PATH"
cd examples/receipt
printf '200\n' | flint run
```

Expect `tax=26 total=226`. The input is a signed decimal number of cents. Invalid input exits with status 1. Arithmetic traps print the source location and exit with status 70.

`flint build --timings` reports nanoseconds on stderr and writes `build/receipt` and `build/program.o`. `flint run` always rebuilds. If the sources change during linking, rerun the command. `flint interpret` evaluates the checked Core program without linking. `flint core` and `flint owned` print the two verified forms.

## Try an incremental build

In `examples/receipt`, run `flint build --timings`, change `13` to `15` in `src/pricing.fl` and run the command again. On the first such edit, `checked` and `generated` should each list only `fl_pricing_calculate_tax`. Input `200` now gives `tax=30 total=230`. Restore `13` to reuse the earlier result.

`checked` counts function bodies that needed type checking. `generated` counts functions that needed machine code. Each build still resolves headers, verifies IR, inserts ownership operations, assembles an object and runs a full link. Delete `build/.flint-cache` between processes to force a cold build. Treat that directory like other executable build products: only reuse it from trusted sources.

`flint watch` builds immediately and checks for changes every 100 ms. A failed build reports the error and leaves the previous executable intact. `flint watch --stdio` instead builds once per input line and writes one JSON report per build.

`flint editor` uses the same [Zig compiler module](src/compiler.zig) with a private memory cache. Send one JSON object per line to check an unsaved file or `{}` to check disk sources. Each request starts from disk and neither links nor writes files. For example, these two requests report a type error and then check the saved calculator:

```sh
flint editor <<'EOF'
{"path":"src/pricing.fl","text":"pub fn calculate_tax(amount: Int) -> Int { False }"}
{}
EOF
```

## Write a project

Use a flat `flint.toml` with a quoted `name` and optional `version`, as in [receipt](examples/receipt/flint.toml). Put `pub fn main() -> Int` or `pub fn main() -> Nil` in `src/main.fl`. An `Int` sets the process exit status. `Nil` means success. Import `src/shop/price.fl` as `import shop/price` and call its public functions as `price.name(...)`.

Every public function needs parameter and return types. Private functions are monomorphic. Constructors take up to 64 positional fields. Match variants with `case`, including `Ok(value)` and `Error(reason)` for `Result`. The [receipt source](examples/receipt/src/main.fl) shows the I/O, integer and string modules.

## Validate the compiler

The tests need Python 3. The benchmark also needs GNU time at `/usr/bin/time`. Run these commands at the repository root:

```sh
zig build test
zig build test -Doptimize=fast
zig build -Doptimize=fast
python3 bench/clean.py zig-out/bin/flint
python3 bench/incremental.py zig-out/bin/flint
```

The Zig optimization setting controls the compiler itself. Both builds emit the same checked Flint arithmetic. The separate LLVM backend is planned for 0.4. See the [0.2.0 measurements](bench/incremental.md) for timings and limitations.

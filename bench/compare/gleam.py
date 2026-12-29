"""Gleam on Erlang, with no Hex dependencies."""

NOTES = (
    'Gleam 1.19.2, Debian Erlang/OTP 27.3.4.1 (ERTS 15.2.7, BEAM JIT). '
    'gleam build and gleam check use the default Erlang target and project-local '
    'build cache. No separate optimization level. Default type checks and '
    'arbitrary-precision integers; the I/O FFI assumes valid input. '
    'Fresh erl -noshell VM with default schedulers; size counts ebin, excluding OTP.'
)

IO = '''-module(bench_io).
-export([read/0, print/1]).

read() -> list_to_integer(string:trim(io:get_line(""))).
print(Line) -> io:format("~s~n", [Line]).
'''

EXTERNALS = '''@external(erlang, "bench_io", "read")
fn read() -> Int

@external(erlang, "erlang", "integer_to_binary")
fn decimal(n: Int) -> String

@external(erlang, "bench_io", "print")
fn print(line: String) -> Nil
'''


def write(root, workload, edit):
    src = root / 'src'
    src.mkdir(exist_ok=True)
    sources = {root / 'gleam.toml': 'name = "bench"\nversion = "1.0.0"\n',
               src / 'bench_io.erl': IO}
    arg = ', 3' if edit == 'public' else ''
    param = ', extra: Int' if edit == 'public' else ''
    add = ' + extra' if edit == 'public' else ''

    if workload == 'chain':
        for i in range(9):
            sources[src / f'm{i}.gleam'] = f'''import m{i+1}

pub fn step(n: Int) -> Int {{ m{i+1}.step(n{arg if i == 8 else ''}) + {i+1} }}
'''
        sources[src / 'm9.gleam'] = f'''fn leaf(n: Int) -> Int {{ n + {12 if edit == 'private' else 10} }}

pub fn step(n: Int{param}) -> Int {{ leaf(n){add} }}
'''
        main = 'import m0\n\npub fn main() { print(decimal(m0.step(read()))) }\n'
    else:
        sources[src / 'pricing.gleam'] = f'''fn tax(n: Int) -> Int {{ n * {15 if edit == 'private' else 13} / 100 }}

pub fn calculate_tax(n: Int{param}) -> Int {{ tax(n){add} }}
'''
        if workload == 'receipt':
            main = f'''import pricing

pub fn main() {{
  let n = read()
  let tax = pricing.calculate_tax(n{arg})
  print("tax=" <> decimal(tax) <> " total=" <> decimal(n + tax))
}}
'''
        elif workload == 'batch':
            # Tail recursion compiles to a loop on BEAM without building a range.
            main = f'''import pricing

fn sum(i: Int, n: Int, acc: Int) -> Int {{
  case i > n {{
    True -> acc
    False -> sum(i + 1, n, acc + pricing.calculate_tax(i % 10000{arg}))
  }}
}}

pub fn main() {{ print(decimal(sum(1, read(), 0))) }}
'''
        else:
            raise ValueError(workload)
    sources[src / 'main.gleam'] = main + '\n' + EXTERNALS
    for path, text in sources.items():
        if not path.exists() or path.read_text() != text:
            path.write_text(text)


def build(root, mode):
    # v1.19.2 compiler-cli/src/export.rs: erlang_shipment deletes the build
    # directory before packaging. It isn't an incremental optimization mode.
    return {'dev': ['gleam', 'build'], 'check': ['gleam', 'check'], 'opt': None}[mode]


def _ebin(root):
    return root.resolve() / 'build/dev/erlang/bench/ebin'


def run(root, mode):
    return ['erl', '-noshell', '-pa', str(_ebin(root)), '-eval', 'main:main(), halt().']


def files(root, mode):
    return _ebin(root).iterdir()

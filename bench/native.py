"""Matched native release builds. Run from the repository root; see native/README.md."""

import argparse
import csv
from functools import cache
import itertools
import os
from pathlib import Path
import random
import shutil
import subprocess
import tempfile
import time
from unittest.mock import patch

from compare import blood, cache_sim, flint, logs, ocaml, roc, rust, zig
from seven import expected, timed


SYSTEMS = {'logs': logs, 'cache': cache_sim}
INPUTS = {'receipt': 12345, 'chain': 12345, 'batch': 30_000_000, 'fib': 35, 'collection': 500_000,
          **{case: module.SIZE for case, module in SYSTEMS.items()}}
COMPILERS = ('flint-zig', 'flint-self', 'rust', 'zig', 'ocaml', 'roc', 'cpp', 'blood', 'go')


@cache
def answer(case, n):
    if case in SYSTEMS:
        return SYSTEMS[case].answer(n)
    if case == 'fib':
        a, b = 0, 1
        for _ in range(n):
            a, b = b, a + b
        return f'{a}\n'.encode()
    if case == 'collection':
        acc = 0
        for i in range(n):
            acc = (acc * 31 + i % 1009) % 1000003
        return f'{acc}\n'.encode()
    return expected(case, 'base', n)


def cpp(root, case):
    header = ''
    if case == 'chain':
        for i in reversed(range(10)):
            include = f'#include "m{i+1}.hpp"\n' if i < 9 else ''
            value = f'm{i+1}(n)' if i < 9 else 'n'
            (root / f'm{i}.hpp').write_text(include + f'inline I m{i}(I n) {{ return {value} + {i+1}; }}\n')
        header = '#include "m0.hpp"'
        body = 'printf("%lld\\n", m0(n));'
    elif case in ('receipt', 'batch'):
        (root / 'pricing.hpp').write_text('inline I tax(I n) { return n * 13 / 100; }\n')
        header = '#include "pricing.hpp"'
        body = r'''I t = tax(n); printf("tax=%lld total=%lld\n", t, n+t);''' if case == 'receipt' else r'''
    I sum = 0;
    for (I i = 1; i <= n; ++i) sum += tax(i % 10000);
    printf("%lld\n", sum);'''
    elif case == 'fib':
        header = 'I fib(I n) { return n < 2 ? n : fib(n-1) + fib(n-2); }'
        body = 'printf("%lld\\n", fib(n));'
    else:
        header = '#include <vector>'
        body = r'''std::vector<I> xs;
    xs.reserve(n);
    for (I i = 0; i < n; ++i) xs.push_back(i % 1009);
    I acc = 0;
    for (I x : xs) acc = (acc * 31 + x) % 1000003;
    printf("%lld\n", acc);'''
    (root / 'main.cpp').write_text(f'''#include <cstdio>
using I = long long;
{header}
int main() {{
    I n;
    if (scanf("%lld", &n) != 1) return 1;
    {body}
}}
''')


def go(root, case):
    (root / 'go.mod').write_text('module probe\n\ngo 1.22\n')
    extra = ''
    if case == 'chain':
        for i in range(10):
            module = root / f'm{i}'
            module.mkdir()
            dep = f'import "probe/m{i+1}"' if i < 9 else ''
            value = f'm{i+1}.Step(n)' if i < 9 else 'n'
            (module / 'step.go').write_text(f'''package m{i}
{dep}
func Step(n int64) int64 {{ return {value} + {i+1} }}
''')
        extra = 'import "probe/m0"'
        body = 'fmt.Println(m0.Step(n))'
    elif case in ('receipt', 'batch'):
        (root / 'pricing').mkdir()
        (root / 'pricing/tax.go').write_text('package pricing\nfunc Tax(n int64) int64 { return n * 13 / 100 }\n')
        extra = 'import "probe/pricing"'
        body = r'''t := pricing.Tax(n)
    fmt.Printf("tax=%d total=%d\n", t, n+t)''' if case == 'receipt' else '''var sum int64
    for i := int64(1); i <= n; i++ { sum += pricing.Tax(i % 10000) }
    fmt.Println(sum)'''
    elif case == 'fib':
        extra = '''func fib(n int64) int64 {
    if n < 2 { return n }
    return fib(n-1) + fib(n-2)
}'''
        body = 'fmt.Println(fib(n))'
    else:
        body = '''xs := make([]int64, n)
    for i := range xs { xs[i] = int64(i) % 1009 }
    var acc int64
    for _, x := range xs { acc = (acc * 31 + x) % 1000003 }
    fmt.Println(acc)'''
    (root / 'main.go').write_text(f'''package main
import "fmt"
{extra}
func main() {{
    var n int64
    if _, err := fmt.Scan(&n); err != nil {{ return }}
    {body}
}}
''')


def kernel(root, lang, case):
    # Build the full sequence in ascending order before the order-sensitive
    # fold. Prepend in descending order on linked lists to avoid a reversal.
    fib = case == 'fib'
    if lang == 'flint':
        (root / 'flint.toml').write_text('name="probe"\n')
        (root / 'src').mkdir()
        code = '''fn calc(n: Int) -> Int {
  case n < 2 { True -> n False -> calc(n - 1) + calc(n - 2) }
}''' if fib else '''import flint/list
fn fill(n: Int, acc: List(Int)) -> List(Int) {
  case n { 0 -> acc _ -> fill(n - 1, [(n - 1) % 1009, ..acc]) }
}
fn calc(n: Int) -> Int {
  list.fold(fill(n, []), 0, fn(acc, x) { (acc * 31 + x) % 1000003 })
}'''
        (root / 'src/main.fl').write_text('import flint/io\nimport flint/int\n' + code + '''
pub fn main() -> Nil {
  let assert Ok(line) = io.read_line()
  let assert Ok(n) = int.parse(line)
  io.println_int(calc(n))
}
''')
    elif lang == 'rust':
        (root / 'src').mkdir()
        code = '''if n < 2 { n } else { calc(n-1) + calc(n-2) }''' if fib else '''
    let xs: Vec<i64> = (0..n).map(|i| i % 1009).collect();
    xs.iter().fold(0, |acc, x| (acc * 31 + x) % 1000003)'''
        (root / 'src/main.rs').write_text('fn calc(n: i64) -> i64 { ' + code + ''' }
fn main() {
    let mut s = String::new();
    std::io::stdin().read_line(&mut s).unwrap();
    println!("{}", calc(s.trim().parse().unwrap()));
}
''')
    elif lang == 'zig':
        code = '''fn calc(n: i64) i64 {
    return if (n < 2) n else calc(n-1) + calc(n-2);
}''' if fib else '''extern "c" fn malloc(n: usize) ?[*]i64;
extern "c" fn free(p: [*]i64) void;
fn calc(n: i64) i64 {
    const len: usize = @intCast(n);
    const xs = (malloc(len * @sizeOf(i64)) orelse unreachable)[0..len];
    defer free(xs.ptr);
    for (xs, 0..) |*x, i| x.* = @intCast(i % 1009);
    var acc: i64 = 0;
    for (xs) |x| acc = @rem(acc * 31 + x, 1000003);
    return acc;
}'''
        (root / 'main.zig').write_text(code + '\n' + zig.MAIN + '    _ = printf("%lld\\n", calc(n));\n    return 0;\n}\n')
    elif lang == 'ocaml':
        code = 'let rec calc n = if n < 2 then n else calc (n-1) + calc (n-2)' if fib else '''let rec fill n acc =
  if n = 0 then acc else fill (n-1) (((n-1) mod 1009) :: acc)
let calc n = List.fold_left (fun a x -> (a * 31 + x) mod 1000003) 0 (fill n [])'''
        (root / 'main.ml').write_text(code + '\nlet () = print_int (calc (read_int ())); print_newline ()\n')
    elif lang == 'roc':
        code = '''calc = |n| if n < 2 { n } else { calc(n - 1) + calc(n - 2) }''' if fib else '''calc = |n| {
    var $xs = []
    var $i = 0
    while $i < n {
        $xs = $xs.append($i % 1009)
        $i = $i + 1
    }
    var $acc = 0
    for x in $xs {
        $acc = ($acc * 31 + x) % 1000003
    }
    $acc
}'''
        (root / 'main.roc').write_text(f'app [main!] {{ pf: platform "{roc.PLATFORM}" }}\n' + '''
import pf.Stdin
import pf.Stdout
calc : U64 -> U64
''' + code + '''
main! = |_args| {
    line = Stdin.line!()?
    n = U64.from_str(line)?
    Stdout.line!(calc(n).to_str())?
    Ok({})
}
''')


def prepare(root, compiler, case):
    lang = compiler.split('-')[0]
    if case in SYSTEMS:
        SYSTEMS[case].write(root, lang)
    elif lang == 'blood':
        blood.write(root, case, 'base')
    elif lang == 'go':
        go(root, case)
    elif lang == 'cpp':
        cpp(root, case)
    elif case in ('fib', 'collection'):
        kernel(root, lang, case)
    else:
        {'flint': flint, 'rust': rust, 'ocaml': ocaml, 'roc': roc, 'zig': zig}[lang].write(root, case, 'base')
    if lang == 'blood':
        return blood.build(root, 'opt'), './opt'
    if lang == 'go':
        return ['go', 'build', '-buildvcs=false', '-o', 'app', '.'], './app'
    if lang == 'roc':
        roc.prepare(root)
        return roc.build(root, 'opt'), './main'
    if lang == 'flint':
        return (['front', '--build'] if compiler == 'flint-self' else flint.build(root, 'opt')), './build/probe'
    if lang == 'zig':
        return zig.build(root, 'opt'), './opt'
    if lang == 'rust':
        return ['rustc', '--edition=2021', '-O', 'src/main.rs', '-o', 'app'], './app'
    if lang == 'ocaml':
        modules = []
        if case == 'chain':
            modules = ['m9.mli', *(f'm{i}.ml' for i in reversed(range(10)))]
        elif case in ('receipt', 'batch'):
            modules = ['pricing.mli', 'pricing.ml']
        return ['ocamlopt', '-O3', '-o', 'app', *modules, 'main.ml'], './app'
    return ['clang++', '-std=c++20', '-O3', 'main.cpp', '-o', 'app'], './app'


@cache
def stdin(case, n):
    return logs.data(n) if case == 'logs' else f'{n}\n'.encode()


def measure(root, compiler, case):
    command, exe = prepare(root, compiler, case)
    build, peak, _ = timed(root, command)
    size = (root / exe).stat().st_size
    subprocess.run(['strip', '--strip-all', exe], cwd=root, check=True)
    stripped = (root / exe).stat().st_size
    n = INPUTS[case]
    for value in (1, 17 if case == 'fib' else 10007, n):
        data = stdin(case, value)
        want = answer(case, value)
        _, rss, out = timed(root, [exe], data)
        if out != want:
            raise ValueError((compiler, case, value, out, want))
    # Keep GNU time out of the startup measurement. The full-size RSS run
    # above also warms the executable before starting new processes.
    runs = []
    for _ in range(5):
        start = time.perf_counter_ns()
        out = subprocess.check_output([exe], cwd=root, input=data, timeout=60)
        runs.append(time.perf_counter_ns() - start)
        if out != want:
            raise ValueError((compiler, case, n, out, want))
    return [build, peak, size, stripped, rss, *runs]


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('--rounds', type=int, default=9)
    args = parser.parse_args()
    rng = random.Random(13)
    with args.output.open('x') as stream, tempfile.TemporaryDirectory() as std:
        # Seed only the standard library. A shared writable Go cache would
        # let later rounds skip compilation of identical application packages.
        os.environ['GOWORK'] = 'off'
        subprocess.run(['go', 'build', 'fmt', 'bufio', 'os'], cwd=std, env={**os.environ, 'GOCACHE': std}, check=True)
        writer = csv.writer(stream, lineterminator='\n')
        writer.writerow(['round', 'compiler', 'case', 'build_ns', 'build_KiB', 'bytes', 'stripped_bytes',
                         'run_KiB', *(f'run{i}_ns' for i in range(1, 6))])
        for r in range(args.rounds + 1):
            jobs = list(itertools.product(COMPILERS, INPUTS))
            rng.shuffle(jobs)
            for compiler, case in jobs:
                print(r, compiler, case, flush=True)
                with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ):
                    root = Path(tmp) / 'project'
                    root.mkdir()
                    if compiler == 'go':
                        os.environ['GOCACHE'] = str(shutil.copytree(std, root.parent / 'cache'))
                    if compiler == 'blood':
                        # Blood refuses caches inside a checkout, even if TMPDIR is there.
                        parent = Path.home() / '.cache'
                        parent.mkdir(exist_ok=True)
                        with tempfile.TemporaryDirectory(dir=parent) as cache_dir:
                            os.environ['BLOOD_CACHE_DIR'] = cache_dir
                            row = measure(root, compiler, case)
                    else:
                        row = measure(root, compiler, case)
                writer.writerow([r, compiler, case, *row])
                stream.flush()

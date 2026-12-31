"""Native Blood workloads for the cross-language comparison."""

# anomalyco/blood v0.0.26: docs/compiler-workflow.md (store and object reuse),
# docs/guide/perf.md (release overflow checks) and release notes (daemon removal).
NOTES = """Blood 0.0.26 release CLI, bundled std-store and native runtime (no GC).
LLVM IR via host Clang (tested with Debian Clang 19.1.7 and glibc 2.41).
Offline check, build --dev (-O0) and build --release --opt 3 (-O3).
Both retain overflow and bounds checks. No resident daemon in this release.
No package dependencies. For cold builds set BLOOD_CACHE_DIR to a fresh absolute
directory outside the Git checkout; retain it for restarts and edits. Otherwise
Blood shares objects across projects and keys workspace stores by checkout."""


def write(root, workload, edit):
    if workload in ('fib', 'collection'):
        if edit != 'base':
            raise ValueError((workload, edit))
    elif workload not in ('receipt', 'batch', 'chain') or edit not in ('base', 'private', 'public'):
        raise ValueError((workload, edit))

    sources = {'package.blood': '''Package {
    name: "bench"
    version: "0.1.0"
    entry: "bench.main"
}
'''}
    param = ', extra: u64' if edit == 'public' else ''
    arg = ', 3' if edit == 'public' else ''
    add = ' + extra' if edit == 'public' else ''

    functions = ''
    if workload == 'fib':
        functions = '''priv fn fib(n: u64) -> u64 {
    if n < 2 { n } else { fib(n - 1) + fib(n - 2) }
}
'''
        body = 'let result = fib(n)'
        output = '$result'
    elif workload == 'collection':
        body = '''let xs = Vec.with_capacity<u64>(n)
    for i in 0..n { xs.push(i % 1009) }
    let result: u64 = 0
    for x in xs { result = (result * 31 + x) % 1000003 }'''
        output = '$result'
    elif workload == 'chain':
        # Blood resolves qualified names across package files without imports.
        for i in range(9):
            caller_arg = arg if i == 8 else ''
            sources[f'm{i}.blood'] = f'''namespace m{i}

pub fn step(n: u64) -> u64 {{
    m{i + 1}.step(n{caller_arg}) + {i + 1}
}}
'''
        sources['m9.blood'] = f'''namespace m9

priv fn finish(n: u64) -> u64 {{
    n + {12 if edit == 'private' else 10}
}}

pub fn step(n: u64{param}) -> u64 {{
    finish(n){add}
}}
'''
        body = 'let result = m0.step(n)'
        output = '$result'
    else:
        sources['pricing.blood'] = f'''namespace pricing

priv fn tax(n: u64) -> u64 {{
    n * {15 if edit == 'private' else 13} / 100
}}

pub fn calculate_tax(n: u64{param}) -> u64 {{
    tax(n){add}
}}
'''
        if workload == 'receipt':
            body = f'''let tax = pricing.calculate_tax(n{arg})
    let total = n + tax'''
            output = 'tax=$tax total=$total'
        else:
            body = f'''let result: u64 = 0
    let i: u64 = 1
    while i <= n {{
        result += pricing.calculate_tax(i % 10000{arg})
        i += 1
    }}'''
            output = '$result'

    sources['main.blood'] = f'''namespace bench
{functions}
pub fn main() needs {{ std.sys.Stdio }} fails {{ std.sys.IoError }} {{
    let input = std.sys.Stdio.read_all_bytes(32)?
    let at: u64 = 0
    let n = std.bytes.parse_u64(input.view_of(), 10, mut at) ?? return
    {body}
    std.sys.Stdio.write_out("{output}\\n")?
}}
'''
    for name, source in sources.items():
        path = root / name
        if not path.exists() or path.read_text() != source:
            path.write_text(source)


def build(root, mode):
    if mode == 'check':
        return ['blood', 'check', '--offline']
    if mode not in ('dev', 'opt'):
        return None
    flags = ['--dev'] if mode == 'dev' else ['--release', '--opt', '3']
    return ['blood', 'build', '--offline', *flags, '-o', mode]


def run(root, mode):
    return [f'./{mode}'] if mode in ('dev', 'opt') else None


def files(root, mode):
    return [root.resolve() / mode] if mode in ('dev', 'opt') else []

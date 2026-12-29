"""Generate one dependency-free binary crate per Rust workload."""

NOTES = (
    'Debian trixie rustc, std and Cargo 1.85.1, LLVM 19.1.7. Cargo runs offline. '
    'Dev uses opt-level 0, debug info, overflow checks and incremental compilation. '
    'Release (--release) uses opt-level 3 without debug info, overflow checks or '
    'incremental compilation. Both reuse Cargo fingerprints in target/ on warm builds. '
    'cargo check uses the dev profile without linking. The native executable includes '
    'Rust std and uses system glibc 2.41 and libgcc_s (GCC 14.2.0).'
)


def write(root, workload, edit):
    src = root / 'src'
    src.mkdir(exist_ok=True)
    sources = {root / 'Cargo.toml': '''[package]
name = "workload"
version = "0.1.0"
edition = "2021"
'''}
    # The public edit changes only the leaf signature and its immediate caller.
    param, arg, extra = (', extra: i64', ', 3', ' + extra') if edit == 'public' else ('', '', '')
    if workload == 'chain':
        modules = ''.join(f'mod m{i};\n' for i in range(10))
        for i in range(9):
            sources[src / f'm{i}.rs'] = f'''pub fn step(n: i64) -> i64 {{
    crate::m{i+1}::step(n{arg if i == 8 else ''}) + {i+1}
}}
'''
        sources[src / 'm9.rs'] = f'''fn add(n: i64) -> i64 {{
    n + {12 if edit == 'private' else 10}
}}

pub fn step(n: i64{param}) -> i64 {{
    add(n){extra}
}}
'''
        body = 'println!("{}", m0::step(n));'
    else:
        modules = 'mod pricing;\nuse pricing::calculate_tax;\n'
        sources[src / 'pricing.rs'] = f'''fn tax(n: i64) -> i64 {{
    n * {15 if edit == 'private' else 13} / 100
}}

pub fn calculate_tax(n: i64{param}) -> i64 {{
    tax(n){extra}
}}
'''
        if workload == 'receipt':
            body = f'''let tax = calculate_tax(n{arg});
    println!("tax={{tax}} total={{}}", n + tax);'''
        elif workload == 'batch':
            body = f'''let mut sum = 0;
    for i in 1..=n {{
        sum += calculate_tax(i % 10000{arg});
    }}
    println!("{{sum}}");'''
        else:
            raise ValueError(workload)

    sources[src / 'main.rs'] = f'''{modules}
fn main() {{
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).unwrap();
    let n: i64 = line.trim().parse().unwrap();
    {body}
}}
'''
    # Cargo checks source mtimes against the last build's dep-info timestamp.
    for path, text in sources.items():
        if not path.exists() or path.read_text() != text:
            path.write_text(text)


def build(root, mode):
    if mode == 'check':
        return ['cargo', 'check', '--offline']
    if mode in ('dev', 'opt'):
        return ['cargo', 'build', '--offline'] + (['--release'] if mode == 'opt' else [])


def files(root, mode):
    if mode in ('dev', 'opt'):
        profile = 'release' if mode == 'opt' else 'debug'
        return [root.resolve() / 'target' / profile / 'workload']
    return []


def run(root, mode):
    if paths := files(root, mode):
        return [str(paths[0])]

"""Zig fixtures for the 0.12 cross-language benchmarks."""

NOTES = (
    'Zig 0.17.1 build-exe on x86_64 Linux. Debug uses the native x86 backend '
    'with safety checks; ReleaseFast uses LLVM with safety checks off. '
    'Check uses Debug -fno-emit-bin. Native executable, system libc (-lc) '
    'for scanf/printf. Each project has its own .zig-cache; Zig shares its '
    'global cache for standard library and toolchain inputs. No resident process.'
)

# std/start.zig recognizes a public C main and leaves startup to libc.
MAIN = r'''extern "c" fn scanf(format: [*:0]const u8, ...) c_int;
extern "c" fn printf(format: [*:0]const u8, ...) c_int;

pub export fn main() c_int {
    var n: c_longlong = undefined;
    if (scanf("%lld", &n) != 1) return 1;
'''


def write(root, workload, edit):
    public = edit == 'public'
    param = ', extra: i64' if public else ''
    arg = ', 3' if public else ''
    add = ' + extra' if public else ''
    sources = {}
    if workload == 'chain':
        module = 'm0'
        body = r'    _ = printf("%lld\n", m0.step(n));'
        for i in range(9):
            # Only m8 calls the function whose signature changes.
            sources[f'm{i}.zig'] = f'''const next = @import("m{i + 1}.zig");

pub fn step(n: i64) i64 {{
    return next.step(n{arg if i == 8 else ''}) + {i + 1};
}}
'''
        sources['m9.zig'] = f'''fn increment(n: i64) i64 {{
    return n + {12 if edit == 'private' else 10};
}}

pub fn step(n: i64{param}) i64 {{
    return increment(n){add};
}}
'''
    else:
        module = 'pricing'
        sources['pricing.zig'] = f'''fn tax(n: i64) i64 {{
    return @divTrunc(n * {15 if edit == 'private' else 13}, 100);
}}

pub fn calculate_tax(n: i64{param}) i64 {{
    return tax(n){add};
}}
'''
        if workload == 'receipt':
            body = rf'''    const tax = pricing.calculate_tax(n{arg});
    _ = printf("tax=%lld total=%lld\n", tax, n + tax);'''
        elif workload == 'batch':
            body = rf'''    var sum: i64 = 0;
    var i: i64 = 1;
    while (i <= n) : (i += 1) {{
        sum += pricing.calculate_tax(@rem(i, 10000){arg});
    }}
    _ = printf("%lld\n", sum);'''
        else:
            raise ValueError(workload)

    sources['main.zig'] = f'const {module} = @import("{module}.zig");\n' + MAIN + body + '\n    return 0;\n}\n'
    for name, source in sources.items():
        path = root / name
        if not path.exists() or path.read_text() != source:
            path.write_text(source)


def build(root, mode):
    # See `zig build-exe --help`: --cache-dir overrides only the local cache.
    command = ['zig', 'build-exe', 'main.zig', '-lc', '--cache-dir', '.zig-cache']
    if mode == 'check':
        return command + ['-ODebug', '-fno-emit-bin']
    opt = {'dev': '-ODebug', 'opt': '-OReleaseFast'}[mode]
    return command + [opt, f'-femit-bin={mode}']


def run(root, mode):
    return [f'./{mode}']


def files(root, mode):
    return [] if mode == 'check' else [root.resolve() / mode]

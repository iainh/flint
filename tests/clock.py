"""Exercise the generated record ABI, SQLite dispatch and library unload."""
import json
from pathlib import Path
import select
import shutil
import subprocess
import sys
import tempfile


def run(*args, status=0):
    p = subprocess.run(args, cwd=project, capture_output=True, text=True, timeout=30)
    assert p.returncode == status, p
    return p.stderr if status else p.stdout


compiler = Path(sys.argv[1]).resolve()
tests = Path(__file__).resolve().parent
with tempfile.TemporaryDirectory() as tmp:
    project = Path(tmp) / 'clock'
    shutil.copytree(tests.parent / 'examples/clock', project, ignore=shutil.ignore_patterns('build'))
    api = project / 'src/api.fl'
    original = api.read_text()
    # host.c holds a permit across both calls. A synchronous read can
    # strand it even though the reader satisfies @no_suspend.
    direct = 'import flint/io\n' + original.replace('case clock', 'let line = io.read_line()\n  case clock')
    indirect = direct.replace('io.read_line()', 'read()') + '\nfn read() { io.read_line() }\n'
    placement = "'hour' requires @native_only"
    # The same sources can also build a serial program without a host runtime.
    main = project / 'src/main.fl'
    main.write_text('import flint/io\npub fn main() -> Nil { io.println("serial") }')
    assert run(compiler, 'run') == 'serial\n'
    main.unlink()
    for mode in (['watch', '--stdio'], ['editor']):
        with subprocess.Popen([compiler, *mode, '--lib'], cwd=project, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as p:
            try:
                for source in (original, direct, original, indirect, original):
                    if mode[0] == 'watch':
                        api.write_text(source)
                        request = ''
                    else:
                        request = json.dumps({'path': 'src/api.fl', 'text': source} if source != original else {})
                    p.stdin.write(request + '\n')
                    p.stdin.flush()
                    assert select.select([p.stdout], [], [], 30)[0], mode
                    report = json.loads(p.stdout.readline())
                    assert report['ok'] == (source == original), report
                    if source != original:
                        assert placement in report['diagnostic'], report
            finally:
                p.stdin.close()
                p.wait(timeout=5)

    # The plugin holds both the SQLite adapter and a dependency on libclock.
    # dlclose(3) doesn't guarantee unloading: check the actual loader state.
    (project / 'load.c').write_text('''#define _GNU_SOURCE
#include <assert.h>
#include <dlfcn.h>
int main(void) {
    for (int i = 0; i < 2; i++) {
        void *plugin = dlopen("./build/check.so", RTLD_NOW | RTLD_LOCAL);
        assert(plugin);
        void *library = dlopen("./build/libclock.so", RTLD_NOW | RTLD_NOLOAD);
        assert(library && dlclose(library) == 0);
        int (*check)(void) = dlsym(plugin, "check_clock");
        assert(check && check() == 0);
        assert(dlclose(plugin) == 0);
        assert(!dlopen("./build/libclock.so", RTLD_NOW | RTLD_NOLOAD));
    }
}
''')
    run('cc', 'load.c', '-ldl', '-o', 'load')
    for flags in ([], ['--release']):
        build = [compiler, 'build', '--lib', '--header', *flags]
        api.write_text(original)
        run(*build)
        assert run('make', '-s', 'run') == 'hours=9,17,17 destroyed=3\n'
        cc = ['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-Ibuild', '-I.', tests / 'clock.c', '-pthread', '-lsqlite3']
        run(*cc, 'build/libclock.a', '-o', 'build/check')
        run('build/check')

        # A change inside the Flint reader must affect C even with cached callers.
        api.write_text(original.replace('-> n }', '-> n + 3 }'))
        run(*build)
        run('make', '-s', 'build/host')
        assert 'clock failed' in run('build/host', status=1)

        # src/exports.zig limits context fields to scalars. Consume the literal
        # inside each callback, before unload (DESIGN §18). src/rt.h counts
        # the interior zero in the length, so the hour must stay unchanged.
        api.write_text('import flint/string\n' + original.replace(
            '-> n }', '-> n + (string.byte_length("A\0B") - 3) }'))
        run(*build)
        run(*cc, '-shared', '-fPIC', '-Dmain=check_clock', 'build/libclock.so', '-o', 'build/check.so')
        run('./load')

        for change, diagnostic in (
            ('import flint/io\n' + original.replace('Fixed(hour)', 'let line = io.read_line()\n  Fixed(hour)'), "'fixed' requires @native_only"),
            (direct, placement),
            (indirect, placement),
            (indirect.replace('@no_suspend\n', ''), placement),
            (original.replace('@borrow ', ''), '@borrow'),
            (original.replace('clock_hour', 'clock_runtime_free'), 'clock_runtime_free'),
            (original.replace('clock_fixed', 'pthread_mutex_lock'), 'reserved'),
            (original.replace('-> n }', '-> pause(n + 1) }') + '\npub fn pause(x: Int) -> Int { x }', 'may suspend'),
            ('pub type Other { Other(Int) }\n' + original.replace('-> Clock { Fixed(hour)', '-> Other { Other(hour)'), 'same context'),
        ):
            api.write_text(change)
            assert diagnostic in run(*build, status=1), diagnostic

    # The linker hides fl_* runtime symbols. A generated public prefix must
    # not silently disappear into that namespace.
    api.write_text(original)
    (project / 'flint.toml').write_text('name = "fl"\n')
    assert 'project name' in run(compiler, 'build', '--lib', status=1)

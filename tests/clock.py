"""Exercise the generated record ABI, SQLite dispatch and library unload."""
from pathlib import Path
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
        run(*cc, '-shared', '-fPIC', '-Dmain=check_clock', 'build/libclock.so', '-o', 'build/check.so')
        run('./load')

        # A change inside the Flint reader must affect C even with cached callers.
        api.write_text(original.replace('-> n }', '-> n + 3 }'))
        run(*build)
        run('make', '-s', 'build/host')
        assert 'clock failed' in run('build/host', status=1)
        for change, diagnostic in (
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

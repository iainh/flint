"""Exercise the TCP exchange with real SQLite connections and one CPU permit."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

compiler = Path(sys.argv[1]).resolve()
example = Path(__file__).resolve().parents[1] / 'examples/lookup'


def run(*args, status=0, workers=1):
    result = subprocess.run([compiler, *args], cwd=project, text=True, capture_output=True,
                            env=dict(os.environ, FLINT_WORKERS=str(workers)), timeout=30)
    assert result.returncode == status, result
    return result.stderr if status else result.stdout


# The example declares the runtime's shared poller (src/reactor.c) through
# its own copy of the header. Everything after the guard and comment match.
def declarations(path):
    text = path.read_text()
    return text[text.index('#include'):]


assert declarations(example / 'c/reactor.h') == declarations(example.parents[1] / 'src/reactor.h')

with tempfile.TemporaryDirectory() as tmp:
    project = Path(tmp)
    shutil.copy(example / 'flint.toml', project)
    shutil.copytree(example / 'src', project / 'src')
    shutil.copytree(example / 'c', project / 'c')
    main = project / 'src/main.fl'
    original = main.read_text()
    for flags in ([], ['--release']):
        main.write_text(original)
        for workers in (1, 4):
            assert run('run', *flags, '--', '--self-test', workers=workers) == 'ok=9 cancelled=1 live_statements=0\n'
        assert 'usage:' in run('run', *flags, status=2)
        # Change the cancellation position and capture the offset on a worker.
        # A missing row on either connection must unwind without a timer stall.
        main.write_text('''import flint/task
import lookup
@native_only pub fn main() {
  let offset = 1
  let key = fn(x) { x + offset }
  let result = lookup.exchange([6, 0, 2], 1, fn(keys) { task.map(keys, key) })
  assert case result {
    Ok(lookup.Report([lookup.Found(a), lookup.Cancelled, lookup.Found(b)], 0, _, ns)) -> {
      case a == "user-7" {
        True -> b == "user-3" && ns > 0
        False -> False
      }
    }
    _ -> False
  }
}''')
        run('run', *flags)
        for items in ('[6, 99, 2]', '[6, 0, 99]', '[6]'):
            main.write_text('''import flint/task
import lookup
@native_only pub fn main() {
  assert case lookup.exchange(''' + items + ''', 1, fn(keys) { task.map(keys, fn(x) { x + 1 }) }) {
    Error(_) -> True
    _ -> False
  }
}''')
            run('run', *flags)
        # The held owner is parked inside gate() in both cases below. Leaving
        # the scope must interrupt it and join both owners well inside the
        # driver's 10 s stall guard, with every statement finalized.
        main.write_text('''import flint/option.{None}
import flint/task
import lookup
@native_only pub fn main() {
  let calls = task.map([0], fn(x) { x })
  assert case calls, lookup.exchange([0, 1, 2], 0, fn(keys) {
    case keys {
      [_] -> task.map(keys, fn(x) { x + 1 })
      _ -> Error(task.TaskFailure(None, []))
    }
  }) {
    Ok(_), Error(_) -> True
    _, _ -> False
  }
}''')
        run('build', *flags)
        for env in ({}, {'LOOKUP_INJECT': 'gate'}):
            start = time.monotonic()
            result = subprocess.run([project / 'build/lookup'], cwd=project, text=True, capture_output=True,
                                    env=dict(os.environ, FLINT_WORKERS='1', **env), timeout=30)
            assert result.returncode == 0, result
            assert time.monotonic() - start < 5, (env, time.monotonic() - start)
        main.write_text(original)
        run('build', *flags)
        result = subprocess.run([project / 'build/lookup', '--self-test'], cwd=project, text=True,
                                capture_output=True, env=dict(os.environ, FLINT_WORKERS='1', LOOKUP_INJECT='gate'),
                                timeout=30)
        assert result.returncode == 1 and 'lookup failed' in result.stderr, result
    for before, after, message in (
        ('@native_only\npub fn main', 'pub fn main', '@native_only'),
        ('@no_suspend\nfn user_id', 'pub fn user_id', 'may suspend'),
        ('@no_suspend\nfn user_id', '@native_only @no_suspend\nfn user_id', '@native_only'),
    ):
        main.write_text(original.replace(before, after))
        assert message in run('core', status=1)

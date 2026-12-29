"""DESIGN §13 experiment: python3 bench/patching.py zig-out/bin/flint

Linux x86-64 receipt only. Each watch process gets a private cc wrapper.
Full links exec the driver. The patch wrapper asks this resident Python
process to fill Flint's fresh staging file. Flint still checks the revision,
pins and publishes. Time from source write through the watch reply includes
the shell, patch IPC, validation and whole-image write, but excludes startup,
execution, correctness checks, stress tests and durable storage.

Oracle: two untimed full links (13 and 14) per linker locate one movabs
immediate in both program.o and the PIE. Keep an immutable seed in memory,
never a retired inode. Assume fixed flags, toolchain, system libraries and
private projects. Disable build IDs on both paths. No general ELF analysis,
relocation, debug/unwind repair, persistent history or competing writers.
Fresh-link byte comparisons after publication test these assumptions; they
are not a production safety check. This measures a favourable special case.
"""

from contextlib import ExitStack
import json
import math
import os
from pathlib import Path
import random
from select import select
import shlex
import shutil
from statistics import median
import subprocess
import sys
import tempfile
from time import perf_counter_ns
from unittest.mock import patch

from clean import prepare
from environment import report_environment
from incremental import PRICING, SOURCE, TAX, resident


def offset(seed, other):
    changes = [i for i, (a, b) in enumerate(zip(seed, other, strict=True)) if a != b]
    if len(changes) != 1:
        raise RuntimeError(f'expected one changed byte, got {len(changes)}')
    i = changes[0]
    if seed[i-2:i+8] != b'\x48\xb8' + (13).to_bytes(8, 'little') or other[i] != 14:
        raise RuntimeError('expected movabs rax, 13 -> 14')
    return i


class Receipt:
    def __init__(self, stack, compiler, project, linker, prototype):
        project.mkdir()
        prepare(project, 'receipt')
        self.project = project
        self.exe = project / 'build/receipt'
        self.prototype = prototype
        wrapper = project / 'cc'
        script = '#!/bin/sh\nset -eu\n'
        if prototype:
            # The wrapper waits while Python reads the actual link inputs.
            # Keep both ends open so a failed build cannot hang FIFO open.
            for name in ('stage', 'action'):
                os.mkfifo(project / name)
            self.stage = stack.enter_context(open(project / 'stage', 'r+b', buffering=0))
            self.action = stack.enter_context(open(project / 'action', 'r+b', buffering=0))
            script += '''dir=${2%/*}
[ "$#" = 5 ] && [ "$1" = -pie ] && [ "$2" = "$dir/program.o" ] &&
    [ "$3" = "$dir/runtime.o" ] && [ "$4" = -o ] && [ "$5" = "$dir/exe" ] || exit 2
echo "$dir" > stage
read action < action
case "$action" in
    patch) exit 0;;
    interrupt) kill -KILL $$;;
    link) ;;
    *) exit 2;;
esac
'''
        script += f'exec {shlex.quote(shutil.which("cc"))} -fuse-ld={linker} -Wl,--build-id=none "$@"\n'
        wrapper.write_text(script)
        wrapper.chmod(0o755)
        with patch.dict(os.environ, PATH=f'{project}:{os.environ["PATH"]}'):
            self.proc = stack.enter_context(resident(compiler, project, 'watch', '--stdio'))
        self.build(SOURCE, 'link')
        if prototype:
            self.image = self.exe.read_bytes()
            self.obj, self.runtime = self.inputs
        self.build(SOURCE.replace('13', '14'), 'link')
        if prototype:
            self.code = offset(self.image, self.exe.read_bytes())
            self.literal = offset(self.obj, self.inputs[0])
            if self.inputs[1] != self.runtime:
                raise RuntimeError('runtime changed during calibration')

    def stage_image(self, interrupt):
        if self.stage not in select([self.stage, self.proc.stdout], [], [], 30)[0]:
            raise RuntimeError('no cc request')
        directory = self.project / self.stage.readline().decode().strip()
        obj = (directory / 'program.o').read_bytes()
        runtime = (directory / 'runtime.o').read_bytes()
        self.inputs = obj, runtime
        if not hasattr(self, 'literal') or runtime != self.runtime or len(obj) != len(self.obj):
            return 'link'
        rate = obj[self.literal]
        expected = bytearray(self.obj)
        expected[self.literal] = rate
        if not 10 <= rate <= 99 or obj != expected:
            return 'link'
        image = bytearray(self.image)
        image[self.code] = rate
        path = directory / 'exe'
        with path.open('xb') as out:
            out.write(image[:len(image)//2] if interrupt else image)
        if interrupt:
            return 'interrupt'
        if path.read_bytes() != image:
            raise RuntimeError('staged image mismatch')
        path.chmod(0o755)
        return 'patch'

    def build(self, source, expected):
        start = perf_counter_ns()
        (self.project / PRICING).write_text(source)
        self.proc.stdin.write(b'\n')
        self.proc.stdin.flush()
        action = 'link'
        if self.prototype:
            action = self.stage_image(expected == 'interrupt')
            self.action.write((action + '\n').encode())
        if not select([self.proc.stdout], [], [], 30)[0]:
            raise TimeoutError('watch reply')
        line = self.proc.stdout.readline()
        elapsed = perf_counter_ns() - start
        fields = json.loads(line)
        if action != expected or fields['ok'] != (expected != 'interrupt'):
            raise RuntimeError((expected, action, fields))
        return elapsed / 1e6, fields


def check(exe, tax, pass_fds=()):
    run = subprocess.run([exe], input=b'200\n', capture_output=True, timeout=10, pass_fds=pass_fds)
    if run.returncode or run.stdout != f'tax={tax} total={200+tax}\n'.encode() or run.stderr:
        raise RuntimeError((tax, run))


def stress(full, trial):
    # Interrupt the linker child with only half the staged bytes present.
    before = trial.exe.read_bytes()
    trial.build(SOURCE, 'interrupt')
    if trial.exe.read_bytes() != before:
        raise RuntimeError('interrupted publication')
    old = 69
    check(trial.exe, 2 * old)
    for rate in [13, 15] * 5:
        source = SOURCE.replace('13', str(rate))
        full.build(source, 'link')
        with trial.exe.open('rb') as pin, subprocess.Popen(
                [trial.exe], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as reader:
            trial.build(source, 'patch')
            check(trial.exe, 2 * rate)
            check(f'/proc/self/fd/{pin.fileno()}', 2 * old, (pin.fileno(),))
            output, _ = reader.communicate(b'200\n', timeout=10)
            if reader.returncode or output != f'tax={2*old} total={200+2*old}\n'.encode():
                raise RuntimeError('running reader changed')
        if trial.exe.read_bytes() != full.exe.read_bytes():
            raise RuntimeError('alternating image differs')
        old = rate
    for expression, tax in [('13 / 101', 25), ('13 / 100 + 2', 28)]:
        source = SOURCE.replace('13 / 100', expression)
        full.build(source, 'link')
        trial.build(source, 'link')
        check(trial.exe, tax)
        if trial.exe.read_bytes() != full.exe.read_bytes():
            raise RuntimeError('fallback differs')
    print('Interrupted write, 10 alternations with live and pinned readers, 2 full-link fallbacks passed')


def benchmark(compiler, root, linker):
    with ExitStack() as stack:
        full = Receipt(stack, compiler, root / linker, linker, False)
        trial = Receipt(stack, compiler, root / (linker + '-patch'), linker, True)
        samples = {'link': [], 'patch': []}
        order = [('link', full), ('patch', trial)]
        rng = random.Random(13)
        for rate in range(15, 70):
            rng.shuffle(order)
            source = SOURCE.replace('13', str(rate))
            for name, case in order:
                wall, fields = case.build(source, name)
                if fields['generated'] != TAX or fields['checked'] != TAX or not fields['link_ns']:
                    raise RuntimeError(fields)
                check(case.exe, 2 * rate)
                if rate >= 20:
                    samples[name].append(dict(wall=wall, check=fields['check_ns']/1e6,
                                              codegen=fields['codegen_ns']/1e6, driver=fields['link_ns']/1e6,
                                              publish=(fields['publish_ns']-fields['link_ns'])/1e6))
            if full.exe.read_bytes() != trial.exe.read_bytes():
                raise RuntimeError(f'{linker}: image differs at rate {rate}')
        print(linker, len(trial.image), 'executable bytes; median / p95 ms')
        for name, rows in samples.items():
            for key in rows[0]:
                values = sorted(row[key] for row in rows)
                print(f'{name:6} {key:8} {median(values):8.3f} / {values[math.ceil(.95*len(values))-1]:8.3f}')
        stress(full, trial)


if __name__ == '__main__':
    compiler = Path(sys.argv[1]).resolve()
    report_environment(compiler)
    print('Resident save through watch reply; 5 warm-ups + 50 new rates, shuffled pairs (seed 13).')
    print('Driver includes cc wrapper. Publication excludes driver. Untimed two-link oracle, no build IDs.')
    with tempfile.TemporaryDirectory() as tmp:
        for linker in ('mold', 'lld', 'bfd'):
            tool = shutil.which('ld.' + linker)
            if tool:
                print(subprocess.check_output([tool, '--version'], text=True).splitlines()[0])
                benchmark(compiler, Path(tmp), linker)
            else:
                print(linker, 'unavailable')

"""Host, toolchain and compiler measurements shared by Flint benchmarks."""

import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess


def report_environment(compiler):
    # Python's os.cpu_count counts system CPUs, not the process affinity set.
    try:
        count = len(os.sched_getaffinity(0))
        label = 'available CPUs'
    except (AttributeError, OSError):
        count = os.cpu_count() or 'unknown'
        label = 'system CPUs'
    print(platform.node(), platform.platform(), count, label)
    # proc_cpuinfo(5): field names depend on the architecture.
    try:
        lines = Path('/proc/cpuinfo').read_text(errors='replace').splitlines()
    except OSError:
        lines = []
    model = next((line.partition(':')[2].strip() for line in lines if line.startswith('model name')), '')
    print('CPU:', model or platform.processor() or platform.machine() or 'unknown')
    print('Flint:', compiler, 'sha256:', hashlib.sha256(compiler.read_bytes()).hexdigest())
    for tool in ('zig', 'cc', 'ld', 'clang'):
        if shutil.which(tool):
            flag = 'version' if tool == 'zig' else '--version'
            result = subprocess.run([tool, flag], capture_output=True, text=True)
            print(tool, result.stdout.splitlines()[0] if result.returncode == 0 and result.stdout else 'unknown')


def phase_ms(fields):
    # --timings emits decimal strings; resident JSON reports use integers.
    # Older compilers may omit phases. A reported zero is still a sample.
    phases = {phase + '_ms': int(fields[phase + '_ns']) / 1e6
              for phase in ('check', 'parse', 'import', 'contracts', 'specialize', 'sema',
                            'ownership', 'codegen', 'publish', 'link') if phase + '_ns' in fields}
    # Link tools run inside publication. Subtract paired samples before ranking.
    if 'publish_ns' in fields and 'link_ns' in fields:
        phases['nonlink_ms'] = (int(fields['publish_ns']) - int(fields['link_ns'])) / 1e6
    return phases

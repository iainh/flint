"""ROADMAP 0.6: python3 tests/arm64.py path/to/flint [--prepare DIR].

Run directly on ARM64 or under qemu-aarch64. With --prepare, transfer DIR to ARM64
Linux instead and run python3 DIR/arm64.py --native there.
"""

import argparse
from pathlib import Path
import platform
import re
import shutil
import struct
import subprocess
import tempfile

from arithmetic import CASES, MAX, MIN

SCRIPT = Path(__file__).resolve()
TARGET = 'aarch64-linux-musl'
RUNNER = [] if platform.machine() in ('aarch64', 'arm64') else ['qemu-aarch64']
OPS = list(dict.fromkeys(expr for expr, _, _, _ in CASES))


def projects(root):
    receipt = root / 'receipt'
    example = SCRIPT.parents[1] / 'examples/receipt'
    receipt.mkdir()
    shutil.copy(example / 'flint.toml', receipt)
    shutil.copytree(example / 'src', receipt / 'src')

    # AAPCS64 §6.8 (Parameter passing): x0–x7, then the stack. Flint calls
    # the separately compiled int64_t adapter in src/foreign.zig, which
    # applies the header's conversions even if Clang inlines the body.
    abi = root / 'abi'
    (abi / 'src').mkdir(parents=True)
    (abi / 'flint.toml').write_text('name="abi"\n[c.lib]\nheaders=["probe.h"]\n')
    (abi / 'probe.h').write_text('''
extern long fl_main_mix(long, long, long, long, long, long, long, long, long, long);
long probe(signed char a, short b, int c, long d,
                         int e, short f, signed char g, long h,
                         long i, signed char j, short k, int l) {
    if (a != -117 || b != -30001 || c != -2000000003 || d != 4294967311L ||
        e != 123456789 || f != 30123 || g != 97 || h != -8589934609L ||
        i != 17179869203L || j != -91 || k != -29123 || l != -1900000007)
        return 0;
    // Cross the ABI in the other direction too. As in integration.py,
    // the generated function lives in a separate object from the C caller.
    return fl_main_mix(a, b, c, d, e, f, g, h, i, j);
}
signed char byte_result(void) { return -123; }
short short_result(void) { return -32123; }
int int_result(void) { return -2100000001; }
''')
    (abi / 'src/main.fl').write_text('''import c/lib
import flint/io
pub fn mix(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int) -> Int {
  a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g + 8*h + 9*i + 10*j
}
@native_only @no_suspend
pub fn main() -> Nil {
  io.println_int(unsafe { lib.probe(-117, -30001, -2000000003, 4294967311,
    123456789, 30123, 97, -8589934609, 17179869203, -91, -29123, -1900000007) })
  io.println_int(unsafe { lib.byte_result() })
  io.println_int(unsafe { lib.short_result() })
  io.println_int(unsafe { lib.int_result() })
}
''')
    # One binary keeps the native bundle small. Read operands at runtime
    # so LLVM cannot fold arithmetic or traps into the selected arm.
    maths = root / 'maths'
    (maths / 'src').mkdir(parents=True)
    (maths / 'flint.toml').write_text('name="maths"\n')
    arms = '\n'.join(f'    {i} -> {expr}' for i, expr in enumerate(OPS))
    arms += f'\n    {len(OPS)} -> countdown(x, y)'
    (maths / 'src/main.fl').write_text('''import flint/io
import flint/int
fn read() -> Int {
  case io.read_line() {
    Ok(line) -> case int.parse(line) { Ok(n) -> n Error(_) -> 0 }
    Error(_) -> 0
  }
}
pub fn main() -> Nil {
  let op = read()
  let x = read()
  let y = read()
  io.println_int(case op {
''' + arms + '''
    _ -> case [#(x, -0.0, 1.2e2 /. 2.0)] == [#(y, 0.0, 60.0)] { True -> 1 False -> 0 }
  })
}
fn countdown(n: Int, acc: Int) -> Int {
  case n {
    0 -> acc
    _ -> countdown(n - 1, acc + n % 7)
  }
}
''')
    bits = root / 'bits'
    (bits / 'src').mkdir(parents=True)
    (bits / 'flint.toml').write_text('name="bits"\n')
    shutil.copy(SCRIPT.with_name('bit_arrays.fl'), bits / 'src/main.fl')
    return receipt, abi, maths, bits


def check_elf(path):
    # System V gABI, ELF Header and Program Header; AAELF64 §5.1.
    # Read ELF64 directly so the native bundle needs no binutils.
    data = path.read_bytes()
    if data[:7] != b'\x7fELF\x02\x01\x01' or struct.unpack_from('<HH', data, 16) != (2, 183):
        raise AssertionError(f'{path}: expected little-endian ELF64 ET_EXEC, EM_AARCH64')
    offset, = struct.unpack_from('<Q', data, 32)
    size, count = struct.unpack_from('<HH', data, 54)
    if size != 56 or offset + size * count > len(data):
        raise AssertionError(f'{path}: invalid program header table')
    types = {struct.unpack_from('<I', data, offset + size * n)[0] for n in range(count)}
    if 1 not in types or types & {2, 3}:  # PT_LOAD required, no PT_DYNAMIC or PT_INTERP
        raise AssertionError(f'{path}: expected a static executable, segment types {types}')


def run(directory, runner):
    def check(name, stdin, stdout, status=0, stderr=''):
        p = subprocess.run([*runner, directory / name], input=stdin, capture_output=True,
                           encoding='utf-8', timeout=30)
        if p.returncode != status or p.stdout != stdout or not re.fullmatch(stderr, p.stderr):
            raise AssertionError(f'{name} input {stdin!r}: expected {(status, stdout, stderr)!r}, '
                                 f'got {(p.returncode, p.stdout, p.stderr)!r}')

    # DESIGN §14 and tests/integration.py: multiplication traps before
    # division. Divide the magnitude first to truncate towards zero.
    check('bits', '', '')
    check('receipt', '200\n', 'tax=26 total=226\n')
    check('receipt', '-199\n', 'tax=-25 total=-224\n')
    for invalid in ('oops', MAX + 1, MIN - 1):
        check('receipt', f'{invalid}\n', '', 1, 'invalid input\n')
    for limit in (MIN, MAX):
        sign = -1 if limit < 0 else 1
        amount = sign * (abs(limit) // 13)
        tax = sign * (abs(amount) * 13 // 100)
        check('receipt', f'{amount}\n', f'tax={tax} total={amount + tax}\n')
        for overflow in (amount + sign, limit):
            check('receipt', f'{overflow}\n', '', 70, r'(?:.*/)?pricing\.fl:2:10: integer overflow\n')
    values = [-117, -30001, -2000000003, 4294967311, 123456789, 30123, 97, -8589934609, 17179869203, -91]
    mixed = sum(i * v for i, v in enumerate(values, 1))
    check('abi', '', f'{mixed}\n-123\n-32123\n-2100000001\n')
    for expr, x, y, expected in CASES:
        op = OPS.index(expr)
        stdin = f'{op}\n{x}\n{y}\n'
        if isinstance(expected, int):
            check('maths', stdin, f'{expected}\n')
        else:
            column = 10 if expr == '-x' else 12
            check('maths', stdin, '', 70, rf'(?:.*/)?main\.fl:{14 + op}:{column}: {expected}\n')

    # DESIGN §§13–14: self-tail calls reuse the frame, but the decrement
    # and accumulator still trap at their own operators in release builds.
    op = len(OPS)
    check('maths', '-1\n7\n7\n', '1\n')
    check('maths', '-1\n7\n8\n', '0\n')
    check('maths', f'{op}\n{MIN}\n0\n', '', 70, rf'(?:.*/)?main\.fl:{21 + op}:22: integer overflow\n')
    check('maths', f'{op}\n1\n{MAX}\n', '', 70, rf'(?:.*/)?main\.fl:{21 + op}:31: integer overflow\n')
    check('maths', f'{op}\n0\n-9\n', '-9\n')
    # 142857 complete cycles of residues 0 through 6, then one extra 1.
    check('maths', f'{op}\n1000000\n0\n', f'{142857 * 21 + 1}\n')


def check_target_name(flint, root):
    arm_flags = ('--release', '--target', TARGET)
    for first, second in (((), arm_flags), (arm_flags, ())):
        project = root / ('arm-first' if first else 'host-first')
        (project / 'src').mkdir(parents=True)
        (project / 'flint.toml').write_text(f'name="{TARGET}"\n')
        (project / 'src/main.fl').write_text('''import flint/io
pub fn main() -> Nil { io.println_int(42) }
''')
        for flags in (first, second):
            subprocess.run([flint, 'build', *flags], cwd=project, check=True, timeout=180)
        host = project / 'build' / TARGET
        arm = project / 'build' / '.targets' / TARGET / 'release' / TARGET
        check_elf(arm)
        for command in ([host], [*RUNNER, arm]):
            output = subprocess.check_output(command, timeout=30)
            if output != b'42\n':
                raise AssertionError(f'{command}: unexpected output {output!r}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('flint', nargs='?', type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--prepare', type=Path, metavar='DIR')
    mode.add_argument('--native', action='store_true')
    args = parser.parse_args()
    if args.native:
        if args.flint or platform.system() != 'Linux' or platform.machine() not in ('aarch64', 'arm64'):
            parser.error('run --native without Flint on ARM64 Linux')
        for name in ('receipt', 'abi', 'maths', 'bits'):
            check_elf(SCRIPT.parent / name)
        run(SCRIPT.parent, [])
    else:
        if not args.flint:
            parser.error('provide the path to flint')
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            directory = args.prepare or root / 'bin'
            directory.mkdir(parents=True, exist_ok=True)
            for project in projects(root):
                subprocess.run([args.flint.resolve(), 'build', '--release', '--target', TARGET],
                               cwd=project, check=True, timeout=180)
                binary = project / 'build' / TARGET / 'release' / project.name
                check_elf(binary)
                shutil.copy(binary, directory / project.name)
            if args.prepare:
                shutil.copy(SCRIPT, directory / SCRIPT.name)
                shutil.copy(SCRIPT.with_name('arithmetic.py'), directory)
                return
            check_target_name(args.flint.resolve(), root)
            run(directory, RUNNER)
    print('ARM64 receipt and C ABI checks passed')


if __name__ == '__main__':
    main()

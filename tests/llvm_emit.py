#!/usr/bin/env python3
"""Check flint-llvm's diagnostics and output files. Usage: llvm_emit.py flint-llvm"""
import os
import subprocess
import sys
import tempfile

TOOL = os.path.abspath(sys.argv[1])
VALID = "define i64 @answer() {\n  ret i64 42\n}\n"
# Parses, but %x uses %y before its definition in the same block.
UNVERIFIED = """define i32 @loop() {
entry:
  %x = add i32 %y, 1
  %y = add i32 %x, 1
  ret i32 %x
}
"""


def run(source, output, directory):
    path = os.path.join(directory, "input.ll")
    with open(path, "w") as f:
        f.write(source)
    return subprocess.run([TOOL, path, output], capture_output=True)


def failed(result, needle):
    assert result.returncode == 1, result
    assert result.stdout == b"", result
    stderr = result.stderr.decode()
    assert stderr.startswith("flint-llvm: ") and needle in stderr, stderr


with tempfile.TemporaryDirectory() as d:
    out = os.path.join(d, "out.o")
    result = run(VALID, out, d)
    assert result.returncode == 0 and result.stderr == b"", result
    with open(out, "rb") as f:
        written = f.read()
    assert written[:4] in (b"\x7fELF", b"\xcf\xfa\xed\xfe"), written[:4]

    # A pipe receives the same object, and stdout is flushed rather than closed.
    result = run(VALID, "-", d)
    assert result.returncode == 0 and result.stdout == written, result

    # A failure before writing leaves an earlier object alone.
    failed(run("define i64 @broken( {", out, d), "input.ll")
    failed(run(UNVERIFIED, out, d), "invalid module")
    assert os.path.exists(out)
    failed(run(VALID, os.path.join(d, "missing", "out.o"), d), "No such file or directory")
    failed(subprocess.run([TOOL, os.path.join(d, "absent.ll"), out], capture_output=True), "absent.ll")

    if os.path.exists("/dev/full"):
        failed(run(VALID, "/dev/full", d), os.strerror(28))  # ENOSPC
        assert os.path.exists("/dev/full")
        # Remove the truncated file when the write fails after opening it.
        result = subprocess.run(["sh", "-c", 'ulimit -f 0; trap "" XFSZ; exec "$0" "$1" "$2"',
                                 TOOL, os.path.join(d, "input.ll"), out], capture_output=True)
        assert result.returncode == 1 and b"flint-llvm: " in result.stderr, result
        assert not os.path.exists(out)
print("llvm_emit: ok")

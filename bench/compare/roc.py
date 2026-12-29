"""Roc 0.1.0 with the prebuilt basic-cli host (no local Zig or Rust build)."""

import os
from pathlib import Path
import subprocess


PLATFORM = (
    "https://github.com/roc-lang/basic-cli/releases/download/0.29.0/"
    "9WyaGWRAjfxQYBS6Q1BkXR3F1mauDvLUzQDaQmLVAWWC.tar.zst"
)
NOTES = (
    "Roc 0.1.0: roc build --opt=dev (native) or --opt=speed (bundled LLVM 22.1.8), "
    "roc check for diagnostics. Checked U64 arithmetic. Linux x64musl static executable "
    "includes basic-cli 0.29.0 and Roc runtime. roc deps before timing; shared "
    "packages, isolated compiler cache. Watch uses roc build --watch."
)


def write(root, workload, edit):
    if edit not in ("base", "private", "public"):
        raise ValueError(edit)
    param = ", extra" if edit == "public" else ""
    arg = ", 3" if edit == "public" else ""
    add = " + extra" if edit == "public" else ""
    sources = {}
    # Like basic-cli's Stdin.roc, expose methods on an empty type. Helpers stay outside.
    if workload == "chain":
        entry = "M0"
        for i in range(9):
            sources[f"M{i}.roc"] = f"""import M{i + 1}

M{i} :: [].{{
    step = |n| M{i + 1}.step(n{arg if i == 8 else ''}) + {i + 1}
}}
"""
        sources["M9.roc"] = f"""M9 :: [].{{
    step = |n{param}| finish(n){add}
}}

finish = |n| n + {12 if edit == 'private' else 10}
"""
        body = "Stdout.line!(M0.step(n).to_str())?"
    elif workload in ("receipt", "batch"):
        entry = "Pricing"
        sources["Pricing.roc"] = f"""Pricing :: [].{{
    calculate_tax = |n{param}| tax(n){add}
}}

tax = |n| U64.div_by(n * {15 if edit == 'private' else 13}, 100)
"""
        if workload == "receipt":
            body = f"""tax = Pricing.calculate_tax(n{arg})
    Stdout.line!("tax=${{tax.to_str()}} total=${{(n + tax).to_str()}}")?"""
        else:
            body = f"""var $i = 1
    var $sum = 0
    while $i <= n {{
        $sum = $sum + Pricing.calculate_tax($i % 10000{arg})
        $i = $i + 1
    }}
    Stdout.line!($sum.to_str())?"""
    else:
        raise ValueError(workload)

    sources["main.roc"] = f"""app [main!] {{ pf: platform "{PLATFORM}" }}

import pf.Stdin
import pf.Stdout
import {entry}

main! = |_args| {{
    line = Stdin.line!()?
    n = U64.from_str(line)?
    {body}
    Ok({{}})
}}
"""
    for name, source in sources.items():
        path = root / name
        if not path.exists() or path.read_text() != source:
            path.write_text(source)


def prepare(root):
    # roc deps resolves the platform and its imports without compiling main.roc.
    subprocess.run(["roc", "deps", "main.roc"], cwd=root, check=True, stdout=subprocess.DEVNULL)
    # A new source path alone still hits Roc's content-addressed files-v2.
    packages = Path(os.environ.get('XDG_CACHE_HOME', Path.home() / '.cache')) / 'roc/packages'
    cache = root.parent / 'cache'
    (cache / 'roc').mkdir(parents=True)
    (cache / 'roc/packages').symlink_to(packages, target_is_directory=True)
    os.environ['XDG_CACHE_HOME'] = str(cache)


def build(root, mode):
    if mode == "check":
        return ["roc", "check", "main.roc"]
    opt = {"dev": "dev", "opt": "speed"}.get(mode)
    if opt is None:
        return None
    return ["roc", "build", f"--opt={opt}", "--output=main", "main.roc"]


def run(root, mode):
    return ["./main"] if mode in ("dev", "opt") else None


def files(root, mode):
    return [root.resolve() / "main"] if mode in ("dev", "opt") else []

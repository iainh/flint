"""Generate a standalone Dune project for each OCaml workload."""

NOTES = (
    'Debian trixie ocaml 5.3.0-3, ocaml-dune 3.17.2-1+b1. Native ocamlopt '
    '(classic backend, no Flambda), -g in both profiles. Dune dev uses -opaque; '
    'release allows cross-module optimization. Default safety checks, no -unsafe; '
    '63-bit int arithmetic wraps on amd64. The executable includes the OCaml 5.3.0 '
    'runtime and GC. Dune @check (dev) emits bytecode objects and type annotations '
    'without linking. Each invocation reuses only local _build state, shared Dune '
    'cache disabled. No external packages.'
)


def write(root, workload, edit):
    sources = {
        'dune-project': '(lang dune 3.17)\n',
        'dune': '(executable (name main) (modes native))\n',
    }
    # The leaf interface hides the helper and changes only for a public edit.
    public = edit == 'public'
    signature = 'int -> int -> int' if public else 'int -> int'
    parameter = ' extra' if public else ''
    addition = ' + extra' if public else ''
    argument = ' 3' if public else ''
    main = 'let () =\n  let n = read_int () in\n'
    if workload == 'chain':
        for i in range(9):
            arg = argument if i == 8 else ''
            sources[f'm{i}.ml'] = f'let step n = M{i+1}.step n{arg} + {i+1}\n'
        amount = 12 if edit == 'private' else 10
        sources['m9.mli'] = f'val step : {signature}\n'
        sources['m9.ml'] = (
            f'let increment n = n + {amount}\n'
            f'let step n{parameter} = increment n{addition}\n'
        )
        main += '  print_int (M0.step n); print_newline ()\n'
    else:
        rate = 15 if edit == 'private' else 13
        sources['pricing.mli'] = f'val calculate_tax : {signature}\n'
        sources['pricing.ml'] = (
            f'let tax n = n * {rate} / 100\n'
            f'let calculate_tax n{parameter} = tax n{addition}\n'
        )
        if workload == 'receipt':
            main += (
                f'  let tax = Pricing.calculate_tax n{argument} in\n'
                '  Printf.printf "tax=%d total=%d\\n" tax (n + tax)\n'
            )
        elif workload == 'batch':
            main += (
                '  let sum = ref 0 in\n'
                '  for i = 1 to n do\n'
                f'    sum := !sum + Pricing.calculate_tax (i mod 10000){argument}\n'
                '  done;\n'
                '  print_int !sum; print_newline ()\n'
            )
        else:
            raise ValueError(workload)
    sources['main.ml'] = main
    for name, text in sources.items():
        path = root / name
        if not path.exists() or path.read_text() != text:
            path.write_text(text)


def build(root, mode):
    profile = {'dev': 'dev', 'opt': 'release', 'check': 'dev'}[mode]
    target = '@check' if mode == 'check' else 'main.exe'
    return ['dune', 'build', '--root', '.', '--cache=disabled', '--profile', profile, target]


def run(root, mode):
    return [str(path) for path in files(root, mode)]


def files(root, mode):
    if mode != 'check':
        yield root.resolve() / '_build/default/main.exe'

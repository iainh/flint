"""Generate the same module boundaries for both Flint backends."""

NOTES = ('Flint 0.12.0, direct x86-64 ELF or Clang -O2, checked signed Int, '
         'project-local Core, native fragments and verified development links.')


def write(root, workload, edit):
    src = root / 'src'
    src.mkdir(exist_ok=True)
    sources = {}
    param, arg, extra = (', delta: Int', ', 3', ' + delta') if edit == 'public' else ('', '', '')
    if workload == 'chain':
        for i in range(9):
            call = f'm{i+1}.step(n{arg if i == 8 else ""})'
            sources[f'm{i}'] = f'import m{i+1}\npub fn step(n: Int) -> Int {{ {call} + {i+1} }}\n'
        sources['m9'] = f'''fn leaf(n: Int) -> Int {{ n + {12 if edit == 'private' else 10} }}
pub fn step(n: Int{param}) -> Int {{ leaf(n){extra} }}
'''
        body = 'import m0\nfn print(n: Int) -> Nil { io.println_int(m0.step(n)) }'
    else:
        sources['pricing'] = f'''fn tax(n: Int) -> Int {{ n * {15 if edit == 'private' else 13} / 100 }}
pub fn calculate_tax(n: Int{param}) -> Int {{ tax(n){extra} }}
'''
        if workload == 'receipt':
            body = f'''import pricing
import flint/string
fn print(n: Int) -> Nil {{
  let t = pricing.calculate_tax(n{arg})
  let tax = string.concat("tax=", int.to_string(t))
  io.println(string.concat(tax, string.concat(" total=", int.to_string(n + t))))
}}'''
        else:
            # A strict accumulator lets both backends lower the self call to
            # a loop (DESIGN §13), without allocating a list of all amounts.
            body = f'''import pricing
fn sum(i: Int, total: Int) -> Int {{
  case i {{
    0 -> total
    _ -> sum(i - 1, total + pricing.calculate_tax(i % 10000{arg}))
  }}
}}
fn print(n: Int) -> Nil {{ io.println_int(sum(n, 0)) }}'''
    sources['main'] = f'''import flint/io
import flint/int
{body}
pub fn main() -> Int {{
  case io.read_line() {{
    Ok(line) -> case int.parse(line) {{ Ok(n) -> {{ print(n) 0 }} Error(_) -> 1 }}
    Error(_) -> 1
  }}
}}
'''
    manifest = root / 'flint.toml'
    if not manifest.exists():
        manifest.write_text('name="probe"\n')
    for name, source in sources.items():
        path = src / f'{name}.fl'
        if not path.exists() or path.read_text() != source:
            path.write_text(source)


def build(root, mode):
    return ['flint', 'check'] if mode == 'check' else ['flint', 'build', *(['--release'] if mode == 'opt' else [])]


def run(root, mode):
    return ['./build/probe']


def files(root, mode):
    return [root / 'build/probe']

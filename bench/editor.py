"""Linux stdio latency: python3 bench/editor.py path/to/flint [path/to/front]"""

import json
from pathlib import Path
from select import select
import shutil
from statistics import median
import sys
from tempfile import TemporaryDirectory
from time import perf_counter_ns

from environment import report_environment
from frontend import generate, ROOT
from incremental import resident


def send(proc, method, params, **fields):
    body = json.dumps(dict(jsonrpc='2.0', method=method, params=params, **fields)).encode()
    proc.stdin.write(f'Content-Length: {len(body)}\r\n\r\n'.encode() + body)
    proc.stdin.flush()


def receive(proc):
    # Each edit below produces exactly one notification on the edited file.
    if not select([proc.stdout], [], [], 30)[0]:
        raise TimeoutError(proc.args)
    header = proc.stdout.readline()
    assert header.startswith(b'Content-Length: ') and proc.stdout.readline() == b'\r\n', header
    return json.loads(proc.stdout.read(int(header.split(b':')[1])))


def measure(compiler, project, command, target):
    path = project / 'src/main.fl'
    source = path.read_text()
    uri = path.as_uri()
    start = perf_counter_ns()
    with resident(compiler, project, command) as proc:
        send(proc, 'initialize', {'capabilities': {}, 'rootUri': project.as_uri()}, id=1)
        assert receive(proc)['id'] == 1
        send(proc, 'initialized', {})
        send(proc, 'textDocument/didOpen', {'textDocument': {
            'uri': uri, 'languageId': 'flint', 'version': 1, 'text': source}})
        report = receive(proc)['params']
        assert report['uri'] == uri and not report['diagnostics'], report
        print(f'launch to first check: {(perf_counter_ns() - start) / 1e6:.2f} ms')
        samples = {'error': [], 'repair': []}
        for version in range(2, 44):
            kind = 'repair' if version % 2 else 'error'
            value = str(version) if kind == 'repair' else 'False'
            text = source + f'\nfn edit_probe() -> Int {{ {value} }}\n'
            start = perf_counter_ns()
            send(proc, 'textDocument/didChange', {'textDocument': {'uri': uri, 'version': version},
                                                  'contentChanges': [{'text': text}]})
            report = receive(proc)['params']
            elapsed = (perf_counter_ns() - start) / 1e6
            assert (report['uri'], report['version']) == (uri, version), report
            errors = report['diagnostics']
            if kind == 'error':
                assert len(errors) == 1 and 'type mismatch' in errors[0]['message'], report
            else:
                assert not errors, report
            if version >= 4:
                samples[kind].append(elapsed)
        # Keep lazy indexing out of the edit loop and measure its first use.
        module, _, name = target.rpartition('.')
        prefix = source[:source.rindex(target) + len(target) - len(name)]
        position = {'line': prefix.count('\n'), 'character': len(prefix.split('\n')[-1]) + 1}
        dest = project / 'src' / f'{module}.fl' if module else path
        lines = dest.read_text().splitlines()
        times = []
        for i in range(21):
            start = perf_counter_ns()
            send(proc, 'textDocument/definition', {'textDocument': {'uri': uri}, 'position': position}, id=i + 3)
            reply = receive(proc)
            times.append((perf_counter_ns() - start) / 1e6)
            assert reply['id'] == i + 3, reply
            loc = reply['result']
            if isinstance(loc, list):
                loc, = loc
            assert loc['uri'] == dest.as_uri() and name in lines[loc['range']['start']['line']], loc
        print(f'definition first / warm median / p95: {times[0]:.2f} / {median(times[1:]):.2f} / {sorted(times[1:])[18]:.2f} ms')
        for method in ('completion', 'hover'):
            times = []
            for i in range(21):
                start = perf_counter_ns()
                send(proc, 'textDocument/' + method, {'textDocument': {'uri': uri}, 'position': position}, id=i + 24)
                reply = receive(proc)
                times.append((perf_counter_ns() - start) / 1e6)
                assert reply['id'] == i + 24, reply
                result = reply['result']
                if method == 'completion':
                    items = result['items'] if isinstance(result, dict) else result
                    assert any(item['label'] == name for item in items), items
                else:
                    assert name in str(result['contents']), result
            print(f'{method} warm median / p95: {median(times[1:]):.2f} / {sorted(times[1:])[18]:.2f} ms')
        send(proc, 'shutdown', None, id=2)
        assert receive(proc) == {'jsonrpc': '2.0', 'id': 2, 'result': None}
        send(proc, 'exit', None)
    for kind, values in samples.items():
        print(f'{kind} median / p95: {median(values):.2f} / {sorted(values)[18]:.2f} ms')
    assert not (project / 'build').exists() and path.read_text() == source


if __name__ == '__main__':
    servers = [(Path(sys.argv[1]).resolve(), 'lsp')]
    if len(sys.argv) > 2:
        servers.append((Path(sys.argv[2]).resolve(), '--lsp'))
    for compiler, _ in servers:
        report_environment(compiler)
    for case, target in [('examples/receipt', 'pricing.calculate_tax'), ('compiler', 'resolve.manifest'),
                         ('generated', 'part_0.add_0'), ('examples/directory', 'find_user')]:
        print(case)
        with TemporaryDirectory() as tmp:
            project = Path(tmp).resolve()
            if case == 'generated':
                generate(project)
            else:
                shutil.copy(ROOT / case / 'flint.toml', project)
                shutil.copytree(ROOT / case / 'src', project / 'src')
            for compiler, command in servers:
                if case == 'examples/directory' and command == '--lsp':
                    continue  # front rejects C imports before type checking.
                print(compiler.name, command)
                measure(compiler, project, command, target)

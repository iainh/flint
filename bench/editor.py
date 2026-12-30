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


def measure(compiler, project, command):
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
    for case in ('examples/receipt', 'compiler', 'generated', 'examples/directory'):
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
                measure(compiler, project, command)

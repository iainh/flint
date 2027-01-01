"""Run the development extension in an isolated VS Code instance: vscode.py Code.exe front.exe."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
code, front = (Path(arg).resolve() for arg in sys.argv[1:])
with tempfile.TemporaryDirectory() as tmp:
    profile = Path(tmp) / 'profile'
    project = Path(tmp) / 'receipt café'
    shutil.copytree(root / 'examples/receipt', project, ignore=shutil.ignore_patterns('build'))
    (profile / 'User').mkdir(parents=True)
    (profile / 'User/settings.json').write_text(json.dumps({
        'flint.server': 'front', 'flint.serverPath': str(front),
        '[flint]': {'editor.codeActionsOnSave': {'source.fixAll.flint': 'explicit'}},
        'files.autoSave': 'off', 'telemetry.telemetryLevel': 'off', 'update.mode': 'none',
    }))
    subprocess.run([code, '--disable-gpu', '--disable-workspace-trust', '--disable-extensions',
                    '--skip-welcome', '--skip-release-notes', f'--user-data-dir={profile}',
                    f'--extensions-dir={tmp}/extensions', f'--extensionDevelopmentPath={root / "editors/vscode"}',
                    f'--extensionTestsPath={root / "tests/vscode.js"}', project], check=True, timeout=120)
    assert (project / 'passed').is_file(), 'VS Code exited without running the extension tests'

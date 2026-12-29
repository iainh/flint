"""An oversized edit must not take down the resident editor."""

import json
from pathlib import Path
import subprocess
import sys
import unittest


class ParserLimits(unittest.TestCase):
    def test_editor_recovers(self):
        def overlay(expr):
            text = f'fn id(x: Int) -> Int {{ x }}\npub fn calculate_tax(amount: Int) -> Int {{\n  {expr}\n}}'
            return json.dumps({'path': 'src/pricing.fl', 'text': text}) + '\n'

        # The mixed chain fits exactly at the 256-level limit.
        valid = 'amount' + ' + 1' * 128 + ' |> id' * 127
        for expr in ('amount' + ' + 1' * 19_999, 'amount' + ' |> id' * 19_999,
                     valid + ' |> id',
                     'amount |> id(' * 1000 + '1' + ')' * 1000,
                     'id(' * 150 + 'amount' + ' + 1' * 150 + ')' * 150):
            with self.subTest(prefix=expr[:20], size=len(expr)):
                result = subprocess.run(
                    [FLINT, 'editor'], cwd=Path(__file__).resolve().parents[1] / 'examples/receipt',
                    input=overlay(expr) + overlay(valid),
                    text=True, capture_output=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stderr)
                failure, repair = map(json.loads, result.stdout.splitlines())
                self.assertFalse(failure['ok'], failure)
                self.assertRegex(failure['diagnostic'], r'pricing\.fl:3:\d+: nesting too deep')
                self.assertTrue(repair['ok'], repair)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()

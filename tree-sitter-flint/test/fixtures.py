"""Run the compiler's positive syntax fixtures through the generated parser."""

from pathlib import Path
import subprocess
import sys
import unittest

GRAMMAR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(GRAMMAR.parent / 'tests'))
import frontend


def parse(project, mode):
    if mode == '--tree':
        subprocess.run(['tree-sitter', 'parse', '--quiet', *sorted((project / 'src').rglob('*.fl'))],
                       cwd=GRAMMAR, check=True)


if __name__ == '__main__':
    # Reuse the fixture writers without building either compiler or running
    # semantic and project checks that a syntax grammar cannot perform.
    suite = unittest.TestSuite()
    for name in ('test_syntax', 'test_callback_types', 'test_pattern_locations', 'test_piped_use'):
        case = frontend.FrontEnd(name)
        case.compare = parse
        suite.addTest(case)
    sys.exit(not unittest.TextTestRunner().run(suite).wasSuccessful())

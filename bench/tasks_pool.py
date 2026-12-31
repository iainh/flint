"""Compare task.map wall time and peak RSS on Linux: tasks_pool.py OLD NEW."""

import csv
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile
from time import perf_counter_ns

from tasks import SOURCE


UNEVEN = '''import flint/io
import flint/list
import flint/task

type Item { Item(Int) }

fn range(n: Int, acc: List(Item)) -> List(Item) {
  case n {
    0 -> acc
    _ -> range(n - 1, [Item(n), ..acc])
  }
}

fn mix(n: Int, x: Int) -> Int {
  case n {
    0 -> x
    _ -> mix(n - 1, (x * 17 + 3) % 1000000007)
  }
}

@native_only
pub fn main() -> Int {
  case task.read_ints() {
    Ok([n]) -> case task.map(range(n, []), fn(item) {
      case item {
        Item(x) -> case x % 97 {
          0 -> Item(mix(1024, x))
          _ -> item
        }
      }
    }) {
      Ok(values) -> {
        io.println_int(list.fold(values, 0, fn(acc, item) {
          case item { Item(x) -> (acc * 31 + x) % 1000000007 }
        }))
        0
      }
      Error(_) -> 1
    }
    _ -> 1
  }
}
'''


def main(old, new):
    count = 400_003
    rng = random.Random(13)
    writer = csv.writer(sys.stdout, lineterminator='\n')
    writer.writerow(('round', 'work', 'variant', 'workers', 'elapsed_ns', 'peak_kib', 'checksum'))
    with tempfile.TemporaryDirectory() as tmp:
        runs = []
        for work, source in [('cheap', SOURCE), ('uneven', UNEVEN)]:
            checksum = 0
            for x in range(1, count + 1):
                if work == 'cheap':
                    x = x * 13 // 100
                elif x % 97 == 0:
                    for _ in range(1024):
                        x = (x * 17 + 3) % 1_000_000_007
                checksum = (checksum * 31 + x) % 1_000_000_007
            for variant, compiler in [('baseline', old), ('candidate', new)]:
                root = Path(tmp) / work / variant
                (root / 'src').mkdir(parents=True)
                (root / 'flint.toml').write_text('name="probe"\n')
                (root / 'src/main.fl').write_text(source)
                subprocess.run([Path(compiler).resolve(), 'build', '--release'], cwd=root,
                               check=True, stdout=sys.stderr)
                for workers in (1, 2):
                    runs.append((root, work, variant, workers, checksum))

        for index in range(21):
            rng.shuffle(runs)
            for root, work, variant, workers, checksum in runs:
                env = dict(os.environ, FLINT_WORKERS=str(workers))
                start = perf_counter_ns()
                output = subprocess.check_output(
                    ['/usr/bin/time', '-f', '%M', '-o', 'rss', './build/probe'],
                    cwd=root, input=f'{count}\n', text=True, env=env, timeout=60)
                elapsed = perf_counter_ns() - start
                if output != f'{checksum}\n':
                    raise RuntimeError(f'{work} {variant} {workers}: {output!r} != {checksum}')
                if index:
                    writer.writerow((index, work, variant, workers, elapsed,
                                     int((root / 'rss').read_text()), checksum))


if __name__ == '__main__':
    main(*sys.argv[1:])

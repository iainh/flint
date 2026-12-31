"""Regenerate summary.csv and the figure from samples.csv, without compilers."""

import argparse
import csv
from pathlib import Path
from statistics import median, quantiles

import matplotlib.pyplot as plt
from matplotlib.patches import Rectangle


NAMES = {'flint-zig': 'Flint · Zig', 'flint-self': 'Flint · self', 'rust': 'Rust',
         'zig': 'Zig', 'ocaml': 'OCaml', 'roc': 'Roc', 'cpp': 'C++', 'blood': 'Blood', 'go': 'Go'}
CASES = {'receipt': 'Receipt', 'chain': '10 modules', 'batch': 'Tax loop',
         'fib': 'Fibonacci', 'collection': 'Collection', 'logs': 'Access logs', 'cache': 'LRU cache'}
METRICS = [('build_ms', 'Clean build', 'ms'), ('build_MiB', 'Compiler peak RSS', 'MiB'),
           ('stripped_KiB', 'Stripped executable', 'KiB'), ('run_ms', 'Execution', 'ms'),
           ('run_MiB', 'Program peak RSS', 'MiB')]


def summarize(folder):
    groups = {(case, name): {} for case in CASES for name in NAMES}
    with (folder / 'samples.csv').open() as stream:
        for row in csv.DictReader(stream):
            group = groups[row['case'], row['compiler']]
            r = int(row['round'])
            if r in group:
                raise ValueError(f'Duplicate sample: {row}')
            group[r] = row
    rounds = len(next(iter(groups.values()))) - 1
    if rounds < 2 or any(set(g) != set(range(rounds + 1)) for g in groups.values()):
        raise ValueError('Expected a warm-up and at least two complete rounds')
    results = {}
    for key, group in groups.items():
        rows = [group[i] for i in range(1, rounds + 1)]
        builds = [int(row['build_ns']) / 1e6 for row in rows]
        runs = [int(row[f'run{i}_ns']) / 1e6 for row in rows for i in range(1, 6)]
        stats = {}
        for label, values in [('build', builds), ('run', runs)]:
            q1, mid, q3 = quantiles(values, method='inclusive')
            stats.update({label + '_ms': mid, label + '_q1_ms': q1, label + '_q3_ms': q3})
        for field, label in [('build_KiB', 'build_MiB'), ('run_KiB', 'run_MiB'),
                             ('bytes', 'original_KiB'), ('stripped_bytes', 'stripped_KiB')]:
            stats[label] = median(int(row[field]) for row in rows) / 1024
        results[key] = stats
    with (folder / 'summary.csv').open('w') as stream:
        writer = csv.writer(stream, lineterminator='\n')
        writer.writerow(['case', 'compiler', 'builds', 'runs', *stats])
        for key, values in results.items():
            writer.writerow([*key, rounds, rounds * 5, *(round(x, 6) for x in values.values())])
    return rounds, results


def plot(folder, rounds, results):
    ink, muted = '#142c3e', '#455e72'
    colours = {'flint-zig': '#06776e', 'flint-self': '#5147ae'}
    section = 63 + 31 * len(NAMES)
    height = 200 + section * len(METRICS)
    page_width = 240 + 192 * len(CASES)
    fig = plt.figure(figsize=(page_width / 100, height / 100), dpi=150)
    ax = fig.add_axes([0, 0, 1, 1], xlim=(0, page_width), ylim=(height, 0))
    ax.axis('off')

    def label(x, y, text, size=11, colour=ink, bold=False, align='left'):
        ax.text(x, y, text, va='center', ha=align, fontsize=size, color=colour,
                fontweight='bold' if bold else 'normal')

    label(35, 40, 'Nine native compilers, seven workloads', 22, bold=True)
    label(35, 81, f'Linux x86-64    /    Medians of {rounds} builds and {rounds*5} runs per cell    /    Lower is better', 12, muted)
    label(35, 111, 'Compare bars within each column and metric. Each scale starts at zero and ends at the largest value.', 11, muted)
    for j, (field, title, unit) in enumerate(METRICS):
        top = 152 + j * section
        ax.add_patch(Rectangle((24, top - 17), page_width - 48, 36, color='#edf2f6'))
        label(35, top, title, 11, bold=True)
        label(35, top + 32, unit, 10, muted)
        for i, (name, display) in enumerate(NAMES.items()):
            y = top + 51 + i * 31
            label(35, y, display, colour=colours.get(name, ink), bold=name in colours)
        for k, (case, display) in enumerate(CASES.items()):
            x = 223 + k * 192
            label(x + 85, top, display, 11, bold=True, align='center')
            values = [results[case, name][field] for name in NAMES]
            for i, (name, value) in enumerate(zip(NAMES, values)):
                y = top + 51 + i * 31
                width = 94 * value / max(values)
                colour = colours.get(name, '#92a9ba')
                ax.add_patch(Rectangle((x, y - 6), width, 12, color=colour, linewidth=0))
                # Mark the endpoint even when a small executable occupies less than a pixel.
                ax.plot(x + width, y, marker='|', markersize=9, color=colour)
                digits = 2 if value < 10 else 1 if value < 1000 else 0
                label(x + 169, y, f'{value:,.{digits}f}', align='right', bold=value == min(values))
    label(35, height - 45, 'Flint · Zig = bootstrap compiler     /     Flint · self = self-hosted compiler     /     Bold numbers mark column minima.', 11, muted)
    label(35, height - 19, 'Build RSS is the largest individual process. Execution includes startup, input, output and exit. Sizes exclude shared libraries.', 10, muted)
    fig.savefig(folder / 'comparison.png')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path, nargs='?', default=Path(__file__).parent)
    args = parser.parse_args()
    plot(args.folder, *summarize(args.folder))

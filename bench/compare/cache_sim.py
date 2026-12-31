"""Two-way LRU, write-allocate, write-back. Report hits, misses, evictions and
dirty evictions (no final flush), one per line. Each set stores MRU then LRU;
zero is invalid and the low bit of each nonzero entry is the dirty flag.

Three of every four accesses sample a hot 384-line region. The fourth samples
all 8192 lines. Both the line and the write decision use the same LCG draw.
"""

from . import roc, zig


SIZE = 2_000_000


def answer(n):
    # Reference: ordered maps of full line addresses to dirty flags, oldest first.
    sets = [{} for _ in range(256)]
    state = 1
    hits = misses = evictions = writebacks = 0
    for i in range(n):
        state = state * 48271 % 2147483647
        line = state % (8192 if i % 4 == 0 else 384)
        ways = sets[line % 256]
        dirty = state % 5 == 0
        if line in ways:
            hits += 1
            dirty |= ways.pop(line)
        else:
            misses += 1
            if len(ways) == 2:
                evictions += 1
                writebacks += ways.pop(next(iter(ways)))
        ways[line] = dirty
    return f'{hits}\n{misses}\n{evictions}\n{writebacks}\n'.encode()


FLINT = '''import flint/array
import flint/int
import flint/io

fn run(i: Int, n: Int, seed: Int, lines: Array(Int), hits: Int, misses: Int, evictions: Int, writes: Int) -> Nil {
  case i == n {
    True -> {
      io.println_int(hits)
      io.println_int(misses)
      io.println_int(evictions)
      io.println_int(writes)
    }
    False -> {
      let state = seed * 48271 % 2147483647
      let line = case i % 4 { 0 -> state % 8192 _ -> state % 384 }
      let idx = line % 256 * 2
      let tag = line / 256 + 1
      let assert Ok(a) = array.get(lines, idx)
      let assert Ok(b) = array.get(lines, idx + 1)
      let first = a / 2 == tag
      let hit = first || b / 2 == tag
      let old = case first { True -> a False -> b }
      let dirty = case state % 5 == 0 || (hit && old % 2 == 1) { True -> 1 False -> 0 }
      let next = array.set_or_keep(lines, idx, tag * 2 + dirty)
      let updated = case first { True -> next False -> array.set_or_keep(next, idx + 1, a) }
      case hit {
        True -> run(i + 1, n, state, updated, hits + 1, misses, evictions, writes)
        False -> {
          let evicted = case b { 0 -> 0 _ -> 1 }
          run(i + 1, n, state, updated, hits, misses + 1, evictions + evicted, writes + b % 2)
        }
      }
    }
  }
}

pub fn main() -> Nil {
  let assert Ok(line) = io.read_line()
  let assert Ok(n) = int.parse(line)
  run(0, n, 1, array.new(512, 0), 0, 0, 0, 0)
}
'''


ROC = f'app [main!] {{ pf: platform "{roc.PLATFORM}" }}\n' + '''
import pf.Stdin
import pf.Stdout

main! = |_args| {
    input = Stdin.line!()?
    n = U64.from_str(input)?
    var $lines = List.repeat(0, 512)
    var $state = 1.U64
    var $hits = 0.U64
    var $misses = 0.U64
    var $evictions = 0.U64
    var $writes = 0.U64
    var $i = 0
    while $i < n {
        $state = $state * 48271 % 2147483647
        line = if $i % 4 == 0 { $state % 8192 } else { $state % 384 }
        idx = line % 256 * 2
        tag = U64.div_by(line, 256) + 1
        a = $lines.get(idx)?
        b = $lines.get(idx + 1)?
        first = U64.div_by(a, 2) == tag
        hit = first or U64.div_by(b, 2) == tag
        old = if first { a } else { b }
        dirty = if $state % 5 == 0 or (hit and old % 2 == 1) { 1 } else { 0 }
        $lines = $lines.set(idx, tag * 2 + dirty)?
        if !first { $lines = $lines.set(idx + 1, a)? }
        if hit {
            $hits = $hits + 1
        } else {
            $misses = $misses + 1
            if b != 0 { $evictions = $evictions + 1 }
            $writes = $writes + b % 2
        }
        $i = $i + 1
    }
    Stdout.line!($hits.to_str())?
    Stdout.line!($misses.to_str())?
    Stdout.line!($evictions.to_str())?
    Stdout.line!($writes.to_str())?
    Ok({})
}
'''


BLOOD = r'''namespace bench

pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    let input = std.sys.Stdio.read_all_bytes(32)?
    let at: u64 = 0
    let n = std.bytes.parse_u64(input.view_of(), 10, mut at) ?? return
    let lines = Vec.with_capacity<u64>(512)
    for i in 0..512 { lines.push(0) }
    let state: u64 = 1
    let hits: u64 = 0
    let misses: u64 = 0
    let evictions: u64 = 0
    let writes: u64 = 0
    for i in 0..n {
        state = state * 48271 % 2147483647
        let line = if i % 4 == 0 { state % 8192 } else { state % 384 }
        let idx = line % 256 * 2
        let tag = line / 256 + 1
        let a = lines[idx]
        let b = lines[idx + 1]
        let first = a / 2 == tag
        let hit = first || b / 2 == tag
        let old = if first { a } else { b }
        let dirty: u64 = if state % 5 == 0 || (hit && old % 2 == 1) { 1 } else { 0 }
        lines[idx] = tag * 2 + dirty
        if !first { lines[idx + 1] = a }
        if hit {
            hits += 1
        } else {
            misses += 1
            if b != 0 { evictions += 1 }
            writes += b % 2
        }
    }
    std.sys.Stdio.write_out("$hits\n$misses\n$evictions\n$writes\n")?
}
'''


ZIG = zig.MAIN + r'''    var lines: [512]u64 = @splat(0);
    var state: u64 = 1;
    var hits: u64 = 0;
    var misses: u64 = 0;
    var evictions: u64 = 0;
    var writes: u64 = 0;
    for (0..@as(usize, @intCast(n))) |i| {
        state = state * 48271 % 2147483647;
        const line = if (i % 4 == 0) state % 8192 else state % 384;
        const idx = line % 256 * 2;
        const tag = line / 256 + 1;
        const a = lines[idx];
        const b = lines[idx + 1];
        const first = a / 2 == tag;
        const hit = first or b / 2 == tag;
        const old = if (first) a else b;
        const dirty = state % 5 == 0 or (hit and old % 2 == 1);
        lines[idx] = tag * 2 + @intFromBool(dirty);
        if (!first) lines[idx + 1] = a;
        if (hit) {
            hits += 1;
        } else {
            misses += 1;
            if (b != 0) evictions += 1;
            writes += b % 2;
        }
    }
    _ = printf("%llu\n%llu\n%llu\n%llu\n", hits, misses, evictions, writes);
    return 0;
}
'''


RUST = r'''fn main() {
    let mut input = String::new();
    std::io::stdin().read_line(&mut input).unwrap();
    let n: u64 = input.trim().parse().unwrap();
    let mut lines = [0u64; 512];
    let mut state = 1u64;
    let (mut hits, mut misses, mut evictions, mut writes) = (0u64, 0u64, 0u64, 0u64);
    for i in 0..n {
        state = state * 48271 % 2147483647;
        let line = if i % 4 == 0 { state % 8192 } else { state % 384 };
        let idx = (line % 256 * 2) as usize;
        let tag = line / 256 + 1;
        let a = lines[idx];
        let b = lines[idx + 1];
        let first = a / 2 == tag;
        let hit = first || b / 2 == tag;
        let old = if first { a } else { b };
        let dirty = state % 5 == 0 || (hit && old % 2 == 1);
        lines[idx] = tag * 2 + dirty as u64;
        if !first { lines[idx + 1] = a; }
        if hit {
            hits += 1;
        } else {
            misses += 1;
            if b != 0 { evictions += 1; }
            writes += b % 2;
        }
    }
    println!("{hits}\n{misses}\n{evictions}\n{writes}");
}
'''


CPP = r'''#include <cstdio>
using U = unsigned long long;

int main() {
    U n;
    if (scanf("%llu", &n) != 1) return 1;
    U lines[512] = {};
    U state = 1, hits = 0, misses = 0, evictions = 0, writes = 0;
    for (U i = 0; i < n; ++i) {
        state = state * 48271 % 2147483647;
        U line = i % 4 == 0 ? state % 8192 : state % 384;
        U idx = line % 256 * 2, tag = line / 256 + 1;
        U a = lines[idx], b = lines[idx + 1];
        bool first = a / 2 == tag;
        bool hit = first || b / 2 == tag;
        U old = first ? a : b;
        bool dirty = state % 5 == 0 || (hit && old % 2 == 1);
        lines[idx] = tag * 2 + dirty;
        if (!first) lines[idx + 1] = a;
        if (hit) {
            ++hits;
        } else {
            ++misses;
            if (b != 0) ++evictions;
            writes += b % 2;
        }
    }
    printf("%llu\n%llu\n%llu\n%llu\n", hits, misses, evictions, writes);
}
'''


GO = r'''package main
import "fmt"

func main() {
    var n uint64
    if _, err := fmt.Scan(&n); err != nil { return }
    var lines [512]uint64
    state := uint64(1)
    var hits, misses, evictions, writes uint64
    for i := uint64(0); i < n; i++ {
        state = state * 48271 % 2147483647
        line := state % 384
        if i % 4 == 0 { line = state % 8192 }
        idx, tag := line % 256 * 2, line / 256 + 1
        a, b := lines[idx], lines[idx + 1]
        first := a / 2 == tag
        hit := first || b / 2 == tag
        old := b
        if first { old = a }
        dirty := uint64(0)
        if state % 5 == 0 || (hit && old % 2 == 1) { dirty = 1 }
        lines[idx] = tag * 2 + dirty
        if !first { lines[idx + 1] = a }
        if hit {
            hits++
        } else {
            misses++
            if b != 0 { evictions++ }
            writes += b % 2
        }
    }
    fmt.Printf("%d\n%d\n%d\n%d\n", hits, misses, evictions, writes)
}
'''


OCAML = r'''let () =
  let n = read_int () in
  let lines = Array.make 512 0 in
  let state = ref 1 in
  let hits = ref 0 and misses = ref 0 and evictions = ref 0 and writes = ref 0 in
  for i = 0 to n - 1 do
    state := !state * 48271 mod 2147483647;
    let line = if i mod 4 = 0 then !state mod 8192 else !state mod 384 in
    let idx = line mod 256 * 2 and tag = line / 256 + 1 in
    let a = lines.(idx) and b = lines.(idx + 1) in
    let first = a / 2 = tag in
    let hit = first || b / 2 = tag in
    let old = if first then a else b in
    let dirty = !state mod 5 = 0 || (hit && old mod 2 = 1) in
    lines.(idx) <- tag * 2 + Bool.to_int dirty;
    if not first then lines.(idx + 1) <- a;
    if hit then incr hits else begin
      incr misses;
      if b <> 0 then incr evictions;
      writes := !writes + b mod 2
    end
  done;
  Printf.printf "%d\n%d\n%d\n%d\n" !hits !misses !evictions !writes
'''


def write(root, lang):
    if lang == 'flint':
        (root / 'flint.toml').write_text('name="probe"\n')
        (root / 'src').mkdir()
        (root / 'src/main.fl').write_text(FLINT)
    elif lang == 'roc':
        (root / 'main.roc').write_text(ROC)
    elif lang == 'blood':
        (root / 'package.blood').write_text('''Package {
    name: "bench"
    version: "0.1.0"
    entry: "bench.main"
}
''')
        (root / 'main.blood').write_text(BLOOD)
    elif lang == 'zig':
        (root / 'main.zig').write_text(ZIG)
    elif lang == 'rust':
        (root / 'src').mkdir()
        (root / 'src/main.rs').write_text(RUST)
    elif lang == 'go':
        (root / 'go.mod').write_text('module probe\n\ngo 1.22\n')
        (root / 'main.go').write_text(GO)
    elif lang == 'cpp':
        (root / 'main.cpp').write_text(CPP)
    elif lang == 'ocaml':
        (root / 'main.ml').write_text(OCAML)
    else:
        raise ValueError(lang)

"""Summarize ASCII access logs: service SP status SP response_bytes LF.

Inputs are well formed. Count HTTP errors (400+), sum all response bytes,
and fold all three fields in order. Service names have distinct lengths.
"""

from . import roc


SIZE = 250_000


def data(n):
    services = ('api', 'auth', 'search', 'checkout', 'image_proxy', 'recommendations')
    statuses = (200, 200, 200, 200, 201, 204, 301, 304, 399, 400, 404, 429, 499, 500, 503, 599)
    limits = (10, 1000, 65536, 10_000_000)
    records = bytearray()
    state = 42
    for i in range(n):
        state = (1664525 * state + 1013904223) & 0xffffffff
        service = services[(state >> 16) % len(services)]
        status = statuses[state >> 28]
        size = state % limits[(state >> 24) & 3]
        if status in (204, 304):
            size = 0
        elif i % 4096 == 0:
            size = 4294967296
        records.extend(f'{service} {status} {size}\n'.encode())
    return bytes(records)


def answer(n):
    errors = total = checksum = 0
    for line in data(n).splitlines():
        service, code, size = line.split()
        status, amount = int(code), int(size)
        errors += status >= 400
        total += amount
        checksum = (checksum * 65537 + len(service) * 1000 + status + amount * 31) % 1000000007
    return f'{errors} {total} {checksum}\n'.encode()


def write(root, lang):
    if lang == 'flint':
        (root / 'flint.toml').write_text('name="probe"\n')
        (root / 'src').mkdir()
        (root / 'src/main.fl').write_text('''import flint/io
import flint/int
import flint/string
import flint/bytes

fn decimal(line: bytes.Bytes, at: Int, acc: Int) -> Int {
  let c = bytes.get_or(line, at, 0)
  case c < 48 {
    True -> acc
    False -> decimal(line, at + 1, acc * 10 + c - 48)
  }
}

fn summarize(errors: Int, total: Int, checksum: Int) -> Nil {
  case io.read_line() {
    Ok(text) -> {
      let line = bytes.from_string(text)
      let width = bytes.skip_ascii_word(line, 0)
      let status = decimal(line, width + 1, 0)
      let amount = decimal(line, width + 5, 0)
      let error = case status >= 400 { True -> 1 False -> 0 }
      let next = (checksum * 65537 + width * 1000 + status + amount * 31) % 1000000007
      summarize(errors + error, total + amount, next)
    }
    Error(_) -> io.println(string.join([int.to_string(errors), int.to_string(total), int.to_string(checksum)], " "))
  }
}

pub fn main() -> Nil { summarize(0, 0, 0) }
''')
    elif lang == 'blood':
        (root / 'package.blood').write_text('''Package {
    name: "bench"
    version: "0.1.0"
    entry: "bench.main"
}
''')
        (root / 'main.blood').write_text(r'''namespace bench

pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    let input = std.sys.Stdio.read_all_bytes(67108864)?
    let at: u64 = 0
    let errors: u64 = 0
    let total: u64 = 0
    let checksum: u64 = 0
    while at < input.len() {
        let start = at
        while input.byte(at) != 32 { at += 1 }
        let width = at - start
        at += 1
        let status = std.bytes.parse_u64(input.view_of(), 10, mut at) ?? return
        at += 1
        let amount = std.bytes.parse_u64(input.view_of(), 10, mut at) ?? return
        at += 1
        if status >= 400 { errors += 1 }
        total += amount
        checksum = (checksum * 65537 + width * 1000 + status + amount * 31) % 1000000007
    }
    std.sys.Stdio.write_out("$errors $total $checksum\n")?
}
''')
    elif lang == 'roc':
        (root / 'main.roc').write_text(f'app [main!] {{ pf: platform "{roc.PLATFORM}" }}\n' + '''
import pf.Stdin
import pf.Stdout

main! = |_args| {
    input = Stdin.read_to_end!()?
    var $errors = 0.U64
    var $total = 0.U64
    var $checksum = 0.U64
    var $width = 0.U64
    var $status = 0.U64
    var $amount = 0.U64
    var $field = 0.U64
    for c in input {
        if c == 10 {
            if $status >= 400 { $errors = $errors + 1 }
            $total = $total + $amount
            $checksum = ($checksum * 65537 + $width * 1000 + $status + $amount * 31) % 1000000007
            $width = 0
            $status = 0
            $amount = 0
            $field = 0
        } else if c == 32 {
            $field = $field + 1
        } else if $field == 0 {
            $width = $width + 1
        } else if $field == 1 {
            $status = $status * 10 + U8.to_u64(c - 48)
        } else {
            $amount = $amount * 10 + U8.to_u64(c - 48)
        }
    }
    Stdout.line!("${$errors.to_str()} ${$total.to_str()} ${$checksum.to_str()}")?
    Ok({})
}
''')
    elif lang == 'go':
        (root / 'go.mod').write_text('module probe\n\ngo 1.22\n')
        (root / 'main.go').write_text('''package main

import (
    "bufio"
    "fmt"
    "os"
)

func decimal(field []byte) int64 {
    var n int64
    for _, c := range field { n = n*10 + int64(c-'0') }
    return n
}

func main() {
    var errors, total, checksum int64
    scanner := bufio.NewScanner(os.Stdin)
    for scanner.Scan() {
        line := scanner.Bytes()
        width := 0
        for line[width] != ' ' { width++ }
        status := decimal(line[width+1:width+4])
        amount := decimal(line[width+5:])
        if status >= 400 { errors++ }
        total += amount
        checksum = (checksum*65537 + int64(width)*1000 + status + amount*31) % 1000000007
    }
    if err := scanner.Err(); err != nil { panic(err) }
    fmt.Println(errors, total, checksum)
}
''')
    elif lang == 'rust':
        (root / 'src').mkdir()
        (root / 'src/main.rs').write_text('''use std::io::{self, BufRead};

fn main() -> io::Result<()> {
    let (mut errors, mut total, mut checksum) = (0, 0, 0);
    let mut input = io::stdin().lock();
    let mut line = String::new();
    while input.read_line(&mut line)? != 0 {
        let mut fields = line.split_ascii_whitespace();
        let width = fields.next().unwrap().len() as u64;
        let status = fields.next().unwrap().parse::<u64>().unwrap();
        let amount = fields.next().unwrap().parse::<u64>().unwrap();
        if status >= 400 { errors += 1; }
        total += amount;
        checksum = (checksum * 65537 + width * 1000 + status + amount * 31) % 1000000007;
        line.clear();
    }
    println!("{errors} {total} {checksum}");
    Ok(())
}
''')
    elif lang == 'cpp':
        (root / 'main.cpp').write_text(r'''#include <cstdio>
#include <cstring>
#include <charconv>

int main() {
    long long errors = 0, total = 0, checksum = 0;
    char line[64];
    while (fgets(line, sizeof line, stdin)) {
        auto width = strchr(line, ' ') - line;
        auto code = line + width + 1;
        long long status, amount;
        std::from_chars(code, code + 3, status);
        std::from_chars(code + 4, line + strlen(line), amount);
        if (status >= 400) ++errors;
        total += amount;
        checksum = (checksum * 65537 + width * 1000 + status + amount * 31) % 1000000007;
    }
    printf("%lld %lld %lld\n", errors, total, checksum);
}
''')
    elif lang == 'zig':
        (root / 'main.zig').write_text(r'''extern "c" var stdin: *anyopaque;
extern "c" fn fgets(buf: [*]u8, size: c_int, file: *anyopaque) ?[*]u8;
extern "c" fn printf(format: [*:0]const u8, ...) c_int;

fn decimal(field: []const u8) u64 {
    var n: u64 = 0;
    for (field) |c| {
        if (c < '0') break;
        n = n * 10 + (c - '0');
    }
    return n;
}

pub export fn main() c_int {
    var errors: u64 = 0;
    var total: u64 = 0;
    var checksum: u64 = 0;
    var line: [64]u8 = undefined;
    while (fgets(&line, line.len, stdin) != null) {
        var width: usize = 0;
        while (line[width] != ' ') : (width += 1) {}
        const status = decimal(line[width + 1 ..]);
        const amount = decimal(line[width + 5 ..]);
        if (status >= 400) errors += 1;
        total += amount;
        checksum = (checksum * 65537 + width * 1000 + status + amount * 31) % 1000000007;
    }
    _ = printf("%llu %llu %llu\n", errors, total, checksum);
    return 0;
}
''')
    elif lang == 'ocaml':
        (root / 'main.ml').write_text(r'''let rec summarize errors total checksum =
  match read_line () with
  | exception End_of_file -> Printf.printf "%d %d %d\n" errors total checksum
  | line ->
      let width = String.index line ' ' in
      let status = int_of_string (String.sub line (width + 1) 3) in
      let amount = int_of_string (String.sub line (width + 5) (String.length line - width - 5)) in
      let next = (checksum * 65537 + width * 1000 + status + amount * 31) mod 1000000007 in
      summarize (errors + Bool.to_int (status >= 400)) (total + amount) next

let () = summarize 0 0 0
''')
    else:
        raise ValueError(lang)

"""ROADMAP 0.5: exercise persistent edits in the interpreter and both native backends."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class Collections(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        (self.project / 'flint.toml').write_text('name = "probe"\nversion = "0.1.0"\n')
        self.main = self.project / 'src/main.fl'
        self.main.parent.mkdir()

    def compare(self, expected='', *, reject=None):
        for command in [('interpret',), ('run',), ('run', '--release')]:
            with self.subTest(command=command):
                extra = ['--format', 'compact'] if reject is not None else []
                p = subprocess.run([FLINT, *command, *extra], cwd=self.project,
                                   capture_output=True, text=True, timeout=30)
                if reject is None:
                    self.assertEqual((p.returncode, p.stdout, p.stderr), (0, expected, ''))
                else:
                    self.assertEqual((p.returncode, p.stdout), (1, ''), p.stderr)
                    self.assertRegex(p.stderr, rf'(?i)main\.fl:\d+:\d+: .*({reject})')

    def test_array(self):
        # DESIGN §24: all initial slots alias one managed string. Keep both
        # branches and a value read from the parent live across further edits.
        self.main.write_text('''import flint/array
import flint/io
import flint/string

fn read(a: Array(String), i: Int) -> String {
  case array.get(a, i) {
    Ok(s) -> s
    Error(_) -> "-"
  }
}
fn edit(a: Array(String), i: Int, s: String) -> Array(String) {
  case array.set(a, i, s) {
    Ok(b) -> b
    Error(_) -> a
  }
}
fn outside(a: Array(String), i: Int) -> Nil {
  io.println(read(a, i))
  case array.set(a, i, string.append("b", "ad")) {
    Ok(_) -> io.println("unexpected write")
    Error(_) -> io.println("bounds")
  }
}
fn show(a: Array(String)) -> Nil {
  io.println(string.append(read(a, 0), string.append(read(a, 1), read(a, 2))))
}
pub fn main() -> Nil {
  let empty = array.new(0, "x")
  io.println_int(array.length(empty))
  outside(empty, 0)
  let base = array.new(3, string.append("a", "0"))
  let first = edit(base, 0, string.append("b", "1"))
  let saved = read(first, 0)
  let second = edit(first, 1, "c2")
  let other = array.set_or_keep(first, 2, saved)
  io.println_int(array.length(other))
  outside(other, -1)
  outside(other, 3)
  let changed = array.set_or_keep(other, 0, "d3")
  let kept = array.set_or_keep(changed, -1, string.append("b", "ad"))
  show(array.set_or_keep(kept, 3, saved))
  show(base)
  show(first)
  show(second)
  show(other)
  io.println(saved)
}
''')
        self.compare('0\n-\nbounds\n3\n-\nbounds\n-\nbounds\n'
                     'd3a0b1\na0a0a0\nb1a0a0\nb1c2a0\nb1a0b1\nb1\n')

    def test_sign_bit_and_shared_values(self):
        # The first two hashes agree on all 63 low bits. Removing the third
        # key must not promote a branch to a different bit position.
        self.main.write_text('''import flint/array
import flint/dict
import flint/io
fn read(d: Dict(Int, Array(String)), index: Int) -> String {
  case dict.get(d, index) {
    Error(_) -> "missing"
    Ok(values) -> case array.get(values, 0) { Ok(s) -> s Error(_) -> "empty" }
  }
}
pub fn main() -> Nil {
  let minimum = -9223372036854775808
  let a = dict.insert(dict.new(), 0, array.new(1, "zero"))
  let b = dict.insert(a, minimum, array.new(1, "minimum"))
  let c = dict.insert(b, -1, array.new(1, "minus one"))
  let d = dict.delete(c, -1)
  io.println(read(d, 0))
  io.println(read(d, minimum))
  io.println(read(d, -1))
  io.println(read(c, -1))
  io.println_int(array.length(array.new(5, 0)))
}
''')
        self.compare('zero\nminimum\nmissing\nminus one\n5\n')

    def test_histories(self):
        # Undo the second edit, then branch. 7 and 39 share five low bits.
        self.main.write_text('''import flint/dict
import flint/io
import flint/set
import flint/string

fn lookup(d: Dict(Int, String), k: Int) -> String {
  case dict.get(d, k) {
    Ok(s) -> s
    Error(_) -> "-"
  }
}
fn member(s: Set(Int), k: Int) -> String {
  case set.contains(this: k, in: s) {
    True -> "Y"
    False -> "N"
  }
}
fn show(d: Dict(Int, String), s: Set(Int)) -> Nil {
  let values = string.append(lookup(d, 7), string.append(lookup(d, 39), lookup(d, 10)))
  let flags = string.append(member(s, 7), string.append(member(s, 39), member(s, 10)))
  io.println(string.append(values, flags))
}
pub fn main() -> Nil {
  let d = dict.insert(dict.new(), 7, string.append("a", "1"))
  let s = set.insert(set.new(), 7)
  let left = dict.insert(d, 39, string.append("b", "2"))
  let ls = set.insert(s, 39)
  let right = dict.insert(d, 10, "c3")
  let rs = set.insert(s, 10)
  let both = dict.insert(left, 10, "c3")
  let all = set.insert(ls, 10)
  let replaced = dict.insert(for: 39, insert: string.append("d", "4"), into: both)
  let duplicate = set.insert(this: 39, into: all)
  show(dict.delete(delete: 7, from: replaced), set.delete(this: 7, from: duplicate))
  show(dict.delete(replaced, 39), set.delete(duplicate, 39))
  show(dict.delete(replaced, 43), set.delete(duplicate, 43))
  show(both, all)
  show(left, ls)
  show(right, rs)
  show(d, s)
}
''')
        self.compare('-d4c3NYY\na1-c3YNY\na1d4c3YYY\na1b2c3YYY\n'
                     'a1b2-YYN\na1-c3YNY\na1--YNN\n')

    def test_structural_keys(self):
        # Check cardinality before rebuilding: a round trip alone could hide
        # duplicate entries. Lookup doesn't depend on traversal order.
        self.main.write_text('''import flint/dict
import flint/io
import flint/list
import flint/set
import flint/string

fn flag(b: Bool) -> String { case b { True -> "yes" False -> "no" } }
fn value(r: Result(String, Nil)) -> String { case r { Ok(s) -> s Error(_) -> "missing" } }
pub fn main() -> Nil {
  let first = #(7, #(string.append("ab", "cd"), -0.0))
  let equal = #(7, #("abcd", 0.0))
  let other = #(7, #("abcd", 1.0))
  let absent = #(7, #("abce", 0.0))
  let pairs = dict.to_list(dict.from_list([#(first, "old"), #(other, "other"), #(equal, "new")]))
  io.println_int(list.fold(pairs, 0, fn(n, _) { n + 1 }))
  let d = dict.from_list(pairs)
  io.println(value(dict.get(d, first)))
  io.println(value(dict.get(d, other)))
  io.println(value(dict.get(d, absent)))
  let s = set.new() |> set.insert(first) |> set.insert(other)
  io.println(flag(set.contains(s, equal)))
  io.println(flag(set.contains(s, other)))
  io.println(flag(set.contains(s, absent)))
  io.println(flag(set.contains(set.delete(s, equal), first)))
}
''')
        self.compare('2\nnew\nother\nmissing\nyes\nyes\nno\nno\n')

    def test_function_keys_rejected(self):
        for module, expr in [('dict', 'dict.insert(dict.new(), identity, 1)'),
                             ('set', 'set.insert(set.new(), #(1, identity))')]:
            with self.subTest(module=module):
                self.main.write_text(f'''import flint/{module}
fn identity(n: Int) -> Int {{ n }}
pub fn main() -> Nil {{
  let _ = {expr}
  Nil
}}
''')
                self.compare(reject='hash|equality|comparable|function key')


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()

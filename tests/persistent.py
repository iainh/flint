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
                p = subprocess.run([FLINT, *command], cwd=self.project,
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
  case array.set(a, i, string.concat("b", "ad")) {
    Ok(_) -> io.println("unexpected write")
    Error(_) -> io.println("bounds")
  }
}
fn show(a: Array(String)) -> Nil {
  io.println(string.concat(read(a, 0), string.concat(read(a, 1), read(a, 2))))
}
pub fn main() -> Nil {
  let empty = array.new(0, "x")
  io.println_int(array.length(empty))
  outside(empty, 0)
  let base = array.new(3, string.concat("a", "0"))
  let first = edit(base, 0, string.concat("b", "1"))
  let saved = read(first, 0)
  let second = edit(first, 1, "c2")
  let other = array.set_or_keep(first, 2, saved)
  io.println_int(array.length(other))
  outside(other, -1)
  outside(other, 3)
  let changed = array.set_or_keep(other, 0, "d3")
  let kept = array.set_or_keep(changed, -1, string.concat("b", "ad"))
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
import flint/key
fn read(d: Dict(Int, Array(String)), index: Int) -> String {
  case dict.get(d, index) {
    Error(_) -> "missing"
    Ok(values) -> case array.get(values, 0) { Ok(s) -> s Error(_) -> "empty" }
  }
}
pub fn main() -> Nil {
  let minimum = -9223372036854775808
  let a = dict.insert(dict.new(key.int()), 0, array.new(1, "zero"))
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
        # ROADMAP 0.5: undo the second edit, then branch. DESIGN §§16, 24:
        # 7 and 39 collide under a constant hash but only compare equal mod 32.
        self.main.write_text('''import flint/dict
import flint/io
import flint/key
import flint/set
import flint/string

@no_suspend fn same(a: Int, b: Int) -> Bool { a == b }
@no_suspend fn constant(x: Int) -> Int { 0 }
@no_suspend fn equivalent(a: Int, b: Int) -> Bool { a % 32 == b % 32 }
@no_suspend fn bucket(x: Int) -> Int { x % 32 }

// DESIGN §16: the same closure code keeps distinct policy environments.
fn modulo(n: Int) -> Key(Int) {
  let reduce = fn(x) { x % n }
  key.new(fn(a, b) { reduce(a) == reduce(b) }, reduce)
}

fn lookup(d: Dict(Int, String), k: Int) -> String {
  case dict.get(d, k) {
    Ok(s) -> s
    Error(_) -> "-"
  }
}
fn member(s: Set(Int), k: Int) -> String {
  case set.contains(s, k) {
    True -> "Y"
    False -> "N"
  }
}
fn show(d: Dict(Int, String), s: Set(Int)) -> Nil {
  let values = string.concat(lookup(d, 7), string.concat(lookup(d, 39), lookup(d, 10)))
  let flags = string.concat(member(s, 7), string.concat(member(s, 39), member(s, 10)))
  io.println(string.concat(values, flags))
}
fn history(policy: Key(Int)) -> Nil {
  let d = dict.insert(dict.new(policy), 7, string.concat("a", "1"))
  let s = set.insert(set.new(policy), 7)
  let left = dict.insert(d, 39, string.concat("b", "2"))
  let ls = set.insert(s, 39)
  let right = dict.insert(d, 10, "c3")
  let rs = set.insert(s, 10)
  let both = dict.insert(left, 10, "c3")
  let all = set.insert(ls, 10)
  let replaced = dict.insert(both, 39, string.concat("d", "4"))
  let duplicate = set.insert(all, 39)
  show(dict.delete(replaced, 7), set.delete(duplicate, 7))
  show(dict.delete(replaced, 39), set.delete(duplicate, 39))
  show(dict.delete(replaced, 43), set.delete(duplicate, 43))
  show(both, all)
  show(left, ls)
  show(right, rs)
  show(d, s)
}
pub fn main() -> Nil {
  history(key.int())
  history(key.new(same, constant))
  history(key.new(equivalent, bucket))
  history(modulo(32))
  history(modulo(64))
}
''')
        exact = ('-d4c3NYY\na1-c3YNY\na1d4c3YYY\na1b2c3YYY\n'
                 'a1b2-YYN\na1-c3YNY\na1--YNN\n')
        modulo = ('--c3NNY\n--c3NNY\nd4d4c3YYY\nb2b2c3YYY\n'
                  'b2b2-YYN\na1a1c3YYY\na1a1-YYN\n')
        self.compare(exact + exact + modulo + modulo + exact)

    def test_key_contracts(self):
        # DESIGN §16 and ROADMAP 0.7: check each slot independently at
        # construction, before any collection uses the policy.
        for slot in ('equal', 'hash'):
            for attrs, reason in [('@native_only @no_suspend', 'native|worker'),
                                  ('pub', 'suspend'),
                                  ('borrow', 'borrow|escape')]:
                with self.subTest(slot=slot, attrs=attrs):
                    declarations = {'equal': '@no_suspend', 'hash': '@no_suspend'}
                    callbacks = {'equal': 'same', 'hash': 'bucket'}
                    if attrs == 'borrow':
                        callbacks[slot] = ('fn(a, b) { a % n == b % n }' if slot == 'equal'
                                           else 'fn(a) { a % n }')
                    else:
                        declarations[slot] = attrs
                    self.main.write_text(f'''import flint/key
{declarations['equal']} fn same(a: Int, b: Int) -> Bool {{ a == b }}
{declarations['hash']} fn bucket(a: Int) -> Int {{ a }}
fn policy(@borrow n: Int) -> Key(Int) {{
  key.new({callbacks['equal']}, {callbacks['hash']})
}}
pub fn main() -> Nil {{
  let k = policy(32)
  Nil
}}
''')
                    self.compare(reject=reason)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()

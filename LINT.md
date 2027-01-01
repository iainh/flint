# Lint rules

`flint lint` reports likely mistakes in a project that already passes `flint check`. It checks the project without linking or writing build outputs. Warnings alone exit with status 0. A denied finding, invalid `[lint]` settings or a compiler error exit with status 1. The compiler written in Flint supports the same command as `front lint`.

```sh
flint lint                     # default rules
flint lint --warn pedantic     # also the opt-in rules
flint lint --deny warnings     # fail CI on every enabled warning
flint lint --fix               # apply safe edits, then lint again
flint lint --lib               # projects that export a C library
```

Findings are sorted by path, position and rule ID. `--format compact` prints one line per finding with its ID in brackets. `--format json` prints one object per line with `code`, `severity`, `path`, `line`, `column`, `length`, `message` and `hint`. Lint never changes which programs `flint check` and `flint build` accept, and no setting can suppress a type, ownership, task or ABI error.

## Rules

| Rule | Group | Default | Reports |
| --- | --- | --- | --- |
| `discarded_result` | `correctness` | warn | A statement that computes a `Result` and ignores it |
| `discarded_update` | `correctness` | warn | A statement that ignores the collection returned by `array.set_or_keep` or `dict.insert` |
| `unused_import` | `unused` | warn | An import or selective binding with no uses |
| `wildcard_variant` | `pedantic` | allow | A final `_` that stands for exactly one remaining constructor |
| `missing_annotation` | `pedantic` | allow | A module function without a parameter or return type |
| `unqualified_value_import` | `pedantic` | allow | A function or constant imported without its module qualifier |

### `discarded_result`

The update below is lost, and an out-of-bounds index goes unnoticed:

```flint
fn paint(pixels: Array(Int), index: Int) -> Array(Int) {
  array.set(pixels, index, 1)
  pixels
}
```

Handle both outcomes, or return the `Result` to the caller:

```flint
fn paint(pixels: Array(Int), index: Int) -> Array(Int) {
  case array.set(pixels, index, 1) {
    Ok(painted) -> painted
    Error(_) -> pixels
  }
}
```

A returned, matched or bound `Result`, or one passed to another function, is not reported. Write `let _ = fs.remove(path)` when a failure really doesn’t matter, such as best-effort cleanup. Allow the rule only for code where most calls are deliberately best-effort.

### `discarded_update`

Flint collections are immutable, so this statement has no effect:

```flint
fn count(d: Dict(String, Int), word: String) -> Dict(String, Int) {
  dict.insert(d, word, 1)
  d
}
```

Use the returned collection instead:

```flint
fn count(d: Dict(String, Int), word: String) -> Dict(String, Int) {
  dict.insert(d, word, 1)
}
```

The rule follows the resolved standard library function, so renamed selective imports are reported and same-named project functions are not. `array.set` returns a `Result` and is reported as `discarded_result` instead. There is little reason to allow this rule: the statement never does anything.

### `unused_import`

```flint
import flint/list
import flint/string

pub fn main() -> Int { list.length([1, 2]) }
```

Remove `import flint/string`. Uses in signatures, patterns, record fields and qualified calls all count. A local binding with the same name as a selectively imported value hides the import, so the import is reported. `flint lint --fix` removes a whole unused import when it is alone on its line and has no comment. Allow the rule while you are moving code between modules.

### `wildcard_variant`

```flint
type Colour { Red Green Blue }

fn name(c: Colour) -> String {
  case c {
    Red -> "red"
    Green -> "green"
    _ -> "blue"
  }
}
```

Write `Blue -> "blue"`. When you later add `Purple`, `flint check` reports the missing case instead of silently returning `"blue"`. The rule ignores open inputs such as `Int`, opaque types even in their defining module, matches with guards or partial payload patterns, and `_` that covers two or more constructors. It is opt-in because a final `_` is often intentional.

### `missing_annotation`

```flint
fn add(x, y) { x + y }
```

`flint lint --warn missing_annotation --fix` writes the inferred types when they can be spelled in the module, for example `fn add(x: Int, y: Int) -> Int { x + y }` and `fn same(x: a) -> a { x }`. Anonymous functions are not reported. The rule is opt-in because inferred private helpers are idiomatic, but it is useful for public interfaces.

### `unqualified_value_import`

```flint
import flint/list.{map}

pub fn main() -> List(Int) { map([1], fn(x) { x + 1 }) }
```

Write `import flint/list` and `list.map(...)`. Types, constructors and module aliases are not reported. Allow the rule when a module uses one helper so often that the qualifier adds noise.

## Configure levels in `flint.toml`

```toml
[lint]
pedantic = "warn"
missing_annotation = "deny"
unused_import = "allow"
```

Keys name a group, a rule ID or `warnings`. Values are `"allow"`, `"warn"` or `"deny"`. Lint applies the defaults, then manifest groups, then manifest rules, then `--allow`, `--warn` and `--deny` in argument order. `warnings` changes only the rules that currently warn, so `--deny warnings` never enables an allowed rule. An unknown name or level fails with its line in `flint.toml`. `flint check` and `flint build` ignore the section.

## Fix safely

`--fix` applies removals for unused imports and inferred annotations from enabled findings. It skips overlapping edits and edits that would delete a comment. It refuses to write when the project has a compiler error, when the fixed sources would not check, when a second pass would change them again or when a file changed on disk during lint. It prints each fixed path. It never guesses how to handle a discarded `Result`.

## Use lint in an editor

Both language servers publish the same IDs, ranges and levels as `flint lint`, using the unsaved buffers and manifest. Lint diagnostics have the source `flint lint`. Syntax rules such as `unused_import` wait until every file parses and imports resolve. They still report after a type error. Typed rules resume when the project checks successfully.

**Remove unused import** (a quick fix) and **Add inferred type annotation** (a rewrite) apply the same edits as `flint lint --fix`. The annotation is offered even while `missing_annotation` is allowed, and only after a successful check. **Apply safe lint fixes** (`source.fixAll.flint`) applies every fix the policy enables in the file at once, with the same edits and overlap rule as `flint lint --fix`. A server offers these actions only for the document version its last completed check saw, and names that version in the edit, so editors that support versioned edits refuse to apply one after the text changes. Unlike `--fix`, an action doesn't check the edited text before your editor applies it; the next check reports any problem.

Each server reruns lint rules only for modules whose text or imported project modules changed since the last check. See the [lint results](bench/lint.md) for timings and findings on the compiler and examples.

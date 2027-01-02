# Universal formatting in Flint

**Proposal.** Let callers print any Flint value without choosing a conversion function. Add `string.from` and use the same rule for standard output, standard error, writers, joining and concatenation. Pass strings through unchanged and use `string.inspect` for everything else.

```flint
import flint/io
import flint/list
import flint/string
import flint/writer

pub fn main() {
  let scores = [12, 7, 19]
  io.println(scores)                         // [12, 7, 19]
  io.println(string.join(scores, with: ", ")) // 12, 7, 19
  list.each(scores, io.println)              // One score per line

  writer.new()
  |> writer.write("Players: ")
  |> writer.write(list.length(scores))
  |> writer.finish
  |> io.println                              // Players: 3
}
```

Today, callers have to choose between `io.println_int(n)`, `io.println(int.to_string(n))` and `io.println(string.inspect(n))`. Only the last approach works for an arbitrary type, and it adds quotes and escapes to strings. A generic helper should be able to print both a name and a score without changing how either looks.

## One rule covers all eight functions

| Module | Proposed signature | Behaviour |
| --- | --- | --- |
| `string` | `from(value: a) -> String` | Return the original string or inspect the value. |
| `io` | `print(value: a) -> Nil` | Write `string.from(value)` to stdout. |
| `io` | `println(value: a) -> Nil` | Write the same text followed by a newline. |
| `io` | `print_error(value: a) -> Nil` | Write `string.from(value)` to stderr. |
| `io` | `println_error(value: a) -> Nil` | Write the same text followed by a newline to stderr. |
| `writer` | `write(buffer: Writer, value: a) -> Writer` | Append the formatted text, preserving any shared prefix. |
| `string` | `join(values: List(a), with separator: String) -> String` | Format each element and insert the separator between adjacent elements. |
| `string` | `concat(values: List(a)) -> String` | Join with an empty separator. |

Only a string passed directly to the conversion stays unquoted. Inside a tuple, list or constructor, quotes distinguish strings from other values. Each element of `join` and `concat` counts as a separate conversion.

```flint
assert string.from("a\nb") == "a\nb"
assert string.inspect("a\nb") == "\"a\\nb\""
assert string.from(#(True, "42")) == "#(True, \"42\")"
assert string.from(["a", "b"]) == "[\"a\", \"b\"]"
assert string.join(["a", "b"], with: ", ") == "a, b"
assert string.concat([12, 34]) == "1234"
assert string.join([], with: ", ") == ""
```

Reuse the inspector's existing conventions, including `charlist.from_string("AB")` for `[65, 66]`. Joining those two integers with `", "` produces `65, 66`. Changing how the inspector displays printable integer lists would also affect `echo` and deserves a separate decision.

Native handles and unsupported layouts still display as `<opaque>`. The inspector's depth limits still apply. Formatting can expose fields of structured values, so callers should select or redact sensitive fields before logging. Use an explicit encoder for files and wire protocols that need a stable representation.

## Existing text and I/O contracts stay in place

Keep `io.println_int` available to existing callers. Keep `string.inspect` for explicit debug output and `echo` for source locations and value-preserving pipelines. Type-specific conversions such as `int.to_base_string` retain their own contracts.

The wider signatures accept some calls that previously caught mistakes. For example, `io.println(read_result)` now prints the whole result, including its constructor. Callers that want only the successful text must still match on the result. Lists remain homogeneous, separators remain strings and `<>` still requires two strings. Use `"Players: " <> string.from(count)` when building text explicitly.

Formatting adds no traits, overloads, interpolation syntax or user-defined formatters. It does not change arithmetic, ordering or collection interfaces beyond `join` and `concat`.

## Specialize before writing text

1. Update the declarations in [io.fl](../src/io.fl), [string.fl](../src/string.fl) and [writer.fl](../src/writer.fl), the [fallback I/O declarations](../compiler/src/library.fl) and the Zig compiler's built-in signatures. Infer the argument type from each use, including a function passed to `list.each`.
2. Apply the conversion once the concrete type is known in [specialize.zig](../src/specialize.zig) and [specialize.fl](../compiler/src/specialize.fl). For `String`, pass the value through without allocating a formatted copy. Otherwise reuse the type description and `inspect$` call that implement `string.inspect`. Evaluate the argument exactly once.
3. Keep the underlying I/O and writer operations string-only. Share the conversion during specialization so [writer.fl](../src/writer.fl) need not import [string.fl](../src/string.fl), which already imports `writer`. Generalize `join_loop` to feed each element to `writer.write` in one pass without building an intermediate list of strings.
4. Preserve `@no_suspend` on pure formatting and writer operations and the existing native-thread restrictions on I/O. Keep the [native inspector](../src/runtime.c) and [self-hosted interpreter](../compiler/src/interpret.fl) consistent.

## Acceptance checks

Run the same examples through both compilers in native and interpreted modes. Compare stdout and stderr separately, including exact newline counts.

- Check raw strings with quotes, newlines, embedded NULs and Unicode. Check the same strings nested in a user-defined type against `string.inspect`.
- Exercise integers, floats, booleans, `Nil`, results, tuples, lists and opaque handles. Contrast printing `[65, 66]` with joining its elements.
- Call a generic `fn show(value: a) { io.println(value) }` with both strings and integers. Check pipelines, `list.each(scores, io.println)` and an argument with a visible side effect that must run once.
- Check empty and singleton lists, reject mixed element types and non-string separators, and reuse one writer prefix for two independent writes.
- Run existing string and `io.println_int` callers unchanged. Verify that a CPU worker can format a value but still cannot print it.

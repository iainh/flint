# Tree-sitter for Flint

This grammar follows [Flint’s parser](../src/parser.zig). It preserves the syntax you edit, including pipelines, `use` statements and task groups. The compiler still checks rules that need project context, such as whether a module imports `flint/task` or can declare an empty runtime stub.

Run these commands from `tree-sitter-flint` with Node.js, a C compiler and the Tree-sitter CLI (tested with 0.25.10):

```sh
tree-sitter generate
tree-sitter test
tree-sitter parse --quiet --stat ../src/*.fl ../compiler/src/*.fl ../examples/*/src/*.fl
```

Generate the parser before building an editor integration. Compile both `src/parser.c` and `src/scanner.c` with `src` on the include path. The scanner distinguishes subtraction from a negative literal starting a new statement or case arm.

Register `.fl` files as `flint` and use the [queries](queries) for highlighting, local scopes and symbol tags. To try the CLI’s `highlight` and `tags` commands, add the Flint repository root to `parser-directories` in your Tree-sitter configuration.

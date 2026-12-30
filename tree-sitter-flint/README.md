# Tree-sitter for Flint

This grammar follows [Flint’s parser](../src/parser.zig). It preserves the syntax you edit, including pipelines, `use` statements and task groups. The compiler still checks rules that need project context, such as whether a module imports `flint/task` or can declare an empty runtime stub.

Run these commands from `tree-sitter-flint` with Node.js, a C compiler, Python 3 and the Tree-sitter CLI (tested with 0.25.10):

```sh
tree-sitter generate
tree-sitter test
python3 -B test/fixtures.py
tree-sitter parse --quiet --stat ../src/*.fl ../compiler/src/*.fl ../examples/*/src/*.fl
```

The fixture check runs the positive syntax cases from [the compiler front-end tests](../tests/frontend.py) without building Flint. The corpus checks that incomplete calls, pipelines and case arms leave the next function intact.

Run `nvim -l test/editor.lua` with Neovim 0.11 and its Markdown parsers to check the queries and incremental recovery. The test builds a temporary parser, deletes a closing parenthesis, checks that the next function still has a tag and restores the parenthesis.

## Editor setup

Generate the parser before building an editor integration. Compile both `src/parser.c` and `src/scanner.c` with `src` on the include path. The scanner distinguishes subtraction from a negative literal starting a new statement or case arm.

Register `.fl` files as `flint` and install the [queries](queries) under `queries/flint` on Neovim’s runtime path. They provide highlighting, local scopes, symbol tags and folds without a language server. `indents.scm` uses nvim-treesitter’s indentation captures. `textobjects.scm` uses nvim-treesitter-textobjects conventions, including `@class.outer` for a type and `@conditional.inner` for a case arm.

The injection query sends each `///` or `////` documentation line to the Markdown parser without the prefix. Install both `markdown` and `markdown_inline` for headings, emphasis and code spans. Fenced blocks spanning several lines aren’t combined. Ordinary `//` comments stay plain.

To try the CLI’s `highlight` and `tags` commands, add the Flint repository root to `parser-directories` in your Tree-sitter configuration.

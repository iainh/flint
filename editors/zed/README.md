# Flint for Zed

Install this directory as a development extension. It detects `.fl` files, highlights them with [Tree-sitter](../../tree-sitter-flint), offers snippets and starts `flint lsp` from the project’s `PATH`.

## Install

1. Put [Flint](../../USING_FLINT.md#run-the-receipt-calculator), Git, the Tree-sitter CLI and Rust via `rustup` on your `PATH`. Zed needs network access to build the extension and fetch the WASI SDK. If you already have the SDK, set `WASI_SDK_PATH` to its root before starting Zed.
2. On Windows, [bootstrap Flint](../../USING_FLINT.md#bootstrap-flint-on-windows) first. Run the following commands in Git Bash from the Flint repository root. On Linux, use your usual shell.

   ```sh
   rustup target add wasm32-wasip2
   sh editors/zed/prepare.sh
   ```

   Zed compiles `parser.c` but doesn’t generate it. The script fetches the grammar revision pinned in `extension.toml`, generates the parser in Zed’s grammar checkout and copies the matching highlight query. Run it again when upgrading to 0.20.0 so Zed recognizes `@scoped` types.
3. On Windows, run `export PATH="$PWD/compiler/build:$PATH"` in Git Bash and check `flint --version`. Start Zed from the same shell. Run **zed: install dev extension** in the command palette and select `editors/zed`, not the repository root.
4. Open `examples/receipt` as a project and trust it to let Zed start the server. If Zed can’t find `flint`, check `flint --version` in Zed’s terminal, correct your shell’s `PATH` and restart Zed.

## Check the receipt project

- Open `src/main.fl`. The status bar should say **Flint**. Put the cursor inside `calculate_tax` and press `F12` to jump to `src/pricing.fl`.
- Change the call in `main.fl` to `pricing.new_tax` without saving. Hover over the underline on `pricing` to see the unknown name. Change the declaration in `pricing.fl` to `new_tax`. The error should clear without saving either file. Hover over `new_tax` in the call to see its signature.
- Place the cursor inside `new_tax` in the call, press `F2`, type `calculate_tax` and press Enter. Zed should show both files in the rename view.
- Accept the rename. Retype `pricing.` and select `calculate_tax` from the completions. Remove the spaces around `=` in `let tax = pricing.calculate_tax(amount)` and run **editor: format**. Expect the spaces to return.
- On a blank line, type `main` and choose **Public entry point** from the completions. Undo the insertion. Use `fn` for a function and `case` to match a result.
- Discard the edits. In `examples/receipt`, run `echo 200 | flint run`. Expect `tax=26 total=226`.

Tested on Linux with Zed 1.33.0, Tree-sitter CLI 0.27.1 and Flint 0.19.4. The cross-file rename preview also worked with Flint 0.19.5.

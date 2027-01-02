# Flint for VS Code

Use VS Code 1.91 or later on a machine with a Flint installation. The extension supplies `.fl` detection, TextMate highlighting and snippets. It doesn't bundle a compiler.

## Install from source

With Node.js 22 or later and npm, run these commands from the repository root:

```sh
cd editors/vscode
npm ci
npx @vscode/vsce package --out flint.vsix
code --install-extension flint.vsix
```

If you already have the VSIX, use **Extensions: Install from VSIX…** in the Command Palette instead. Reload VS Code if prompted.

## Choose a server

By default the extension runs `flint lsp` from `PATH`. For `front --lsp`, set `flint.server` to `front`. If the executable isn't on VS Code's path, also set `flint.serverPath` in **User Settings (JSON)**:

```json
{
  "flint.server": "front",
  "flint.serverPath": "/absolute/path/to/front",
  "[flint]": { "editor.formatOnSave": true }
}
```

On Windows, [bootstrap Flint](../../USING_FLINT.md#bootstrap-flint-on-windows) and use `flint` with `flint.serverPath` set to the full path to `compiler/build/flint.exe`, for example `C:/dev/flint/compiler/build/flint.exe`. Keep the checkout intact so the compiler finds its runtime and standard library.

Run **Flint: Restart Language Server** after changes. Clear or update the path when switching servers. Keep the archive's `src/` beside the executables for standard library navigation.

## Try receipt

1. Open `examples/receipt` as a trusted folder. Turn off Auto Save and open `src/main.fl` and `src/pricing.fl`. Check that the status bar says **Flint**. **Snippets: Insert Snippet** offers `fn`, `case` and `type` templates.
2. In `main.fl`, use **Rename Symbol** on `calculate_tax` to change it to `new_tax`. Leave both files unsaved. **Go to Definition** should jump to `pricing.fl`.
3. Replace `13` with `"13"` in `pricing.fl`. Check **Problems** for a type error. Undo that edit and check that the error clears.
4. Hover over `new_tax` to see its signature. Retype `pricing.` and choose `new_tax` from the completions. Remove the spaces around `=` in `let tax = pricing.new_tax(amount)` and run **Format Document**. Expect the spaces to return.
5. Run `flint build` in the receipt folder. It reads the original files on disk. Close both files without saving to discard the rename.

To test the extension automatically, run `npm ci --prefix editors/vscode` from the repository root, then `python tests/vscode.py "C:/path/to/Code.exe" compiler/build/front.exe`. Pass the editor executable rather than the `code` shell launcher. The test opens a temporary copy of receipt with an isolated profile and checks live diagnostics, hover, completion, cross-file rename and formatting without saving either source file.

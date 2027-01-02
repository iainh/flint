# Flint for Notepad++

Use Notepad++ 8.7.7 or later, 64-bit, on Windows 10 or 11. A User Defined Language file detects `.fl` files and highlights them. An autocompletion file completes keywords, attributes such as `@borrow`, built-in types and the `Ok`, `Error`, `True`, `False` and `Nil` constructors. The FingerText2 plugin expands `fn` and `case` snippets. The [NppLspClient](https://github.com/Ekopalypse/NppLspClient) plugin runs `flint lsp` for diagnostics, hover, completion, navigation and formatting. NppLspClient is a third-party alpha plugin.

## Install

1. [Install Flint on Windows](../../USING_FLINT.md#bootstrap-flint-on-windows) and check that `flint --version` works. Note the full path to `compiler\build\flint.exe` in the extracted release, for example `C:\dev\flint\compiler\build\flint.exe`. This folder is at `editors\notepad++` in the same release.
2. In Notepad++, open **Language > User Defined Language > Define your language…**, click **Import…** and pick `flint-light.xml`. If you use **Settings > Preferences > Dark Mode**, pick `flint-dark.xml` instead. Import only one, because both define the language **Flint**.
3. Copy `Flint.xml` to the `autoCompletion` folder in the Notepad++ install folder, usually `C:\Program Files\Notepad++\autoCompletion\`. Windows asks for administrator permission. Keep the name `Flint.xml` so it matches the language. Notepad++ reads completion files only from this folder, not from `%AppData%`. Restart Notepad++.
4. For `fn` and `case` snippets, install **FingerText2** from **Plugins > Plugins Admin…**. Then run **Plugins > FingerText2 > Import Snippets from ftd file** and pick `flint.ftd`. The snippets expand only in `.fl` files.
5. Download the 64-bit zip from the [NppLspClient releases](https://github.com/Ekopalypse/NppLspClient/releases) and extract it to `Notepad++\plugins\NppLspClient\`, usually `C:\Program Files\Notepad++\plugins\NppLspClient\`. Restart Notepad++.
6. Open **Plugins > NppLspClient > Open configuration file**, add this entry with your path to `flint.exe`, save the file and run **Plugins > NppLspClient > Apply current configuration**:

   ```toml
   [lspservers.flint]
   mode = "io"
   executable = 'C:\dev\flint\compiler\build\flint.exe'
   args = 'lsp'
   auto_start_server = false
   ```

   Keep the single quotes so backslashes stay literal. The section name must be `flint`, matching the language name in lowercase.

## Check the receipt project

1. Run **File > Open Folder as Workspace…** and pick `examples\receipt` in the extracted release. NppLspClient uses the workspace folder as the project root, so always open the folder that contains `flint.toml` this way.
2. Open `src\main.fl` and `src\pricing.fl` from the workspace panel. The status bar should name **Flint**, and keywords, types, strings and comments should be coloured. On a blank line, type `ca` and check that the list offers `case`. Press `Esc` and delete the text. If no list appears, turn on **Settings > Preferences > Auto-Completion > Enable auto-completion on each input** with **Function and word completion**.
   On the blank line, type `fn` and press `Tab`. Expect `fn name(value: Int) -> Int {` with `name` selected. Type `add`, press `Tab` to move to the parameter and `Shift+Tab` to go back. Undo until the line is blank. Type `case` and press `Tab`. Replace `value` in `Ok(value)` and check that the copy after `->` changes with it. Undo until the line is blank again.
3. Run **Plugins > NppLspClient > Start server for current language**. **Toggle console** in the same menu shows the server starting.
4. In `pricing.fl`, replace `13` with `"13"`. A squiggle should appear, and **Toggle diagnostics window** lists the type error. Undo the edit and check that the error clears without saving.
5. In `main.fl`, rest the mouse on `calculate_tax` to see its signature. Put the cursor inside it and run **Goto definition** to jump to `pricing.fl`. **Find references** lists the call and the declaration.
6. Delete `calculate_tax` after `pricing.` and let the completion list appear. Choose `calculate_tax`.
7. Remove the spaces around `=` in `let tax = pricing.calculate_tax(amount)` and run **Format document**. Expect the spaces to return.
8. Close both files without saving. In PowerShell in `examples\receipt`, run `echo 200 | flint run`. Expect `tax=26 total=226`.

Once the server starts reliably, set `auto_start_server = true` to skip step 3. To bind **Goto definition**, **Format document** and the other commands to keys, open **Settings > Shortcut Mapper… > Plugin commands**.

## Known limits

- While the server runs, its completion list can replace the keyword list as you type. Press `Ctrl+Space` to bring keywords back.
- NppLspClient has no rename command. Use [VS Code](../vscode) for cross-file rename, or `flint lint --fix` in a terminal for lint fixes.
- NppLspClient counts columns in bytes, and Flint counts them in UTF-16. On a line with non-ASCII text, underlines and jumps after that text land a little to the right. ASCII lines are exact.
- The highlighter matches words, not grammar. It colours every capitalised word as a type, leaves function calls and bit-array options uncoloured, and may leave literals like `1_000` or `1.5e3` uncoloured.
- If the server stops responding after an edit, run **Restart server for current language**. If a file changes on disk, close and reopen it rather than accepting Notepad++'s reload prompt.

The highlighting files validate against the Notepad++ UDL schema. This setup hasn't been tested in Notepad++ yet.

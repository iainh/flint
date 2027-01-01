// Run inside VS Code's extension host, against a disposable receipt project.
const assert = require('node:assert/strict');
const vscode = require('vscode');
const { commands, languages, workspace, window, Uri, WorkspaceEdit } = vscode;

exports.run = async () => {
  const root = workspace.workspaceFolders[0].uri;
  const main = await workspace.openTextDocument(Uri.joinPath(root, 'src/main.fl'));
  const pricing = await workspace.openTextDocument(Uri.joinPath(root, 'src/pricing.fl'));
  const editor = await window.showTextDocument(main);
  assert.equal(main.languageId, 'flint');
  await vscode.extensions.getExtension('iainh.flint').activate();

  function range(text) {
    const start = main.getText().indexOf(text);
    assert.notEqual(start, -1, text);
    return new vscode.Range(main.positionAt(start), main.positionAt(start + text.length));
  }
  async function diagnostics(broken) {
    for (let i = 0; i < 150; i++) {
      const errors = languages.getDiagnostics(main.uri).filter(d => d.severity === vscode.DiagnosticSeverity.Error);
      if (broken ? errors.some(d => d.message.includes('unknown_tax')) : !errors.length) return;
      await new Promise(resolve => setTimeout(resolve, 100));
    }
    assert.fail(`Expected broken=${broken}: ${JSON.stringify(languages.getDiagnostics(main.uri))}`);
  }

  assert(await editor.edit(e => e.replace(range('calculate_tax'), 'unknown_tax')));
  await diagnostics(true);
  assert(await editor.edit(e => e.replace(range('unknown_tax'), 'calculate_tax')));
  await diagnostics(false);
  const pos = range('calculate_tax').start;
  const hover = await commands.executeCommand('vscode.executeHoverProvider', main.uri, pos);
  assert(hover.some(h => h.contents.some(c => c.value.includes('calculate_tax'))));
  const options = await commands.executeCommand('vscode.executeCompletionItemProvider', main.uri, pos, '.');
  assert(options.items.some(i => (i.label.label || i.label) === 'calculate_tax'));
  const rename = await commands.executeCommand('vscode.executeDocumentRenameProvider', main.uri, pos, 'new_tax');
  assert(await workspace.applyEdit(rename));
  assert(main.getText().includes('pricing.new_tax(amount)'));
  assert(pricing.getText().includes('pub fn new_tax('));
  assert(await editor.edit(e => e.replace(range('tax = pricing.'), 'tax=pricing.')));
  const edits = await commands.executeCommand('vscode.executeFormatDocumentProvider', main.uri, { tabSize: 2, insertSpaces: true });
  const format = new WorkspaceEdit();
  format.set(main.uri, edits);
  assert(await workspace.applyEdit(format));
  assert(main.getText().includes('let tax = pricing.new_tax(amount)'));
  assert(main.isDirty && pricing.isDirty);

  const expected = Buffer.from(main.getText());
  assert(await editor.edit(e => e.insert(range('import flint/process').start, 'import flint/list\n')));
  assert(main.getText().includes('import flint/list'));
  // VS Code registers save participants after workbench restoration, which can lag activation.
  for (let i = 0; i < 150; i++) {
    await commands.executeCommand('workbench.action.files.save');
    if (!main.getText().includes('import flint/list')) break;
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  assert(!main.isDirty);
  assert.deepEqual(Buffer.from(await workspace.fs.readFile(main.uri)), expected);
  await workspace.fs.writeFile(Uri.joinPath(root, 'passed'), new Uint8Array());
};

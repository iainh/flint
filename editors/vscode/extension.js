const vscode = require('vscode');
const { LanguageClient } = require('vscode-languageclient/node');

let client;
let pending = Promise.resolve();

async function stop() {
  if (client) {
    await client.dispose();
    client = undefined;
  }
}

async function start() {
  await stop();
  const config = vscode.workspace.getConfiguration('flint');
  const server = config.get('server');
  const next = new LanguageClient('flint', 'Flint', {
    command: config.get('serverPath') || server,
    args: [server === 'front' ? '--lsp' : 'lsp']
  }, {
    documentSelector: [{ language: 'flint', scheme: 'file' }]
  });
  await next.start();
  client = next;
}

function restart() {
  pending = pending.then(start).catch(error => {
    vscode.window.showErrorMessage(`Flint: ${error.message}. Check flint.server and flint.serverPath, then run Flint: Restart Language Server.`);
  });
  return pending;
}

exports.activate = context => {
  context.subscriptions.push(vscode.commands.registerCommand('flint.restartServer', restart));
  return restart();
};

exports.deactivate = () => pending.then(stop);

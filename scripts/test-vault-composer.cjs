const assert = require('node:assert/strict');
const ui = require('node:fs').readFileSync(require('node:path').join(__dirname, '../ui/app.js'), 'utf8');

// Exercise the actual composer dispatch with no browser, network or vault.
const composer = ui.slice(ui.indexOf('function vaultFromComposer('), ui.indexOf('function openVault('));
function dispatch(line) {
  const calls = [];
  const noop = () => {};
  const input = { value: line };
  require('node:vm').runInNewContext(composer + '\nvaultFromComposer(input.value);', {
    input, draftNow: null, snapshotDraft: noop, clearDraft: noop, autosize: noop, commandMenu: { close: noop },
    storeVaultKey: (...args) => calls.push(['write', ...args]),
    openVault: name => calls.push(['dialog', name]),
    vaultNotice: text => calls.push(['notice', text]),
  });
  assert.equal(input.value, '');
  assert.equal(calls.length, 1);
  return calls[0];
}
for (const args of ['--show sample', '--remove sample', '--add sample', '--update sample', '--list', '--unknown:sample']) {
  const [action, text] = dispatch('/vault ' + args);
  assert.equal(action, 'notice', args);
  assert.match(text, /wa chat/);
  assert.doesNotMatch(text, /sample/);
}
assert.deepEqual(dispatch('/vault sample:dummy'), ['write', 'sample', 'dummy']);
assert.deepEqual(dispatch('/vault sample dummy'), ['write', 'sample', 'dummy']);
assert.deepEqual(dispatch('/vault sample'), ['dialog', 'sample']);
assert.deepEqual(dispatch('/vault'), ['dialog', '']);
console.log('vault composer dispatch ok');

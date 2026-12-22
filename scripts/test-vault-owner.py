"""Exercise the real trusted adapter with ephemeral homes; no listeners, network or production data."""
import importlib.util
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import uuid
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
SERVICE = ROOT / 'vault/wa_vault.py'
BIN = Path(sys.argv[1]).resolve()
LIB = BIN / 'libwa_vault.so'


def load():
    spec = importlib.util.spec_from_file_location('broker', SERVICE)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod.log = lambda _: None
    return mod


def refused(call, kind):
    try:
        call()
    except kind:
        return
    raise AssertionError('expected refusal')


with tempfile.TemporaryDirectory() as tmp:
    os.umask(0o077)
    root = Path(tmp).resolve()
    src, dest, sealed = [root / n for n in ('legacy', 'new', 'sealed')]
    for directory in (src, dest, sealed):
        directory.mkdir()
    admin, pw, go, api, stale, active, access, refresh, rotated = [secrets.token_hex(23) for _ in range(9)]
    os.environ.clear()
    os.environ.update(HOME=tmp, WASM_AGENT_HOME=tmp, WASM_AGENT_VAULT_DIR=str(sealed),
                      WASM_AGENT_VAULT_KEYSTORE='passphrase', WASM_AGENT_VAULT_PASSPHRASE=pw,
                      WA_VAULT_ADMIN_TOKEN=admin, WA_VAULT_DATA=str(src))
    old = load()
    identity = str(uuid.uuid4())
    old.update_store(lambda m: m.update(_vault_id=identity))
    old.set_provider_key('opencode-go', go, door=True)
    old.set_provider_key('anthropic-api', api, door=True)
    url = 'https://example.invalid/mcp'
    for value in (stale, active):
        old.mcp_store('demo', dict(value=value, upstream=url))
    old.write_key_file(old.mcp_key_path('demo', 1), stale)
    old.anthropic_write_tokens('a', dict(access=access, refresh=refresh, expires=1))
    old.update_store(lambda m: m.update(anthropic=dict(active='a', accounts={'a': {'generation': 'v1'}})))
    old.release_generate()
    payload = dict(sha256='ab' * 32)
    signature = old.release_sign(payload)
    seed = old.read_release_seed()
    private = [admin, pw, go, api, stale, active, access, refresh, rotated, seed.hex()]

    def run(*args, success=True):
        p = subprocess.run(args, capture_output=True, timeout=40)
        assert not any(x.encode() in p.stdout + p.stderr for x in private)
        assert (p.returncode == 0) == success, (p.returncode, p.stderr[:220])

    def cli(*args, **kw):
        run(BIN / 'wa-vault', *args, **kw)

    cli('list')
    os.environ.update(WA_VAULT_DATA=str(dest), WA_VAULT_OWNER_LIB=str(LIB))
    stage = (sys.executable, '-I', '-B', SERVICE, '--stage-owner', src)
    run(*stage, success=False)  # backup budget unspent
    assert not any(dest.iterdir())
    old.release_backup(str(root / 'offline'))
    before = {p: p.read_bytes() for p in src.rglob('*') if p.is_file()}
    active_path = Path(old.mcp_key_path('demo', 2))
    active_path.unlink()
    run(*stage, success=False)  # never substitute a stale generation
    active_path.symlink_to(old.mcp_key_path('demo', 1))
    run(*stage, success=False)
    active_path.unlink()
    active_path.write_bytes(before[active_path])
    run(*stage)
    assert all(p.read_bytes() == data for p, data in before.items())
    new = load()
    new.open_owner()
    store = new.read_store()
    assert store == old.read_store()
    assert new.public_status(store) == old.public_status(old.read_store())
    assert all(x not in json.dumps(store) for x in private)
    cli('audit', 'verify')
    # Cold reopen in another directory on the durable passphrase alone.
    recovered = root / 'recovered'
    shutil.copytree(sealed, recovered)
    os.environ['WASM_AGENT_VAULT_DIR'] = str(recovered)
    restored = load()
    restored.open_owner()
    assert restored.release_sign(payload) == signature
    assert restored.read_key('opencode-go', restored.read_store()) == go
    os.environ['WASM_AGENT_VAULT_DIR'] = str(sealed)
    assert new.read_key('opencode-go', store) == go and new.read_key('anthropic-api', store) == api
    assert new.mcp_read_value('demo', 1, store) is None and new.mcp_read_value('demo', 2, store) == active
    assert new.mcp_entries(store)['demo']['upstream'] == url
    assert new.anthropic_read_tokens('a', store)['refresh'] == refresh
    # Exercise the real provider boundary with no listener and no network.
    body = json.dumps({'messages': [go, api, active, access, refresh, admin, 'safe']}).encode()
    body = body.replace(go.encode(), ('\\u%04x' % ord(go[0]) + go[1:]).encode())
    request = Mock(path='/opencode-go/v1/chat/completions', headers={}, command='POST')
    request.read_body.return_value = body
    with patch.object(new, 'OPENCODE_BASE', 'http://127.0.0.1/v1'), patch.object(new.http.client, 'HTTPConnection') as conn:
        new.ProxyHandler.proxy(request)
        request.send_error_json.assert_not_called()
        sent = conn.return_value.request.call_args.kwargs
        assert json.loads(sent['body'])['messages'] == ['[...masked]'] * 6 + ['safe']
        assert sent['headers']['Authorization'] == 'Bearer ' + go
    refused(lambda: store.outbound(url, {'X-Leak': active}, body), new.VaultError)
    refused(lambda: store.outbound(url, {}, b'not-json'), new.VaultError)
    assert new.release_sign(payload) == signature
    refused(new.release_backup, new.VaultError)
    refused(lambda: new.release_generate(True), new.VaultError)
    refused(store.save, new.VaultError)
    refused(lambda: store.outbound(url, {}, body), new.VaultError)
    new.anthropic_token_call = lambda _: (dict(access=rotated, refresh=refresh, expires=10**14), None)
    assert new.anthropic_credential(new.read_store()) == ('a', rotated)
    new.set_provider_key('opencode-go', rotated, door=True)
    new.mcp_store('demo', dict(value=rotated, upstream='https://test.invalid/mcp'))
    restarted = load()
    restarted.open_owner()
    current = restarted.read_store()
    assert restarted.read_key('opencode-go', current) == rotated
    assert restarted.anthropic_credential(current) == ('a', rotated)
    assert restarted.mcp_read_value('demo', 3, current) == rotated
    assert restarted.mcp_read_value('demo', 2, current) is None
    restarted.mcp_delete('demo', 3)
    assert not restarted.mcp_entries(restarted.read_store())
    for name in ('broker/v1', 'broker/release-signing'):
        cli('reveal', name, success=False)
        cli('delete', name, success=False)
    cli('audit', 'verify')
    assert not (dest / 'keys').exists()
    for folder in (sealed, dest):
        for path in folder.rglob('*'):
            if path.is_file():
                data = path.read_bytes()
                assert seed not in data and not any(x.encode() in data for x in private)
    os.environ['WASM_AGENT_VAULT_PASSPHRASE'] = 'wrong'
    locked = load()
    refused(locked.open_owner, locked.VaultError)
    os.environ['WASM_AGENT_VAULT_PASSPHRASE'] = pw
    conflict = root / 'conflict'
    conflict.mkdir()
    os.environ['WA_VAULT_DATA'] = str(conflict)
    run(*stage, success=False)  # never overwrite a rotated vault with an old source
    assert not (conflict / 'vault.json' / 'owner-v1').exists()
    os.environ['WA_VAULT_DATA'] = str(dest)
    assert restarted.read_key('opencode-go', restarted.read_store()) == rotated
    os.environ['WA_VAULT_ADMIN_TOKEN'] = secrets.token_hex(24)
    wrong = load()
    refused(wrong.open_owner, wrong.VaultError)
    os.environ['WA_VAULT_ADMIN_TOKEN'] = admin
    os.environ.pop('WA_VAULT_OWNER_LIB')
    refused(load().open_owner, ValueError)
    assert not (dest / 'keys').exists()
    print('vault owner ok: stage, restart, signer, provider rotate, OAuth refresh, MCP rebind/delete, audit, refusals')

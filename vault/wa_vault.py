#!/usr/bin/env python3
"""wa-vault: the provider keys live here, and the agent can use them without being able to read them.

Why this is a separate process (and, deployed, a separate container): the agent has a shell that runs
as the node's own user, so any file, environment variable or memory the node can read, the agent can
read too - `cat`, `env`, `/proc/self/environ`. A key "hidden" inside the node is a key the agent holds.
The only boundary that holds is a process the agent cannot reach into, with storage it cannot mount.
So the node never receives a key: it sends its request here with a placeholder, and this process puts
the real credential on the upstream request and streams the answer back. The agent can *use* a key -
test a provider, run a turn - and there is no path by which it can *retrieve* one.

Two listeners, two audiences:

  proxy  (WA_VAULT_PROXY_PORT, default 8810) - the node's side. Fixed routes to fixed upstreams:
         /opencode-go/v1/<path>         -> https://opencode.ai/zen/go/v1/<path>   (API key)
         /anthropic-api/v1/<path>       -> https://api.anthropic.com/v1/<path>  (API key, x-api-key, raw)
         /mcp/<name>/<path>             -> the upstream bound to mcp entry <name> when it was stored
                                           (GET, POST, DELETE; header = prefix + value, set here only)
         /status                        -> which providers are configured/enabled, the mcp entries'
                                           names, hosts, set_at and generation; no values
         /login/mcp/<name>              -> store/replace an mcp entry: a bare token, the upstream it is
                                           bound to, its header and prefix (keys/mcp-<name>.key)
         /login/opencode-go             -> the CLI's `/login`: store/replace the opencode-go key
                                           (keys/opencode-go.key). Write-only, like the admin API: a
                                           key can be placed, and no answer carries a value.
  admin  (WA_VAULT_ADMIN_PORT, default 8801) - the operator's side: the page and its API. Every API
         call needs the admin token (`X-Vault-Token`), which is given to this process only and lives
         on the host, outside anything the agent can mount.

Rules this file is built around:

  1. **No read path.** No endpoint on either listener returns a stored value - not the admin API, not
     the proxy, not an error message. The admin API is write/replace/delete/status only. A stolen admin
     token can overwrite or delete a key; it cannot read one. The node-side `/login` routes need no
     token - they are how a person signs in from `wa chat` - so the agent can reach them too: it can
     place the opencode-go key (`<data>/keys/opencode-go.key`, never mounted by the agent), and it still cannot read one. Removing a credential stays on the admin page.
  2. **The upstream is fixed per route.** The node chooses a path under a route, never a host. No Host
     header passthrough, and no redirect following (a redirect would carry the credential to wherever
     it points).
  3. **The node's own credential headers are dropped**, and the vault's are set. The placeholder the
     node sends is never forwarded.

Standard library only, so the image is the interpreter and this file.
"""

import base64
import binascii
import hashlib
import hmac
import uuid
import http.client
import json
import os
import re
import sys
import shutil
import subprocess
import tempfile
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# Upstreams. Overridable only so a test can aim the vault at a local fixture.
OPENCODE_BASE = os.environ.get("WA_VAULT_OPENCODE_BASE", "https://opencode.ai/zen/go/v1").rstrip("/")

DATA_DIR = os.environ.get("WA_VAULT_DATA", "/data")
STORE_PATH = os.path.join(DATA_DIR, "vault.json")
# API keys are files: `<provider>.key`, one line, mode 600, in a directory only this process opens.
# vault.json keeps what may be said about a key (when, enabled, generation) and never the key itself.
KEYS_DIR = os.path.join(DATA_DIR, "keys")
# Every provider whose credential is a key FILE this process owns. `anthropic-api` is a paid route: the
# key is a balance, so it is a key like opencode-go's and nothing like the OAuth account above it.
KEY_PROVIDERS = ("opencode-go", "anthropic-api")

# --- Anthropic: a Claude subscription (Pro/Max) over OAuth ------------------------------------------
#
# Every constant below is pi's (github.com/earendil-works/pi, formerly badlogic/pi-mono, commit
# 356d346e48a8, packages/ai/src/auth/oauth/anthropic.ts), the open-source client this flow is copied from:
ANTHROPIC_CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"   # :14 (base64 there, decoded here)
ANTHROPIC_AUTHORIZE_URL = "https://claude.ai/oauth/authorize"  # :15
ANTHROPIC_TOKEN_URL = "https://platform.claude.com/v1/oauth/token"  # :16
# The copy-code login (:200-235): the vault runs where no browser can reach a loopback callback, so the
# person signs in in any browser and pastes the `code#state` Anthropic shows.
ANTHROPIC_REDIRECT_URI = "https://platform.claude.com/oauth/code/callback"  # :23
ANTHROPIC_SCOPES = ("org:create_api_key user:profile user:inference user:sessions:claude_code "
                    "user:mcp_servers user:file_upload")  # :26-27
# The API the tokens are used against (packages/ai/src/providers/anthropic.ts:78).
ANTHROPIC_BASE = "https://api.anthropic.com"
# pi stores `expires` five minutes before the server's own expiry (:136, :274); refreshed when that passes.
ANTHROPIC_EXPIRY_MARGIN_MS = 5 * 60 * 1000
# The Messages API version an API-KEY request carries (platform.claude.com/docs/en/api/versioning, read
# 02/12). The vault sets it on this route, so the one header a paid request must have cannot be forgotten by
# the caller; a node that already sends it gets this same value, replaced rather than duplicated.
ANTHROPIC_VERSION = "2023-06-01"
# An authorize URL is good for this long; a code pasted after it is refused and the person starts again.
ANTHROPIC_PENDING_MS = 30 * 60 * 1000
_anthropic_pending = {}             # state -> {"verifier", "at"}: in memory only, a restart drops them
_anthropic_lock = threading.Lock()  # one refresh at a time, so two turns never spend one refresh token twice
ADMIN_TOKEN = os.environ.get("WA_VAULT_ADMIN_TOKEN", "")
PROXY_PORT = int(os.environ.get("WA_VAULT_PROXY_PORT", "8810"))
ADMIN_PORT = int(os.environ.get("WA_VAULT_ADMIN_PORT", "8801"))
BIND = os.environ.get("WA_VAULT_BIND", "0.0.0.0")
# The admin listener can be bound apart from the proxy, so a deployment can keep the token-gated page off
# the network the agent shares with the vault (the proxy must stay reachable from the agent; the page need not).
ADMIN_BIND = os.environ.get("WA_VAULT_ADMIN_BIND", BIND)
# The proxy answers only to its own loopback Host (127.0.0.1, localhost or [::1] with PROXY_PORT). A
# deployment that reaches it by another name - a container's DNS name, a published port, a LAN address -
# names each exact Host value it uses here, comma-separated (`wa-vault:8810,192.168.1.27:8765`).
PROXY_HOSTS = frozenset(host.strip().lower() for host in os.environ.get("WA_VAULT_PROXY_HOSTS", "").split(",")
                        if host.strip())
UPSTREAM_TIMEOUT = float(os.environ.get("WA_VAULT_UPSTREAM_TIMEOUT", "3600"))

PROVIDERS = ("opencode-go", "anthropic", "anthropic-api")

# Headers never forwarded upstream: hop-by-hop, the node's own credential and identity, and anything
# that could steer the request to another host.
DROP_REQUEST = {
    "host", "connection", "keep-alive", "proxy-connection", "transfer-encoding", "te", "trailer",
    "upgrade", "content-length", "authorization", "chatgpt-account-id", "cookie", "proxy-authorization",
    "forwarded", "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto", "x-real-ip",
    "x-vault-token", "x-vault-instance", "x-wa-vault-generation", "x-api-key",
}
DROP_RESPONSE = {
    "connection", "keep-alive", "transfer-encoding", "content-length", "set-cookie", "trailer",
    "upgrade", "proxy-authenticate",
}

_store_lock = threading.Lock()      # every read-modify-write of the store


def log(message):
    # One line per event, never a value: the admin token, keys and tokens never reach a log.
    sys.stderr.write(time.strftime("%Y-%m-%dT%H:%M:%S ") + message + "\n")
    sys.stderr.flush()


def now_ms():
    return int(time.time() * 1000)


# --- the store ---------------------------------------------------------------------------------

# A staged broker uses a *new*, private data directory. Making vault.json a
# directory also stops an older installer from initializing a plaintext store.
_owner = None


class OwnerStore(dict):
    """Only metadata is iterable/serializable. Changes belong to this snapshot."""
    def __init__(self, reply):
        super().__init__(reply['result'])
        self.version = reply['version']
        self.present = set(reply['names'])
        self.changes = {}

    def use(self, key):
        return _owner.call('use', key=key, version=self.version)['result']

    def outbound(self, url, headers, body):
        try:
            if any(k.lower() == 'content-encoding' and v.lower() != 'identity' for k, v in headers.items()):
                raise ValueError('encoded body')
            data = json.loads(body) if body else None
            if body and not isinstance(data, dict):
                raise ValueError('not a JSON object')
            result = _owner.call('outbound', route=[url, urllib.parse.unquote(url), headers],
                                 body=data, version=self.version)['result']
            return json.dumps(result, ensure_ascii=False, allow_nan=False).encode() if body else body
        except (ValueError, RecursionError):
            raise VaultError(400, 'vault_body_refused', 'expected an uncompressed JSON object') from None

    def save(self):
        try:
            self.version = _owner.call('commit', meta=self, changes=self.changes,
                                       version=self.version)['version']
            for name, value in self.changes.items():
                if value is None:
                    self.present.discard(name)
                else:
                    self.present.add(name)
        finally:
            self.changes.clear()


class RustOwner:
    """Trusted broker process only. One Rust vault owner, reached by CDLL or the wa binary pipe."""
    def __init__(self, identity):
        import ctypes
        lib = os.environ.get('WA_VAULT_OWNER_LIB', '')
        self.directory = os.environ.get('WASM_AGENT_VAULT_DIR', '')
        if not os.path.isabs(self.directory) or not identity or len(ADMIN_TOKEN) < 24:
            raise ValueError('owner configuration required')
        self.identity = identity
        self.lock = threading.Lock()
        self.invoke = None
        self.process = None
        if lib:
            if not os.path.isabs(lib):
                raise ValueError('owner library configuration required')
            self.invoke = ctypes.CDLL(lib).wa_vault_broker_v1
            self.invoke.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t]
            self.invoke.restype = ctypes.c_size_t
        else:
            binary = os.environ.get('WA_VAULT_OWNER_BIN') or shutil.which('wa') or os.path.join(os.path.expanduser('~'), '.local', 'bin', 'wa')
            if not os.path.isabs(binary) or not os.path.exists(binary):
                raise ValueError('owner binary required')
            self.process = subprocess.Popen(
                [binary, 'vault', 'broker', '--stdio'], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL, text=True, bufsize=1)

    def call(self, op, **fields):
        request = dict(fields, op=op, dir=self.directory, admin=ADMIN_TOKEN, id=self.identity)
        with self.lock:
            if self.process is not None:
                payload = json.dumps(request, ensure_ascii=False) + '\n'
                try:
                    self.process.stdin.write(payload)
                    self.process.stdin.flush()
                    line = self.process.stdout.readline()
                except (BrokenPipeError, OSError):
                    line = ''
                if not line:
                    raise VaultError(503, 'vault_owner_refused', 'sealed vault unavailable or changed; reconcile status')
                try:
                    answer = json.loads(line)
                except ValueError:
                    raise VaultError(503, 'vault_owner_refused', 'sealed vault unavailable or changed; reconcile status') from None
                if isinstance(answer, dict) and isinstance(answer.get('error'), str):
                    raise VaultError(503, 'vault_owner_refused', answer['error'])
                return answer
            import ctypes
            payload = json.dumps(request, ensure_ascii=False).encode()
            buf = ctypes.create_string_buffer((4 << 20) + 1024)
            n = self.invoke(payload, len(payload), buf, len(buf))
            if not n:
                raise VaultError(503, 'vault_owner_refused', 'sealed vault unavailable or changed; reconcile status')
            try:
                return json.loads(buf[:n])
            finally:
                ctypes.memset(buf, 0, n)


def open_owner():
    global _owner
    if os.path.islink(STORE_PATH):
        raise ValueError('indirect broker path')
    if os.path.isdir(STORE_PATH):
        with open(os.path.join(STORE_PATH, 'owner-v1'), encoding='ascii') as receipt:
            owner = RustOwner(receipt.read().strip())
        owner.call('status')
        _owner = owner
    elif 'WA_VAULT_OWNER_LIB' in os.environ or os.path.lexists(os.path.join(DATA_DIR, '.owner-required')):
        raise ValueError('owner receipt missing')


def stage_owner(source):
    """Offline only. Source remains intact. No live switch, source deletion or automatic retry."""
    import stat
    from pathlib import Path
    src = Path(source)
    dest = Path(DATA_DIR)
    sealed = Path(os.environ['WASM_AGENT_VAULT_DIR'])
    if not all(p.is_absolute() and p.resolve() == p for p in (src, dest, sealed)):
        raise ValueError('absolute canonical paths required')
    for a, b in ((src, dest), (src, sealed), (dest, sealed)):
        if a == b or a in b.parents or b in a.parents:
            raise ValueError('separate directories required')
    keys = src / 'keys'
    for directory in (src, keys, dest, sealed):
        info = directory.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise ValueError('private directory required')
    if any(dest.iterdir()):
        raise ValueError('empty destination required')

    def read(path):
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as f:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.geteuid()
                    or info.st_mode & 0o077 or not 0 < info.st_size <= 2 << 20):
                raise ValueError('private regular source required')
            data = f.read(info.st_size + 1)
            if len(data) != info.st_size:
                raise ValueError('source changed')
            return data

    def unique(pairs):
        obj = dict(pairs)
        if len(obj) != len(pairs):
            raise ValueError('duplicate field')
        return obj

    meta = json.loads(read(src / 'vault.json'), object_pairs_hook=unique)
    identity = str(uuid.UUID(meta['_vault_id']))
    if identity != meta['_vault_id'] or set(meta) - set(KEY_PROVIDERS) - {
            '_vault_id', '_go_operations', MCP_STORE, RELEASE_KEY, 'anthropic'}:
        raise ValueError('unknown broker format')
    owner = RustOwner(identity)
    values = {}
    for provider in KEY_PROVIDERS:
        path = keys / (provider + '.key')
        item = meta.get(provider, {})
        if not isinstance(item, dict) or 'key' in item:
            raise ValueError('legacy inline key requires reconciliation')
        if os.path.lexists(path):
            value = read(path).decode().strip()
            if not valid_key(value):
                raise ValueError('invalid provider credential')
            values[path.name] = value
        elif item.get('set_at') is not None or item.get('enabled') is True:
            raise ValueError('missing provider credential')
    for name, item in meta.get(MCP_STORE, {}).items():
        path = keys / os.path.basename(mcp_key_path(name, item['generation']))
        header, prefix = item['header'], item['prefix']
        token = read(path).decode().strip()
        if (mcp_upstream(item['upstream']) != item['upstream'] or not MCP_HEADER.fullmatch(header)
                or header.lower() in MCP_HEADER_REFUSED or len(prefix) > 64
                or any(not 32 <= ord(c) < 127 for c in prefix) or not 0 < len(token) <= 8192
                or any(not 32 < ord(c) < 127 for c in token)):
            raise ValueError('invalid connector binding')
        values[path.name] = token
    oauth = meta.get('anthropic', {})
    accounts = oauth.get('accounts', {})
    if oauth.get('active') is not None and oauth['active'] not in accounts:
        raise ValueError('unknown active account')
    for account in accounts:
        path = keys / os.path.basename(anthropic_token_path(account))
        tokens = json.loads(read(path), object_pairs_hook=unique)
        if not all(isinstance(tokens[k], str) and tokens[k] for k in ('access', 'refresh')):
            raise ValueError('incomplete OAuth')
        values[path.name] = tokens
    seed = None
    if RELEASE_KEY in meta:
        seed = read(keys / (RELEASE_KEY + '.ed25519'))
        item = meta[RELEASE_KEY]
        if (len(seed) != 32 or item.get('backup_taken') is not True
                or item['key_id'] != release_key_id(item['public_key']) or ed25519_public(seed).hex() != item['public_key']):
            raise ValueError('release key not backed up or mismatched')
        seed = seed.hex()
    for path in keys.iterdir():
        if path.name in values or (seed and path.name == RELEASE_KEY + '.ed25519'):
            continue
        # Stale generations are never candidates, even if the current one is absent.
        match = re.fullmatch(r'mcp-(.+)\.([1-9][0-9]*)\.key', path.name)
        if not match or match[1] not in meta.get(MCP_STORE, {}) or int(match[2]) >= meta[MCP_STORE][match[1]]['generation']:
            raise ValueError('unaccounted credential')
    (dest / '.owner-required').touch(mode=0o600, exist_ok=False)
    (dest / 'vault.json').mkdir(mode=0o700)
    owner.call('import', meta=meta, changes=values, seed=seed)
    # Reopen from disk; publish only after matching every live value, binding and public key.
    verify = owner.call('status')
    if verify['result'] != meta or any(owner.call('use', version=verify['version'], key=k)['result'] != v
                                      for k, v in values.items()):
        raise ValueError('verification failed')
    with (dest / 'vault.json' / 'owner-v1').open('x', encoding='ascii') as f:
        f.write(identity + '\n')
        f.flush()
        os.fsync(f.fileno())


def init_owner():
    """Fresh owner-mode broker: an empty legacy source staged into the one Rust vault."""
    source = tempfile.mkdtemp(prefix='wa-broker-init-', dir='/tmp' if os.name == 'posix' else None)
    try:
        os.chmod(source, 0o700)
        keys = os.path.join(source, 'keys')
        os.mkdir(keys, 0o700)
        meta = {'_vault_id': str(uuid.uuid4()), '_mcp': {}, '_go_operations': []}
        with open(os.path.join(source, 'vault.json'), 'w', encoding='utf-8') as handle:
            json.dump(meta, handle)
        os.chmod(os.path.join(source, 'vault.json'), 0o600)
        stage_owner(source)
    finally:
        shutil.rmtree(source, ignore_errors=True)


def read_store():
    if _owner:
        return OwnerStore(_owner.call('status'))
    try:
        with open(STORE_PATH, "r", encoding="utf-8") as handle:
            value = json.load(handle)
        return value if isinstance(value, dict) else {}
    except FileNotFoundError:
        return {}


def write_store(value):
    if _owner:
        return value.save()
    # Atomic and private: a temp file in the same directory, mode 600, then a rename.
    os.makedirs(DATA_DIR, mode=0o700, exist_ok=True)
    fd, temp = tempfile.mkstemp(prefix=".vault-", dir=DATA_DIR)
    try:
        if os.name == "posix":
            os.fchmod(fd, 0o600)
        else:
            # Windows inherits the explicitly selected data directory's ACL; chmod is
            # not an ACL sandbox. Tests prove behavior, not a secret-isolation deployment.
            os.chmod(temp, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(value, handle)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp, STORE_PATH)
    except BaseException:
        try:
            os.close(fd)
        except OSError:
            pass
        try:
            os.unlink(temp)
        except FileNotFoundError:
            pass
        raise


def update_store(mutate):
    with _store_lock:
        value = read_store()
        mutate(value)
        write_store(value)
        return value


# --- key files ---------------------------------------------------------------------------------

def key_path(provider):
    if provider not in KEY_PROVIDERS:
        raise VaultError(404, "vault_no_route", "no key file for " + str(provider))
    return os.path.join(KEYS_DIR, provider + ".key")


def read_key(provider, store=None):
    """The key, for the one header that carries it upstream. Never logged, never returned."""
    if _owner:
        return store.use(os.path.basename(key_path(provider)))
    try:
        with open(key_path(provider), "r", encoding="utf-8") as handle:
            value = handle.read().strip()
        return value or None
    except FileNotFoundError:
        return None


def write_key(provider, value, store=None):
    if _owner:
        store.changes[os.path.basename(key_path(provider))] = value.strip()
        return
    write_key_file(key_path(provider), value)


def write_key_file(path, value):
    # Same rule as the store: a private temp file in the same directory, fsync, then a rename.
    os.makedirs(KEYS_DIR, mode=0o700, exist_ok=True)
    fd, temp = tempfile.mkstemp(prefix=".key-", dir=KEYS_DIR)
    try:
        os.chmod(temp, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(value.strip() + "\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp, path)
    except BaseException:
        try:
            os.close(fd)
        except OSError:
            pass
        try:
            os.unlink(temp)
        except FileNotFoundError:
            pass
        raise


def delete_key(provider, store=None):
    if _owner:
        store.changes[os.path.basename(key_path(provider))] = None
        return
    try:
        os.unlink(key_path(provider))
    except FileNotFoundError:
        pass


def migrate_keys(store):
    """A key from before key files moves out of vault.json into its file, once."""
    for provider in KEY_PROVIDERS:
        item = entry(store, provider)
        if item.get("key"):
            if not read_key(provider, store):
                write_key(provider, item["key"])
            item.pop("key", None)
            store[provider] = item
            log(provider + " key moved to its key file")


def valid_key(key):
    return isinstance(key, str) and key.strip() and len(key) <= 4096 and not any(c.isspace() for c in key.strip())


def entry(store, provider):
    value = store.get(provider)
    return value if isinstance(value, dict) else {}


def configured(store, provider):
    if _owner:
        return provider in KEY_PROVIDERS and provider + '.key' in store.present
    return provider in KEY_PROVIDERS and read_key(provider, store) is not None


def enabled(store, provider):
    return entry(store, provider).get("enabled", True) is not False


def public_status(store, operator=False):
    """What may be said about the store: presence, timestamps and the account id. Never a value."""
    out = {}
    for provider in PROVIDERS:
        if provider == "anthropic":
            out[provider] = anthropic_status(store)
            continue
        item = entry(store, provider)
        status = {"configured": configured(store, provider), "enabled": enabled(store, provider),
                  "set_at": item.get("set_at"),
                  "generation": item.get("generation", "legacy" if configured(store, provider) else "absent")}
        if operator:
            status["operation"] = item.get("operation")
        if provider == 'opencode-go':
            # Opaque current-write receipt, not credential-derived; lets the parent verify a
            # frame result against the effective broker rather than trusting postMessage.
            status['operation'] = item.get('operation')
        out[provider] = status
    return out


# --- ed25519 (RFC 8032), pure standard library ----------------------------------------------------
#
# The vault signs a release manifest and never returns the key, so it needs an ed25519 signer - and this
# image is `python:3.13-alpine` with nothing installed (the premise of this file: the image is the
# interpreter and this file). The curve arithmetic therefore lives here, written from RFC 8032 §5.1 in
# extended twisted-Edwards coordinates (dbl-2008-hwcd). It is checked against the RFC's own test vectors
# (§7.1) in `scripts/test-vault-sign.py`, and every signature it makes is verified by the node's ring on
# the other side of the seam, so an error in it cannot pass unseen by both.
_E_P = 2 ** 255 - 19
_E_L = 2 ** 252 + 27742317777372353535851937790883648493
_E_D = -121665 * pow(121666, _E_P - 2, _E_P) % _E_P
# The base point: y = 4/5, x the even root (RFC 8032 §5.1). Spelled out so this file needs no decoder.
_E_BX = 15112221349535400772501151409588531511454012693041857206046113283949847762202
_E_BY = 46316835694926478169428394003475163141307993866256225615783033603165251855960
_E_BASE = (_E_BX, _E_BY, 1, _E_BX * _E_BY % _E_P)


def _e_add(one, two):
    x1, y1, z1, t1 = one
    x2, y2, z2, t2 = two
    a = (y1 - x1) * (y2 - x2) % _E_P
    b = (y1 + x1) * (y2 + x2) % _E_P
    c = t1 * 2 * _E_D * t2 % _E_P
    d = z1 * 2 * z2 % _E_P
    e, f, g, h = b - a, d - c, d + c, b + a
    return (e * f % _E_P, g * h % _E_P, f * g % _E_P, e * h % _E_P)


def _e_double(one):
    x1, y1, z1, _ = one
    a = x1 * x1 % _E_P
    b = y1 * y1 % _E_P
    c = 2 * z1 * z1 % _E_P
    h = a + b
    e = h - (x1 + y1) * (x1 + y1)
    g = a - b
    f = c + g
    return (e * f % _E_P, g * h % _E_P, f * g % _E_P, e * h % _E_P)


def _e_mult(scalar, point):
    result = (0, 1, 1, 0)          # the neutral element
    addend = point
    while scalar > 0:
        if scalar & 1:
            result = _e_add(result, addend)
        addend = _e_double(addend)
        scalar >>= 1
    return result


def _e_encode(point):
    x, y, z, _ = point
    inverse = pow(z, _E_P - 2, _E_P)
    x, y = x * inverse % _E_P, y * inverse % _E_P
    return int.to_bytes(y | ((x & 1) << 255), 32, "little")


def _e_clamp(digest):
    scalar = int.from_bytes(digest[:32], "little") & ((1 << 254) - 8)
    return scalar | (1 << 254)


def ed25519_public(seed):
    """The 32-byte public key of a 32-byte seed (RFC 8032 §5.1.5)."""
    return _e_encode(_e_mult(_e_clamp(hashlib.sha512(seed).digest()), _E_BASE))


def ed25519_sign(seed, message):
    """RFC 8032 §5.1.6: the 64-byte signature of `message` under this seed."""
    digest = hashlib.sha512(seed).digest()
    scalar = _e_clamp(digest)
    public = _e_encode(_e_mult(scalar, _E_BASE))
    nonce = int.from_bytes(hashlib.sha512(digest[32:] + message).digest(), "little") % _E_L
    point = _e_encode(_e_mult(nonce, _E_BASE))
    challenge = int.from_bytes(hashlib.sha512(point + public + message).digest(), "little") % _E_L
    return point + int.to_bytes((nonce + challenge * scalar) % _E_L, 32, "little")


# --- the release signing key ----------------------------------------------------------------------
#
# One ed25519 key, `release-signing`, that exists so a node can trust a download: a release ships
# `SHA256SUMS` and `SHA256SUMS.sig`, the signature is made here, and a node verifies it against a public
# key it already holds (embedded in its binary, or listed in its config). That closes the hole this key
# was asked for: a node that checks a download against a checksum from the SAME release trusts whoever
# can publish that release with both halves at once.
#
# What holds, and is tested (`scripts/test-vault-sign.py`):
#
#   1. **Admin only.** Every release-signing route is under the admin listener. The proxy the nodes use
#      answers 404 for all of them, so an agent that can reach the proxy cannot make a signature.
#   2. **The seed never comes back.** `sign` answers a signature and a key id. The one exception is the
#      BACKUP: exactly one export, offered at creation time, by the page or to a file the operator names
#      - and after it, no route returns the seed, ever (`store[release-signing].backup_taken`).
#   3. **One line per signature**, naming the key id and the manifest's sha256 - never key material.
RELEASE_KEY = "release-signing"
RELEASE_SEED_PATH = os.path.join(KEYS_DIR, RELEASE_KEY + ".ed25519")


def read_release_seed():
    """The 32-byte seed, for the two operations that may hold it: sign, and the one backup."""
    try:
        with open(RELEASE_SEED_PATH, "rb") as handle:
            value = handle.read(32)
    except FileNotFoundError:
        return None
    return value if len(value) == 32 else None


def write_release_seed(seed):
    # Same discipline as a key file: a private temp file in the same directory, fsync, then a rename.
    os.makedirs(KEYS_DIR, mode=0o700, exist_ok=True)
    fd, temp = tempfile.mkstemp(prefix=".signing-", dir=KEYS_DIR)
    try:
        os.chmod(temp, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(seed)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp, RELEASE_SEED_PATH)
    except BaseException:
        try:
            os.close(fd)
        except OSError:
            pass
        try:
            os.unlink(temp)
        except FileNotFoundError:
            pass
        raise


def release_key_id(public_hex):
    """A key id a person can compare: `sha256(public key)`'s first 16 hex, prefixed with the name."""
    return RELEASE_KEY + "-" + hashlib.sha256(bytes.fromhex(public_hex)).hexdigest()[:16]


def release_entry(store):
    value = store.get(RELEASE_KEY)
    return value if isinstance(value, dict) else {}


def release_status(store):
    """What may be said about the signing key: its id and its PUBLIC half. Never the seed."""
    item = release_entry(store)
    if _owner and item:
        return dict(configured=True, key_id=item['key_id'], public_key=item['public_key'],
                    created_at=item.get('created_at'), backup_taken=True, signatures=item.get('signatures', 0))
    seed = None if _owner else read_release_seed()
    if seed is None:
        return {"configured": False, "key_id": None, "public_key": None, "created_at": None,
                "backup_taken": True, "signatures": item.get("signatures", 0)}
    public = item.get("public_key") or ed25519_public(seed).hex()
    return {"configured": True, "key_id": item.get("key_id") or release_key_id(public),
            "public_key": public, "created_at": item.get("created_at"),
            "backup_taken": bool(item.get("backup_taken")), "signatures": item.get("signatures", 0)}


def release_generate(replace=False):
    """Generate the key INSIDE the vault. Answers the public half; the seed stays in its file."""
    def put(store):
        if _owner:
            raise VaultError(409, "vault_sign_only", "sealed release keys are sign-only")
        if read_release_seed() is not None and not replace:
            raise VaultError(409, "vault_key_exists",
                             "wa-vault already holds the release-signing key; rotate it only if you mean to "
                             "sign releases with a new key (POST /api/release-signing/key {\"replace\": true})")
        seed = os.urandom(32)
        public = ed25519_public(seed).hex()
        write_release_seed(seed)
        store[RELEASE_KEY] = {"created_at": now_ms(), "public_key": public,
            "key_id": release_key_id(public), "generation": str(uuid.uuid4()),
            # False until the one backup is produced: this flag IS the one-shot budget.
            "backup_taken": False, "signatures": 0}
    update_store(put)
    status = release_status(read_store())
    log("release-signing key generated: key=%s (public key only; no value logged)" % status["key_id"])
    return status


def release_backup_file(path):
    """Write the seed to an operator-named path: 0600, never overwritten, never printed."""
    if not isinstance(path, str) or not path.strip() or any(ord(c) < 32 for c in path):
        raise VaultError(400, "backup_path_invalid", "name the file to write the backup to")
    path = path.strip()
    if not os.path.isabs(path):
        raise VaultError(400, "backup_path_invalid",
                         "the backup path must be absolute - a path inside a volume the vault can write")
    if os.path.isdir(path):
        raise VaultError(400, "backup_path_invalid", "the backup path is a directory; name a file")
    directory = os.path.dirname(path)
    if not os.path.isdir(directory):
        raise VaultError(400, "backup_path_missing", "the backup file's directory does not exist here: " + directory)
    try:
        # O_EXCL is the no-overwrite rule: an existing file is refused, not truncated, so a second
        # export can never land on top of the first copy the operator already wrote down.
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        raise VaultError(409, "vault_backup_exists", "refusing to overwrite an existing file: " + path)
    except OSError as error:
        raise VaultError(409, "vault_backup_unwritable",
                         "the backup file could not be created (%s): %s" % (type(error).__name__, path))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="ascii") as handle:
            handle.write(read_release_seed().hex() + "\n")
            handle.flush()
            os.fsync(handle.fileno())
    except OSError as error:
        raise VaultError(409, "vault_backup_unwritable",
                         "the backup file could not be written (%s): %s" % (type(error).__name__, path))
    return path


def release_backup(path=None):
    """The ONE offline backup: at creation time, once, then never again.

    Two shapes, one budget. With `path`, the seed is written straight to the file the operator names
    (mode 0600, never overwritten, never printed) - the copy that goes to a USB stick. Without it, the
    seed is answered to the operator's page so it can be written down. Either way this marks the backup
    as taken in the same locked write, and every later call is refused: after this, no route in this
    file returns the seed. Named risk: with the admin token, this route writes one file at a path of the
    operator's choosing. It refuses to overwrite, it refuses a relative path, and it exists once per key.
    """
    if _owner:
        raise VaultError(409, "vault_sign_only", "sealed release keys are sign-only")
    if read_release_seed() is None:
        raise VaultError(404, "vault_key_absent", "wa-vault holds no release-signing key - create it first")
    written = None

    def take(store):
        nonlocal written
        item = release_entry(store)
        if item.get("backup_taken"):
            raise VaultError(409, "vault_backup_taken",
                             "the one offline backup of the release-signing key was already taken; no route "
                             "returns the seed again (rotate the key if the backup was lost)")
        if path is not None:
            written = release_backup_file(path)
        item["backup_taken"] = True
        item["backup_taken_at"] = now_ms()
        store[RELEASE_KEY] = item
    update_store(take)
    status = release_status(read_store())
    log("release-signing key backed up once (%s): key=%s" % ("file" if written else "page", status["key_id"]))
    answer = {"key_id": status["key_id"], "public_key": status["public_key"], "backup_taken": True}
    if written is not None:
        answer["path"] = written
    else:
        # The single exception in this file, and it is spent: `backup_taken` is already written.
        answer["seed_hex"] = read_release_seed().hex()
    return answer


def release_sign(payload):
    """Sign a manifest's sha256 (or its bytes). Answers the signature and the key id - nothing else."""
    seed = None if _owner else read_release_seed()
    if not (_owner or seed):
        raise VaultError(404, "vault_key_absent", "wa-vault holds no release-signing key - create it on the vault page")
    if "sha256" in payload:
        digest_hex = payload.get("sha256")
        if not isinstance(digest_hex, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", digest_hex.strip()):
            raise VaultError(400, "bad_sha256", "sha256 must be the 64-character hex digest of the manifest")
        digest = bytes.fromhex(digest_hex.strip())
    elif "bytes" in payload:
        try:
            raw = base64.b64decode(payload.get("bytes") or "", validate=True)
        except (ValueError, binascii.Error):
            raise VaultError(400, "bad_bytes", "bytes must be the manifest, base64-encoded")
        if len(raw) > MAX_BODY:
            raise VaultError(413, "vault_body_too_large", "manifest over %d bytes" % MAX_BODY)
        if not raw:
            raise VaultError(400, "bad_bytes", "there is nothing to sign")
        digest = hashlib.sha256(raw).digest()
    else:
        raise VaultError(400, "bad_request", "send the manifest bytes (\"bytes\", base64) or their sha256")
    # What is signed is the DIGEST, on both paths: a node recomputes sha256(SHA256SUMS) and verifies this
    # signature over those 32 bytes, so the vault never has to agree with a node about a file's framing.
    signature = (bytes.fromhex(_owner.call('sign', digest=digest.hex())['result'])
                 if _owner else ed25519_sign(seed, digest))

    def count(store):
        item = release_entry(store)
        item["signatures"] = int(item.get("signatures") or 0) + 1
        store[RELEASE_KEY] = item
    update_store(count)
    status = release_status(read_store())
    # One line per signature: the key id and what was signed. The key itself is never logged.
    log("release-signing signature: key=%s sha256=%s" % (status["key_id"], digest.hex()))
    return {"key_id": status["key_id"], "alg": "ed25519", "sha256": digest.hex(), "signature": signature.hex()}


# --- upstream ------------------------------------------------------------------------------------

def trust_anchors():
    """The CA bundle this machine named, or a named refusal.

    Python's HTTPSConnection uses OpenSSL's default verify paths, which do honour SSL_CERT_FILE and
    SSL_CERT_DIR - and OpenSSL silently SKIPS a file it cannot read. The handshake then fails as
    "certificate verify failed", which reads like a bad upstream instead of the misconfiguration it
    is. Measured 20/11: a vault in a sandbox whose SSL_CERT_FILE named a path that no longer existed
    answered vault_upstream_unreachable for every call, and nothing said why. So the two variables are
    checked here, once per https request, and the answer is the same shape as every other refusal in
    this file.
    """
    file = os.environ.get("SSL_CERT_FILE", "")
    if file:
        try:
            with open(file, "rb") as handle:
                data = handle.read()
        except OSError as error:
            raise VaultError(502, "vault_ca_unreadable",
                             "SSL_CERT_FILE %s cannot be read (%s); no https upstream can be verified"
                             % (file, error.strerror or type(error).__name__))
        if b"-----BEGIN CERTIFICATE-----" not in data:
            raise VaultError(502, "vault_ca_without_certificate",
                             "SSL_CERT_FILE %s carries no PEM certificate" % file)
    dirs = os.environ.get("SSL_CERT_DIR", "")
    if dirs:
        for directory in dirs.split(":"):
            if not directory:
                continue
            try:
                os.listdir(directory)
            except OSError as error:
                raise VaultError(502, "vault_ca_unreadable",
                                 "SSL_CERT_DIR %s cannot be listed (%s)"
                                 % (directory, error.strerror or type(error).__name__))


def http_request(method, url, headers=None, body=None, timeout=30):
    """One upstream request, no redirects followed. Returns (status, body_bytes)."""
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme == "https":
        trust_anchors()
    connection_class = http.client.HTTPSConnection if parsed.scheme == "https" else http.client.HTTPConnection
    connection = connection_class(parsed.netloc, timeout=timeout)
    path = parsed.path + (("?" + parsed.query) if parsed.query else "")
    try:
        connection.request(method, path, body=body, headers=headers or {})
        response = connection.getresponse()
        return response.status, response.read()
    finally:
        connection.close()


MAX_BODY = 8 * 1024 * 1024
# A MODEL REQUEST IS BIGGER THAN A MANIFEST (15/12): a long thread with seven pasted screenshots was ~8.5 MB as JSON
# (images go as base64) and every turn was refused here at 8 MiB. Anthropic's own request limit is 32 MB, so the proxy
# routes take up to that; everything else (login, admin, MCP) keeps MAX_BODY.
MAX_PROXY_BODY = 32 * 1024 * 1024
# How much of a refused body is read and thrown away so the client SEES the refusal (see read_body).
DRAIN_LIMIT = 64 * 1024 * 1024


class VaultError(Exception):
    def __init__(self, status, code, message):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


def trim_key(key):
    """The key as a header may carry it. A pasted or piped value ends in a newline nearly always, and a
    header value cannot hold one: ASCII whitespace at BOTH ends is removed here, once, at the only door a
    key enters this process. Whitespace INSIDE a key is refused by `valid_key`, by name - a key with a
    space in the middle is not a key that lost its newline, it is the wrong value."""
    return key.strip(" \t\r\n\v\f") if isinstance(key, str) else key


def set_provider_key(provider, key, first_only=False, expected=None, operation=None, door=False):
    """Store `key` in <provider>.key. `door` is the node-side `/login` (a person pasting in `wa chat`): it
    may replace a key and turns the provider on; the admin API keeps its generation check."""
    if provider not in KEY_PROVIDERS:
        raise VaultError(404, "vault_no_route", "no key file for " + str(provider))
    key = trim_key(key)
    if not valid_key(key):
        raise VaultError(400, "bad_key", "paste the key on its own, one line")

    def put(store):
        previous = entry(store, provider)
        if first_only and configured(store, provider):
            raise VaultError(409, "vault_key_exists", "wa-vault already holds a " + provider + " key - replace it on the vault page")
        generation = previous.get("generation", "legacy" if configured(store, provider) else "absent")
        if not first_only and not door:
            try:
                valid_operation = isinstance(operation, str) and str(uuid.UUID(operation)) == operation and uuid.UUID(operation).version == 4
            except (ValueError, AttributeError):
                valid_operation = False
            if not valid_operation:
                raise VaultError(400, "bad_operation", "a canonical opaque UUIDv4 operation id is required")
            if expected != generation:
                raise VaultError(409, "vault_stale_generation", "credential changed; reconcile status before a new explicit save")
        write_key(provider, key, store)
        store[provider] = {"set_at": now_ms(),
            "enabled": True if door else previous.get("enabled", True), "generation": str(uuid.uuid4()),
            "operation": operation or str(uuid.uuid4())}
    update_store(put)
    log(provider + " credential stored" + (" (from wa chat)" if door else ""))


def set_opencode_key(key, first_only=False, expected=None, operation=None, door=False):
    """opencode-go's key, through the one writer every key provider shares."""
    return set_provider_key("opencode-go", key, first_only=first_only, expected=expected,
                            operation=operation, door=door)


# --- mcp entries: a connector's token, used here and never read back ------------------------------
#
# A remote MCP connector (C2 of mission mcp-creation-is-boring) needs a header on every request: usually
# "Authorization: Bearer <token>". The node must not hold that token, so it is an ENTRY here, and the node's
# client talks to `/mcp/<name>/...` with the placeholder; this process drops every inbound credential header and
# sets the entry's own. What is stored, and where:
#
#   * the BARE token, in `keys/mcp-<name>.key` (0600, temp+rename, the write_key pattern);
#   * in vault.json (`_mcp`), only what may be said: the upstream (origin+path), the header, the prefix,
#     set_at and a generation that grows by one on every store.
#
# THE UPSTREAM IS BOUND AT STORE TIME, by the person who types the token, and it is the only place the token
# is ever sent. A request that changes the upstream must carry a new value in the same body - so the agent's
# shell, which can reach this door, can place a token of its own (substitution: the generation shows it), but
# can never move a stored one to another host. Plain http is accepted only for a loopback upstream (tests).
MCP_PLACEHOLDER = "wa-vault-brokered"   # what the node sends instead of a value; never forwarded
MCP_STORE = "_mcp"
MCP_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")
MCP_HEADER = re.compile(r"^[A-Za-z0-9-]{1,64}$")
# Headers an entry may not be bound to: framing, routing and identity (DROP_REQUEST, minus the three that ARE
# credentials), and the ones an MCP client itself must send.
MCP_HEADER_REFUSED = (DROP_REQUEST - {"authorization", "x-api-key", "cookie"}) | {
    "content-type", "accept", "mcp-session-id", "mcp-protocol-version", "last-event-id"}
MCP_LOOPBACK = ("127.0.0.1", "localhost", "::1")
MCP_REDACTED = b"[wa-vault: redacted]"


def mcp_name(name):
    if not isinstance(name, str) or not MCP_NAME.match(name):
        raise VaultError(400, "bad_name", "an mcp entry name is 1-64 of A-Z a-z 0-9 _ . - (starting with a letter or digit)")
    return name


def mcp_key_path(name, generation):
    # One file per generation: a replace writes the NEW file, commits the store naming it, then deletes the old
    # one, so the store is the commit point and a failed store write leaves the old token serving.
    if not isinstance(generation, int) or isinstance(generation, bool) or generation < 1:
        raise VaultError(500, "vault_store_corrupt", "mcp entry " + mcp_name(name) + " has no generation")
    return os.path.join(KEYS_DIR, "mcp-%s.%d.key" % (mcp_name(name), generation))


def mcp_key_files(name):
    """Every key file of an entry, whatever its generation (for the admin delete)."""
    pattern = re.compile(r"^mcp-" + re.escape(mcp_name(name)) + r"\.[0-9]+\.key$")
    try:
        return [os.path.join(KEYS_DIR, entry) for entry in os.listdir(KEYS_DIR) if pattern.match(entry)]
    except FileNotFoundError:
        return []


def mcp_entries(store):
    value = store.get(MCP_STORE)
    return value if isinstance(value, dict) else {}


def mcp_read_value(name, generation, store=None):
    """The token of the store's generation, for the one header that carries it upstream. Never logged, never returned."""
    if _owner:
        return store.use(os.path.basename(mcp_key_path(name, generation)))
    try:
        with open(mcp_key_path(name, generation), "r", encoding="utf-8") as handle:
            value = handle.read().strip()
        return value or None
    except FileNotFoundError:
        return None


def mcp_upstream(text):
    """The upstream as stored: scheme://host[:port]/path, no credentials, query, fragment or dot segments."""
    if not isinstance(text, str) or not text or len(text) > 2048 or any(ord(c) <= 0x20 or ord(c) >= 0x7f for c in text):
        raise VaultError(400, "bad_upstream", "the upstream is one absolute https URL")
    parsed = urllib.parse.urlsplit(text)
    try:
        parsed.port
    except ValueError:
        raise VaultError(400, "bad_upstream", "the upstream's port is not a port")
    path = parsed.path
    if (parsed.scheme not in ("http", "https") or not parsed.hostname or parsed.username is not None
            or parsed.password is not None or parsed.query or parsed.fragment or "%" in path or "\\" in path
            or "//" in path or any(segment in ("..", ".") for segment in path.split("/"))):
        raise VaultError(400, "bad_upstream", "the upstream is scheme://host[:port]/path - no user, query, fragment or dot segment")
    if parsed.scheme == "http" and parsed.hostname not in MCP_LOOPBACK:
        raise VaultError(400, "bad_upstream", "a token is sent only over https (plain http only to loopback)")
    return parsed.scheme + "://" + parsed.netloc + path.rstrip("/")


def mcp_status(store):
    """What may be said about each entry: its name, upstream host, set_at and generation. Never a value."""
    out = {}
    for name, item in sorted(mcp_entries(store).items()):
        if not isinstance(item, dict):
            continue
        out[name] = {"upstream_host": urllib.parse.urlsplit(item.get("upstream") or "").netloc,
                     "set_at": item.get("set_at"), "generation": item.get("generation")}
    return out


def mcp_store(name, payload):
    """POST /login/mcp/<name>: store or replace an entry. Answers its status, never the value."""
    name = mcp_name(name)
    if not isinstance(payload, dict):
        raise VaultError(400, "bad_json", "the body must be a JSON object")
    value = payload.get("value")
    upstream = mcp_upstream(payload.get("upstream"))
    header = payload.get("header", "Authorization")
    if not isinstance(header, str) or not MCP_HEADER.match(header) or header.lower() in MCP_HEADER_REFUSED:
        raise VaultError(400, "bad_header", "the header is one credential header name, such as Authorization")
    prefix = payload.get("prefix")
    if prefix is None:
        prefix = "Bearer " if header.lower() == "authorization" else ""
    if not isinstance(prefix, str) or len(prefix) > 64 or any(ord(c) < 0x20 or ord(c) >= 0x7f for c in prefix):
        raise VaultError(400, "bad_prefix", "the prefix is printable ASCII, at most 64 characters")

    with _store_lock:
        store = read_store()
        entries = mcp_entries(store)
        previous = entries.get(name) if isinstance(entries.get(name), dict) else {}
        token = trim_key(value) if isinstance(value, str) else None
        if not token:
            if previous and previous.get("upstream") != upstream:
                raise VaultError(409, "vault_rebind_needs_value",
                                 "the entry is bound to its upstream; a new upstream needs a new token in the same request")
            raise VaultError(400, "bad_value", "the token is required")
        # A pasted "Bearer xyz" for a "Bearer " prefix is the same token: the prefix is never doubled.
        if prefix and token.lower().startswith(prefix.lower()):
            token = trim_key(token[len(prefix):])
        if not token or len(token) > 8192 or any(ord(c) <= 0x20 or ord(c) >= 0x7f for c in token):
            raise VaultError(400, "bad_value", "paste the token on its own, one line, no spaces")
        old = previous.get("generation") if isinstance(previous.get("generation"), int) else 0
        fresh = mcp_key_path(name, old + 1)
        # 1. the new generation's file; 2. the store naming it (THE COMMIT); 3. the old file, only after it.
        try:
            if _owner:
                store.changes[os.path.basename(fresh)] = token
                if old:
                    store.changes[os.path.basename(mcp_key_path(name, old))] = None
            else:
                write_key_file(fresh, token)
        except OSError as error:
            raise VaultError(500, "vault_store_failed", "the key file could not be written (%s); nothing changed" % type(error).__name__)
        entries[name] = {"upstream": upstream, "header": header, "prefix": prefix,
                         "set_at": now_ms(), "generation": old + 1}
        store[MCP_STORE] = entries
        try:
            write_store(store)
        except OSError as error:
            try:
                os.unlink(fresh)
            except OSError:
                pass
            raise VaultError(500, "vault_store_failed",
                             "the store could not be written (%s); the previous token still serves" % type(error).__name__)
        if old and not _owner:
            try:
                os.unlink(mcp_key_path(name, old))
            except OSError:
                pass  # a leftover old file is never read: the store names the generation that is
    log("mcp " + name + " stored")
    return mcp_status(store)[name]


def mcp_delete(name, expected):
    """The admin page's delete: the entry and every key file it has, under the store lock."""
    name = mcp_name(name)
    with _store_lock:
        store = read_store()
        entries = mcp_entries(store)
        item = entries.get(name)
        if not isinstance(item, dict):
            raise VaultError(404, "not_found", "no mcp entry " + name)
        if expected != item.get("generation"):
            raise VaultError(409, "vault_stale_generation", "the entry changed; read status")
        del entries[name]
        store[MCP_STORE] = entries
        if _owner:
            store.changes[os.path.basename(mcp_key_path(name, expected))] = None
        write_store(store)
        if not _owner:
            for path in mcp_key_files(name):
                os.unlink(path)
    log("mcp " + name + " removed")


def mcp_route(path):
    """(name, rest) for /mcp/<name>[/<path>][?query], or None. Same path rules as `route`."""
    parsed = urllib.parse.urlsplit(path)
    if "%" in parsed.path or "\\" in parsed.path or "//" in parsed.path:
        return None
    if any(segment in ("..", ".") for segment in parsed.path.split("/")):
        return None
    if not parsed.path.startswith("/mcp/"):
        return None
    name, slash, rest = parsed.path[len("/mcp/"):].partition("/")
    if not MCP_NAME.match(name):
        return None
    return name, slash + rest + (("?" + parsed.query) if parsed.query else "")


class Redactor:
    """Removes the value from a byte stream that is relayed as it arrives (SSE): an upstream that echoes the
    header it got - an error page, a debug route - must not carry the token back to the node, and so into a
    model's context. Only the longest tail that could START the value is held back, so an event ending in a
    newline is never delayed."""

    def __init__(self, value):
        self.value = value
        self.carry = b""

    def feed(self, chunk):
        data = (self.carry + chunk).replace(self.value, MCP_REDACTED)
        hold = 0
        index = data.find(self.value[:1], max(0, len(data) - len(self.value) + 1))
        while index != -1:
            if self.value.startswith(data[index:]):
                hold = len(data) - index
                break
            index = data.find(self.value[:1], index + 1)
        self.carry = data[len(data) - hold:] if hold else b""
        return data[:len(data) - hold] if hold else data

    def flush(self):
        out, self.carry = self.carry, b""
        return out


# --- Anthropic subscription accounts --------------------------------------------------------------
#
# One file per signed-in account, `keys/anthropic-<account>.json` ({access, refresh, expires}), mode 600,
# never returned. vault.json keeps what may be said: the accounts, which one is active, when each was
# signed in, and whether its last use was refused. Several accounts can be signed in; switching the
# active one is a store edit, not a new login.

def anthropic_token_path(account):
    if not isinstance(account, str) or not re.match(r"^[A-Za-z0-9_.-]{1,64}$", account):
        raise VaultError(400, "bad_account", "an account name is letters, digits, '.', '_' or '-'")
    return os.path.join(KEYS_DIR, "anthropic-" + account + ".json")


def anthropic_read_tokens(account, store=None):
    if _owner:
        return store.use(os.path.basename(anthropic_token_path(account)))
    try:
        with open(anthropic_token_path(account), "r", encoding="utf-8") as handle:
            value = json.load(handle)
        return value if isinstance(value, dict) and value.get("access") else None
    except (FileNotFoundError, ValueError):
        return None


def anthropic_write_tokens(account, tokens, store=None):
    if _owner:
        store.changes[os.path.basename(anthropic_token_path(account))] = tokens
        return
    os.makedirs(KEYS_DIR, mode=0o700, exist_ok=True)
    fd, temp = tempfile.mkstemp(prefix=".key-", dir=KEYS_DIR)
    try:
        os.chmod(temp, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump({"access": tokens["access"], "refresh": tokens["refresh"], "expires": tokens["expires"]}, handle)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp, anthropic_token_path(account))
    except BaseException:
        try:
            os.close(fd)
        except OSError:
            pass
        try:
            os.unlink(temp)
        except FileNotFoundError:
            pass
        raise


def anthropic_entry(store):
    value = entry(store, "anthropic")
    if not isinstance(value.get("accounts"), dict):
        value["accounts"] = {}
    return value


def anthropic_status(store):
    def signed_in(name):
        if _owner:
            return os.path.basename(anthropic_token_path(name)) in store.present
        return anthropic_read_tokens(name, store) is not None

    item = anthropic_entry(store)
    accounts = []
    for name in sorted(item["accounts"]):
        meta = item["accounts"][name] if isinstance(item["accounts"][name], dict) else {}
        accounts.append({"account": name, "label": meta.get("label") or name, "set_at": meta.get("set_at"),
                         "signed_in": signed_in(name),
                         "refused": meta.get("refused"), "generation": meta.get("generation")})
    active = item.get("active") if item.get("active") in item["accounts"] else None
    active_meta = item["accounts"].get(active) or {}
    return {"configured": active is not None and signed_in(active),
            "enabled": item.get("enabled", True) is not False,
            "active": active, "accounts": accounts, "refused": active_meta.get("refused"),
            "last_error": active_meta.get("refused"), "set_at": active_meta.get("set_at"),
            "generation": active_meta.get("generation", "absent")}


def anthropic_pkce():
    # pi packages/ai/src/auth/oauth/pkce.ts:21-33: 32 random bytes, base64url without padding, and
    # the S256 challenge of that verifier.
    verifier = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip("=")
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
    return verifier, challenge


def anthropic_login_start():
    """The authorize URL for one sign-in (pi oauth/anthropic.ts:200-216). The verifier stays here."""
    verifier, challenge = anthropic_pkce()
    # pi sends the verifier as `state` too (:210), and the pasted `code#state` carries it back.
    params = {"code": "true", "client_id": ANTHROPIC_CLIENT_ID, "response_type": "code",
              "redirect_uri": ANTHROPIC_REDIRECT_URI, "scope": ANTHROPIC_SCOPES,
              "code_challenge": challenge, "code_challenge_method": "S256", "state": verifier}
    with _anthropic_lock:
        now = now_ms()
        for key in [key for key, value in _anthropic_pending.items() if now - value["at"] > ANTHROPIC_PENDING_MS]:
            _anthropic_pending.pop(key, None)
        _anthropic_pending[verifier] = {"verifier": verifier, "at": now}
    return ANTHROPIC_AUTHORIZE_URL + "?" + urllib.parse.urlencode(params, quote_via=urllib.parse.quote)


def anthropic_parse_code(text):
    """pi oauth/anthropic.ts:29-57: a redirect URL, `code#state`, a query string, or the bare code."""
    value = (text or "").strip() if isinstance(text, str) else ""
    if not value:
        return None, None
    parsed = urllib.parse.urlsplit(value)
    if parsed.scheme and parsed.netloc:
        query = urllib.parse.parse_qs(parsed.query)
        return (query.get("code") or [None])[0], (query.get("state") or [None])[0]
    if "#" in value:
        code, state = value.split("#", 1)
        return code or None, state or None
    if "code=" in value:
        query = urllib.parse.parse_qs(value)
        return (query.get("code") or [None])[0], (query.get("state") or [None])[0]
    return value, None


def anthropic_token_call(payload):
    """One POST to the token endpoint (pi :76-94). (tokens, None) or (None, (status, code))."""
    try:
        status, body = http_request("POST", ANTHROPIC_TOKEN_URL, {
            "Content-Type": "application/json", "Accept": "application/json"}, json.dumps(payload).encode())
    except OSError as error:
        return None, (502, "unreachable: " + type(error).__name__)
    if status != 200:
        # The body can quote the grant back; only a short error word is kept, never the body.
        code = "HTTP %d" % status
        try:
            word = json.loads(body).get("error")
            if isinstance(word, str) and re.match(r"^[a-z_]{1,64}$", word):
                code += " " + word
        except (ValueError, AttributeError):
            pass
        return None, (status, code)
    try:
        data = json.loads(body)
        tokens = {"access": data["access_token"], "refresh": data["refresh_token"],
                  "expires": now_ms() + int(data["expires_in"]) * 1000 - ANTHROPIC_EXPIRY_MARGIN_MS}
    except (ValueError, KeyError, TypeError):
        return None, (502, "the token endpoint answered something that is not a token")
    if not all(isinstance(tokens[k], str) and tokens[k] for k in ("access", "refresh")):
        return None, (502, "the token endpoint answered something that is not a token")
    account = data.get("account") if isinstance(data.get("account"), dict) else {}
    tokens["label"] = account.get("email_address") if isinstance(account.get("email_address"), str) else None
    return tokens, None


def anthropic_login_finish(text, account=None):
    """Exchange a pasted code (pi :218-234, :96-138); store the account and make it the active one."""
    code, state = anthropic_parse_code(text)
    if not code:
        raise VaultError(400, "missing_code", "paste the code Anthropic shows after you sign in")
    with _anthropic_lock:
        pending = _anthropic_pending.get(state) if state else None
        if pending is None and not state and len(_anthropic_pending) == 1:
            pending = next(iter(_anthropic_pending.values()))
    if pending is None:
        raise VaultError(409, "login_expired", "this code is not from the current sign-in - start /login again")
    tokens, failure = anthropic_token_call({"grant_type": "authorization_code", "client_id": ANTHROPIC_CLIENT_ID,
        "code": code, "state": state or pending["verifier"], "redirect_uri": ANTHROPIC_REDIRECT_URI,
        "code_verifier": pending["verifier"]})
    if failure:
        raise VaultError(401 if failure[0] in (400, 401, 403) else 502, "login_refused",
                         "Anthropic did not accept the code (" + failure[1] + ") - start /login again")
    with _anthropic_lock:
        _anthropic_pending.pop(pending["verifier"], None)

    def put(store):
        item = anthropic_entry(store)
        name = account
        if not name:
            # Signing in to an account that is already here replaces its tokens instead of adding a twin.
            for existing, meta in item["accounts"].items():
                if tokens["label"] and isinstance(meta, dict) and meta.get("label") == tokens["label"]:
                    name = existing
            n = 1
            while not name:
                if "account-%d" % n not in item["accounts"]:
                    name = "account-%d" % n
                n += 1
        anthropic_token_path(name)
        anthropic_write_tokens(name, tokens, store)
        item["accounts"][name] = {"label": tokens["label"] or name, "set_at": now_ms(),
                                  "generation": str(uuid.uuid4()), "refused": None}
        item["active"] = name
        store["anthropic"] = item
    update_store(put)
    log("anthropic account signed in (from wa chat)")


def anthropic_use(account):
    def put(store):
        item = anthropic_entry(store)
        if account not in item["accounts"]:
            raise VaultError(404, "unknown_account", "no signed-in Anthropic account is called " + str(account))
        item["active"] = account
        store["anthropic"] = item
    update_store(put)
    log("anthropic active account switched")


def anthropic_mark(account, refused):
    def put(store):
        item = anthropic_entry(store)
        if isinstance(item["accounts"].get(account), dict):
            item["accounts"][account]["refused"] = refused
            store["anthropic"] = item
    update_store(put)


def anthropic_credential(store):
    """The active account's access token, refreshed first when it has expired (pi :240-276)."""
    item = anthropic_entry(store)
    account = item.get("active")
    if account not in item["accounts"]:
        raise VaultError(401, "vault_credential_absent", "no Anthropic account is signed in - use /login")
    if item.get("enabled", True) is False:
        raise VaultError(403, "vault_provider_disabled", "anthropic is disabled on the vault page")
    with _anthropic_lock:
        tokens = anthropic_read_tokens(account, store)
        if tokens is None:
            raise VaultError(401, "vault_credential_absent", "no Anthropic account is signed in - use /login")
        if now_ms() < int(tokens.get("expires") or 0):
            return account, tokens["access"]
        fresh, failure = anthropic_token_call({"grant_type": "refresh_token", "client_id": ANTHROPIC_CLIENT_ID,
                                               "refresh_token": tokens["refresh"]})
        if failure is None:
            anthropic_write_tokens(account, fresh, store)
            if _owner:
                write_store(store)
    if failure:
        if failure[0] in (400, 401, 403):
            anthropic_mark(account, "refresh refused (" + failure[1] + ")")
            raise VaultError(401, "vault_credential_refused",
                             "the Anthropic sign-in expired and could not be renewed - sign in again with /login")
        raise VaultError(502, "vault_upstream_unreachable", "the Anthropic token refresh failed (" + failure[1] + ")")
    log("anthropic access token refreshed")
    if (item["accounts"][account] or {}).get("refused"):
        anthropic_mark(account, None)
    return account, fresh["access"]


# --- the proxy (the node's side) ---------------------------------------------------------------

def route(path):
    """(upstream_url, provider) for a proxy path, or None. The upstream host is never the caller's."""
    parsed = urllib.parse.urlsplit(path)
    query = ("?" + parsed.query) if parsed.query else ""
    # No percent-encoding and no backslash at all: `%2e%2e` is `..` to an upstream that normalises, and
    # a check on the raw text alone let it through with the credential attached. The paths the node
    # uses never need either.
    if "%" in parsed.path or "\\" in parsed.path:
        return None
    if any(segment in ("..", ".") for segment in parsed.path.split("/")) or "//" in parsed.path:
        return None
    if parsed.path.startswith("/opencode-go/v1/"):
        return OPENCODE_BASE + parsed.path[len("/opencode-go/v1"):] + query, "opencode-go"
    if parsed.path.startswith("/anthropic/v1/"):
        return ANTHROPIC_BASE + parsed.path[len("/anthropic"):] + query, "anthropic"
    # THE PAID ROUTE (mission anthropic-api-is-a-provider): the same upstream as the subscription, a
    # different credential - a key in x-api-key - and therefore a different path, so the two can never be
    # confused for one another by a client that pastes the wrong base URL.
    if parsed.path.startswith("/anthropic-api/v1/"):
        return ANTHROPIC_BASE + parsed.path[len("/anthropic-api"):] + query, "anthropic-api"
    return None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "wa-vault"
    sys_version = ""

    def log_message(self, fmt, *args):
        # The default logger prints the request line, which for this server carries no secret, but
        # the query string is the caller's and is not ours to keep.
        log("%s %s %s" % (self.server.name, self.command, self.path.split("?")[0]))

    def send_json(self, status, value, extra=None):
        if isinstance(value, dict) and 'providers' in value:
            value = dict(value, vault_id=read_store().get('_vault_id'))
        body = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for name, header in (extra or {}).items():
            self.send_header(name, header)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def drain(self, length):
        left = min(length, DRAIN_LIMIT)
        try:
            self.connection.settimeout(2)
            while left > 0:
                chunk = self.rfile.read(min(left, 1 << 20))
                if not chunk:
                    break
                left -= len(chunk)
        except OSError:
            pass

    def send_error_json(self, status, code, message):
        # The shape an OpenAI-compatible client already reads, so the node surfaces the sentence.
        self.send_json(status, {"error": {"code": code, "message": message, "type": "wa_vault"}})

    def read_body(self, limit=None):
        # Bounded: the vault has 128 MiB and the agent can send it anything.
        limit = MAX_BODY if limit is None else limit
        self.connection.settimeout(30)
        if self.headers.get("Transfer-Encoding"):
            self.close_connection = True
            raise VaultError(400, "vault_bad_framing", "use a bounded Content-Length body, not transfer encoding")
        lengths = self.headers.get_all("Content-Length") or ["0"]
        try:
            if len(lengths) != 1 or not lengths[0].isdigit():
                raise ValueError()
            length = int(lengths[0])
        except ValueError:
            self.close_connection = True
            raise VaultError(400, "vault_bad_framing", "invalid Content-Length")
        if length > limit:
            self.close_connection = True
            # READ IT, THEN REFUSE (15/12): closing with the body unread made the client's own write fail with
            # "Broken pipe" before it could read this 413, and wa took that for a lost network and retried the same
            # request every ~30 s, forever (session 3378fedb, 36 attempts). The body is read in chunks and thrown
            # away - never kept, never forwarded - up to DRAIN_LIMIT, with a short wait per chunk, so the refusal
            # is what the client reads.
            self.drain(length)
            raise VaultError(413, "vault_body_too_large", "request body of %d bytes is over the %d byte limit" % (length, limit))
        body = self.rfile.read(length) if length else b""
        if len(body) != length:
            self.close_connection = True
            raise VaultError(400, "vault_bad_framing", "incomplete body")
        return body


class ProxyHandler(Handler):
    def do_GET(self):
        if self.foreign_host() or self.browser_request():
            return
        if self.path == "/status":
            store = read_store()
            return self.send_json(200, {"providers": public_status(store), "mcp": mcp_status(store)})
        self.proxy()

    def do_POST(self):
        if self.foreign_host() or self.browser_request():
            return
        if self.path.startswith("/login/"):
            return self.login()
        self.proxy()

    def do_DELETE(self):
        if self.foreign_host() or self.browser_request():
            return
        if self.path.startswith("/mcp/"):
            return self.mcp_proxy()  # an MCP client closes its session with DELETE
        self.read_body()
        self.send_error_json(404, "vault_no_route", "wa-vault has no route for " + self.path.split("?")[0])

    def foreign_host(self):
        """THE WHOLE PROXY LISTENER answers only to its own Host. DNS rebinding shows in Host: a page whose name
        now resolves to 127.0.0.1 sends ITS name, and could then have the vault USE a credential on a route or
        write a /login door and read the answer. So every request, on every route, carries one Host that is
        this loopback listener's (or one named in WA_VAULT_PROXY_HOSTS); any other is refused before its body
        is read. Answers True when it refused."""
        hosts = self.headers.get_all("Host") or []
        port = self.server.server_address[1]  # the port this listener is bound to (PROXY_PORT when served by main)
        allowed = {"%s:%d" % (host, port) for host in ("127.0.0.1", "localhost", "[::1]")} | PROXY_HOSTS
        if len(hosts) == 1 and hosts[0].strip().lower() in allowed:
            return False
        self.close_connection = True  # refused bodies are never read, forwarded or retained
        self.send_error_json(403, "vault_door_host", "wa-vault's proxy answers only to its own listener's Host")
        return True

    def browser_request(self):
        """foreign_host's sibling: NO REAL CLIENT OF THE PROXY IS A BROWSER (wa's host.http, node fetch for the
        mcp route: neither sends Origin or Sec-Fetch-Site), and a page needs no preflight to make the vault
        spend a credential on a request the page wrote (a text/plain POST to a route). So any request carrying
        Origin or Sec-Fetch-Site is refused on every route of this listener, before its body is read.
        Answers True when it refused."""
        if self.headers.get("Origin") is None and self.headers.get("Sec-Fetch-Site") is None:
            return False
        self.close_connection = True  # refused bodies are never read, forwarded or retained
        self.send_error_json(403, "vault_door_browser", "wa-vault's proxy is not reachable from a browser")
        return True

    def door_check(self):
        """EVERY /login DOOR TAKES JSON ONLY. A web page can POST to loopback with no preflight when the body is
        text/plain; requiring application/json forces a preflight the vault never answers. So, before a door
        reads its body, JSON by its media type (415). The Host (foreign_host) and the browser headers
        (browser_request) were refused for the whole listener before this. The CLI (lua/core/vault.lua over
        host.http) sends application/json and neither browser header."""
        media = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        if media != "application/json":
            self.close_connection = True
            raise VaultError(415, "vault_door_json_only", "a /login door takes Content-Type: application/json only")

    def login(self):
        """The CLI's door: store a key. Never answers with a value."""
        try:
            self.door_check()  # one rule, before every door below
            body = self.read_body()
            if self.path.startswith("/login/mcp/"):
                try:
                    payload = json.loads(body) if body else {}
                except ValueError:
                    raise VaultError(400, "bad_json", "the body is not JSON")
                # Same door and same named risk as opencode-go's /login: the agent can reach it and place or
                # replace a token, never read one or move a stored one to another upstream (mcp_store).
                name = self.path[len("/login/mcp/"):]
                return self.send_json(200, {"mcp": {name: mcp_store(name, payload)}})
            if self.path == "/login/opencode-go":
                try:
                    payload = json.loads(body) if body else {}
                except ValueError:
                    raise VaultError(400, "bad_json", "the body is not JSON")
                # `/login` in `wa chat` pastes here, and may replace the key: placing a key and turning the
                # provider on is the whole of that flow. Named risk: this door is reachable by the agent
                # too, so an injected agent could swap in a key of its own; it still can never read one.
                # Check and mutation share _store_lock.
                set_opencode_key(payload.get("key") if isinstance(payload, dict) else None, door=True)
                return self.send_json(200, {"providers": public_status(read_store())})
            if self.path == "/login/anthropic-api":
                try:
                    payload = json.loads(body) if body else {}
                except ValueError:
                    raise VaultError(400, "bad_json", "the body is not JSON")
                # The same door, the same named risk, and the same promise as opencode-go's: a person pasting
                # in `wa chat` may place or replace the key and turn the provider on, the key is trimmed once
                # on the way in (a pasted value ends in a newline nearly always and a header cannot carry
                # one), and no answer here ever carries a value.
                set_provider_key("anthropic-api", payload.get("key") if isinstance(payload, dict) else None, door=True)
                return self.send_json(200, {"providers": public_status(read_store())})
            if self.path in ("/login/anthropic/start", "/login/anthropic/finish", "/login/anthropic/use"):
                try:
                    payload = json.loads(body) if body else {}
                except ValueError:
                    raise VaultError(400, "bad_json", "the body is not JSON")
                payload = payload if isinstance(payload, dict) else {}
                # Same door and same named risk as opencode-go: the agent can reach it and place or switch a
                # credential; no answer here ever carries a token.
                if self.path == "/login/anthropic/start":
                    return self.send_json(200, {"url": anthropic_login_start(),
                                                "providers": public_status(read_store())})
                if self.path == "/login/anthropic/finish":
                    anthropic_login_finish(payload.get("code"), payload.get("account"))
                else:
                    anthropic_use(payload.get("account"))
                return self.send_json(200, {"providers": public_status(read_store())})
        except VaultError as error:
            return self.send_error_json(error.status, error.code, error.message)
        self.send_error_json(404, "vault_no_route", "wa-vault has no route for " + self.path.split("?")[0])

    def proxy(self):
        if self.path.startswith("/mcp/"):
            return self.mcp_proxy()
        target = route(self.path)
        if not target:
            self.close_connection = True  # refused bodies are never forwarded or retained
            return self.send_error_json(404, "vault_no_route", "wa-vault has no route for " + self.path.split("?")[0])
        url, provider = target
        try:
            body = self.read_body(MAX_PROXY_BODY)
        except VaultError as error:
            return self.send_error_json(error.status, error.code, error.message)
        headers = {name: value for name, value in self.headers.items() if name.lower() not in DROP_REQUEST}
        try:
            store = read_store()
            expected = self.headers.get("X-Wa-Vault-Generation")
            if expected is not None and public_status(store)[provider]["generation"] != expected:
                raise VaultError(409, "vault_stale_generation", "credential changed since run start; request not sent")
            if _owner:
                body = store.outbound(url, headers, body)
            if provider == "anthropic":
                account, access = anthropic_credential(store)
                headers["Authorization"] = "Bearer " + access
            elif provider == "anthropic-api":
                # A KEY, NOT A SESSION. DROP_REQUEST already removed the node's authorization and x-api-key
                # headers, so nothing the caller sent can travel with this request; the credential is the one
                # this process holds, in the one header Anthropic takes it in (no scheme, no Bearer).
                if not configured(store, provider):
                    raise VaultError(401, "vault_credential_absent",
                                     "wa-vault holds no anthropic-api key - paste it with /login in wa chat")
                if not enabled(store, provider):
                    raise VaultError(403, "vault_provider_disabled", "anthropic-api is disabled on the vault page")
                # A SUBSCRIPTION HEADER ON THIS ROUTE IS A BUG, NOT A TASTE: the betas, the claude-cli user
                # agent and the x-app identity belong to an OAuth session, and an api key that carries them is
                # spending a balance while claiming to be that client. Refused by name, before anything is sent.
                for name in headers:
                    if name.lower() == "anthropic-beta":
                        raise VaultError(400, "vault_subscription_header",
                                         "an API-key route does not carry anthropic-beta; the request was not sent")
                headers["x-api-key"] = read_key(provider, store)
                for name in [name for name in headers if name.lower() == "anthropic-version"]:
                    del headers[name]
                headers["anthropic-version"] = ANTHROPIC_VERSION
            else:
                if not configured(store, provider):
                    raise VaultError(401, "vault_credential_absent",
                                     "wa-vault holds no opencode-go key - paste it on the vault page")
                if not enabled(store, provider):
                    raise VaultError(403, "vault_provider_disabled", "opencode-go is disabled on the vault page")
                headers["Authorization"] = "Bearer " + read_key(provider, store)
        except VaultError as error:
            return self.send_error_json(error.status, error.code, error.message)

        parsed = urllib.parse.urlsplit(url)
        if parsed.scheme == "https":
            try:
                trust_anchors()
            except VaultError as error:
                return self.send_error_json(error.status, error.code, error.message)
        connection_class = http.client.HTTPSConnection if parsed.scheme == "https" else http.client.HTTPConnection
        connection = connection_class(parsed.netloc, timeout=UPSTREAM_TIMEOUT)
        try:
            connection.request(self.command, parsed.path + (("?" + parsed.query) if parsed.query else ""),
                               body=body if body else None, headers=headers)
            response = connection.getresponse()
        except OSError as error:
            connection.close()
            return self.send_error_json(502, "vault_upstream_unreachable",
                                        "wa-vault could not reach the %s upstream (%s)" % (provider, type(error).__name__))
        if provider == "anthropic" and response.status == 401:
            # A token the API refuses shows on its /login row, which offers to sign in again.
            anthropic_mark(account, "refused by the API (HTTP 401)")
        elif provider == "anthropic" and response.status == 200 and (anthropic_entry(store)["accounts"].get(account) or {}).get("refused"):
            anthropic_mark(account, None)
        self.relay(response, connection)

    def relay(self, response, connection, scrub=None):
        """Stream the upstream's answer back. `scrub` (an mcp entry's value) is redacted from it."""
        redactor = Redactor(scrub.encode()) if scrub else None
        try:
            # Streamed back as it arrives (SSE), re-framed as chunked: the upstream's own framing was
            # decoded by http.client, and the body bytes are passed through untouched.
            self.send_response(response.status)
            for name, value in response.getheaders():
                if name.lower() not in DROP_RESPONSE:
                    self.send_header(name, value.replace(scrub, MCP_REDACTED.decode()) if scrub else value)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            while True:
                chunk = response.read1(65536)
                ended = not chunk
                if redactor:
                    chunk = redactor.flush() if ended else redactor.feed(chunk)
                if chunk:  # an empty chunk would end the chunked body early
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                    self.wfile.flush()
                if ended:
                    break
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True  # the node went away (a cancelled run); stop reading upstream
        finally:
            connection.close()

    def mcp_proxy(self):
        """/mcp/<name>/...: the entry's header, set here, toward the upstream bound when it was stored."""
        target = mcp_route(self.path)
        if not target:
            self.close_connection = True  # refused bodies are never forwarded or retained
            return self.send_error_json(404, "vault_no_route", "wa-vault has no route for " + self.path.split("?")[0])
        name, rest = target
        # THE ROUTE IS NOT A BROWSER'S EITHER. The generation is small and public in /status, so a DNS-rebound page
        # could name it, have the vault call the upstream with the user's token, and READ the answer - the user's
        # data. A foreign Host and a request carrying Origin or Sec-Fetch-Site were refused for the whole listener
        # (foreign_host, browser_request). Node's fetch, the real client, sends Sec-Fetch-Mode but neither of those.
        try:
            body = self.read_body()
        except VaultError as error:
            return self.send_error_json(error.status, error.code, error.message)
        # The entry and its value are read under the store lock: a replace that rebinds the upstream writes the
        # key file and then the store under that lock, so a request can never pair a new value with an old host.
        try:
            with _store_lock:
                store = read_store()
                item = mcp_entries(store).get(name)
                value = mcp_read_value(name, item.get("generation"), store) if isinstance(item, dict) else None
        except VaultError as error:
            return self.send_error_json(error.status, error.code, error.message)
        if not value:
            return self.send_error_json(401, "vault_credential_absent",
                                        "wa-vault holds no mcp entry " + name + " - store its token with /mcp login")
        # THE GENERATION IS REQUIRED: the node names the token it was given to use. Anything that reaches the store
        # door may legally rebind an entry (a new token and a new upstream together); a node that did not ask for
        # that generation must not follow it there.
        expected = self.headers.get("X-Wa-Vault-Generation")
        if expected is None:
            return self.send_error_json(428, "vault_generation_required",
                                        "name the entry's generation in X-Wa-Vault-Generation; request not sent")
        if expected != str(item.get("generation")):
            return self.send_error_json(409, "vault_stale_generation", "the token changed since this was planned; request not sent")
        bound = item["header"].lower()
        # The node's credential headers (DROP_REQUEST), its own copy of the bound header, and any header that
        # carries the placeholder are dropped; the one credential on the request is the vault's.
        # X-Wa-Vault-Generation is in DROP_REQUEST too: it is the vault's, never the upstream's.
        headers = {key: text for key, text in self.headers.items()
                   if key.lower() not in DROP_REQUEST and key.lower() != bound and key.lower() != "accept-encoding"
                   and MCP_PLACEHOLDER not in text}
        # Identity only: a compressed echo of the token would pass the Redactor unseen (and an answer that comes
        # back encoded anyway is refused below).
        headers["Accept-Encoding"] = "identity"
        headers[item["header"]] = item.get("prefix", "") + value
        parsed = urllib.parse.urlsplit(item["upstream"] + rest)
        if parsed.scheme == "https":
            try:
                trust_anchors()
            except VaultError as error:
                return self.send_error_json(error.status, error.code, error.message)
        connection_class = http.client.HTTPSConnection if parsed.scheme == "https" else http.client.HTTPConnection
        connection = connection_class(parsed.netloc, timeout=UPSTREAM_TIMEOUT)
        try:
            connection.request(self.command, (parsed.path or "/") + (("?" + parsed.query) if parsed.query else ""),
                               body=body if body else None, headers=headers)
            response = connection.getresponse()
        except (OSError, ValueError, http.client.HTTPException) as error:
            # The type only: an exception's text can quote a header, and that header is the token.
            connection.close()
            return self.send_error_json(502, "vault_upstream_unreachable",
                                        "wa-vault could not reach the upstream of mcp entry %s (%s)" % (name, type(error).__name__))
        if (response.getheader("Content-Encoding") or "identity").strip().lower() != "identity":
            connection.close()
            return self.send_error_json(502, "vault_upstream_encoded",
                                        "the upstream of mcp entry %s answered compressed after identity was asked; not relayed" % name)
        self.relay(response, connection, scrub=value)


# --- the admin side (the operator's page) ------------------------------------------------------

PAGE_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "page")


def embed_parent_origin():
    """One explicit parent, never a wildcard/CORS permission. Invalid configuration disables embedding."""
    value = os.environ.get('WA_VAULT_EMBED_PARENT_ORIGIN', '')
    parsed = urllib.parse.urlsplit(value)
    if (not value or parsed.username or parsed.password or parsed.query or parsed.fragment
            or parsed.path or not parsed.hostname or value.endswith('/')
            or parsed.scheme not in ('http', 'https')
            or (parsed.scheme == 'http' and parsed.hostname not in ('127.0.0.1', 'localhost', '::1'))
            or any(c.isspace() for c in value) or '*' in value):
        return None
    try:
        parsed.port
    except ValueError:
        return None
    return value


def embedded_go(action, payload):
    """Operator-only durable Go operation ledger. Never stores a proposed key before commit.

    Prepared operations fence late sends after close/reload/cancel. A save is not replayable;
    status reconciles its exact historical operation+generation, including after supersession.
    """
    parent = embed_parent_origin()
    if not parent:
        raise VaultError(503, 'vault_embed_unconfigured', 'exact operator parent origin is not configured')
    scope = payload.get('scope')
    operation = payload.get('operation')
    if not isinstance(scope, str) or len(scope) != 64 or any(c not in '0123456789abcdef' for c in scope):
        raise VaultError(400, 'vault_embed_scope', 'public node/account scope required')
    if action != 'state':
        try:
            valid = isinstance(operation, str) and str(uuid.UUID(operation)) == operation and uuid.UUID(operation).version == 4
        except (ValueError, AttributeError):
            valid = False
        if not valid:
            raise VaultError(400, 'bad_operation', 'canonical UUIDv4 operation required')
    with _store_lock:
        store = read_store()
        if payload.get('expected_vault_id') != store.get('_vault_id'):
            raise VaultError(409, 'vault_instance_changed', 'vault identity changed; no write sent')
        operations = store.setdefault('_go_operations', {})
        item = operations.get(operation)
        if item and (item.get('scope') != scope or item.get('parent') != parent):
            raise VaultError(409, 'vault_operation_scope', 'operation belongs to another scope')
        current = public_status(store)['opencode-go']
        if action == 'prepare':
            if not item:
                if any(r.get('scope') == scope and r.get('parent') == parent and r.get('state') == 'prepared' for r in operations.values()):
                    raise VaultError(409, 'vault_operation_held', 'reconcile or explicitly cancel the pending operation first')
                if len(operations) >= 1024:
                    raise VaultError(409, 'vault_operation_history_full', 'operator operation history requires review; no evidence deleted')
                if payload.get('expected_generation') != current['generation']:
                    raise VaultError(409, 'vault_stale_generation', 'credential changed; read status before saving')
                operations[operation] = {'operation': operation, 'scope': scope, 'parent': parent,
                    'state': 'prepared', 'expected_generation': current['generation'], 'at': now_ms()}
                write_store(store)
        elif action == 'save':
            if not item or item.get('state') != 'prepared':
                raise VaultError(409, 'vault_operation_replay', 'save not admitted; reconcile, never resend a credential write')
            key = payload.get('key')
            if not valid_key(key):
                raise VaultError(400, 'bad_key', 'one nonempty key required')
            if item['expected_generation'] != current['generation']:
                item['state'] = 'refused'
                write_store(store)
                raise VaultError(409, 'vault_stale_generation', 'credential changed; this operation is refused')
            generation = str(uuid.uuid4())
            write_key('opencode-go', key, store)
            store['opencode-go'] = {'set_at': now_ms(),
                'enabled': entry(store, 'opencode-go').get('enabled', True), 'generation': generation, 'operation': operation}
            item.update(state='committed', generation=generation)
            write_store(store)
            log('opencode-go embedded credential committed')
        elif action == 'cancel':
            if not item:
                raise VaultError(409, 'vault_operation_absent', 'no prepared operation; read status')
            if item.get('state') == 'prepared':
                item['state'] = 'cancelled'
                write_store(store)
        elif action != 'state':
            raise VaultError(404, 'vault_no_route', 'unsupported embedded operation')
        current = public_status(store)['opencode-go']
        rows = [{k: r[k] for k in ('operation', 'state', 'expected_generation', 'generation', 'at') if k in r}
            for r in operations.values() if r.get('scope') == scope and r.get('parent') == parent]
        return {'vault_id': store.get('_vault_id'), 'scope': scope, 'provider': 'opencode-go',
            'entry': current, 'operations': sorted(rows, key=lambda r: r['at'])}


class AdminHandler(Handler):
    def authorized(self):
        supplied = self.headers.get("X-Vault-Token") or ""
        expected_instance=self.headers.get('X-Vault-Instance')
        if expected_instance and expected_instance != read_store().get('_vault_id'):
            return False
        origin = self.headers.get("Origin")
        expected_origin = os.environ.get("WA_VAULT_ADMIN_ORIGIN", "http://127.0.0.1:" + str(self.server.server_port))
        return (not origin or origin == expected_origin) and bool(ADMIN_TOKEN) and hmac.compare_digest(supplied.encode(), ADMIN_TOKEN.encode())

    def static(self, name, content_type, embedded=False):
        try:
            with open(os.path.join(PAGE_DIR, name), "rb") as handle:
                body = handle.read()
        except FileNotFoundError:
            return self.send_error_json(404, "not_found", name)
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        # The page is the only thing that ever holds the admin token; keep it from being framed or
        # from loading anything it did not ship with.
        if embedded:
            self.send_header('Content-Security-Policy', "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; object-src 'none'; form-action 'none'; frame-ancestors " + embed_parent_origin())
            self.send_header('Permissions-Policy', 'camera=(), microphone=(), geolocation=(), clipboard-read=(), clipboard-write=()')
        else:
            self.send_header("Content-Security-Policy", "default-src 'self'; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'")
            self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path = self.path.split("?")[0]
        if path in ("/", "/index.html"):
            return self.static("index.html", "text/html; charset=utf-8")
        if path == "/app.js":
            return self.static("app.js", "text/javascript; charset=utf-8")
        if path == "/manifest.webmanifest":
            return self.static("manifest.webmanifest", "application/manifest+json")
        if path == "/icon.svg":
            return self.static("icon.svg", "image/svg+xml")
        if path == '/embed/go':
            if not embed_parent_origin():
                return self.send_error_json(503, 'vault_embed_unconfigured', 'exact parent origin required')
            return self.static('embed-go.html', 'text/html; charset=utf-8', embedded=True)
        if path == '/embed-go.js':
            return self.static('embed-go.js', 'text/javascript; charset=utf-8')
        if path == '/embed-go.css':
            return self.static('embed-go.css', 'text/css; charset=utf-8')
        if path == '/embed/config':
            if not embed_parent_origin():
                return self.send_error_json(503, 'vault_embed_unconfigured', 'exact parent origin required')
            return self.send_json(200, {'vault_id': read_store().get('_vault_id'), 'parent_origin': embed_parent_origin()})
        if path == '/identity':
            return self.send_json(200, {'vault_id':read_store().get('_vault_id')})
        if not path.startswith("/api/"):
            return self.send_error_json(404, "not_found", path)
        if not self.authorized():
            return self.send_error_json(401, "vault_admin_token", "the admin token is missing or wrong")
        if path == "/api/status":
            return self.send_json(200, {"providers": public_status(read_store(), operator=True),
                                        "mcp": mcp_status(read_store()),
                                        "release_signing": release_status(read_store())})
        # The signing key's own view: id and public half. Admin listener only - the proxy has no route
        # for it (`ProxyHandler` answers 404), which is what keeps a signature the operator's to make.
        if path == "/api/release-signing":
            return self.send_json(200, release_status(read_store()))
        return self.send_error_json(404, "not_found", path)

    def do_POST(self):
        self.admin_write("POST")

    def do_DELETE(self):
        self.admin_write("DELETE")

    def admin_write(self, method):
        path = self.path.split("?")[0]
        if not self.authorized():
            self.close_connection = True
            return self.send_error_json(401, "vault_admin_token", "the admin token is missing or wrong")
        try:
            body = self.read_body()
        except VaultError as error:
            return self.send_error_json(error.status, error.code, error.message)
        if not self.authorized():
            return self.send_error_json(401, "vault_admin_token", "the admin token is missing or wrong")
        # The page is same-origin; a cross-site form post cannot set this header, which is what keeps a
        # page elsewhere in the browser from driving this API even if it guessed the port.
        try:
            payload = json.loads(body) if body else {}
        except ValueError:
            return self.send_error_json(400, "bad_json", "the body is not JSON")
        if not isinstance(payload, dict):
            return self.send_error_json(400, "bad_json", "the body must be a JSON object")
        if payload.get('expected_vault_id') is not None and payload['expected_vault_id'] != read_store().get('_vault_id'):
            return self.send_error_json(409, 'vault_instance_changed', 'operator vault instance changed; no write sent')
        try:
            if path.startswith('/api/embed/go/') and method == 'POST':
                if self.path != path:
                    raise VaultError(400, 'vault_embed_query', 'query parameters are not accepted')
                return self.send_json(200, embedded_go(path.rsplit('/', 1)[-1], payload))
            # The release-signing operations: generate, sign, and the one backup. None of them answers
            # with the seed except the backup, and the backup does so once (release_backup).
            if path == '/api/release-signing/key' and method == 'POST':
                return self.send_json(200, release_generate(replace=payload.get('replace') is True))
            if path == '/api/release-signing/sign' and method == 'POST':
                return self.send_json(200, release_sign(payload))
            if path == '/api/release-signing/backup' and method == 'POST':
                named = payload.get('path')
                if named is not None and not isinstance(named, str):
                    raise VaultError(400, 'backup_path_invalid', 'name the file to write the backup to')
                return self.send_json(200, release_backup(named))
            if path == "/api/opencode-go/key" and method == "POST":
                set_opencode_key(payload.get("key"), expected=payload.get("expected_generation"), operation=payload.get("operation"))
            elif path == "/api/anthropic-api/key" and method == "POST":
                set_provider_key("anthropic-api", payload.get("key"), expected=payload.get("expected_generation"),
                                 operation=payload.get("operation"))
            elif path == "/api/anthropic-api/key" and method == "DELETE":
                def remove_anthropic_api(store):
                    current = public_status(store)["anthropic-api"]["generation"]
                    if payload.get("expected_generation") != current:
                        raise VaultError(409, "vault_stale_generation", "credential changed; read status")
                    delete_key("anthropic-api", store)
                    store["anthropic-api"] = {"generation": str(uuid.uuid4()), "enabled": False}
                update_store(remove_anthropic_api)
                log("anthropic-api key removed")
            elif path.startswith("/api/mcp/") and method == "DELETE":
                # Removing a connector token is the operator's, here only (C2 ruling 5): the entry and its key files.
                mcp_delete(path[len("/api/mcp/"):], payload.get("expected_generation"))
                return self.send_json(200, {"providers": public_status(read_store(), operator=True),
                                            "mcp": mcp_status(read_store())})
            elif path == "/api/opencode-go/key" and method == "DELETE":
                def remove_go(store):
                    current = public_status(store)["opencode-go"]["generation"]
                    if payload.get("expected_generation") != current:
                        raise VaultError(409, "vault_stale_generation", "credential changed; read status")
                    delete_key("opencode-go", store)
                    store["opencode-go"] = {"generation": str(uuid.uuid4()), "enabled": False}
                update_store(remove_go)
                log("opencode-go key removed")
            elif path.endswith("/enabled") and method == "POST" and path.split("/")[2] in PROVIDERS:
                provider = path.split("/")[2]
                if not isinstance(payload.get("enabled"), bool):
                    return self.send_error_json(400, "bad_enabled", "enabled must be true or false")

                def toggle(store):
                    item = entry(store, provider)
                    item["enabled"] = payload["enabled"]
                    store[provider] = item
                update_store(toggle)
                log("%s %s" % (provider, "enabled" if payload["enabled"] else "disabled"))
            elif path.endswith("/test") and method == "POST" and path.split("/")[2] in PROVIDERS:
                return self.send_json(200, {"test": test_provider(path.split("/")[2])})
            else:
                return self.send_error_json(404, "not_found", path)
        except VaultError as error:
            return self.send_error_json(error.status, error.code, error.message)
        self.send_json(200, {"providers": public_status(read_store(), operator=True)})


def test_provider(provider):
    """One cheap upstream call with the stored credential; the answer is a status, never a body."""
    started = time.monotonic()
    try:
        store = read_store()
        if not configured(store, provider):
            return {"ok": False, "detail": "no key stored"}
        if provider == "anthropic-api":
            # One cheap call with the same two headers the route sends: the version and the key.
            status, body = http_request("GET", ANTHROPIC_BASE + "/v1/models", {
                "x-api-key": read_key(provider, store), "anthropic-version": ANTHROPIC_VERSION,
                "Accept": "application/json"})
        else:
            status, body = http_request("GET", OPENCODE_BASE + "/models", {
                "Authorization": "Bearer " + read_key(provider, store), "Accept": "application/json",
                "User-Agent": "wasm-agent/0.1 wa-vault"})
        detail = "HTTP %d" % status
        if status == 200:
            try:
                detail += ", %d models" % len(json.loads(body).get("data") or [])
            except (ValueError, AttributeError):
                pass
    except VaultError as error:
        return {"ok": False, "detail": error.code + ": " + error.message}
    except OSError as error:
        return {"ok": False, "detail": "unreachable: " + type(error).__name__}
    return {"ok": status == 200, "detail": detail, "ms": int((time.monotonic() - started) * 1000)}


def serve(port, handler, name, bind=None):
    bind = bind or BIND
    server = ThreadingHTTPServer((bind, port), handler)
    server.daemon_threads = True
    server.name = name
    log("%s listening on %s:%d" % (name, bind, port))
    return server


def main():
    if not ADMIN_TOKEN or len(ADMIN_TOKEN) < 24:
        # Refusing is the safe default: an admin API with no token is one the agent can drive.
        log("refusing to start: WA_VAULT_ADMIN_TOKEN must be set (24+ characters)")
        return 2
    try:
        if len(sys.argv) > 1:
            if len(sys.argv) == 2 and sys.argv[1] == '--init-owner':
                init_owner()
                log('owner broker initialized and verified')
                return 0
            if len(sys.argv) != 3 or sys.argv[1] != '--stage-owner':
                return 2
            stage_owner(sys.argv[2])
            log('staged and verified; source retained, service not switched')
            return 0
        os.makedirs(DATA_DIR, mode=0o700, exist_ok=True)
        open_owner()
    except Exception:
        log('refused: check the owner configuration, offline source and durable vault')
        return 2
    if not _owner:
        update_store(lambda store: store.setdefault('_vault_id', str(uuid.uuid4())))
        update_store(migrate_keys)
    proxy = serve(PROXY_PORT, ProxyHandler, "proxy")
    admin = serve(ADMIN_PORT, AdminHandler, "admin", ADMIN_BIND)
    threading.Thread(target=admin.serve_forever, daemon=True).start()
    try:
        proxy.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())

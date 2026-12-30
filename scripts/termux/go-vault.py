"""Session-scoped OpenCode Go adapter for Termux. Pass the private vault binary then wa args."""
import http.server, json, os, secrets, socket, subprocess, sys, threading

vault = sys.argv[1]
base = os.environ['PREFIX'] + '/bin/wa'
route = '/' + secrets.token_hex(24)
env = dict(os.environ, WASM_AGENT_VAULT_DIR=os.path.expanduser('~/.wasm-agent/vault'))

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def allowed(self, suffix):
        return (self.path == route + suffix and self.headers.get_all('Host') == [host]
                and not any(k in self.headers for k in ('Origin','Referer','Sec-Fetch-Site','Transfer-Encoding')))

    def do_GET(self):
        if not self.allowed('/status'): return self.send_error(403)
        rows = subprocess.check_output([vault,'provider','list'], env=env, timeout=8)
        entry = next(x for x in map(json.loads,rows.splitlines()) if x['name']=='opencode-go')
        entry['configured'] = bool(entry['present'] and entry['configured'])
        data = json.dumps({'providers':{'opencode-go':entry}}).encode()
        self.send_response(200); self.send_header('Content-Type','application/json'); self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        if not self.allowed('/opencode-go/v1/chat/completions'): return self.send_error(403)
        size = self.headers.get('Content-Length','')
        if not size.isdecimal() or not 0<int(size)<4194304 or self.headers.get_content_type()!='application/json': return self.send_error(400)
        body = json.loads(self.rfile.read(int(size)))
        req = {'body':body,'generation':self.headers.get('X-Wa-Vault-Generation'),
               'session':self.headers.get('x-opencode-session')}
        runenv = dict(env, WA_GO_RESOLVED_IP=socket.gethostbyname('opencode.ai'))
        with subprocess.Popen([vault,'go-forward'],env=runenv,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL) as child:
            child.stdin.write(json.dumps(req,ensure_ascii=False).encode()); child.stdin.close()
            first = child.stdout.readline()
            if not first: return self.send_error(502)
            self.send_response(200); self.send_header('Content-Type','text/event-stream' if body.get('stream') else 'application/json'); self.end_headers()
            self.wfile.write(first)
            for line in child.stdout: self.wfile.write(line)

class Local(http.server.ThreadingHTTPServer):
    def get_request(self):
        conn, addr = super().get_request(); conn.settimeout(15); return conn, addr
    def handle_error(self, *args): pass

with Local(('127.0.0.1',0),Handler) as server:
    host = '127.0.0.1:' + str(server.server_port)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    client = dict(os.environ, WASM_AGENT_OPENCODE_GO_VAULT_URL='http://' + host + route)
    sys.exit(subprocess.call([base,*sys.argv[2:]],env=client))

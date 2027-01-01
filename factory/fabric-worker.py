"""Fixed shadow worker, shipped as python3 -ISB -c. Never execute submitted code."""
import base64
import hashlib
import json
import os
from pathlib import Path
import resource
import sys


def digest(data):
    return hashlib.sha256(data).hexdigest()


def fingerprint():
    # On dynamically linked Python the interpreter itself can be a tiny launcher.
    libraries = sorted({line.split()[-1] for line in Path('/proc/self/maps').read_text().splitlines()
                        if '/libpython' in line})
    return dict(platform=f'{sys.platform}/{os.uname().machine}', python=sys.version,
                executable=digest(Path(sys.executable).read_bytes()),
                libraries=[digest(Path(lib).read_bytes()) for lib in libraries])


def prove(request, pin):
    raw = base64.b64decode(request['manifest'], validate=True)
    job = json.loads(raw)
    if digest(raw) != request['id'] or pin != job['targets'].get(request['node']):
        sys.exit('manifest or platform/toolchain mismatch')
    if job['resources'] != {'cores': 1, 'memory_mib': 128}:
        sys.exit('unsupported reservation')
    memory = Path('/proc/meminfo').read_text().split('MemAvailable:')[1].split()[0]
    if int(memory) < 128 * 1024:
        sys.exit('insufficient available memory')
    os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})
    resource.setrlimit(resource.RLIMIT_AS, (128 << 20,) * 2)
    resource.setrlimit(resource.RLIMIT_CPU, (5, 5))
    failed = []
    for name, source in job['items'].items():
        try:
            # Text only: do not let coding cookies load a codec named by a candidate.
            compile(base64.b64decode(source).decode('utf8'), name, 'exec')
        except (SyntaxError, ValueError):
            failed.append(name)
    return dict(id=request['id'], token=request['token'], node=request['node'], pin=pin, failed=failed)


request = json.loads(sys.argv[1])
pin = fingerprint()
print(json.dumps(prove(request, pin) if request else pin))

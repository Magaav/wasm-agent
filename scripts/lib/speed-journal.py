"""Local journal for deferred speed jobs. No health record is written here.

The caller supplies a stable run identity and a self-contained snapshot bundle.
Workers may execute more than once; only the first publication commits. Alerts
are an immutable part of the publication, not a second best-effort write.
"""
import hashlib
import json
import re
import sqlite3
from contextlib import closing


def digest(data):
    return hashlib.sha256(data).hexdigest()


def encode(obj):
    return json.dumps(obj, sort_keys=True, separators=(',', ':'), allow_nan=False)


class Journal:
    def __init__(self, path):
        self.path = path
        with closing(self.connect()) as db, db:
            db.execute('''CREATE TABLE IF NOT EXISTS jobs (
                id TEXT PRIMARY KEY, sha TEXT NOT NULL,
                manifest TEXT NOT NULL, bundle BLOB NOT NULL,
                enqueued TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
                verdict TEXT, published TEXT)''')

            db.execute('CREATE TABLE IF NOT EXISTS admissions (proof TEXT PRIMARY KEY, job TEXT NOT NULL)')

    def connect(self):
        db = sqlite3.connect(self.path, timeout=30)
        db.execute('PRAGMA synchronous=FULL')
        return db

    def enqueue(self, job, sha, bundle, *, admission=None):
        if not re.fullmatch(r'[0-9a-f]{40}|[0-9a-f]{64}', sha):
            raise ValueError('expected a full commit SHA')
        manifest = encode({'sha': sha, 'bundle_sha256': digest(bundle)})
        with closing(self.connect()) as db, db:
            if admission is not None:
                db.execute('INSERT INTO admissions VALUES (?, ?) ON CONFLICT(proof) DO NOTHING',
                           (admission, job))
                chosen = db.execute('SELECT job FROM admissions WHERE proof=?', (admission,)).fetchone()[0]
                if chosen != job:
                    old = db.execute('SELECT manifest FROM jobs WHERE id=?', (chosen,)).fetchone()[0]
                    if json.loads(old)['sha'] != sha:
                        raise ValueError('proof reused for another SHA')
                    return {'job': chosen, **json.loads(old)}
            db.execute('INSERT INTO jobs(id, sha, manifest, bundle) VALUES(?,?,?,?) '
                       'ON CONFLICT(id) DO NOTHING', (job, sha, manifest, bundle))
            if db.execute('SELECT manifest FROM jobs WHERE id=?', (job,)).fetchone()[0] != manifest:
                raise ValueError('job identity reused with different inputs')
        return {'job': job, **json.loads(manifest)}

    def inputs(self, job):
        with closing(self.connect()) as db:
            row = db.execute('SELECT manifest, bundle FROM jobs WHERE id=?', (job,)).fetchone()
        if row is None:
            raise KeyError(job)
        manifest, bundle = json.loads(row[0]), row[1]
        if digest(bundle) != manifest['bundle_sha256']:
            raise ValueError('speed job snapshot digest mismatch')
        return manifest, bundle

    def pending(self):
        with closing(self.connect()) as db:
            return [row[0] for row in db.execute(
                'SELECT id FROM jobs WHERE verdict IS NULL ORDER BY rowid')]

    def status(self):
        with closing(self.connect()) as db:
            db.row_factory = sqlite3.Row
            return [dict(row) for row in db.execute(
                'SELECT id, sha, enqueued, published, verdict FROM jobs ORDER BY rowid')]

    def publish(self, job, state, alerts, measurement=None):
        if state not in ('green', 'red', 'worker_failed'):
            raise ValueError('not a final speed verdict')
        if not isinstance(alerts, list) or len({encode(a) for a in alerts}) != len(alerts):
            raise ValueError('expected an array of distinct alerts')
        if bool(alerts) != (state != 'green'):
            raise ValueError('red and worker failures must carry alerts; green must not')
        verdict = encode({'state': state, 'alerts': alerts, 'measurement': measurement})
        with closing(self.connect()) as db, db:
            updated = db.execute('UPDATE jobs SET verdict=?, published=CURRENT_TIMESTAMP '
                                 'WHERE id=? AND verdict IS NULL', (verdict, job)).rowcount
            if not updated and db.execute('SELECT 1 FROM jobs WHERE id=?', (job,)).fetchone() is None:
                raise KeyError(job)
        return bool(updated)

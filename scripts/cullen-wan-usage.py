#!/usr/bin/env python3
"""Cullen SonicWall per-port counters over SNMP: usage, 10 s throughput and link flaps.

run      loop: every --interval s one SNMP v2c GET of sysUpTime + every port's ifName,
         ifHCIn/OutOctets, ifOperStatus and ifLastChange; one row per port into
         <data-dir>/usage.sqlite. ifLastChange catches link flaps shorter than the
         interval (sysUpTime ticks coarsely on the TZ 370W, so ~±15 s).
collect  a single sample (same as one loop iteration).
backup   thin rows older than --keep-days to one per minute, snapshot the database
         next to itself, then copy that file into --backup-dir (atomic replace).
check    fail unless a sample landed within --max-age seconds.
check-backup  fail unless a backup succeeded within --max-age seconds.

The community comes from a dotenv credential (SNMP_COMMUNITY=...) and reaches
net-snmp through a private snmp.conf, never argv. Reports: cullen-assistant
scripts/wan. See docs/wiki/services/cullen-wan-usage.md.
"""
import argparse, os, sqlite3, subprocess, sys, tempfile, time

HOST = '192.168.100.14'
BACKUP_STAMP = 'backup.stamp'  # written after each successful backup
SAMPLE_STAMP = 'sample.stamp'  # mtime is the newest committed sample; probes never lock SQLite
PORTS = range(1, 11)  # ifIndex 1..10 = X0..X7, W0, U0 on the TZ 370W
FIELDS = 5  # ifName, in, out, oper, lastchange
SCHEMA = '''CREATE TABLE IF NOT EXISTS samples(
  ts REAL NOT NULL, uptime_cs INTEGER NOT NULL, ifindex INTEGER NOT NULL, ifname TEXT NOT NULL,
  in_octets INTEGER NOT NULL, out_octets INTEGER NOT NULL, oper INTEGER NOT NULL,
  last_change_cs INTEGER,
  PRIMARY KEY(ts, ifindex));'''


def db(path):
    con = sqlite3.connect(path, timeout=30)
    # Rollback journal, not WAL: read-only consumers (other users, the deep probe)
    # cannot create the -shm file in the service-owned directory.
    con.execute('PRAGMA journal_mode=DELETE')
    con.execute(SCHEMA)
    cols = [r[1] for r in con.execute('PRAGMA table_info(samples)')]
    if 'last_change_cs' not in cols:  # rows from the 1-minute v1 collector
        con.execute('ALTER TABLE samples ADD COLUMN last_change_cs INTEGER')
    con.commit()
    return con


class Poller:
    def __init__(self, a):
        env = dict(l.strip().split('=', 1) for l in open(a.credential) if '=' in l)
        self.snmpget = a.snmpget
        self.td = tempfile.TemporaryDirectory()
        with open(os.path.join(self.td.name, 'snmp.conf'), 'w') as f:
            os.fchmod(f.fileno(), 0o600)
            f.write(f"defVersion 2c\ndefCommunity {env['SNMP_COMMUNITY']}\nmibs :\n")
        self.oids = ['1.3.6.1.2.1.1.3.0']
        for i in PORTS:
            self.oids += [f'1.3.6.1.2.1.31.1.1.1.1.{i}', f'1.3.6.1.2.1.31.1.1.1.6.{i}',
                          f'1.3.6.1.2.1.31.1.1.1.10.{i}', f'1.3.6.1.2.1.2.2.1.8.{i}',
                          f'1.3.6.1.2.1.2.2.1.9.{i}']

    def sample(self):
        r = subprocess.run([self.snmpget, '-t', '3', '-r', '1', '-Oqvt', HOST, *self.oids],
                           env={'SNMPCONFPATH': self.td.name, 'PATH': '/nonexistent'},
                           capture_output=True, text=True)
        ts = time.time()
        vals = r.stdout.split('\n')
        if r.returncode != 0 or len([v for v in vals if v]) != len(self.oids):
            raise RuntimeError(f'snmpget rc={r.returncode}: {r.stderr.strip()[:200]}')
        uptime = int(vals[0])
        rows = []
        for n, i in enumerate(PORTS):
            name, rx, tx, oper, lc = vals[1 + FIELDS * n: 1 + FIELDS * (n + 1)]
            rows.append((ts, uptime, i, name.strip('"'), int(rx), int(tx), int(oper), int(lc)))
        return rows


INSERT = 'INSERT INTO samples VALUES (?,?,?,?,?,?,?,?)'


def mark_sample(a, ts):
    """Publish committed sample freshness without making readers open SQLite."""
    stamp = os.path.join(a.data_dir, SAMPLE_STAMP)
    fd = os.open(stamp, os.O_WRONLY | os.O_CREAT, 0o644)
    os.close(fd)
    os.utime(stamp, (ts, ts))


def seed_sample_stamp(a, con):
    """Migrate an existing database to the lock-free freshness stamp once."""
    stamp = os.path.join(a.data_dir, SAMPLE_STAMP)
    if not os.path.exists(stamp):
        last = con.execute('SELECT max(ts) FROM samples').fetchone()[0]
        if last is not None:
            mark_sample(a, last)


def collect(a):
    rows = Poller(a).sample()
    con = db(a.db)
    with con:
        con.executemany(INSERT, rows)
    mark_sample(a, rows[0][0])
    print(f'collected {len(rows)} ports, uptime {rows[0][1] / 8640000:.1f} d')


def run(a):
    poller, con = Poller(a), db(a.db)
    seed_sample_stamp(a, con)
    failing, n = False, 0
    nxt = (time.time() // a.interval + 1) * a.interval
    while True:
        time.sleep(max(0, nxt - time.time()))
        nxt += a.interval
        if nxt < time.time():  # fell behind (suspend, long timeout): realign
            nxt = (time.time() // a.interval + 1) * a.interval
        try:
            rows = poller.sample()
        except RuntimeError as e:
            if not failing:  # one line per outage, not per poll
                print(f'CULLEN_WAN_USAGE_GAP {e}', file=sys.stderr, flush=True)
            failing = True
            continue
        with con:
            con.executemany(INSERT, rows)
        mark_sample(a, rows[0][0])
        n += 1
        if failing or n == 1:
            print(f'sampling ({len(rows)} ports, uptime {rows[0][1] / 8640000:.1f} d)', flush=True)
        failing = False


def backup(a):
    con = db(a.db)
    cutoff = time.time() - a.keep_days * 86400
    with con:  # keep the first sample of each minute; counters are cumulative, so sums stay exact
        thinned = con.execute('DELETE FROM samples WHERE ts < ? AND CAST(ts AS INTEGER) % 60 >= ?',
                              (cutoff, a.interval)).rowcount
    # Snapshot onto local disk, then copy the one file: SQLite's page-at-a-time writes
    # take minutes over NFS and hold a read lock that starves the poller (see the wiki).
    snap = a.db + '.snapshot'
    for stale in (snap, snap + '-journal'):
        if os.path.exists(stale):
            os.remove(stale)
    out = sqlite3.connect(snap)
    con.backup(out)
    n = out.execute('SELECT count(*) FROM samples').fetchone()[0]
    out.close(); con.close()
    os.makedirs(a.backup_dir, exist_ok=True)
    dst = os.path.join(a.backup_dir, 'usage.sqlite')
    tmp = dst + '.tmp'
    try:
        # Flush every few MB: dirty NFS pages count against the unit's MemoryMax and are
        # not throttled per cgroup, so one buffered 190 MB write gets the unit OOM-killed.
        with open(snap, 'rb') as src, open(tmp, 'wb') as f:
            done = 0
            while chunk := src.read(8 << 20):
                f.write(chunk)
                f.flush()
                os.fsync(f.fileno())
                os.posix_fadvise(f.fileno(), done, len(chunk), os.POSIX_FADV_DONTNEED)
                os.posix_fadvise(src.fileno(), done, len(chunk), os.POSIX_FADV_DONTNEED)
                done += len(chunk)
        os.replace(tmp, dst)
    finally:
        os.remove(snap)
    if os.path.exists(tmp + '-journal'):  # left behind by a run killed mid-copy before this fix
        os.remove(tmp + '-journal')
    with open(os.path.join(a.data_dir, BACKUP_STAMP), 'w') as f:
        f.write(f'{time.time():.0f} {n}\n')
    print(f'thinned {thinned} rows older than {a.keep_days} d; backed up {n} rows to {dst}')


def check_backup(a):
    stamp = os.path.join(a.data_dir, BACKUP_STAMP)
    age = time.time() - os.stat(stamp).st_mtime if os.path.exists(stamp) else float('inf')
    print(f'last successful backup {age / 3600:.1f} h ago')
    sys.exit(0 if age <= a.max_age else 1)


def check(a):
    stamp = os.path.join(a.data_dir, SAMPLE_STAMP)
    age = time.time() - os.stat(stamp).st_mtime if os.path.exists(stamp) else float('inf')
    print(f'last sample {age:.0f} s ago')
    sys.exit(0 if age <= a.max_age else 1)


ap = argparse.ArgumentParser()
ap.add_argument('cmd', choices=['run', 'collect', 'backup', 'check', 'check-backup'])
ap.add_argument('--data-dir', required=True)
ap.add_argument('--credential')
ap.add_argument('--snmpget', default='snmpget')
ap.add_argument('--interval', type=int, default=10)
ap.add_argument('--keep-days', type=int, default=35)
ap.add_argument('--backup-dir')
ap.add_argument('--max-age', type=int, default=86400)
a = ap.parse_args()
a.db = os.path.join(a.data_dir, 'usage.sqlite')
{'run': run, 'collect': collect, 'backup': backup, 'check': check, 'check-backup': check_backup}[a.cmd](a)

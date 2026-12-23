#!/usr/bin/env python3
"""Pauses a Claude Code session's process before it takes the machine down.

A resident launchd agent (install.sh, macOS only; doctor.sh checks it). Every
5 s, or every 1 s while memory pressure is at warning or worse, it reads
kern.memorystatus_vm_pressure_level and hw.memsize in-process with
sysctlbyname. A poll starts no process.

Under pressure (level 2, warning, or more) it finds the processes whose footprint
(proc_pid_rusage, in-process; compressed pages included) is half of RAM or more.
One that belongs to a confirmed Claude Code session it stops with SIGSTOP. It shows
one alert a session, naming each with kill -CONT and kill, which stays until
dismissed, and writes state/kill-latch/<session id>, which hooks/tcc-check.sh and
hooks/git-guard.sh read. Anything else is left alone, with
no alert: pressure is routine on an 8 GiB Mac, and the largest process then is an
app (2026-12-20: 15 alerts, all at warning, 14 naming the Claude app or Chrome).
The 2026-12-19 runaway, a mutant reading /dev/zero, was a session's own process.

The session is confirmed only by the parent chain: a live claude process above it
whose sessions/<pid>.json names it. A process that left its tree (a Bazel server,
tmux, `code .`) is never paused. It never signals a claude process.
CLAUDE_MEM_MONITOR_PAUSE=off, in its environment or in settings.json env, keeps
it to the alert and the latch. Half of RAM is 4 GiB on an 8 GiB Mac: 17 times
the largest unmutated suite measured (pr-review, 236 MB, 2026-12-21) and 4 times
capped-run's default 1 GiB limit for a mutant run.

Every 30 s it copies each session's status from ~/.claude/sessions/*.json into
state/session-status/<session id> for hooks/session-start.sh, since those files
do not survive a restart. It reads only sessionId, name, cwd and status
(config/upstream-contract.json), and records in state/mem-monitor/contract
whether they were there. state/mem-monitor/heartbeat holds the time and whether
the last poll read the gauges; doctor.sh reads both.

  mem-monitor.py            run (the launchd agent)
  mem-monitor.py --bench    time the reads on this Mac and print them
Seams for tests/mem-monitor.test.sh: --gauges FILE, --procs FILE, --boot-id ID,
--state DIR, --sessions DIR, --hooks DIR, --settings FILE, --polls N,
--sleep S, --dry-run (notifications and alerts go to stdout, not the screen).
Python 3.9 and the standard library only.
"""
import ctypes
import glob
import json
import os
import re
import resource
import signal
import stat
import subprocess
import sys
import time

HALF = 0.5     # of RAM (hw.memsize): a confirmed session's process this large is paused
GAUGES = ('pressure', 'memsize')   # what a poll needs; the compressor's are for --bench
SLOW, FAST, STATUS_EVERY = 5.0, 1.0, 30.0
LATCH_TTL = 6 * 3600
ALERTS_KEPT = 5
TEXT_MAX = 1200      # an alert as kept for the hooks; latch-lift.sh cuts at the same
SID_RE = re.compile(r'^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$')
STATUS_RE = re.compile(r'^[A-Za-z_-]{1,32}$')
CONTRACT_FIELDS = ('sessionId', 'name', 'cwd', 'status')
REQUIRED_FIELDS = ('sessionId', 'cwd', 'status')   # name is absent until a session is named
SID_VAR = b'CLAUDE_CODE_SESSION_ID='
GIB = 1024.0 ** 3
DARWIN = sys.platform == 'darwin'
PRESSURE = {1: 'normal', 2: 'warning', 4: 'critical'}


def log(msg):
    """One line to stdout, launchd's log file. A write that fails (a full disk, a closed
    stdout) is dropped: it runs before every alert and in every except, and KeepAlive
    would restart a monitor it killed into the same failure. One unbuffered write a
    line, so no failed line waits in a buffer for the next flush or for exit."""
    line = '%s %s\n' % (time.strftime('%Y-%m-%dT%H:%M:%S%z'), msg)
    try:
        os.write(1, line.encode('utf-8', 'replace'))
    except (OSError, ValueError):
        pass


def one_line(s, n=300):
    s = re.sub(r'[\x00-\x1f\x7f]+', ' ', s if isinstance(s, str) else '')
    return s[:n]


def read_small(path, limit=1 << 20):
    """A regular file's first LIMIT bytes, or None. Opened non-blocking and checked
    with fstat before any read, so a FIFO or a link to /dev/zero is never read."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None
        return os.read(fd, limit)
    except OSError:
        return None
    finally:
        os.close(fd)


def first_line(path):
    raw = read_small(path, 4096)
    if raw is None:
        return None
    return raw.decode('utf-8', 'replace').split('\n', 1)[0]


def write_atomic(path, text):
    d = os.path.dirname(path)
    os.makedirs(d, mode=0o700, exist_ok=True)
    tmp = '%s.part.%d' % (path, os.getpid())
    try:
        with open(tmp, 'w') as f:
            f.write(text)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        # A full disk leaves an empty part file, which the hooks' latch globs would see.
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def is_claude(argv, exe):
    """A Claude Code process itself: the native binary (versions/<n>), a binary or
    argv[0] named claude, or node running the npm package's cli.js."""
    names = []
    if argv and argv[0].split():
        names.append(os.path.basename(argv[0].split()[0]))
    if exe:
        names.append(os.path.basename(exe))
    if any(n in ('claude', 'claude.exe') for n in names):
        return True
    if exe and '/claude/versions/' in exe:
        return True
    return any(a.endswith('claude-code/cli.js') or '/@anthropic-ai/claude-code/' in a for a in (argv or [])[1:3])


class Proc(object):
    __slots__ = ('pid', 'ppid', 'fp', 'argv', 'exe', 'start', 'sid', 'read')

    def __init__(self, pid, ppid, fp, argv, exe, start, sid=None):
        self.pid, self.ppid, self.fp, self.argv, self.exe, self.start, self.sid = pid, ppid, fp, argv, exe, start, sid
        self.read = False


class DarwinOS(object):
    """sysctlbyname, sysctl(KERN_PROCARGS2) and libproc through ctypes: no process."""

    def __init__(self):
        lib = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
        sz = ctypes.POINTER(ctypes.c_size_t)
        lib.sysctlbyname.argtypes = [ctypes.c_char_p, ctypes.c_void_p, sz, ctypes.c_void_p, ctypes.c_size_t]
        lib.sysctl.argtypes = [ctypes.POINTER(ctypes.c_int), ctypes.c_uint, ctypes.c_void_p, sz, ctypes.c_void_p, ctypes.c_size_t]
        lib.proc_listallpids.argtypes = [ctypes.c_void_p, ctypes.c_int]
        lib.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
        lib.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
        lib.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
        self.lib = lib
        self.val = ctypes.c_uint64(0)
        self.size = ctypes.c_size_t(8)
        self.bsd = ctypes.create_string_buffer(136)     # struct proc_bsdinfo
        self.ru = ctypes.create_string_buffer(96)       # struct rusage_info_v0
        self.path = ctypes.create_string_buffer(4096)   # PROC_PIDPATHINFO_MAXSIZE
        self.argmax = self.int_by_name(b'kern.argmax') or (1 << 20)

    def int_by_name(self, name):
        self.val.value = 0
        self.size.value = 8
        if self.lib.sysctlbyname(name, ctypes.byref(self.val), ctypes.byref(self.size), None, 0) != 0:
            return None
        v = self.val.value
        return v & 0xffffffff if self.size.value == 4 else v

    def str_by_name(self, name):
        buf = ctypes.create_string_buffer(256)
        n = ctypes.c_size_t(256)
        if self.lib.sysctlbyname(name, buf, ctypes.byref(n), None, 0) != 0:
            return None
        return buf.raw[:n.value].split(b'\0', 1)[0].decode('ascii', 'replace')

    def gauges(self):
        return {'compressed': self.int_by_name(b'vm.compressor.pages_compressed'),
                'limit': self.int_by_name(b'vm.compressor.pages_compressed_limit'),
                'pressure': self.int_by_name(b'kern.memorystatus_vm_pressure_level'),
                'memsize': self.int_by_name(b'hw.memsize'),
                'pagesize': self.int_by_name(b'vm.pagesize') or 16384}

    def boot_id(self):
        return self.str_by_name(b'kern.bootsessionuuid')

    def pids(self):
        n = self.lib.proc_listallpids(None, 0)
        if n <= 0:
            return []
        arr = (ctypes.c_int * (n + 64))()
        n = self.lib.proc_listallpids(arr, ctypes.sizeof(arr))
        return [arr[i] for i in range(max(n, 0)) if arr[i] > 0]

    def bsdinfo(self, pid):
        """(ppid, uid, start seconds) or None."""
        if self.lib.proc_pidinfo(pid, 3, 0, self.bsd, 136) != 136:   # PROC_PIDTBSDINFO
            return None
        raw = self.bsd.raw
        return (int.from_bytes(raw[16:20], sys.byteorder), int.from_bytes(raw[20:24], sys.byteorder),
                int.from_bytes(raw[120:128], sys.byteorder))

    def is_stopped(self, pid):
        return self.bsdinfo(pid) is not None and int.from_bytes(self.bsd.raw[4:8], sys.byteorder) == 4   # SSTOP

    def footprint(self, pid):
        if self.lib.proc_pid_rusage(pid, 0, self.ru) != 0:   # RUSAGE_INFO_V0
            return None
        return int.from_bytes(self.ru.raw[72:80], sys.byteorder)   # ri_phys_footprint

    def exe(self, pid):
        n = self.lib.proc_pidpath(pid, self.path, 4096)
        return self.path.raw[:n].decode('utf-8', 'replace') if n > 0 else ''

    def args(self, pid):
        """(argv, CLAUDE_CODE_SESSION_ID or None) from KERN_PROCARGS2, or None. Only that
        one variable is kept. macOS shows no environment for some system binaries
        (/bin/sleep, /usr/bin/perl): for those the id is None."""
        mib = (ctypes.c_int * 3)(1, 49, pid)   # CTL_KERN, KERN_PROCARGS2
        buf = ctypes.create_string_buffer(self.argmax)
        n = ctypes.c_size_t(self.argmax)
        if self.lib.sysctl(mib, 3, buf, ctypes.byref(n), None, 0) != 0 or n.value < 4:
            return None
        return parse_procargs(buf.raw[:n.value])

    def scan(self):
        """Every process this user can read: Proc records, argv and exe left empty."""
        me = os.getpid()
        out = []
        for pid in self.pids():
            if pid == me:
                continue
            b = self.bsdinfo(pid)
            fp = self.footprint(pid)
            if b is None or fp is None:
                continue
            out.append(Proc(pid, b[0], fp, None, None, b[2]))
        return out

    def identity(self, pid):
        """(argv, exe, start) as the OS reports it now, or None when it is gone."""
        b = self.bsdinfo(pid)
        if b is None:
            return None
        a = self.args(pid)
        return ((a[0] if a else []), self.exe(pid), b[2])


def parse_procargs(data):
    argc = int.from_bytes(data[:4], sys.byteorder)
    rest = data[4:]
    i = rest.find(b'\0')
    if i < 0:
        return None
    j = i
    while j < len(rest) and rest[j:j + 1] == b'\0':
        j += 1
    parts = rest[j:].split(b'\0')
    argv = [p.decode('utf-8', 'replace') for p in parts[:argc]]
    sid = None
    for p in parts[argc:]:
        if not p:
            break
        if p.startswith(SID_VAR):
            sid = p[len(SID_VAR):].decode('ascii', 'replace')
    return argv, sid


class LinuxOS(object):
    """Enough of /proc for the fixture tests: a real process's argv, its session id
    and its identity. The monitor itself runs on macOS only."""

    def gauges(self):
        return None

    def boot_id(self):
        raw = first_line('/proc/sys/kernel/random/boot_id')
        return raw.strip() if raw else None

    def args(self, pid):
        argv = read_small('/proc/%d/cmdline' % pid)
        env = read_small('/proc/%d/environ' % pid)
        if argv is None:
            return None
        sid = None
        for p in (env or b'').split(b'\0'):
            if p.startswith(SID_VAR):
                sid = p[len(SID_VAR):].decode('ascii', 'replace')
        return [a.decode('utf-8', 'replace') for a in argv.split(b'\0') if a], sid

    def exe(self, pid):
        try:
            return os.readlink('/proc/%d/exe' % pid)
        except OSError:
            return ''

    def is_stopped(self, pid):
        raw = read_small('/proc/%d/stat' % pid, 4096) or b''
        return raw.rsplit(b')', 1)[-1].split()[:1] == [b'T']

    def identity(self, pid):
        raw = read_small('/proc/%d/stat' % pid, 4096)
        if raw is None:
            return None
        try:
            start = int(raw.rsplit(b')', 1)[1].split()[19])
        except (IndexError, ValueError):
            start = None
        a = self.args(pid)
        return ((a[0] if a else []), self.exe(pid), start)


def command(p, n):
    return one_line(' '.join(p.argv or []) or p.exe or '?', n)


def each(ps):
    return '; '.join('pid %d, %.1f GiB: %s' % (p.pid, p.fp / GIB, command(p, max(40, 120 // len(ps)))) for p in ps)


class Monitor(object):
    def __init__(self, opts):
        self.o = opts
        self.os = DarwinOS() if DARWIN else LinuxOS()
        self.state = opts['state']
        self.boot = opts['boot_id'] or self.os.boot_id() or '-'
        self.told = set()        # (pid, start, session id) not paused, and told this episode
        self.stopped = set()     # (pid, start) sent SIGSTOP once: never again
        self.halted = set()      # (pid, start) of those, seen stopped
        self.paused = {}         # session id -> the Procs paused this episode
        self.alerts = {}         # session id -> the alert on screen for them
        self.episode = False
        self.children = []
        self.pause_on = True
        self.last_prune = 0.0
        self.gauges_read = None  # the last poll's: True, False, or None before the first

    # --- gauges and processes -------------------------------------------------
    def gauges(self):
        if self.o['gauges']:
            raw = read_small(self.o['gauges'])
            if raw is None:
                return None
            g = {'pagesize': 16384}
            for line in raw.decode('utf-8', 'replace').splitlines():
                k, _, v = line.partition('=')
                if v.strip().isdigit():
                    g[k.strip()] = int(v.strip())
            return g if all(isinstance(g.get(k), int) for k in GAUGES) else None
        return self.os.gauges()

    def processes(self):
        """pid -> Proc. From --procs (tab-separated: pid, ppid, footprint bytes, name,
        session id or - to read the real process's environment, argv, and optionally
        its start time, - or absent to read it from the OS now, as a scan does) or
        the OS."""
        if not self.o['procs']:
            return {p.pid: p for p in self.os.scan()}
        raw = read_small(self.o['procs']) or b''
        out = {}
        for line in raw.decode('utf-8', 'replace').splitlines():
            f = line.split('\t')
            if len(f) < 6 or not (f[0].isdigit() and f[1].isdigit() and f[2].isdigit()):
                continue
            pid = int(f[0])
            sid = None if f[4] == '-' else f[4]
            if len(f) > 6 and f[6].strip().isdigit():
                start = int(f[6])
            else:
                now = self.os.identity(pid)
                start = now[2] if now else None
            out[pid] = Proc(pid, int(f[1]), int(f[2]), [f[3]] + f[5].split()[1:], f[3], start, sid)
        return out

    def proc_args(self, p):
        """Fill argv, exe and the session id from the OS where the record lacks them, once."""
        if p.read:
            return p
        p.read = True
        if p.argv is None or p.sid is None:
            a = self.os.args(p.pid) if p.pid > 1 else None
            if p.argv is None:
                p.argv = a[0] if a else []
            if p.sid is None and a and a[1] and SID_RE.match(a[1]):
                p.sid = a[1]
        if p.exe is None:
            p.exe = self.os.exe(p.pid)
        return p

    def claude(self, p):
        self.proc_args(p)
        return is_claude(p.argv, p.exe)

    # --- sessions -------------------------------------------------------------
    def sessions(self):
        """pid -> {sid, name, cwd, status} from sessions/<pid>.json; the four fields only.
        Also returns (files read, files missing a required field, the fields missing)."""
        out, n, bad, missing = {}, 0, 0, set()
        for path in glob.glob(os.path.join(self.o['sessions'], '*.json')):
            base = os.path.basename(path)[:-5]
            if not base.isdigit():
                continue
            raw = read_small(path)
            try:
                d = json.loads(raw.decode('utf-8')) if raw else None
            except ValueError:
                d = None
            if not isinstance(d, dict):
                continue
            n += 1
            gone = [k for k in REQUIRED_FIELDS if k not in d]
            if gone:
                bad += 1
                missing.update(gone)
            sid = d.get('sessionId')
            if not isinstance(sid, str) or not SID_RE.match(sid):
                continue
            st = d.get('status')
            out[int(base)] = {'sid': sid, 'name': one_line(d.get('name'), 120), 'cwd': one_line(d.get('cwd'), 400),
                              'status': st if isinstance(st, str) and STATUS_RE.match(st) else 'unknown'}
        return out, (n, bad, sorted(missing))

    def copy_status(self):
        """state/session-status/<id>: status, the boot it was copied in, name, cwd.
        A copy from before this boot stays until session-start.sh has read it (its
        state/boot/<id> stamp names this boot). A session whose file went away
        during this boot is recorded as ended."""
        sess, (n, bad, missing) = self.sessions()
        d = os.path.join(self.state, 'session-status')
        live = set()
        for s in sess.values():
            live.add(s['sid'])
            stamp = first_line(os.path.join(self.state, 'boot', s['sid']))
            if stamp and stamp != self.boot:
                continue
            path = os.path.join(d, s['sid'])
            text = '%s\n%s\n%s\n%s\n' % (s['status'], self.boot, s['name'], s['cwd'])
            if (read_small(path) or b'').decode('utf-8', 'replace') != text:
                write_atomic(path, text)
        for path in glob.glob(os.path.join(d, '*')):
            sid = os.path.basename(path)
            if sid in live or not SID_RE.match(sid):
                continue
            lines = (read_small(path) or b'').decode('utf-8', 'replace').split('\n')
            if len(lines) >= 2 and lines[1] == self.boot and lines[0] != 'ended':
                write_atomic(path, 'ended\n' + '\n'.join(lines[1:]))
        note = 'ok %d' % n if not bad else 'drift: %s missing in %d of %d session files' % (','.join(missing), bad, n)
        path = os.path.join(self.state, 'mem-monitor', 'contract')
        if first_line(path) != note:
            write_atomic(path, note + '\n')

    def heartbeat(self, now):
        """The time, and whether the last poll read the gauges (doctor.sh warns if not)."""
        read = {True: 'gauges read', False: 'gauges not read'}.get(self.gauges_read, 'gauges not polled yet')
        write_atomic(os.path.join(self.state, 'mem-monitor', 'heartbeat'), '%d\n%s\n' % (now, read))

    def status_copy(self, sid):
        lines = (read_small(os.path.join(self.state, 'session-status', sid)) or b'').decode('utf-8', 'replace').split('\n')
        return {'sid': sid, 'status': lines[0] if lines else '', 'name': lines[2] if len(lines) > 2 else '',
                'cwd': lines[3] if len(lines) > 3 else ''}

    def settings(self):
        """CLAUDE_MEM_MONITOR_PAUSE from the environment, else settings.json env:
        launchd passes the agent no settings.json env."""
        v = os.environ.get('CLAUDE_MEM_MONITOR_PAUSE')
        if v is None:
            raw = read_small(self.o['settings'])
            try:
                env = json.loads(raw.decode('utf-8')).get('env') if raw else None
                v = env.get('CLAUDE_MEM_MONITOR_PAUSE') if isinstance(env, dict) else None
            except (ValueError, AttributeError):
                v = None
        self.pause_on = str(v).strip().lower() != 'off' if v is not None else True

    def prune(self, now):
        """Hourly: expired kill and reboot latches, and boot stamps and status copies 30 days old."""
        if now - self.last_prune < 3600:
            return
        self.last_prune = now
        for path in glob.glob(os.path.join(self.state, 'kill-latch', '*')) + \
                glob.glob(os.path.join(self.state, 'reboot-latch', '*')):
            exp = first_line(path)
            if exp and exp.isdigit() and int(exp) < now:
                try:
                    os.unlink(path)
                except OSError:
                    pass
        for sub in ('boot', 'session-status'):
            for path in glob.glob(os.path.join(self.state, sub, '*')):
                try:
                    if now - os.stat(path).st_mtime > 30 * 86400:
                        os.unlink(path)
                except OSError:
                    pass

    # --- attribution and action -------------------------------------------------
    def attribute(self, top, procs, sess):
        """(named, confirmed, above): the session id to name in the alert, the one to
        latch and pause, or None, and the claude process the parent chain reached, or
        None. Confirmed only when that claude's sessions/<pid>.json names the session.
        The nearest CLAUDE_CODE_SESSION_ID on the way only names one: a process that
        left its tree, or outlived its session, still carries it, and after /clear the
        same claude runs another session. A claude process itself is not attributed:
        it is the session, not its work."""
        if self.claude(top):
            return None, None, None
        env, p, depth = None, top, 0
        while p is not None and depth < 64:
            if p is not top and self.claude(p):
                s = sess.get(p.pid)
                chain = s['sid'] if s else None
                if chain and env in (None, chain):
                    return chain, chain, p
                return env or chain, None, p
            self.proc_args(p)
            if env is None and p.sid:
                env = p.sid
            if p.ppid <= 1:
                break
            p = procs.get(p.ppid)
            depth += 1
        return env, None, None

    def safe_to_stop(self, p):
        """Never a claude process, pid 1, this monitor or its parent; the pid must still
        be the process that was scanned, by its start time."""
        if p.pid <= 1 or p.pid in (os.getpid(), os.getppid()):
            return False
        now = self.os.identity(p.pid)
        if now is None:
            return False
        argv, exe, start = now
        if is_claude(argv, exe) or self.claude(p):
            return False
        return p.start is not None and start == p.start

    def notify(self, msg, cwd):
        """Through hooks/notify.sh, as the Notification hook does."""
        path = os.path.join(self.o['hooks'], 'notify.sh')
        payload = json.dumps({'hook_event_name': 'Notification', 'message': msg, 'cwd': cwd or ''}).encode()
        if not os.path.isfile(path):
            log('no %s: notification not shown' % path)
            return
        env = dict(os.environ)
        if self.o['dry_run']:
            env['CLAUDE_NOTIFY_DRY_RUN'] = '1'
            try:
                r = subprocess.run(['/bin/bash', path], input=payload, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, timeout=20, env=env)
                log('NOTIFY ' + r.stdout.decode('utf-8', 'replace').strip().replace('\n', ' | '))
            except (OSError, subprocess.SubprocessError) as e:
                log('notify.sh failed: %s' % e)
            return
        try:
            c = subprocess.Popen(['/bin/bash', path], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, env=env)
            c.stdin.write(payload)
            c.stdin.close()
            self.children.append(c)
        except OSError as e:
            log('notify.sh failed: %s' % e)

    def alert(self, title, msg):
        """An alert that stays until dismissed. Not waited for: its process, or None."""
        if self.o['dry_run']:
            log('ALERT %s | %s' % (title, msg))
            return None
        if DARWIN:
            cmd = ['osascript', '-e', 'on run argv',
                   '-e', 'display alert (item 1 of argv) message (item 2 of argv) as critical', '-e', 'end run', title, msg]
        else:
            cmd = ['notify-send', '-u', 'critical', '--', title, msg]
        try:
            c = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError as e:
            log('alert failed: %s' % e)
            return None
        self.children.append(c)
        return c

    def save(self, path, text):
        """A state write that cannot stop the alert it follows: a failure is logged."""
        try:
            write_atomic(path, text)
        except (OSError, ValueError) as e:
            log('not written: %s: %s' % (path, e))

    def latch(self, sid, text, now):
        self.save(os.path.join(self.state, 'kill-latch', sid),
                  '%d\nmem-monitor %s\n%s\n' % (now + LATCH_TTL, time.strftime('%Y-%m-%dT%H:%M:%S%z', time.localtime(now)),
                                                one_line(text, TEXT_MAX)))

    def last_alert(self, now, sid, text):
        """The newest ALERTS_KEPT alerts, newest first, three lines each. For tcc-check.sh,
        which quotes the newest that names its own session."""
        path = os.path.join(self.state, 'mem-monitor', 'last-alert')
        old = (read_small(path) or b'').decode('utf-8', 'replace').split('\n')[:3 * (ALERTS_KEPT - 1)]
        old = old[:len(old) // 3 * 3]
        self.save(path, '\n'.join(['%d' % now, sid or '-', one_line(text, TEXT_MAX)] + old) + '\n')

    def pause(self, p):
        """SIGSTOP P. False when it is not paused: the setting, a process never to stop, a refusal."""
        if not self.pause_on or not self.safe_to_stop(p):
            return False
        try:
            os.kill(p.pid, signal.SIGSTOP)
        except OSError as e:
            log('SIGSTOP %d failed: %s' % (p.pid, e))
            return False
        self.stopped.add((p.pid, p.start))
        return True

    def paused_msg(self, sid, new, owner, limit):
        """What is paused in SID now, or '': a process the user resumed, or that ended, is not
        named. Resumed is: seen stopped by an earlier poll, and not now. One that is paging can
        take a while to stop, and is named meanwhile."""
        ps = self.paused[sid] = [p for p in self.paused.get(sid, [])
                                 if (self.os.is_stopped(p.pid) or (p.pid, p.start) not in self.halted)
                                 and (self.os.identity(p.pid) or (0, 0, None))[2] == p.start] + new
        pids = ' '.join(str(p.pid) for p in ps)
        if not ps:
            return ''
        if len(ps) == 1:
            return ('Paused pid %s (%s, %s) with SIGSTOP: it held %.1f GiB, %s. Resume it: kill -CONT %s. '
                    'End it: kill %s. If it is ended, its output is incomplete: discard it.') % (
                        pids, command(ps[0], 120), owner, ps[0].fp / GIB, limit, pids, pids)
        return ('Paused %d processes of %s with SIGSTOP, each holding %s. Resume them: kill -CONT %s. '
                'End them: kill %s. If one is ended, its output is incomplete: discard it. %s') % (
                    len(ps), owner, limit, pids, pids, each(ps))

    def left_msg(self, ps, owner, limit):
        """The session's processes PS that were not paused, or ''."""
        pids = ' '.join(str(p.pid) for p in ps)
        if not ps:
            return ''
        if len(ps) == 1:
            return ('Memory: pid %s holds %.1f GiB, %s. %s, %s. To end it: kill %s. '
                    'Its output is then incomplete: discard it.') % (
                        pids, ps[0].fp / GIB, limit, command(ps[0], 120), owner, pids)
        return ('Memory: %d processes of %s, each holding %s. To end them: kill %s. '
                'Their output is then incomplete: discard it. %s') % (len(ps), owner, limit, pids, each(ps))

    def tell(self, sid, new, ps, s, limit, now):
        """One alert for a session's paused processes, NEW among them: a later pause in the
        episode closes the alert on screen. One notification for PS, not paused. One latch,
        which the model is quoted, for both as they are now."""
        owner = 'session %s (%s)' % (s['name'] or sid[:8], sid[:8])
        paused, left = self.paused_msg(sid, new, owner, limit), self.left_msg(ps, owner, limit)
        if new:
            log('PAUSED ' + paused)
            shown = self.alerts.pop(sid, None)
            if shown is not None and shown.poll() is None:
                shown.terminate()
            self.alerts[sid] = self.alert('Claude Code harness: process paused', paused)
        if any((p.pid, p.start, sid) not in self.told for p in ps):
            log('ALERTED ' + left)
            self.notify(left, s['cwd'])
            self.told.update((p.pid, p.start, sid) for p in ps)
        text = ' '.join(t for t in (paused, left) if t)
        self.last_alert(now, sid, text)
        self.latch(sid, text, now)

    def act(self, g, now):
        """Every process at half of RAM or more, largest first, but one paused already: it keeps
        its memory, so looking only at the largest would hide the next behind it."""
        self.halted.update((p.pid, p.start) for ps in self.paused.values() for p in ps if self.os.is_stopped(p.pid))
        procs = self.processes()
        big = [p for p in procs.values() if p.pid != os.getpid() and p.fp >= g['memsize'] * HALF
               and (p.pid, p.start) not in self.stopped]
        if not big:
            return
        sess, _ = self.sessions()
        live = {s['sid']: s for s in sess.values()}
        limit = 'at least half of the %.0f GiB of RAM, under memory pressure %s' % (
            g['memsize'] / GIB, PRESSURE.get(g['pressure'], g['pressure']))
        paused, left = {}, {}
        # The pauses first: at 8 GiB/s a notification's 300 ms is 2.4 GiB.
        for p in sorted(big, key=lambda p: -p.fp):
            _, sid, _ = self.attribute(p, procs, sess)
            if not sid:
                continue
            if self.pause(p):
                paused.setdefault(sid, []).append(p)
            else:
                left.setdefault(sid, []).append(p)
        for sid in sorted(set(paused) | set(left)):
            new, ps = paused.get(sid, []), left.get(sid, [])
            if new or any((p.pid, p.start, sid) not in self.told for p in ps):
                self.tell(sid, new, ps, live.get(sid) or self.status_copy(sid), limit, now)

    def poll(self, now):
        """True while under pressure, when the next poll comes sooner."""
        g = self.gauges()
        self.gauges_read = bool(g) and all(isinstance(g.get(k), int) for k in GAUGES) and g['memsize'] > 0
        if not self.gauges_read:
            return False
        if g['pressure'] >= 2:
            self.episode = True
            self.act(g, now)
        elif self.episode:
            self.episode = False
            for d in (self.told, self.paused, self.alerts):
                d.clear()
        return self.episode

    def reap(self):
        self.children = [c for c in self.children if c.poll() is None]

    def run(self):
        self.settings()
        log('started: boot %s, pause %s, state %s' % (self.boot, 'on' if self.pause_on else 'off', self.state))
        next_status = 0.0
        polls = self.o['polls']
        while True:
            now = time.time()
            # Each step alone, logged and passed over when it fails (a launchd agent):
            # a status copy that fails every time (a full disk) must not stop the poll.
            try:
                busy = self.poll(now)
            except Exception as e:
                log('poll error: %s: %s' % (type(e).__name__, e))
                busy = False
            if now >= next_status:
                next_status = now + STATUS_EVERY
                for step in (self.settings, self.copy_status, lambda: self.prune(now), lambda: self.heartbeat(now)):
                    try:
                        step()
                    except Exception as e:
                        log('status error: %s: %s' % (type(e).__name__, e))
            self.reap()
            if polls is not None:
                polls -= 1
                if polls <= 0:
                    return 0
            time.sleep(self.o['sleep'] if self.o['sleep'] is not None else (FAST if busy else SLOW))


def bench():
    """The cost of a poll and of a scan, measured here, and this process's size."""
    if not DARWIN:
        print('mem-monitor --bench: macOS only')
        return 2
    d = DarwinOS()
    n = 20000
    t = time.perf_counter()
    for _ in range(n):
        d.int_by_name(b'vm.compressor.pages_compressed')
    per_read = (time.perf_counter() - t) / n * 1e6
    t = time.perf_counter()
    for _ in range(n // 3):
        d.gauges()
    per_poll = (time.perf_counter() - t) / (n // 3) * 1e6
    scans = []
    for _ in range(10):
        t = time.perf_counter()
        procs = d.scan()
        scans.append((time.perf_counter() - t) * 1e3)
    g = d.gauges()
    me = d.footprint(os.getpid())
    print('one sysctlbyname read: %.2f us (mean of %d)' % (per_read, n))
    print('one poll (4 reads): %.2f us' % per_poll)
    print('one scan: %d processes readable of %d, median %.2f ms, max %.2f ms (10 runs)' % (
        len(procs), len(d.pids()), sorted(scans)[5], max(scans)))
    print('this process: footprint %.1f MB, max resident %.1f MB' % (
        (me or 0) / 1e6, resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1e6))
    unread = [k for k in ('compressed', 'limit', 'pressure') if not isinstance(g.get(k), int)]
    if unread or not g['limit']:
        print('compressor: not read (%s)' % ', '.join(unread or ['limit 0']))
        return 1
    print('compressor now: %d of %d pages (%.1f%%), pressure %s, page %d bytes' % (
        g['compressed'], g['limit'], 100.0 * g['compressed'] / g['limit'], g['pressure'], g['pagesize']))
    if not g.get('memsize'):
        print('RAM: not read')
        return 1
    print('RAM %.1f GiB: a session process at %.1f GiB or more is paused under pressure' % (
        g['memsize'] / GIB, g['memsize'] * HALF / GIB))
    return 0


def main(argv):
    home = os.path.expanduser('~')
    here = os.path.dirname(os.path.abspath(__file__))
    o = {'state': os.path.join(home, '.claude', 'state'), 'sessions': os.path.join(home, '.claude', 'sessions'),
         'hooks': os.path.join(here, 'hooks'), 'settings': os.path.join(home, '.claude', 'settings.json'),
         'gauges': None, 'procs': None, 'boot_id': None, 'polls': None, 'sleep': None, 'dry_run': False}
    args = list(argv)
    while args:
        a = args.pop(0)
        if a == '--bench':
            return bench()
        if a == '--once':
            o['polls'] = 1
        elif a == '--dry-run':
            o['dry_run'] = True
        elif a in ('--state', '--sessions', '--hooks', '--settings', '--gauges', '--procs', '--boot-id',
                   '--polls', '--sleep') and args:
            v = args.pop(0)
            k = a[2:].replace('-', '_')
            o[k] = int(v) if k == 'polls' else float(v) if k == 'sleep' else v
        else:
            sys.stderr.write(__doc__)
            return 2
    if not DARWIN and not o['gauges']:
        sys.stderr.write('mem-monitor: macOS only (no compressor to read here)\n')
        return 2
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    return Monitor(o).run()


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))

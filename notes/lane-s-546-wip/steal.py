#!/usr/bin/env python3
"""Run Zig test programs (server mode) test by test: every worker takes the next open test.

steal.py <cwd> <outdir> <workers> <per-test limit s> <binary>... [--only REGEX] [--cmd NAME=SHELL]
"""
import os, re, signal, struct, subprocess, sys, threading, time

EXIT, METADATA, RUN = 0, 4, 5          # std.zig.Client.Message.Tag
T_METADATA, T_RESULTS = 3, 4           # std.zig.Server.Message.Tag

args = sys.argv[1:]
only, cmds = None, []
while '--only' in args:
    i = args.index('--only'); only = re.compile(args[i + 1]); del args[i:i + 2]
while '--cmd' in args:
    i = args.index('--cmd'); cmds.append(args[i + 1].split('=', 1)); del args[i:i + 2]
cwd, out, workers, limit = args[0], args[1], int(args[2]), float(args[3])
bins = args[4:]
os.makedirs(out, exist_ok=True)


class Died(Exception):
    pass


class Program:
    def __init__(self, binary, tag):
        self.errpath = os.path.join(out, 'stderr-%s.log' % tag)
        self.err = open(self.errpath, 'ab')
        self.p = subprocess.Popen([binary, '--listen=-', '--seed=0x1', '--cache-dir=./.zig-cache'], cwd=cwd,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.err, start_new_session=True)

    def send(self, tag, body=b''):
        self.p.stdin.write(struct.pack('<II', tag, len(body)) + body)
        self.p.stdin.flush()

    def exactly(self, n):
        data = b''
        while len(data) < n:
            more = self.p.stdout.read(n - len(data))
            if not more:
                raise Died()
            data += more
        return data

    def receive(self, tag):
        while True:
            got, n = struct.unpack('<II', self.exactly(8))
            body = self.exactly(n)
            if got == tag:
                return body

    def names(self):
        self.send(METADATA)
        body = self.receive(T_METADATA)
        nstr, n = struct.unpack_from('<II', body)
        offsets = struct.unpack_from('<%dI' % n, body, 8)
        strings = body[8 + 8 * n:]
        assert len(strings) == nstr, (len(strings), nstr)
        return [strings[o:strings.index(b'\0', o)].decode() for o in offsets]

    def kill(self):
        try:
            os.killpg(self.p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass

    def close(self):
        try:
            self.send(EXIT)
            self.p.wait(20)
        except Exception:
            self.kill()
            self.p.wait()
        self.err.close()


def weight(name):
    """Longest first, guessed from the name; a wrong guess costs only time."""
    n = name.lower()
    if 'a recovery killed at every event' in n or '#594 unbind on an enabled set' in n:
        return 100
    return 30 * ('at any event' in n or 'every event' in n or 'at each' in n) + 15 * ('power loss' in n or 'power-loss' in n) + 10 * ('kill' in n) \
        + 8 * ('sweep' in n or 'whole or absent' in n) + 3 * ('mutation' in n)


jobs = []
for b in bins:
    p = Program(b, 'list-' + os.path.basename(b))
    names = p.names()
    p.close()
    assert len(set(names)) == len(names), 'two tests with one name in ' + b
    keep = [(i, n) for i, n in enumerate(names) if not only or only.search(n)]
    print('%s: %d tests, %d chosen' % (os.path.basename(b), len(names), len(keep)), flush=True)
    jobs += [(weight(n), b, i, n) for i, n in keep]
jobs += [(1000, None, name, sh) for name, sh in cmds]
jobs.sort(key=lambda j: -j[0])
total = len(jobs)
assert total, 'no test chosen'
lock, results, running, t0 = threading.Lock(), [], {}, time.time()
log = open(os.path.join(out, 'results'), 'w')


def record(status, secs, binary, name, note=''):
    with lock:
        results.append((status, secs, binary, name))
        line = '%s %s %.1fs %s %s%s' % (time.strftime('%H:%M:%S'), status, secs, binary, name, note)
        log.write(line + '\n'); log.flush()
        if status not in ('pass', 'skip'):
            print('%d/%d %s' % (len(results), total, line), flush=True)


def tail(path, start):
    with open(path, 'rb') as f:
        f.seek(start)
        return f.read().decode('utf8', 'replace')[-6000:]


def work(w):
    program, current = None, None
    while True:
        with lock:
            if not jobs:
                break
            # The next test of the program that is running, unless a heavier one waits.
            k = next((k for k, j in enumerate(jobs) if j[1] == current and j[0] >= jobs[0][0]), 0)
            _, b, i, name = jobs.pop(k)
            running[w] = (name if b else i, time.time())
        start = time.time()
        if b is None:
            path = os.path.join(out, 'cmd-%s.log' % i)
            rc = subprocess.call(['bash', '-c', name], cwd=cwd, stdout=open(path, 'wb'), stderr=subprocess.STDOUT)
            record('pass' if rc == 0 else 'FAIL', time.time() - start, 'cmd', i, '' if rc == 0 else ' rc %d, see %s' % (rc, path))
            continue
        if b != current or program is None:
            if program:
                program.close()
            program, current = Program(b, '%s-%d' % (os.path.basename(b), w)), b
        offset = os.path.getsize(program.errpath)
        timed = []
        timer = threading.Timer(limit, lambda p=program: (timed.append(1), p.kill()))
        timer.start()
        try:
            program.send(RUN, struct.pack('<I', i))
            body = program.receive(T_RESULTS)
            index, flags = struct.unpack_from('<IQ', body)
            assert index == i, (index, i)
            status = ('pass', 'FAIL', 'skip', '?')[flags & 3]
            errors, leaks = flags >> 3 & 0x3fffffff, flags >> 33
            if status == 'pass' and (errors or leaks):
                status = 'FAIL(%d logged errors, %d leaks)' % (errors, leaks)
        except (Died, BrokenPipeError):
            program.kill()
            status = 'TIMEOUT' if timed else 'CRASH rc %s' % program.p.wait()
            program.err.close()
        finally:
            timer.cancel()
        if status not in ('pass', 'skip'):
            with open(os.path.join(out, 'failures.log'), 'a') as f:
                f.write('=== %s %s %s\n%s\n' % (status, os.path.basename(b), name, tail(program.errpath, offset)))
        if status == 'TIMEOUT' or status.startswith('CRASH'):
            program = None
        record(status, time.time() - start, os.path.basename(b), name)
    if program:
        program.close()
    with lock:
        running.pop(w, None)


threads = [threading.Thread(target=work, args=(w,)) for w in range(workers)]
for t in threads:
    t.start()
while any(t.is_alive() for t in threads):
    time.sleep(1)
    if int(time.time() - t0) % 60 == 0:
        with lock:
            now = time.time()
            slow = sorted(((now - s, n) for n, s in running.values()), reverse=True)[:3]
            bad = sum(r[0] not in ('pass', 'skip') for r in results)
            with open(os.path.join(out, 'progress'), 'w') as f:
                f.write('%s %d/%d done, %d not passed, %d min; longest running: %s\n' % (time.strftime('%H:%M:%S'), len(results), total, bad, (now - t0) / 60, '; '.join('%ds %s' % (s, n[:90]) for s, n in slow)))
count = {}
for r in results:
    count[r[0]] = count.get(r[0], 0) + 1
print('done: %d of %d tests in %.1f minutes: %s' % (len(results), total, (time.time() - t0) / 60, count))
sys.exit(0 if len(results) == total and set(count) <= {'pass', 'skip'} else 1)

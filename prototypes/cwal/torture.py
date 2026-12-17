#!/usr/bin/env python3
"""Crash, power-loss and concurrency torture for the CWAL prototype.

Every test runs both the CWAL protocol and the plain-WAL baseline. The
baseline uses the same VFS with the protocol off, so its failures show that
the oracle detects torn commits and mixed snapshots.

usage: torture.py [--work DIR] [--jobs N] [--only NAME ...]
"""
import argparse
import concurrent.futures as cf
import os
import random
import re
import shutil
import sqlite3
import subprocess
import sys
import threading
import json
import time
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.environ.get("CWAL_BIN") or os.path.join(HERE, "zig-out", "bin", "cwal")
ROUNDS = 20  # covers explicit, implicit, solo, spill, PASSIVE/RESTART/TRUNCATE


# --split-dirs: member files of N-file sets alternate between the set
# directory and these directories (other filesystems), linked by symlinks.
SPLIT_DIRS = []


def _member_dir(root, d):
    """Where set d keeps its members under split root."""
    return os.path.join(root, os.path.abspath(d).strip("/").replace("/", "_"))


def copyset(src, dst):
    """copytree that gives dst its own copy of symlinked member files."""
    shutil.copytree(src, dst, symlinks=True)
    fresh = set()
    for name in os.listdir(dst):
        link = os.path.join(dst, name)
        if not os.path.islink(link):
            continue
        target = os.readlink(link)
        tdir, base = os.path.split(target)
        ndir = _member_dir(os.path.dirname(tdir), dst)
        if ndir not in fresh:  # drop files a previous run left there
            shutil.rmtree(ndir, ignore_errors=True)
            fresh.add(ndir)
        os.makedirs(ndir, exist_ok=True)
        for f in os.listdir(tdir):
            if f == base or f.startswith(base + "-"):
                shutil.copy2(os.path.join(tdir, f), os.path.join(ndir, f))
        os.unlink(link)
        os.symlink(os.path.join(ndir, base), link)


def rmset(d, ignore_errors=True):
    """rmtree that also removes symlinked member files."""
    if os.path.isdir(d) and not os.path.islink(d):
        for name in os.listdir(d):
            link = os.path.join(d, name)
            if os.path.islink(link):
                shutil.rmtree(os.path.dirname(os.readlink(link)), ignore_errors=True)
    shutil.rmtree(d, ignore_errors=ignore_errors)


def run(args, env=None, timeout=60, input=None):
    e = dict(os.environ)
    for k in ("CWAL_CRASH_AT", "CWAL_POWERLOSS", "CWAL_SEED", "CWAL_TRACE"):
        e.pop(k, None)
    if env:
        e.update({k: str(v) for k, v in env.items()})
    return subprocess.run([BIN] + [str(a) for a in args], env=e, capture_output=True, text=True, timeout=timeout, input=input)


def acks(stdout):
    acked = {"pair": 0, "solo": 0, "solos": 0}
    for m in re.finditer(r"^ack (\w+) (\d+)$", stdout, re.M):
        acked[m.group(1)] = max(acked[m.group(1)], int(m.group(2)))
    return acked


def events(stdout):
    m = re.search(r"events=(\d+)", stdout)
    return int(m.group(1)) if m else None


def check(d, mode, acked, with_recovery=False):
    """Return None or the failure line (and, if asked, the recovery the
    check's open ran: none or rollback)."""
    r = run(["check", d, "--mode", mode, "--acked-pair", acked["pair"], "--acked-solo", acked["solo"], "--acked-solos", acked["solos"]])
    m = re.search(r"recovery=(\w+)", r.stdout)
    rec = m.group(1) if m else "-"
    if r.returncode == 0 and "check ok" in r.stdout:
        err = None
    else:
        line = (r.stdout + r.stderr).strip().splitlines()
        err = line[-1] if line else f"exit {r.returncode}"
    return (err, rec) if with_recovery else err


def reason(msg):
    return re.sub(r"[-\d]+", "#", msg)[:60]


def snap_state(d):
    """The seqlock page's fields, read without opening the set."""
    out = run(["state", d]).stdout
    return {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", out)}


class Progress:
    def __init__(self, label, total):
        self.label, self.total, self.done, self.t0, self.last = label, total, 0, time.time(), 0

    def tick(self):
        self.done += 1
        now = time.time()
        if now - self.last > 5 or self.done == self.total:
            self.last = now
            print(f"  [{self.label}] {self.done}/{self.total} ({now - self.t0:.0f}s)", flush=True)


def parallel(fn, items, jobs, label):
    prog = Progress(label, len(items))
    results = []
    with cf.ThreadPoolExecutor(jobs) as pool:
        for res in pool.map(fn, items):
            prog.tick()
            results.append(res)
    return results


# ---------------------------------------------------------------------------


def crash_matrix(work, tpl, mode, jobs, powerloss_seeds=(None,)):
    """Kill the writer at every fault event (and, with power loss, drop or
    tear unsynced writes), then recover and check."""
    d0 = os.path.join(work, f"full-{mode}")
    rmset(d0, ignore_errors=True)
    copyset(tpl, d0)
    full = run(["writer", d0, "--mode", mode, "--rounds", ROUNDS])
    n = events(full.stdout)
    cases = [(k, seed) for seed in powerloss_seeds for k in range(1, n + 1)]

    def one(case):
        k, seed = case
        d = os.path.join(work, f"c-{mode}-{seed}-{k}")
        rmset(d, ignore_errors=True)
        copyset(tpl, d)
        env = {"CWAL_CRASH_AT": k}
        if seed is not None:
            env.update(CWAL_POWERLOSS=1, CWAL_SEED=seed)
        w = run(["writer", d, "--mode", mode, "--rounds", ROUNDS], env)
        acked = acks(w.stdout)
        # Only recovery tells whether the set was torn, so keep a copy until
        # it has run.
        snap = d + ".crashed"
        rmset(snap, ignore_errors=True)
        copyset(d, snap)
        err, rec = check(d, mode, acked, with_recovery=True)
        rmset(d, ignore_errors=True)
        if rec != "rollback":
            rmset(snap, ignore_errors=True)
            snap = None
        return k, seed, rec, err, snap, acked

    results = parallel(one, cases, jobs, f"{mode} crash{' powerloss' if powerloss_seeds != (None,) else ''}")
    fails = [(k, s, e) for k, s, _, e, _, _ in results if e]
    recoveries = Counter(rec for _, _, rec, _, _, _ in results)
    snaps = [(snap, acked) for _, _, _, _, snap, acked in results if snap]
    return n, len(cases), fails, recoveries, snaps


def recovery_crash(work, snaps, jobs, powerloss_seeds=(None,), cap=40, files=None):
    """Crash recovery itself at every event, once and twice, then check.
    With files, the snapshots are N-file sets and acked is a list of
    (k, txn)."""
    extra = ["--files", files] if files else []
    verify = (lambda d, acked: ncheck(d, files, "cwal", acked)[0]) if files else (lambda d, acked: check(d, "cwal", acked))
    rng = random.Random(7)
    sample = snaps if len(snaps) <= cap else rng.sample(snaps, cap)
    cases = []
    for idx, (snap, acked) in enumerate(sample):
        d = snap + ".probe"
        rmset(d, ignore_errors=True)
        copyset(snap, d)
        m = events(run(["recover", d, "--mode", "cwal"] + extra).stdout) or 0
        rmset(d, ignore_errors=True)
        for j in range(1, m + 1):
            for seed in powerloss_seeds:
                for twice in (False, True):
                    cases.append((idx, snap, acked, j, seed, twice))

    def one(case):
        idx, snap, acked, j, seed, twice = case
        d = f"{snap}.r{j}-{seed}-{int(twice)}"
        rmset(d, ignore_errors=True)
        copyset(snap, d)
        env = {"CWAL_CRASH_AT": j}
        if seed is not None:
            env.update(CWAL_POWERLOSS=1, CWAL_SEED=seed)
        run(["recover", d, "--mode", "cwal"] + extra, env)
        if twice:
            run(["recover", d, "--mode", "cwal"] + extra, env)
        err = verify(d, acked)
        rmset(d, ignore_errors=True)
        return idx, j, seed, twice, err

    results = parallel(one, cases, jobs, "recovery crash")
    return len(sample), len(cases), [r for r in results if r[-1]]


# Readers tests widen the publication window so readers often start inside
# it (with snapshot reads, that exercises sqlite3_snapshot_open).
WINDOW_ENV = dict(os.environ, CWAL_WINDOW_DELAY_US="300")


def concurrent_readers(work, tpl, mode, ckpt):
    """Two reader processes (two threads each) against a live writer.
    ckpt=all includes RESTART/TRUNCATE checkpoints, which wait for readers;
    ckpt=passive keeps the writer committing while readers run."""
    d = os.path.join(work, f"rd-{mode}")
    rmset(d, ignore_errors=True)
    copyset(tpl, d)
    w = subprocess.Popen([BIN, "writer", d, "--mode", mode, "--rounds", "3000", "--delay-us", "200", "--ckpt", ckpt], env=WINDOW_ENV, stdout=subprocess.PIPE, text=True)
    time.sleep(0.1)
    rs = [subprocess.Popen([BIN, "reader", d, "--mode", mode, "--threads", "2", "--duration-ms", "2000", "--gap-us", "300", "--solo-order", "1"], stdout=subprocess.PIPE, text=True) for _ in range(2)]
    outs = [r.communicate()[0] for r in rs]
    wout = w.communicate()[0]
    stats = Counter()
    for o in outs:
        m = re.search(r"reader (.*)$", o, re.M)
        for kv in m.group(1).split():
            k, v = kv.split("=")
            stats[k] += int(v)
    err = check(d, mode, acks(wout))
    return stats, err


def surviving_readers(work, tpl, mode, trials, seed=11):
    """Kill the writer at a random event while reader processes keep
    running; restart a writer while they run; check afterwards."""
    rng = random.Random(seed)
    out = []
    prog = Progress(f"{mode} surviving readers", trials)
    for t in range(trials):
        d = os.path.join(work, f"sv-{mode}-{t}")
        rmset(d, ignore_errors=True)
        copyset(tpl, d)
        # Kill at a random fsync, or (CWAL) at a random phase-two
        # notification: after every member's commit frame is durable and
        # visible to readers, before the window closes.
        tag = "phase-two" if mode == "cwal" and t % 2 else "sync"
        k = rng.randint(5, 60)
        rs = [subprocess.Popen([BIN, "reader", d, "--mode", mode, "--threads", "2", "--duration-ms", "1500", "--gap-us", "100"], stdout=subprocess.PIPE, text=True) for _ in range(2)]
        time.sleep(0.05)
        e = dict(WINDOW_ENV, CWAL_CRASH_AT=str(k), CWAL_CRASH_TAG=tag)
        ckpt = "passive" if t % 4 >= 2 else "all"
        w = subprocess.run([BIN, "writer", d, "--mode", mode, "--rounds", "300", "--delay-us", "300", "--ckpt", ckpt], env=e, capture_output=True, text=True)
        acked = acks(w.stdout)
        crashed = w.returncode == -9
        # Restart a writer while the readers are still running.
        restart_broken = 0
        restarted = False
        deadline = time.time() + 1.0
        while time.time() < deadline:
            w2 = run(["writer", d, "--mode", mode, "--rounds", 12])
            if w2.returncode == 0:
                restarted = True
                a2 = acks(w2.stdout)
                for key in acked:
                    acked[key] = max(acked[key], a2[key])
                break
            if w2.returncode == 3:
                restart_broken += 1
                time.sleep(0.02)
                continue
            break
        stats = Counter()
        for r in rs:
            o = r.communicate()[0]
            m = re.search(r"reader (.*)$", o, re.M)
            for kv in m.group(1).split():
                kk, v = kv.split("=")
                stats[kk] += int(v)
        err = check(d, mode, acked)
        out.append(dict(k=f"{tag}#{k}", crashed=crashed, restarted=restarted, restart_broken=restart_broken, err=err, **stats))
        rmset(d, ignore_errors=True)
        prog.tick()
    return out


def close_checkpoint(work, tpl, mode, n_syncs=40):
    """One reader connection stays open while the writer is killed at each of
    its first fsyncs; the reader then hits Broken (or not), closes as the
    last connection (SQLite checkpoints on close if it can), and we check."""
    fails = []
    prog = Progress(f"{mode} close checkpoint", n_syncs)
    for k in range(1, n_syncs + 1):
        d = os.path.join(work, f"cc-{mode}-{k}")
        rmset(d, ignore_errors=True)
        copyset(tpl, d)
        r = subprocess.Popen([BIN, "reader", d, "--mode", mode, "--threads", "1", "--duration-ms", "400"], stdout=subprocess.PIPE, text=True)
        time.sleep(0.05)
        e = dict(os.environ, CWAL_CRASH_AT=str(k), CWAL_CRASH_TAG="sync")
        w = subprocess.run([BIN, "writer", d, "--mode", mode, "--rounds", "300", "--delay-us", "300"], env=e, capture_output=True, text=True)
        r.communicate()
        err = check(d, mode, acks(w.stdout))
        if err:
            fails.append((k, err))
        rmset(d, ignore_errors=True)
        prog.tick()
    return fails


def checkpoint_race(work, tpl, trials=3):
    """Snapshot opens skip SQLite's shared checkpoint lock and check the
    checkpoint counter instead. Widen the race: the writer pauses inside each
    checkpoint after choosing its end frame and before recording it, and the
    reader pauses inside the skipped lock. One reader thread, so no other
    read mark holds the checkpoint back. Each read then checks that no
    checkpoint recorded an intent to copy past its snapshot."""
    stats = Counter()
    errs = []
    for t in range(trials):
        d = os.path.join(work, f"cr-{t}")
        rmset(d, ignore_errors=True)
        copyset(tpl, d)
        we = dict(WINDOW_ENV, CWAL_CKPT_SCAN_DELAY_US="3000")
        w = subprocess.Popen([BIN, "writer", d, "--mode", "cwal", "--rounds", "3000", "--delay-us", "100", "--ckpt", "passive"], env=we, stdout=subprocess.PIPE, text=True)
        time.sleep(0.1)
        re_ = dict(os.environ, CWAL_CKPT_OPEN_DELAY_US="1000")
        r = subprocess.run([BIN, "reader", d, "--mode", "cwal", "--threads", "1", "--duration-ms", "2500", "--hold-us", "5000"], env=re_, capture_output=True, text=True)
        wout = w.communicate()[0]
        m = re.search(r"reader (.*)$", r.stdout, re.M)
        for kv in m.group(1).split():
            k, v = kv.split("=")
            stats[k] += int(v)
        err = check(d, "cwal", acks(wout))
        if err:
            errs.append(err)
    return stats, errs


def checkpoint_reset(work, tpl, trials=5):
    """A writer killed while it holds an exclusive checkpoint lock leaves
    the checkpoint counter's active count raised, so every later snapshot
    open would take the real lock. The next writer must clear it, also while
    a reader keeps the set open."""
    out = []
    for t in range(trials):
        d = os.path.join(work, f"ck-{t}")
        rmset(d, ignore_errors=True)
        copyset(tpl, d)
        w = run(["writer", d, "--mode", "cwal", "--rounds", ROUNDS], {"CWAL_CRASH_TAG": "ckpt-locked", "CWAL_CRASH_AT": t + 1})
        acked = acks(w.stdout)
        stuck = snap_state(d).get("ckpt_active", 0)
        r = subprocess.Popen([BIN, "reader", d, "--mode", "cwal", "--threads", "2", "--duration-ms", "1500"], stdout=subprocess.PIPE, text=True)
        time.sleep(0.1)
        w2 = subprocess.run([BIN, "writer", d, "--mode", "cwal", "--rounds", "300", "--delay-us", "300", "--ckpt", "passive"], env=WINDOW_ENV, capture_output=True, text=True)
        a2 = acks(w2.stdout)
        for key in acked:
            acked[key] = max(acked[key], a2[key])
        rout = r.communicate()[0]
        stats = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", rout)}
        after = snap_state(d).get("ckpt_active", -1)
        err = check(d, "cwal", acked)
        if w.returncode != -9 or w2.returncode != 0 or r.returncode != 0:
            err = err or f"exit codes writer={w.returncode} writer2={w2.returncode} reader={r.returncode}"
        out.append(dict(crash=t + 1, stuck=stuck, after=after, snapshot_reads=stats.get("snapshot_reads", 0), ckpt_fallbacks=stats.get("ckpt_fallbacks", 0), err=err))
        rmset(d, ignore_errors=True)
    return out


# ---------------------------------------------------------------------------
# N-file sets (nseed/nwriter/nreader/ncheck)
# ---------------------------------------------------------------------------

NFILES = (2, 3, 4, 8, 16, 32)
# Every participating file's commit boundary: frame writes, WAL fsyncs,
# wal-index publication (barriers), and the protocol's own steps.
NTAGS = "write-wal,sync,shm-barrier,commit-hook,gate-acquire,phase-two"
NROUNDS = 20
GUARD_TAGS = "guard-begin,guard-acquired,guard-release,guard-released"
# CWAL_DEBUG=1 makes every process log protocol decisions in the set.
DEBUG_ENV = {"CWAL_DEBUG": os.environ.get("CWAL_DEBUG", "0")}


def nacks(stdout, word="ack"):
    return [(int(k), int(t)) for k, t in re.findall(rf"^{word} (\d+) (\d+)$", stdout, re.M)]


def tagged(stdout):
    m = re.search(r"tagged=(\d+)", stdout)
    return int(m.group(1)) if m else None


def ncheck(d, n, mode, acked, with_recovery=True, failed=()):
    """Return (failure line or None, recovery: none/rollback/-). failed
    lists (k, txn) whose commit returned an error: each may be absent."""
    path = d.rstrip("/") + ".acked"
    with open(path, "w") as f:
        f.writelines(f"{k} {t}\n" for k, t in acked)
    extra = []
    if failed:
        with open(d.rstrip("/") + ".failed", "w") as f:
            f.writelines(f"{k} {t}\n" for k, t in failed)
        extra = ["--failed-file", d.rstrip("/") + ".failed"]
    r = run(["ncheck", d, "--files", n, "--mode", mode, "--acked-file", path] + extra)
    os.unlink(path)
    if failed:
        os.unlink(d.rstrip("/") + ".failed")
    m = re.search(r"recovery=(\w+)", r.stdout)
    rec = m.group(1) if m else "-"
    if r.returncode == 0 and "check ok" in r.stdout:
        return None, rec
    lines = (r.stdout + r.stderr).strip().splitlines()
    return (lines[-1] if lines else f"exit {r.returncode}"), rec


def drop_snaps(snaps):
    """Delete the torn states n_crash_matrix kept (32-file sets fill /tmp)."""
    for snap, _ in snaps:
        rmset(snap, ignore_errors=True)


_template_lock = threading.Lock()


def ntemplate(work, n):
    """A seeded N-file set whose marker tables exist (a writer has opened
    it once), so crash points count only the workload."""
    tpl = os.path.join(work, f"ntpl-{n}")
    with _template_lock:
        if not os.path.isdir(tpl):
            os.makedirs(tpl)
            for i in range(1, n):
                roots = [None] + SPLIT_DIRS
                root = roots[i % len(roots)]
                if root:
                    if i <= len(SPLIT_DIRS):
                        shutil.rmtree(_member_dir(root, tpl), ignore_errors=True)
                    os.makedirs(_member_dir(root, tpl), exist_ok=True)
                    os.symlink(os.path.join(_member_dir(root, tpl), f"s{i}.db"), os.path.join(tpl, f"s{i}.db"))
            run(["nseed", tpl, "--files", n])
            run(["nwriter", tpl, "--files", n, "--rounds", 0])
    return tpl


# What the power-loss model did in n_crash_matrix runs (CWAL_PL_LOG).
PL_TOTALS, _pl_lock = Counter(), threading.Lock()


def pl_collect(log):
    """Add a run's CWAL_PL_LOG lines to PL_TOTALS and delete the log."""
    if not os.path.exists(log):
        return
    with open(log) as f:
        text = f.read()
    os.unlink(log)
    with _pl_lock:
        PL_TOTALS["crashes"] += text.count("pl ")
        for k, v in re.findall(r"(\w+)=(\d+)", text):
            PL_TOTALS[k] += int(v)


def n_crash_matrix(work, n, mode, jobs, powerloss_seeds=(None,), cap=None, writer=("nwriter", NROUNDS), tags=NTAGS):
    """Kill the writer at every commit-boundary event of every participating
    file (sampled down to cap), recover, and check atomicity, the prefix
    property, marker agreement and acknowledged commits. writer is the
    workload command and its round count. tags=None crashes at every event
    of any kind (opens, checkpoints, WAL creation and deletion, closes)."""
    tpl = ntemplate(work, n)
    cmd, rounds = writer
    d0 = os.path.join(work, f"nfull-{cmd}-{n}-{mode}")
    rmset(d0, ignore_errors=True)
    copyset(tpl, d0)
    tag_env = {"CWAL_CRASH_TAG": tags} if tags else {}
    full = run([cmd, d0, "--files", n, "--mode", mode, "--rounds", rounds], tag_env).stdout
    total = tagged(full) if tags else events(full)
    rmset(d0, ignore_errors=True)
    cases = [(t, seed) for seed in powerloss_seeds for t in range(1, total + 1)]
    if cap and len(cases) > cap:
        cases = sorted(random.Random(n).sample(cases, cap))

    def one(case):
        t, seed = case
        d = os.path.join(work, f"nc-{cmd}-{n}-{mode}-{seed}-{t}")
        rmset(d, ignore_errors=True)
        copyset(tpl, d)
        env = dict(tag_env, CWAL_CRASH_AT=t)
        if seed is not None:
            env.update(CWAL_POWERLOSS=1, CWAL_SEED=seed, CWAL_PL_LOG=d + ".pl")
        w = run([cmd, d, "--files", n, "--mode", mode, "--rounds", rounds], env)
        pl_collect(d + ".pl")
        acked = nacks(w.stdout)
        snap = d + ".crashed"
        rmset(snap, ignore_errors=True)
        copyset(d, snap)
        err, rec = ncheck(d, n, mode, acked)
        rmset(d, ignore_errors=True)
        with kept_lock:
            keep = rec == "rollback" and len(kept) < 40
            if keep:
                kept.append(t)
        if not keep:
            rmset(snap, ignore_errors=True)
            snap = None
        return t, seed, rec, err, snap, acked, w.returncode

    # Keep at most 40 torn states for recovery_crash, which samples 8.
    kept, kept_lock = [], threading.Lock()

    label = f"{cmd} {n} files {mode} {'all-event ' if not tags else ''}crash{' powerloss' if powerloss_seeds != (None,) else ''}"
    results = parallel(one, cases, jobs, label)
    fails = [(t, s, e) for t, s, _, e, _, _, _ in results if e]
    recoveries = Counter(rec for _, _, rec, _, _, _, _ in results)
    crashed = sum(rc == -9 for *_, rc in results)
    snaps = [(snap, acked) for _, _, _, _, snap, acked, _ in results if snap]
    return total, len(cases), crashed, fails, recoveries, snaps


def reader_stats(text):
    stats = Counter()
    m = re.search(r"^reader (\w+=.*)$", text, re.M)
    if m:
        for kv in m.group(1).split():
            k, v = kv.split("=")
            stats[k] += int(v)
    return stats


def reader_total(outputs):
    """Sum reader process outputs; min_reads is the minimum over every
    thread, and a process that printed nothing counts as a starved one."""
    total = Counter()
    mins = []
    for text in outputs:
        st = reader_stats(text)
        mins.append(st.pop("min_reads", 0))
        total.update(st)
    total["min_reads"] = min(mins) if mins else 0
    return total


def start_readers(d, n, mode, procs, threads, ms, env=None, extra=()):
    return [subprocess.Popen([BIN, "nreader", d, "--files", str(n), "--mode", mode, "--threads", str(threads), "--duration-ms", str(ms), *extra], env=env, stdout=subprocess.PIPE, text=True) for _ in range(procs)]


def wal_bytes(d):
    return sum(os.path.getsize(os.path.join(d, f)) for f in os.listdir(d) if f.endswith("-wal"))


def n_restart_chain(work, n, seed, runs=15):
    """Reader processes keep the set open while a chain of writers is killed
    at random commit-boundary events and restarted, so most restarts run no
    recovery. Every fifth writer waits until the readers have ended and
    opens the set alone, so recovery runs over what earlier writers left.
    Checkpoints are PASSIVE only: RESTART and TRUNCATE would reset the WAL
    and hide frames a dead writer left behind. Afterwards: every attempted
    marker number was used once, every acknowledged k once, and every
    acknowledged commit survived."""
    rng = random.Random(seed)
    d = os.path.join(work, f"nr-{n}-{seed}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    reader_cmd = [BIN, "nreader", d, "--files", str(n), "--threads", "2", "--duration-ms", "1500", "--gap-us", "100"]
    readers = [subprocess.Popen(reader_cmd, stdout=subprocess.PIPE, text=True) for _ in range(2)]
    stats = Counter()
    tries, acked = [], []
    crashed = broken = 0
    reader_fails = []

    def reap(block=False):
        nonlocal readers
        alive = []
        for r in readers:
            if block or r.poll() is not None:
                text = r.communicate()[0]
                stats.update(reader_stats(text))
                stats["exit_nonzero"] += r.returncode != 0
                if r.returncode != 0:
                    reader_fails.append(text.strip().splitlines()[-1:] or [f"exit {r.returncode}"])
            else:
                alive.append(r)
        readers = alive

    for i in range(runs):
        reap(block=i % 5 == 4)
        if not readers and i % 5 != 4:
            readers = [subprocess.Popen(reader_cmd, stdout=subprocess.PIPE, text=True) for _ in range(2)]
        # A random working set, so later writers often leave untouched a
        # file an earlier one was killed while writing.
        use = rng.randint(2, n)
        env = {}
        if rng.random() < 0.8:
            env = {"CWAL_CRASH_TAG": NTAGS, "CWAL_CRASH_AT": rng.randint(1, 30 * n)}
        deadline = time.time() + 10
        while True:
            w = run(["nwriter", d, "--files", n, "--rounds", 30, "--seed", seed * 1000 + i, "--ckpt", "passive", "--use-files", use], env)
            tries += nacks(w.stdout, "try")
            acked += nacks(w.stdout)
            if w.returncode != 3 or time.time() > deadline:
                break
            broken += 1
            time.sleep(0.02)
        crashed += w.returncode == -9
        if w.returncode not in (0, -9):
            reap(block=True)
            return dict(n=n, seed=seed, err=f"writer exit {w.returncode}: {(w.stdout + w.stderr).strip()[-200:]}", **stats)
    reap(block=True)
    err, _ = ncheck(d, n, "cwal", acked)
    multi = [t for _, t in tries if t > 0]
    dup_txn = len(multi) - len(set(multi))
    ks = [k for k, _ in acked]
    dup_k = len(ks) - len(set(ks))
    if not err and dup_txn:
        err = f"{dup_txn} marker numbers attempted twice"
    if not err and dup_k:
        err = f"{dup_k} acknowledged k values reused"
    if not err and reader_fails:
        err = f"reader failed: {reader_fails[0]}"
    rmset(d, ignore_errors=True)
    return dict(n=n, seed=seed, err=err, crashed=crashed, open_broken=broken, acked=len(acked), **stats)


def n_dangling(work, n, jobs, max_syncs=60):
    """The case the open-time discard exists for. A reader keeps the set
    open; the writer is killed at a WAL fsync, after a file's commit frames
    are written but before they are durable or published; the next writer
    leaves that file untouched (each file in turn); the reader ends and
    recovery runs alone. SQLite's WAL recovery would then accept the dead
    writer's frames unless the second writer dropped them."""
    tpl = ntemplate(work, n)
    d0 = os.path.join(work, f"ndfull-{n}")
    rmset(d0, ignore_errors=True)
    copyset(tpl, d0)
    total = tagged(run(["nwriter", d0, "--files", n, "--rounds", NROUNDS], {"CWAL_CRASH_TAG": "sync"}).stdout)
    rmset(d0, ignore_errors=True)
    cases = [(j, x) for j in range(1, min(total, max_syncs) + 1) for x in range(n)]
    every = (1 << n) - 1

    def one(case):
        j, x = case
        d = os.path.join(work, f"nd-{n}-{j}-{x}")
        rmset(d, ignore_errors=True)
        copyset(tpl, d)
        # The reader sleeps between finding W1 alive and mapping the
        # wal-indexes, so W1 often dies inside that gap (aloneAfterMapping).
        r = subprocess.Popen([BIN, "nreader", d, "--files", str(n), "--threads", "1", "--duration-ms", "700"], env=dict(os.environ, CWAL_ALIVE_DELAY_US="20000", **DEBUG_ENV), stdout=subprocess.PIPE, text=True)
        time.sleep(0.05)
        w1 = run(["nwriter", d, "--files", n, "--rounds", NROUNDS], {"CWAL_CRASH_TAG": "sync", "CWAL_CRASH_AT": j, **DEBUG_ENV})
        w2 = run(["nwriter", d, "--files", n, "--rounds", 6, "--file-mask", every & ~(1 << x), "--seed", j], DEBUG_ENV)
        rout = r.communicate()[0]
        alive = "reader" in rout and r.returncode == 0
        acked = nacks(w1.stdout) + nacks(w2.stdout)
        kept = d + ".before-check"
        rmset(kept, ignore_errors=True)
        copyset(d, kept)
        err, rec = ncheck(d, n, "cwal", acked)
        if not err and w2.returncode not in (0, 3):
            err = f"second writer exit {w2.returncode}"
        if err:
            # Keep the set as the check found it, with both writers' output.
            err = f"{err} (writer exits {w1.returncode}/{w2.returncode}, kept {kept})"
            with open(kept + ".log", "w") as f:
                f.write(f"W1 {w1.returncode}\n{w1.stdout}{w1.stderr}\nW2 {w2.returncode}\n{w2.stdout}{w2.stderr}\nR {r.returncode}\n{rout}")
        else:
            rmset(kept, ignore_errors=True)
        rmset(d, ignore_errors=True)
        return j, x, err, w1.returncode == -9, alive, reader_stats(rout)

    results = parallel(one, cases, jobs, f"{n} files dangling frames")
    stats = Counter()
    for *_, st in results:
        stats.update(st)
    fails = [(j, x, e) for j, x, e, *_ in results if e]
    crashed = sum(c for _, _, _, c, _, _ in results)
    reader_ok = sum(a for _, _, _, _, a, _ in results)
    return total, len(cases), crashed, reader_ok, fails, stats


def n_readers(work, n, mode, ckpt):
    """A live writer with a widened window and 2 reader processes x 2
    threads; every read must see whole transactions and a prefix."""
    d = os.path.join(work, f"nrd-{n}-{mode}-{ckpt}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    w = subprocess.Popen([BIN, "nwriter", d, "--files", str(n), "--mode", mode, "--rounds", "100000", "--delay-us", "200", "--ckpt", ckpt], env=WINDOW_ENV, stdout=subprocess.PIPE, text=True)
    time.sleep(0.1)
    rs = [subprocess.Popen([BIN, "nreader", d, "--files", str(n), "--mode", mode, "--threads", "2", "--duration-ms", "2000", "--gap-us", "300"], stdout=subprocess.PIPE, text=True) for _ in range(2)]
    stats = Counter()
    for r in rs:
        stats.update(reader_stats(r.communicate()[0]))
    w.terminate()
    wout = w.communicate()[0]
    # The writer was stopped (SIGTERM) mid-run: like a crash.
    err, _ = ncheck(d, n, mode, nacks(wout))
    rmset(d, ignore_errors=True)
    return stats, err


# ---------------------------------------------------------------------------
# Concurrency (section 3)
# ---------------------------------------------------------------------------

class Timed:
    """Read a process's stdout on a thread, timestamping each line."""

    def __init__(self, proc):
        self.proc, self.lines = proc, []
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _run(self):
        for line in self.proc.stdout:
            self.lines.append((time.time(), line))

    def finish(self, stop=True):
        if stop:
            self.proc.terminate()
        self.proc.wait()
        self.thread.join()
        return "".join(l for _, l in self.lines)

    def longest_stall(self, t0, t1):
        """The longest time without an acknowledged commit within [t0, t1]."""
        ts = [t0] + [t for t, l in self.lines if l.startswith("ack ") and t0 <= t <= t1] + [t1]
        return max(b - a for a, b in zip(ts, ts[1:]))


READER_SPLIT = {1: (1, 1), 4: (2, 2), 8: (2, 4), 16: (4, 4), 32: (4, 8)}


def reader_scale(work, n, mode, readers, ckpt):
    """A saturating writer (no delay between commits, no widened window) and
    `readers` reader threads split over processes. Reports reads, the
    fewest reads any thread completed (reader starvation) and the writer's
    commit rate (writer starvation)."""
    d = os.path.join(work, f"scale-{n}-{mode}-{readers}-{ckpt}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    procs, threads = READER_SPLIT[readers]
    w = Timed(subprocess.Popen([BIN, "nwriter", d, "--files", str(n), "--mode", mode, "--rounds", "100000000", "--ckpt", ckpt], stdout=subprocess.PIPE, text=True))
    time.sleep(0.1)
    t0 = time.time()
    rs = start_readers(d, n, mode, procs, threads, 2000)
    peak = 0
    while any(r.poll() is None for r in rs):
        peak = max(peak, wal_bytes(d))
        time.sleep(0.05)
    t1 = time.time()
    stats = reader_total([r.communicate()[0] for r in rs])
    wout = w.finish()
    acked = nacks(wout)
    during = sum(1 for t, l in w.lines if l.startswith("ack ") and t0 <= t <= t1)
    stall = w.longest_stall(t0, t1)
    err, _ = ncheck(d, n, mode, acked)
    rmset(d, ignore_errors=True)
    return stats, err, during / (t1 - t0), peak, stall


def competing_writers(work, n, procs, threads, seed, kill):
    """procs writer processes x threads writer threads contend for the
    writer lock for 3 s, each winner running 1-12 rounds and closing; 2
    reader processes x 2 threads read throughout. With kill, one writer
    process is SIGKILLed at a random time and replaced."""
    d = os.path.join(work, f"cw-{n}-{procs}x{threads}-{seed}-{kill}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    rnd = random.Random(seed)
    cmd = lambda ms, s: [BIN, "nwriters", d, "--files", str(n), "--threads", str(threads), "--duration-ms", str(ms), "--seed", str(s)]
    ws = [Timed(subprocess.Popen(cmd(3000, seed * 100 + i), stdout=subprocess.PIPE, text=True)) for i in range(procs)]
    rs = start_readers(d, n, "cwal", 2, 2, 3200)
    killed = 0
    if kill:
        time.sleep(rnd.uniform(0.3, 2.0))
        ws[0].proc.kill()
        killed = 1
        ws.append(Timed(subprocess.Popen(cmd(800, seed * 100 + 99), stdout=subprocess.PIPE, text=True)))
    outs = [w.finish(stop=False) for w in ws]
    stats = reader_total([r.communicate()[0] for r in rs])
    acked = [a for o in outs for a in nacks(o)]
    wst = Counter()
    for o in outs:
        m = re.search(r"^writers (.*)$", o, re.M)
        if m:
            wst.update({k: int(v) for k, v in (kv.split("=") for kv in m.group(1).split())})
    err, _ = ncheck(d, n, "cwal", acked)
    if not err and any(w.proc.returncode not in (0, -9) for w in ws):
        err = f"writer exit codes {[w.proc.returncode for w in ws]}"
    rmset(d, ignore_errors=True)
    return stats, wst, len(acked), killed, err


def long_snapshot(work, n, mode, ckpt):
    """One reader holds a single read transaction 1.5 s (and reads it again)
    while a saturating writer commits and checkpoints; two ordinary reader
    threads keep reading. Reports the WAL's peak and final size."""
    d = os.path.join(work, f"long-{n}-{mode}-{ckpt}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    w = Timed(subprocess.Popen([BIN, "nwriter", d, "--files", str(n), "--mode", mode, "--rounds", "100000000", "--ckpt", ckpt], stdout=subprocess.PIPE, text=True))
    time.sleep(0.1)
    t0 = time.time()
    held = start_readers(d, n, mode, 1, 1, 3000, extra=("--hold-us", "1500000"))
    rs = start_readers(d, n, mode, 1, 2, 3000)
    peak = 0
    while any(r.poll() is None for r in held + rs):
        peak = max(peak, wal_bytes(d))
        time.sleep(0.05)
    hstats = reader_total([r.communicate()[0] for r in held])
    stats = reader_total([r.communicate()[0] for r in rs])
    t1 = time.time()
    # The writer keeps going 0.5 s after the long snapshot ends.
    time.sleep(0.5)
    wout = w.finish()
    final = wal_bytes(d)
    acked = nacks(wout)
    during = sum(1 for t, l in w.lines if l.startswith("ack ") and t0 <= t <= t1)
    stall = w.longest_stall(t0, t1)
    err, _ = ncheck(d, n, mode, acked)
    rmset(d, ignore_errors=True)
    return hstats, stats, err, during / (t1 - t0), stall, peak, final


# Writer-side and reader-side points around the checkpoint counter.
CKPT_POINTS = ("ckpt-pre-inc", "ckpt-locked", "ckpt-pre-dec", "ckpt-post-dec", "open-take", "open-release", "reset-held")


def ckpt_point_race(work, n, point):
    """The checkpoint race test (checkpoint pauses 3 ms after choosing its
    end frame; one reader thread pauses 1 ms inside each skipped lock and
    holds each read 5 ms), with an extra pause at one counter point in
    every process. reset-held runs a chain of short writers instead, so
    writers clear the counter while readers open snapshots."""
    d = os.path.join(work, f"cp-{n}-{point}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    us = 1000 if point.startswith("open") else 3000
    env = dict(WINDOW_ENV, CWAL_CKPT_SCAN_DELAY_US="3000", CWAL_CKPT_OPEN_DELAY_US="1000", CWAL_DELAY_POINTS=f"{point}={us}")
    wcmd = lambda rounds: [BIN, "nwriter", d, "--files", str(n), "--rounds", str(rounds), "--delay-us", "100", "--ckpt", "passive"]
    rs = start_readers(d, n, "cwal", 1, 1, 2500, env, ("--hold-us", "5000")) + start_readers(d, n, "cwal", 1, 2, 2500, env)
    outs = []
    if point == "reset-held":
        while any(r.poll() is None for r in rs):
            outs.append(subprocess.run(wcmd(30), env=env, capture_output=True, text=True).stdout)
    else:
        w = subprocess.Popen(wcmd(3000), env=env, stdout=subprocess.PIPE, text=True)
        time.sleep(2.5)
        w.terminate()
        outs.append(w.communicate()[0])
    stats = reader_total([r.communicate()[0] for r in rs])
    err, _ = ncheck(d, n, "cwal", [a for o in outs for a in nacks(o)])
    active = snap_state(d).get("ckpt_active", -1)
    rmset(d, ignore_errors=True)
    return stats, len(outs), active, err


# Crash points: every counter step, a writer's reset, and wal-index
# publication (a torn wal-index makes the next reader run wal-index
# recovery, which also takes the exclusive checkpoint lock).
KILL_POINTS = (("ckpt-pre-inc", (1, 2, 5)), ("ckpt-locked", (1, 2, 5)), ("ckpt-pre-dec", (1, 2, 5)), ("ckpt-post-dec", (1, 2, 5)), ("ckpt-reset", (1,)), ("shm-barrier", (2, 17, 19, 28, 36, 37)))


def ckpt_kill(work, n, tag, at, fresh):
    """Writer A is killed at a counter point; writer B then opens (pausing
    3 ms while it holds every checkpoint lock before clearing the counter)
    while readers run. Readers either run throughout, or (fresh) start
    together with B on a set no handle has open, so they rebuild the
    wal-indexes (wal-index recovery takes the exclusive checkpoint lock,
    paused 1 ms) while B clears the counter. Afterwards no checkpointer may
    still be counted."""
    d = os.path.join(work, f"ckk-{n}-{tag}-{at}-{fresh}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    env = dict(os.environ, CWAL_DELAY_POINTS="reset-held=3000,ckpt-pre-inc=1000,ckpt-locked=1000")
    # Readers hold each exclusive checkpoint lock (wal-index recovery) 50
    # ms, so B's reset can meet one in progress.
    renv = dict(os.environ, CWAL_DELAY_POINTS="ckpt-pre-inc=1000,ckpt-locked=50000")
    rs = [] if fresh else start_readers(d, n, "cwal", 2, 2, 2500, renv)
    time.sleep(0.05)
    a = run(["nwriter", d, "--files", n, "--rounds", 60, "--delay-us", 300, "--ckpt", "passive"], {"CWAL_CRASH_TAG": tag, "CWAL_CRASH_AT": at})
    stuck = snap_state(d).get("ckpt_active", 0)
    if fresh:
        rs = start_readers(d, n, "cwal", 4, 2, 1500, renv)
        time.sleep(0.005)
    b = subprocess.run([BIN, "nwriter", d, "--files", str(n), "--rounds", "150", "--delay-us", "300", "--ckpt", "passive"], env=env, capture_output=True, text=True)
    stats = reader_total([r.communicate()[0] for r in rs])
    m = re.search(r"reset_waits=(\d+)", b.stdout)
    stats["reset_waits"] = int(m.group(1)) if m else 0
    after = snap_state(d).get("ckpt_active", -1)
    err, _ = ncheck(d, n, "cwal", nacks(a.stdout) + nacks(b.stdout))
    if not err and b.returncode != 0:
        err = f"writer B exit {b.returncode}: {(b.stdout + b.stderr).strip().splitlines()[-1:]}"
    rmset(d, ignore_errors=True)
    return dict(crashed=a.returncode == -9, stuck=stuck, after=after, stats=stats, err=err)


SEM_ROUNDS = 32  # every nsem scenario twice, plus two checkpoints


def n_sem(work, n, mode, seed):
    """The transaction-semantics workload (nsem) with 2 reader processes x
    2 threads holding each read transaction open and re-reading it; then
    check the set and every acknowledged commit."""
    d = os.path.join(work, f"nsem-{n}-{mode}-{seed}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    w = subprocess.Popen([BIN, "nsem", d, "--files", str(n), "--mode", mode, "--rounds", "320", "--delay-us", "3000", "--seed", str(seed)], env=WINDOW_ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    time.sleep(0.05)
    rs = [subprocess.Popen([BIN, "nreader", d, "--files", str(n), "--mode", mode, "--threads", "2", "--duration-ms", "1500", "--gap-us", "300", "--hold-us", "2000"], stdout=subprocess.PIPE, text=True) for _ in range(2)]
    stats = Counter()
    for r in rs:
        stats.update(reader_stats(r.communicate()[0]))
    wout, werr = w.communicate()
    m = re.search(r"^sem ok(.*)$", wout, re.M)
    err = None if m and w.returncode == 0 else ((werr.strip().splitlines() or [f"exit {w.returncode}"])[-1])
    if not err:
        err, _ = ncheck(d, n, mode, nacks(wout))
    rmset(d, ignore_errors=True)
    return stats, err, (m.group(1).strip() if m else "")


# ---------------------------------------------------------------------------
# Crash recovery and durability (section 4)
# ---------------------------------------------------------------------------

# (operation tags, kind, sticky): which operation fails, ENOSPC (full) or
# EIO, and whether every later matching operation fails too.
IOERR_CASES = (
    ("write-wal", "eio", 0), ("write-wal", "eio", 1), ("write-wal", "full", 0), ("write-wal", "full", 1),
    ("sync-wal", "eio", 0), ("sync-wal", "eio", 1), ("write-db", "full", 0), ("sync-db", "eio", 0), ("sync-db", "eio", 1),
    ("truncate", "eio", 0), ("read-wal", "eio", 0), ("read-db", "eio", 0), ("open-wal", "eio", 0),
)
IOERR_ROUNDS = 40


def fail_seen(work, n, mode, tags):
    """How many operations matching tags a fault-free run performs."""
    d = os.path.join(work, f"fs-{n}-{mode}-{tags}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    out = run(["nwriter", d, "--files", n, "--mode", mode, "--rounds", IOERR_ROUNDS], {"CWAL_FAIL_TAG": tags}).stdout
    rmset(d, ignore_errors=True)
    m = re.search(r"fail_seen=(\d+)", out)
    return int(m.group(1)) if m else 0


def ioerr_run(work, n, mode, case, at, crash_at):
    """The writer (power-loss model on, failed commits tolerated) meets an
    injected I/O error at the at-th matching operation; crash_at, if set,
    then crashes it at that commit-boundary event. A failed commit may be
    present or absent, never torn. A fault-free writer then reopens the set
    (recovering it) and must be able to commit; finally every commit either
    writer acknowledged must be there."""
    tags, kind, sticky = case
    d = os.path.join(work, f"io-{n}-{mode}-{tags}-{kind}-{sticky}-{at}-{crash_at}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    env = {"CWAL_FAIL_TAG": tags, "CWAL_FAIL_AT": at, "CWAL_FAIL_STICKY": sticky, "CWAL_FAIL_KIND": kind, "CWAL_POWERLOSS": 1, "CWAL_SEED": at * 31 + (crash_at or 0), "CWAL_PL_LOG": d + ".pl"}
    if crash_at:
        env.update(CWAL_CRASH_TAG=NTAGS, CWAL_CRASH_AT=crash_at)
    w = run(["nwriter", d, "--files", n, "--mode", mode, "--rounds", IOERR_ROUNDS, "--tolerate", 1], env)
    pl_collect(d + ".pl")
    m = re.search(r"failures=(\d+)", w.stdout)
    res = dict(rc=w.returncode, failures=int(m.group(1)) if m else -1, broken=snap_state(d).get("broken", 0))
    # Exit 1 is the driver's own startup query failing on an injected read
    # error (it reads max(k) before the workload): an error exit, not a crash.
    driver_read = w.returncode == 1 and re.search(r"^FAIL (step|prepare) ", w.stdout + w.stderr, re.M)
    if w.returncode not in (0, 2, 3, 4, -9) and not driver_read:
        res["err"] = f"writer exit {w.returncode}: {(w.stdout + w.stderr).strip().splitlines()[-1:]}"
        rmset(d, ignore_errors=True)
        return res
    acked, failed = nacks(w.stdout), nacks(w.stdout, "fail")
    err, res["recovery"] = ncheck(d, n, mode, acked, failed=failed)
    if not err:
        w2 = run(["nwriter", d, "--files", n, "--mode", mode, "--rounds", 10])
        if w2.returncode != 0:
            err = f"next writer exit {w2.returncode}: {(w2.stdout + w2.stderr).strip().splitlines()[-1:]}"
        else:
            err, _ = ncheck(d, n, mode, acked + nacks(w2.stdout), failed=failed)
    res["err"] = err
    rmset(d, ignore_errors=True)
    return res


def ioerr_matrix(work, n, mode, jobs, positions):
    """Every IOERR_CASES case at up to `positions` failure points spread
    over the run, each ending cleanly or crashed at a random event."""
    tpl = ntemplate(work, n)
    d0 = os.path.join(work, f"iofull-{n}-{mode}")
    rmset(d0, ignore_errors=True)
    copyset(tpl, d0)
    total = tagged(run(["nwriter", d0, "--files", n, "--mode", mode, "--rounds", IOERR_ROUNDS], {"CWAL_CRASH_TAG": NTAGS}).stdout)
    rmset(d0, ignore_errors=True)
    rng = random.Random(n * 7 + len(mode))
    cases = []
    for case in IOERR_CASES:
        seen = fail_seen(work, n, mode, case[0])
        if seen == 0:
            continue
        ats = sorted(set(1 + (i * seen) // positions for i in range(positions))) if seen > positions else list(range(1, seen + 1))
        for at in ats:
            for crash in (None, rng.randint(1, total)):
                cases.append((case, at, crash))
    results = parallel(lambda c: (c, ioerr_run(work, n, mode, *c)), cases, jobs, f"{n} files {mode} io errors")
    return results


def ioerr_readers(work, n, case, at):
    """An injected I/O error while 2 reader processes x 2 threads read (no
    power loss: the model is single-process). Readers must never see a
    mixed state, broken or not."""
    tags, kind, sticky = case
    d = os.path.join(work, f"ior-{n}-{tags}-{at}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    env = dict(WINDOW_ENV, CWAL_FAIL_TAG=tags, CWAL_FAIL_AT=str(at), CWAL_FAIL_STICKY=str(sticky), CWAL_FAIL_KIND=kind)
    rs = start_readers(d, n, "cwal", 2, 2, 1500, WINDOW_ENV, ("--allow-gaps", "1"))
    time.sleep(0.05)
    w = subprocess.run([BIN, "nwriter", d, "--files", str(n), "--rounds", "300", "--delay-us", "300", "--tolerate", "1"], env=env, capture_output=True, text=True)
    broken = snap_state(d).get("broken", 0)
    stats = reader_total([r.communicate()[0] for r in rs])
    err, rec = ncheck(d, n, "cwal", nacks(w.stdout), failed=nacks(w.stdout, "fail"))
    rmset(d, ignore_errors=True)
    return dict(stats=stats, rc=w.returncode, broken=broken, failed=len(nacks(w.stdout, "fail")), recovery=rec, err=err)


# A failed single-member commit followed by a commit that read its absence
# (P1 in the multi-writer research). Tables a (member ia) and b (member ib)
# start at 0; t1 sets b = 1 if a = 0, then t2 sets a = 1 if b = 0. Every
# serial history keeps a + b <= 1. (tags, sticky, also): the failing
# operations. A rollback-* tag fails the writer's truncation of its failed
# commit's frames: sticky, with every later matching operation (a dying
# disk); in `also` (CWAL_FAIL_ALSO), once, so later commits can succeed.
SOLO_CASES = (("sync-wal", 0, ""), ("write-wal", 0, ""), ("sync-wal", 0, "rollback-truncate"), ("sync-wal", 0, "rollback-fsync"),
              ("sync-wal,rollback-truncate", 1, ""), ("sync-wal,rollback-fsync", 1, ""))
SOLO_LAYOUTS = ((2, 0, 1), (2, 1, 0), (3, 2, 1))


def _schema(i):
    return "main" if i == 0 else f"m{i}"


def solo_run(work, layout, case, at, end, seed=0):
    """One failure point; the writer then ends (crash: SIGKILL, the page
    cache keeps every write; powerloss: the power-loss model with this
    seed; clean: close). Returns a dict with the writer's results, what
    recovery left and the oracle's verdict (err)."""
    n, ia, ib = layout
    tags, sticky, also = case
    sa, sb = _schema(ia), _schema(ib)
    d = os.path.join(work, f"solo-{n}-{ia}{ib}-{tags}-{sticky}-{also}-{at}-{end}-{seed}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    state = f"!value select (select v from {sa}.a) || ',' || (select v from {sb}.b)"
    setup = [f"create table {sa}.a(id integer primary key, v integer not null)",
             f"create table {sb}.b(id integer primary key, v integer not null)",
             f"insert into {sa}.a values (1, 0)", f"insert into {sb}.b values (1, 0)", state]
    s = run(["nexec", d, "--files", n], input="\n".join(setup) + "\n")
    res = dict(at=at, end=end, seed=seed)
    if "value 0,0" not in s.stdout:
        res["err"] = f"setup: {s.stdout.split()[-2:]}"
        rmset(d, ignore_errors=True)
        return res
    lines = [f"update {sb}.b set v = 1 where id = 1 and v = 0 and (select v from {sa}.a where id = 1) = 0",
             f"update {sa}.a set v = 1 where id = 1 and v = 0 and (select v from {sb}.b where id = 1) = 0",
             state] + ([] if end == "clean" else ["!" + end])
    env = {"CWAL_FAIL_TAG": tags, "CWAL_FAIL_AT": at, "CWAL_FAIL_STICKY": sticky, "CWAL_FAIL_ALSO": also, "CWAL_TRACE": 1}
    if end == "powerloss":
        env.update(CWAL_POWERLOSS=1, CWAL_SEED=seed)
    w = run(["nexec", d, "--files", n], env, input="\n".join(lines) + "\n")
    out = [x for x in w.stdout.splitlines() if x]
    res["injected"] = re.findall(r"^fail \d+ (\S+)$", w.stderr, re.M)
    res["broken"] = snap_state(d).get("broken", 0)
    r1, r2 = (out[0], out[1]) if len(out) >= 2 and not out[0].startswith("open-error") else ("-", "-")
    seen = out[2] if len(out) >= 3 else "-"
    res.update(r1=r1, r2=r2, seen=seen)
    r = run(["nexec", d, "--files", n], input=state + "\n")
    m = re.search(r"^value (\d),(\d)$", r.stdout, re.M)
    rmset(d, ignore_errors=True)
    if not m:
        res["err"] = f"recovery open: {(r.stdout + r.stderr).strip()[-80:]}"
        return res
    a, b = int(m.group(1)), int(m.group(2))
    res["after"] = f"{a},{b}"
    if a + b > 1:
        res["err"] = f"a=1 b=1: t1 {r1}, t2 {r2}, writer saw {seen}"
    elif r1 == "ok" and b != 1:
        res["err"] = "acknowledged t1 lost"
    elif r1 != "ok" and r2 == "ok" and a != 1:
        res["err"] = "acknowledged t2 lost"
    return res


SOLO_ENDS = (("crash", 0), ("clean", 0)) + tuple(("powerloss", s) for s in range(1, 17))


def solo_matrix(work, jobs, max_at=16):
    """Every failure point of every case and layout, crashed, power-lost
    (16 seeds) and clean. A position past the run's last matching operation
    injects nothing and ends that sweep."""
    combos = [(lay, case, end) for lay in SOLO_LAYOUTS for case in SOLO_CASES for end in SOLO_ENDS]

    def sweep(combo):
        lay, case, (end, seed) = combo
        rs = []
        for at in range(1, max_at + 1):
            r = solo_run(work, lay, case, at, end, seed)
            if not r.get("injected") and "err" not in r:
                break
            rs.append(r)
        return combo, rs
    return parallel(sweep, combos, jobs, "solo-commit failures")


# Read dependencies (E2 of the P1 requalification). Each member holds cells
# rd(1) and rd(2) and a log rdlog(tid). One writer runs 4-8 transactions;
# each reads a random set of cells (on any member) and writes cells on one
# member (solo) or 2-3 members (cross), every written cell getting
# tid * 1000000 + digest(values read), and logs its tid on every member it
# writes. The run's history (reads, writes, outcomes) and the recovered
# state go to readdep_check.check: some serial order of the acknowledged
# transactions and any failed ones must explain every read and the state.
# The faults are those of solosync, at every WAL write or sync position.
import readdep_check  # noqa: E402

# E3 adds the window that cannot open (test-only tag "window-open": the
# commit fails after its WAL sync succeeded).
RD_CASES = SOLO_CASES + (("window-open", 0, ""),)
# R2 of the I' campaign: wal-index growth fails after the WAL sync, before
# the wal-index header is written ("shm-map"); an exclusive wal-index lock
# inside a commit is busy, so the WAL does not restart ("shm-lock-commit").
R2_CASES = (("shm-map", 0, ""), ("shm-lock-commit", 0, ""))
# Frames per member after the shm-map prep: 4061, one below the last frame
# the first wal-index page indexes (4062), so the workload's commits grow
# the wal-index.
R2_FILL_ROWS = (4046, 4047)


def rd_prep(n, tags):
    """Writer lines run before the readdep workload (no transaction of the
    oracle's history). shm-map: a filler table on every member, filled in
    one cross-file commit to 4061 WAL frames per member. shm-lock-commit: a
    small cross-file commit, then a passive checkpoint of every member, so
    the next commit on each member tries to restart its WAL."""
    tags = tags.split(",")
    if "shm-map" not in tags and "shm-lock-commit" not in tags:
        return []
    lines = [f"create table {_schema(m)}.fill(id integer primary key, pad blob not null)" for m in range(n)]
    if "shm-map" in tags:
        lines += ["begin"] + [f"!intxn insert into {_schema(m)}.fill(pad) with recursive c(i) as (select 1 union all select i + 1 from c where i < {R2_FILL_ROWS[min(m, 1)]}) select zeroblob(3000) from c"
                              for m in range(n)] + ["!commit"]
    else:
        lines += ["begin"] + [f"!intxn insert into {_schema(m)}.fill(pad) values (zeroblob(10))" for m in range(n)] + ["!commit"]
        lines += [f"pragma {_schema(m)}.wal_checkpoint(passive)" for m in range(n)]
    return lines
RD_LAYOUTS = (2, 3, 8)
RD_WORKLOADS = (1, 2, 3)
RD_REJECTS = os.environ.get("CWAL_RD_REJECTS")


def rd_workload(n, wseed):
    rng = random.Random(1000 * n + wseed)
    cells = [(m, c) for m in range(n) for c in (1, 2)]
    txns = []
    for tid in range(1, rng.randint(4, 8) + 1):
        members = [rng.randrange(n)] if rng.random() < 0.5 else sorted(rng.sample(range(n), rng.randint(2, min(n, 3))))
        writes = []
        for m in members:
            cs = rng.sample((1, 2), rng.randint(1, 2))
            writes += [(m, c) for c in sorted(cs)]
        reads = rng.sample(cells, rng.randint(1, min(4, len(cells))))
        txns.append(dict(tid=tid, members=members, writes=writes, reads=reads))
    return cells, txns


def rd_state_sql(cells):
    return "select " + " || ',' || ".join(f"(select v from {_schema(m)}.rd where id = {c})" for m, c in cells)


def rd_txn_lines(t):
    """The script of one transaction and, per line, what it reports."""
    reads = " || ',' || ".join(f"(select v from {_schema(m)}.rd where id = {c})" for m, c in t["reads"])
    dig = " + ".join(f"((select v from {_schema(m)}.rd where id = {c}) % 1000003) * {readdep_check.DIGEST_PRIMES[i % 16]}"
                     for i, (m, c) in enumerate(t["reads"]))
    lines = [("begin", "begin"), (f"!value select {reads}", "reads"), ("!intxn delete from temp.rdd", "stmt"),
             (f"!intxn insert into temp.rdd select ({dig}) % 1000000", "stmt")]
    for m, c in t["writes"]:
        lines.append((f"!intxn update {_schema(m)}.rd set v = {t['tid']} * 1000000 + (select d from temp.rdd) where id = {c}", "stmt"))
    for m in t["members"]:
        lines.append((f"!intxn insert into {_schema(m)}.rdlog values ({t['tid']})", "stmt"))
    lines += [("!commit", "commit"), ("!rollback", "rollback")]
    return lines


def rd_template(work, n):
    tpl = os.path.join(work, f"rdtpl-{n}")
    base = ntemplate(work, n)  # takes _template_lock itself
    with _template_lock:
        if not os.path.isdir(tpl):
            tmp = tpl + ".tmp"
            rmset(tmp, ignore_errors=True)
            copyset(base, tmp)
            setup = []
            for m in range(n):
                s = _schema(m)
                setup += [f"create table {s}.rd(id integer primary key, v integer not null)",
                          f"create table {s}.rdlog(tid integer primary key)",
                          f"insert into {s}.rd values (1, 0), (2, 0)"]
            r = run(["nexec", tmp, "--files", n], input="\n".join(setup) + "\n")
            if r.stdout.split() != ["ok"] * len(setup):
                raise RuntimeError(f"readdep setup: {r.stdout} {r.stderr[-200:]}")
            os.rename(tmp, tpl)
    return tpl


def rd_run(work, n, wseed, case, at, end, seed=0, readers=False, extra=None, rec_crash=0):
    """`extra`: more writer environment (E3: CWAL_CRASH_TAG and
    CWAL_CRASH_AT at a discard crash point). `rec_crash`: before the final
    reopen, one reopen that crashes at that recovery event (power-lost too
    if `end` is powerloss)."""
    tags, sticky, also = case
    cells, txns = rd_workload(n, wseed)
    xtag = "-".join(f"{v}" for v in (extra or {}).values())
    d = os.path.join(work, f"rd-{n}-{wseed}-{tags}-{sticky}-{also}-{at}-{end}-{seed}-{int(readers)}-{xtag}-{rec_crash}")
    rmset(d, ignore_errors=True)
    copyset(rd_template(work, n), d)
    prep = rd_prep(n, tags)
    script, kinds = ["create temp table rdd(d integer)"] + prep, ["stmt"] + ["prep"] * len(prep)
    owner = [None] * (1 + len(prep))
    for i, t in enumerate(txns):
        for line, kind in rd_txn_lines(t):
            script.append(line)
            kinds.append(kind)
            owner.append(i)
    if end != "clean":
        script.append("!" + end)
        kinds.append("end")
        owner.append(None)
    env = {"CWAL_FAIL_TAG": tags, "CWAL_FAIL_AT": at, "CWAL_FAIL_STICKY": sticky, "CWAL_FAIL_ALSO": also, "CWAL_TRACE": 1}
    if end == "powerloss":
        env.update(CWAL_POWERLOSS=1, CWAL_SEED=seed)
    env.update(extra or {})
    state = rd_state_sql(cells)
    rp = None
    if readers:
        rlines = []
        for _ in range(60):
            rlines += ["!beginread", f"!value {state}", "rollback", "!sleep 1"]
        e = dict(os.environ)
        for k in list(e):
            if k.startswith("CWAL_"):
                e.pop(k)
        rp = subprocess.Popen([BIN, "nexec", d, "--files", str(n), "--role", "reader"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=e)
        rp.stdin.write("\n".join(rlines) + "\n")
        rp.stdin.close()
        time.sleep(0.003)
    w = run(["nexec", d, "--files", n], env, input="\n".join(script) + "\n")
    observations, reader_errs = [], Counter()
    if rp:
        rout, _ = rp.communicate(timeout=60)
        rl = [x for x in rout.splitlines() if x]
        if rl and rl[0].startswith("open-error"):
            reader_errs[rl[0]] += 1
            rl = []
        # Per read: !beginread, !value, rollback. Only a value read inside
        # a snapshot read transaction that began is an observation (after
        # a refused begin, the value is a plain read of each member).
        for k in range(0, len(rl) - 1, 3):
            if rl[k] != "ok":
                reader_errs["begin " + rl[k]] += 1
            elif rl[k + 1].startswith("value "):
                observations.append([int(v) for v in rl[k + 1][6:].split(",")])
            else:
                reader_errs["read " + rl[k + 1]] += 1
    out = [x for x in w.stdout.splitlines() if x]
    res = dict(n=n, wseed=wseed, case=case, at=at, end=end, seed=seed, readers=readers)
    bad_prep = [out[k] for k in range(1, 1 + len(prep)) if k < len(out) and out[k] != "ok"]
    if bad_prep and not (out and out[0].startswith("open-error")):
        res["err"] = f"harness: prep line failed: {bad_prep[:2]}"
    res["injected"] = re.findall(r"^fail (?:\d+|also) (\S+)$", w.stderr, re.M)
    res["open_error"] = bool(out and out[0].startswith("open-error"))
    if res["open_error"]:
        out = []  # the writer never ran a transaction: none may be present
    hist = []
    for i, t in enumerate(txns):
        idx = [k for k in range(len(script)) if owner[k] == i]
        got = {kinds[k]: (out[k] if k < len(out) else None) for k in idx if kinds[k] in ("begin", "reads", "commit")}
        stmts = [out[k] if k < len(out) else None for k in idx if kinds[k] == "stmt"]
        r = got.get("reads")
        reads_seen = [int(v) for v in r[6:].split(",")] if r and r.startswith("value ") else None
        cm = got.get("commit")
        outcome = "ok" if cm == "ok" else ("pending" if cm is None else "error")
        if outcome == "ok" and any(s != "ok" for s in stmts):
            res["err"] = f"harness: t{t['tid']} committed after a failed statement"
        h = dict(t, reads=[list(c) for c in t["reads"]], writes=[list(c) for c in t["writes"]], outcome=outcome, reads_seen=reads_seen,
                 value=readdep_check.written_value(t["tid"], reads_seen) if reads_seen is not None else None)
        hist.append(h)
    res["outcomes"] = "".join(h["outcome"][0] for h in hist)
    res["broken"] = snap_state(d).get("broken", 0)
    res["crashed_at_probe"] = bool(extra) and w.returncode == -9
    if rec_crash:
        renv = {"CWAL_CRASH_AT": rec_crash}
        if end == "powerloss":
            renv.update(CWAL_POWERLOSS=1, CWAL_SEED=seed + 1000)
        rr = run(["nexec", d, "--files", n], renv, input=f"!value {state}\n")
        res["rec_crashed"] = rr.returncode == -9
    q = [f"!value {state}"] + [f"!value select coalesce(group_concat(tid), '') from (select tid from {_schema(m)}.rdlog order by tid)" for m in range(n)]
    r = run(["nexec", d, "--files", n], input="\n".join(q) + "\n")
    vals = [x[6:] for x in r.stdout.splitlines() if x.startswith("value ")]
    rmset(d, ignore_errors=True)
    if len(vals) != n + 1:
        res["err"] = f"recovery open: {(r.stdout + r.stderr).strip()[-120:]}"
        return res
    final = {f"{m}.{c}": int(v) for (m, c), v in zip(cells, vals[0].split(","))}
    logs = {m: [int(x) for x in vals[1 + m].split(",") if x] for m in range(n)}
    history = dict(cells=[list(c) for c in cells], txns=hist, final=final, logs=logs, observations=observations,
                   run=dict(n=n, wseed=wseed, tags=tags, sticky=sticky, also=also, at=at, end=end, seed=seed, readers=readers,
                            injected=res["injected"], writer_stdout=out, reader_errors=dict(reader_errs)))
    verdict, detail = readdep_check.check(history)
    res["ioerr_rule"] = readdep_check.ioerr_rule(history)
    res["reader_errs"] = sum(reader_errs.values())
    res["observations"] = len(observations)
    if verdict != "accept":
        res["err"] = detail
        res["history"] = history
        if RD_REJECTS:
            os.makedirs(RD_REJECTS, exist_ok=True)
            with open(os.path.join(RD_REJECTS, os.path.basename(d) + ".json"), "w") as f:
                json.dump(history, f, indent=1)
    return res


RD_ENDS = SOLO_ENDS


# R2 scripted section: four transactions in a known order, each adding 1
# to a counter on every member it writes (cross: all members; an integer:
# that member), after the rd_prep of the fault. The fault hits the first
# transaction first, so both orders run: a cross-file one first, and a
# solo one first.
R2_ORDERS = {"cross-first": ("cross", 0, "cross", -1), "solo-first": (0, "cross", -1, "cross")}


def r2_members(n, t):
    return list(range(n)) if t == "cross" else [t % n]


def r2_run(work, n, tag, order, at, end, seed):
    """One scripted run: the fault at its `at`-th hit, then the end. Checks
    the recovered set: every member's counter is the sum of the
    transactions present on it; each acknowledged transaction is present;
    each failed one is present on all its members or on none (no torn
    commit); and the failed ones present are a choice the order allows
    (a failed transaction is never present while a later acknowledged one
    that read nothing from it is missing: the acknowledged ones are all
    present)."""
    tpl = os.path.join(work, f"r2tpl-{n}-{tag}")
    base = ntemplate(work, n)
    with _template_lock:
        if not os.path.isdir(tpl):
            tmp = tpl + ".tmp"
            rmset(tmp, ignore_errors=True)
            copyset(base, tmp)
            setup = [f"create table {_schema(m)}.x(id integer primary key, v integer not null)" for m in range(n)]
            setup += [f"insert into {_schema(m)}.x values (1, 0)" for m in range(n)]
            r = run(["nexec", tmp, "--files", n], input="\n".join(setup) + "\n")
            if r.stdout.split() != ["ok"] * len(setup):
                raise RuntimeError(f"r2 setup: {r.stdout} {r.stderr[-200:]}")
            os.rename(tmp, tpl)
    R2_TXNS = R2_ORDERS[order]
    d = os.path.join(work, f"r2-{n}-{tag}-{order}-{at}-{end}-{seed}")
    rmset(d, ignore_errors=True)
    copyset(tpl, d)
    prep = rd_prep(n, tag)
    script = list(prep)
    commit_idx = []
    for t in R2_TXNS:
        script.append("begin")
        for m in r2_members(n, t):
            # Two pages per member (x and the last leaf of fill), so that
            # after the shm-map prep (4061 frames) any first transaction on
            # a member, solo or cross, grows its wal-index.
            script += [f"!intxn update {_schema(m)}.x set v = v + 1", f"!intxn insert into {_schema(m)}.fill(pad) values (zeroblob(10))"]
        script.append("!commit")
        commit_idx.append(len(script) - 1)
    if end != "clean":
        script.append("!" + end)
    env = {"CWAL_FAIL_TAG": tag, "CWAL_FAIL_AT": at, "CWAL_TRACE": 1}
    if end == "powerloss":
        env.update(CWAL_POWERLOSS=1, CWAL_SEED=seed)
    w = run(["nexec", d, "--files", n], env, input="\n".join(script) + "\n")
    out = [x for x in w.stdout.splitlines() if x]
    res = dict(n=n, tag=tag, order=order, at=at, end=end, seed=seed)
    res["injected"] = len(re.findall(r"^fail \d+ " + re.escape(tag) + "$", w.stderr, re.M))
    if any(out[k] != "ok" for k in range(min(len(prep), len(out)))):
        res["err"] = f"harness: prep line failed: {out[:len(prep)]}"
    acked = [k < len(out) and out[k] == "ok" for k in commit_idx]
    failed = [k < len(out) and out[k] != "ok" for k in commit_idx]
    res["acked"], res["failed"] = sum(acked), sum(failed)
    res["broken"] = snap_state(d).get("broken", 0)
    q = "!value select " + " || ',' || ".join(f"(select v from {_schema(m)}.x)" for m in range(n))
    r = run(["nexec", d, "--files", n], input=q + "\n")
    rmset(d, ignore_errors=True)
    v = r.stdout.strip()
    if not v.startswith("value "):
        res["err"] = f"recovery open: {(r.stdout + r.stderr).strip()[-120:]}"
        return res
    final = [int(x) for x in v[6:].split(",")]
    # Transactions that did not return ok (failed or never ran because the
    # process ended) may be present or absent, each as a whole.
    maybe = [i for i in range(len(R2_TXNS)) if not acked[i]]
    fits = []
    for mask in range(1 << len(maybe)):
        present = [acked[i] or (i in maybe and mask >> maybe.index(i) & 1) for i in range(len(R2_TXNS))]
        exp = [sum(1 for i, t in enumerate(R2_TXNS) if present[i] and m in r2_members(n, t)) for m in range(n)]
        if exp == final:
            fits.append(mask)
    res["final"] = final
    if not fits:
        res["torn"] = True
        res["err"] = res.get("err") or f"recovered {final} is no whole-transaction state (acked {acked}, failed {failed})"
    else:
        res["failed_present"] = sum(1 for i in maybe if failed[i] and fits[0] >> maybe.index(i) & 1)
    return res


def r2_matrix(work, jobs, files=RD_LAYOUTS, max_at=16, seeds=4):
    ends = (("clean", 0), ("crash", 0)) + tuple(("powerloss", s) for s in range(1, seeds + 1))
    combos = [(n, case[0], order, end) for n in files for case in R2_CASES for order in R2_ORDERS for end in ends]

    def sweep(combo):
        n, tag, order, (end, seed) = combo
        rs = []
        for at in range(1, max_at + 1):
            r = r2_run(work, n, tag, order, at, end, seed)
            if not r["injected"] and "err" not in r:
                break
            rs.append(r)
        return combo, rs
    return parallel(sweep, combos, jobs, "R2 scripted")


def rd_matrix(work, jobs, files=RD_LAYOUTS, max_at=64, cases=RD_CASES, reader_cases=RD_CASES[:2]):
    """Every failure position of every case, workload and layout, crashed,
    power-lost (16 seeds) or clean; then, with a reader process, the crash
    and clean ends of the one-shot cases. A position past the run's last
    matching operation injects nothing and ends that sweep."""
    combos = [(n, ws, case, end, False) for n in files for ws in RD_WORKLOADS for case in cases for end in RD_ENDS]
    combos += [(n, ws, case, end, True) for n in files if n >= 3 for ws in RD_WORKLOADS for case in reader_cases
               for end in (("crash", 0), ("clean", 0))]

    def sweep(combo):
        n, ws, case, (end, seed), readers = combo
        rs = []
        for at in range(1, max_at + 1):
            r = rd_run(work, n, ws, case, at, end, seed, readers)
            if not r.get("injected") and "err" not in r:
                break
            rs.append(r)
        return combo, rs
    return parallel(sweep, combos, jobs, "read-dependency histories")


# E3: crash points inside the failed-commit discard (probes and events of
# discardFailedCommit / truncateMembers / truncateDurably, tag "rollback").
RD_DISCARD_POINTS = ("rollback-begin", "rollback-locked", "rollback-truncate", "rollback-fsync", "rollback-synced",
                     "rollback-member-done", "rollback-end")


def rd_crash_matrix(work, jobs, files=(3, 8), max_at=64, rec=(0, 1, 2, 3, 5, 8), case=("sync-wal", 0, "")):
    """E3: each solo-sync failure position of each workload (the failed
    member's position varies with the workload: first, middle or last),
    crashed or power-lost (seeds 1-4) at the k-th hit (k = 1, 2, n) of each
    discard crash point; then the same with a crash during the first
    recovery (event k of that reopen); then readers at the crash end. A
    position whose discard never reaches the point ends that sweep."""
    ends = (("crash", 0),) + tuple(("powerloss", s) for s in range(1, 5))
    combos = []
    for n in files:
        for ws in RD_WORKLOADS:
            for pt in RD_DISCARD_POINTS:
                ks = sorted({1, 2, n}) if pt in ("rollback-locked", "rollback-truncate", "rollback-fsync", "rollback-synced",
                                                 "rollback-member-done") else (1, 2)
                for k in ks:
                    for end in ends:
                        for rc in (rec if end[0] == "crash" else (0, 2)):
                            combos.append((n, ws, pt, k, end, rc, False))
                    combos.append((n, ws, pt, k, ("crash", 0), 0, True))

    def sweep(combo):
        n, ws, pt, k, (end, seed), rc, readers = combo
        rs = []
        for at in range(1, max_at + 1):
            r = rd_run(work, n, ws, case, at, end, seed, readers,
                       extra={"CWAL_CRASH_TAG": pt, "CWAL_CRASH_AT": k}, rec_crash=rc)
            if not r.get("injected") and "err" not in r:
                break
            rs.append(r)
        return combo, rs
    return parallel(sweep, combos, jobs, "discard crash points")


# Metadata operations whose durability the power-loss model tracks: file
# creation, deletion and truncation, and the syncs that make them durable.
# The matrix runs 30 rounds so that round 29 is a TRUNCATE checkpoint.
META_TAGS = "open-create,delete,truncate,recover-unlink-shm,sync"

LOCK_SUFFIXES = ("-cwal-gate", "-cwal-alive", "-cwal-writer", "-cwal-live", "-cwal-snap")


def perm_targets(d):
    """One file of each kind in the set: a member database, a WAL, a
    wal-index, each lock file, and the directory itself."""
    names = sorted(os.listdir(d))
    out = [("db", "s1.db")]
    for kind, suffix in (("wal", "-wal"), ("shm", "-shm")):
        hits = [x for x in names if x.endswith(suffix)]
        if hits:
            out.append((kind, hits[0]))
    out += [(suf[1:], "main.db" + suf) for suf in LOCK_SUFFIXES if "main.db" + suf in names]
    return out + [("dir", ".")]


def permissions(work, n, torn, kind, name):
    """Make one file read-only (0444; the directory 0555), then run a
    writer and a reader: each must fail with an error or work correctly,
    never crash or commit a torn transaction. After the permissions are
    restored, every acknowledged commit must be there."""
    d = os.path.join(work, f"perm-{n}-{torn}-{kind}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    env = {"CWAL_CRASH_TAG": NTAGS, "CWAL_CRASH_AT": 150} if torn else {}
    w0 = run(["nwriter", d, "--files", n, "--rounds", NROUNDS], env)
    path = os.path.join(d, name)
    if not os.path.exists(path):
        rmset(d, ignore_errors=True)
        return None
    mode0 = os.stat(path).st_mode & 0o777
    os.chmod(path, 0o555 if kind == "dir" else 0o444)
    try:
        w = run(["nwriter", d, "--files", n, "--rounds", 10, "--tolerate", 1])
        r = run(["nreader", d, "--files", n, "--threads", 2, "--duration-ms", 300])
    finally:
        os.chmod(path, mode0)
    res = dict(writer_rc=w.returncode, acked=len(nacks(w.stdout)), failed=len(nacks(w.stdout, "fail")), reader_rc=r.returncode, stats=reader_stats(r.stdout))
    res["writer_msg"] = (w.stdout + w.stderr).strip().splitlines()[-1:] if w.returncode else []
    err = None
    if w.returncode < 0 or r.returncode < 0:
        err = f"killed by signal: writer {w.returncode} reader {r.returncode}"
    elif res["stats"]["mixed"]:
        err = f"mixed={res['stats']['mixed']}"
    if not err:
        err, res["recovery"] = ncheck(d, n, "cwal", nacks(w0.stdout) + nacks(w.stdout), failed=nacks(w.stdout, "fail"))
    res["err"] = err
    rmset(d, ignore_errors=True)
    return res


def reader_kill(work, n, seed):
    """A writer (checkpointing every 10th round) and 2 surviving reader
    processes x 2 threads run for 2.5 s while 6 victim readers die: 3 crash
    at a random event of their own (inside snapshot opens, checkpoint
    counter steps, wal-index rebuilds), 3 are SIGKILLed at random times.
    Survivors must stay consistent, the writer must keep committing, and
    the next writer must clear any checkpoint count the victims left."""
    d = os.path.join(work, f"rk-{n}-{seed}")
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    rng = random.Random(seed)
    # Passive checkpoints: RESTART and TRUNCATE wait for readers to leave,
    # which 10 busy reader threads delay by seconds with or without kills.
    w = Timed(subprocess.Popen([BIN, "nwriter", d, "--files", str(n), "--rounds", "100000000", "--delay-us", "300", "--ckpt", "passive"], stdout=subprocess.PIPE, text=True))
    time.sleep(0.1)
    t0 = time.time()
    survivors = start_readers(d, n, "cwal", 2, 2, 2500)
    victims = []
    for i in range(3):
        victims += start_readers(d, n, "cwal", 1, 2, 2400, dict(os.environ, CWAL_CRASH_AT=str(rng.randint(1, 3000)), CWAL_CKPT_OPEN_DELAY_US="200"))
    kills = sorted(rng.uniform(0.1, 2.0) for _ in range(3))
    for at in kills:
        time.sleep(max(0, t0 + at - time.time()))
        p = start_readers(d, n, "cwal", 1, 2, 2400)[0]
        time.sleep(rng.uniform(0.01, 0.2))
        p.kill()
        victims.append(p)
    stats = reader_total([r.communicate()[0] for r in survivors])
    t1 = time.time()
    for v in victims:
        v.communicate()
    crashed = sum(v.returncode == -9 for v in victims)
    wout = w.finish()
    stall = w.longest_stall(t0, t1)
    during = sum(1 for t, l in w.lines if l.startswith("ack ") and t0 <= t <= t1)
    left = snap_state(d).get("ckpt_active", -1)
    w2 = run(["nwriter", d, "--files", n, "--rounds", 5])
    after = snap_state(d).get("ckpt_active", -1)
    err, _ = ncheck(d, n, "cwal", nacks(wout) + nacks(w2.stdout))
    if not err and w2.returncode != 0:
        err = f"next writer exit {w2.returncode}"
    rmset(d, ignore_errors=True)
    return dict(stats=stats, crashed=crashed, victims=len(victims), stall=stall, commits=during, left=left, after=after, err=err)


def recovery_chain(work, n, snaps, jobs, chains=3, length=5):
    """From torn states, run recovery `length` times in a row, each crashed
    at a random recovery event (half of the chains with power loss), then
    check."""
    rng = random.Random(n)
    cases = []
    for idx, (snap, acked) in enumerate(snaps):
        d = snap + ".probe"
        rmset(d, ignore_errors=True)
        copyset(snap, d)
        m = events(run(["recover", d, "--mode", "cwal", "--files", n]).stdout) or 0
        rmset(d, ignore_errors=True)
        if m:
            for c in range(chains):
                cases.append((idx, snap, acked, c % 2 == 1, [rng.randint(1, m) for _ in range(length)]))

    def one(case):
        idx, snap, acked, pl, points = case
        d = f"{snap}.chain{idx}-{int(pl)}-{'.'.join(map(str, points))}"
        rmset(d, ignore_errors=True)
        copyset(snap, d)
        for i, j in enumerate(points):
            env = {"CWAL_CRASH_AT": j}
            if pl:
                env.update(CWAL_POWERLOSS=1, CWAL_SEED=i + 1)
            run(["recover", d, "--mode", "cwal", "--files", n], env)
        err, _ = ncheck(d, n, "cwal", acked)
        rmset(d, ignore_errors=True)
        return idx, pl, points, err

    results = parallel(one, cases, jobs, f"{n} files recovery chains")
    return len(cases), [r for r in results if r[-1]]


# --- Section 6: protocol enforcement --------------------------------------

# Statements an application may run on a CWAL handle, and the index of the
# line that must fail (None: nothing must fail). Bypasses either write the
# marker tables, take a member out of WAL/FULL sync, change the attached
# set, or commit across members without markers.
ENF_CROSS = "begin\ninsert into main.x values (1)\ninsert into m1.x values (1)\n"
ENFORCE_CASES = [
    ("marker update", "update m1.cwal_marker set txn = 99999999999, mask = 3 where k = 0", 0),
    ("marker delete", "delete from main.cwal_marker", 0),
    ("marker insert", "insert into main.cwal_marker values (1, 5, 5)", 0),
    ("marker drop", "drop table m2.cwal_marker", 0),
    ("marker alter", "alter table m1.cwal_marker add column z", 0),
    ("trigger on marker", "create temp trigger tm after update on m1.cwal_marker begin insert into m2.x values (9); end", 0),
    ("trigger writes marker", "create temp trigger tw after insert on main.x begin update m1.cwal_marker set txn = 1; end\ninsert into main.x values (8)", 1),
    ("cross via COMMIT", ENF_CROSS + "commit", 3),
    ("cross via END", ENF_CROSS + "end", 3),
    ("cross via RELEASE", "savepoint a\ninsert into main.x values (2)\ninsert into m1.x values (2)\nrelease a", 3),
    ("cross via temp trigger", "create temp trigger tt after insert on main.x begin insert into m1.x values (new.a); end\ninsert into main.x values (3)", 1),
    ("journal_mode=delete", "pragma m1.journal_mode=delete", 0),
    ("journal_mode=memory", "pragma journal_mode=memory", 0),
    ("journal_mode=off", "pragma m2.journal_mode=off", 0),
    ("locking_mode=exclusive", "pragma m1.locking_mode=exclusive", 0),
    ("synchronous=off", "pragma synchronous=off", 0),
    ("synchronous=normal", "pragma m1.synchronous=normal", 0),
    ("writable_schema", "pragma writable_schema=1", 0),
    ("attach", "attach ':memory:' as x9", 0),
    ("detach", "detach m1", 0),
    ("vacuum", "vacuum m1", 0),
    ("vacuum, authorizer removed", "!noauth\nvacuum m1", 1),
    ("cross via !commit (allowed)", ENF_CROSS + "!commit", None),
    ("checkpoint truncate (allowed)", "pragma m1.wal_checkpoint(truncate)", None),
    ("read pragmas (allowed)", "pragma journal_mode\npragma m1.synchronous\npragma locking_mode", None),
]


def enforce_set(work, name, rounds=4):
    d = os.path.join(work, "enf-" + re.sub(r"\W+", "_", name))
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, 3), d)
    acked = nacks(run(["nwriter", d, "--files", 3, "--rounds", rounds]).stdout)
    run(["nexec", d, "--files", 3], input="create table if not exists main.x(a)\ncreate table if not exists m1.x(a)\ncreate table if not exists m2.x(a)\n")
    return d, acked


def enforce_reopen(d, acked):
    """('ok'|'refused'|'TORN', detail): reopen with a writer, then check.
    ncheck matches the newest marker to nwriter's data, so after a cross
    commit of the application's own the writer must make one (6 rounds do)."""
    w = run(["nwriter", d, "--files", 3, "--rounds", 6])
    if w.returncode != 0:
        lines = (w.stdout + w.stderr).strip().splitlines()
        return "refused", lines[-1] if lines else f"exit {w.returncode}"
    err, rec = ncheck(d, 3, "cwal", acked + nacks(w.stdout))
    return ("TORN", err) if err else ("ok", f"recovery={rec}")


def enforce_statements(work, role):
    out = []
    for name, sql, must_fail in ENFORCE_CASES:
        d, acked = enforce_set(work, f"{role}-{name}")
        r = run(["nexec", d, "--files", 3, "--role", role], input=sql + "\n")
        res = r.stdout.split("\n")
        refused = must_fail is None or (must_fail < len(res) and res[must_fail].startswith("err"))
        if role == "reader" and must_fail is None and name.startswith("cross"):
            refused = True  # a reader's commit fails anyway
        outcome, detail = enforce_reopen(d, acked)
        out.append((f"{role} {name}", refused and outcome == "ok", " ".join(r.stdout.split()), outcome, detail))
        rmset(d, ignore_errors=True)
    return out


def plain_sql(path, sql):
    """An ordinary SQLite connection (Python's sqlite3): runs sql, closes."""
    con = sqlite3.connect(path, timeout=2)
    try:
        for s in sql.split(";"):
            if s.strip():
                con.execute(s).fetchall()
        con.commit()
        return "ok"
    except sqlite3.Error as e:
        return f"err {e}"
    finally:
        con.close()


def plain_ckpt_die(paths, mode):
    code = ("import os,sqlite3,sys\n"
            "for p in sys.argv[1:]:\n"
            f"    sqlite3.connect(p).execute('pragma wal_checkpoint({mode})').fetchall()\n"
            "os._exit(0)\n")
    subprocess.run([sys.executable, "-c", code] + paths)
    return "ok"


def plain_ckpt_write_die(path, no_header):
    """An ordinary connection checkpoints everything, writes (SQLite restarts
    the WAL) and dies. With no_header, the old WAL bytes are put back: the
    state of a writer that died after restarting the wal-index but before
    writing the new WAL header."""
    code = ("import os,sqlite3,sys\n"
            "p=sys.argv[1]; c=sqlite3.connect(p); c.execute('pragma wal_checkpoint(full)').fetchall()\n"
            "old=open(p+'-wal','rb').read() if os.path.exists(p+'-wal') else b''\n"
            "c.execute('create table if not exists o(a)'); c.execute('insert into o values (1)'); c.commit()\n"
            "if sys.argv[2]=='1':\n"
            "    f=open(p+'-wal','r+b'); f.write(old); f.truncate(len(old)); f.close()\n"
            "os._exit(0)\n")
    subprocess.run([sys.executable, "-c", code, path, "1" if no_header else "0"])
    return "ok"


def wal_sizes(d):
    """A missing WAL counts as empty: opening a member creates one."""
    return {m: os.path.getsize(os.path.join(d, m + "-wal")) if os.path.exists(os.path.join(d, m + "-wal")) else 0 for m in ENF_MEMBERS}


ENF_MEMBERS = ("main.db", "s1.db", "s2.db")
ENF_OUTSIDERS = [("none (control)", lambda d: "ok")] + \
    [(f"plain open {m}", lambda d, m=m: plain_sql(os.path.join(d, m), "select count(*) from sqlite_schema")) for m in ENF_MEMBERS] + \
    [("plain truncate ckpt, closes", lambda d: [plain_sql(os.path.join(d, m), "pragma wal_checkpoint(truncate)") for m in ENF_MEMBERS][-1]),
     ("plain write s1", lambda d: plain_sql(os.path.join(d, "s1.db"), "create table if not exists o(a); insert into o values (1)"))] + \
    [(f"plain {mode} ckpt, dies", lambda d, mode=mode: plain_ckpt_die([os.path.join(d, m) for m in ENF_MEMBERS], mode)) for mode in ("passive", "full", "restart")] + \
    [("plain ckpt+write s1, dies", lambda d: plain_ckpt_write_die(os.path.join(d, "s1.db"), False)),
     ("plain ckpt+write s1, no header", lambda d: plain_ckpt_write_die(os.path.join(d, "s1.db"), True))] + \
    [("-cwal-snap deleted", lambda d: os.remove(os.path.join(d, "main.db-cwal-snap")) or "ok"),
     ("snap page junk", lambda d: open(os.path.join(d, "main.db-cwal-snap"), "r+b").write(os.urandom(64)) and "ok")] + \
    [(f"{m}-shm deleted", lambda d, m=m: (os.path.exists(os.path.join(d, m + "-shm")) and os.remove(os.path.join(d, m + "-shm"))) or "ok") for m in ENF_MEMBERS]


def enforce_crashed(work, ks):
    """Crash a writer at each write-wal event k (some leave a torn set),
    let each outsider act, reopen. Fails on a silent tear, on a refusal
    where the control (CWAL reopens first) needs no rollback, or on a
    refusal that changed a WAL file (PARTIAL: recovery truncated some
    members before refusing)."""
    out = {}
    for k in ks:
        torn = None
        for oname, act in ENF_OUTSIDERS:
            d, acked = enforce_set(work, f"crash-{k}-{oname}")
            w = run(["nwriter", d, "--files", 3, "--rounds", 6], {"CWAL_CRASH_TAG": "write-wal", "CWAL_CRASH_AT": k})
            acked += nacks(w.stdout)
            if oname.startswith("none"):
                # ncheck opens alone, so it runs (and reports) recovery.
                torn = "recovery=rollback" in run(["ncheck", d, "--files", 3]).stdout
            act(d)
            before = wal_sizes(d)
            outcome, detail = enforce_reopen(d, acked)
            if outcome == "refused" and wal_sizes(d) != before:
                outcome, detail = "PARTIAL", f"{before} -> {wal_sizes(d)}: {detail}"
            if oname.startswith("none") and outcome == "ok":
                outcome = "torn" if torn else "clean"
            o = out.setdefault(oname, Counter())
            o[outcome if outcome not in ("ok", "refused") else f"{outcome} {'torn' if torn else 'clean'}"] += 1
            if outcome in ("TORN", "PARTIAL") or (outcome == "refused" and not torn):
                o.setdefault("examples", []).append(f"k={k} {outcome} {detail}")
            rmset(d, ignore_errors=True)
    return out


def enforce_live(work):
    """Ordinary connections loop over the members while a CWAL writer runs."""
    out = []
    for case, sql in (("read", "select count(*) from sqlite_schema"), ("passive ckpt", "pragma wal_checkpoint(passive)"),
                      ("truncate ckpt", "pragma wal_checkpoint(truncate)"), ("write", "create table if not exists o(a); insert into o values (1)")):
        d, acked = enforce_set(work, f"live-{case}")
        stop, outs = threading.Event(), Counter()

        def loop():
            while not stop.is_set():
                for m in ENF_MEMBERS:
                    outs[plain_sql(os.path.join(d, m), sql)[:3]] += 1
                time.sleep(0.002)
        t = threading.Thread(target=loop)
        t.start()
        w = run(["nwriter", d, "--files", 3, "--rounds", 200, "--delay-us", 200])
        stop.set()
        t.join()
        outcome, detail = enforce_reopen(d, acked + nacks(w.stdout)) if w.returncode == 0 else ("refused", w.stdout[-80:])
        out.append((f"live plain {case}", outcome == "ok", f"writer_exit={w.returncode} plain={dict(outs)}", outcome, detail))
        rmset(d, ignore_errors=True)
    return out


def enforce_journal_and_meta(work):
    out = []
    for m in ENF_MEMBERS:
        d, acked = enforce_set(work, f"jm-{m}")
        r = plain_sql(os.path.join(d, m), "pragma journal_mode=delete")
        outcome, detail = enforce_reopen(d, acked)
        out.append((f"{m} left in delete mode, then opened", outcome == "ok", r, outcome, detail))
    d, acked = enforce_set(work, "jm-held")
    con = sqlite3.connect(os.path.join(d, "s1.db"), isolation_level=None)
    con.execute("pragma journal_mode=delete").fetchall()
    con.execute("begin")
    con.execute("select count(*) from sqlite_schema").fetchall()
    w = run(["nwriter", d, "--files", 3, "--rounds", 2])
    con.execute("commit")
    con.close()
    outcome, detail = enforce_reopen(d, acked)
    out.append(("s1 held open in delete mode", w.returncode != 0 and outcome == "ok", f"writer_exit={w.returncode} while held", outcome, detail))
    d, acked = enforce_set(work, "jm-live")
    rd = subprocess.Popen([BIN, "nexec", d, "--files", "3", "--role", "reader"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    rd.stdin.write("select count(*) from main.cwal_marker\n")
    rd.stdin.flush()
    time.sleep(0.3)
    r = plain_sql(os.path.join(d, "s1.db"), "pragma journal_mode=delete")
    rd.stdin.close()
    rd.wait()
    outcome, detail = enforce_reopen(d, acked)
    out.append(("plain switches s1 to delete under a reader", r.startswith("err") and outcome == "ok", r, outcome, detail))
    for suffix in ("-cwal-gate", "-cwal-alive", "-cwal-writer", "-cwal-live", "-cwal-snap"):
        d, acked = enforce_set(work, f"rm{suffix}")
        os.remove(os.path.join(d, "main.db" + suffix))
        outcome, detail = enforce_reopen(d, acked)
        out.append((f"clean set, {suffix} deleted", outcome == "ok", "", outcome, detail))
    for m in ENF_MEMBERS:
        for what, sql in (("marker row changed", "update cwal_marker set txn = txn + 1000 where k = 0"), ("marker table dropped", "drop table cwal_marker")):
            d, acked = enforce_set(work, f"mk-{m}-{what}")
            r = plain_sql(os.path.join(d, m), sql)
            outcome, detail = enforce_reopen(d, acked)
            out.append((f"{m} {what} by plain conn", outcome != "TORN", r, outcome, detail))
    return out



# ---------------------------------------------------------------------------
# T2: deterministic delay-point tests (R3, no-late-alone, no-cross-flag)
# T3: exclusive member ownership
# ---------------------------------------------------------------------------

def _env(extra=None):
    e = dict(os.environ)
    for k in ("CWAL_CRASH_AT", "CWAL_POWERLOSS", "CWAL_SEED", "CWAL_TRACE"):
        e.pop(k, None)
    e.update({k: str(v) for k, v in (extra or {}).items()})
    return e


def _first_line(p, timeout=20):
    """The first stdout line of process p, or '' after timeout or exit."""
    import select
    ready, _, _ = select.select([p.stdout], [], [], timeout)
    return p.stdout.readline().strip() if ready else ""


def holder(d, n, extra=()):
    """A CWAL reader handle (nexec) that keeps set d open until its stdin
    closes or it is killed. Returns (process, first line: 'ready' or the
    open error)."""
    p = subprocess.Popen([BIN, "nexec", d, "--files", str(n), "--role", "reader", "--ready", "1"] + [str(x) for x in extra],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=_env())
    return p, _first_line(p)


def release(p):
    """Close a holder normally; returns its stdout."""
    out, _ = p.communicate(input="", timeout=30)
    return out


def kill(p):
    p.kill()
    p.communicate(timeout=30)


def paused(args, d, point="open-shared", extra_env=None):
    """Start `cwal args` with a pause at `point`. Returns (process, pause
    file, whether it reached the point)."""
    pf = d.rstrip("/") + ".pause"
    for suf in (".reached", ".go"):
        if os.path.exists(pf + suf):
            os.unlink(pf + suf)
    env = _env({"CWAL_PAUSE_AT": point, "CWAL_PAUSE_FILE": pf, **(extra_env or {})})
    p = subprocess.Popen([BIN] + [str(x) for x in args], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    deadline = time.time() + 20
    while not os.path.exists(pf + ".reached") and p.poll() is None and time.time() < deadline:
        time.sleep(0.002)
    return p, pf, os.path.exists(pf + ".reached")


def go(pf):
    open(pf + ".go", "w").close()


def cross3(k):
    """One transaction over all three members, with markers ($txn)."""
    return "begin\n" + "".join(f"insert into {s}.t values ({k}, $txn, 7, 3, randomblob(300))\n" for s in ("main", "m1", "m2")) + "!commit\n"


def dp_set(work, name, n=3):
    d = os.path.join(work, "dp-" + name)
    rmset(d, ignore_errors=True)
    copyset(ntemplate(work, n), d)
    return d


def torn_under_holder(work, name, probe):
    """Set `name` (3 files) held open by a reader, with transaction 1
    committed and transaction 2's writer killed at crash probe `probe`#1.
    Returns (dir, holder, error or None)."""
    d = dp_set(work, name)
    h, line = holder(d, 3)
    if line != "ready":
        return d, h, f"holder: {line}"
    w0 = run(["nexec", d, "--files", 3], input=cross3(1))
    if w0.returncode != 0 or w0.stdout.split() != ["ok"] * 5:
        return d, h, f"setup commit: {' '.join(w0.stdout.split())}"
    w1 = run(["nexec", d, "--files", 3], input=cross3(2), env={"CWAL_CRASH_TAG": probe, "CWAL_CRASH_AT": 1})
    if w1.returncode != -9:
        return d, h, f"writer not killed at {probe}: exit {w1.returncode}"
    return d, h, None


def debug_log(d):
    path = os.path.join(d, "main.db-cwal-debug")
    if not os.path.exists(path):
        return ""
    with open(path) as f:
        return f.read()


def dp_no_cross_flag(work):
    """A writer killed inside a cross-file window, with another handle
    keeping the set open (so no recovery runs): a new writer must refuse
    (Broken, exit 3), readers must see no mixed state, and recovery after
    the last handle closes must repair the set."""
    d, h, err = torn_under_holder(work, "xflag", "commit-sync-next")
    if err:
        kill(h)
        return False, err
    st = snap_state(d)
    w2 = run(["nwriter", d, "--files", 3, "--rounds", 5])
    rd = run(["nreader", d, "--files", 3, "--threads", 2, "--duration-ms", 300])
    m = re.search(r"mixed=(\d+)", rd.stdout)
    mixed = int(m.group(1)) if m else -1
    release(h)
    cerr, rec = ncheck(d, 3, "cwal", [])
    ok = st.get("seq", 0) % 2 == 1 and st.get("cross") == 1 and w2.returncode == 3 and rd.returncode == 0 and mixed == 0 and cerr is None and rec == "rollback"
    return ok, f"seq={st.get('seq')} cross={st.get('cross')} writer2_exit={w2.returncode} reader_exit={rd.returncode} mixed={mixed} check={cerr or 'ok'} recovery={rec}"


def dp_late_alone(work):
    """The last other handle dies while an opener is between its -alive
    test and SQLite mapping the wal-indexes, with a dead writer's frames on
    main past mxFrame (synced, unpublished). SQLite rebuilds main's
    wal-index and publishes them; the opener must notice it is alone and
    recover, so its reads are never mixed."""
    d, h, err = torn_under_holder(work, "late", "commit-sync-first")
    if err:
        kill(h)
        return False, err
    o, pf, reached = paused(["nreader", d, "--files", 3, "--threads", 1, "--duration-ms", 1500], d, extra_env={"CWAL_DEBUG": 1})
    kill(h)
    go(pf)
    out, _ = o.communicate(timeout=60)
    reads = int((re.search(r"reads=(\d+)", out) or [0, -1])[1])
    mixed = int((re.search(r"mixed=(\d+)", out) or [0, -1])[1])
    late = "alone after mapping" in debug_log(d)
    cerr, rec = ncheck(d, 3, "cwal", [])
    ok = reached and o.returncode == 0 and reads > 0 and mixed == 0 and late and cerr is None
    return ok, f"paused={reached} reader_exit={o.returncode} reads={reads} mixed={mixed} late_alone_path={late} check={cerr or 'ok'} recovery={rec}"


def dp_r3(work, same_process):
    """R3. A dead writer's cross-file commit is published on main (window
    open) and an ordinary connection checkpoints it into main.db. The
    seqlock page is then lost (deleted), so an opener is not refused by the
    open window. The opener reads the wal-index heads, then the last other
    handle dies before SQLite maps them, so SQLite rebuilds main's wal-index
    and forgets the checkpoint. Recovery must still see it (from the heads
    read before mapping) and refuse, changing no WAL. With same_process,
    the opener's process also holds a handle on an unrelated set."""
    name = "r3-proc" if same_process else "r3"
    d, h, err = torn_under_holder(work, name, "commit-sync-next")
    if err:
        kill(h)
        return False, err
    other = dp_set(work, name + "-other", 2) if same_process else None
    code = ("import os,sqlite3,sys\n"
            "r=sqlite3.connect(sys.argv[1]).execute('pragma wal_checkpoint(passive)').fetchone()\n"
            "print(*r, flush=True)\n"
            "os._exit(0)\n")
    ck = subprocess.run([sys.executable, "-c", code, os.path.join(d, "main.db")], capture_output=True, text=True).stdout.split()
    os.remove(os.path.join(d, "main.db-cwal-snap"))
    before = wal_sizes(d)
    args = ["nexec", d, "--files", 3, "--role", "reader", "--ready", 1] + (["--hold", other, "--hold-files", 2] if same_process else [])
    o, pf, reached = paused(args, d, extra_env={"CWAL_DEBUG": 1})
    kill(h)
    go(pf)
    out, _ = o.communicate(input="", timeout=60)
    after = wal_sizes(d)
    log = debug_log(d)
    late = "alone after mapping" in log
    seen = "torn commit already checkpointed" in log
    ckpt_ok = len(ck) == 3 and ck[0] == "0" and int(ck[2]) > 0 and ck[1] == ck[2]
    ok = ckpt_ok and reached and "open-error ProtocolViolation" in out and after == before and late and seen
    if other:
        rmset(other, ignore_errors=True)
    return ok, f"outsider_ckpt={'/'.join(ck)} paused={reached} opener={' '.join(out.split())[:40]} wal_unchanged={after == before} late_alone_path={late} backfill_seen={seen}"


def dp_r6(work, mode):
    """R6. A writer dies inside a cross-file window with no other handle
    open, so the next open is alone and recovers. An ordinary connection
    checkpoints main while that opener is paused:
    - dies: at recover-begin (heads read, no marker read yet); the
      outsider copies the torn commit into main.db and dies without
      closing, so the opener's marker read rebuilds main's wal-index and
      loses nBackfill. Recovery must refuse and change no WAL.
    - open: the same, but the outsider stays open. Recovery must refuse
      and change no WAL.
    - truncate: at recover-truncate (every torn member checked, none
      truncated); the outsider's checkpoint must fail, and recovery must
      roll the set back consistently.
    Truncating main's WAL after a checkpoint of the torn commit would
    leave that commit in main.db only."""
    d = dp_set(work, "r6-" + mode)
    w0 = run(["nexec", d, "--files", 3], input=cross3(1))
    if w0.returncode != 0 or w0.stdout.split() != ["ok"] * 5:
        return False, f"setup commit: {' '.join(w0.stdout.split())}"
    w1 = run(["nexec", d, "--files", 3], input=cross3(2), env={"CWAL_CRASH_TAG": "commit-sync-next", "CWAL_CRASH_AT": 1})
    if w1.returncode != -9:
        return False, f"writer not killed at commit-sync-next: exit {w1.returncode}"
    before = wal_sizes(d)
    point = "recover-truncate" if mode == "truncate" else "recover-begin"
    o, pf, reached = paused(["nexec", d, "--files", 3, "--role", "reader", "--ready", 1], d, point=point, extra_env={"CWAL_DEBUG": 1})
    code = ("import os,sqlite3,sys\n"
            "try:\n"
            "    c=sqlite3.connect(sys.argv[1], timeout=0.2); r=c.execute('pragma wal_checkpoint(passive)').fetchone()\n"
            "except sqlite3.Error as e:\n"
            "    r=('err', str(e).replace(' ', '_'), '-')\n"
            "print(*r, flush=True)\n"
            "if sys.argv[2]=='1': os._exit(0)\n"
            "sys.stdin.read()\n")
    outsider = subprocess.Popen([sys.executable, "-c", code, os.path.join(d, "main.db"), "0" if mode == "open" else "1"],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    ck = outsider.stdout.readline().split()
    if mode != "open":
        outsider.wait(timeout=30)
    go(pf)
    out, _ = o.communicate(input="", timeout=60)
    after = wal_sizes(d)
    if mode == "open":
        outsider.communicate(input="", timeout=30)
    log = debug_log(d)
    reason = ("checkpointed" if "torn commit already checkpointed" in log else
              "locked-out" if "cannot lock out other connections" in log else "-")
    ckpt_done = len(ck) == 3 and ck[0] == "0" and ck[1] != "-" and int(ck[2]) > 0 and ck[1] == ck[2]
    cerr, rec = ncheck(d, 3, "cwal", [])
    if mode == "truncate":
        ok = reached and ck[:1] == ["err"] and out.split()[:1] == ["ready"] and cerr is None and after["main.db"] < before["main.db"]
    else:
        ok = ckpt_done and reached and "open-error ProtocolViolation" in out and after == before and reason != "-"
    return ok, (f"outsider_ckpt={'/'.join(ck)} paused={reached} opener={' '.join(out.split())[:40]} "
                f"wal_unchanged={after == before} wal={before}->{after} refusal={reason} check={cerr or 'ok'} recovery={rec}")


def delay_point_tests(work):
    return [("no-cross-flag: new writer after a dead cross window", *dp_no_cross_flag(work)),
            ("no-late-alone: last holder dies during open", *dp_late_alone(work)),
            ("R3: foreign checkpoint + late alone", *dp_r3(work, False)),
            ("R3: same, opener holds another set", *dp_r3(work, True)),
            ("R6: foreign ckpt during recovery, outsider dies", *dp_r6(work, "dies")),
            ("R6: same, outsider stays open", *dp_r6(work, "open")),
            ("R6: foreign ckpt attempt before truncation", *dp_r6(work, "truncate"))]


def _link_member(d, name, target):
    """Replace member `name` of set d (and its side files) by a symlink."""
    for f in os.listdir(d):
        if f == name or f.startswith(name + "-"):
            os.unlink(os.path.join(d, f))
    os.symlink(target, os.path.join(d, name))


def _unlink_links(d):
    for f in os.listdir(d):
        if os.path.islink(os.path.join(d, f)):
            os.unlink(os.path.join(d, f))


def own_open(d, n, role="reader", extra=()):
    """First stdout line of a one-shot nexec open (stdin empty)."""
    r = run(["nexec", d, "--files", n, "--role", role, "--ready", 1] + list(extra), input="select count(*) from main.t\n")
    return " ".join(r.stdout.split())


def ownership_static(work, da, db, dc):
    rows = []

    def case(name, ok, detail):
        rows.append((name, ok, detail))

    h, line = holder(da, 3)
    before = wal_sizes(da)
    for role in ("reader", "writer"):
        r = own_open(db, 2, role)
        case(f"B ({role}) while A held, other process", line == "ready" and r == "open-error MemberOwned", r)
    r = own_open(da, 2)
    case("A's main with 2 members while A held, other process", r == "open-error MemberOwned", r)
    r = own_open(da, 3)
    case("A again while A held, other process", r == "ready ok", r)
    case("A's WAL files unchanged by the refusals", wal_sizes(da) == before, str(wal_sizes(da)))
    release(h)
    h, line = holder(db, 2)
    r = own_open(da, 3, "writer")
    case("A (writer) while B held, other process", line == "ready" and r == "open-error MemberOwned", r)
    release(h)
    r = own_open(db, 2, extra=["--hold", da, "--hold-files", 3])
    case("B while A held, same process", r == "open-error MemberOwned", r)
    r = own_open(da, 3, extra=["--hold", db, "--hold-files", 2])
    case("A while B held, same process", r == "open-error MemberOwned", r)
    r = own_open(da, 2, extra=["--hold", da, "--hold-files", 3])
    case("A's main with 2 members while A held, same process", r == "open-error MemberOwned", r)
    r = own_open(da, 3, extra=["--hold", da, "--hold-files", 3])
    case("A twice in one process", r == "ready ok", r)
    h, line = holder(da, 3)
    kill(h)
    r = own_open(db, 2)
    case("B after A's holder was killed", line == "ready" and r == "ready ok", r)
    r = own_open(da, 3)
    case("A after B closed", r == "ready ok", r)
    r = own_open(dc, 2)
    case("set listing one file twice (symlink)", r == "open-error ProtocolViolation", r)
    for d, n in ((da, 3), (db, 2)):
        cerr, _ = ncheck(d, n, "cwal", [])
        case(f"{os.path.basename(d)} intact afterwards", cerr is None, cerr or "check ok")
    return rows


def ownership_race(work, d1, n1, d2, n2, procs=2, threads=2, ms=2000):
    """procs processes of `threads` threads open and close set 1 or set 2
    at random. Returns (overlapping intervals, opened, refused, errors)."""
    ps = [subprocess.Popen([BIN, "nown", d1, "--files", str(n1), "--dir-b", d2, "--files-b", str(n2), "--threads", str(threads), "--duration-ms", str(ms), "--hold-us", "500", "--gap-us", "2000"],
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=_env()) for _ in range(procs)]
    intervals, totals, samples = [], Counter(), []
    for p in ps:
        out, err = p.communicate(timeout=ms / 1000 + 60)
        for line in out.splitlines():
            f = line.split()
            if len(f) == 3 and f[0] in ("A", "B"):
                intervals.append((int(f[1]), int(f[2]), f[0]))
            elif line.startswith("own "):
                totals.update({k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", line)})
            elif line.startswith("open-error"):
                samples.append(line)
        if p.returncode != 0:
            totals["errors"] += 1
            samples.append(f"exit {p.returncode}: {err.strip()[-80:]}")
    intervals.sort()
    end = {"A": 0, "B": 0}
    overlaps = 0
    for s, e, k in intervals:
        if end["B" if k == "A" else "A"] > s:
            overlaps += 1
        end[k] = max(end[k], e)
    return overlaps, totals, samples


def ownership_tests(work):
    da = dp_set(work, "own-a", 3)
    db = dp_set(work, "own-b", 2)
    _link_member(db, "s1.db", os.path.join(da, "s2.db"))
    dc = dp_set(work, "own-c", 2)
    _link_member(dc, "s1.db", os.path.join(dc, "main.db"))
    rows = ownership_static(work, da, db, dc)
    for label, (d1, n1, d2, n2) in (("race: A vs B (shared member via symlink)", (da, 3, db, 2)),
                                    ("race: A vs A's main with 2 members", (da, 3, da, 2))):
        overlaps, t, samples = ownership_race(work, d1, n1, d2, n2)
        ok = overlaps == 0 and t["errors"] == 0 and t["opened_a"] > 0 and t["opened_b"] > 0 and t["refused"] > 0
        rows.append((label, ok, f"overlaps={overlaps} opened_a={t['opened_a']} opened_b={t['opened_b']} refused={t['refused']} errors={t['errors']} {' '.join(samples[:2])}"))
    _unlink_links(db)
    _unlink_links(dc)
    return rows + ownership_hardlinks(work) + ownership_bind(work)


def _hardlink_member(d, name, target):
    """Replace member `name` of set d (and its side files) by a hard link."""
    for f in os.listdir(d):
        if f == name or f.startswith(name + "-"):
            os.unlink(os.path.join(d, f))
    os.link(target, os.path.join(d, name))


def ownership_hardlinks(work):
    """T7: a hard link gives a member a second name, with its own -wal,
    -shm and -cwal-* files. Every set that reaches a linked member is
    refused while the link exists."""
    rows = []

    def case(name, ok, detail):
        rows.append(("hard link: " + name, ok, detail))

    dh = dp_set(work, "hl-twice", 2)
    _hardlink_member(dh, "s1.db", os.path.join(dh, "main.db"))
    r = own_open(dh, 2)
    case("one file twice in one set", r == "open-error ProtocolViolation", r)
    da = dp_set(work, "hl-a", 3)
    db = dp_set(work, "hl-b", 2)
    h, line = holder(da, 3)
    before = wal_sizes(da)
    _hardlink_member(db, "s1.db", os.path.join(da, "s2.db"))
    for role in ("reader", "writer"):
        r = own_open(db, 2, role)
        case(f"B ({role}) with A's member while A held", line == "ready" and r == "open-error MemberOwned", r)
    r = own_open(da, 3)
    case("A again while A held and the link exists", r == "open-error MemberOwned", r)
    case("A's WAL files unchanged, no WAL under the link's name", wal_sizes(da) == before and not os.path.exists(os.path.join(db, "s1.db-wal")), str(wal_sizes(da)))
    release(h)
    r = own_open(da, 3)
    case("A alone while the link exists", r == "open-error MemberOwned", r)
    os.unlink(os.path.join(db, "s1.db"))
    r = own_open(da, 3)
    case("A after the link is removed", r == "ready ok", r)
    cerr, _ = ncheck(da, 3, "cwal", [])
    case("A intact afterwards", cerr is None, cerr or "check ok")
    return rows


def ownership_bind(work):
    """T7: a bind mount of a member directory gives its files a second path.
    Runs the cases in an unprivileged user and mount namespace (unshare -rm);
    reports them as skipped, with the reason, where that is not allowed."""
    probe = subprocess.run(["unshare", "-rm", "true"], capture_output=True, text=True)
    if probe.returncode != 0:
        why = (probe.stderr.strip() or f"exit {probe.returncode}")[-120:]
        return [("bind mount: all cases", None, f"SKIPPED: unshare -rm failed: {why}")]
    p = subprocess.run(["unshare", "-rm", sys.executable, "-u", os.path.abspath(__file__), "--work", work, "--bind-child"],
                       capture_output=True, text=True, timeout=600, env=_env())
    rows = []
    for line in p.stdout.splitlines():
        if line.startswith("ROW\t"):
            _, name, ok, detail = line.split("\t", 3)
            rows.append(("bind mount: " + name, ok == "1", detail))
    if p.returncode != 0 or not rows:
        rows.append(("bind mount: child", False, f"exit {p.returncode}: {p.stderr.strip()[-160:]}"))
    return rows


def ownership_bind_child(work):
    """Inside the namespace: M is a bind mount of set A's directory."""
    da = dp_set(work, "bind-a", 3)
    m = os.path.join(work, "dp-bind-mnt")
    os.makedirs(m, exist_ok=True)
    subprocess.run(["mount", "--bind", da, m], check=True)
    rows = []

    def case(name, ok, detail):
        rows.append((name, ok, detail))

    # One set naming A's s2 through both paths; B naming it through M.
    dt = dp_set(work, "bind-twice", 3)
    _link_member(dt, "s1.db", os.path.join(da, "s2.db"))
    _link_member(dt, "s2.db", os.path.join(m, "s2.db"))
    db = dp_set(work, "bind-b", 2)
    _link_member(db, "s1.db", os.path.join(m, "s2.db"))
    case("same inode under both paths", os.stat(os.path.join(da, "s2.db")).st_ino == os.stat(os.path.join(m, "s2.db")).st_ino, "")
    r = own_open(dt, 3)
    case("one file twice in one set", r == "open-error ProtocolViolation", r)
    h, line = holder(da, 3)
    before = wal_sizes(da)
    r = own_open(m, 3)
    case("A through M while A held, other process", line == "ready" and r == "open-error MemberOwned", r)
    r = own_open(db, 2, "writer")
    case("B with A's member through M while A held", r == "open-error MemberOwned", r)
    case("A's WAL files unchanged by the refusals", wal_sizes(da) == before, str(wal_sizes(da)))
    release(h)
    r = own_open(m, 3, extra=["--hold", da, "--hold-files", 3])
    case("A through M while A held, same process", r == "open-error MemberOwned", r)
    r = own_open(db, 2, extra=["--hold", da, "--hold-files", 3])
    case("B through M while A held, same process", r == "open-error MemberOwned", r)
    r = own_open(m, 3)
    case("A through M alone", r == "ready ok", r)
    r = own_open(db, 2)
    case("B alone after A closed", r == "ready ok", r)
    cerr, _ = ncheck(da, 3, "cwal", [])
    case("A intact afterwards", cerr is None, cerr or "check ok")
    for name, ok, detail in rows:
        print(f"ROW\t{name}\t{int(bool(ok))}\t{' '.join(str(detail).split())}", flush=True)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", default=os.environ.get("CWAL_WORK", "/tmp/cwal-torture"))
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--only", nargs="*")
    ap.add_argument("--powerloss-seeds", type=int, default=3)
    ap.add_argument("--survivor-trials", type=int, default=20)
    ap.add_argument("--files", type=int, nargs="*", default=list(NFILES))
    ap.add_argument("--ncap", type=int, default=3000, help="max crash points per file count")
    ap.add_argument("--restart-seeds", type=int, default=4)
    ap.add_argument("--io-positions", type=int, default=12, help="failure points per I/O error case")
    ap.add_argument("--allcap", type=int, default=4000, help="max crash points per all-event matrix")
    ap.add_argument("--split-dirs", nargs="*", default=[], help="put N-file set members on these directories too (other filesystems)")
    ap.add_argument("--bind-child", action="store_true", help=argparse.SUPPRESS)
    a = ap.parse_args()
    if a.bind_child:
        # Run by ownership_bind inside `unshare -rm`, on its work directory.
        ownership_bind_child(a.work)
        return
    SPLIT_DIRS.extend(os.path.abspath(x) for x in a.split_dirs)
    rmset(a.work, ignore_errors=True)
    os.makedirs(a.work)
    tpl = os.path.join(a.work, "tpl")
    os.makedirs(tpl)
    run(["seed", tpl])
    want = lambda name: not a.only or name in a.only
    failed = False
    pl = tuple(range(1, a.powerloss_seeds + 1))

    if want("crash"):
        print("== process crash at every writer event", flush=True)
        snaps = {}
        for mode in ("plain", "cwal"):
            n, total, fails, recoveries, s = crash_matrix(a.work, tpl, mode, a.jobs)
            snaps[mode] = s
            print(f"{mode}: events={n} runs={total} failures={len(fails)} recoveries={dict(recoveries)}")
            for r, cnt in Counter(reason(e) for _, _, e in fails).most_common(5):
                print(f"    {cnt:5d}  {r}")
            failed |= mode == "cwal" and bool(fails)
        if want("recovery"):
            print("== crash during recovery (every recovery event, once and twice)", flush=True)
            n, total, fails = recovery_crash(a.work, snaps["cwal"], a.jobs)
            print(f"cwal: torn states={n} runs={total} failures={len(fails)}")
            for f in fails[:5]:
                print("    ", f)
            failed |= bool(fails)

    if want("powerloss"):
        print(f"== power loss at every writer event, {len(pl)} seeds (unsynced writes dropped or torn)", flush=True)
        snaps = []
        for mode in ("plain", "cwal"):
            n, total, fails, recoveries, s = crash_matrix(a.work, tpl, mode, a.jobs, pl)
            if mode == "cwal":
                snaps = s
            print(f"{mode}: events={n} runs={total} failures={len(fails)} recoveries={dict(recoveries)}")
            for r, cnt in Counter(reason(e) for _, _, e in fails).most_common(5):
                print(f"    {cnt:5d}  {r}")
            failed |= mode == "cwal" and bool(fails)
        print("== power loss during recovery", flush=True)
        n, total, fails = recovery_crash(a.work, snaps, a.jobs, pl, cap=20)
        print(f"cwal: torn states={n} runs={total} failures={len(fails)}")
        for f in fails[:5]:
            print("    ", f)
        failed |= bool(fails)

    if want("readers"):
        print("== concurrent snapshots: writer + 2 reader processes x 2 threads", flush=True)
        for ckpt in ("all", "passive"):
            for mode in ("plain", "cwal"):
                stats, err = concurrent_readers(a.work, tpl, mode, ckpt)
                print(f"{mode} ckpt={ckpt}: {dict(stats)} check={'ok' if not err else err}")
                failed |= mode == "cwal" and (stats["mixed"] != 0 or stats["ckpt_violations"] != 0 or bool(err))

    if want("survivors"):
        print("== writer killed while reader processes keep running", flush=True)
        for mode in ("plain", "cwal"):
            res = surviving_readers(a.work, tpl, mode, a.survivor_trials)
            agg = Counter()
            for r in res:
                for k in ("reads", "mixed", "broken", "ckpt_denied", "restart_broken", "snapshot_reads", "seq_retries", "snapshot_waits", "admission_waits", "ckpt_races", "ckpt_violations"):
                    agg[k] += r.get(k, 0)
            errs = [r for r in res if r["err"]]
            print(f"{mode}: trials={len(res)} crashed={sum(r['crashed'] for r in res)} restarted={sum(r['restarted'] for r in res)} {dict(agg)} check_failures={len(errs)}")
            for r in errs[:3]:
                print("    ", r["k"], r["err"])
            failed |= mode == "cwal" and (agg["mixed"] != 0 or agg["ckpt_violations"] != 0 or bool(errs))

    if want("ckptrace"):
        print("== checkpoint starts during a snapshot open (widened race)", flush=True)
        stats, errs = checkpoint_race(a.work, tpl)
        print(f"cwal: {dict(stats)} check_failures={len(errs)}")
        failed |= stats["ckpt_violations"] != 0 or stats["mixed"] != 0 or bool(errs) or (stats["ckpt_races"] == 0 and os.environ.get("CWAL_MUTATE") != "no-ckpt-skip")

    if want("ckptreset"):
        print("== writer killed holding a checkpoint lock; the next writer clears the counter", flush=True)
        res = checkpoint_reset(a.work, tpl)
        for r in res:
            print(f"    crash at ckpt-locked#{r['crash']}: active after crash={r['stuck']} after next writer={r['after']} snapshot_reads={r['snapshot_reads']} ckpt_fallbacks={r['ckpt_fallbacks']} check={'ok' if not r['err'] else r['err']}")
        failed |= any(r["stuck"] == 0 or r["after"] != 0 or r["err"] for r in res)

    if want("closeckpt"):
        print("== last reader closes after the writer is killed at each of its first 40 fsyncs", flush=True)
        for mode in ("plain", "cwal"):
            fails = close_checkpoint(a.work, tpl, mode)
            print(f"{mode}: runs=40 check_failures={len(fails)}")
            for k, e in fails[:3]:
                print(f"     sync#{k} {e[:120]}")
            failed |= mode == "cwal" and bool(fails)

    if want("nfiles"):
        print(f"== N files: process crash at every commit-boundary event ({NTAGS})", flush=True)
        for n in a.files:
            for mode in ("plain", "cwal"):
                total, runs, crashed, fails, recoveries, snaps = n_crash_matrix(a.work, n, mode, a.jobs, cap=a.ncap)
                print(f"{n} files {mode}: events={total} runs={runs} crashed={crashed} failures={len(fails)} recoveries={dict(recoveries)}")
                for r, cnt in Counter(reason(e) for _, _, e in fails).most_common(3):
                    print(f"    {cnt:5d}  {r}")
                failed |= mode == "cwal" and (bool(fails) or crashed != runs)
                if mode == "cwal" and n in (3, 8, 32) and snaps:
                    nt, total_r, rfails = recovery_crash(a.work, snaps, a.jobs, cap=8, files=n)
                    print(f"{n} files cwal recovery crash: torn states={nt} runs={total_r} failures={len(rfails)}")
                    for f in rfails[:3]:
                        print("    ", f)
                    failed |= bool(rfails)
                drop_snaps(snaps)
        print("== N files: power loss at every commit-boundary event (sampled)", flush=True)
        for n in [x for x in a.files if x in (3, 8, 32)]:
            for mode in ("plain", "cwal"):
                total, runs, crashed, fails, recoveries, snaps = n_crash_matrix(a.work, n, mode, a.jobs, pl, cap=a.ncap)
                drop_snaps(snaps)
                print(f"{n} files {mode} powerloss: events={total} runs={runs} failures={len(fails)} recoveries={dict(recoveries)}")
                for r, cnt in Counter(reason(e) for _, _, e in fails).most_common(3):
                    print(f"    {cnt:5d}  {r}")
                failed |= mode == "cwal" and bool(fails)

    if want("nrestart"):
        print("== N files: writer chain killed and restarted while readers keep the set open", flush=True)
        cases = [(n, s) for n in a.files for s in range(1, a.restart_seeds + 1)]
        res = parallel(lambda c: n_restart_chain(a.work, *c), cases, max(1, a.jobs // 4), "restart chains")
        for n in a.files:
            rs = [r for r in res if r["n"] == n]
            agg = Counter()
            for r in rs:
                for k in ("crashed", "open_broken", "acked", "reads", "mixed", "broken", "snapshot_reads", "ckpt_violations", "exit_nonzero"):
                    agg[k] += r.get(k, 0)
            errs = [r for r in rs if r["err"]]
            print(f"{n} files: chains={len(rs)} {dict(agg)} failures={len(errs)}")
            for r in errs[:3]:
                print(f"     seed {r['seed']}: {r['err'][:160]}")
            failed |= bool(errs) or agg["mixed"] != 0 or agg["ckpt_violations"] != 0

    if want("ndangle"):
        print("== N files: frames a killed writer left unpublished, next writer skips that file", flush=True)
        for n in a.files:
            total, runs, crashed, reader_ok, fails, stats = n_dangling(a.work, n, a.jobs)
            print(f"{n} files: syncs={total} runs={runs} crashed={crashed} reader_ok={reader_ok} mixed={stats['mixed']} failures={len(fails)}")
            for r, cnt in Counter(reason(e) for _, _, e in fails).most_common(3):
                print(f"    {cnt:5d}  {r}")
            for j, x, e in fails[:3]:
                print(f"     sync#{j} skip file {x}: {e}")
            failed |= bool(fails) or stats["mixed"] != 0

    if want("nreaders"):
        print("== N files: live writer + 2 reader processes x 2 threads", flush=True)
        for n in a.files:
            for mode in ("plain", "cwal") if n in (3, 8) else ("cwal",):
                for ckpt in ("all", "passive"):
                    stats, err = n_readers(a.work, n, mode, ckpt)
                    keys = ("reads", "mixed", "broken", "snapshot_reads", "seq_retries", "snapshot_waits", "admission_waits", "ckpt_violations")
                    print(f"{n} files {mode} ckpt={ckpt}: {dict((k, stats.get(k, 0)) for k in keys)} check={'ok' if not err else err}")
                    failed |= mode == "cwal" and (stats["mixed"] != 0 or stats["ckpt_violations"] != 0 or bool(err))

    if want("nsem"):
        print("== N files: transaction semantics (nsem) with long-lived readers", flush=True)
        for n in a.files:
            for mode in ("plain", "cwal"):
                for seed in (1, 2):
                    stats, err, counts = n_sem(a.work, n, mode, seed)
                    keys = ("reads", "mixed", "broken", "snapshot_reads", "ckpt_violations")
                    print(f"{n} files {mode} seed={seed}: {dict((k, stats[k]) for k in keys)} check={'ok' if not err else err}")
                    if seed == 1 and n == a.files[0]:
                        print(f"    scenarios: {counts}")
                    failed |= bool(err) or (mode == "cwal" and (stats["mixed"] != 0 or stats["ckpt_violations"] != 0 or stats["reads"] == 0))

    if want("nsemcrash"):
        sem = ("nsem", SEM_ROUNDS)
        print(f"== N files: nsem process crash at every commit-boundary event ({NTAGS})", flush=True)
        for n in [x for x in a.files if x in (2, 3, 8, 32)]:
            for mode in ("plain", "cwal"):
                total, runs, crashed, fails, recoveries, snaps = n_crash_matrix(a.work, n, mode, a.jobs, cap=a.ncap, writer=sem)
                print(f"{n} files {mode}: events={total} runs={runs} crashed={crashed} failures={len(fails)} recoveries={dict(recoveries)}")
                for r, cnt in Counter(reason(e) for _, _, e in fails).most_common(3):
                    print(f"    {cnt:5d}  {r}")
                failed |= mode == "cwal" and (bool(fails) or crashed != runs)
                if mode == "cwal" and n == 8 and snaps:
                    nt, total_r, rfails = recovery_crash(a.work, snaps, a.jobs, cap=8, files=n)
                    print(f"{n} files cwal recovery crash: torn states={nt} runs={total_r} failures={len(rfails)}")
                    for f in rfails[:3]:
                        print("    ", f)
                    failed |= bool(rfails)
                drop_snaps(snaps)
        print("== N files: nsem power loss at every commit-boundary event (sampled)", flush=True)
        for n in [x for x in a.files if x in (3, 8)]:
            for mode in ("plain", "cwal"):
                total, runs, crashed, fails, recoveries, snaps = n_crash_matrix(a.work, n, mode, a.jobs, pl, cap=a.ncap, writer=sem)
                drop_snaps(snaps)
                print(f"{n} files {mode} powerloss: events={total} runs={runs} failures={len(fails)} recoveries={dict(recoveries)}")
                for r, cnt in Counter(reason(e) for _, _, e in fails).most_common(3):
                    print(f"    {cnt:5d}  {r}")
                failed |= mode == "cwal" and bool(fails)

    if want("scale"):
        print("== readers 1/4/8/16/32 (processes x threads) with a saturating writer", flush=True)
        for n in [x for x in a.files if x in (3, 8, 32)]:
            for ckpt in ("passive", "all"):
                for mode in ("plain", "cwal"):
                    for readers in READER_SPLIT:
                        st, err, rate, peak, stall = reader_scale(a.work, n, mode, readers, ckpt)
                        print(f"{n} files {mode} ckpt={ckpt} readers={readers}: reads={st['reads']} min_per_thread={st['min_reads']} mixed={st['mixed']} snapshot_reads={st['snapshot_reads']} seq_retries={st['seq_retries']} violations={st['ckpt_violations']} commits_per_s={rate:.0f} longest_stall_ms={stall * 1000:.0f} wal_peak_kb={peak // 1024} check={'ok' if not err else err}", flush=True)
                        failed |= mode == "cwal" and (st["mixed"] != 0 or st["ckpt_violations"] != 0 or bool(err))

    if want("writers"):
        print("== competing writers: processes x threads contend for the writer lock, readers running", flush=True)
        for n in [x for x in a.files if x in (2, 3, 8, 32)]:
            for procs, threads in ((1, 8), (4, 1), (4, 4)):
                for seed, kill in ((1, False), (2, True), (3, True)):
                    st, wst, nack, killed, err = competing_writers(a.work, n, procs, threads, seed, kill)
                    print(f"{n} files {procs}x{threads} seed={seed} kill={killed}: writer_opens={wst['opens']} busy={wst['busy']} broken={wst['broken']} acked={nack} reads={st['reads']} min_per_thread={st['min_reads']} mixed={st['mixed']} violations={st['ckpt_violations']} reader_broken={st['broken']} check={'ok' if not err else err}", flush=True)
                    failed |= st["mixed"] != 0 or st["ckpt_violations"] != 0 or bool(err) or wst["opens"] < 2

    if want("longsnap"):
        print("== long-lived snapshot (1.5 s) under a saturating writer", flush=True)
        for n in [x for x in a.files if x in (3, 32)]:
            for ckpt in ("passive", "all"):
                for mode in ("plain", "cwal"):
                    h, st, err, rate, stall, peak, final = long_snapshot(a.work, n, mode, ckpt)
                    print(f"{n} files {mode} ckpt={ckpt}: held_reads={h['reads']} held_mixed={h['mixed']} other_reads={st['reads']} other_mixed={st['mixed']} violations={h['ckpt_violations'] + st['ckpt_violations']} commits_per_s={rate:.0f} longest_stall_ms={stall * 1000:.0f} wal_peak_kb={peak // 1024} wal_final_kb={final // 1024} check={'ok' if not err else err}", flush=True)
                    failed |= mode == "cwal" and (h["mixed"] + st["mixed"] != 0 or h["reads"] == 0 or bool(err))

    if want("ckptpoints"):
        print("== checkpoint race with a pause at each checkpoint-counter point", flush=True)
        for n in [x for x in a.files if x in (2, 8)]:
            for point in CKPT_POINTS:
                st, writers, active, err = ckpt_point_race(a.work, n, point)
                print(f"{n} files {point}: writers={writers} reads={st['reads']} ckpt_races={st['ckpt_races']} fallbacks={st['ckpt_fallbacks']} reader_ckpt_locks={st['ckpt_locks']} violations={st['ckpt_violations']} mixed={st['mixed']} active_after={active} check={'ok' if not err else err}", flush=True)
                failed |= st["ckpt_violations"] != 0 or st["mixed"] != 0 or active != 0 or bool(err)

    if want("ckptkill"):
        print("== writer killed at each checkpoint-counter point; next writer clears the counter while readers run", flush=True)
        for n in [x for x in a.files if x in (2, 8)]:
            for tag, ats in KILL_POINTS:
                for at in ats:
                  for fresh in (False, True):
                    r = ckpt_kill(a.work, n, tag, at, fresh)
                    st = r["stats"]
                    print(f"{n} files {tag}#{at} {'fresh' if fresh else 'running'}: crashed={r['crashed']} active_after_crash={r['stuck']} after_next_writer={r['after']} reset_waits={st['reset_waits']} reads={st['reads']} reader_ckpt_locks={st['ckpt_locks']} fallbacks={st['ckpt_fallbacks']} reader_broken={st['broken']} violations={st['ckpt_violations']} mixed={st['mixed']} check={'ok' if not r['err'] else r['err']}", flush=True)
                    failed |= r["after"] != 0 or st["ckpt_violations"] != 0 or st["mixed"] != 0 or bool(r["err"])

    if want("ioerr"):
        print("== injected I/O errors (ENOSPC, EIO, failed fsync; one-shot and sticky) under power loss, clean exit or crash", flush=True)
        for n, mode in [(x, "cwal") for x in a.files if x in (2, 3, 8)] + [(x, "plain") for x in a.files if x == 3]:
            PL_TOTALS.clear()
            results = ioerr_matrix(a.work, n, mode, a.jobs, a.io_positions)
            print(f"{n} files {mode} power-loss model: {dict(PL_TOTALS)}")
            for case in IOERR_CASES:
                rs = [r for (c, _, _), r in results if c == case]
                if not rs:
                    continue
                errs = [r for r in rs if r["err"]]
                rcs = Counter(r["rc"] for r in rs)
                print(f"{n} files {mode} {case[0]} {case[1]}{' sticky' if case[2] else ''}: runs={len(rs)} failed_ops={sum(max(0, r['failures']) for r in rs)} broken={sum(r['broken'] > 0 for r in rs)} writer_exits={dict(rcs)} recoveries={dict(Counter(r.get('recovery') for r in rs))} failures={len(errs)}", flush=True)
                for r, cnt in Counter(reason(e["err"]) for e in errs).most_common(3):
                    print(f"    {cnt:5d}  {r}")
                failed |= mode == "cwal" and bool(errs)

    if want("solosync"):
        print("== a failed single-member commit, then a commit that read its absence; crash, power loss (16 seeds) or clean exit (P1)", flush=True)
        groups = {}
        for (lay, case, (end, _)), rs in solo_matrix(a.work, a.jobs):
            groups.setdefault((lay, case, end), []).extend(rs)
            failed |= not rs
        for (lay, case, end), rs in groups.items():
            errs = [r for r in rs if r.get("err")]
            dep = sum(r.get("r1") != "ok" and r.get("r2") == "ok" for r in rs)
            back = sum(r.get("r1") != "ok" and r.get("after", "").endswith(",1") for r in rs)
            print(f"{lay[0]} files a@{lay[1]} b@{lay[2]} {case[0]}{' sticky' if case[1] else ''}{' +' + case[2] if case[2] else ''} {end}: runs={len(rs)} t1_failed_t2_ok={dep} t1_back={back} broken={sum(r.get('broken', 0) > 0 for r in rs)} failures={len(errs)}", flush=True)
            for e in errs[:3]:
                print(f"    at={e['at']} seed={e['seed']}: {e['err']}")
            failed |= bool(errs)

    if want("readdep"):
        print("== read dependencies: 4-8 transactions reading any member and writing one (solo) or several (cross); every WAL write/sync failure position, crash, power loss (16 seeds, simulated) or clean exit; serial-history oracle", flush=True)
        groups = {}
        for (n, ws, case, (end, _), readers), rs in rd_matrix(a.work, a.jobs, [x for x in a.files if x in RD_LAYOUTS] or RD_LAYOUTS):
            groups.setdefault((n, case, end, readers), []).extend(rs)
            failed |= not rs
        tot = Counter()
        for (n, case, end, readers), rs in groups.items():
            errs = [r for r in rs if r.get("err")]
            weaker = sum(r.get("err") is not None and r.get("ioerr_rule") == "accept" for r in rs)
            back = sum("e" in r.get("outcomes", "") for r in rs)
            tot.update(runs=len(rs), failures=len(errs), ioerr_accepts_rejected=weaker)
            print(f"{n} files {case[0]}{' sticky' if case[1] else ''}{' +' + case[2] if case[2] else ''} {end}{' readers' if readers else ''}: runs={len(rs)} with_failed_txn={back} broken={sum(r.get('broken', 0) > 0 for r in rs)} observations={sum(r.get('observations', 0) for r in rs)} reader_errs={sum(r.get('reader_errs', 0) for r in rs)} failures={len(errs)} rejected_but_ioerr_accepts={weaker}", flush=True)
            for e in errs[:3]:
                print(f"    wseed={e['wseed']} at={e['at']} seed={e['seed']} outcomes={e.get('outcomes')}: {e['err']}")
                if "history" in e:
                    print("    history " + json.dumps(e["history"]))
            failed |= bool(errs)
        print(f"readdep total: {dict(tot)}", flush=True)

    if a.only and "r2script" in a.only:
        print("== R2 scripted: wal-index growth failure after the WAL sync (shm-map) or SQLITE_BUSY on the WAL-restart lock in a commit (shm-lock-commit), at each hit; clean exit, process kill, or simulated power loss (seeds 1-4); four transactions (cross, solo, cross, solo); whole-transaction check of the recovered set", flush=True)
        tot = Counter()
        for (n, tag, order, (end, seed)), rs in r2_matrix(a.work, a.jobs, [x for x in a.files if x in RD_LAYOUTS] or RD_LAYOUTS):
            errs = [r for r in rs if r.get("err")]
            torn = sum(bool(r.get("torn")) for r in rs)
            inj = sum(r["injected"] for r in rs)
            tot.update(runs=len(rs), injected=inj, failures=len(errs), torn=torn)
            print(f"R2SCRIPT files={n} fault={tag} order={order} end={end} seed={seed} runs={len(rs)} injected={inj} acked={sum(r.get('acked', 0) for r in rs)} failed_commits={sum(r.get('failed', 0) for r in rs)} failed_present_after_recovery={sum(r.get('failed_present', 0) for r in rs)} broken={sum(r.get('broken', 0) > 0 for r in rs)} torn={torn} failures={len(errs)}", flush=True)
            for r in rs:
                print(f"    at={r['at']} acked={r.get('acked')} failed={r.get('failed')} broken={r.get('broken')} final={r.get('final')} failed_present={r.get('failed_present')}{' ERROR ' + r['err'] if r.get('err') else ''}")
            failed |= bool(errs) or not inj
        print(f"r2script total: {dict(tot)}", flush=True)

    if a.only and "r2readdep" in a.only:
        print("== R2 read dependencies: readdep workloads after the rd_prep of each R2 fault (shm-map, shm-lock-commit), every hit; crash, power loss (16 seeds, simulated) or clean, and readers at crash and clean; serial-history oracle", flush=True)
        groups = {}
        for (n, ws, case, (end, _), readers), rs in rd_matrix(a.work, a.jobs, [x for x in a.files if x in RD_LAYOUTS] or RD_LAYOUTS,
                                                              cases=R2_CASES, reader_cases=R2_CASES):
            groups.setdefault((n, case, end, readers), []).extend(rs)
            failed |= not rs
        tot = Counter()
        for (n, case, end, readers), rs in groups.items():
            errs = [r for r in rs if r.get("err")]
            inj = sum(len(r.get("injected", [])) for r in rs)
            tot.update(runs=len(rs), injected=inj, failures=len(errs))
            print(f"R2READDEP files={n} fault={case[0]} end={end}{' readers' if readers else ''} runs={len(rs)} injected={inj} with_failed_txn={sum('e' in r.get('outcomes', '') for r in rs)} broken={sum(r.get('broken', 0) > 0 for r in rs)} observations={sum(r.get('observations', 0) for r in rs)} reader_errs={sum(r.get('reader_errs', 0) for r in rs)} failures={len(errs)}", flush=True)
            for e in errs[:3]:
                print(f"    wseed={e['wseed']} at={e['at']} seed={e['seed']} outcomes={e.get('outcomes')}: {e['err']}")
            failed |= bool(errs) or not inj
        print(f"r2readdep total: {dict(tot)}", flush=True)

    if a.only and "r2crash" in a.only:
        print("== R2 discard crash points: as readdepcrash (E3), with the shm-map failure (after the WAL sync) in place of the WAL sync failure", flush=True)
        groups = {}
        for (n, ws, pt, k, (end, _), rc, readers), rs in rd_crash_matrix(a.work, a.jobs, [x for x in a.files if x in (3, 8)] or (3, 8),
                                                                         case=("shm-map", 0, "")):
            groups.setdefault((n, pt, end, rc > 0, readers), []).extend(rs)
        tot = Counter()
        for (n, pt, end, rc, readers), rs in sorted(groups.items()):
            errs = [r for r in rs if r.get("err")]
            hit = sum(r.get("crashed_at_probe", False) for r in rs)
            tot.update(runs=len(rs), crashed_at_point=hit, failures=len(errs))
            print(f"R2CRASH files={n} point={pt} end={end}{' +recovery-crash' if rc else ''}{' readers' if readers else ''} runs={len(rs)} crashed_at_point={hit} rec_crashed={sum(r.get('rec_crashed', False) for r in rs)} broken={sum(r.get('broken', 0) > 0 for r in rs)} observations={sum(r.get('observations', 0) for r in rs)} reader_errs={sum(r.get('reader_errs', 0) for r in rs)} failures={len(errs)}", flush=True)
            for e in errs[:3]:
                print(f"    wseed={e['wseed']} at={e['at']} seed={e['seed']} outcomes={e.get('outcomes')}: {e['err']}")
            failed |= bool(errs)
        print(f"r2crash total: {dict(tot)}", flush=True)

    if want("readdepcrash"):
        print("== failed-commit discard crash points (E3): readdep workloads, solo WAL sync failure at each position, crash or power loss (seeds 1-4, simulated) at the k-th hit of each discard crash point, optionally a crash during the next recovery, optionally a reader; serial-history oracle", flush=True)
        groups = {}
        for (n, ws, pt, k, (end, _), rc, readers), rs in rd_crash_matrix(a.work, a.jobs, [x for x in a.files if x in (3, 8)] or (3, 8)):
            groups.setdefault((n, pt, end, rc > 0, readers), []).extend(rs)
        tot = Counter()
        for (n, pt, end, rc, readers), rs in sorted(groups.items()):
            errs = [r for r in rs if r.get("err")]
            hit = sum(r.get("crashed_at_probe", False) for r in rs)
            tot.update(runs=len(rs), crashed_at_point=hit, failures=len(errs))
            print(f"{n} files {pt} {end}{' +recovery-crash' if rc else ''}{' readers' if readers else ''}: runs={len(rs)} crashed_at_point={hit} rec_crashed={sum(r.get('rec_crashed', False) for r in rs)} broken={sum(r.get('broken', 0) > 0 for r in rs)} observations={sum(r.get('observations', 0) for r in rs)} reader_errs={sum(r.get('reader_errs', 0) for r in rs)} failures={len(errs)}", flush=True)
            for e in errs[:3]:
                print(f"    wseed={e['wseed']} at={e['at']} seed={e['seed']} outcomes={e.get('outcomes')}: {e['err']}")
                if "history" in e:
                    print("    history " + json.dumps(e["history"]))
            failed |= bool(errs)
        print(f"readdepcrash total: {dict(tot)}", flush=True)

    if want("ioerrreaders"):
        print("== injected I/O errors with 2 reader processes x 2 threads", flush=True)
        for n in [x for x in a.files if x in (3, 8)]:
            for case in (("sync-wal", "eio", 0), ("write-wal", "eio", 0), ("write-wal", "full", 1), ("sync-db", "eio", 0)):
                for at in (5, 20, 60):
                    r = ioerr_readers(a.work, n, case, at)
                    st = r["stats"]
                    print(f"{n} files {case[0]} {case[1]}{' sticky' if case[2] else ''} at={at}: writer_exit={r['rc']} failed_commits={r['failed']} broken={r['broken']} reads={st['reads']} reader_broken={st['broken']} mixed={st['mixed']} violations={st['ckpt_violations']} recovery={r['recovery']} check={'ok' if not r['err'] else r['err']}", flush=True)
                    failed |= st["mixed"] != 0 or st["ckpt_violations"] != 0 or bool(r["err"])

    if want("permissions"):
        print("== permission errors: one file read-only (directory 0555) on a clean and a torn set", flush=True)
        if os.geteuid() == 0:
            print("skipped: root ignores file permissions")
        for n in [x for x in a.files if x in (3,)]:
            for torn in (False, True):
                d = os.path.join(a.work, f"permprobe-{n}-{torn}")
                rmset(d, ignore_errors=True)
                copyset(ntemplate(a.work, n), d)
                run(["nwriter", d, "--files", n, "--rounds", NROUNDS], {"CWAL_CRASH_TAG": NTAGS, "CWAL_CRASH_AT": 150} if torn else {})
                targets = perm_targets(d)
                rmset(d, ignore_errors=True)
                for kind, name in targets:
                    r = permissions(a.work, n, torn, kind, name)
                    if r is None:
                        continue
                    print(f"{n} files {'torn' if torn else 'clean'} {kind} ({name}) read-only: writer_exit={r['writer_rc']} acked={r['acked']} failed_commits={r['failed']} reader_exit={r['reader_rc']} reads={r['stats']['reads']} mixed={r['stats']['mixed']} recovery={r.get('recovery', '-')} check={'ok' if not r['err'] else r['err']} {r['writer_msg']}", flush=True)
                    failed |= bool(r["err"])

    if want("guardcrash"):
        # T8 option 3 (CWAL_GUARD=on): crash at every guard acquisition and
        # release event. Needs CWAL_TORTURE_AUTOCKPT and resets on but
        # refused (CWAL_RESET=pending CWAL_RESET_REFUSE=1: the guard is taken
        # only with the resets on, and a reset that succeeds leaves nothing
        # to guard), or no guard is taken.
        print(f"== N files: crash and power loss at every guard event ({GUARD_TAGS})", flush=True)
        for n in [x for x in a.files if x in (2, 3, 8)]:
            for seeds, label in (((None,), "crash"), (pl, "powerloss")):
                PL_TOTALS.clear()
                total, runs, crashed, fails, recoveries, snaps = n_crash_matrix(a.work, n, "cwal", a.jobs, seeds, tags=GUARD_TAGS)
                drop_snaps(snaps)
                print(f"{n} files cwal guard {label}: events={total} runs={runs} crashed={crashed} failures={len(fails)} recoveries={dict(recoveries)}{' model=' + str(dict(PL_TOTALS)) if seeds != (None,) else ''}", flush=True)
                for r, cnt in Counter(reason(e) for _, _, e in fails).most_common(3):
                    print(f"    {cnt:5d}  {r}")
                failed |= bool(fails) or not total

    if want("allevents"):
        print("== N files: crash at every event of any kind (open, checkpoint, WAL create/delete, close), sampled", flush=True)
        for n in [x for x in a.files if x in (3, 8, 32)]:
            for seeds, label in (((None,), "crash"), (pl, "powerloss")):
                PL_TOTALS.clear()
                total, runs, crashed, fails, recoveries, snaps = n_crash_matrix(a.work, n, "cwal", a.jobs, seeds, cap=a.allcap, tags=None)
                print(f"{n} files cwal {label}: events={total} runs={runs} crashed={crashed} failures={len(fails)} recoveries={dict(recoveries)}{' model=' + str(dict(PL_TOTALS)) if seeds != (None,) else ''}", flush=True)
                for r, cnt in Counter(reason(e) for _, _, e in fails).most_common(3):
                    print(f"    {cnt:5d}  {r}")
                failed |= bool(fails)
                if want("recchain") and snaps and n in (3, 8):
                    total_c, cfails = recovery_chain(a.work, n, snaps[:10], a.jobs)
                    print(f"{n} files {label} recovery chains (5 crashes each): runs={total_c} failures={len(cfails)}", flush=True)
                    for f in cfails[:3]:
                        print("    ", f)
                    failed |= bool(cfails)
                drop_snaps(snaps)
        print(f"== N files: power loss at every metadata event ({META_TAGS})", flush=True)
        for n in [x for x in a.files if x in (3, 8)]:
            PL_TOTALS.clear()
            total, runs, crashed, fails, recoveries, snaps = n_crash_matrix(a.work, n, "cwal", a.jobs, pl, cap=a.allcap, tags=META_TAGS, writer=("nwriter", 30))
            drop_snaps(snaps)
            print(f"{n} files cwal metadata powerloss: events={total} runs={runs} crashed={crashed} failures={len(fails)} recoveries={dict(recoveries)} model={dict(PL_TOTALS)}", flush=True)
            for r, cnt in Counter(reason(e) for _, _, e in fails).most_common(3):
                print(f"    {cnt:5d}  {r}")
            failed |= bool(fails)

    if want("readerkill"):
        print("== reader processes killed (at random events and by SIGKILL) while a writer and other readers run", flush=True)
        for n in [x for x in a.files if x in (2, 3, 8, 32)]:
            for seed in (1, 2, 3):
                r = reader_kill(a.work, n, seed)
                st = r["stats"]
                print(f"{n} files seed={seed}: victims={r['victims']} killed={r['crashed']} survivor_reads={st['reads']} min_per_thread={st['min_reads']} mixed={st['mixed']} violations={st['ckpt_violations']} commits_during={r['commits']} longest_stall_ms={r['stall'] * 1000:.0f} ckpt_active_left={r['left']} after_next_writer={r['after']} check={'ok' if not r['err'] else r['err']}", flush=True)
                failed |= st["mixed"] != 0 or st["ckpt_violations"] != 0 or r["after"] != 0 or bool(r["err"]) or r["commits"] == 0

    if want("delaypoints"):
        print("== T2: deterministic delay points (R3, R6, no-late-alone, no-cross-flag; 3 files)", flush=True)
        for name, ok, detail in delay_point_tests(a.work):
            print(f"{'pass' if ok else 'FAIL'} {name:52} | {detail}", flush=True)
            failed |= not ok

    if want("ownership"):
        print("== T3/T7: exclusive member ownership (cross-process, same-process, races, hard links, bind mounts)", flush=True)
        for name, ok, detail in ownership_tests(a.work):
            print(f"{'skip' if ok is None else 'pass' if ok else 'FAIL'} {name:52} | {detail}", flush=True)
            failed |= ok is False

    if want("enforce"):
        print("== protocol enforcement: bypass statements, ordinary SQLite connections, journal modes, lost metadata (3 files)", flush=True)
        rows = enforce_statements(a.work, "writer") + enforce_statements(a.work, "reader") + enforce_live(a.work) + enforce_journal_and_meta(a.work)
        for name, ok, res, outcome, detail in rows:
            print(f"{'pass' if ok else 'FAIL'} {name:46} | {res[:40]:40} | {outcome:7} | {detail[:70]}", flush=True)
            failed |= not ok
        print("crashed sets (k = write-wal events 1..48): outcome counts per outsider", flush=True)
        for oname, cnt in enforce_crashed(a.work, range(1, 49)).items():
            ex = cnt.pop("examples", [])
            print(f"  {oname:30} {dict(cnt)}", flush=True)
            for e in ex[:3]:
                print(f"      {e}")
            failed |= bool(ex)

    print("RESULT", "FAIL" if failed else "PASS")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()

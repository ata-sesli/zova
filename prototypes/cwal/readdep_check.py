#!/usr/bin/env python3
"""History oracle with read dependencies for the `readdep` torture section.

A history is one single-writer run: transactions in issue order, each with
the cells it read (and the values it saw), the cells it wrote (and the
value it wrote), the members it wrote and its outcome: "ok", "error" or
"pending" (in progress at the crash). The recovered state S gives every
cell's value and every member's log (the transaction ids that wrote that
member, which only grow). Reader observations are full cell states seen
by snapshot reads while the writer ran.

`check(history)` accepts S if and only if there is a set P of transactions
and a total order pi of P with:
  1. P contains every "ok" transaction ("error" and "pending" are optional);
  2. pi orders the "ok" transactions in issue order;
  3. applying P in pi order from the initial state (every cell 0), each
     transaction's recorded reads equal the state just before it, and the
     final cell state equals S;
  5. every reader observation equals the state after some prefix of pi.
Separately (S2, not only through 3), from the member logs:
  4. a transaction present in one member's log is present in the log of
     every member it wrote, and in no other member's log; and the set of
     transactions in the logs is a P that satisfies 1-3 and 5.

The search is exhaustive (depth-first over P and pi, pruned when a read
does not match); histories have at most 8 transactions, so at most
sum_k C(8,k) k! = 109,601 orders.

`ioerr_rule(history)` applies the existing `ioerr` section's acceptance
rule to the same run, for comparison: every acknowledged transaction is
present, every transaction is all-or-none on its members, a failed one may
be present or absent. It never looks at reads.

usage: readdep_check.py HISTORY.json   (exit 0 accept, 1 reject)
"""
import json
import sys

DIGEST_PRIMES = (31, 37, 41, 43, 47, 53, 59, 61, 67, 71, 73, 79, 83, 89, 97, 101)


def digest(values):
    """The digest a transaction stores with its writes: of the values it read."""
    return sum((v % 1000003) * DIGEST_PRIMES[i % len(DIGEST_PRIMES)] for i, v in enumerate(values)) % 1000000


def written_value(tid, reads):
    return tid * 1000000 + digest(reads)


def _key(c):
    return f"{c[0]}.{c[1]}"


def check(h):
    """Returns (verdict, detail): verdict "accept" or "reject"."""
    txns = h["txns"]
    cells = [tuple(c) for c in h["cells"]]
    final = {tuple(k.split(".")): v for k, v in h["final"].items()}
    final = {(int(a), int(b)): v for (a, b), v in final.items()}
    observed = [tuple(o) for o in h.get("observations", [])]
    usable = []
    for t in txns:
        if t["outcome"] == "ok" and t.get("reads_seen") is None:
            return "reject", f"t{t['tid']} returned ok without recorded reads (harness)"
        usable.append(t)
    ok = [t for t in usable if t["outcome"] == "ok"]
    opt = [t for t in usable if t["outcome"] != "ok" and t.get("reads_seen") is not None]
    init = {c: 0 for c in cells}
    order_cells = cells
    target = tuple(final[c] for c in order_cells)
    obs_needed = set(observed)
    result = {"orders": 0}

    def state_tuple(st):
        return tuple(st[c] for c in order_cells)

    def apply(st, t):
        n = dict(st)
        for c in t["writes"]:
            n[tuple(c)] = t["value"]
        return n

    def reads_match(st, t):
        return [st[tuple(c)] for c in t["reads"]] == t["reads_seen"]

    found = []

    def dfs(st, ok_i, used, path, prefixes):
        if found:
            return
        if ok_i == len(ok):
            result["orders"] += 1
            if state_tuple(st) == target and obs_needed <= prefixes:
                found.append(list(path))
                return
        cands = []
        if ok_i < len(ok):
            cands.append((ok[ok_i], True))
        for j, t in enumerate(opt):
            if not used & (1 << j):
                cands.append((t, False, j))
        for cand in cands:
            t = cand[0]
            if not reads_match(st, t):
                continue
            n = apply(st, t)
            np = prefixes | {state_tuple(n)}
            if cand[1]:
                dfs(n, ok_i + 1, used, path + [t["tid"]], np)
            else:
                dfs(n, ok_i, used | (1 << cand[2]), path + [t["tid"]], np)

    dfs(init, 0, 0, [], {state_tuple(init)})
    if not found:
        return "reject", f"no serial order explains the recovered state and reads ({result['orders']} complete orders tried)"
    # S2 from the member logs.
    logs = {int(m): set(v) for m, v in h["logs"].items()}
    present = set().union(*logs.values()) if logs else set()
    by_tid = {t["tid"]: t for t in txns}
    for tid in present:
        t = by_tid.get(tid)
        if t is None:
            return "reject", f"unknown transaction {tid} in a member log"
        on = {m for m, v in logs.items() if tid in v}
        if on != set(t["members"]):
            return "reject", f"S2: t{tid} wrote members {sorted(t['members'])} but is logged on {sorted(on)}"
    for t in ok:
        if t["tid"] not in present:
            return "reject", f"S3: acknowledged t{t['tid']} is not in the logs"
    # The log set must itself be an accepted P.
    ok_p = [t for t in ok]
    opt_p = [t for t in opt if t["tid"] in present]
    if any(t["tid"] not in {x["tid"] for x in ok_p + opt_p} for t in [by_tid[x] for x in present]):
        return "reject", "a logged transaction has no recorded reads"
    found2 = []

    def dfs2(st, ok_i, used, path, prefixes):
        if found2:
            return
        if ok_i == len(ok_p) and used == (1 << len(opt_p)) - 1:
            if state_tuple(st) == target and obs_needed <= prefixes:
                found2.append(list(path))
            return
        cands = []
        if ok_i < len(ok_p):
            cands.append((ok_p[ok_i], True, -1))
        for j, t in enumerate(opt_p):
            if not used & (1 << j):
                cands.append((t, False, j))
        for t, is_ok, j in cands:
            if not reads_match(st, t):
                continue
            n = apply(st, t)
            np = prefixes | {state_tuple(n)}
            dfs2(n, ok_i + (1 if is_ok else 0), used | ((1 << j) if j >= 0 else 0), path + [t["tid"]], np)

    dfs2(init, 0, 0, [], {state_tuple(init)})
    if not found2:
        return "reject", f"the logged set {sorted(present)} is no serial history (cells allow {found[0]})"
    return "accept", f"pi={found2[0]}"


def ioerr_rule(h):
    """The `ioerr` section's rule on the same run: acknowledged present,
    all-or-none per transaction, failed ones either way. Reads ignored."""
    logs = {int(m): set(v) for m, v in h["logs"].items()}
    present = set().union(*logs.values()) if logs else set()
    by_tid = {t["tid"]: t for t in h["txns"]}
    for tid in present:
        t = by_tid.get(tid)
        if t is None or {m for m, v in logs.items() if tid in v} != set(t["members"]):
            return "reject"
    for t in h["txns"]:
        if t["outcome"] == "ok" and t["tid"] not in present:
            return "reject"
    # Each cell holds the value of its last writer among the present ones.
    final = {k: v for k, v in h["final"].items()}
    for c in h["cells"]:
        writers = [t for t in h["txns"] if t["tid"] in present and list(c) in [list(w) for w in t["writes"]]]
        v = final[_key(c)]
        if writers and v not in [t["value"] for t in writers]:
            return "reject"
        if not writers and v != 0:
            return "reject"
    return "accept"


if __name__ == "__main__":
    h = json.load(open(sys.argv[1]))
    v, d = check(h)
    print(v, d, "| ioerr rule:", ioerr_rule(h))
    sys.exit(0 if v == "accept" else 1)

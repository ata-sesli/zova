#!/usr/bin/env python3
"""E3 verifier: replay the source history offline and compare every cut.

For each cut k (cuts.log), each slot's state is rebuilt from its bootstrap
image plus its frame log up to the cut's position c, and hashed (pages
1..dbsize); the producer recorded the hash of the same member read through
sqlite_dbpage inside the cut's read transaction. Also checks: k increases by
one; per (slot, stream) positions never decrease; frame c values are
contiguous within a stream (P-S3, P-S4).
"""
import hashlib, os, struct, sys

REC = struct.Struct("<IIII8sQ")  # kind, pgno, dbsize, f, salts, c


def page_size_of(first_page):
    v = struct.unpack(">H", first_page[16:18])[0]
    return 65536 if v == 1 else v


class SlotReplay:
    def __init__(self, d, s):
        self.d, self.s = d, s
        self.f = open(os.path.join(d, f"slot{s}.log"), "rb")
        self.stream = None
        self.c = None
        self.pages = {}
        self.size = 0
        self.psz = None
        self.pending = None
        self.errors = []

    def load_boot(self, stream):
        b = open(os.path.join(self.d, f"boot{self.s}.{stream}"), "rb").read()
        self.psz = page_size_of(b[:100])
        self.pages = {i + 1: b[i * self.psz:(i + 1) * self.psz] for i in range(len(b) // self.psz)}
        self.size = len(b) // self.psz

    def next_rec(self):
        if self.pending:
            r, self.pending = self.pending, None
            return r
        h = self.f.read(REC.size)
        if len(h) < REC.size:
            return None
        kind, pgno, dbsize, fno, salts, c = REC.unpack(h)
        page = self.f.read(self.psz) if kind == 1 else None
        return (kind, pgno, dbsize, fno, salts, c, page)

    def advance(self, stream, pos):
        """Replay until this slot's stream is `stream` and c == pos."""
        while True:
            if self.stream == stream and self.c == pos:
                return True
            if self.stream == stream and self.c is not None and self.c > pos:
                self.errors.append(f"slot {self.s} stream {stream}: at c={self.c}, cut wants {pos}")
                return False
            r = self.next_rec()
            if r is None:
                self.errors.append(f"slot {self.s} stream {stream}: log ends at c={self.c}, cut wants {pos}")
                return False
            kind, pgno, dbsize, fno, salts, c, page = r
            if kind == 3:
                self.stream, self.c = pgno, c
                self.load_boot(pgno)
            elif kind == 2:
                # fno is the base frame: 0 for a new generation, the seal for
                # a resumed one; frames continue c contiguously either way.
                if c != self.c:
                    self.errors.append(f"slot {self.s}: generation record at c={c}, log at {self.c}")
                self.c = c
            elif kind == 1:
                if self.stream == stream and c > pos:
                    self.pending = r
                    self.errors.append(f"slot {self.s}: cut position {pos} not a frame boundary in the log")
                    return False
                if c != self.c + 1:
                    self.errors.append(f"slot {self.s} stream {self.stream}: frame c={c} after {self.c} (gap)")
                self.c = c
                self.pages[pgno] = page
                if dbsize:
                    self.size = dbsize

    def digest(self):
        h = hashlib.sha256()
        for p in range(1, self.size + 1):
            h.update(self.pages.get(p, b"\0" * self.psz))
        return h.hexdigest()


def main(d):
    raw = open(os.path.join(d, "cuts.log"), "rb").read().decode()
    # A producer killed while writing leaves at most a partial last line.
    cuts = [l.split() for l in raw.split("\n")[:-1] if l.strip()] if raw else []
    slots = {}
    last_pos = {}
    stats = {"cuts": 0, "slot_cuts": 0, "hash_ok": 0, "hash_skip": 0, "mismatch": 0, "errors": 0}
    errors = []
    prev_k = 0
    for parts in cuts:
        k = int(parts[0])
        if k != prev_k + 1:
            errors.append(f"cut k={k} after {prev_k}")
        prev_k = k
        stats["cuts"] += 1
        for ent in parts[2:]:
            m, stream, pos, salts, mx, digest = ent.split(":")
            m, stream, pos = int(m), int(stream), int(pos)
            key = (m, stream)
            if key in last_pos and pos < last_pos[key]:
                errors.append(f"k={k} slot {m} stream {stream}: position went back {last_pos[key]} -> {pos}")
            last_pos[key] = pos
            sr = slots.setdefault(m, SlotReplay(d, m))
            stats["slot_cuts"] += 1
            if not sr.advance(stream, pos):
                continue
            if set(digest) == {"0"}:
                stats["hash_skip"] += 1
            elif sr.digest() == digest:
                stats["hash_ok"] += 1
            else:
                stats["mismatch"] += 1
                errors.append(f"k={k} slot {m} stream {stream} c={pos}: replay hash differs (size {sr.size})")
    for sr in slots.values():
        errors.extend(sr.errors)
    stats["errors"] = len(errors)
    print(" ".join(f"{a}={b}" for a, b in stats.items()))
    for e in errors[:30]:
        print("  ", e)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))

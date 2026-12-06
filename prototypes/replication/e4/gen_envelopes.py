#!/usr/bin/env python3
"""E4 input: envelopes built from an E3 source history.

For every cut k in <hist>/cuts.log, each listed slot is rebuilt from its
bootstrap image and frame log up to the cut's position (verify_e3.SlotReplay,
which E3 checked against the producer's page hashes). Envelope k holds, per
slot of the cut:
  - a bootstrap entry (every page) when the slot's stream starts at k, which
    covers a bind and a slot reused by a new owner (P-R8);
  - otherwise a delta: the pages whose image differs from cut k-1, and the
    page count at k (a smaller count is a truncation).
A slot missing from cut k was unbound. Each entry carries the expected digest
of the slot at k (sha256 of pages 1..dbsize, page 1 bytes 24-27 and 92-99
zeroed, P-R7) for the checks only.

Format (little-endian): "ZENV" u32 version, u64 k, u32 entries, then per
entry u32 slot, u32 stream, u32 kind (0 delta, 1 bootstrap), u32 page size,
u32 dbsize, u32 npages, 32-byte digest, npages x (u32 pgno, page), then a
crc32 of everything before it.

usage: gen_envelopes.py <hist dir (m.zova-repl)> <out dir>
"""
import hashlib, os, struct, sys, zlib

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "e3"))
from verify_e3 import SlotReplay  # noqa: E402


def masked_digest(pages, size, psz):
    h = hashlib.sha256()
    for p in range(1, size + 1):
        b = pages.get(p, b"\0" * psz)
        if p == 1:
            b = b[:24] + b"\0" * 4 + b[28:92] + b"\0" * 8 + b[100:]
        h.update(b)
    return h.digest()


def main(hist, out):
    os.makedirs(out, exist_ok=True)
    raw = open(os.path.join(hist, "cuts.log"), "rb").read().decode()
    cuts = [l.split() for l in raw.split("\n")[:-1] if l.strip()]
    replays = {}
    prev = {}  # slot -> (stream, pages dict, size)
    stats = {"envelopes": 0, "bootstrap": 0, "delta_pages": 0, "truncations": 0, "unbinds": 0, "reuses": 0}
    seen_streams = {}
    expected = open(os.path.join(out, "expected.txt"), "w")
    for parts in cuts:
        k = int(parts[0])
        body = b""
        n = 0
        present = set()
        for ent in parts[2:]:
            m, stream, pos, _salts, _mx, _digest = ent.split(":")
            m, stream, pos = int(m), int(stream), int(pos)
            present.add(m)
            sr = replays.setdefault(m, SlotReplay(hist, m))
            if not sr.advance(stream, pos):
                raise SystemExit(f"k={k} slot {m}: replay failed: {sr.errors[-1]}")
            pages = {p: sr.pages.get(p, b"\0" * sr.psz) for p in range(1, sr.size + 1)}
            digest = masked_digest(pages, sr.size, sr.psz)
            old = prev.get(m)
            if old is None or old[0] != stream:
                kind, chosen = 1, sorted(pages)
                stats["bootstrap"] += 1
                if m in seen_streams and seen_streams[m] != stream:
                    stats["reuses"] += 1
            else:
                kind = 0
                chosen = [p for p in sorted(pages) if old[1].get(p) != pages[p]]
                stats["delta_pages"] += len(chosen)
                if sr.size < old[2]:
                    stats["truncations"] += 1
            seen_streams[m] = stream
            body += struct.pack("<IIIIII", m, stream, kind, sr.psz, sr.size, len(chosen)) + digest
            for p in chosen:
                body += struct.pack("<I", p) + pages[p]
            n += 1
            prev[m] = (stream, pages, sr.size)
            expected.write(f"{k} {m} {stream} {digest.hex()}\n")
        for m in list(prev):
            if m not in present:
                del prev[m]
                stats["unbinds"] += 1
        data = struct.pack("<4sIQI", b"ZENV", 1, k, n) + body
        data += struct.pack("<I", zlib.crc32(data))
        with open(os.path.join(out, f"{k:08d}.env"), "wb") as f:
            f.write(data)
        stats["envelopes"] += 1
    print(" ".join(f"{a}={b}" for a, b in stats.items()))


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])

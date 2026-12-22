#!/usr/bin/env python3
"""Check the minimum macOS version of release artifacts.

usage: check-macos-minimum.py <max-version> <path>...

Each path is a Mach-O file (thin or universal), a static library (.a), a
.tar.gz archive, a Python wheel (.whl) or an npm tarball (.tgz). Every Mach-O
object found must declare a minimum macOS version (LC_BUILD_VERSION minos or
LC_VERSION_MIN_MACOSX) no newer than <max-version>, and every path must hold
at least one. A wheel's macosx_X_Y platform tag must be no newer than
<max-version> and no older than the minimum of the objects it holds, or pip
would install it on a macOS that cannot load it.

Without an explicit target, a build stamps the macOS version of the machine
that ran it, so artifacts built on a new runner refuse to load on older macOS.
Runs anywhere: it reads the load commands itself, without otool.
"""

import io
import re
import struct
import sys
import tarfile
import zipfile

LC_VERSION_MIN_MACOSX = 0x24
LC_BUILD_VERSION = 0x32
PLATFORM_MACOS = 1


def parse_version(text):
    parts = [int(p) for p in text.split(".")]
    return tuple((parts + [0, 0])[:3])


def decode(packed):
    return (packed >> 16, (packed >> 8) & 0xFF, packed & 0xFF)


def show(version):
    return ".".join(str(p) for p in version)


def thin_minimums(data):
    """Minimum versions declared by one thin Mach-O image, or None."""
    if len(data) < 32:
        return None
    magic = struct.unpack_from("<I", data)[0]
    if magic == 0xFEEDFACF:
        header = 32
    elif magic == 0xFEEDFACE:
        header = 28
    else:
        return None
    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    found = []
    offset = header
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, offset)
        if cmd == LC_BUILD_VERSION:
            platform, minos = struct.unpack_from("<II", data, offset + 8)
            if platform == PLATFORM_MACOS:
                found.append(decode(minos))
        elif cmd == LC_VERSION_MIN_MACOSX:
            found.append(decode(struct.unpack_from("<I", data, offset + 8)[0]))
        if cmdsize == 0:
            break
        offset += cmdsize
        if offset > header + sizeofcmds:
            break
    return found


def macho_minimums(data):
    """(found Mach-O, minimums) for a thin or universal image."""
    if len(data) >= 8 and struct.unpack_from(">I", data)[0] == 0xCAFEBABE:
        count = struct.unpack_from(">I", data, 4)[0]
        if 0 < count < 32:
            found = []
            for i in range(count):
                _, _, offset, size, _ = struct.unpack_from(">iiIII", data, 8 + 20 * i)
                inner = thin_minimums(data[offset : offset + size])
                if inner is not None:
                    found.extend(inner)
            return True, found
    inner = thin_minimums(data)
    return inner is not None, inner or []


def ar_members(data):
    offset = 8
    while offset + 60 <= len(data):
        header = data[offset : offset + 60]
        name = header[:16].decode("ascii", "replace").strip()
        size = int(header[48:58].decode("ascii").strip())
        body = data[offset + 60 : offset + 60 + size]
        if name.startswith("#1/"):
            name_len = int(name[3:])
            name = body[:name_len].rstrip(b"\0").decode("utf-8", "replace")
            body = body[name_len:]
        yield name, body
        offset += 60 + size + (size & 1)


def scan(name, data, results):
    """Add (name, minimums) for every Mach-O object in data."""
    if data.startswith(b"!<arch>\n"):
        for member, body in ar_members(data):
            scan(f"{name}({member})", body, results)
        return
    if data[:2] == b"\x1f\x8b":
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            for entry in archive.getmembers():
                if entry.isfile():
                    scan(f"{name}:{entry.name}", archive.extractfile(entry).read(), results)
        return
    if data[:4] == b"PK\x03\x04":
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            for entry in archive.namelist():
                if not entry.endswith("/"):
                    scan(f"{name}:{entry}", archive.read(entry), results)
        return
    is_macho, minimums = macho_minimums(data)
    if is_macho:
        results.append((name, minimums))


def main(argv):
    if len(argv) < 3:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    limit = parse_version(argv[1])
    failures = []
    for path in argv[2:]:
        with open(path, "rb") as handle:
            data = handle.read()
        results = []
        scan(path, data, results)
        if not results:
            failures.append(f"{path}: no Mach-O object found")
        newest = (0, 0, 0)
        for name, minimums in results:
            if not minimums:
                failures.append(f"{name}: no minimum macOS version")
                continue
            for minimum in minimums:
                print(f"{name}: minos {show(minimum)}")
                newest = max(newest, minimum)
                if minimum > limit:
                    failures.append(f"{name}: minos {show(minimum)} is newer than {show(limit)}")
        if path.endswith(".whl"):
            tag = re.search(r"-macosx_(\d+)_(\d+)_[a-z0-9_]+\.whl$", path)
            if tag is None:
                failures.append(f"{path}: no macosx platform tag")
                continue
            tagged = (int(tag.group(1)), int(tag.group(2)), 0)
            print(f"{path}: platform tag macosx {show(tagged)}")
            if tagged > limit:
                failures.append(f"{path}: platform tag {show(tagged)} is newer than {show(limit)}")
            if tagged < newest:
                failures.append(f"{path}: platform tag {show(tagged)} is older than its objects' minos {show(newest)}")
    for failure in failures:
        print(f"error: {failure}", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

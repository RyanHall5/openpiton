#!/usr/bin/env python3
"""Describe a Linux boot image for OpenPiton+Ariane, and compare two of them.

An OpenSBI fw_payload.bin is laid out as

    [ OpenSBI firmware ][ padding ][ Linux Image (RISC-V boot header) ... ]

and the Linux Image carries, inside it, its own configuration (CONFIG_IKCONFIG)
and the root file system (initramfs, a cpio archive, usually gzip-compressed).
This script pulls those parts out so two images can be compared part by part:

    image_info.py describe IMAGE OUTDIR
        IMAGE is a fw_payload.bin or a bare Linux Image. Writes to OUTDIR:
          summary.txt     one "key: value" per line (sizes, SHA-256 of each part,
                          OpenSBI version, kernel version line)
          kernel.config   the kernel's configuration, as built in
          initramfs.txt   every file in the root file system:
                          mode uid:gid size sha256-prefix path [-> link target]
                          (modification times are left out: they change with
                          every build and don't change what runs)

    image_info.py compare DIR_A DIR_B
        DIR_A/DIR_B are OUTDIRs written by describe. Prints what differs.
        Exit status 0 = identical files, 1 = differences, 2 = error.

Standard library only.
"""
import difflib
import gzip
import hashlib
import os
import re
import struct
import sys
import zlib

RISCV_MAGIC = b"RISCV\x00\x00\x00RSC\x05"   # Image header bytes 0x30..0x3b


def sha(b):
    return hashlib.sha256(b).hexdigest()


def find_kernel(data):
    """Offset of the RISC-V Linux Image header, or None."""
    i = data.find(RISCV_MAGIC)
    if i < 0x30:
        return None
    return i - 0x30


def opensbi_version(sbi):
    """OpenSBI prints its version either from a git string ("OpenSBI %s", only when built in
    its own git checkout) or from numbers ("OpenSBI v%d.%d", e.g. when built as a submodule,
    as ariane-sdk does). Only a literal "OpenSBI v1.2" can be read back reliably; other
    "v1.10"-style strings in the binary are things like privileged-spec versions."""
    m = re.search(rb"OpenSBI v[0-9][0-9A-Za-z.\-]*", sbi)
    return m.group(0).decode() if m else "not stored as text (see build_info.txt)"


def linux_banner(kernel):
    """The kernel's version line. Linux 6.x also contains placeholder copies
    (e.g. ending "# SMP"); prefer a complete one ("#<build number> ... <date>")."""
    found = [m.group(0).decode("utf-8", "replace").strip()
             for m in re.finditer(rb"Linux version [^\x00\n%]+", kernel)]
    if not found:
        return "not found"
    for b in found:
        if BANNER.match(b):
            return b
    return max(found, key=len)


def ikconfig(kernel):
    s = kernel.find(b"IKCFG_ST")
    if s < 0:
        return None, None
    e = kernel.find(b"IKCFG_ED", s)
    if e < 0:
        return None, None
    try:
        return gzip.decompress(kernel[s + 8:e]), (s, e)
    except (OSError, EOFError, zlib.error):
        return None, None


def parse_newc(buf):
    """Parse a cpio 'newc' archive. Returns a list of entries, or None if buf isn't one."""
    entries = []
    p = 0
    while True:
        if buf[p:p + 6] not in (b"070701", b"070702"):
            return None
        try:
            f = [int(buf[p + 6 + 8 * k:p + 14 + 8 * k], 16) for k in range(13)]
        except ValueError:
            return None
        ino, mode, uid, gid, nlink, mtime, size, dmaj, dmin, rmaj, rmin, namesize, _ = f
        name = buf[p + 110:p + 110 + namesize - 1].decode("utf-8", "replace")
        p = (p + 110 + namesize + 3) & ~3
        body = buf[p:p + size]
        if len(body) != size:
            return None
        p = (p + size + 3) & ~3
        if name == "TRAILER!!!":
            return entries
        entries.append(dict(name=name, mode=mode, uid=uid, gid=gid, size=size,
                            body=body, rdev=(rmaj, rmin)))


def find_initramfs(kernel, skip):
    """Find the root file system inside the kernel. Returns (format, entries) or (None, None)."""
    # gzip-compressed (the kernel's default for a built-in initramfs)
    for m in re.finditer(b"\x1f\x8b\x08", kernel):
        if skip and skip[0] <= m.start() < skip[1]:
            continue                       # that's the config, not the file system
        try:
            head = zlib.decompressobj(31).decompress(kernel[m.start():m.start() + 4096], 6)
        except zlib.error:
            continue
        if head not in (b"070701", b"070702"):
            continue
        try:
            d = zlib.decompressobj(31)
            out = d.decompress(kernel[m.start():])
        except zlib.error:
            continue
        ents = parse_newc(out)
        if ents is not None:
            return "cpio.gz", ents
    # uncompressed
    for n, m in enumerate(re.finditer(b"070701", kernel)):
        if n > 200:
            break
        ents = parse_newc(kernel[m.start():])
        if ents:
            return "cpio", ents
    return None, None


def entry_line(e):
    kind = e["mode"] & 0o170000
    if kind == 0o120000:                                   # symlink: body is the target
        extra = " -> " + e["body"].decode("utf-8", "replace")
        digest = "-"
    elif kind in (0o020000, 0o060000):                     # char/block device
        extra = ""
        digest = "dev%d,%d" % e["rdev"]
    elif kind == 0o100000:
        extra = ""
        digest = sha(e["body"])[:16]
    else:
        extra = ""
        digest = "-"
    return "%06o %d:%d %9d %-16s %s%s" % (e["mode"], e["uid"], e["gid"], e["size"],
                                          digest, e["name"], extra)


def describe(path, outdir):
    data = open(path, "rb").read()
    os.makedirs(outdir, exist_ok=True)
    s = {"file": os.path.basename(path), "size": str(len(data)), "sha256": sha(data)}

    k = find_kernel(data)
    if k is None:
        s["kernel"] = "not found (no RISC-V Linux Image header)"
        kernel = b""
    else:
        image_size = struct.unpack_from("<Q", data, k + 0x10)[0]
        kernel = data[k:k + image_size] if 0 < image_size <= len(data) - k else data[k:]
        s["kernel_offset"] = hex(k)
        s["kernel_size"] = str(len(kernel))
        s["kernel_sha256"] = sha(kernel)
        if k > 0:
            sbi = data[:k]
            s["opensbi_sha256"] = sha(sbi)
            s["opensbi_version"] = opensbi_version(sbi)
        rest = data[k + len(kernel):]
        if rest.strip(b"\x00"):
            s["after_kernel_sha256"] = sha(rest)

    s["linux_banner"] = linux_banner(kernel)

    cfg, span = ikconfig(kernel)
    if cfg is not None:
        open(os.path.join(outdir, "kernel.config"), "wb").write(cfg)
        s["kernel_config_sha256"] = sha(cfg)
    else:
        s["kernel_config"] = "not built in (CONFIG_IKCONFIG off)"

    fmt, ents = find_initramfs(kernel, span)
    if ents is not None:
        lines = [entry_line(e) for e in ents]
        text = "\n".join(lines) + "\n"
        open(os.path.join(outdir, "initramfs.txt"), "w").write(text)
        s["initramfs"] = "%s, %d entries, %d bytes of file data" % (
            fmt, len(ents), sum(e["size"] for e in ents))
        s["initramfs_list_sha256"] = sha(text.encode())
    else:
        s["initramfs"] = "not found"

    with open(os.path.join(outdir, "summary.txt"), "w") as f:
        for key, val in s.items():
            f.write("%s: %s\n" % (key, val))
    for key, val in s.items():
        print("%-22s %s" % (key + ":", val))


def load_summary(d):
    s = {}
    for line in open(os.path.join(d, "summary.txt")):
        if ": " in line:
            key, val = line.rstrip("\n").split(": ", 1)
            s[key] = val
    return s


BANNER = re.compile(r"Linux version (\S+) \((\S+)\) \((.*)\) (#\d+ .*)")


def compare(a, b):
    sa, sb = load_summary(a), load_summary(b)
    na, nb = os.path.basename(os.path.normpath(a)), os.path.basename(os.path.normpath(b))
    print("A = %s\nB = %s\n" % (a, b))
    if sa.get("sha256") == sb.get("sha256"):
        print("Identical files (SHA-256 %s)." % sa["sha256"])
        return 0

    software_differs = False

    def part(label, key):
        nonlocal software_differs
        va, vb = sa.get(key), sb.get(key)
        same = va == vb
        print("%-26s %s" % (label, "same" if same else "DIFFERS"))
        return same

    if not part("OpenSBI firmware:", "opensbi_sha256"):
        software_differs = True
        print("    A: %s\n    B: %s" % (sa.get("opensbi_version"), sb.get("opensbi_version")))

    part("Kernel (whole):", "kernel_sha256")

    ba, bb = sa.get("linux_banner", ""), sb.get("linux_banner", "")
    if ba == bb:
        print("%-26s same" % "Kernel version line:")
    else:
        ma, mb = BANNER.match(ba), BANNER.match(bb)
        if ma and mb and ma.group(1) == mb.group(1) and ma.group(3) == mb.group(3):
            print("%-26s build stamp only (who/where/when it was built)" % "Kernel version line:")
        else:
            software_differs = True
            print("%-26s DIFFERS (version or compiler)" % "Kernel version line:")
        print("    A: %s\n    B: %s" % (ba, bb))

    def textdiff(label, fname):
        nonlocal software_differs
        pa, pb = os.path.join(a, fname), os.path.join(b, fname)
        if not (os.path.exists(pa) and os.path.exists(pb)):
            print("%-26s can't compare (missing in %s)" % (label, na if not os.path.exists(pa) else nb))
            software_differs = True
            return
        la, lb = open(pa).read().splitlines(), open(pb).read().splitlines()
        if la == lb:
            print("%-26s same" % label)
            return
        software_differs = True
        d = [l for l in difflib.unified_diff(la, lb, "A/" + fname, "B/" + fname, n=0, lineterm="")
             if not l.startswith("@@")]
        print("%-26s DIFFERS (%d lines)" % (label, len(d) - 2))
        for l in d[2:62]:
            print("    " + l)
        if len(d) > 62:
            print("    ... %d more" % (len(d) - 62))

    textdiff("Kernel config:", "kernel.config")
    textdiff("Root file system files:", "initramfs.txt")

    print()
    if software_differs:
        print("Different software: runs from one image don't stand in for the other.")
    else:
        print("Same software, built separately (only build stamps, file dates or "
              "compression differ). The bytes still differ, so memory addresses and "
              "boot traffic can differ slightly; use one file on both sim and board.")
    return 1


def main(argv):
    if len(argv) == 4 and argv[1] == "describe":
        describe(argv[2], argv[3])
        return 0
    if len(argv) == 4 and argv[1] == "compare":
        return compare(argv[2], argv[3])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))

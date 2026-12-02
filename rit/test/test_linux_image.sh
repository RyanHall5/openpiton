#!/usr/bin/env bash
# Tests for rit/linux/linux_image.sh import/list/info/compare and image_info.py,
# on synthetic images laid out like a real fw_payload.bin:
# OpenSBI | RISC-V Linux Image header | version line | IKCFG config | gzipped cpio root fs.
# (The build itself needs the network and ~1-2 h; it isn't run here.)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
TOOL="$HERE/../linux/linux_image.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export LINUX_IMAGES="$T/images" LINUX_BUILD="$T/build"
pass=0; fail=0
ok()  { echo "ok   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

python3 - "$T" <<'EOF'
import gzip, struct, sys, os
out = sys.argv[1]

def newc(files, mtime):
    b = b""
    ino = 1
    for name, mode, data in files + [("TRAILER!!!", 0, b"")]:
        nb = name.encode() + b"\0"
        hdr = b"070701" + b"".join(b"%08X" % v for v in
              (ino, mode, 0, 0, 1, mtime, len(data), 0, 0, 0, 0, len(nb), 0))
        b += hdr + nb
        b += b"\0" * ((4 - len(b) % 4) % 4)
        b += data
        b += b"\0" * ((4 - len(b) % 4) % 4)
        ino += 1
    return b

def image(path, banner, config, files, mtime, sbi=b"OpenSBI v%d.%d\n\0priv v1.10\0v1.10\0"):
    fw = (b"\x13\x00\x00\x00" * 16 + b"\0" + sbi + b"\0").ljust(0x1000, b"\0")
    placeholder = banner[:banner.index(b") #") + 2] + b"# SMP\n\0"
    body = placeholder + b"\x00" * 40 + banner + b"\n\0" + b"\x00" * 100
    body += b"IKCFG_ST" + gzip.compress(config, mtime=0) + b"IKCFG_ED" + b"\x00" * 64
    body += gzip.compress(newc(files, mtime), mtime=0) + b"\x00" * 64
    size = 64 + len(body)
    hdr = struct.pack("<IIQQQII Q", 0x6f, 0, 0x200000, size, 0, 2, 0, 0)
    hdr += b"RISCV\x00\x00\x00" + b"RSC\x05" + b"\0\0\0\0"
    assert len(hdr) == 64
    open(path, "wb").write(fw + hdr + body)

cfg = b"CONFIG_RISCV=y\nCONFIG_SMP=y\nCONFIG_NR_CPUS=32\n"
files = [("bin", 0o40755, b""), ("bin/busybox", 0o100755, b"\x7fELF busybox"),
         ("bin/sh", 0o120777, b"busybox"), ("etc/inittab", 0o100644, b"::respawn:-/bin/sh\n"),
         ("dev/console", 0o20600, b"")]
b1 = b"Linux version 6.2.0 (ryan@lab1) (riscv64-buildroot-linux-gnu-gcc.br_real (Buildroot 2024.05.2) 13.3.0, GNU ld (GNU Binutils) 2.41) #1 SMP Tue Dec  1 10:00:00 EST 2026"
b2 = b"Linux version 6.2.0 (parsa@lab2) (riscv64-buildroot-linux-gnu-gcc.br_real (Buildroot 2024.05.2) 13.3.0, GNU ld (GNU Binutils) 2.41) #1 SMP Fri Mar  8 09:00:00 EST 2024"
image(out + "/a.bin", b1, cfg, files, 1764600000)
image(out + "/b.bin", b2, cfg, files, 1709900000)                       # rebuilt elsewhere
files2 = list(files); files2[3] = ("etc/inittab", 0o100644, b"::askfirst:-/bin/sh\n")
image(out + "/c.bin", b1, cfg.replace(b"NR_CPUS=32", b"NR_CPUS=8"), files2 + [("rit", 0o40755, b"")], 1764600000)
image(out + "/d.bin", b1.replace(b"13.3.0", b"12.4.0"), cfg, files, 1764600000, b"OpenSBI v1.3")    # numeric form
EOF

o=$("$TOOL" import "$T/a.bin" ours 2>&1);    check "import stores the image" '[ -f "$LINUX_IMAGES/ours/fw_payload.bin" ]'
check "numeric OpenSBI version not guessed"  'grep -q "^opensbi_version: not stored as text" "$LINUX_IMAGES/ours/info/summary.txt"'
check "summary finds the kernel at 0x1000"   'grep -q "^kernel_offset: 0x1000$" "$LINUX_IMAGES/ours/info/summary.txt"'
check "summary has the version line"         'grep -q "^linux_banner: Linux version 6.2.0 (ryan@lab1)" "$LINUX_IMAGES/ours/info/summary.txt"'
check "complete version line, not placeholder" 'grep -q "^linux_banner: .*#1 SMP Tue Dec  1" "$LINUX_IMAGES/ours/info/summary.txt"'
check "kernel config extracted"              'grep -q "^CONFIG_NR_CPUS=32$" "$LINUX_IMAGES/ours/info/kernel.config"'
check "root file system listed (5 entries)"  'grep -q "^initramfs: cpio.gz, 5 entries" "$LINUX_IMAGES/ours/info/summary.txt"'
check "symlink target listed"                'grep -q "bin/sh -> busybox$" "$LINUX_IMAGES/ours/info/initramfs.txt"'
check "device node listed"                   'grep -q "dev5,1\|dev0,0 *dev/console" "$LINUX_IMAGES/ours/info/initramfs.txt"'
check "sha256sums written"                   'grep -q "fw_payload.bin" "$LINUX_IMAGES/ours/sha256sums.txt"'
check "build_info says imported"             'grep -q "^how: imported from" "$LINUX_IMAGES/ours/build_info.txt"'

"$TOOL" import "$T/b.bin" rebuilt >/dev/null 2>&1
"$TOOL" import "$T/c.bin" changed >/dev/null 2>&1
"$TOOL" import "$T/d.bin" toolchain >/dev/null 2>&1
check "literal OpenSBI version found"        'grep -q "^opensbi_version: OpenSBI v1.3$" "$LINUX_IMAGES/toolchain/info/summary.txt"'
cp "$T/a.bin" "$T/a_copy.bin"; "$TOOL" import "$T/a_copy.bin" copy >/dev/null 2>&1

o=$("$TOOL" import "$T/a.bin" ours 2>&1); rc=$?
check "import refuses an existing name"      '[ $rc -ne 0 ] && grep -q "already exists" <<<"$o"'
o=$("$TOOL" import "$T/a.bin" "bad name" 2>&1); rc=$?
check "import refuses names with spaces"     '[ $rc -ne 0 ]'

o=$("$TOOL" list 2>&1)
check "list shows all five"                  '[ $(grep -c "imported" <<<"$o") -eq 5 ]'

o=$("$TOOL" compare ours copy 2>&1); rc=$?
check "identical files: exit 0"              '[ $rc -eq 0 ] && grep -q "^Identical files" <<<"$o"'

o=$("$TOOL" compare ours rebuilt 2>&1); rc=$?
check "rebuild: exit 1"                      '[ $rc -eq 1 ]'
check "rebuild: build stamp only"            'grep -q "build stamp only" <<<"$o"'
check "rebuild: config same"                 'grep -q "^Kernel config: *same" <<<"$o"'
check "rebuild: files same (dates ignored)"  'grep -q "^Root file system files: *same" <<<"$o"'
check "rebuild: verdict same software"       'grep -q "^Same software, built separately" <<<"$o"'

o=$("$TOOL" compare ours changed 2>&1)
check "changed: config line shown"           'grep -q "^    +CONFIG_NR_CPUS=8" <<<"$o"'
check "changed: inittab change shown"        'grep -q "etc/inittab" <<<"$o"'
check "changed: added dir shown"             'grep -q "^    +.* rit$" <<<"$o"'
check "changed: verdict different"           'grep -q "^Different software" <<<"$o"'

o=$("$TOOL" compare ours toolchain 2>&1)
check "toolchain: OpenSBI differs"           'grep -q "^OpenSBI firmware: *DIFFERS" <<<"$o" && grep -q "B: OpenSBI v1.3" <<<"$o"'
check "toolchain: compiler change flagged"   'grep -q "DIFFERS (version or compiler)" <<<"$o"'

o=$("$TOOL" info rebuilt 2>&1)
check "info prints summary"                  'grep -q "^linux_banner: Linux version 6.2.0 (parsa@lab2)" <<<"$o"'
o=$("$TOOL" info nosuch 2>&1); rc=$?
check "info on unknown image fails clearly"  '[ $rc -ne 0 ] && grep -q "no stored image" <<<"$o"'

echo
echo "$pass passed, $fail failed"
[ $fail -eq 0 ]

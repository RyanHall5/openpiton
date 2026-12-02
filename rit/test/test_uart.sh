#!/usr/bin/env bash
# Tests for the simulation UART (piton/verif/env/manycore/fake_uart.v), with Icarus:
#   1. original mode: unchanged behaviour (offset-0 writes print, reads return 0xEF)
#   2. +uart16550: OpenSBI's init sequence prints nothing, printing works, registers
#      read back, input comes from uart_in.txt as it is appended to
#   3. both modes send the same reply flits at the same cycles; only read data differs
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
P=$(cd "$HERE/../../piton" && pwd)
command -v iverilog >/dev/null || { echo "iverilog not found"; exit 1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/inc"
python3 "$P/tools/bin/pyhp.py" "$P/design/include/define.h.pyv" > "$T/inc/define.tmp.h" 2>/dev/null
cp "$P/design/include/network_define.v" "$T/inc/"
iverilog -g2005 -o "$T/sim.vvp" -I "$T/inc" "$HERE/uart/tb_uart.v" \
    "$P/verif/env/manycore/fake_uart.v" \
    "$P/design/chipset/noc_axilite_bridge/rtl/noc_axilite_bridge.v" || { echo "FAIL compile"; exit 1; }

fail=0
run() {   # run DIR ARGS...
    local d="$T/$1"; shift
    mkdir -p "$d" && (cd "$d" && vvp -n "$T/sim.vvp" "$@" > tb.log 2>&1)
}
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }

run orig
check "original: test bench checks pass"      'grep -q "^2 passed, 0 failed" "$T/orig/tb.log"'
check "original: only offset-0 writes printed" '[ "$(cat "$T/orig/fake_uart.log")" = "ok" ]'
check "original: no 16550 message"             '! grep -q "16550 mode" "$T/orig/tb.log"'

run new +uart16550
grep FAIL "$T/new/tb.log"
check "16550: test bench checks pass"          'grep -q "^[0-9]* passed, 0 failed" "$T/new/tb.log"'
check "16550: says which input file"           'grep -q "16550 mode, input from uart_in.txt" "$T/new/tb.log"'
check "16550: log is exactly \"Hi\\n\" (no divisor byte)" '[ "$(od -An -c "$T/new/fake_uart.log" | tr -s " ")" = " H i \\n" ]'

run inname +uart16550 +uart_in=cmds.txt
check "16550: +uart_in picks the file"         'grep -q "input from cmds.txt" "$T/inname/tb.log"'

run origstim +stim16550
python3 - "$T/new/replies.log" "$T/origstim/replies.log" <<'PY' || fail=1
import sys
a = [l.split() for l in open(sys.argv[1])]
b = [l.split() for l in open(sys.argv[2])]
ok = len(a) == len(b) and all(x[0] == y[0] for x, y in zip(a, b))
# header flits must match exactly; data flits (the flit after a length-1 header) may differ
i, hdr_ok, data_diff = 0, True, 0
while ok and i < len(a):
    length = (int(a[i][1], 16) >> 22) & 0xff
    hdr_ok &= a[i][1] == b[i][1]
    for k in range(1, length + 1):
        data_diff += a[i + k][1] != b[i + k][1]
    i += 1 + length
print(("ok   " if ok else "FAIL ") + "both modes: same reply flits at the same cycles (%d flits)" % len(a))
print(("ok   " if hdr_ok else "FAIL ") + "both modes: identical reply headers")
print("info %d read-data flits differ (0xEF vs register values), as expected" % data_diff)
sys.exit(0 if ok and hdr_ok else 1)
PY

echo
[ $fail -eq 0 ] && echo "UART ALL PASS" || { echo "UART TESTS FAILED"; exit 1; }

#!/bin/bash
# test-decoder-cap.sh — the finalizer hands host-apply.sh the decoder memory cap
# sigmond's cpu_profiles.py gives for this host's CPU, and a CPU without one, or
# a failed lookup, changes nothing.
# SIGMOND_REPO=<sigmond checkout> also runs the real lookup.
set -u
cd "$(dirname "$0")" || exit 1
F=firstboot-v3.sh
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ok    $*"; }
bad(){ FAIL=$((FAIL+1)); echo "  FAIL  $*"; }
is(){ [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2', want '$3'"; }
bash -n "$F" || { echo "FATAL: $F does not parse"; exit 1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# the finalizer as it lands on the host
sed -n "/^cat > \/usr\/local\/sbin\/sigmond-finalize.sh <<'FINEOF'/,/^FINEOF/p" "$F" | sed '1d;$d' > "$T/fin.sh"
bash -n "$T/fin.sh" && ok "the finalizer parses" || bad "the finalizer does not parse"
sed -n '/^decoder_cap(){/,/^}/p' "$T/fin.sh" > "$T/cap.sh"
[ -s "$T/cap.sh" ] || { echo "FATAL: no decoder_cap"; exit 1; }
LOG="$T/log"; . "$T/cap.sh"
cpu(){ printf 'processor\t: 0\nmodel name\t: %s\nprocessor\t: 1\nmodel name\t: %s\n' "$1" "$1" > "$T/cpuinfo"; }
CPUINFO="$T/cpuinfo"
# a stand-in for sigmond.cpu_profiles
mkdir -p "$T/sig/lib/sigmond"; : > "$T/sig/lib/sigmond/__init__.py"
cat > "$T/sig/lib/sigmond/cpu_profiles.py" <<'P'
import sys
assert sys.argv[1] == 'decoder-mba-gbps'
m = sys.argv[2]
if m == 'Boom': sys.exit('no')
print({'Fast CPU with Graphics': '8', 'Odd CPU': 'eight GB'}.get(m, ''))
P
SIG="$T/sig"
cpu 'Fast CPU with Graphics'; is "a listed CPU gets its cap" "$(decoder_cap)" 8
cpu 'Other CPU';              is "an unlisted CPU gets none" "$(decoder_cap)" ""
cpu 'Boom';                   is "a failed lookup gives none" "$(decoder_cap)" ""
cpu 'Odd CPU';                is "an answer that is no number is dropped" "$(decoder_cap)" ""
CPUINFO="$T/none";            is "no cpuinfo gives none" "$(decoder_cap)" ""
CPUINFO="$T/cpuinfo"; SIG="$T/nowhere"; cpu 'Fast CPU with Graphics'
is "a sigmond without the lookup gives none" "$(decoder_cap)" ""
# the call itself, with host-apply.sh replaced by one that prints what it was given
mkdir -p "$T/sig/scripts/proxmox"; echo 'echo "cap=[$DECODER_MB_GBPS] workers=[$WORKER_CPUS]"' > "$T/sig/scripts/proxmox/host-apply.sh"
sed -n '/^if VMID="\$VMID" USB_VID_DID/,/host-apply.sh"/p' "$T/fin.sh" > "$T/call.sh"; echo ' :; fi' >> "$T/call.sh"
run(){ ( LOG="$T/applied"; : > "$LOG"; SIG="$T/sig"; VMID=100; DECODER_MB_GBPS="$1"
  USB_VID_DID=x CPU_VENDOR=x ISOLCPUS_RANGE=x VM_VCPU_COUNT=1 VM_CORES=1 VM_THREADS=1 RADIOD_CPUS=8 WORKER_CPUS="0 1" VCPU_TO_PCPU=0
  . "$T/call.sh"; cat "$LOG" ); }
is "host-apply.sh receives the cap" "$(run 8)" "cap=[8] workers=[0 1]"
is "and an empty one when there is none" "$(run '')" "cap=[] workers=[0 1]"
if [ -n "${SIGMOND_REPO:-}" ]; then
  SIG="$SIGMOND_REPO"; export PYTHONDONTWRITEBYTECODE=1
  cpu 'AMD Ryzen 5 5560U with Radeon Graphics'; is "real sigmond: 5560U" "$(decoder_cap)" 8
  cpu 'Intel(R) N100'; is "real sigmond: N100" "$(decoder_cap)" ""
fi
echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

#!/bin/bash
# test-radionet-mdb.sh — a radio stream crosses the site tunnel only to the
# hosts that joined it, and never stops for one that did.
#
# ⛔ WHY THIS EXISTS.  Once one host joins a group, the kernel's VXLAN copies it
# to every peer (KFS 2026-12-26: 44 Mb/s of streams became 174 Mb/s).
# sigmond-radionet-mdb steers each group to its joiners.  The danger is the
# opposite fault: after a restart, the first host heard gets an entry, and that
# entry cuts off every other member not heard yet.  The live part holds two
# hosts on one stream through a restart and counts what each one misses.
#
#   usage: ./test-radionet-mdb.sh [path/to/firstboot-v3.sh]
#   The live part needs root on Linux; it works in network namespaces of its
#   own and touches no interface of the machine.  Without root it is skipped.
set -u
SRC="${1:-$(dirname "$0")/firstboot-v3.sh}"
[ -f "$SRC" ] || { echo "FATAL: no firstboot-v3.sh at $SRC"; exit 1; }
WORK=$(mktemp -d); NS="rnm$$"; PIDS=
cleanup(){
    # shellcheck disable=SC2086  # a word list
    [ -n "$PIDS" ] && kill $PIDS 2>/dev/null; wait 2>/dev/null
    for n in sw h1 h2 h3 vm; do ip netns del "$NS$n" 2>/dev/null; done
    rm -rf "$WORK"; }
trap cleanup EXIT
PASS=0; FAIL=0
chk(){ # chk <desc> <got> <want>
    if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ok    %s\n' "$1"
    else FAIL=$((FAIL+1)); printf '  FAIL  %s\n        want: %s\n        got : %s\n' "$1" "$3" "$2"; fi; }
finish(){ echo; echo "passed $PASS, failed $FAIL"; [ "$FAIL" -eq 0 ]; exit $?; }

awk "/^cat > \/usr\/local\/sbin\/sigmond-radionet-mdb <<'RADIONETMDBEOF'\$/,/^RADIONETMDBEOF\$/" "$SRC" \
    | sed '1d;$d' > "$WORK/mdb.py"
[ -s "$WORK/mdb.py" ] || { echo "FATAL: could not extract sigmond-radionet-mdb from $SRC"; exit 1; }
unit=$(awk "/^cat > \/etc\/systemd\/system\/sigmond-radionet-mdb.service/,/^RNMDBEOF\$/" "$SRC")

echo "service"
chk "inert without a site config"  "$(echo "$unit" | grep -c '^ConditionPathExists=/etc/sigmond/radionet.conf$')" 1
chk "cleans up after a kill -9"    "$(echo "$unit" | grep -c '^ExecStopPost=.*sigmond-radionet-mdb --flush$')" 1
chk "enabled by firstboot"         "$(grep -c '^systemctl enable sigmond-radionet-mdb.service' "$SRC")" 1
chk "started by setup"             "$(grep -c '^    systemctl enable --now sigmond-radionet-mdb.service' "$SRC")" 1

echo "reading joins"
python3 - "$WORK/mdb.py" > "$WORK/unit.out" 2>&1 <<'PY'
import importlib.util, socket, struct, sys
spec = importlib.util.spec_from_file_location("mdb", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
A, B = "02:00:00:00:00:0a", "02:00:00:00:00:0b"
m.refresh_fdb = lambda: m.mac2vtep.update({A: "10.0.0.2", B: "10.0.0.3"})
m.log = lambda *_: None
have = set()
m.mdb = lambda op, pairs: have.update(pairs) if op == "add" else have.difference_update(pairs)
m.current_mdb = lambda: set(have)
def v3(*recs):
    b = struct.pack("!BBHHH", 0x22, 0, 0, 0, len(recs))
    for t, g, srcs in recs:
        b += struct.pack("!BBH", t, 0, len(srcs)) + socket.inet_aton(g) + b"".join(map(socket.inet_aton, srcs))
    return b
G, H = "239.1.2.3", "239.9.9.9"
def t(name, ok): print(("ok " if ok else "BAD ") + name)
m.parse_igmp(A, v3((4, G, []), (2, H, [])), 0); m.reconcile(0)
t("IGMPv3 joins, two groups in one report", have == {(G, "10.0.0.2"), (H, "10.0.0.2")})
m.parse_igmp(B, v3((4, G, [])), 1); m.reconcile(1)
t("a second host is added beside the first", (G, "10.0.0.3") in have and (G, "10.0.0.2") in have)
m.parse_igmp(A, v3((3, G, [])), 2); m.reconcile(3)
t("a leave does not cut the host off at once", (G, "10.0.0.2") in have)
m.reconcile(40)
t("a leave takes effect, for that host only", (G, "10.0.0.2") not in have and (G, "10.0.0.3") in have)
m.parse_igmp(B, v3((2, G, [])), 200); m.reconcile(300)
t("an answered query keeps the host", (G, "10.0.0.3") in have)
m.reconcile(600)
t("a silent host expires", not have)
m.parse_igmp(A, v3((4, "224.0.0.251", []), (4, "224.0.0.22", [])), 601); m.reconcile(601)
t("link-local groups are never steered", not have)
m.parse_igmp(A, struct.pack("!BBH", 0x16, 0, 0) + socket.inet_aton(G), 602); m.reconcile(602)
t("IGMPv2 join", have == {(G, "10.0.0.2")})
m.parse_igmp(A, v3((3, H, ["10.1.1.1"])), 603); m.reconcile(603)
t("a source-specific join counts as a join", (H, "10.0.0.2") in have)
m.parse_igmp(A, struct.pack("!BBHHH", 0x22, 0, 0, 0, 9) + b"\x04\x00", 604)
t("a cut-short report does not crash it", True)
PY
while read -r verdict name; do chk "$name" "$verdict" ok; done < "$WORK/unit.out"
chk "every case ran" "$(wc -l < "$WORK/unit.out" | tr -d ' ')" 10

if [ "$(uname)" != Linux ] || [ "$(id -u)" != 0 ]; then echo; echo "live part skipped (needs root on Linux)"; finish; fi

# ── live: one sender behind a bridge, two peer hosts, real tunnels ──────────
cat > "$WORK/send.py" <<'PY'
import socket, struct, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 1)
s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(sys.argv[1]))
n, t = 0, time.monotonic()
while True:
    s.sendto(struct.pack("!I", n) + b"x" * 1000, ("239.1.2.3", 5004)); n += 1
    t += 0.005; time.sleep(max(0, t - time.monotonic()))
PY
cat > "$WORK/recv.py" <<'PY'
# recv.py <iface address> <log>: joins, then appends "packets missed" as it goes
import socket, struct, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
s.bind(("239.1.2.3", 5004)); t0 = time.monotonic()
s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton("239.1.2.3") + socket.inet_aton(sys.argv[1]))
got = missed = 0; last = None; first = None; shown = 0
while True:
    n = struct.unpack("!I", s.recv(2000)[:4])[0]
    if first is None: first = time.monotonic() - t0
    if last is not None and n > last + 1: missed += n - last - 1
    last = n; got += 1
    if time.monotonic() - shown > .2:
        shown = time.monotonic(); open(sys.argv[2], "w").write(f"{got} {missed} {first:.2f}\n")
PY
inns(){ local n=$1; shift; ip netns exec "$NS$n" "$@"; }
bg(){ # bg <host> <command...>; exec, so that $! is the program and not a shell around it
    local n=$1; shift; ( exec ip netns exec "$NS$n" "$@" ) & PIDS="$PIDS $!"; }
into(){ inns "$1" cat /sys/class/net/lan0/statistics/rx_packets; }
rate(){ # packets a second into host $1 over 2 s, as none / one stream
    local a b; a=$(into "$1"); sleep 2; b=$(into "$1")
    if [ $((b - a)) -gt 300 ]; then echo stream; elif [ $((b - a)) -lt 60 ]; then echo none; else echo "partial:$((b-a))"; fi; }
field(){ cut -d' ' -f"$2" "$WORK/$1" 2>/dev/null || echo 0; }
entries(){ inns h1 bridge mdb show dev vxradio | grep -c ' dst '; }

live(){ # live <4|6>
    local fam=$1 i addr peers extra d pid
    echo "live, IPv$fam between the hosts"
    for i in sw h1 h2 h3 vm; do ip netns del "$NS$i" 2>/dev/null; ip netns add "$NS$i"; inns "$i" ip link set lo up; done
    inns sw ip link add br0 type bridge mcast_snooping 0; inns sw ip link set br0 up
    for i in 1 2 3; do
        ip link add "p$i" netns "${NS}sw" type veth peer name lan0 netns "${NS}h$i"
        inns sw ip link set "p$i" master br0 up; inns "h$i" ip link set lan0 up
        if [ "$fam" = 4 ]; then addr=192.0.2.$i/24 extra=; else addr=fd00:77::$i/64 extra="local ::"; fi
        inns "h$i" ip addr add "$addr" dev lan0 $([ "$fam" = 6 ] && echo nodad)
        # shellcheck disable=SC2086  # two words or none
        inns "h$i" ip link add vxradio mtu 1430 type vxlan id 4159 dstport 4789 dev lan0 $extra || { chk "tunnel made" no yes; return; }
        inns "h$i" ip link set vxradio up
    done
    if [ "$fam" = 4 ]; then peers="192.0.2.1 192.0.2.2 192.0.2.3"; else peers="fd00:77::1 fd00:77::2 fd00:77::3"; fi
    i=0; for d in $peers; do i=$((i+1)); for h in 1 2 3; do
        [ "$h" = "$i" ] || inns "h$h" bridge fdb append 00:00:00:00:00:00 dev vxradio dst "$d"; done; done
    # h1's radio bridge, set as sigmond-radionet sets it, but with a query every 4 s.
    inns h1 ip link add vmbr9 type bridge mcast_snooping 1 mcast_querier 1 mcast_igmp_version 3 \
        mcast_query_interval 400 mcast_startup_query_interval 400 mcast_query_response_interval 200 mcast_membership_interval 1000
    inns h1 ip link set vxradio master vmbr9; inns h1 ip addr add 10.98.0.1/24 dev vmbr9; inns h1 ip link set vmbr9 up
    inns h1 bridge link set dev vxradio mcast_router 0 mcast_flood off
    ip link add tap netns "${NS}h1" type veth peer name eth0 netns "${NS}vm"
    inns h1 ip link set tap master vmbr9 up; inns vm ip addr add 10.98.0.101/24 dev eth0; inns vm ip link set eth0 up
    for i in 2 3; do inns "h$i" ip addr add "10.98.0.$i/24" dev vxradio; done
    sleep 6
    bg vm python3 "$WORK/send.py" 10.98.0.101
    sleep 1
    chk "nothing crosses before a join"            "$(rate h2)/$(rate h3)" none/none
    rm -f "$WORK/r2" "$WORK/r3"
    bg h2 python3 "$WORK/recv.py" 10.98.0.2 "$WORK/r2"; sleep 2
    chk "without the service, a host that never joined gets a copy" "$(rate h2)/$(rate h3)" stream/stream

    export RADIONET_MDB_LEARN=7 RADIONET_MDB_HOLD=10 RADIONET_MDB_TICK=1
    bg h1 python3 "$WORK/mdb.py"; pid=$!
    sleep 2
    chk "while it learns, everyone still gets it"  "$(rate h2)/$(rate h3)" stream/stream
    sleep 6
    chk "then only the host that joined"           "$(rate h2)/$(rate h3)" stream/none
    bg h3 python3 "$WORK/recv.py" 10.98.0.3 "$WORK/r3"; sleep 2
    chk "a second host's join brings it there"     "$(rate h2)/$(rate h3)" stream/stream
    chk "within a second of its join"              "$(field r3 3 | awk '{print ($1 < 1) ? "yes" : $1}')" yes
    local m2 m3; m2=$(field r2 2); m3=$(field r3 2)
    for i in 1 2 3; do
        kill "$pid"; wait "$pid" 2>/dev/null; [ "$i" = 1 ] && chk "stopping removes every entry" "$(entries)" 0
        sleep 1.3
        bg h1 python3 "$WORK/mdb.py"; pid=$!; sleep 10
    done
    chk "steering again after the restarts"        "$(entries)" 2
    chk "three restarts cost neither host a packet" "$(( $(field r2 2) - m2 ))/$(( $(field r3 2) - m3 ))" 0/0
    pkill -f "$WORK/recv.py 10.98.0.3"; sleep 14
    chk "a host that goes away stops getting it"   "$(rate h2)/$(rate h3)" stream/none
    chk "the other host missed nothing"            "$(( $(field r2 2) - m2 ))" 0
    kill -9 "$pid"; wait "$pid" 2>/dev/null
    inns h1 python3 "$WORK/mdb.py" --flush >/dev/null
    chk "--flush cleans up after a kill -9"        "$(entries)" 0
    # shellcheck disable=SC2086
    kill $PIDS 2>/dev/null; wait 2>/dev/null; PIDS=
}
export PATH="$PATH:/usr/sbin:/sbin"
modprobe vxlan 2>/dev/null
live 4
live 6
finish

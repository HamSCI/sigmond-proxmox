#!/bin/bash
# test-location-check-distance.sh -- sigmond-location-check measures movement
# in metres, not raw degrees, and a move inside the same 6-char grid never
# bounces the recorders.  No VM, no root.
#
# Why: at the South Pole (KC4AAA-2, lat -89.998, 2026-12-08) a 0.0005 deg
# longitude step is under a centimetre, so GPSDO jitter tripped the raw-degree
# test on every 2-minute tick: a .bak-location-* per run, a re-render, and
# psk-recorder@KC4AAA-2 restarted 896 times.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/sigmond-location-check"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/gpsdo"
for n in smd systemctl; do
    printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\n' "$n" "$T" > "$T/bin/$n"
done
printf '#!/bin/bash\ncat >/dev/null\n' > "$T/bin/systemd-cat"
chmod +x "$T/bin/"*
grid() { python3 - "$1" "$2" <<'PY'
import sys
lat, lon = float(sys.argv[1]) + 90.0, float(sys.argv[2]) + 180.0
print(chr(65 + int(lon // 20)) + chr(65 + int(lat // 10)) + str(int((lon % 20) // 2))
      + str(int(lat % 10)) + chr(97 + int((lon % 2) * 12)) + chr(97 + int((lat % 1) * 24)))
PY
}
setup() {  # setup PROFILE_LAT PROFILE_LON GPS_LAT GPS_LON
    printf '[station]\ncallsign = "N0CALL"\nlatitude = %s\nlongitude = %s\ngrid_square = "%s"\nlocation_source = "gpsdo"\n' \
        "$1" "$2" "$(grid "$1" "$2")" > "$T/sp.toml"
    printf '{"health": {"latitude": %s, "longitude": %s, "gps_fix": "3D", "sats_used": 8, "fix_age_sec": 5}}\n' \
        "$3" "$4" > "$T/gpsdo/a.json"
    rm -f "$T/calls" "$T"/sp.toml.bak-location-*
}
run() {
    PATH="$T/bin:$PATH" SIGMOND_SITE_PROFILE="$T/sp.toml" SIGMOND_GPSDO_DIR="$T/gpsdo" \
        SIGMOND_LIFECYCLE_LOCK="$T/lifecycle.lock" bash "$SRC"
}
fail=0
check() { if eval "$2"; then echo "  ok   $1"; else echo "  FAIL $1"; fail=1; fi; }
nobak() { ! ls "$T"/sp.toml.bak-location-* >/dev/null 2>&1; }

# 1. South Pole jitter: longitude 29.2807 -> 29.3002 is ~7 cm at -89.99825.
setup -89.99825 29.2807 -89.99825 29.3002
run
check "pole jitter: no smd or systemctl call" '[ ! -e "$T/calls" ]'
check "pole jitter: no backup" 'nobak'
check "pole jitter: profile unchanged" 'grep -q "^longitude = 29.2807" "$T/sp.toml"'

# 1b. South Pole on a subsquare boundary (KC4AAA-1, 2026-12-09): lon 29.4152
#     (KA40qa) -> 29.4195 (KA40ra) is a few cm at -89.99824, but the 6-char
#     grid flips.  Without a real move, a grid flip is noise: nothing happens.
setup -89.99824 29.4152 -89.99824 29.4195
run
check "pole grid flip: no call" '[ ! -e "$T/calls" ]'
check "pole grid flip: no backup" 'nobak'
check "pole grid flip: grid kept" 'grep -q "^longitude = 29.4152" "$T/sp.toml"'

# 2. Mid-latitude jitter, ~10 m: nothing happens.
setup 41.40000 -75.66000 41.40009 -75.66000
run
check "10 m jitter: no call" '[ ! -e "$T/calls" ]'

# 3. A real move of ~200 m inside the same grid: record it quietly.
setup 41.40000 -75.66000 41.40180 -75.66000
run
check "same-grid move: latitude recorded" 'grep -q "^latitude = 41.4018" "$T/sp.toml"'
check "same-grid move: recorders NOT restarted" '! grep -q "try-restart" "$T/calls" 2>/dev/null'
check "same-grid move: no backup" 'nobak'

# 4. A move to a new grid: full update, backup, recorders restarted.
setup 41.40000 -75.66000 41.50000 -75.66000
run
check "new grid: latitude recorded" 'grep -q "^latitude = 41.5" "$T/sp.toml"'
check "new grid: recorders restarted" 'grep -q "systemctl try-restart" "$T/calls"'
check "new grid: one backup" '[ "$(ls "$T"/sp.toml.bak-location-* | wc -l)" -eq 1 ]'

# 5. Backups are capped at the newest 5.
setup 41.40000 -75.66000 41.50000 -75.66000
for i in 1 2 3 4 5 6 7; do : > "$T/sp.toml.bak-location-2026010${i}-000000"; done
run
check "backups capped at 5" '[ "$(ls "$T"/sp.toml.bak-location-* | wc -l)" -eq 5 ]'

[ $fail -eq 0 ] && echo "PASS" || echo "FAIL"
exit $fail

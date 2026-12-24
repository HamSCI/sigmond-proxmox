#!/bin/bash
# sigmond-password-recorded: the panel hides the station password only after
# the installer types it back from the written copy (sigmond
# docs/superpowers/specs/2026-12-24-station-password-recorded-and-reset-design.md).
# Runs the heredoc cut out of firstboot-v3.sh against a fake password file, a
# file standing in for the terminal, and stub id/systemctl.  Nothing here
# touches /root or the real panel.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
FB="${1:-$HERE/firstboot-v3.sh}"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok(){ echo "  ✓ $1"; pass=$((pass + 1)); }
bad(){ echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; fail=$((fail + 1)); }

sed -n "/^cat > \/usr\/local\/sbin\/sigmond-password-recorded <<'SPREOF'$/,/^SPREOF$/p" "$FB" \
    | sed '1d;$d' > "$TMP/recorded"
[ -s "$TMP/recorded" ] || { echo "FATAL: no sigmond-password-recorded heredoc in $FB"; exit 1; }
mkdir -p "$TMP/bin"
printf '#!/bin/bash\necho 0\n' > "$TMP/bin/id"
printf '#!/bin/bash\necho "systemctl $*" >> "%s/calls"\n' "$TMP" > "$TMP/bin/systemctl"
printf '#!/bin/bash\nexit 1\n' > "$TMP/bin/stty"
chmod +x "$TMP/bin"/*
PW=abcd-efgh-jkmn-pqrs-tuvw

# run <answers or -> [args...]: answers go in a file that stands for the terminal; "-" means no terminal
run(){
    local answers="$1"; shift
    printf '%s\n' "$PW" > "$TMP/pwfile"; : > "$TMP/calls"
    local tty="$TMP/tty"
    if [ "$answers" = - ]; then tty="$TMP/no-such-tty"; else printf '%b' "$answers" > "$tty"; fi
    PATH="$TMP/bin:$PATH" SIGMOND_STATION_PW_FILE="$TMP/pwfile" SIGMOND_PW_TTY="$tty" \
        bash "$TMP/recorded" "$@" > "$TMP/out" 2>&1
    echo $?
}

echo "── typing it back ─────────────────────────────────────────────────"
rc=$(run "$PW\n")
[ "$rc" = 0 ] && [ ! -e "$TMP/pwfile" ] && grep -q "sigmond-issue" "$TMP/calls" \
    && ok "the right password removes the file and repaints the panel" \
    || bad "a match did not record (rc=$rc)" "$(cat "$TMP/out")"
grep -q "password manager" "$TMP/out" && grep -q "Never tape it to the station" "$TMP/out" \
    && ok "it prints the safekeeping advice" || bad "no advice" "$(cat "$TMP/out")"
grep -q "$PW" "$TMP/out" && bad "the password appears in the output" || ok "the password never appears in the output"

rc=$(run "wrong\n$PW\n")
[ "$rc" = 0 ] && [ ! -e "$TMP/pwfile" ] && ok "a miss, then the right password, records" || bad "second try failed (rc=$rc)"

rc=$(run "a\nb\nc\n$PW\n")
[ "$rc" = 1 ] && [ -e "$TMP/pwfile" ] && ! grep -q sigmond-issue "$TMP/calls" \
    && ok "three misses keep the file and the panel" || bad "three misses: rc=$rc" "$(cat "$TMP/out")"

echo "── without a terminal ─────────────────────────────────────────────"
rc=$(run -)
[ "$rc" = 2 ] && [ -e "$TMP/pwfile" ] && grep -q -- "--vaulted" "$TMP/out" \
    && ok "no terminal and no --vaulted: refused, file kept, says --vaulted" || bad "no tty: rc=$rc" "$(cat "$TMP/out")"

rc=$(run - --vaulted)
[ "$rc" = 0 ] && [ ! -e "$TMP/pwfile" ] && ok "--vaulted records without a terminal" || bad "--vaulted: rc=$rc"

echo "── nothing to record ──────────────────────────────────────────────"
rm -f "$TMP/pwfile"; : > "$TMP/calls"
PATH="$TMP/bin:$PATH" SIGMOND_STATION_PW_FILE="$TMP/pwfile" SIGMOND_PW_TTY="$TMP/tty" \
    bash "$TMP/recorded" > "$TMP/out" 2>&1; rc=$?
[ "$rc" = 0 ] && grep -qi "nothing to record" "$TMP/out" && ok "no file: says so, exit 0" || bad "no file: rc=$rc" "$(cat "$TMP/out")"

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
[ "$fail" -eq 0 ]

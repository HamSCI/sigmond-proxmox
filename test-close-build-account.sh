#!/bin/bash
# Tests for close-build-account.sh: the real script and the real userdel on a scratch tree.
# Needs root, or a kernel that allows user namespaces.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$(id -u)" != 0 ]; then exec unshare -r bash "$HERE/$(basename "$0")"; fi
export PATH="/usr/sbin:/sbin:$PATH"
S="$HERE/close-build-account.sh"; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok(){ echo "  ok    $1"; pass=$((pass+1)); }
bad(){ echo "  FAIL  $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/        /'; fail=$((fail+1)); }
tree(){
    R="$T/$1"; mkdir -p "$R"/etc/{sudoers.d,ssh,default} "$R"/root/.ssh "$R"/home/{build,hamsci}/.ssh "$R"/{opt,tmp,var/mail}
    printf 'root:x:0:0:root:/root:/bin/bash\nbuild:x:1000:1000::/home/build:/bin/bash\nhamsci:x:1001:1001::/home/hamsci:/bin/bash\n' > "$R/etc/passwd"
    printf 'root:x:0:\nbuild:x:1000:\nsigmond:x:989:build,wsprrec\nhamsci:x:1001:\n' > "$R/etc/group"
    printf 'root:*:20000:0:99999:7:::\nbuild:!:20000:0:99999:7:::\nhamsci:!:20000:0:99999:7:::\n' > "$R/etc/shadow"
    printf 'root:*::\nbuild:!::\nsigmond:!::build,wsprrec\nhamsci:!::\n' > "$R/etc/gshadow"
    printf 'build:100000:65536\n' > "$R/etc/subuid"; cp "$R/etc/subuid" "$R/etc/subgid"; echo 'USERGROUPS_ENAB yes' > "$R/etc/login.defs"
    printf '# Created by cloud-init\n\n# User rules for build\nbuild ALL=(ALL) NOPASSWD:ALL\n' > "$R/etc/sudoers.d/90-cloud-init-users"
    echo 'hamsci ALL=(ALL) NOPASSWD:ALL' > "$R/etc/sudoers.d/hamsci"
    echo 'ssh-ed25519 AAAA appliance-test-key' > "$R/home/build/.ssh/authorized_keys"
    echo 'ssh-ed25519 BBBB operator' > "$R/home/hamsci/.ssh/authorized_keys"
}
run(){ out=$(ROOT="$R" bash "$S" 2>&1); rc=$?; }
closed(){ printf '%s\n' "$out" | grep -q '^### BUILD ACCOUNT CLOSED'; }

tree good; run
[ $rc = 0 ] && closed && ok "a normal VM: closed" || bad "a normal VM: closed" "$out"
grep -q build "$R"/etc/passwd "$R"/etc/shadow "$R"/etc/group && bad "no account file names build" "$(grep -n build "$R"/etc/{passwd,shadow,group})" || ok "no account file names build"
[ ! -e "$R/home/build" ] && ok "its home and key are gone" || bad "its home and key are gone"
[ ! -e "$R/etc/sudoers.d/90-cloud-init-users" ] && ok "its sudo rule is gone" || bad "its sudo rule is gone"
grep -q '^hamsci:' "$R/etc/passwd" && [ -s "$R/home/hamsci/.ssh/authorized_keys" ] && [ -s "$R/etc/sudoers.d/hamsci" ] \
    && ok "hamsci keeps its account, key and sudo" || bad "hamsci keeps its account, key and sudo"
grep -q '^sigmond:x:989:wsprrec$' "$R/etc/group" && ok "the sigmond group keeps its other members" || bad "the sigmond group keeps its other members" "$(cat "$R/etc/group")"
run; [ $rc = 0 ] && closed && ok "a second run changes nothing and passes" || bad "a second run" "$out"

tree shared; echo 'other ALL=(ALL) ALL' >> "$R/etc/sudoers.d/90-cloud-init-users"; run
closed && grep -q '^other' "$R/etc/sudoers.d/90-cloud-init-users" && ! grep -q build "$R/etc/sudoers.d/90-cloud-init-users" \
    && ok "another account's rule in the same file stays" || bad "another account's rule in the same file stays" "$out"

tree nohamsci; sed -i /^hamsci/d "$R/etc/passwd"; run
[ $rc != 0 ] && ! closed && grep -q '^build:' "$R/etc/passwd" && ok "refuses when hamsci is missing, and changes nothing" || bad "refuses when hamsci is missing" "$out"
tree nosudo; rm "$R/etc/sudoers.d/hamsci"; run
[ $rc != 0 ] && ! closed && grep -q '^build:' "$R/etc/passwd" && ok "refuses when hamsci has no sudo" || bad "refuses when hamsci has no sudo" "$out"
tree elsewhere; cat "$R/home/build/.ssh/authorized_keys" >> "$R/home/hamsci/.ssh/authorized_keys"; run
[ $rc != 0 ] && ! closed && ok "refuses when another account holds the build key" || bad "refuses when another account holds the build key" "$out"

# This scratch tree belongs to number 0, so an account numbered 0 owns files outside its home.
tree owns; sed -i 's/^build:x:1000:/build:x:0:/' "$R/etc/passwd"; run
[ $rc != 0 ] && ! closed && [ -e "$R/home/build" ] && ok "refuses when build owns files elsewhere, and changes nothing" || bad "refuses when build owns files elsewhere" "$out"

# ── the build and the nested test use it ──
G="$HERE/build-golden-vm.sh"; N="$HERE/test-nested-v3.sh"
l1=$(grep -n 'close-build-account.sh --halt' "$G" | cut -d: -f1); l2=$(grep -n '^qemu-img convert' "$G" | cut -d: -f1)
[ -n "$l1" ] && [ -n "$l2" ] && [ "$l1" -lt "$l2" ] && ok "the build closes the account before it writes the template" || bad "the build closes the account before it writes the template"
sed -n "$((l1+1)),\$p" "$G" | grep -q '\$SSH\b' && bad "the build logs in again after closing the account" || ok "the build never logs in after closing the account"
grep -q 'close-build-account.sh build@' "$G" && ok "the build copies the script in" || bad "the build copies the script in"
grep -q 'BA-LOOKED' "$N" && ok "the nested test looks for the account" || bad "the nested test looks for the account"
echo "test-close-build-account.sh: $pass passed, $fail failed"; [ "$fail" = 0 ]

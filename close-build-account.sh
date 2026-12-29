#!/bin/bash
# close-build-account.sh [--halt] -- the last thing build-golden-vm.sh runs inside the golden VM.
#
# The build logs in to the VM as `build`: one ssh key, the same for every image, and sudo without a
# password.  Every image through v3.103 left that account on the station, so whoever held the build
# rig's private key had root on each VM they could reach (found 2026-12-29).  This removes the
# account, its home, its key and its sudo rule, then checks that they went.
#
# It runs as root, over the build account's own ssh session: nobody can log in again afterwards, so
# --halt shuts the VM down from here.  The caller looks for the line "### BUILD ACCOUNT CLOSED".
#
# ROOT points the tests at a scratch tree.
set -u
ROOT="${ROOT:-}"
USER_NAME=build
fatal(){ echo "### FATAL: close-build-account: $*"; exit 1; }

# main holds everything: bash reads a script as it goes, and userdel deletes this file.
main(){
    local halt=0 f left uid
    [ "${1:-}" = --halt ] && halt=1
    [ "$(id -u)" = 0 ] || fatal "run as root"
    cd / || fatal "cannot leave the build account's home"

    # Somebody must still be able to log in and use sudo.
    grep -q '^hamsci:' "$ROOT/etc/passwd" || fatal "no hamsci account; the station would have no login"
    grep -q '^hamsci ALL=(ALL) NOPASSWD:ALL$' "$ROOT/etc/sudoers.d/hamsci" 2>/dev/null \
        || fatal "hamsci has no sudo rule"

    if grep -q "^$USER_NAME:" "$ROOT/etc/passwd"; then
        # Files it owns elsewhere would fall to whoever gets its number next.  None did on v3.103.
        uid=$(awk -F: -v u="$USER_NAME" '$1 == u {print $3; exit}' "$ROOT/etc/passwd")
        [[ "$uid" =~ ^[0-9]+$ ]] || fatal "cannot read $USER_NAME's number from /etc/passwd"
        left=$(find "$ROOT/" -xdev \( -path "$ROOT/home/$USER_NAME" -o -path "$ROOT/proc" -o -path "$ROOT/tmp" \
                   -o -path "$ROOT/var/tmp" -o -path "$ROOT/run" \) -prune \
                   -o -uid "$uid" -print 2>/dev/null | head -20)
        [ -z "$left" ] || fatal "$USER_NAME still owns files outside its home:"$'\n'"$left"
        # -f: the session running this belongs to it.
        userdel ${ROOT:+--prefix "$ROOT"} -f -r "$USER_NAME" 2>&1 | grep -v 'mail spool\|currently used by process'
    fi

    # cloud-init wrote its rule from the seed.  Take out this account's lines, and the file if no
    # rule stays in it.
    for f in "$ROOT"/etc/sudoers.d/*; do
        [ -f "$f" ] && grep -q "^$USER_NAME[[:space:]]" "$f" || continue
        sed -i "/^$USER_NAME[[:space:]]/d; /^# User rules for $USER_NAME\$/d" "$f"
        grep -qE '^[[:space:]]*[^#[:space:]]' "$f" || rm -f "$f"
    done

    grep -q "^$USER_NAME:" "$ROOT/etc/passwd" && fatal "the account is still there"
    [ -e "$ROOT/home/$USER_NAME" ] && fatal "/home/$USER_NAME is still there"
    grep -rqs "^$USER_NAME[[:space:]]" "$ROOT/etc/sudoers" "$ROOT/etc/sudoers.d" && fatal "a sudo rule still names it"
    grep -rqs 'appliance-test-key' "$ROOT/root/.ssh" "$ROOT"/home/*/.ssh "$ROOT/etc/ssh" \
        && fatal "another account still accepts the build key"
    [ -n "$ROOT" ] || visudo -cq || fatal "sudo's settings no longer parse"
    echo "### BUILD ACCOUNT CLOSED"
    if [ "$halt" = 1 ]; then sync; shutdown -h now; fi
    exit 0
}
main "$@"

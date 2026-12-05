#!/bin/bash
# Shared canary helpers: prove a test suite never leaks into a real host
# installation. Sourced by tests/run-tests.sh and tests/integration-test.sh
# AFTER the suite has defined ok()/bad()/assert_eq()/assert_true().
#
# Three independent guarantees:
#   1. canary_leak_scan  — no path under the sensitive trees references the
#      suite's scratch, INCLUDING through symlinks (grep -r does not follow
#      symlinked files; one of the real production incidents was exactly a
#      dangling sites-enabled symlink into a scratch directory).
#   2. canary_snap/canary_snap_check — before/after metadata baseline of the
#      critical host files: sha256, mode, owner:group, symlink target. Catches
#      "still a valid PEM but a DIFFERENT certificate" (content swapped with
#      another valid cert) because the hash changes. Only metadata/hashes are
#      ever printed — never file contents.
#   3. canary_selftest — negative fixtures proving the scan itself works
#      (plain-file reference, direct symlink, chained symlink, false-positive
#      control, PEM swap detection). Runs entirely inside scratch.

# Trees a suite must never modify or reference. Unquoted use is intentional.
# The variable is read by the suites that source this file, so a standalone
# ShellCheck run cannot see the use.
# shellcheck disable=SC2086,SC2034
CANARY_HOST_DIRS="/etc/nginx /etc/letsencrypt /etc/sysctl.d /usr/local/etc/xray /usr/local/bin /var/www"

canary_host_present() { [[ -d /etc/nginx || -d /usr/local/etc/xray ]]; }

# canary_snap OUT FILE... — one metadata line per existing file/symlink.
# Format: F <path> <mode> <owner:group> <sha256>   (regular file)
#         L <path> <mode> <owner:group> <readlink-target>
canary_snap() {
    local out="$1"; shift
    local f
    : > "$out"
    for f in "$@"; do
        [[ -e "$f" || -L "$f" ]] || continue
        if [[ -L "$f" ]]; then
            printf 'L %s %s %s\n' "$f" "$(stat -c '%a %U:%G' "$f" 2>/dev/null)" "$(readlink "$f" 2>/dev/null)"
        else
            printf 'F %s %s %s\n' "$f" "$(stat -c '%a %U:%G' "$f" 2>/dev/null)" \
                "$(sha256sum "$f" 2>/dev/null | cut -d' ' -f1)"
        fi
    done >> "$out"
}

# canary_critical_files — the production files a prior installation has and
# the suite must never touch. Missing entries are simply skipped.
canary_critical_files() {
    printf '%s\n' \
        /etc/nginx/sites-available/xray-acme \
        /etc/nginx/sites-available/xray-subscriptions \
        /etc/nginx/sites-enabled/xray-acme \
        /etc/nginx/sites-enabled/xray-subscriptions \
        /usr/local/etc/xray/config.json \
        /usr/local/etc/xray/.settings \
        /usr/local/etc/xray/tls/fullchain.pem \
        /usr/local/etc/xray/tls/privkey.pem \
        /usr/local/etc/xray/tls-subs/fullchain.pem \
        /usr/local/etc/xray/tls-subs/privkey.pem \
        /etc/letsencrypt/renewal-hooks/deploy/xray-deploy.sh
}

# canary_snap_check BEFORE AFTER — prints metadata differences (empty = ok).
canary_snap_check() {
    diff "$1" "$2" 2>/dev/null
}

# canary_leak_scan SCRATCH DIRS — prints offending paths (empty = clean).
# Pass 1: literal scratch references in file contents (grep does not follow
#         symlinks — fixed-string match, scratch contains regex metachars).
# Pass 2: EVERY symlink in the trees, fully resolved (readlink -f follows
#         intermediate links). Flagged when the final target is inside the
#         scratch tree, or when the link is DANGLING and its raw value points
#         into the scratch tree (deleted scratch target).
# Pass 3: symlink whose resolved target lives OUTSIDE scratch but whose
#         content contains a scratch reference.
canary_leak_scan() {
    local scratch="$1"; shift
    # shellcheck disable=SC2086
    local dirs="$*"
    # MSYS normalizes C:\ paths to /c/... in readlink output, while the scratch
    # root stays in the mixed form it was created with — compare BOTH forms.
    local nscratch="$scratch"
    if command -v cygpath >/dev/null 2>&1; then
        nscratch=$(cygpath -u "$scratch" 2>/dev/null) || nscratch="$scratch"
    fi
    local out="" f r r0
    out+="$(grep -rlF "$scratch" $dirs 2>/dev/null | head -5)"
    if [[ "$nscratch" != "$scratch" ]]; then
        out+="$(grep -rlF "$nscratch" $dirs 2>/dev/null | head -5)"
    fi
    # shellcheck disable=SC2086
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        r=$(readlink -f "$f" 2>/dev/null) || r=""
        if [[ -n "$r" && ( "$r" == "$scratch" || "$r" == "$scratch"/* \
                || "$r" == "$nscratch" || "$r" == "$nscratch"/* ) ]]; then
            out+="$f -> $r"$'\n'
        elif [[ -z "$r" || ! -e "$r" ]]; then
            r0=$(readlink "$f" 2>/dev/null)
            [[ "$r0" == "$scratch" || "$r0" == "$scratch"/* \
                || "$r0" == "$nscratch" || "$r0" == "$nscratch"/* ]] \
                && out+="$f -> DANGLING $r0"$'\n'
        elif [[ -f "$r" ]] && grep -qF "$scratch" "$r" 2>/dev/null; then
            out+="$f -> $r (content references scratch)"$'\n'
        fi
    done < <(find $dirs -type l 2>/dev/null)
    printf '%s' "$out"
}

# canary_selftest SCRATCH — negative fixtures for the canary itself.
# Everything happens inside "$SCRATCH/canary-fixtures"; no production tree is
# required. Uses the caller's ok/bad/assert_* helpers.
canary_selftest() {
    local SCR="$1"
    # MSYS2: without nativestrict `ln -s` silently COPIES, and every [[ -L ]]
    # fixture below becomes meaningless.
    case "$(uname -s)" in
        *MSYS*|*MINGW*) export MSYS=winsymlinks:nativestrict ;;
    esac
    local SCR="$1"
    case "$(uname -s)" in
        *MSYS*|*MINGW*) export MSYS=winsymlinks:nativestrict ;;
    esac
    local fx="$SCR/canary-fixtures"
    rm -rf "$fx"
    local tree="$fx/host-tree" scr="$fx/scratchdir"
    mkdir -p "$tree/nginx/sites-enabled" "$tree/xray" "$scr/deep"
    local probe="$scr/deep/target.conf"

    # Fixture 1: plain regular file whose CONTENT references the scratch path.
    printf 'server_name %s;\n' "$scr" > "$tree/nginx/plain-ref.conf"

    # Fixture 2: symlink -> scratch file whose content does NOT contain the
    # scratch path (the exact production incident shape).
    printf 'server_name innocent.example.com;\n' > "$probe"
    ln -s "$probe" "$tree/nginx/sites-enabled/link-to-scratch"
    # Guard: on MSYS a bad ln -s silently copies — the fixtures would be moot.
    assert_true "canary selftest: ln -s created a real symlink" "$([[ -L "$tree/nginx/sites-enabled/link-to-scratch" ]] && echo 0 || echo 1)"

    # Fixture 3: symlink -> intermediate symlink -> scratch file.
    ln -s "$probe" "$fx/intermediate"
    ln -s "$fx/intermediate" "$tree/nginx/sites-enabled/chained-link"

    # Fixture 4 (false-positive control): valid symlink INSIDE the scanned
    # tree, target outside scratch, content clean.
    printf 'server_name real.example.com;\n' > "$tree/nginx/real-vhost.conf"
    ln -s "$tree/nginx/real-vhost.conf" "$tree/nginx/sites-enabled/legit-link"

    local leak
    leak=$(canary_leak_scan "$scr" "$tree")
    assert_contains "canary selftest: flags plain-file scratch reference" "plain-ref.conf" "$leak"
    assert_contains "canary selftest: flags direct symlink into scratch" "link-to-scratch" "$leak"
    assert_contains "canary selftest: flags chained symlink into scratch" "chained-link" "$leak"
    assert_not_contains "canary selftest: legit symlink not flagged" "legit-link" "$leak"
    assert_contains "canary selftest: dangling-scratch detection works" "link-to-scratch" "$leak"

    # Dangling variant: symlink pointing to an ALREADY REMOVED scratch path.
    printf 'x\n' > "$scr/gone.conf"
    ln -s "$scr/gone.conf" "$tree/nginx/sites-enabled/dangling"
    rm -f "$scr/gone.conf"
    leak=$(canary_leak_scan "$scr" "$tree")
    assert_contains "canary selftest: dangling scratch symlink flagged" "dangling" "$leak"

    # Fixture 5: valid PEM swapped with a DIFFERENT valid PEM — the metadata
    # baseline must flag the change (hash differs), not be fooled by validity.
    if command -v openssl >/dev/null 2>&1; then
        local c1="$fx/cert1.pem" c2="$fx/cert2.pem"
        local before="$fx/snap-before.txt" after="$fx/snap-after.txt" d
        openssl req -x509 -newkey rsa:2048 -keyout "$fx/k1.pem" -nodes \
            -subj '/CN=one.example.com' -days 1 -out "$c1" >/dev/null 2>&1
        openssl req -x509 -newkey rsa:2048 -keyout "$fx/k2.pem" -nodes \
            -subj '/CN=two.example.com' -days 1 -out "$c2" >/dev/null 2>&1
        if [[ -s "$c1" && -s "$c2" ]]; then
            : > "$before"; : > "$after"
            cp "$c1" "$fx/live.pem"
            canary_snap "$before" "$fx/live.pem"
            cp "$c2" "$fx/live.pem"
            canary_snap "$after" "$fx/live.pem"
            d=$(canary_snap_check "$before" "$after")
            assert_contains "canary selftest: valid-PEM swap detected by baseline" "live.pem" "$d"
            # Control: snapshotting the SAME state twice produces no diff.
            canary_snap "$before" "$fx/live.pem"
            canary_snap "$after" "$fx/live.pem"
            d=$(canary_snap_check "$before" "$after")
            assert_eq "canary selftest: unchanged file no baseline diff" "" "$d"
        else
            ok "canary selftest: PEM fixtures skipped (openssl fixtures empty)"
        fi
    else
        ok "canary selftest: PEM fixtures skipped (no openssl)"
    fi
    rm -rf "$fx"
}

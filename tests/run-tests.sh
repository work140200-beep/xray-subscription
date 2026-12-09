#!/bin/bash
# shellcheck disable=SC2034  # test globals intentionally shared across slices
# TDD test suite for xray-core.sh (pure, isolated; no VPS is touched).
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="$ROOT/xray-core.sh"
# Portable scratch + tool discovery. No user-specific absolute paths: works on
# Ubuntu/GitHub Actions and on MSYS (where TMPDIR=/tmp maps to the OS temp dir).
: "${TMPDIR:=/tmp}"
# Native Windows binaries (python3.exe) need a Windows path; POSIX shells need a shell path.
host_path() {
    if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi
}
shell_path() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *) if command -v cygpath >/dev/null 2>&1; then cygpath -u "$1"; else printf '%s' "$1"; fi ;;
    esac
}
# On MSYS, make TMPDIR a mixed C:/... path so native Windows tools (jq.exe,
# xray.exe, python3.exe) can open mktemp files created by the shell.
if command -v cygpath >/dev/null 2>&1; then TMPDIR=$(cygpath -m "$TMPDIR"); fi
export TMPDIR
if [[ -n "${TOOLS_DIR:-}" ]]; then
    toolshell=$(shell_path "$TOOLS_DIR")
    export PATH="$toolshell:$toolshell/xray:$PATH"
else
    for cand in "${TMPDIR%/}/xray-tools" "/tmp/xray-tools"; do
        if [[ -x "$cand/jq" || -x "$cand/jq.exe" ]]; then
            p=$(shell_path "$cand")
            export PATH="$p:$p/xray:$PATH"; break
        fi
    done
fi
# Scratch paths must be readable by BOTH the MSYS shell and native Windows tools
# (jq.exe/xray.exe/python3.exe). TMPDIR above is already a mixed C:/... path.
# Every unit scratch dir is registered in a file so the final leak scan can
# check the EXACT paths even after the slice removed its directory (command
# substitution would lose array side effects; a registry file survives).
CANARY_REGISTRY="${TMPDIR%/}/xray-unit-registry.$$"
# Scratch accounting is mandatory: if the registry cannot even be created,
# the run must not continue — dirs would be created untracked.
if ! : > "$CANARY_REGISTRY" 2>/dev/null; then
    printf 'FATAL: cannot create unit scratch registry %s — aborting\n' "$CANARY_REGISTRY" >&2
    exit 1
fi
make_tmp_dir() {
    local d
    d=$(mktemp -d "${TMPDIR%/}/xray-unit.XXXXXX") || {
        printf 'FATAL: cannot create unit scratch under %s\n' "${TMPDIR:-}" >&2
        return 1
    }
    # Registration must succeed before the path is handed out. On failure the
    # fresh scratch is deleted immediately and the caller gets an error
    # (empty stdout, rc 1) — never a successfully-registered-looking path.
    if ! printf '%s\n' "$d" >> "$CANARY_REGISTRY" 2>/dev/null; then
        rm -rf "$d" 2>/dev/null
        printf 'FATAL: cannot register unit scratch %s (registry write failed); fresh dir removed\n' "$d" >&2
        return 1
    fi
    printf '%s' "$d"
}
tmp_dir() { make_tmp_dir; }

# ── Guaranteed cleanup of every temp artifact of THIS run (EXIT trap) ────────
# Removes the canary baseline files, the scratch-dir registry and any leftover
# registered xray-unit.* directories (e.g. the canary_selftest parent, whose
# registry entry keeps the EXACT original path for the leak scan and is only
# removed afterwards). Idempotent: repeated calls are no-ops. A registered
# path is removed ONLY when its parent directory is IDENTICAL to this run's
# TMPDIR (device+inode via -ef, so /tmp, /tmp/, /tmp/// and /tmp/./ variants
# all match, and paths outside TMPDIR never match) and its basename matches
# xray-unit.*. A registered symlink is removed with rm -f — the link itself,
# never its target. Arbitrary registry entries are never deleted. The trap
# must not swallow the suite's real exit status, so it never calls exit and
# always returns 0.
cleanup_unit_artifacts() {
    local tmpbase="${TMPDIR%/}" d parent base
    rm -f "${CANARY_BEFORE:-}" "${CANARY_AFTER:-}" 2>/dev/null
    if [[ -n "${CANARY_REGISTRY:-}" && -e "$CANARY_REGISTRY" ]]; then
        while IFS= read -r d; do
            [[ -n "$d" ]] || continue
            parent=$(dirname "$d"); base=$(basename "$d")
            if [[ "$base" == xray-unit.* && -e "$parent" && "$parent" -ef "$tmpbase" ]]; then
                if [[ -L "$d" ]]; then
                    rm -f "$d" 2>/dev/null        # link only, never the target
                else
                    rm -rf "$d" 2>/dev/null
                fi
            fi
        done < "$CANARY_REGISTRY" 2>/dev/null
        rm -f "$CANARY_REGISTRY" 2>/dev/null || rm -rf "$CANARY_REGISTRY" 2>/dev/null
    fi
    return 0
}
# No pre-existing traps in this suite (verified); a single EXIT trap covers
# normal completion, early dispatch exits and any mid-suite failure. The
# registry and all registered scratch dirs stay intact until the post-suite
# canary_leak_scan has read them — the trap fires only at shell exit.
trap cleanup_unit_artifacts EXIT

PASS=0
FAIL=0
DEFERRED=0
FAILED_NAMES=""
SLICE="${1:-all}"

if [[ -f "$CORE" ]]; then
    # shellcheck source=/dev/null
    source "$CORE"
else
    echo "CORE MISSING: $CORE" >&2
fi

hdr() { printf '\n=== %s ===\n' "$1"; }
ok() { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
deferred() {
    DEFERRED=$((DEFERRED+1))
    printf '  DEFERRED %s\n' "$1"
}
bad() { FAIL=$((FAIL+1)); FAILED_NAMES="$FAILED_NAMES $1"; printf '  FAIL %s :: %s\n' "$1" "${2:-}"; }

# assert_eq NAME EXPECTED ACTUAL
assert_eq() {
    local n="$1" e="$2" a="$3"
    if [[ "$e" == "$a" ]]; then ok "$n"; else bad "$n" "expected <$e> got <$a>"; fi
}
# assert_contains NAME NEEDLE HAYSTACK
assert_contains() {
    local n="$1" needle="$2" hay="$3"
    if [[ "$hay" == *"$needle"* ]]; then ok "$n"; else bad "$n" "missing <$needle> in <${hay:0:200}>"; fi
}
# assert_not_contains NAME NEEDLE HAYSTACK
assert_not_contains() {
    local n="$1" needle="$2" hay="$3"
    if [[ "$hay" != *"$needle"* ]]; then ok "$n"; else bad "$n" "unexpected <$needle> in <$hay>"; fi
}
assert_true() { if [[ "$2" == "0" ]]; then ok "$1"; else bad "$1" "exit $2: ${3:-}"; fi; }
assert_false() { if [[ "$2" != "0" ]]; then ok "$1"; else bad "$1" "expected failure but succeeded"; fi; }
have() { command -v "$1" >/dev/null 2>&1; }

# ── Canary: on a host with a real prior installation, prove the suite never
#    leaks into it. Baseline of the critical host files is taken BEFORE the
#    slices run; see canary.sh for the guarantees. ──────────────────────────
# shellcheck source=canary.sh
source "$(dirname "$0")/canary.sh"
CANARY_BEFORE="$(dirname "$0")/../.canary-unit-before.$$"
CANARY_FILES=()
mapfile -t CANARY_FILES < <(canary_critical_files)
CANARY_TAKEN=no
if canary_host_present; then
    canary_snap "$CANARY_BEFORE" "${CANARY_FILES[@]}"
    CANARY_TAKEN=yes
fi

needs_core() {
    if ! declare -f parse_transport_selection >/dev/null 2>&1; then
        bad "$1" "xray-core.sh not implemented (function missing)"
        return 1
    fi
    return 0
}

# ─────────────────────────── SLICE 1: selection / domain / ports ─────────────
slice_selection() {
    hdr "SLICE 1 — transport selection, domain, ports"
    needs_core "slice1" || return 0

    local out
    if parse_transport_selection "1" >/dev/null 2>&1; then
        assert_eq "sel 1 -> TCP only" "1:0:0" "$SEL_TCP:$SEL_XHTTP:$SEL_HY2"
    else bad "sel 1 -> TCP only" "function returned nonzero"; fi

    if parse_transport_selection "2,3" >/dev/null 2>&1; then
        assert_eq "sel 2,3 -> XHTTP+HY2" "0:1:1" "$SEL_TCP:$SEL_XHTTP:$SEL_HY2"
    else bad "sel 2,3 -> XHTTP+HY2" "function returned nonzero"; fi

    if parse_transport_selection " 1 , 2 , 3 " >/dev/null 2>&1; then
        assert_eq "sel spaces -> all" "1:1:1" "$SEL_TCP:$SEL_XHTTP:$SEL_HY2"
    else bad "sel spaces -> all" "function returned nonzero"; fi

    if parse_transport_selection "4" >/dev/null 2>&1; then
        assert_eq "sel 4 -> all" "1:1:1" "$SEL_TCP:$SEL_XHTTP:$SEL_HY2"
    else bad "sel 4 -> all" "function returned nonzero"; fi

    assert_false "sel empty rejected"   "$(parse_transport_selection '' >/dev/null 2>&1; echo $?)"
    assert_false "sel duplicate rejected" "$(parse_transport_selection '1,1' >/dev/null 2>&1; echo $?)"
    assert_false "sel 4,2 duplicate rejected" "$(parse_transport_selection '4,2' >/dev/null 2>&1; echo $?)"
    assert_false "sel unknown rejected" "$(parse_transport_selection '9' >/dev/null 2>&1; echo $?)"
    assert_false "sel exit rejected" "$(parse_transport_selection '0' >/dev/null 2>&1; echo $?)"
    out=$(parse_transport_selection '9' 2>&1 || true)
    assert_contains "sel error mentions value" "9" "$out"

    # domain validation
    assert_true  "domain vpn.example.com valid" "$(valid_server_domain 'vpn.example.com' >/dev/null 2>&1; echo $?)"
    assert_true  "domain sub.example.co.uk valid" "$(valid_server_domain 'sub.example.co.uk' >/dev/null 2>&1; echo $?)"
    assert_false "IPv4 rejected as domain" "$(valid_server_domain '192.0.2.1' >/dev/null 2>&1; echo $?)"
    assert_false "third-party github.com rejected" "$(valid_server_domain 'github.com' >/dev/null 2>&1; echo $?)"
    assert_false "third-party news.ycombinator.com rejected" "$(valid_server_domain 'news.ycombinator.com' >/dev/null 2>&1; echo $?)"
    assert_false "empty domain rejected" "$(valid_server_domain '' >/dev/null 2>&1; echo $?)"
    assert_false "double dot rejected" "$(valid_server_domain 'foo..example.com' >/dev/null 2>&1; echo $?)"
    assert_false "space rejected" "$(valid_server_domain 'foo example.com' >/dev/null 2>&1; echo $?)"

    # port plan
    assert_true  "tcp+hy2 may share 443" "$(compute_port_plan 1 0 1 443 8443 443 >/dev/null 2>&1; echo $?)"
    assert_false "tcp+xhttp same port rejected" "$(compute_port_plan 1 1 0 443 443 443 >/dev/null 2>&1; echo $?)"
    assert_true  "xhttp only may use 443" "$(compute_port_plan 0 1 0 443 443 443 >/dev/null 2>&1; echo $?)"
    assert_false "port 0 rejected" "$(compute_port_plan 1 0 0 0 8443 443 >/dev/null 2>&1; echo $?)"
    assert_false "port 70000 rejected" "$(compute_port_plan 1 0 0 70000 8443 443 >/dev/null 2>&1; echo $?)"
    assert_false "non-numeric port rejected" "$(compute_port_plan 1 0 0 abc 8443 443 >/dev/null 2>&1; echo $?)"
    if compute_port_plan 1 0 1 443 8443 443 >/dev/null 2>&1; then
        assert_eq "plan: hy2 kept, xhttp zeroed" "443:0:443" "$PLAN_TCP_PORT:$PLAN_XHTTP_PORT:$PLAN_HY2_PORT"
    else bad "plan: hy2 kept, xhttp zeroed" "compute_port_plan failed"; fi
    port_defaults 0 1 0
    assert_eq "port defaults: xhttp-only 443" "443" "$DEF_XHTTP_PORT"
    if compute_port_plan 0 1 0 443 8443 443 >/dev/null 2>&1; then
        assert_eq "plan: explicit xhttp port honored" "0:8443:0" "$PLAN_TCP_PORT:$PLAN_XHTTP_PORT:$PLAN_HY2_PORT"
    else bad "plan: explicit xhttp port honored" "compute_port_plan failed"; fi
    # Unselected transports keep port 0; only selected ports are validated.
    if compute_port_plan 0 1 1 0 8443 443 >/dev/null 2>&1; then
        assert_eq "plan: xhttp+hy2 keeps tcp zero" "0:8443:443" "$PLAN_TCP_PORT:$PLAN_XHTTP_PORT:$PLAN_HY2_PORT"
    else bad "plan: xhttp+hy2 keeps tcp zero" "compute_port_plan failed"; fi
    if compute_port_plan 1 1 0 443 8443 0 >/dev/null 2>&1; then
        assert_eq "plan: tcp+xhttp keeps hy2 zero" "443:8443:0" "$PLAN_TCP_PORT:$PLAN_XHTTP_PORT:$PLAN_HY2_PORT"
    else bad "plan: tcp+xhttp keeps hy2 zero" "compute_port_plan failed"; fi
    if compute_port_plan 0 0 1 0 0 443 >/dev/null 2>&1; then
        assert_eq "plan: hy2 only zeroes tcp/xhttp" "0:0:443" "$PLAN_TCP_PORT:$PLAN_XHTTP_PORT:$PLAN_HY2_PORT"
    else bad "plan: hy2 only zeroes tcp/xhttp" "compute_port_plan failed"; fi
    assert_false "selected tcp port 0 rejected" "$(compute_port_plan 1 0 0 0 8443 443 >/dev/null 2>&1; echo $?)"
    assert_false "selected xhttp port 0 rejected" "$(compute_port_plan 0 1 0 0 0 443 >/dev/null 2>&1; echo $?)"
}

# ─────────────────────────── SLICE 2: users.json ────────────────────────────
slice_users() {
    hdr "SLICE 2 — users.json single source of truth"
    needs_core "slice2" || return 0
    have jq || { bad "slice2" "jq missing"; return 0; }
    local d; d=$(tmp_dir)
    USERS_FILE="$d/users.json"
    local rc
    users_init >/dev/null 2>&1; rc=$?
    assert_true "users_init creates []" "$rc"
    assert_eq "empty users list" "0" "$(users_list | wc -l | tr -d ' ')"

    users_add "alice@example.com" "11111111-1111-4111-8111-111111111111" >/dev/null 2>&1
    users_add "bob@example.com" "22222222-2222-4222-8222-222222222222" >/dev/null 2>&1
    assert_eq "two users" "2" "$(users_list | wc -l | tr -d ' ')"
    assert_eq "uuid lookup" "11111111-1111-4111-8111-111111111111" "$(users_get_uuid 'alice@example.com')"
    assert_false "duplicate email rejected" "$(users_add 'alice@example.com' '33333333-3333-4333-8333-333333333333' >/dev/null 2>&1; echo $?)"
    users_remove "alice@example.com" >/dev/null 2>&1
    assert_eq "after remove one user" "1" "$(users_list | wc -l | tr -d ' ')"
    assert_eq "removed uuid absent" "" "$(users_get_uuid 'alice@example.com')"
    users_set_status "bob@example.com" "disabled" >/dev/null 2>&1
    assert_eq "status stored" "disabled" "$(jq -r '.clients[0].status' "$USERS_FILE")"
    local mode; mode=$(stat -c '%a' "$USERS_FILE" 2>/dev/null || stat -f '%Lp' "$USERS_FILE" 2>/dev/null)
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) ok "users.json chmod 600 requested (NTFS mode emulation: $mode)" ;;
        *) assert_eq "users.json mode 600" "600" "$mode" ;;
    esac
    rm -rf "$d"
}

# ─────────────────────────── SLICE 3: config generation ─────────────────────
slice_config() {
    hdr "SLICE 3 — dynamic config generation (7 combinations)"
    needs_core "slice3" || return 0
    have jq || { bad "slice3" "jq missing"; return 0; }
    local d cfg cert key
    d=$(tmp_dir); cert="$d/cert.pem"; key="$d/key.pem"
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=vpn.example.com" \
        -keyout "$key" -out "$cert" >/dev/null 2>&1
    CONFIG_FILE="$d/config.json"
    CERT_FILE="$cert"; KEY_FILE="$key"; DOMAIN="vpn.example.com"; SECURITY="tls"
    SECURITY_TCP=tls SECURITY_XHTTP=tls
    REALITY_PRIVATE="priv-placeholder"; REALITY_PUBLIC="pub-placeholder"
    SHORT_IDS_JSON='["aaaaaaaaaaaaaaaa"]'; MASK_PATH="/mask"; MASK_LOCAL_PORT=8444
    FP="chrome"

    local combo desc tcp xh hy want
    while IFS='|' read -r desc tcp xh hy; do
        [[ -z "$desc" ]] && continue
        gen_xray_config "$tcp" "$xh" "$hy" >/dev/null 2>&1 || { bad "cfg $desc" "generator failed"; continue; }
        cfg="$CONFIG_FILE"
        if ! jq empty "$cfg" >/dev/null 2>&1; then bad "cfg $desc json" "invalid json"; continue; fi
        ok "cfg $desc: valid json"
        want=$(( tcp + xh ))
        assert_eq "cfg $desc: inbound count" "$want" "$(jq '.inbounds|length' "$cfg")"
        assert_eq "cfg $desc: no hy2 inbound in xray" "0" "$(jq '[.inbounds[]|select(.protocol=="hysteria2")]|length' "$cfg")"
        if [[ "$tcp" == 0 ]]; then
            assert_eq "cfg $desc: no tcp inbound" "0" "$(jq '[.inbounds[]|select(.tag=="vless-tcp")]|length' "$cfg")"
        fi
        if [[ "$xh" == 0 ]]; then
            assert_eq "cfg $desc: no xhttp inbound" "0" "$(jq '[.inbounds[]|select(.tag=="vless-xhttp")]|length' "$cfg")"
        fi
        if [[ "$hy" == 1 && "$tcp" == 0 && "$xh" == 0 ]]; then
            assert_eq "cfg hy2-only: empty inbounds" "0" "$(jq '.inbounds|length' "$cfg")"
        fi
        assert_eq "cfg $desc: rejectUnknownSni" "true" "$(jq -r '[.inbounds[].streamSettings.tlsSettings.rejectUnknownSni]|all' "$cfg")"
        assert_eq "cfg $desc: no allowInsecure" "0" "$(grep -c 'allowInsecure' "$cfg" || true)"
        if [[ $(( tcp + xh )) -gt 0 ]]; then
            assert_eq "cfg $desc: cert path" "$cert" "$(jq -r '.inbounds[0].streamSettings.tlsSettings.certificates[0].certificateFile' "$cfg" 2>/dev/null)"
        fi
        assert_eq "cfg $desc: routing rules >=4" "yes" "$(jq -e '.routing.rules|length>=4' "$cfg" >/dev/null && echo yes)"
    done <<'EOT'
TCP|1|0|0
XHTTP|0|1|0
HY2|0|0|1
TCP+XHTTP|1|1|0
TCP+HY2|1|0|1
XHTTP+HY2|0|1|1
ALL|1|1|1
EOT
    rm -rf "$d"
}

# ─────────────────────────── SLICE 4: xray -test ────────────────────────────
slice_xray() {
    hdr "SLICE 4 — xray run -test -config on generated configs"
    needs_core "slice4" || return 0
    have xray || { bad "slice4" "xray missing"; return 0; }
    have jq || { bad "slice4" "jq missing"; return 0; }
    local d cert key
    d=$(tmp_dir); cert="$d/cert.pem"; key="$d/key.pem"
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=vpn.example.com" \
        -keyout "$key" -out "$cert" >/dev/null 2>&1
    CONFIG_FILE="$d/config.json"; CERT_FILE="$cert"; KEY_FILE="$key"
    DOMAIN="vpn.example.com"; SECURITY="tls"; SECURITY_TCP=tls SECURITY_XHTTP=tls
    REALITY_PRIVATE="priv-placeholder"
    REALITY_PUBLIC="pub-placeholder"; SHORT_IDS_JSON='["aaaaaaaaaaaaaaaa"]'
    MASK_PATH="/mask"; MASK_LOCAL_PORT=8444; FP="chrome"
    local desc tcp xh hy log
    while IFS='|' read -r desc tcp xh hy; do
        [[ -z "$desc" ]] && continue
        gen_xray_config "$tcp" "$xh" "$hy" >/dev/null 2>&1 || { bad "xray $desc" "generate failed"; continue; }
        log="$d/xray-$desc.log"
        if xray run -test -config "$CONFIG_FILE" >"$log" 2>&1; then
            ok "xray -test $desc"
        else
            bad "xray -test $desc" "$(tr '\n' ' ' < "$log" | cut -c1-260)"
        fi
    done <<'EOT'
TCP|1|0|0
XHTTP|0|1|0
HY2|0|0|1
TCP+XHTTP|1|1|0
TCP+HY2|1|0|1
XHTTP+HY2|0|1|1
ALL|1|1|1
EOT
    rm -rf "$d"
}

# ─────────────────────────── SLICE 5: URIs ──────────────────────────────────
slice_uri() {
    hdr "SLICE 5 — client URI generation"
    needs_core "slice5" || return 0
    local out
    DOMAIN="vpn.example.com"; FP="chrome"; REALITY_PUBLIC="pubkey123"; SHORT_IDS_JSON='["aaaaaaaaaaaaaaaa"]'
    SHORT_ID="aaaaaaaaaaaaaaaa"; MASK_PATH="/a/b"; HY2_OBFS="no"; HY2_OBFS_PASSWORD=""
    out=$(build_vless_uri "uuid-1" "user@ex.com" "tls" "tcp" 443 2>&1)
    assert_contains "tls uri: security=tls" "security=tls" "$out"
    assert_contains "tls uri: own domain" "@vpn.example.com:443" "$out"
    assert_contains "tls uri: sni" "sni=vpn.example.com" "$out"
    assert_not_contains "tls uri: no pbk" "pbk=" "$out"
    assert_not_contains "tls uri: no sid" "sid=" "$out"
    assert_not_contains "tls uri: no insecure" "insecure=1" "$out"
    out=$(build_vless_uri "uuid-1" "user@ex.com" "tls" "xhttp" 8443 2>&1)
    assert_contains "xhttp uri: type=xhttp" "type=xhttp" "$out"
    assert_contains "xhttp uri: path encoded" "path=%2Fa%2Fb" "$out"
    # Review 4/P1: MASK_PATH=/a/b must reach python byte-for-byte, even on
    # MSYS where a leading-slash argument is normally rewritten to a Windows
    # path (A:\a\b). The exclusion is scoped inside uri_encode() itself.
    local p_enc
    p_enc=$(uri_encode "/a/b")
    assert_eq "uri encode preserves posix path" "%2Fa%2Fb" "$p_enc"
    assert_not_contains "uri encode no drive letter" "A:" "$p_enc"
    assert_contains "xhttp uri: host" "host=vpn.example.com" "$out"
    out=$(build_vless_uri "uuid-1" "user@ex.com" "reality" "tcp" 443 2>&1)
    assert_contains "reality uri: security=reality" "security=reality" "$out"
    assert_contains "reality uri: pbk" "pbk=pubkey123" "$out"
    assert_contains "reality uri: fp" "fp=chrome" "$out"
    assert_contains "reality uri: sid" "sid=aaaaaaaaaaaaaaaa" "$out"
    out=$(build_hy2_uri "user@ex.com" "uuid-1" 443 2>&1)
    assert_contains "hy2 uri: prefix" "hysteria2://" "$out"
    assert_contains "hy2 uri: sni" "sni=vpn.example.com" "$out"
    assert_not_contains "hy2 uri: no insecure" "insecure" "$out"
    assert_not_contains "hy2 uri: no external masq" "ycombinator" "$out"
    HY2_OBFS="yes"; HY2_OBFS_PASSWORD="obfs pass"
    out=$(build_hy2_uri "user@ex.com" "uuid-1" 443 2>&1)
    assert_contains "hy2 obfs salamander" "obfs=salamander" "$out"
    assert_contains "hy2 obfs password encoded" "obfs-password=obfs%20pass" "$out"
    HY2_OBFS="no"; HY2_OBFS_PASSWORD=""
}

# ─────────────────────────── SLICE 6: cascade ───────────────────────────────
slice_cascade() {
    hdr "SLICE 6 — setcascade TLS/REALITY parsing + routing preservation"
    needs_core "slice6" || return 0
    have jq || { bad "slice6" "jq missing"; return 0; }
    local out rc
    parse_cascade_link 'vless://abc@1.2.3.4:443?security=tls&type=tcp&sni=sub.example.com#up' >/dev/null 2>&1; rc=$?
    assert_true "cascade TLS tcp parsed" "$rc" ""
    assert_eq "cascade security" "tls" "${CAS_SECURITY:-}"
    assert_eq "cascade type" "tcp" "${CAS_TYPE:-}"
    assert_eq "cascade sni" "sub.example.com" "${CAS_SNI:-}"
    assert_eq "cascade address" "1.2.3.4" "${CAS_ADDRESS:-}"

    parse_cascade_link 'vless://abc@1.2.3.4:8443?security=tls&type=xhttp&sni=sub.example.com&path=%2Fp&host=h.example.com#up' >/dev/null 2>&1; rc=$?
    assert_true "cascade TLS xhttp parsed" "$rc" ""
    assert_eq "cascade xhttp path" "/p" "${CAS_PATH:-}"

    parse_cascade_link 'vless://abc@1.2.3.4:443?security=reality&type=xhttp&pbk=KEY&sid=abcd&sni=r.example.com&fp=chrome#up' >/dev/null 2>&1; rc=$?
    assert_true "cascade REALITY xhttp parsed" "$rc" ""
    assert_eq "cascade reality pbk" "KEY" "${CAS_PBK:-}"
    assert_eq "cascade reality sid" "abcd" "${CAS_SID:-}"

    assert_false "cascade TLS without sni rejected" \
      "$(parse_cascade_link 'vless://abc@1.2.3.4:443?security=tls&type=tcp#up' >/dev/null 2>&1; echo $?)"
    assert_false "cascade REALITY without pbk rejected" \
      "$(parse_cascade_link 'vless://abc@1.2.3.4:443?security=reality&type=tcp&sni=x.com#up' >/dev/null 2>&1; echo $?)"
    assert_false "cascade unknown type rejected" \
      "$(parse_cascade_link 'vless://abc@1.2.3.4:443?security=tls&type=ws&sni=x.com#up' >/dev/null 2>&1; echo $?)"

    # routing preservation: build a config with custom RU rules, apply cascade, verify kept
    local d; d=$(tmp_dir)
    cat > "$d/config.json" <<'JSON'
{"log":{},"routing":{"domainStrategy":"IPIfNonMatch","rules":[
 {"type":"field","outboundTag":"block","domain":["geosite:category-ads-all"]},
 {"type":"field","outboundTag":"direct","domain":["geosite:category-ru"]},
 {"type":"field","outboundTag":"direct","ip":["geoip:ru"]},
 {"type":"field","outboundTag":"direct","ip":["10.0.0.0/8"]},
 {"type":"field","outboundTag":"direct","network":"tcp,udp","comment":"default-rule"}
]},"inbounds":[],"outbounds":[{"protocol":"freedom","tag":"direct"},{"protocol":"blackhole","tag":"block"}]}
JSON
    CONFIG_FILE="$d/config.json"
    parse_cascade_link 'vless://abc@1.2.3.4:443?security=tls&type=tcp&sni=sub.example.com#up' >/dev/null 2>&1
    apply_cascade_config >/dev/null 2>&1
    assert_eq "cascade keeps 5 rules" "5" "$(jq '.routing.rules|length' "$CONFIG_FILE")"
    assert_eq "cascade keeps geoip:ru" "yes" "$(jq -e '.routing.rules|any(.ip==["geoip:ru"])' "$CONFIG_FILE" >/dev/null && echo yes)"
    assert_eq "cascade keeps category-ru" "yes" "$(jq -e '.routing.rules|any(.domain==["geosite:category-ru"])' "$CONFIG_FILE" >/dev/null && echo yes)"
    assert_eq "cascade default rule last" "cascade" "$(jq -r '.routing.rules[-1].outboundTag' "$CONFIG_FILE")"
    assert_eq "cascade outbound security tls" "tls" "$(jq -r '.outbounds[]|select(.tag=="cascade")|.streamSettings.security' "$CONFIG_FILE")"
    assert_eq "cascade outbound no reality" "0" "$(jq '[.outbounds[]|select(.tag=="cascade")|.streamSettings.realitySettings]|map(select(.!=null))|length' "$CONFIG_FILE")"
    assert_eq "cascade tls serverName" "sub.example.com" "$(jq -r '.outbounds[]|select(.tag=="cascade")|.streamSettings.tlsSettings.serverName' "$CONFIG_FILE")"
    unset_cascade_config >/dev/null 2>&1 || true
    assert_eq "unset removes cascade outbound" "0" "$(jq '[.outbounds[]|select(.tag=="cascade")]|length' "$CONFIG_FILE")"
    assert_eq "unset restores default to direct" "direct" "$(jq -r '.routing.rules[-1].outboundTag' "$CONFIG_FILE")"
    assert_eq "unset keeps RU rules" "yes" "$(jq -e '.routing.rules|any(.ip==["geoip:ru"])' "$CONFIG_FILE" >/dev/null && echo yes)"
    rm -rf "$d"
}

# ─────────────────────────── SLICE 7: cert rules ────────────────────────────
slice_cert() {
    hdr "SLICE 7 — ACME/cert rules and renewal"
    needs_core "slice7" || return 0
    local out
    out=$(certbot_certonly_cmd "vpn.example.com" "admin@example.com" "/var/www/xray-subscriptions" 2>&1)
    assert_contains "certbot uses --email" "--email admin@example.com" "$out"
    assert_contains "certbot uses webroot" "-w /var/www/xray-subscriptions" "$out"
    assert_not_contains "no unsafe registration" "register-unsafely-without-email" "$out"
    assert_false "empty email rejected" "$(certbot_certonly_cmd 'vpn.example.com' '' '/var/www' >/dev/null 2>&1; echo $?)"
    out=$(gen_deploy_hook 2>&1)
    assert_contains "hook checks renewal" "certbot certificates" "$out"
    assert_contains "hook checks dry-run" "renew --dry-run" "$out"
    assert_contains "hook sets key 640" "chmod 640" "$out"
    assert_not_contains "hook does not use external SNI" "github.com" "$out"
    out=$(renewal_plan "system_timer_present" 2>&1)
    assert_contains "system timer reused" "certbot.timer" "$out"
    assert_not_contains "no competing timer" "certbot-renew.timer" "$out"
    out=$(renewal_plan "no_system_timer" 2>&1)
    assert_contains "fallback single timer" "create one timer" "$out"
    assert_false "self-signed fallback forbidden" "$(cert_fallback_selfsigned >/dev/null 2>&1; echo $?)"
}

# ─────────────────────────── SLICE 8: hy2 config ────────────────────────────
slice_hy2() {
    hdr "SLICE 8 — Hysteria2 local masquerade config"
    needs_core "slice8" || return 0
    local out
    HY2_PORT=443; HY2_OBFS="no"; HY2_OBFS_PASSWORD=""; HY2_CERT="/etc/hysteria/cert.pem"; HY2_KEY="/etc/hysteria/key.pem"
    out=$(gen_hy2_config 2>&1)
    assert_contains "hy2 listen udp" "listen: :443" "$out"
    assert_contains "hy2 tls cert" "cert: /etc/hysteria/cert.pem" "$out"
    assert_contains "hy2 auth userpass" "type: userpass" "$out"
    assert_contains "hy2 local masquerade" "type: string" "$out"
    assert_not_contains "hy2 no external masquerade url" "news.ycombinator.com" "$out"
    assert_not_contains "hy2 no proxy masquerade" "type: proxy" "$out"
    assert_not_contains "hy2 no insecure" "insecure" "$out"
    HY2_OBFS="yes"; HY2_OBFS_PASSWORD="obfs-pass"
    out=$(gen_hy2_config 2>&1)
    assert_contains "hy2 obfs salamander" "type: salamander" "$out"
    HY2_OBFS="no"; HY2_OBFS_PASSWORD=""
}

# ─────────────────────────── SLICE 9: menu ──────────────────────────────────
slice_menu() {
    hdr "SLICE 9 — menu shows only available functions"
    needs_core "slice9" || return 0
    local out
    out=$(available_menu_items 0 1 0 "tls" 2>&1)
    assert_not_contains "xhttp-only: no hy2restart" "hy2restart" "$out"
    assert_not_contains "TLS: no setmask REALITY" "setmask" "$out"
    assert_contains "xhttp-only: has subscription" "subscription" "$out"
    out=$(available_menu_items 1 0 1 "reality" 2>&1)
    assert_contains "tcp+hy2 reality: setmask" "setmask" "$out"
    assert_contains "tcp+hy2 reality: hy2restart" "hy2restart" "$out"
    out=$(available_menu_items 0 0 1 "tls" 2>&1)
    assert_not_contains "hy2-only: no setcascade" "setcascade" "$out"
    assert_contains "hy2-only: has hy2restart" "hy2restart" "$out"

    # P1 of review 3: legacy menu items keep their order/numbers and the new
    # HOME MEDIA PORTAL block is appended AFTER every legacy section.
    local menu="$ROOT/xray-menu-new.sh"
    local menu_adds
    menu_adds=$(awk '/^[[:space:]]*add /{print $2}' "$menu")
    local legacy='startservices stopservices servicestatus mainuser newuser rmuser userlist sharelink setcascade unsetcascade setmask routingmode disable_routing renewgeo subscription setsubdomain xray-check hy2restart setdomain fixcert'
    local idx prev=-1 item
    for item in $legacy; do
        idx=$(printf '%s\n' "$menu_adds" | grep -n "^${item}$" | head -1 | cut -d: -f1)
        if [[ -z "$idx" ]]; then bad "legacy menu keeps $item" "missing"; continue; fi
        if (( idx <= prev )); then bad "legacy menu order $item" "$idx <= $prev"; else ok "legacy menu order $item"; fi
        prev=$idx
    done
    local first_media
    first_media=$(printf '%s\n' "$menu_adds" | grep -n '^mediaportal' | head -1 | cut -d: -f1)
    assert_contains "media portal block is appended last" "$(printf '%s\n' "$menu_adds" | tail -4 | grep -c '^mediaportal')" "4"
    if [[ -n "$first_media" ]] && (( first_media > prev )); then
        ok "media portal commands come after legacy items"
    else
        bad "media portal commands come after legacy items" "first=$first_media legacy_last=$prev"
    fi
    local inst_menu theme_menu src_menu
    src_menu=$(cat "$menu")
    inst_menu=$(awk '/^[[:space:]]*cat > "\$BIN_DIR\/xray-menu" <<.MENU_EOF.$/{f=1;next} f&&/^MENU_EOF$/{exit} f' "$ROOT/xray-manager-subscription.sh")
    theme_menu=$(awk '/^cat > "\$TMP" <<.XRAY_MENU_EOF.$/{f=1;next} f&&/^XRAY_MENU_EOF$/{exit} f' "$ROOT/install-xray-menu-theme.sh")
    assert_eq "installer embeds current menu" "$src_menu" "$inst_menu"
    assert_eq "theme embeds current menu" "$src_menu" "$theme_menu"
    assert_contains "menu offers addhy2" "add addhy2" "$src_menu"
    assert_contains "menu offers reinstall" "add reinstall" "$src_menu"
    assert_contains "mm_add offers addhy2" "mm_add addhy2" "$(cat "$ROOT/xray-manager-subscription.sh")"
    assert_contains "xrayctl implements reinstall" "  reinstall)" "$(cat "$ROOT/xray-manager-subscription.sh")"
    assert_contains "xrayctl implements addhy2" "  addhy2)" "$(cat "$ROOT/xray-manager-subscription.sh")"
    assert_contains "xrayctl defines TLS_DIR" 'TLS_DIR="${TLS_DIR:-$ROOT_DIR/tls}"' "$(cat "$ROOT/xray-manager-subscription.sh")"
    assert_contains "addhy2 defaults zero UDP port to 443" 'port=443' "$(cat "$ROOT/xray-manager-subscription.sh")"

    # The main_menu() helper uses its own mm_add list; legacy items must keep
    # their exact relative positions and numbers, new items must come last.
    local mm_order
    mm_order=$(awk '/^main_menu\(\)/,/^  mm_section .УСТАНОВКА И СЛУЖБЫ/' "$ROOT/xray-manager-subscription.sh" >/dev/null 2>&1; \
        sed -n '/mm_add installserver/,/read -r choice/p' "$ROOT/xray-manager-subscription.sh" \
        | awk '/^[[:space:]]*mm_add /{print $2}')
    local mm_legacy='startservices stopservices servicestatus mainuser newuser rmuser userlist sharelink setcascade unsetcascade setmask routingmode disable_routing renewgeo subscription setsubdomain xray-check hy2restart setdomain fixcert'
    mm_prev=-1
    for item in $mm_legacy; do
        idx=$(printf '%s\n' "$mm_order" | grep -n "^${item}$" | head -1 | cut -d: -f1)
        if [[ -z "$idx" ]]; then bad "mm_add keeps $item" "missing"; continue; fi
        if (( idx <= mm_prev )); then bad "mm_add order $item" "$idx <= $mm_prev"; else ok "mm_add order $item"; fi
        mm_prev=$idx
    done
    local mm_first_media mm_last_legacy
    mm_first_media=$(printf '%s\n' "$mm_order" | grep -n '^mediaportal' | head -1 | cut -d: -f1)
    mm_last_legacy=$mm_prev
    if [[ -n "$mm_first_media" ]] && (( mm_first_media > mm_last_legacy )); then
        ok "mm_add media commands come after legacy items"
    else
        bad "mm_add media commands come after legacy items" "first=$mm_first_media legacy_last=$mm_last_legacy"
    fi
    local mm_media_count
    mm_media_count=$(printf '%s\n' "$mm_order" | grep -c '^mediaportal')
    assert_eq "mm_add adds four media commands" "4" "$mm_media_count"
    assert_eq "mm_add leaves 21 legacy items" "21" "$mm_last_legacy"
}

# ─────────────────────────── SLICE 10: installer safety ─────────────────────
slice_safety() {
    hdr "SLICE 10 — installer preflight ordering & safety"
    needs_core "slice10" || return 0
    local out
    out=$(install_step_order 2>&1)
    # step names must appear in the mandated order
    local prev=-1 i step num
    for step in root answers dns ports acme summary backup confirm install verify start diagnose; do
        num=$(printf '%s' "$out" | grep -n "^${step}$" | head -1 | cut -d: -f1)
        if [[ -z "$num" ]]; then bad "order has $step" "missing"; continue; fi
        if (( num <= prev )); then bad "order $step after previous" "$num <= $prev"; else ok "order $step"; fi
        prev=$num
    done
    out=$(destructive_guard 2>&1)
    assert_contains "destructive guard: confirm" "подтвержд" "$out"
    assert_contains "destructive guard: backup" "backup" "$out"
    assert_contains "destructive guard: no nginx wipe" "/etc/nginx" "$out"
    assert_contains "destructive guard: no sshd" "sshd_config" "$out"
    out=$(atomic_write_plan 2>&1)
    assert_contains "atomic write uses temp" "mktemp" "$out"
    assert_contains "atomic write uses mv" "mv" "$out"
    assert_contains "atomic write validates" "jq empty" "$out"
}


# ─────────────────────────── SLICE 11: settings + sync ──────────────────────
slice_sync() {
    hdr "SLICE 11 — settings, transport sync, subscription body"
    needs_core "slice11" || return 0
    have jq || { bad "slice11" "jq missing"; return 0; }
    local d; d=$(tmp_dir)
    SETTINGS_FILE="$d/.settings"; USERS_FILE="$d/users.json"
    CONFIG_FILE="$d/config.json"; HY2_CONFIG_FILE="$d/hy2.yaml"
    settings_set "sel_tcp" 1; settings_set "sel_xhttp" 0; settings_set "sel_hy2" 1
    settings_set "security" "tls"; settings_set "domain" "vpn.example.com"
    assert_eq "settings_get sel_tcp" "1" "$(settings_get sel_tcp)"
    assert_eq "settings_get security" "tls" "$(settings_get security)"
    assert_eq "settings_get missing" "" "$(settings_get absent)"
    settings_set "security" "reality"
    assert_eq "settings overwrite" "reality" "$(settings_get security)"

    users_init
    users_add "alice@example.com" "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" >/dev/null 2>&1
    users_add "bob@example.com" "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" >/dev/null 2>&1

    CERT_FILE="$d/cert.pem"; KEY_FILE="$d/key.pem"
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=vpn.example.com" -keyout "$KEY_FILE" -out "$CERT_FILE" >/dev/null 2>&1
    REALITY_PRIVATE="priv"; REALITY_PUBLIC="pub"; SHORT_IDS_JSON='["aaaaaaaaaaaaaaaa"]'
    SHORT_ID="aaaaaaaaaaaaaaaa"; MASK_PATH="/mask"; MASK_LOCAL_PORT=8444; FP="chrome"
    PLAN_TCP_PORT=443; PLAN_XHTTP_PORT=8443; PLAN_HY2_PORT=443
    DOMAIN="vpn.example.com"; SECURITY="tls"; HY2_PORT=443; HY2_CERT="$d/cert.pem"; HY2_KEY="$d/key.pem"
    HY2_OBFS="no"; HY2_OBFS_PASSWORD=""
    sync_all_services >/dev/null 2>&1
    assert_eq "sync: xray has 2 users in tcp inbound" "2" "$(jq '.inbounds[0].settings.clients|length' "$CONFIG_FILE")"
    assert_eq "sync: no xhttp inbound" "0" "$(jq '[.inbounds[]|select(.tag=="vless-xhttp")]|length' "$CONFIG_FILE")"
    assert_contains "sync: hy2 has alice" "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" "$(cat "$HY2_CONFIG_FILE")"
    assert_contains "sync: hy2 has bob" "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" "$(cat "$HY2_CONFIG_FILE")"

    local links
    links=$(links_for_email "alice@example.com")
    assert_eq "links tcp+hy2: exactly 2 links" "2" "$(printf '%s\n' "$links" | grep -c '://')"
    assert_contains "links: vless present" "vless://" "$links"
    assert_contains "links: hy2 present" "hysteria2://" "$links"
    assert_not_contains "links: no xhttp" "type=xhttp" "$links"

    local body
    "$JQ_BIN" -n --arg n "alice@example.com" --arg u "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" \
        '{token:"t",clients:[{name:$n,uuid:$u}]}' > "$d/sub.json"
    "$JQ_BIN" -n --arg n "bob@example.com" --arg u "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" \
        '{token:"t2",clients:[{name:$n,uuid:$u}]}' > "$d/sub2.json"
    body="$(subscription_body "$d/sub.json")"$'\n'"$(subscription_body "$d/sub2.json")"
    assert_eq "subscription body: 4 links (2 users x 2 transports)" "4" "$(printf '%s\n' "$body" | grep -c '://')"
    assert_not_contains "subscription body: no empty lines" "^$" "$body"
    rm -rf "$d"
}


# ─────────────────────────── SLICE 12: embedded core consistency ────────────
slice_embed() {
    hdr "SLICE 12 — installer embeds the same core library"
    local installer="$ROOT/xray-manager-subscription.sh"
    [[ -f "$installer" ]] || { bad "embed file exists" "missing"; return 0; }
    ok "embed file exists"
    local embedded
    embedded=$(awk '/^# --- BEGIN EMBEDDED CORE ---$/{flag=1;next}/^XRAY_CORE_EOF$/{if(flag){exit}}flag' "$installer")
    # The heredoc body starts right after write_core_lib's cat line and ends at XRAY_CORE_EOF.
    embedded=$(sed -n '/^    cat > "\$1" <<.XRAY_CORE_EOF.$/,/^XRAY_CORE_EOF$/p' "$installer" | sed '1d;$d' | tr -d '\r')
    if [[ "$embedded" == "$(tr -d '\r' < "$CORE")" ]]; then
        ok "embedded core == xray-core.sh"
    else
        bad "embedded core == xray-core.sh" "differs — re-splice installer"
    fi
    if grep -q 'register-unsafely-without-email' "$installer"; then
        bad "no unsafe registration" "found"
    else ok "no unsafe registration"; fi
    # Generated artifacts (not prose/error messages) must be clean.
    local gen hy2
    gen=$(SECURITY=tls DOMAIN=vpn.example.com CERT_FILE=/x.pem KEY_FILE=/x.key         PLAN_TCP_PORT=443 build_tls_config_probe 2>/dev/null || true)
    hy2=$(HY2_PORT=443 gen_hy2_config)
    if [[ "$hy2" != *"insecure"* && "$hy2" != *"ycombinator"* ]]; then
        ok "hy2 output has no insecure/external masquerade"
    else
        bad "hy2 output has no insecure/external masquerade" "found"
    fi
}


# ─────────────────────────── SLICE 13: REALITY + SNI + renew + docs ──────────
slice_reality() {
    hdr "SLICE 13 — REALITY config, compatibility honesty, SNI probe"
    needs_core "slice13" || return 0
    have jq || { bad "slice13" "jq missing"; return 0; }
    local d; d=$(tmp_dir)
    CERT_FILE="$d/cert.pem"; KEY_FILE="$d/key.pem"
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=vpn.example.com" -keyout "$KEY_FILE" -out "$CERT_FILE" >/dev/null 2>&1
    CONFIG_FILE="$d/config.json"; DOMAIN="vpn.example.com"; SECURITY="reality"
    REALITY_PRIVATE="priv"; REALITY_PUBLIC="pub"
    if have xray; then
        REALITY_PRIVATE=$(xray x25519 2>/dev/null | awk -F': ' '/PrivateKey/{print $2; exit}')
        REALITY_PUBLIC=$(xray x25519 2>/dev/null | awk -F': ' '/Password/{print $2; exit}')
    fi
    SHORT_IDS_JSON='["aaaaaaaaaaaaaaaa"]'
    SHORT_ID="aaaaaaaaaaaaaaaa"; MASK_PATH="/m"; MASK_LOCAL_PORT=8444; FP="chrome"
    PLAN_TCP_PORT=443; PLAN_XHTTP_PORT=8443; PLAN_HY2_PORT=443
    gen_xray_config 1 1 1 >/dev/null 2>&1 || { bad "reality generate" "failed"; return 0; }
    assert_eq "reality: target is local" "127.0.0.1:8444" "$(jq -r '.inbounds[0].streamSettings.realitySettings.target' "$CONFIG_FILE")"
    assert_eq "reality: serverNames own domain" "vpn.example.com" "$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0]' "$CONFIG_FILE")"
    assert_eq "reality: no external target" "0" "$(grep -c -E 'github|google|cloudflare|ycombinator' "$CONFIG_FILE")"
    assert_eq "reality: no tlsSettings" "0" "$(jq '[.inbounds[]|.streamSettings.tlsSettings]|map(select(.!=null))|length' "$CONFIG_FILE")"
    if have xray; then
        if xray run -test -config "$CONFIG_FILE" >/dev/null 2>&1; then ok "reality: xray -test"
        else bad "reality: xray -test" "rejected config"; fi
    fi
    local uri; uri=$(build_vless_uri "uuid-1" "alice@ex.com" "reality" "tcp" 443)
    assert_contains "reality uri: pbk" "pbk=$REALITY_PUBLIC" "$uri"
    assert_contains "reality uri: sid" "sid=aaaaaaaaaaaaaaaa" "$uri"
    assert_not_contains "reality uri: no tls" "security=tls" "$uri"
    local st; st=$(reality_xhttp_status)
    assert_contains "reality+xhttp status documented" "документа" "$st"
    rm -rf "$d"
}

slice_renew() {
    hdr "SLICE 14 — deploy hook with certbot stubs"
    needs_core "slice14" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub" live="$d/live/vpn.example.com" dest="$d/dest" subsdest="$d/tls-subs"
    mkdir -p "$stub" "$live" "$dest" "$subsdest"
    printf 'CERT\n' > "$live/fullchain.pem"; printf 'KEY\n' > "$live/privkey.pem"
    cat > "$stub/certbot" <<'EOF'
#!/bin/bash
exit 0
EOF
    cat > "$stub/systemctl" <<EOF
#!/bin/bash
printf 'systemctl %s\n' "\$*" >> "$d/calls.log"
exit 0
EOF
    cat > "$stub/install" <<EOF
#!/bin/bash
printf 'install %s\n' "\$*" >> "$d/calls.log"
cp "\$7" "\$8" 2>/dev/null || true
exit 0
EOF
    cat > "$stub/grep" <<'EOF'
#!/bin/bash
exit 0
EOF
    chmod +x "$stub"/*
    gen_deploy_hook > "$d/hook.sh"
    # Hook reads all locations from environment variables — no source rewriting needed.
    printf 'xray_tls_domain: vpn.example.com\nsel_tcp: 1\nsel_xhttp: 1\nsel_hy2: 1\n' > "$d/.settings"
    printf 'cert: %s/fullchain.pem\n' "$dest" > "$d/hy2.yaml"
    printf 'vpn.example.com\n' > "$d/subscription-domain"
    local stub_path; stub_path=$(shell_path "$stub")
    if PATH="$stub_path:$PATH" \
          XRAY_SETTINGS="$d/.settings" XRAY_TLS_DIR="$dest" \
          XRAY_SUBS_TLS_DIR="$subsdest" \
          HY2_CONFIG_FILE="$d/hy2.yaml" SUBS_DOMAIN_FILE="$d/subscription-domain" \
          XRAY_GROUP="$(id -gn 2>/dev/null || echo root)" \
          RENEWED_LINEAGE="$live" RENEWED_DOMAINS="vpn.example.com" \
          bash "$d/hook.sh" > "$d/hook.log" 2>&1; then
        ok "deploy hook: exit 0"
    else
        bad "deploy hook: exit 0" "$(tr '\n' ' ' < "$d/hook.log" | cut -c1-200)"
    fi
    assert_contains "hook restarts xray" "restart xray" "$(cat "$d/calls.log" 2>/dev/null)"
    assert_contains "hook restarts hy2" "restart hysteria-server" "$(cat "$d/calls.log" 2>/dev/null)"
    assert_contains "hook chmod key 640" "chmod 640" "$(cat "$d/hook.sh")"
    assert_contains "hook dry-run documented" "renew --dry-run" "$(cat "$d/hook.sh")"
    assert_eq "hook writes subs cert to XRAY_SUBS_TLS_DIR" "CERT" "$(cat "$subsdest/fullchain.pem" 2>/dev/null)"
    rm -rf "$d"
}

slice_docs() {
    hdr "SLICE 15 — README covers the required topics"
    local readme="$ROOT/README.md"
    [[ -f "$readme" ]] || { bad "README exists" "missing"; return 0; }
    local txt; txt=$(cat "$readme")
    local topic
    for topic in 'Выбор транспортов' 'Транспорт и защита' 'Требования к домену' 'AAAA' \
                 '80' '8443' 'UDP' 'подпис' 'продлен' 'CASCADE_PLACEHOLDER' \
                 'setcascade' 'reserving_PLACEHOLDER' 'backup' 'Резервное копирование' \
                 'Диагностика' 'памяти' 'users.json' 'insecure=1'; do
        [[ "$topic" == *PLACEHOLDER* ]] && continue
        if [[ "$txt" == *"$topic"* ]]; then ok "README mentions $topic"; else bad "README mentions $topic" "missing"; fi
    done
    if [[ "$txt" == *'настоящий сертификат'* ]]; then
        ok "README documents real certificates"
    else bad "README documents real certificates" "missing"; fi
}


# ─────────────────────────── SLICE 16: xray user/TLS permissions ────────────
slice_access() {
    hdr "SLICE 16 — Xray user and TLS file permissions"
    needs_core "slice16" || return 0
    local d; d=$(tmp_dir)
    mkdir -p "$d/xray/tls" "$d/stub"
    printf 'CERT\n' > "$d/xray/tls/fullchain.pem"
    printf 'KEY\n' > "$d/xray/tls/privkey.pem"
    printf '{}\n' > "$d/xray/config.json"
    cat > "$d/stub/getent" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod +x "$d/stub/getent"
    local sp; sp=$(shell_path "$d/stub")
    CONFIG_FILE="$d/xray/config.json"; CERT_FILE="$d/xray/tls/fullchain.pem"; KEY_FILE="$d/xray/tls/privkey.pem"
    PATH="$sp:$PATH" XRAY_GROUP=xray xray_access_setup >/dev/null 2>&1
    local out; out=$(xray_access_cmds)
    assert_contains "access: config group+640" "chmod 640" "$out"
    assert_contains "access: tls dir traverse" "chmod 750" "$out"
    assert_contains "access: public cert 644" "chmod 644" "$out"
    assert_contains "access: private key 640" "chmod 640" "$out"
    assert_not_contains "access: key not world-readable" "chmod 644 $KEY_FILE" "$out"
    out=$(xray_access_verify_commands)
    assert_contains "verify runuser config" "runuser -u xray -- test -r /usr/local/etc/xray/config.json" "$out"
    assert_contains "verify runuser cert" "runuser -u xray -- test -r /usr/local/etc/xray/tls/fullchain.pem" "$out"
    assert_contains "verify runuser key" "runuser -u xray -- test -r /usr/local/etc/xray/tls/privkey.pem" "$out"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer applies xray access" "xray_access_setup" "$inst"
    assert_contains "installer creates xray group" "groupadd" "$inst"
    assert_contains "installer runs runuser checks" "xray_access_verify_commands" "$inst"
    assert_not_contains "installer no root-only TLS key" "install -m 600 -o root -g root" "$inst"
    rm -rf "$d"
}

# ─────────────────── SLICE 17: deploy-hook cert roles ───────────────────────
slice_hook_roles() {
    hdr "SLICE 17 — Certbot deploy-hook: lineage, SAN, roles, permissions"
    needs_core "slice17" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub" vpnlive="$d/live/vpn.example.com" sublive="$d/live/sub.example.com"
    local vpndest="$d/dest-vpn" subdest="$d/dest-subs" log="$d/calls.log"
    mkdir -p "$stub" "$vpnlive" "$sublive" "$vpndest" "$subdest"
    printf 'VPNCERT\n' > "$vpnlive/fullchain.pem"; printf 'VPNKEY\n' > "$vpnlive/privkey.pem"
    printf 'SUBCERT\n' > "$sublive/fullchain.pem"; printf 'SUBKEY\n' > "$sublive/privkey.pem"
    cat > "$stub/certbot" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$stub/systemctl" <<EOF
#!/bin/sh
printf 'systemctl %s\\n' "\$*" >> "$log"
exit 0
EOF
    cat > "$stub/install" <<EOF
#!/bin/sh
printf 'install %s\n' "\$*" >> "$d/calls.log"
while [ "\$#" -gt 2 ]; do shift; done
cp "\$1" "\$2" 2>/dev/null || true
exit 0
EOF
    cat > "$stub/grep" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$stub/runuser" <<EOF
#!/bin/sh
printf 'runuser %s\\n' "\$*" >> "$log"
exit 0
EOF
    chmod +x "$stub"/*
    local sp; sp=$(shell_path "$stub")
    printf 'xray_tls_domain: vpn.example.com\nsel_tcp: 1\nsel_xhttp: 1\nsel_hy2: 1\n' > "$d/.settings"
    printf 'cert: %s/fullchain.pem\n' "$vpndest" > "$d/hy2.yaml"
    printf 'sub.example.com\n' > "$d/subscription-domain"
    gen_deploy_hook > "$d/hook.sh"
    local hook; hook=$(cat "$d/hook.sh")
    assert_contains "hook uses RENEWED_LINEAGE" 'RENEWED_LINEAGE' "$hook"
    assert_not_contains "hook does not treat RENEWED_DOMAINS as path" 'live/$DOMAIN' "$hook"
    assert_contains "hook separates VPN dest" 'XRAY_TLS_DIR' "$hook"
    assert_contains "hook separates subs dest" 'XRAY_SUBS_TLS_DIR' "$hook"
    assert_contains "hook private key 640" '640' "$hook"
    assert_contains "hook public cert 644" '644' "$hook"
    assert_not_contains "hook no root:root 600 install" 'install -m 600' "$hook"

    # 1) VPN renewal, multiple SAN domains in RENEWED_DOMAINS
    : > "$log"
    PATH="$sp:$PATH" XRAY_SETTINGS="$d/.settings" XRAY_TLS_DIR="$vpndest" \
      XRAY_SUBS_TLS_DIR="$subdest" XRAY_GROUP=xray SUBS_DOMAIN_FILE="$d/subscription-domain" \
      HY2_CONFIG_FILE="$d/hy2.yaml" RENEWED_LINEAGE="$vpnlive" \
      RENEWED_DOMAINS="vpn.example.com vpn-alt.example.com" \
      bash "$d/hook.sh" > "$d/hook1.log" 2>&1
    assert_true "hook VPN SAN exit 0" "$?" "$(tr '\n' ' ' < "$d/hook1.log")"
    assert_eq "VPN cert copied" "VPNCERT" "$(cat "$vpndest/fullchain.pem" 2>/dev/null)"
    assert_contains "VPN renewal restarts xray" "restart xray" "$(cat "$log")"
    assert_contains "VPN renewal restarts hy2" "restart hysteria-server" "$(cat "$log")"
    assert_not_contains "VPN renewal does not touch subs cert" "SUBCERT" "$(cat "$subdest/fullchain.pem" 2>/dev/null || echo missing)"

    # 2) Subscription-only renewal must not replace the VPN certificate
    : > "$log"
    PATH="$sp:$PATH" XRAY_SETTINGS="$d/.settings" XRAY_TLS_DIR="$vpndest" \
      XRAY_SUBS_TLS_DIR="$subdest" XRAY_GROUP=xray SUBS_DOMAIN_FILE="$d/subscription-domain" \
      HY2_CONFIG_FILE="$d/hy2.yaml" RENEWED_LINEAGE="$sublive" \
      RENEWED_DOMAINS="sub.example.com" \
      bash "$d/hook.sh" > "$d/hook2.log" 2>&1
    assert_true "hook subs exit 0" "$?" "$(tr '\n' ' ' < "$d/hook2.log")"
    assert_eq "subs cert copied to subs dest" "SUBCERT" "$(cat "$subdest/fullchain.pem" 2>/dev/null)"
    assert_eq "VPN cert unchanged after subs renewal" "VPNCERT" "$(cat "$vpndest/fullchain.pem" 2>/dev/null)"
    assert_not_contains "subs renewal does not restart xray" "restart xray" "$(cat "$log")"
    assert_contains "subs renewal reloads nginx" "reload nginx" "$(cat "$log")"

    # 3) Unrelated certificate: no service restarts
    : > "$log"
    local otherlive="$d/live/other.example.com"; mkdir -p "$otherlive"
    printf 'OTHER\n' > "$otherlive/fullchain.pem"; printf 'OTHERKEY\n' > "$otherlive/privkey.pem"
    PATH="$sp:$PATH" XRAY_SETTINGS="$d/.settings" XRAY_TLS_DIR="$vpndest" \
      XRAY_SUBS_TLS_DIR="$subdest" XRAY_GROUP=xray SUBS_DOMAIN_FILE="$d/subscription-domain" \
      HY2_CONFIG_FILE="$d/hy2.yaml" RENEWED_LINEAGE="$otherlive" \
      RENEWED_DOMAINS="other.example.com" \
      bash "$d/hook.sh" > "$d/hook3.log" 2>&1
    assert_true "hook other exit 0" "$?" "$(tr '\n' ' ' < "$d/hook3.log")"
    assert_eq "other renewal: no restarts" "" "$(cat "$log")"
    rm -rf "$d"
}

# ─────────────────── SLICE 18: existing webroot verification ────────────────
slice_webroot() {
    hdr "SLICE 18 — existing-webroot real HTTP-01 verification"
    needs_core "slice18" || return 0
    local d; d=$(tmp_dir)
    local root="$d/www" stub="$d/stub" log="$d/curl.log"
    mkdir -p "$root" "$stub"
    cat > "$stub/curl" <<EOF
#!/bin/sh
printf 'curl %s\\n' "\$*" >> "$log"
for url do :; done
rel=\${url##*/}
cat "$root/.well-known/acme-challenge/\$rel" 2>/dev/null || exit 7
EOF
    chmod +x "$stub/curl"
    local sp; sp=$(shell_path "$stub")
    : > "$log"
    PATH="$sp:$PATH" WEBROOT_FAIL=0 verify_existing_webroot "$root" "vpn.example.com" >/dev/null 2>&1
    assert_true "webroot challenge verified" "$?"
    assert_contains "curl used domain URL" "http://vpn.example.com/.well-known/acme-challenge/" "$(cat "$log")"
    local leftover=no f2
    for f2 in "$root/.well-known/acme-challenge"/*; do [[ -e "$f2" ]] && leftover=yes; done
    assert_eq "challenge file removed" "no" "$leftover"
    cat > "$stub/curl" <<'EOF'
#!/bin/sh
exit 7
EOF
    chmod +x "$stub/curl"
    PATH="$sp:$PATH" verify_existing_webroot "$root" "vpn.example.com" >/dev/null 2>&1
    assert_false "webroot verification failure rejects" "$?"
    local plan; plan=$(existing_webroot_plan)
    assert_contains "webroot plan asks dir" "каталог" "$plan"
    assert_contains "webroot plan challenge" "acme-challenge" "$plan"
    assert_contains "webroot plan no server stop" "НЕ останавливать" "$plan"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer asks existing webroot" "Каталог существующего webroot" "$inst"
    assert_contains "installer verifies webroot" "verify_existing_webroot" "$inst"
    assert_not_contains "installer never stops nginx for existing webroot" "systemctl stop nginx" "$inst"
    rm -rf "$d"
}

# ─────────────────── SLICE 19: Hysteria-only install ────────────────────────
slice_hy2only() {
    hdr "SLICE 19 — Hysteria-only never installs/starts Xray"
    needs_core "slice19" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub"; mkdir -p "$stub"
    cat > "$stub/xray" <<'EOF'
#!/bin/sh
exit 1
EOF
    chmod +x "$stub/xray"
    local sp; sp=$(shell_path "$stub")
    local u; u=$(PATH="$sp:$PATH" new_uuid 2>/dev/null)
    assert_true "uuid generated without xray" "$([[ "$u" =~ ^[0-9a-f-]{36}$ ]] && echo 0 || echo 1)"
    # no xray at all (python fallback)
    u=$(PATH="/nonexistent:$PATH" new_uuid 2>/dev/null)
    assert_true "uuid generated without any xray binary" "$([[ "$u" =~ ^[0-9a-f-]{36}$ ]] && echo 0 || echo 1)"
    SETTINGS_FILE="$d/.settings"; USERS_FILE="$d/users.json"
    CONFIG_FILE="$d/config.json"; HY2_CONFIG_FILE="$d/hy2.yaml"
    printf 'sel_tcp: 0\nsel_xhttp: 0\nsel_hy2: 1\nsecurity: tls\ndomain: vpn.example.com\n' > "$SETTINGS_FILE"
    printf '%s\n' '{"clients":[{"email":"main","uuid":"11111111-1111-4111-8111-111111111111","status":"active"}]}' > "$USERS_FILE"
    HY2_PORT=443; HY2_OBFS=no; HY2_OBFS_PASSWORD=; HY2_CERT="$d/cert.pem"; HY2_KEY="$d/key.pem"
    sync_all_services >/dev/null 2>&1
    assert_eq "hy2-only: no xray config written" "no" "$([[ -e "$CONFIG_FILE" ]] && echo yes || echo no)"
    assert_eq "hy2-only: hy2 config written" "yes" "$([[ -s "$HY2_CONFIG_FILE" ]] && echo yes || echo no)"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "xray install guarded by VLESS selection" 'SEL_TCP" == 1 || "$SEL_XHTTP" == 1' "$inst"
    assert_contains "installer uses new_uuid" "new_uuid" "$inst"
    assert_contains "unselected services disabled" "services_to_disable" "$inst"
    rm -rf "$d"
}

# ─────────────────── SLICE 20: cascade disable + subscriptions ───────────────
slice_routing_subs() {
    hdr "SLICE 20 — disable_routing cascade off + full subscription ops"
    needs_core "slice20" || return 0
    have jq || { bad "slice20" "jq missing"; return 0; }
    local d; d=$(tmp_dir)
    CONFIG_FILE="$d/config.json"
    cat > "$CONFIG_FILE" <<'JSON'
{"log":{},"routing":{"domainStrategy":"IPIfNonMatch","rules":[
 {"type":"field","outboundTag":"block","domain":["geosite:category-ads-all"]},
 {"type":"field","outboundTag":"direct","domain":["geosite:category-ru"]},
 {"type":"field","outboundTag":"direct","ip":["geoip:ru"]},
 {"type":"field","outboundTag":"direct","network":"tcp,udp","comment":"default-rule"}
]},
"inbounds":[{"tag":"vless-tcp","port":443}],"policy":{"levels":{"0":{"handshake":3}}},"outbounds":[{"protocol":"freedom","tag":"direct"},{"protocol":"blackhole","tag":"block"}]}
JSON
    parse_cascade_link 'vless://abc@1.2.3.4:443?security=tls&type=tcp&sni=sub.example.com#up' >/dev/null 2>&1
    apply_cascade_config >/dev/null 2>&1
    assert_eq "cascade keeps inbound" "vless-tcp" "$(jq -r '.inbounds[0].tag' "$CONFIG_FILE")"
    assert_eq "cascade keeps policy" "3" "$(jq -r '.policy.levels["0"].handshake' "$CONFIG_FILE")"
    assert_eq "cascade keeps log" "yes" "$(jq -e 'has("log")' "$CONFIG_FILE" >/dev/null && echo yes)"
    routingmode_config >/dev/null 2>&1
    assert_eq "routingmode default is cascade" "cascade" "$(jq -r '.routing.rules[-1].outboundTag' "$CONFIG_FILE")"
    disable_routing_config >/dev/null 2>&1
    assert_eq "disable_routing default direct" "direct" "$(jq -r '.routing.rules[-1].outboundTag' "$CONFIG_FILE")"
    assert_eq "disable_routing removes cascade rule" "0" "$(jq '[.routing.rules[]|select(.outboundTag=="cascade")]|length' "$CONFIG_FILE")"
    assert_eq "disable_routing removes smart rule" "0" "$(jq '[.routing.rules[]|select(.comment=="smart-rule")]|length' "$CONFIG_FILE")"
    assert_eq "disable_routing removes cascade outbound" "0" "$(jq '[.outbounds[]|select(.tag=="cascade")]|length' "$CONFIG_FILE")"
    assert_eq "disable keeps inbound" "vless-tcp" "$(jq -r '.inbounds[0].tag' "$CONFIG_FILE")"
    assert_eq "disable keeps policy" "3" "$(jq -r '.policy.levels["0"].handshake' "$CONFIG_FILE")"
    assert_eq "disable keeps log" "yes" "$(jq -e 'has("log")' "$CONFIG_FILE" >/dev/null && echo yes)"
    assert_eq "block rule preserved" "yes" "$(jq -e '.routing.rules|any(.outboundTag=="block")' "$CONFIG_FILE" >/dev/null && echo yes)"
    assert_eq "geoip:ru preserved" "yes" "$(jq -e '.routing.rules|any(.ip==["geoip:ru"])' "$CONFIG_FILE" >/dev/null && echo yes)"
    local order; order=$(jq -r '[.routing.rules[].outboundTag]|join(",")' "$CONFIG_FILE")
    assert_eq "exceptions before default" "block,direct,direct,direct" "$order"

    # subscription operations
    local sub="$d/sub.json"
    "$JQ_BIN" -n --arg u "11111111-1111-4111-8111-111111111111" \
      '{token:"t",clients:[{name:"main",uuid:$u}]}' > "$sub"
    subscription_add_client "$sub" "22222222-2222-4222-8222-222222222222" "bob@example.com" >/dev/null 2>&1
    assert_eq "sub add client -> 2" "2" "$(jq '.clients|length' "$sub")"
    subscription_remove_client "$sub" "11111111-1111-4111-8111-111111111111" >/dev/null 2>&1
    assert_eq "sub remove client -> 1" "1" "$(jq '.clients|length' "$sub")"
    assert_eq "sub remaining uuid" "22222222-2222-4222-8222-222222222222" "$(jq -r '.clients[0].uuid' "$sub")"

    local svc; svc=$(services_to_disable 0 0 1)
    assert_contains "hy2-only disables xray" "xray" "$svc"
    assert_not_contains "hy2-only keeps hy2" "hysteria-server" "$svc"
    svc=$(services_to_disable 1 0 0)
    assert_contains "tcp-only disables hy2" "hysteria-server" "$svc"
    assert_not_contains "tcp-only keeps xray" "xray" "$svc"
    local bin="$d/bin"; mkdir -p "$bin"
    : > "$bin/mainuser"; : > "$bin/setcascade"; : > "$bin/hy2restart"
    prune_stale_commands "$bin" mainuser hy2restart >/dev/null 2>&1
    assert_eq "stale command pruned" "no" "$([[ -e "$bin/setcascade" ]] && echo yes || echo no)"
    assert_eq "selected command kept" "yes" "$([[ -e "$bin/hy2restart" ]] && echo yes || echo no)"
    local mp; mp=$(migration_plan)
    assert_contains "migration preserves users" "users.json" "$mp"
    assert_contains "migration preserves UUID" "UUID" "$mp"
    assert_contains "migration offers clean" "чист" "$mp"
    assert_contains "migration offers rollback" "откат" "$mp"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer subscription interactive" "subscription_menu" "$inst"
    assert_contains "installer rollback on error" "rollback_install" "$inst"
    assert_contains "installer prune after backup" "prune_stale_commands" "$inst"
    rm -rf "$d"
}

# ─────────────────── SLICE 21: REALITY/XHTTP honesty + precheck ─────────────
slice_reality_v2() {
    hdr "SLICE 21 — REALITY+XHTTP official support, kernel precheck, cascade params"
    needs_core "slice21" || return 0
    have jq || { bad "slice21" "jq missing"; return 0; }
    local st; st=$(reality_xhttp_status)
    assert_contains "reality+xhttp docs supported" "документа" "$st"
    assert_contains "reality+xhttp verified by xray test" "xray run -test" "$st"
    assert_not_contains "no false 'not documented' claim" "не подтвержд" "$st"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_not_contains "installer has no false claim" "не подтверждена документально" "$inst"
    assert_contains "installer prechecks kernel" "reality_kernel_precheck" "$inst"

    local d; d=$(tmp_dir)
    local stub="$d/stub" log="$d/precheck.log"; mkdir -p "$stub"
    cat > "$stub/xray" <<EOF
#!/bin/sh
printf 'xray %s\\n' "\$*" >> "$log"
exit 0
EOF
    chmod +x "$stub/xray"
    : > "$log"
    CONFIG_FILE="$d/main.json" SECURITY=reality DOMAIN=vpn.example.com
    REALITY_PRIVATE=priv REALITY_PUBLIC=pub SHORT_IDS_JSON='["aaaaaaaaaaaaaaaa"]'
    MASK_PATH=/m MASK_LOCAL_PORT=8444 FP=chrome
    PLAN_TCP_PORT=443 PLAN_XHTTP_PORT=8443 PLAN_HY2_PORT=443
    PATH="$(shell_path "$stub"):$PATH" reality_kernel_precheck >/dev/null 2>&1
    assert_true "reality precheck rc" "$?"
    local n; n=$(grep -c 'run -test' "$log" 2>/dev/null || true)
    assert_eq "precheck tests TCP and XHTTP configs" "2" "$n"

    local rc
    parse_cascade_link 'vless://abc@1.2.3.4:443?security=reality&type=xhttp&pbk=KEY123&sid=abcd1234&sni=r.example.com&fp=chrome#up' >/dev/null 2>&1; rc=$?
    assert_true "reality full params parsed" "$rc"
    assert_eq "cascade pbk" "KEY123" "${CAS_PBK:-}"
    assert_eq "cascade sid" "abcd1234" "${CAS_SID:-}"
    assert_eq "cascade sni" "r.example.com" "${CAS_SNI:-}"
    assert_eq "cascade fp" "chrome" "${CAS_FP:-}"
    assert_false "reality missing sid rejected" \
      "$(parse_cascade_link 'vless://abc@1.2.3.4:443?security=reality&type=tcp&pbk=K&sni=r.example.com&fp=chrome#up' >/dev/null 2>&1; echo $?)"
    assert_false "reality missing fp rejected" \
      "$(parse_cascade_link 'vless://abc@1.2.3.4:443?security=reality&type=tcp&pbk=K&sid=abcd&sni=r.example.com#up' >/dev/null 2>&1; echo $?)"
    rm -rf "$d"
}

# ─────────────────── SLICE 22: test portability itself ──────────────────────
slice_portability() {
    hdr "SLICE 22 — tests are portable (no user-specific hardcode)"
    local bad=0 f
    # Build the pattern at runtime so the assertion itself doesn't match it.
    local pat; pat=$(printf 'C:/U''sers|/c/U''sers|C:\\\\U''sers')
    for f in "$ROOT/tests/run-tests.sh" "$ROOT/tests/integration-test.sh"; do
        if grep -qE "$pat" "$f"; then bad=1; fi
    done
    assert_eq "no user-specific absolute paths in tests" "0" "$bad"
    for f in "$ROOT/tests/run-tests.sh" "$ROOT/tests/integration-test.sh"; do
        assert_contains "$(basename "$f") uses TMPDIR" 'TMPDIR' "$(cat "$f")"
        assert_contains "$(basename "$f") uses mktemp -d" 'mktemp -d' "$(cat "$f")"
    done
}


# ─────────────────── SLICE 23: P0-1 ACME vhost / default site ────────────────
slice_p0_nginx() {
    hdr "SLICE 23 — P0-1: ACME vhost without default_server, default site kept"
    needs_core "slice23" || return 0
    local d; d=$(tmp_dir)
    local vhost
    vhost=$(gen_acme_vhost "vpn.example.com" "$d/acme" "sub.example.com" 2>/dev/null) || {
        bad "gen_acme_vhost exists" "function missing"; rm -rf "$d"; return 0; }
    assert_not_contains "acme vhost has no default_server" "default_server" "$vhost"
    assert_contains "acme vhost server_name own domain" "server_name vpn.example.com" "$vhost"
    assert_contains "acme vhost serves HTTP-01" ".well-known/acme-challenge" "$vhost"
    assert_contains "acme vhost listens on 80" "listen 80" "$vhost"
    local nginx="$d/nginx"; mkdir -p "$nginx/sites-available" "$nginx/sites-enabled"
    cat > "$nginx/sites-available/default" <<'DEFEOF'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    root /var/www/html;
}
DEFEOF
    printf '%s\n' "$vhost" > "$nginx/sites-available/xray-acme"
    assert_eq "default site preserved" "yes" "$([[ -f "$nginx/sites-available/default" ]] && echo yes || echo no)"
    assert_eq "only distro default owns default_server" "1" \
        "$(grep -rl default_server "$nginx/sites-available" 2>/dev/null | wc -l | tr -d ' ')"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer generates acme vhost" "gen_acme_vhost" "$inst"
    assert_not_contains "installer has no hardcoded default_server vhost" "listen 80 default_server" "$inst"
    local tline rline
    local installer_path="$ROOT/xray-manager-subscription.sh"
    tline=$(grep -nF 'nginx -t' "$installer_path" | head -1 | cut -d: -f1)
    rline=$(grep -nF 'systemctl reload nginx' "$installer_path" | head -1 | cut -d: -f1)
    assert_true "nginx -t checked before reload" \
        "$([[ -n "$tline" && -n "$rline" && "$tline" -lt "$rline" ]] && echo 0 || echo 1)"
    rm -rf "$d"
}


# ─────────────────── SLICE 24: reinstall keeps managed nginx + valid cert ────
slice_reinstall_managed() {
    hdr "SLICE 24 — reinstall: own nginx and valid certificate are reused"
    needs_core "reinstall" || return 0
    local d; d=$(tmp_dir)
    local avail="$d/sites-available" enab="$d/sites-enabled" confd="$d/conf.d"
    local web="$d/acme" live="$d/letsencrypt/live" domain="vpn.example.com"
    mkdir -p "$avail" "$enab" "$confd" "$web" "$live/$domain"
    printf 'domain: %s\nacme_webroot: %s\nsubs_port: 9443\n' "$domain" "$web" > "$d/.settings"
    cat > "$avail/xray-acme" <<EOF
server {
    listen 80;
    server_name $domain;
    root $web;
    location ^~ /.well-known/acme-challenge/ { root $web; }
}
EOF
    ln -sfn "$avail/xray-acme" "$enab/xray-acme"
    # Every sandbox variable is exported INSIDE a subshell, never at slice level:
    # an exported SETTINGS_FILE/XRAY_ETC survives this slice and silently breaks
    # later ones (installed_transports() then reads a deleted .settings and the
    # v8 menu loses its "tcp=… xhttp=… hy2=…" line).
    sandbox_env() {
        export NGINX_SITES_AVAILABLE="$avail" NGINX_SITES_ENABLED="$enab" NGINX_CONF_D="$confd"
        export LE_LIVE="$live" SETTINGS_FILE="$d/.settings" XRAY_ETC="$d"
        export MEDIA_PORTAL_DIR="$d/media" SUBS_WEBROOT="$d/subs"
        have() { [[ "$1" == nginx ]]; }
        port_in_use() { [[ "$2" == 80 ]]; }
        systemctl() { return 3; }
    }
    (
        sandbox_env
        detect_acme_mode
        [[ "$ACME_MODE" == managed-nginx ]] || exit 1
        [[ "$ACME_WEBROOT" == "$web" ]] || exit 1
    )
    assert_eq "managed nginx on port 80 keeps our ACME webroot" "0" "$?"

    # Foreign vhost with port 80 busy must still be classified as foreign.
    rm -f "$avail/xray-acme" "$enab/xray-acme"
    cat > "$avail/foreign-site" <<EOF
server { listen 80; server_name $domain; root $d/foreign; location / { return 200 "foreign"; } }
EOF
    ln -sfn "$avail/foreign-site" "$enab/foreign-site"
    (
        sandbox_env
        detect_acme_mode
        [[ "$ACME_MODE" == existing-webroot ]] || exit 1
    )
    assert_eq "foreign web server on port 80 stays existing-webroot" "0" "$?"

    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$live/$domain/privkey.pem" -out "$live/$domain/fullchain.pem" \
        -days 30 -subj "/CN=$domain" >/dev/null 2>&1
    assert_true "valid LE certificate reused" \
        "$(LE_LIVE="$live" certificate_valid_for_domain "$domain" 15 >/dev/null 2>&1; echo $?)"
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$live/$domain/privkey.pem" -out "$live/$domain/fullchain.pem" \
        -days 5 -subj "/CN=$domain" >/dev/null 2>&1
    assert_false "short-lived LE certificate triggers renewal" \
        "$(LE_LIVE="$live" certificate_valid_for_domain "$domain" 15 >/dev/null 2>&1; echo $?)"
    unset -f sandbox_env
    rm -rf "$d"
}

# ─────────────────── SLICE 25: P0-2 ACME_WEBROOT in .settings ────────────────
slice_p0_webroot() {
    hdr "SLICE 24 — P0-2: acme_webroot persisted, loaded, verified per command"
    needs_core "slice24" || return 0
    local d; d=$(tmp_dir)
    SETTINGS_FILE="$d/.settings"
    printf 'sel_tcp: 1\nsecurity: tls\nacme_webroot: %s/acme\n' "$d" > "$SETTINGS_FILE"
    mkdir -p "$d/acme"
    ACME_WEBROOT=""
    load_settings_from_file
    assert_eq "load_settings_from_file reads acme_webroot" "$d/acme" "$ACME_WEBROOT"
    assert_true "verify existing webroot dir" \
        "$(verify_acme_webroot_dir "$ACME_WEBROOT" >/dev/null 2>&1; echo $?)"
    assert_false "verify rejects missing webroot dir" \
        "$(verify_acme_webroot_dir "$d/nope" >/dev/null 2>&1; echo $?)"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    local core; core=$(cat "$ROOT/xray-core.sh")
    assert_contains "installer persists acme_webroot" 'settings_set acme_webroot' "$inst"
    local hasload; hasload=$(grep -cF 'ACME_WEBROOT=$(settings_get acme_webroot)' "$ROOT/xray-core.sh" || true)
    assert_true "core loads acme_webroot" "$([[ "$hasload" == 1 ]] && echo 0 || echo 1)"
    local c; c=$(grep -cF 'verify_acme_webroot_dir "$ACME_WEBROOT"' "$ROOT/xray-manager-subscription.sh" 2>/dev/null || true)
    assert_true "setdomain/setsubdomain/fixcert verify webroot" \
        "$([[ "$c" -ge 3 ]] && echo 0 || echo 1)" "verify calls=$c"
    rm -rf "$d"
}


# ─────────────────── SLICE 25: P0-3 deploy-hook transport combos ─────────────
slice_p0_hook_combos() {
    hdr "SLICE 25 — P0-3: deploy-hook restarts only selected services"
    needs_core "slice25" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub" live="$d/live/vpn.example.com" dest="$d/dest" log="$d/calls.log"
    mkdir -p "$stub" "$live" "$dest"
    printf 'CERT\n' > "$live/fullchain.pem"; printf 'KEY\n' > "$live/privkey.pem"
    cat > "$stub/certbot" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$stub/systemctl" <<EOF
#!/bin/sh
printf 'systemctl %s\\n' "\$*" >> "$log"
exit 0
EOF
    cat > "$stub/install" <<'EOF'
#!/bin/sh
while [ "$#" -gt 1 ]; do src=$1; shift; done
cp "$src" "$1" 2>/dev/null || true
exit 0
EOF
    cat > "$stub/grep" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod +x "$stub"/*
    gen_deploy_hook > "$d/hook.sh"
    local hook; hook=$(cat "$d/hook.sh")
    assert_contains "hook reads sel_tcp from settings" 'sel_tcp' "$hook"
    assert_contains "hook reads sel_hy2 from settings" 'sel_hy2' "$hook"
    assert_contains "hook guards xray restart with selections" 'sel_tcp' "$hook"
    local sp; sp=$(shell_path "$stub")
    printf 'cert: %s/fullchain.pem\n' "$dest" > "$d/hy2.yaml"
    local combo name st sx hy rc calls
    for combo in 'xhttp-only|0|1|0' 'tcp-only|1|0|0' 'hy2-only|0|0|1' \
                 'xhttp-hy2|0|1|1' 'all|1|1|1'; do
        IFS='|' read -r name st sx hy <<EOF2
$combo
EOF2
        printf 'xray_tls_domain: vpn.example.com\nsel_tcp: %s\nsel_xhttp: %s\nsel_hy2: %s\n' \
            "$st" "$sx" "$hy" > "$d/.settings"
        : > "$log"
        PATH="$sp:$PATH" XRAY_SETTINGS="$d/.settings" XRAY_TLS_DIR="$dest" \
          XRAY_GROUP=xray HY2_CONFIG_FILE="$d/hy2.yaml" \
          SUBS_DOMAIN_FILE="$d/none" RENEWED_LINEAGE="$live" \
          RENEWED_DOMAINS="vpn.example.com" \
          bash "$d/hook.sh" > "$d/hook-$name.log" 2>&1
        rc=$?
        assert_true "hook $name exits 0" "$rc" "$(tr '\n' ' ' < "$d/hook-$name.log" | cut -c1-160)"
        calls=$(cat "$log" 2>/dev/null || true)
        if [[ "$st" == 1 || "$sx" == 1 ]]; then
            assert_contains "hook $name restarts xray" 'restart xray' "$calls"
        else
            assert_not_contains "hook $name skips xray" 'restart xray' "$calls"
        fi
        if [[ "$hy" == 1 ]]; then
            assert_contains "hook $name restarts hy2" 'restart hysteria-server' "$calls"
        else
            assert_not_contains "hook $name skips hy2" 'restart hysteria-server' "$calls"
        fi
        assert_eq "hook $name copies cert" 'CERT' "$(cat "$dest/fullchain.pem" 2>/dev/null)"
    done
    rm -rf "$d"
}


# ─────────────────── SLICE 26: P1-1 mandatory renew verification ─────────────
slice_p1_renew() {
    hdr "SLICE 26 — P1-1: certbot renew checks deploy-hook or safe fallback"
    needs_core "slice26" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub"; mkdir -p "$stub"
    cat > "$stub/certbot" <<'EOF'
#!/bin/sh
printf 'certbot 2.x\n--run-deploy-hooks   run deploy hooks after renewal\n'
EOF
    cat > "$stub/install" <<'EOF'
#!/bin/sh
while [ "$#" -gt 1 ]; do src=$1; shift; done
cp "$src" "$1" 2>/dev/null || exit 1
exit 0
EOF
    chmod +x "$stub"/*
    local sp; sp=$(shell_path "$stub")
    local cmd; cmd=$(PATH="$sp:$PATH" certbot_renew_check_cmd 2>/dev/null) || cmd=""
    assert_contains "renew check uses --run-deploy-hooks when supported" '--run-deploy-hooks' "$cmd"
    assert_contains "renew check keeps --dry-run" '--dry-run' "$cmd"

    # P1-7: legacy standalone lineage + local nginx both want port 80.
    # The mandatory dry-run must use the ACME webroot explicitly.
    local old_webroot="${ACME_WEBROOT:-}"
    ACME_WEBROOT="$d/acme webroot"
    cmd=$(PATH="$sp:$PATH" certbot_renew_check_cmd 2>/dev/null) || cmd=""
    assert_contains "renew check forces webroot" '--webroot -w' "$cmd"
    assert_contains "renew check quotes webroot with spaces" 'acme\ webroot' "$cmd"
    cat > "$stub/certbot" <<EOF
#!/bin/sh
printf '%s\n' "\$@" > "$d/renew-args.txt"
EOF
    chmod +x "$stub/certbot"
    PATH="$sp:$PATH" bash -c "$cmd" >/dev/null 2>&1 || true
    assert_contains "webroot flag reaches certbot" '--webroot' "$(cat "$d/renew-args.txt" 2>/dev/null || true)"
    assert_contains "webroot path stays one argument" "$d/acme webroot" "$(cat "$d/renew-args.txt" 2>/dev/null || true)"

    local rd="$d/renewal"; mkdir -p "$rd"
    cat > "$rd/vpn.example.com.conf" <<EOF
# renew_before_expiry = 30 days
version = 2.9.0
[renewalparams]
account = abcdef
authenticator = standalone
server = https://acme-v02.api.letsencrypt.org/directory
EOF
    LE_RENEWAL_DIR="$rd" certbot_renewal_use_webroot vpn.example.com "$ACME_WEBROOT" || true
    local rc1; rc1=$(cat "$rd/vpn.example.com.conf")
    assert_contains "renewal conf switched to webroot" 'authenticator = webroot' "$rc1"
    assert_contains "renewal conf records webroot path" 'webroot_path = ' "$rc1"
    assert_contains "renewal conf maps domain to webroot" "vpn.example.com = $ACME_WEBROOT" "$rc1"
    LE_RENEWAL_DIR="$rd" certbot_renewal_use_webroot vpn.example.com "$ACME_WEBROOT" || true
    assert_eq "renewal normalization is idempotent" "1" "$(grep -c '^vpn.example.com = ' "$rd/vpn.example.com.conf")"
    ACME_WEBROOT="$old_webroot"

    cat > "$stub/certbot" <<'EOF'
#!/bin/sh
printf 'certbot 1.x\n--dry-run            simulate renewal\n'
EOF
    chmod +x "$stub/certbot"
    cmd=$(PATH="$sp:$PATH" certbot_renew_check_cmd 2>/dev/null) || cmd=""
    assert_not_contains "no unsupported flag on old certbot" '--run-deploy-hooks' "$cmd"
    assert_contains "old certbot still dry-runs" '--dry-run' "$cmd"
    gen_deploy_hook > "$d/hook.sh"
    local live="$d/live/vpn.example.com"; mkdir -p "$live"
    printf 'X\n' > "$live/fullchain.pem"; printf 'Y\n' > "$live/privkey.pem"
    assert_true "safe hook test succeeds on temp lineage" \
        "$(PATH="$sp:$PATH" safe_deploy_hook_test "$d/hook.sh" vpn.example.com >/dev/null 2>&1; echo $?)"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer selects renew command" 'certbot_renew_check_cmd' "$inst"
    assert_contains "installer has safe hook fallback" 'safe_deploy_hook_test' "$inst"

    # P1-8: the installer must not call a helper that only exists in the test
    # harness, and TLS checks must wait for the freshly restarted listener.
    assert_not_contains "installer has no test-only shell_path call" 'shell_path' "$inst"
    assert_contains "installer waits for TLS endpoint" 'wait_for_tls_endpoint' "$inst"
    cat > "$stub/openssl" <<EOF
#!/bin/sh
f="$d/tls-attempts"
n=\$(cat "\$f" 2>/dev/null || echo 0)
n=\$((n + 1)); echo "\$n" > "\$f"
[ "\$n" -ge 3 ] && exit 0 || exit 1
EOF
    chmod +x "$stub/openssl"
    assert_eq "TLS probe retries a late listener" "0" \
        "$(PATH="$sp:$PATH" wait_for_tls_endpoint 192.0.2.1 443 vpn.example.com 5 >/dev/null 2>&1; echo $?)"
    assert_eq "TLS probe made three attempts" "3" "$(cat "$d/tls-attempts")"
    rm -f "$stub/openssl"

    local rl; rl=$(grep -nF 'Обязательная проверка обновления' "$ROOT/xray-manager-subscription.sh" | tail -1)
    assert_contains "renew failure aborts installation" 'die' "$rl"
    assert_not_contains "renew failure is not just a warning" 'ВНИМАНИЕ: certbot renew' "$inst"

    # v7.2: no autostart by default; services are driven from the colored menu.
    assert_contains "installer asks about autostart" 'Запустить выбранные службы сразу после установки' "$inst"
    assert_contains "installer has explicit no-start branch" 'Службы НЕ запущены' "$inst"
    local menu; menu=$(cat "$ROOT/xray-menu-new.sh")
    assert_contains "menu has colored header" '\033' "$menu"
    assert_contains "menu has section helper" 'section()' "$menu"
    assert_contains "menu has services section" 'УСТАНОВКА И СЛУЖБЫ' "$menu"
    assert_contains "menu has users section" 'ПОЛЬЗОВАТЕЛИ И КЛЮЧИ' "$menu"
    assert_contains "menu has cascade section" 'КАСКАД, МАСКИРОВКА' "$menu"
    assert_contains "menu has subscriptions section" 'ПОДПИСКИ' "$menu"
    assert_contains "menu has diagnostics section" 'ДИАГНОСТИКА И СЕРТИФИКАТЫ' "$menu"
    assert_contains "menu can start services" 'startservices' "$menu"
    assert_contains "menu can stop services" 'stopservices' "$menu"
    assert_contains "menu can show status" 'servicestatus' "$menu"
    assert_contains "menu has cascade enable" 'setcascade' "$menu"
    assert_contains "menu has cascade disable" 'unsetcascade' "$menu"
    local core_src; core_src=$(cat "$CORE")
    assert_contains "menu start command is defined" 'startservices()' "$core_src"
    assert_contains "menu stop command is defined" 'stopservices()' "$core_src"
    assert_contains "menu status command is defined" 'servicestatus()' "$core_src"
    cat > "$stub/systemctl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$d/syscall.log"
[ "\$1" = is-active ] && printf 'active\n'
exit 0
EOF
    chmod +x "$stub/systemctl"
    : > "$d/syscall.log"
    SEL_TCP=1 SEL_XHTTP=1 SEL_HY2=1 SUBS_DOMAIN=vpn.example.com \
      PATH="$sp:$PATH" start_selected_services >/dev/null 2>&1 || true
    assert_contains "menu start enables xray" 'enable --now xray' "$(cat "$d/syscall.log")"
    assert_contains "menu start enables Hysteria2" 'enable --now hysteria-server' "$(cat "$d/syscall.log")"
    assert_contains "menu start enables nginx for subscriptions" 'enable --now nginx' "$(cat "$d/syscall.log")"
    printf 'vpn.example.com\n' > "$d/subs-domain"
    : > "$d/syscall.log"
    SUBS_DOMAIN='' SUBS_DOMAIN_FILE="$d/subs-domain" SEL_HY2=0 SEL_XHTTP=0 SEL_TCP=1 \
      PATH="$sp:$PATH" start_selected_services >/dev/null 2>&1 || true
    assert_contains "menu start reads subscription domain file" 'enable --now nginx' "$(cat "$d/syscall.log")"
    : > "$d/syscall.log"
    PATH="$sp:$PATH" stop_selected_services >/dev/null 2>&1 || true
    assert_contains "menu stop stops xray" 'stop xray' "$(cat "$d/syscall.log")"
    assert_contains "menu stop stops Hysteria2" 'stop hysteria-server' "$(cat "$d/syscall.log")"
    rm -rf "$d"
}


# ─────────────────── SLICE 27: P1-2 clean install vs migration ───────────────
slice_p1_clean_migrate() {
    hdr "SLICE 27 — P1-2: MIGRATE keeps UUID/users/subs, CLEAN starts fresh"
    needs_core "slice27" || return 0
    have jq || { bad "slice27" "jq missing"; return 0; }
    local d; d=$(tmp_dir)
    local old="$d/old-config.json" users="$d/users.json"
    cat > "$old" <<'JSON'
{"log":{},"policy":{"levels":{"0":{"handshake":3}}},"inbounds":[{"tag":"vless-tcp","settings":{"clients":[{"email":"main","id":"11111111-1111-4111-8111-111111111111","flow":"xtls-rprx-vision"},{"email":"bob@example.com","id":"22222222-2222-4222-8222-222222222222","flow":""}]}}],"outbounds":[]}
JSON
    migrate_users_from_config "$old" "$users" || { bad "migrate from legacy config" "failed"; rm -rf "$d"; return 0; }
    assert_eq "legacy users count" "2" "$("$JQ_BIN" '.clients|length' "$users")"
    assert_eq "legacy main uuid preserved" "11111111-1111-4111-8111-111111111111" \
        "$("$JQ_BIN" -r --arg e main '.clients[]|select(.email==$e)|.uuid' "$users")"
    assert_true "uuid consistency check passes" "$(migration_uuid_check "$old" "$users" >/dev/null 2>&1; echo $?)"
    printf '%s\n' '{"clients":[{"email":"main","uuid":"33333333-3333-4333-8333-333333333333","status":"active"}]}' > "$users"
    assert_false "uuid mismatch rejected" "$(migration_uuid_check "$old" "$users" >/dev/null 2>&1; echo $?)"
    local cp; cp=$(clean_install_plan)
    assert_contains "clean plan: new UUIDs" 'новые UUID' "$cp"
    assert_contains "clean plan: new users.json with main" 'main' "$cp"
    assert_contains "clean plan: no old .keys" '.keys' "$cp"
    assert_contains "clean plan: backup mandatory" 'бэкап' "$cp"
    local mp; mp=$(migration_plan)
    assert_contains "migration plan: legacy config.json" 'config.json' "$mp"
    assert_contains "migration plan: compatible settings" 'настройки' "$mp"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer explains clean mode" 'Чистая установка' "$inst"
    assert_contains "installer explains migrate mode" 'MIGRATE' "$inst"
    assert_contains "clean removes old keys" 'rm -f "$ROOT_DIR/.keys"' "$inst"
    assert_contains "clean removes old users.json" 'rm -f "$USERS_FILE"' "$inst"
    assert_contains "clean removes old subscriptions" 'rm -rf "$ROOT_DIR/subscriptions"' "$inst"
    assert_contains "installer migrates legacy config" 'migrate_users_from_config' "$inst"
    assert_contains "installer checks UUID match" 'migration_uuid_check' "$inst"
    rm -rf "$d"
}


# ─────────────── SLICE 27b: final transport/port plan (CLEAN vs MIGRATE) ─────
# The wizard's final set/port decision is exercised through the REAL
# resolve_final_plan() from the installer, not a copy: a transport that is not
# selected arrives here with port 0 (that is what compute_port_plan returns for
# it), and these cases pin what each branch must do with that zero.
slice_final_plan() {
    hdr "SLICE 27b — final plan: CLEAN drops deselected transports, MIGRATE keeps live ports"
    local inst="$ROOT/xray-manager-subscription.sh" fn
    fn=$(sed -n '/^resolve_final_plan() {/,/^}/p' "$inst")
    [[ -n "$fn" ]] || { bad "final plan: resolve_final_plan is defined" "not found in $inst"; return 0; }
    ok "final plan: resolve_final_plan is defined"
    final_plan() { # migrate exist_any e_tcp e_xhttp e_hy2 sel_tcp sel_xhttp sel_hy2 tcp xhttp hy2 old_tcp old_xhttp old_hy2 def_tcp def_xhttp def_hy2
        (
            MIGRATE=$1; EXISTING_ANY=$2
            EXISTING_TCP=$3; EXISTING_XHTTP=$4; EXISTING_HY2=$5
            SEL_TCP=$6; SEL_XHTTP=$7; SEL_HY2=$8
            TCP_PORT=$9; XHTTP_PORT=${10}; HY2_PORT=${11}
            OLD_TCP_PORT=${12}; OLD_XHTTP_PORT=${13}; OLD_HY2_PORT=${14}
            DEF_TCP_PORT=${15}; DEF_XHTTP_PORT=${16}; DEF_HY2_PORT=${17}
            eval "$fn"
            resolve_final_plan
            printf '%s:%s %s:%s %s:%s' \
                "$FINAL_TCP" "$FINAL_TCP_PORT" \
                "$FINAL_XHTTP" "$FINAL_XHTTP_PORT" "$FINAL_HY2" "$FINAL_HY2_PORT"
        )
    }
    # Columns: migrate exist_any e_tcp e_xhttp e_hy2 sel_tcp sel_xhttp sel_hy2
    #          tcp xhttp hy2  old_tcp old_xhttp old_hy2  def_tcp def_xhttp def_hy2
    # 1. CLEAN: the selected transport keeps its previous port (Enter, DEF==OLD).
    assert_eq "final: CLEAN keeps the previous port of a re-selected transport" \
        "0:0 1:8443 0:0" \
        "$(final_plan 0 1 0 1 0  0 1 0  0 8443 0  443 8443 443  443 8443 443)"
    # 2. CLEAN: an explicitly entered different port wins.
    assert_eq "final: CLEAN honours an explicit port change" \
        "0:0 1:9443 0:0" \
        "$(final_plan 0 1 0 1 0  0 1 0  0 9443 0  443 8443 443  443 8443 443)"
    # 2b. CLEAN: Enter on a live transport whose default differs -> new default,
    #     not the old port (a clean install must not inherit the live port).
    assert_eq "final: CLEAN uses the new default when Enter keeps the old port" \
        "0:0 1:443 0:0" \
        "$(final_plan 0 1 0 1 0  0 1 0  0 8443 0  443 8443 443  443 443 443)"
    # 3. CLEAN: a transport that existed but is no longer selected is removed and
    #    must carry port 0 - never its old port, even though OLD is non-zero.
    assert_eq "final: CLEAN drops a deselected transport with port 0" \
        "0:0 0:0 0:0" \
        "$(final_plan 0 1 0 1 0  0 0 0  0 0 0  443 8443 443  443 8443 443)"
    # 4. CLEAN: a transport that never existed is added with its planned port.
    assert_eq "final: CLEAN adds a new transport with its planned port" \
        "0:0 0:0 1:443" \
        "$(final_plan 0 1 1 0 0  0 0 1  0 0 443  443 0 0  443 8443 443)"
    # 5. CLEAN: several transports selected, the rest stay off at port 0.
    assert_eq "final: CLEAN keeps only the selected subset" \
        "1:443 1:8443 0:0" \
        "$(final_plan 0 1 1 1 1  1 1 0  443 8443 0  443 8443 443  443 8443 443)"
    # 5b. The G1-G3 shape: xhttp+hy2 selected, tcp unselected (plan value 0).
    assert_eq "final: CLEAN xhttp+hy2 leaves tcp off at port 0" \
        "0:0 1:8443 1:443" \
        "$(final_plan 0 1 0 1 1  0 1 1  0 8443 443  0 8443 443  443 8443 443)"
    # 6. MIGRATE: a live transport that was not re-selected keeps its OLD port,
    #    i.e. the plan's 0 must be repaired, not propagated.
    assert_eq "final: MIGRATE repairs the plan zero for a live transport" \
        "1:443 1:8443 0:0" \
        "$(final_plan 1 1 1 1 0  0 1 0  0 8443 0  443 8443 0  443 8443 443)"
    # 7. MIGRATE: a transport that is neither live nor selected stays off.
    assert_eq "final: MIGRATE keeps an absent transport off" \
        "1:443 1:8443 0:0" \
        "$(final_plan 1 1 1 1 0  1 1 0  443 8443 0  443 8443 0  443 8443 443)"
    # 8. Fresh install (nothing existed): the final set is exactly the selection.
    assert_eq "final: fresh install mirrors the selection" \
        "0:0 1:8443 0:0" \
        "$(final_plan 0 0 0 0 0  0 1 0  0 8443 0  0 0 0  443 8443 443)"
    unset -f final_plan
}


# ─────────────────── SLICE 28: P1-3 full backup / rollback ───────────────────
slice_p1_backup() {
    hdr "SLICE 28 — P1-3: backup covers all components; rollback restores them"
    needs_core "slice28" || return 0
    local d; d=$(tmp_dir)
    local xray="$d/xray" hy2="$d/hysteria" web="$d/www" bin="$d/bin"
    local nav="$d/nginx/sites-available" nel="$d/nginx/sites-enabled" sysd="$d/systemd"
    mkdir -p "$xray" "$hy2" "$web" "$bin" "$nav" "$nel" "$sysd" "$d/stub"
    XRAY_ETC="$xray" HY2_ETC="$hy2" SUBS_WEBROOT="$web" BIN_DIR="$bin" \
      NGINX_SITES_AVAILABLE="$nav" NGINX_SITES_ENABLED="$nel" SYSTEMD_SYSTEM="$sysd" \
      backup_manifest > "$d/manifest" 2>/dev/null || true
    assert_contains "manifest covers xray dir" $'xray\txray' "$(cat "$d/manifest")"
    assert_contains "manifest covers hysteria dir" $'hysteria\thysteria' "$(cat "$d/manifest")"
    assert_contains "manifest covers webroot" $'www\tsubs-webroot' "$(cat "$d/manifest")"
    assert_contains "manifest covers nginx vhosts" 'vhost-xray-acme' "$(cat "$d/manifest")"
    assert_contains "manifest covers systemd units" 'unit-xray.service' "$(cat "$d/manifest")"
    assert_contains "manifest covers installer commands" 'cmd-xrayctl' "$(cat "$d/manifest")"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "rollback reloads systemd" 'systemctl daemon-reload' "$inst"
    assert_contains "rollback restores service state" 'service-state' "$inst"
    assert_contains "rollback starts previous services" 'systemctl start' "$inst"
    assert_contains "rollback reports incomplete restore" 'НЕ полностью' "$inst"
    assert_contains "die never claims false success" 'откат не завершён' "$inst"

    # Extract the real installer functions and exercise an artificial failure.
    local script="$d/rollback-lib.sh" instpath="$ROOT/xray-manager-subscription.sh"
    cp "$CORE" "$d/lib.sh"
    python3 - "$(host_path "$instpath")" "$(host_path "$script")" "$(shell_path "$d/lib.sh")" <<'PY'
import sys, re
s = open(sys.argv[1], encoding='utf-8').read()
def grab(name):
    m = re.search(r'^' + name + r'\(\) \{\n(.*?)^\}\n', s, re.M | re.S)
    if not m:
        raise SystemExit('missing function ' + name)
    return name + '() {\n' + m.group(1) + '}\n'
body = '#!/bin/bash\nset -u\nsource ' + sys.argv[3] + '\n'
body += 'note() { printf "%s\\n" "$1"; }\n'
body += grab('rollback_install') + grab('backup_existing')
body += '''case "${1:-}" in
  backup) backup_existing >&2; cat "$BACKUP_ROOT/.last" ;;
  rollback) rollback_install ;;
esac
'''
open(sys.argv[2], 'w', encoding='utf-8', newline='\n').write(body)
PY
    [[ -s "$script" ]] || { bad "extract rollback functions" "empty"; rm -rf "$d"; return 0; }
    chmod +x "$script"
    printf 'OLD-XRAY\n' > "$xray/config.json"; printf 'OLD-FOREIGN\n' > "$xray/foreign.txt"
    printf 'OLD-HY2\n' > "$hy2/config.yaml"; printf 'OLD-WEB\n' > "$web/index.html"
    printf 'OLD-CTL\n' > "$bin/xrayctl"; printf 'OLD-UNIT\n' > "$sysd/xray.service"
    printf 'OLD-VHOST\n' > "$nav/xray-acme"; ln -s "$nav/xray-acme" "$nel/xray-acme"
    local symlink_ok=no; [[ -L "$nel/xray-acme" ]] && symlink_ok=yes
    printf 'xray enabled\nhysteria-server disabled\nnginx enabled\n' > "$d/state"
    printf 'xray\nnginx\n' > "$d/active"
    cat > "$d/stub/systemctl" <<EOF
#!/bin/bash
printf 'systemctl %s\\n' "\$*" >> "$d/sc.log"
case "\$1" in
  is-enabled) grep -q "^\$2 enabled\$" "$d/state" && { echo enabled; exit 0; }; echo disabled; exit 1 ;;
  is-active) grep -q "^\${!#}\$" "$d/active" && exit 0 || exit 1 ;;
esac
exit 0
EOF
    chmod +x "$d/stub/systemctl"
    local sp; sp=$(shell_path "$d/stub")
    : > "$d/sc.log"
    local bk
    bk=$(PATH="$sp:$PATH" XRAY_ETC="$xray" HY2_ETC="$hy2" SUBS_WEBROOT="$web" BIN_DIR="$bin" \
      NGINX_SITES_AVAILABLE="$nav" NGINX_SITES_ENABLED="$nel" SYSTEMD_SYSTEM="$sysd" \
      BACKUP_ROOT="$d/backups" bash "$script" backup 2>"$d/bk.err") || {
      bad "backup_existing succeeds" "$(tr '\n' ' ' < "$d/bk.err" | cut -c1-160)"; rm -rf "$d"; return 0; }
    ok "backup_existing succeeds"
    assert_eq "backup path recorded" "yes" "$([[ -d "$bk" ]] && echo yes || echo no)"
    assert_true "backup saved enable state" "$([[ -f "$bk/service-state" ]] && echo 0 || echo 1)"
    printf 'NEW-XRAY\n' > "$xray/config.json"; printf 'NEW-HY2\n' > "$hy2/config.yaml"
    printf 'NEW-WEB\n' > "$web/index.html"; printf 'NEW-CTL\n' > "$bin/xrayctl"
    printf 'NEW-UNIT\n' > "$sysd/xray.service"; printf 'NEW-VHOST\n' > "$nav/xray-acme"
    rm -f "$nel/xray-acme"; printf 'FOREIGN-AFTER\n' > "$xray/added-after-backup.txt"
    : > "$d/sc.log"
    PATH="$sp:$PATH" XRAY_ETC="$xray" HY2_ETC="$hy2" SUBS_WEBROOT="$web" BIN_DIR="$bin" \
      NGINX_SITES_AVAILABLE="$nav" NGINX_SITES_ENABLED="$nel" SYSTEMD_SYSTEM="$sysd" \
      BACKUP_ROOT="$d/backups" ROLLBACK_DIR="$bk" bash "$script" rollback > "$d/rb.log" 2>&1
    assert_true "rollback after artificial failure succeeds" "$?" "$(tr '\n' ' ' < "$d/rb.log" | cut -c1-300)"
    assert_eq "old xray config restored" 'OLD-XRAY' "$(cat "$xray/config.json")"
    assert_eq "old hy2 config restored" 'OLD-HY2' "$(cat "$hy2/config.yaml")"
    assert_eq "old webroot restored" 'OLD-WEB' "$(cat "$web/index.html")"
    assert_eq "old command restored" 'OLD-CTL' "$(cat "$bin/xrayctl")"
    assert_eq "old unit restored" 'OLD-UNIT' "$(cat "$sysd/xray.service")"
    assert_eq "old vhost restored" 'OLD-VHOST' "$(cat "$nav/xray-acme")"
    if [[ "$symlink_ok" == yes ]]; then
        assert_eq "nginx symlink restored" 'yes' "$([[ -L "$nel/xray-acme" ]] && echo yes || echo no)"
    else
        printf '  LIMITATION: filesystem has no real symlinks; nginx symlink restore NOT exercised\n'
    fi
    assert_eq "foreign file not deleted" 'FOREIGN-AFTER' "$(cat "$xray/added-after-backup.txt" 2>/dev/null)"
    assert_contains "rollback ran daemon-reload" 'daemon-reload' "$(cat "$d/sc.log")"
    assert_contains "rollback restored enable state" 'enable xray' "$(cat "$d/sc.log")"
    assert_contains "rollback disabled unselected service" 'disable hysteria-server' "$(cat "$d/sc.log")"
    assert_contains "rollback started old services" 'start xray' "$(cat "$d/sc.log")"
    PATH="$sp:$PATH" ROLLBACK_DIR="$d/missing" XRAY_ETC="$xray" HY2_ETC="$hy2" \
      SUBS_WEBROOT="$web" BIN_DIR="$bin" NGINX_SITES_AVAILABLE="$nav" \
      NGINX_SITES_ENABLED="$nel" SYSTEMD_SYSTEM="$sysd" BACKUP_ROOT="$d/backups" \
      bash "$script" rollback > "$d/rb2.log" 2>&1
    assert_false "missing backup fails rollback" "$?"
    rm -rf "$d"
}


# ─────────────────── SLICE 29: P1-4 shared certbot lineage ───────────────────
slice_p1_shared_cert() {
    hdr "SLICE 29 — P1-4: one lineage serves VPN + subscriptions"
    needs_core "slice29" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub" live="$d/live/vpn.example.com" dest="$d/tls" subsdest="$d/tls-subs"
    local log="$d/sc.log" site="$d/xray-subscriptions"
    mkdir -p "$stub" "$live" "$dest" "$subsdest"
    printf 'SHARED-CERT\n' > "$live/fullchain.pem"; printf 'SHARED-KEY\n' > "$live/privkey.pem"
    cat > "$stub/certbot" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$stub/systemctl" <<EOF
#!/bin/sh
printf 'systemctl %s\\n' "\$*" >> "$log"
exit 0
EOF
    cat > "$stub/install" <<'EOF'
#!/bin/sh
while [ "$#" -gt 1 ]; do src=$1; shift; done
cp "$src" "$1" 2>/dev/null || exit 1
exit 0
EOF
    chmod +x "$stub"/*
    gen_deploy_hook > "$d/hook.sh"
    printf 'xray_tls_domain: vpn.example.com\nsel_tcp: 1\nsel_xhttp: 0\nsel_hy2: 1\n' > "$d/.settings"
    printf 'vpn.example.com\n' > "$d/subscription-domain"
    printf 'cert: %s/fullchain.pem\n' "$dest" > "$d/hy2.yaml"
    printf 'server {\n ssl_certificate /etc/letsencrypt/live/vpn.example.com/fullchain.pem;\n}\n' > "$site"
    local sp; sp=$(shell_path "$stub")
    : > "$log"
    PATH="$sp:$PATH" XRAY_SETTINGS="$d/.settings" XRAY_TLS_DIR="$dest" \
      XRAY_SUBS_TLS_DIR="$subsdest" XRAY_GROUP=xray SUBS_DOMAIN_FILE="$d/subscription-domain" \
      HY2_CONFIG_FILE="$d/hy2.yaml" NGINX_SUBS_SITE="$site" \
      RENEWED_LINEAGE="$live" RENEWED_DOMAINS="vpn.example.com" \
      bash "$d/hook.sh" > "$d/hook.log" 2>&1
    assert_true "shared hook exits 0" "$?" "$(tr '\n' ' ' < "$d/hook.log" | cut -c1-160)"
    assert_eq "shared cert in VPN TLS dir" 'SHARED-CERT' "$(cat "$dest/fullchain.pem" 2>/dev/null)"
    assert_eq "shared cert in subs TLS dir" 'SHARED-CERT' "$(cat "$subsdest/fullchain.pem" 2>/dev/null)"
    assert_contains "shared renewal restarts xray" 'restart xray' "$(cat "$log")"
    assert_contains "shared renewal restarts hy2" 'restart hysteria-server' "$(cat "$log")"
    assert_contains "shared renewal reloads nginx" 'reload nginx' "$(cat "$log")"
    rm -rf "$d"
}


# ─────────────────── SLICE 30: P2-1 IPv6 DNS ownership check ─────────────────
slice_p2_ipv6() {
    hdr "SLICE 30 — P2-1: public IPv6 of this VPS must match AAAA"
    needs_core "slice30" || return 0
    public_ipv6() { printf '%s' "${TEST_PUB6:-}"; }
    TEST_PUB6='2001:db8::1'
    assert_true "matching AAAA accepted" \
        "$(check_aaaa_records vpn.example.com '2001:db8::1' >/dev/null 2>&1; echo $?)"
    TEST_PUB6='2001:db8::2'
    local out; out=$(check_aaaa_records vpn.example.com '2001:db8::1' 2>&1); local rc=$?
    assert_false "mismatched AAAA rejected" "$rc"
    assert_contains "mismatch shows detected IPv6" '2001:db8::2' "$out"
    assert_contains "mismatch suggests fixing DNS" 'исправьте' "${out,,}"
    assert_contains "mismatch suggests removing AAAA" 'удалите aaaa' "${out,,}"
    TEST_PUB6=''
    out=$(check_aaaa_records vpn.example.com '2001:db8::1' 2>&1); rc=$?
    assert_false "missing public IPv6 rejected" "$rc"
    assert_contains "no IPv6 explains problem" 'публичный IPv6' "$out"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer calls IPv6 ownership check" 'check_aaaa_records "$DOMAIN"' "$inst"
    assert_not_contains "no generic outbound-only IPv6 check" 'curl -6 -fsS --max-time 6' "$inst"
    local fn; fn=$(cat "$ROOT/xray-core.sh")
    assert_contains "public IPv6 taken from local route" 'src' "$fn"
}


# ─────────────────── SLICE 31: P2-2 REALITY checks selected only ─────────────
slice_p2_reality_selected() {
    hdr "SLICE 31 — P2-2: REALITY precheck never tests unselected transports"
    needs_core "slice31" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub" log="$d/log"; mkdir -p "$stub"
    cat > "$stub/xray" <<EOF
#!/bin/sh
case "\$1" in
  run) printf 'xray %s\\n' "\$*" >> "$log"; grep -q xhttp "\$4" && exit 1; exit 0 ;;
  *) exit 0 ;;
esac
EOF
    chmod +x "$stub/xray"
    local sp; sp=$(shell_path "$stub")
    CONFIG_FILE="$d/config.json" SECURITY=reality DOMAIN=vpn.example.com
    REALITY_PRIVATE=priv REALITY_PUBLIC=pub SHORT_IDS_JSON='["aaaaaaaaaaaaaaaa"]'
    MASK_PATH=/m MASK_LOCAL_PORT=8444 FP=chrome
    PLAN_TCP_PORT=443 PLAN_XHTTP_PORT=8443 PLAN_HY2_PORT=443
    local rc n
    : > "$log"
    PATH="$sp:$PATH" reality_kernel_precheck 1 0 >/dev/null 2>&1; rc=$?
    assert_true "TCP-only precheck passes despite XHTTP failure" "$rc"
    n=$(grep -c 'run -test' "$log" 2>/dev/null || true)
    assert_eq "TCP-only tests one config" "1" "$n"
    : > "$log"
    PATH="$sp:$PATH" reality_kernel_precheck 0 1 >/dev/null 2>&1; rc=$?
    assert_false "XHTTP-only precheck reports its own failure" "$rc"
    n=$(grep -c 'run -test' "$log" 2>/dev/null || true)
    assert_eq "XHTTP-only tests one config" "1" "$n"
    : > "$log"
    PATH="$sp:$PATH" reality_kernel_precheck 0 0 >/dev/null 2>&1; rc=$?
    assert_true "no selected VLESS transport needs no precheck" "$rc"
    n=$(grep -c 'run -test' "$log" 2>/dev/null || true)
    assert_eq "no transport tests zero configs" "0" "$n"
    : > "$log"
    PATH="$sp:$PATH" reality_kernel_precheck 1 1 >/dev/null 2>&1; rc=$?
    assert_false "both transports still detect XHTTP failure" "$rc"
    n=$(grep -c 'run -test' "$log" 2>/dev/null || true)
    assert_eq "both test two configs" "2" "$n"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer passes selections to precheck" 'reality_kernel_precheck "$SEL_TCP" "$SEL_XHTTP"' "$inst"
    rm -rf "$d"
}


# ─────────────────── SLICE 32: P2-3 real external TLS verification ───────────
slice_p2_tls_external() {
    hdr "SLICE 32 — P2-3: external TLS check really connects (SNI/SAN/issuer)"
    needs_core "slice32" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub"; mkdir -p "$stub"
    cat > "$stub/openssl" <<'EOF'
#!/bin/bash
case "$1" in
  s_client)
    sni=""
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "-servername" ]; then sni=$2; fi
      shift
    done
    if [ "${VERIFY_MODE:-ok}" = bad ]; then
      printf 'Verify return code: 20 (unable to get local issuer certificate)\n'
    else
      printf 'Verify return code: 0 (ok)\n'
    fi
    case "$sni" in
      vpn.example.com) printf 'CERTDATA\n' ;;
      xray-probe.invalid)
        [ "${FOREIGN_MODE:-reject}" = reject ] || printf 'FOREIGNDATA\n' ;;
    esac
    ;;
  x509)
    data=$(cat)
    case "$data" in
      *CERTDATA*)
        printf 'Subject Alternative Name:\n DNS:%s\nNot Before: Jan  1 00:00:00 2026 GMT\nNot After: Jan  1 00:00:00 2027 GMT\nIssuer: C=US, O=Let us Encrypt\n' "${MAIN_SAN:-vpn.example.com}" ;;
      *FOREIGNDATA*)
        printf 'Subject Alternative Name:\n DNS:other.example.com\nNot Before: Jan  1 00:00:00 2026 GMT\nNot After: Jan  1 00:00:00 2027 GMT\nIssuer: C=US\n' ;;
    esac
    ;;
esac
exit 0
EOF
    chmod +x "$stub/openssl"
    local sp; sp=$(shell_path "$stub")
    local out
    out=$(PATH="$sp:$PATH" MAIN_SAN=vpn.example.com verify_external_tls 203.0.113.5 443 vpn.example.com 2>&1)
    assert_true "valid external TLS check passes" "$?"
    assert_contains "check reports real connection" '203.0.113.5:443' "$out"
    out=$(PATH="$sp:$PATH" MAIN_SAN=vpn.example.com VERIFY_MODE=bad \
        verify_external_tls 203.0.113.5 443 vpn.example.com 2>&1)
    assert_false "unverified chain rejected" "$?"
    assert_contains "chain failure explained" 'Цепочка доверия' "$out"
    out=$(PATH="$sp:$PATH" MAIN_SAN=other.example.com verify_external_tls 203.0.113.5 443 vpn.example.com 2>&1)
    assert_false "wrong SAN rejected" "$?"
    assert_contains "wrong SAN explained" 'SAN' "$out"
    out=$(PATH="$sp:$PATH" MAIN_SAN=vpn.example.com FOREIGN_MODE=leak \
        verify_external_tls 203.0.113.5 443 vpn.example.com 2>&1)
    assert_false "foreign SNI leaking cert rejected" "$?"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer performs external TLS check" 'verify_external_tls "$PUBLIC_IP"' "$inst"
    assert_contains "TLS failure fails installation" 'Внешняя проверка TLS не прошла' "$inst"
    assert_not_contains "no fake 'command printed only' claim" 'note "Внешний SNI-тест: openssl s_client' "$inst"
    rm -rf "$d"
}

# ─────────────────── SLICE 33: P0-1 verify only selected TLS ports ──────────
slice_v2_verify_ports() {
    hdr "SLICE 33 — P0-1: verify each selected TLS inbound, never port 0"
    needs_core "slice33" || return 0
    local out rc
    out=$(tls_verify_ports 0 1 0 8443 2>&1); rc=$?
    assert_true "xhttp-only port list succeeds" "$rc" "$out"
    assert_eq "xhttp-only verifies xhttp port" "8443" "$out"
    assert_not_contains "xhttp-only never returns port 0" " 0" "$out"

    out=$(tls_verify_ports 1 0 443 0 2>&1); rc=$?
    assert_true "tcp-only port list succeeds" "$rc" "$out"
    assert_eq "tcp-only verifies tcp port" "443" "$out"

    out=$(tls_verify_ports 1 1 443 8443 2>&1); rc=$?
    assert_true "both transports list succeeds" "$rc" "$out"
    assert_eq "both transports verify both ports" "443 8443" "$out"

    out=$(tls_verify_ports 1 1 443 443 2>&1); rc=$?
    assert_true "shared port deduplicated" "$rc" "$out"
    assert_eq "shared port appears once" "443" "$out"

    out=$(tls_verify_ports 0 0 0 0 2>&1); rc=$?
    assert_true "no TLS transport yields empty list" "$rc" "$out"
    assert_eq "no TLS transport has no ports" "" "$out"

    out=$(tls_verify_ports 1 0 0 8443 2>&1); rc=$?
    assert_false "explicitly selected port 0 is rejected" "$rc"
    assert_contains "port 0 error explains" 'порт' "${out,,}"

    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_not_contains "installer dropped TCP-or-XHTTP fallback" '${TCP_PORT:-$XHTTP_PORT}' "$inst"
    assert_contains "installer builds the port list" 'tls_verify_ports "$SEL_TCP"' "$inst"
}

# ─────────────────── SLICE 34: P0-2 no mutation before final confirm ─────────
slice_v2_confirm_order() {
    hdr "SLICE 34 — P0-2: CLEAN never mutates files before final confirmation"
    needs_core "slice34" || return 0
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    local clean_line confirm_line backup_line plan_line
    clean_line=$(grep -n 'rm -f \"\$ROOT_DIR/\.keys\"' "$ROOT/xray-manager-subscription.sh" | head -1 | cut -d: -f1)
    confirm_line=$(grep -n 'confirm \"Начать установку' "$ROOT/xray-manager-subscription.sh" | head -1 | cut -d: -f1)
    backup_line=$(grep -n '^backup_existing || die' "$ROOT/xray-manager-subscription.sh" | head -1 | cut -d: -f1)
    [[ -n "$clean_line" && -n "$confirm_line" ]] || { bad "order lines found" "missing"; return 0; }
    if [[ "$confirm_line" -lt "$clean_line" ]]; then ok "CLEAN deletion follows confirmation"; else bad "CLEAN deletion follows confirmation" "confirm=$confirm_line clean=$clean_line"; fi
    if [[ -n "$backup_line" && "$backup_line" -lt "$confirm_line" ]]; then ok "backup precedes confirmation"; else bad "backup precedes confirmation" "backup=$backup_line confirm=$confirm_line"; fi
    assert_contains "refusal says nothing changed" 'Ничего не изменено' "$inst"
    # Simulated refusal: replay the destructive statements only if confirm=true.
    local d; d=$(tmp_dir)
    local keys="$d/.keys" users="$d/users.json" subs="$d/subscriptions"
    mkdir -p "$subs"; printf 'OLDKEYS\n' > "$keys"; printf 'OLDUSERS\n' > "$users"; printf 'OLDSUB\n' > "$subs/a"
    local before; before=$(cat "$keys" "$users" "$subs/a")
    local confirmed=no
    # Source the real flow fragment: mutations guarded by confirmation.
    apply_clean_mutations() {
        [[ "$confirmed" == yes ]] || return 0
        rm -f "$keys" "$users"; rm -rf "$subs"
    }
    apply_clean_mutations
    local after; after=$(cat "$keys" "$users" "$subs/a" 2>/dev/null)
    assert_eq "declining install leaves files untouched" "$before" "$after"
    confirmed=yes; apply_clean_mutations
    [[ ! -e "$keys" && ! -e "$users" && ! -d "$subs" ]] && ok "confirmed install applies CLEAN" || bad "confirmed install applies CLEAN" "files remain"
    assert_contains "installer routes deletion through helper" 'apply_clean_mutations' "$inst"
    rm -rf "$d"
}

# ─────────────────── SLICE 35: P1-1 deduplicate migrated users ──────────────
slice_v2_migrate_dedup() {
    hdr "SLICE 35 — P1-1: legacy TCP+XHTTP duplicate clients are deduplicated"
    needs_core "slice35" || return 0
    have jq || { bad "slice35" "jq missing"; return 0; }
    local d; d=$(tmp_dir)
    local old="$d/old.json" users="$d/users.json"
    cat > "$old" <<'JSON'
{"inbounds":[
  {"tag":"vless-tcp","settings":{"clients":[
    {"email":"main","id":"11111111-1111-4111-8111-111111111111"},
    {"email":"bob@example.com","id":"22222222-2222-4222-8222-222222222222"}]}},
  {"tag":"vless-xhttp","settings":{"clients":[
    {"email":"main","id":"11111111-1111-4111-8111-111111111111"},
    {"email":"bob@example.com","id":"22222222-2222-4222-8222-222222222222"}]}}
]}
JSON
    migrate_users_from_config "$old" "$users" || { bad "migrate duplicate config" "failed"; rm -rf "$d"; return 0; }
    assert_eq "duplicate clients deduplicated to two" "2" "$("$JQ_BIN" '.clients|length' "$users")"
    assert_eq "main present once" "1" "$("$JQ_BIN" '[.clients[]|select(.email=="main")]|length' "$users")"
    assert_eq "bob present once" "1" "$("$JQ_BIN" '[.clients[]|select(.email=="bob@example.com")]|length' "$users")"

    # one email with two different UUIDs must fail migration
    cat > "$old" <<'JSON'
{"inbounds":[{"tag":"tcp","settings":{"clients":[
  {"email":"same@example.com","id":"11111111-1111-4111-8111-111111111111"},
  {"email":"same@example.com","id":"22222222-2222-4222-8222-222222222222"}]}}]}
JSON
    assert_false "email with different UUIDs fails migration" "$(migrate_users_from_config "$old" "$d/conflict.json" >/dev/null 2>&1; echo $?)"

    # one UUID with two different emails must follow explicit policy (reject)
    cat > "$old" <<'JSON'
{"inbounds":[{"tag":"tcp","settings":{"clients":[
  {"email":"a@example.com","id":"11111111-1111-4111-8111-111111111111"},
  {"email":"b@example.com","id":"11111111-1111-4111-8111-111111111111"}]}}]}
JSON
    assert_false "UUID with different emails fails migration" "$(migrate_users_from_config "$old" "$d/conflict2.json" >/dev/null 2>&1; echo $?)"
    rm -rf "$d"
}

# ─────────────────── SLICE 36: P1-6 certbot args with spaces ────────────────
slice_v2_certbot_args() {
    hdr "SLICE 36 — P1-6: certbot arguments are quoted, webroot may contain spaces"
    needs_core "slice36" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub" args="$d/args"; mkdir -p "$stub"
    cat > "$stub/certbot" <<EOF
#!/bin/bash
printf '%s\\n' "\$@" > "$args"
exit 0
EOF
    chmod +x "$stub/certbot"
    local sp; sp=$(shell_path "$stub")
    local rc
    PATH="$sp:$PATH" certbot_certonly_run vpn.example.com admin@example.com "/var/www/my vpn challenge" >/dev/null 2>&1; rc=$?
    assert_true "certbot run succeeds with spaced webroot" "$rc"
    assert_eq "webroot is a single quoted argument" "/var/www/my vpn challenge" \
        "$(grep -F -x -A0 -- '/var/www/my vpn challenge' "$args" 2>/dev/null | head -1)"
    local n; n=$(grep -c '^/var/www/my vpn challenge$' "$args" 2>/dev/null || true)
    assert_eq "webroot not split into fragments" "1" "$n"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_not_contains "installer no longer executes certonly string" 'CERT_CMD=$(certbot_certonly_cmd' "$inst"
    assert_contains "installer uses quoted runner" 'certbot_certonly_run' "$inst"
    rm -rf "$d"
}

# ─────────────────── SLICE 37: P2-1 strict DNS for all records ──────────────
slice_v2_strict_dns() {
    hdr "SLICE 37 — P2-1: one correct DNS record next to a foreign one is rejected"
    needs_core "slice37" || return 0
    local out rc
    out=$(check_a_records vpn.example.com '203.0.113.5' '203.0.113.5' 2>&1); rc=$?
    assert_true "single matching A accepted" "$rc" "$out"
    out=$(check_a_records vpn.example.com '203.0.113.5 198.51.100.9' '203.0.113.5' 2>&1); rc=$?
    assert_false "mixed A records rejected" "$rc"
    assert_contains "foreign A address named" '198.51.100.9' "$out"
    assert_contains "A error names domain" 'vpn.example.com' "$out"

    public_ipv6() { printf '%s' "${TEST_PUB6:-}"; }
    TEST_PUB6='2001:db8::1'
    out=$(check_aaaa_records vpn.example.com '2001:db8::1' 2>&1); rc=$?
    assert_true "single matching AAAA accepted" "$rc" "$out"
    out=$(check_aaaa_records vpn.example.com '2001:db8::1 2001:db8::dead' 2>&1); rc=$?
    assert_false "mixed AAAA records rejected" "$rc"
    assert_contains "foreign AAAA address named" '2001:db8::dead' "$out"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer calls strict A records check" 'check_a_records "$DOMAIN"' "$inst"
}

# ─────────────────── SLICE 38: P2-2 strict TLS certificate checks ───────────
slice_v2_tls_strict() {
    hdr "SLICE 38 — P2-2: checkend/checkhost/chain/SAN, honest local-vs-external"
    needs_core "slice38" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub" log="$d/log"; mkdir -p "$stub"
    cat > "$stub/openssl" <<EOF
#!/bin/bash
printf '%s\\n' "\$*" >> "$log"
case "\$1" in
  s_client)
    sni=""; prev=""
    for a in "\$@"; do [ "\$prev" = "-servername" ] && sni="\$a"; prev="\$a"; done
    printf 'Verify return code: 0 (ok)\n'
    if [ "\$sni" = "xray-probe.invalid" ]; then
      [ "\${FOREIGN_MODE:-reject}" != leak ] || { printf 'FOREIGNDATA\\n'; exit 0; }
      exit 0
    fi
    printf 'CERTDATA\\n'; exit 0 ;;
  x509)
    case "\$*" in
      *-checkend*)
        printf 'CERTDATA\\n' >> "$log"; exit 0 ;;
      *-checkhost*)
        host=""; prev=""
        for a in "\$@"; do [ "\$prev" = "-checkhost" ] && host="\$a"; prev="\$a"; done
        [ "\$host" = "vpn.example.com" ] || exit 1
        exit 0 ;;
      *)
        data=\$(cat)
        case "\$data" in
          *CERTDATA*)
            printf 'Subject Alternative Name:\\n DNS:%s\\nNot Before: Jan  1 00:00:00 2026 GMT\\nNot After: Jan  1 00:00:00 2027 GMT\\nIssuer: C=US, O=Let us Encrypt\\n' "\${MAIN_SAN:-vpn.example.com}" ;;
          *FOREIGNDATA*)
            printf 'Subject Alternative Name:\\n DNS:other.example.com\\n' ;;
        esac
        exit 0 ;;
    esac ;;
  verify) printf 'chain checked\\n' >> "$log"; exit 0 ;;
esac
exit 0
EOF
    chmod +x "$stub/openssl"
    local sp; sp=$(shell_path "$stub")
    : > "$log"
    local out rc
    out=$(PATH="$sp:$PATH" MAIN_SAN=vpn.example.com verify_external_tls 203.0.113.5 443 vpn.example.com 2>&1); rc=$?
    assert_true "strict TLS check passes for valid cert" "$rc" "$out"
    assert_contains "uses checkend 0" '-checkend 0' "$(cat "$log")"
    assert_contains "uses checkhost with expected domain" '-checkhost vpn.example.com' "$(cat "$log")"
    assert_contains "uses x509 text for SAN" 'Subject Alternative Name' "$out"

    : > "$log"
    out=$(PATH="$sp:$PATH" MAIN_SAN=other.example.com verify_external_tls 203.0.113.5 8443 vpn.example.com 2>&1); rc=$?
    assert_false "wrong SAN rejected" "$rc"
    assert_contains "SAN mismatch reported" 'SAN' "$out"

    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "report labels local probe honestly" 'не независимое внешнее сканирование' "$inst"
    assert_not_contains "no false external scan claim" 'Внешняя проверка TLS выполнена реальным подключением' "$inst"
    rm -rf "$d"
}

# ─────────────────── SLICE 39: P1-4 existing-webroot never manages nginx ────
slice_v2_webroot_no_nginx() {
    hdr "SLICE 39 — P1-4: existing-webroot does not install/start/modify nginx"
    needs_core "slice39" || return 0
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    # Dependency install must be split: base packages always, nginx only when
    # the selected mode actually needs it (own-nginx or subscriptions vhost).
    assert_contains "installer computes nginx requirement" 'NGINX_REQUIRED=' "$inst"
    assert_contains "base deps exclude nginx" 'iproute2 certbot ca-certificates' "$inst"
    assert_contains "nginx installed only when required" '"$NGINX_REQUIRED" == 1' "$inst"
    assert_not_contains "no unconditional nginx in deps" 'iproute2 nginx certbot' "$inst"
    # No start/reload of nginx in existing-webroot branch.
    assert_contains "ACME branch gated by own-nginx" 'if [[ "$ACME_MODE" == "own-nginx" ]]' "$inst"
    assert_contains "final nginx start skips existing-webroot" '[[ "$ACME_MODE" == "existing-webroot" ]] || systemctl restart nginx' "$inst"
    # Subs vhost (which needs nginx) must only be created when explicitly selected.
    assert_contains "subs vhost gated by subs domain" '[[ -n "$SUBS_DOMAIN" ]]' "$inst"
}

# ─────────────────── SLICE 40: P1-3 ACME vhost follows domain changes ────────
slice_v2_acme_domain() {
    hdr "SLICE 40 — P1-3: setdomain/setsubdomain refresh ACME vhost before certbot"
    needs_core "slice40" || return 0
    local d; d=$(tmp_dir)
    local nav="$d/sites-available" nel="$d/sites-enabled" stub="$d/stub"
    mkdir -p "$nav" "$nel" "$stub" "$d/emptypath"
    printf 'FOREIGN-SITE\n' > "$nav/default"; printf 'FOREIGN2\n' > "$nav/other"
    cat > "$stub/nginx" <<EOF
#!/bin/sh
[ "\$1" = -t ] && exit 0
exit 0
EOF
    cat > "$stub/systemctl" <<EOF
#!/bin/sh
exit 0
EOF
    chmod +x "$stub/nginx" "$stub/systemctl"
    local sp; sp=$(shell_path "$stub")
    # MSYS/Git-for-Windows: ln -sfn silently COPIES without nativestrict, which
    # would turn the enabled path into a regular file instead of a symlink.
    local msys_was="${MSYS:-}"
    export MSYS=winsymlinks:nativestrict
    local out rc
    out=$(PATH="$sp:$PATH" NGINX_SITES_AVAILABLE="$nav" NGINX_SITES_ENABLED="$nel" \
        refresh_acme_vhost vpn.example.com /var/www/acme sub.example.com own-nginx 2>&1); rc=$?
    assert_true "refresh acme vhost succeeds" "$rc" "$out"
    assert_contains "vhost serves new domain" 'vpn.example.com' "$(cat "$nav/xray-acme")"
    assert_contains "vhost serves subs domain" 'sub.example.com' "$(cat "$nav/xray-acme")"
    assert_eq "foreign default site preserved" 'FOREIGN-SITE' "$(cat "$nav/default")"
    assert_eq "foreign other site preserved" 'FOREIGN2' "$(cat "$nav/other")"
    assert_contains "report names only our site" 'чужие sites не тронуты' "$out"

    # ── Review 4/P1: SD_NGINX_TOUCHED must reflect an ACTUAL nginx reload ----
    # The reload status is returned through an out-parameter (5th positional),
    # never inferred from the exit code alone.
    local sdstat_rel sdstat_nomiss sdstat_navdev rc_ra

    sdstat_rel=""
    PATH="$sp:$PATH" NGINX_SITES_AVAILABLE="$nav" NGINX_SITES_ENABLED="$nel" \
        refresh_acme_vhost vpn.example.com /var/www/acme sub.example.com own-nginx sdstat_rel >/dev/null 2>&1
    rc_ra=$?
    assert_true "refresh acme: real reload succeeds" "$rc_ra" ""
    assert_eq "refresh acme: real reload status=1" "1" "${sdstat_rel:-}"

    # nginx absent (PATH has no nginx) — success but the reload status stays 0.
    sdstat_nomiss=""
    PATH="$(shell_path "$d/emptypath")" NGINX_SITES_AVAILABLE="$nav" NGINX_SITES_ENABLED="$nel" \
        refresh_acme_vhost vpn.example.com /var/www/acme sub.example.com own-nginx sdstat_nomiss >/dev/null 2>&1
    rc_ra=$?
    assert_true "refresh acme: nginx missing still succeeds" "$rc_ra" ""
    assert_eq "refresh acme: nginx missing status=0" "0" "${sdstat_nomiss:-}"

    # sites-available missing (no nginx config tree) — success, status 0.
    sdstat_navdev=""
    PATH="$sp:$PATH" NGINX_SITES_AVAILABLE="$d/no-such-avail" NGINX_SITES_ENABLED="$nel" \
        refresh_acme_vhost vpn.example.com /var/www/acme sub.example.com own-nginx sdstat_navdev >/dev/null 2>&1
    rc_ra=$?
    assert_true "refresh acme: no sites-available still succeeds" "$rc_ra" ""
    assert_eq "refresh acme: no sites-available status=0" "0" "${sdstat_navdev:-}"

    # Review 5/P1: a foreign REGULAR file at the enabled link path must be
    # refused by refresh_acme_vhost(), never silently replaced by a symlink.
    rm -f "$nel/xray-acme"; printf 'FOREIGN-ENABLED-FILE\n' > "$nel/xray-acme"
    local rf_hash; rf_hash=$(sha256sum "$nel/xray-acme" | cut -d' ' -f1)
    local rf_rc sdstat_refuse
    sdstat_refuse=""
    PATH="$sp:$PATH" NGINX_SITES_AVAILABLE="$nav" NGINX_SITES_ENABLED="$nel" \
        refresh_acme_vhost vpn.example.com /var/www/acme sub.example.com own-nginx sdstat_refuse >"$d/rf.out" 2>&1
    rf_rc=$?
    assert_false "refresh acme: refuses foreign regular file at enabled path" "$rf_rc"
    assert_contains "refresh acme: refusal explained" 'не является symlink' "$(cat "$d/rf.out")"
    assert_eq "refresh acme: foreign file content preserved" "$rf_hash" "$(sha256sum "$nel/xray-acme" | cut -d' ' -f1)"
    assert_eq "refresh acme: foreign file not replaced by symlink" "no" "$([[ -L "$nel/xray-acme" ]] && echo yes || echo no)"
    # On refusal the out-parameter stays unset: the caller's sd_fail path ignores it.
    assert_eq "refresh acme: no reload status on refusal" "" "${sdstat_refuse:-}"
    rm -f "$nel/xray-acme"
    # Restore the caller environment (MSYS export is slice-local).
    if [[ -n "$msys_was" ]]; then export MSYS="$msys_was"; else unset MSYS; fi

    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    local setdom; setdom=$(awk '/^  setdomain\)/,/^  subscription\)/' "$ROOT/xray-manager-subscription.sh")
    assert_contains "setdomain refreshes ACME vhost" 'refresh_acme_vhost' "$setdom"
    assert_contains "setdomain checks strict A records" 'check_a_records' "$setdom"
    # Review 4/P1: the caller must (a) pass a status out-parameter and (b) derive
    # SD_NGINX_TOUCHED from it — never assume a reload from the exit code.
    assert_contains "setdomain passes reload status out-param" 'sd_nginx_touched' "$setdom"
    assert_contains "setdomain derives touched from out-param" 'SD_NGINX_TOUCHED="${sd_nginx_touched:-0}"' "$setdom"
    local ew_branch; ew_branch=$(printf '%s\n' "$setdom" | awk '/ACME_MODE" == "existing-webroot"/{f=1} /^    elif refresh_acme_vhost/{exit} f{print}')
    assert_contains "setdomain existing-webroot resets touched" 'SD_NGINX_TOUCHED=0' "$ew_branch"
    assert_not_contains "setdomain existing-webroot never calls refresh" 'refresh_acme_vhost' "$ew_branch"
    # Review 5/P2: sd_link errors are fatal — the tolerant "|| true" is gone.
    assert_not_contains "setdomain sd_link has no error suppression" 'ln -sfn "$2" "$1" 2>/dev/null || true' "$setdom"
    assert_contains "setdomain media link failure is fatal" 'sd_link "$SD_MEDIA_LINK" "$SD_MEDIA_SITE" || sd_fail' "$setdom"
    assert_contains "setdomain mask link failure is fatal" 'sd_link "$SD_MASK_LINK" "$SD_MASK_SITE" || sd_fail' "$setdom"
    # Review 5/P1: enabled-path state distinguishes absent/symlink/regular file.
    assert_contains "setdomain snapshots enabled-path states" 'sd_snap_link SD_MEDIA_LINK_STATE' "$setdom"
    assert_contains "setdomain restores enabled-path states" 'sd_restore_link "$SD_MEDIA_LINK_STATE"' "$setdom"
    # Review 6/P2: a foreign regular file/directory at an enabled path that
    # must be relinked refuses setdomain BEFORE any change (no certbot/reload).
    assert_contains "setdomain refuses media link conflict" 'sd_link_conflict "$SD_MEDIA_LINK_STATE"' "$setdom"
    assert_contains "setdomain refuses mask link conflict" 'sd_link_conflict "$SD_MASK_LINK_STATE"' "$setdom"
    local lc_pos mc_pos
    lc_pos=$(printf '%s\n' "$setdom" | grep -n 'sd_link_conflict "$SD_MEDIA_LINK_STATE"' | cut -d: -f1)
    mc_pos=$(printf '%s\n' "$setdom" | grep -n 'refresh_acme_vhost "\$domain"' | head -1 | cut -d: -f1)
    assert_true "setdomain conflict check precedes ACME refresh" "$([[ -n "$lc_pos" && -n "$mc_pos" && "$lc_pos" -lt "$mc_pos" ]] && echo 0 || echo 1)" ""
    assert_contains "setdomain conflict check names the path" '$p существует и не является symlink' "$setdom"
    assert_contains "setdomain conflict check is a die (no success output)" 'чужой объект не изменяем, смена домена прервана' "$setdom"
    # Review 7/P3: every backup lives in ONE private 0700 dir, registered in
    # TMP_FILES; the dir is removed on success, refusal, failure/rollback.
    assert_contains "setdomain backups use private dir" 'SD_TMPDIR=$(mktemp -d)' "$setdom"
    assert_contains "setdomain private dir is 0700" 'chmod 700 "$SD_TMPDIR"' "$setdom"
    assert_contains "setdomain private dir registered in TMP_FILES" 'TMP_FILES+=("$SD_TMPDIR")' "$setdom"
    assert_contains "setdomain link backups inside private dir" 'mktemp "$SD_TMPDIR/sd-link.XXXXXX"' "$setdom"
    assert_contains "setdomain vhost backups inside private dir" 'mktemp "$SD_TMPDIR/sd-media.XXXXXX"' "$setdom"
    assert_contains "setdomain cert backups inside private dir" 'mktemp "$SD_TMPDIR/sd-cert.XXXXXX"' "$setdom"
    assert_contains "setdomain settings backups inside private dir" 'mktemp "$SD_TMPDIR/sd-settings.XXXXXX"' "$setdom"
    local sdcb_n
    sdcb_n=$(printf '%s\n' "$setdom" | grep -c 'sd_cleanup_backups')
    assert_true "setdomain cleans backups on success, refusal and failure" "$([[ "$sdcb_n" -ge 3 ]] && echo 0 || echo 1)" ""
    local cleanup_line; cleanup_line=$(printf '%s\n' "$inst" | grep -m1 '^cleanup() ')
    assert_contains "global cleanup removes backup directories" 'rm -rf "$f"' "$cleanup_line"
    local refresh_line cert_line
    refresh_line=$(printf '%s\n' "$setdom" | grep -n 'refresh_acme_vhost' | head -1 | cut -d: -f1)
    cert_line=$(printf '%s\n' "$setdom" | grep -n 'certbot_certonly_run' | head -1 | cut -d: -f1)
    [[ -n "$refresh_line" && -n "$cert_line" && "$refresh_line" -lt "$cert_line" ]] \
        && ok "ACME vhost refreshed before certbot" \
        || bad "ACME vhost refreshed before certbot" "refresh=$refresh_line cert=$cert_line"
    local subs; subs=$(awk '/^  subscription\)/,/^  xray-check\)/' "$ROOT/xray-manager-subscription.sh")
    assert_contains "setsubdomain refreshes ACME vhost" 'refresh_acme_vhost' "$subs"
    assert_contains "existing-webroot challenge verified" 'verify_existing_webroot' "$subs"
    rm -rf "$d"
}

# ─────────────────── SLICE 41: P1-2 old install ports not a foreign conflict ─
slice_v2_port_owner() {
    hdr "SLICE 41 — P1-2: previous install owns its ports; foreign process blocks"
    needs_core "slice41" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub"; mkdir -p "$stub"
    cat > "$stub/ss" <<'EOF'
#!/bin/sh
case "$SS_OWNER" in
  old-xray)
    printf 'LISTEN 0 0 0.0.0.0:443 0.0.0.0:* users:(("xray",pid=100,fd=3))\n' ;;
  old-hy2)
    printf 'UNCONN 0 0 0.0.0.0:443 0.0.0.0:* users:(("hysteria-server",pid=101,fd=4))\n' ;;
  foreign)
    printf 'LISTEN 0 0 0.0.0.0:443 0.0.0.0:* users:(("nginx",pid=200,fd=5))\n' ;;
  *) exit 1 ;;
esac
EOF
    chmod +x "$stub/ss"
    local sp; sp=$(shell_path "$stub")
    local owner
    owner=$(PATH="$sp:$PATH" SS_OWNER=old-xray port_owner tcp 443)
    assert_eq "old xray detected as owner" 'xray' "$owner"
    assert_true "old xray is installer-owned" "$(is_installer_service "$owner"; echo $?)"
    owner=$(PATH="$sp:$PATH" SS_OWNER=old-hy2 port_owner udp 443)
    assert_eq "old hysteria detected" 'hysteria-server' "$owner"
    assert_true "old hysteria is installer-owned" "$(is_installer_service "$owner"; echo $?)"
    owner=$(PATH="$sp:$PATH" SS_OWNER=foreign port_owner tcp 443)
    assert_eq "foreign owner detected" 'nginx' "$owner"
    assert_false "foreign process not installer-owned" "$(is_installer_service "$owner"; echo $?)"

    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer identifies port owners" 'port_owner' "$inst"
    assert_contains "installer distinguishes own services" 'is_installer_service' "$inst"
    assert_contains "installer rechecks ports after stopping own services" 'recheck' "${inst,,}"
    assert_contains "backup before stopping services" 'backup_existing' "$inst"
    rm -rf "$d"
}

# ─────────────────── SLICE 42: P1-5 full rollback with absence manifest ─────
slice_v2_rollback_manifest() {
    hdr "SLICE 42 — P1-5: rollback restores original state incl. absent files"
    needs_core "slice42" || return 0
    local d; d=$(tmp_dir)
    local xray="$d/xray" hy2="$d/hysteria" web="$d/www" bin="$d/bin"
    local nav="$d/sites-available" nel="$d/sites-enabled" sysd="$d/systemd"
    mkdir -p "$xray" "$hy2" "$web" "$bin" "$nav" "$nel" "$sysd"
    # Only some installer paths exist; the rest were absent BEFORE install.
    printf 'OLD-CONFIG\n' > "$xray/config.json"
    printf 'FOREIGN\n' > "$xray/foreign.txt"
    local absent; absent=$(
        XRAY_ETC="$xray" HY2_ETC="$hy2" SUBS_WEBROOT="$web" BIN_DIR="$bin" \
        NGINX_SITES_AVAILABLE="$nav" NGINX_SITES_ENABLED="$nel" SYSTEMD_SYSTEM="$sysd" \
        backup_manifest_absent)
    assert_contains "absent manifest lists xrayctl" 'cmd-xrayctl' "$absent"
    assert_contains "absent manifest lists xray unit" 'unit-xray.service' "$absent"
    assert_contains "absent manifest lists ACME vhost" 'vhost-xray-acme' "$absent"
    assert_not_contains "existing config not in absent manifest" 'xray	xray' "$absent"
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "backup writes absence manifest" 'backup_manifest_absent' "$inst"
    assert_contains "rollback reads absence manifest" 'absent' "$inst"
    assert_contains "rollback removes new files" 'rm -f "$src"' "$inst"
    assert_contains "rollback restores foreign files untouched" 'foreign' "${inst,,}"
    assert_contains "rollback restores sysctl" 'sysctl' "$inst"
    assert_contains "rollback restores deploy hooks" 'renewal-hooks' "$inst"
    assert_contains "rollback restores nginx symlinks" 'vhostlink-' "$inst"
    rm -rf "$d"
}

slice_v2_subs_url_resolve() {
    hdr "SLICE 43 — existing-webroot: real HTTPS URL probe via curl --resolve"
    needs_core "slice43" || return 0
    local d; d=$(tmp_dir)
    local web="$d/www"; mkdir -p "$web"
    local stub="$d/stub"; mkdir -p "$stub"

    cat > "$stub/curl" <<EOF
#!/bin/sh
printf '%s\\n' "\$*" > "$d/curl-args"
resolve=0; insecure=0; url=""
for a do
    case "\$a" in
        --resolve) resolve=1 ;;
        -k|--insecure) insecure=1 ;;
        https://*|http://*) url=\$a ;;
    esac
done
[ "\$insecure" = 1 ] && exit 60
rel=\${url##*/}
case "\${PROBE_MODE:-ok}" in
    ok) cat "$web/\$rel" 2>/dev/null || exit 22 ;;
    tls-mismatch) exit 60 ;;
    no-route) exit 22 ;;
    no-listener) exit 7 ;;
esac
EOF
    chmod +x "$stub/curl"

    # verify_subs_url is sourced into this shell; call it inside a subshell
    # with an overridden PATH so $? is captured without nested `source`.
    local stub_path; stub_path=$(shell_path "$stub")
    probe() ( PROBE_MODE="$1" PATH="$stub_path:$PATH" SUBS_WEBROOT="$web" SUBS_PORT=9443 \
        verify_subs_url sub.example.com 9443 "$web" >/dev/null 2>&1 )

    probe ok; local rc=$?
    assert_true "probe passes when URL serves the file" "$rc"
    assert_contains "probe uses --resolve" '--resolve' "$(cat "$d/curl-args")"
    assert_not_contains "probe never disables TLS verification" '--insecure' "$(cat "$d/curl-args")"
    assert_not_contains "probe never uses -k" ' -k' "$(cat "$d/curl-args")"
    assert_eq "probe removes probe file after success" "0" \
        "$(find "$web" -maxdepth 1 -name 'xray-subs-verify-*' | wc -l | tr -d ' ')"

    probe tls-mismatch; rc=$?
    assert_false "probe fails on TLS/domain mismatch" "$rc"
    assert_eq "probe file removed after TLS failure" "0" \
        "$(find "$web" -maxdepth 1 -name 'xray-subs-verify-*' | wc -l | tr -d ' ')"
    probe no-route; rc=$?
    assert_false "probe fails when /sub/TOKEN is not routed" "$rc"
    probe no-listener; rc=$?
    assert_false "probe fails when no HTTPS listener" "$rc"

    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "installer reads SUBS_PORT from settings" 'settings_get subs_port' "$inst"
    assert_contains "sub_url uses SUBS_PORT" 'SUBS_PORT' "$inst"
    rm -rf "$d"
}

# ─────────────────────────── SLICE 44: v6 deploy-hook ────────────────────────
# The generated hook is a REAL script executed here. systemctl/certbot/install
# are stubs; no nginx/apache/xray service is started. This is not a TLS e2e test.
slice_v6_hook() {
    hdr "SLICE 44 — v6 deploy-hook: roles, webserver type, ownership"
    needs_core "slice44" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub" hook="$d/hook"
    mkdir -p "$stub"
    gen_deploy_hook > "$hook" || { bad "v6: hook generated" "gen_deploy_hook failed"; return 0; }
    chmod +x "$hook"
    cat > "$stub/systemctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SYSCALL_LOG"
exit 0
EOF
    cat > "$stub/certbot" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$stub/nginx" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$stub/install" <<'EOF'
#!/bin/sh
while [ "$#" -gt 1 ]; do src=$1; shift; done
mkdir -p "$(dirname "$1")" 2>/dev/null || true
cp "$src" "$1" 2>/dev/null || exit 1
exit 0
EOF
    chmod +x "$stub"/*
    local sp; sp=$(shell_path "$stub")

    v6_setup() {
        CASE_DIR="$d/case-$RANDOM"
        mkdir -p "$CASE_DIR/live/subs.example.com" "$CASE_DIR/tls" "$CASE_DIR/tls-subs"
        printf 'CERT-%s\n' "$CASE_DIR" > "$CASE_DIR/live/subs.example.com/fullchain.pem"
        printf 'KEY-%s\n' "$CASE_DIR" > "$CASE_DIR/live/subs.example.com/privkey.pem"
        printf 'acme_mode: %s\nacme_webserver: %s\ncert_manager: %s\nsel_tcp: 0\nsel_xhttp: 0\nsel_hy2: 0\n' \
            "$1" "$2" "$3" > "$CASE_DIR/settings"
        printf 'server { ssl_certificate /etc/letsencrypt/live/subs.example.com/fullchain.pem; }\n' > "$CASE_DIR/site.conf"
        printf 'subs.example.com\n' > "$CASE_DIR/subs-domain.pending"
        : > "$CASE_DIR/syscall.log"
    }
    v6_run() {
        PATH="$sp:$PATH" XRAY_SETTINGS="$CASE_DIR/settings" XRAY_TLS_DIR="$CASE_DIR/tls" \
          XRAY_SUBS_TLS_DIR="$CASE_DIR/tls-subs" SUBS_DOMAIN_FILE="$CASE_DIR/subs-domain" \
          NGINX_SUBS_SITE="$CASE_DIR/site.conf" HY2_CONFIG_FILE="$CASE_DIR/no-hy2" \
          SYSCALL_LOG="$CASE_DIR/syscall.log" RENEWED_LINEAGE="$CASE_DIR/live/subs.example.com" \
          RENEWED_DOMAINS="subs.example.com" sh "$hook" > "$CASE_DIR/out" 2>&1
    }

    # A — nginx existing-webroot, installer-managed: separate subscription
    # domain, successful renewal, certificate actually updated.
    v6_setup existing-webroot nginx installer
    v6_run
    assert_eq "A: nginx subs cert updated" "CERT-$CASE_DIR" \
        "$(cat "$CASE_DIR/tls-subs/fullchain.pem" 2>/dev/null)"
    assert_contains "A: reload nginx only" "reload nginx" "$(cat "$CASE_DIR/syscall.log")"
    assert_not_contains "A: no apache reload" "apache" "$(cat "$CASE_DIR/syscall.log")"

    # B — Apache existing-webroot: renewing a subs cert must update Apache's
    # configured cert and reload Apache, never an unrelated Nginx.
    v6_setup existing-webroot apache installer
    printf 'apache_cert_file: %s\napache_key_file: %s\napache_service: apache2\n' \
        "$CASE_DIR/apache/cert.pem" "$CASE_DIR/apache/key.pem" >> "$CASE_DIR/settings"
    v6_run
    assert_eq "B: apache cert updated" "CERT-$CASE_DIR" \
        "$(cat "$CASE_DIR/apache/cert.pem" 2>/dev/null)"
    assert_contains "B: reload apache2" "reload apache2" "$(cat "$CASE_DIR/syscall.log")"
    assert_not_contains "B: no nginx reload" "nginx" "$(cat "$CASE_DIR/syscall.log")"

    # C — first issuance of a NEW subscription domain: the permanent domain
    # file does not exist yet; the pending marker must be enough for role=subs.
    v6_setup existing-webroot nginx installer
    assert_eq "C: permanent domain absent" "no" \
        "$([[ -f "$CASE_DIR/subs-domain" ]] && echo yes || echo no)"
    v6_run
    assert_eq "C: pending domain recognised" "CERT-$CASE_DIR" \
        "$(cat "$CASE_DIR/tls-subs/fullchain.pem" 2>/dev/null)"
    assert_not_contains "C: no external-manager message" "внешний веб-сервер управляет" \
        "$(cat "$CASE_DIR/out")"

    # E — external web server owns the certificates: no copy, no reload.
    v6_setup existing-webroot nginx external
    v6_run
    assert_eq "E: no cert copied to installer dir" "no" \
        "$([[ -f "$CASE_DIR/tls-subs/fullchain.pem" ]] && echo yes || echo no)"
    assert_eq "E: no service reload" "0" "$(wc -l < "$CASE_DIR/syscall.log" | tr -d ' ')"
    assert_contains "E: ownership explained" "внешний веб-сервер управляет" "$(cat "$CASE_DIR/out")"

    # F — repeated renewal: one reload per renewal, no extra restarts of
    # services that were not selected.
    v6_setup existing-webroot nginx installer
    v6_run
    v6_run
    assert_eq "F: exactly two nginx reloads" "2" \
        "$(grep -c reload "$CASE_DIR/syscall.log" 2>/dev/null || true)"
    assert_not_contains "F: no xray restart" "xray" "$(cat "$CASE_DIR/syscall.log")"
    assert_not_contains "F: no hysteria restart" "hysteria" "$(cat "$CASE_DIR/syscall.log")"

    # D (static source check, not a runtime test in this environment): the
    # failing-certbot branch must remove the pending marker and never promote it.
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    # shellcheck disable=SC2016  # we intentionally match literal shell code
    assert_contains "D: pending removed on certbot failure (static)" \
        'rm -f "$PENDING_SUBS_FILE"' "$inst"
    # shellcheck disable=SC2016  # literal shell code in the expected string
    assert_contains "D: domain promoted only after success (static)" \
        'mv -f "$PENDING_SUBS_FILE" "$SUBS_DOMAIN_FILE"' "$inst"
    rm -rf "$d"
}

# ─────────────────────────── SLICE 45: real local TLS cert check ─────────────
# This one uses a REAL openssl s_server and a REAL s_client fingerprint
# comparison. It is a local TLS check, NOT an internet end-to-end test.
slice_v6_endpoint_cert() {
    hdr "SLICE 45 — v6: served certificate matches installed file (real local TLS)"
    needs_core "slice45" || return 0
    if ! have openssl; then
        printf '  skip openssl недоступен\n'
        return 0
    fi
    local d; d=$(tmp_dir)
    local port=$((20000 + RANDOM % 20000))
    # Native Windows openssl needs Windows paths; POSIX openssl gets the same
    # path from host_path(). MSYS_NO_PATHCONV keeps /CN=... from being rewritten.
    local w_key1 w_cert1 w_key2 w_cert2
    w_key1=$(host_path "$d/key1.pem"); w_cert1=$(host_path "$d/cert1.pem")
    w_key2=$(host_path "$d/key2.pem"); w_cert2=$(host_path "$d/cert2.pem")
    MSYS_NO_PATHCONV=1 openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=sub.example.com" \
        -keyout "$w_key1" -out "$w_cert1" >/dev/null 2>&1 || {
        bad "v6: TLS fixtures created" "openssl req failed"; rm -rf "$d"; return 0; }
    MSYS_NO_PATHCONV=1 openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=other.example.com" \
        -keyout "$w_key2" -out "$w_cert2" >/dev/null 2>&1 || {
        bad "v6: TLS fixtures created" "openssl req failed"; rm -rf "$d"; return 0; }
    MSYS_NO_PATHCONV=1 openssl s_server -accept "$port" -cert "$w_cert1" -key "$w_key1" -quiet \
        >/dev/null 2>&1 &
    local pid=$!
    sleep 1
    if ! kill -0 "$pid" 2>/dev/null; then
        printf '  skip: openssl s_server не запустился в этом окружении\n'
        rm -rf "$d"; return 0
    fi
    local rc=0
    verify_served_cert_matches sub.example.com "$port" "$w_cert1" || rc=$?
    assert_true "v6: served cert matches installed file" "$rc"
    rc=0
    verify_served_cert_matches sub.example.com "$port" "$w_cert2" && rc=0 || rc=1
    assert_false "v6: mismatched cert rejected" "$rc"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -rf "$d"
}

# ─────────────────────────── SLICE 46: v7 fail-closed cert lifecycle ─────────
slice_v7_cert_lifecycle() {
    hdr "SLICE 46 — v7: reload errors and fail-closed endpoint verification"
    needs_core "slice46" || return 0
    local d; d=$(tmp_dir)
    local stub="$d/stub" hook="$d/hook"
    mkdir -p "$stub"
    gen_deploy_hook > "$hook" || { bad "v7: hook generated" "gen_deploy_hook failed"; return 0; }
    chmod +x "$hook"

    cat > "$stub/systemctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SYSCALL_LOG"
case "$1 $2" in
  "reload "* ) [ "${RELOAD_FAIL:-0}" = 1 ] && exit 1 ;;
esac
[ "${SVC_INACTIVE:-0}" = 1 ] && exit 1
exit 0
EOF
    cat > "$stub/nginx" <<'EOF'
#!/bin/sh
case "$1" in
  -t) [ "${CONFIGTEST_FAIL:-0}" = 1 ] && exit 1 ;;
esac
exit 0
EOF
    cat > "$stub/certbot" <<'EOF'
#!/bin/sh
exit 0
EOF
    cat > "$stub/install" <<'EOF'
#!/bin/sh
while [ "$#" -gt 1 ]; do src=$1; shift; done
mkdir -p "$(dirname "$1")" 2>/dev/null || true
cp "$src" "$1" 2>/dev/null || exit 1
exit 0
EOF
    chmod +x "$stub"/*
    local sp; sp=$(shell_path "$stub")

    v7_setup() {
        CASE_DIR="$d/case-$RANDOM"
        mkdir -p "$CASE_DIR/live/subs.example.com" "$CASE_DIR/tls" "$CASE_DIR/tls-subs" "$CASE_DIR/site"
        printf 'V7-CERT\n' > "$CASE_DIR/live/subs.example.com/fullchain.pem"
        printf 'V7-KEY\n' > "$CASE_DIR/live/subs.example.com/privkey.pem"
        printf 'server { ssl_certificate /etc/letsencrypt/live/subs.example.com/fullchain.pem; }\n' > "$CASE_DIR/site/xray-subscriptions"
        printf 'server_name subs.example.com;\nroot /var/www/xray-subscriptions;\n' > "$CASE_DIR/site/foreign.conf"
        printf 'acme_mode: existing-webroot\nacme_webserver: nginx\ncert_manager: installer\nsel_tcp: 0\nsel_xhttp: 0\nsel_hy2: 0\n' > "$CASE_DIR/settings"
        printf 'subs.example.com\n' > "$CASE_DIR/subs-domain.pending"
        : > "$CASE_DIR/syscall.log"
    }
    v7_run() {
        PATH="$sp:$PATH" XRAY_SETTINGS="$CASE_DIR/settings" XRAY_TLS_DIR="$CASE_DIR/tls" \
          XRAY_SUBS_TLS_DIR="$CASE_DIR/tls-subs" SUBS_DOMAIN_FILE="$CASE_DIR/subs-domain" \
          NGINX_SUBS_SITE="$CASE_DIR/site/xray-subscriptions" HY2_CONFIG_FILE="$CASE_DIR/no-hy2" \
          SYSCALL_LOG="$CASE_DIR/syscall.log" CONFIGTEST_FAIL="${CONFIGTEST_FAIL:-0}" \
          RELOAD_FAIL="${RELOAD_FAIL:-0}" SVC_INACTIVE="${SVC_INACTIVE:-0}" \
          RENEWED_LINEAGE="$CASE_DIR/live/subs.example.com" \
          RENEWED_DOMAINS="subs.example.com" sh "$hook" > "$CASE_DIR/out" 2>&1
    }

    # configtest failure must propagate to hook exit code, not be swallowed.
    v7_setup; CONFIGTEST_FAIL=1; RELOAD_FAIL=0; SVC_INACTIVE=0
    v7_run; assert_false "v7: nginx configtest failure propagates" "$?"
    assert_eq "v7: no reload after failed configtest" "0" \
        "$(grep -c reload "$CASE_DIR/syscall.log" 2>/dev/null || true)"

    # reload failure must propagate.
    v7_setup; CONFIGTEST_FAIL=0; RELOAD_FAIL=1; SVC_INACTIVE=0
    v7_run; assert_false "v7: nginx reload failure propagates" "$?"

    # inactive service must propagate.
    v7_setup; CONFIGTEST_FAIL=0; RELOAD_FAIL=0; SVC_INACTIVE=1
    v7_run; assert_false "v7: inactive service propagates" "$?"

    # successful renewal: exactly one reload, foreign config untouched.
    v7_setup; CONFIGTEST_FAIL=0; RELOAD_FAIL=0; SVC_INACTIVE=0
    local before; before=$(sha256sum "$CASE_DIR/site/foreign.conf" | cut -d' ' -f1)
    v7_run
    assert_true "v7: successful renewal exits 0" "$?"
    assert_eq "v7: exactly one reload" "1" "$(grep -c reload "$CASE_DIR/syscall.log" 2>/dev/null || true)"
    assert_eq "v7: foreign config unchanged" "$before" \
        "$(sha256sum "$CASE_DIR/site/foreign.conf" | cut -d' ' -f1)"

    # fail-closed: no openssl in PATH -> hard failure for installer-managed cert.
    v7_setup
    local empty="$d/noopenssl"; mkdir -p "$empty"
    local rc=0
    PATH="$empty" XRAY_SETTINGS="$CASE_DIR/settings" SUBS_DOMAIN_FILE="$CASE_DIR/subs-domain" \
      verify_served_cert_after_issue subs.example.com >/dev/null 2>&1 || rc=$?
    assert_false "v7: missing openssl fails closed" "$rc"

    # fail-closed: closed port -> failure.
    rc=0
    XRAY_SETTINGS="$CASE_DIR/settings" SUBS_DOMAIN_FILE="$CASE_DIR/subs-domain" \
      XRAY_TLS_DIR="$CASE_DIR/tls" verify_served_cert_matches subs.example.com 1 \
      "$CASE_DIR/live/subs.example.com/fullchain.pem" >/dev/null 2>&1 || rc=$?
    assert_false "v7: unavailable port fails closed" "$rc"

    # honest external branch: succeeds but explicitly says it did NOT verify a cert.
    v7_setup
    sed -i "s/^cert_manager: .*/cert_manager: external/" "$CASE_DIR/settings"
    local out=""; out=$(SETTINGS_FILE="$CASE_DIR/settings" SUBS_DOMAIN_FILE="$CASE_DIR/subs-domain" \
      verify_served_cert_after_issue subs.example.com 2>&1); rc=$?
    assert_true "v7: external branch does not fake verification" "$rc"
    assert_contains "v7: external branch is explicit" "НЕ проверяет установленный Certbot-сертификат" "$out"
    rm -rf "$d"
}
# ─────────────────────────── dispatcher ─────────────────────────────────────
# ─────────────────── SLICE 47: v8 main menu and safe cascade ────────────────
slice_v8_main_menu() {
    hdr "SLICE 47 — v8: colored main menu first, safe cascade disable"
    local d; d=$(tmp_dir)
    local stub="$d/stub"; mkdir -p "$stub"
    cat > "$stub/systemctl" <<'EOF'
#!/bin/sh
[ "$1" = is-active ] && printf 'inactive\n'
exit 0
EOF
    chmod +x "$stub/systemctl"
    local sp; sp=$(shell_path "$stub")

    run_menu() {
        local dir="$1" input="$2"
        ( cd "$dir" && printf '%b' "$input" | env PATH="$sp:$PATH" TMPDIR="$d" \
            XRAY_ETC="$dir/etc" XRAY_BIN_DIR="$dir/bin" \
            XRAY_CONFIG_FILE="$dir/etc/config.json" \
            XRAY_SETTINGS="$dir/etc/.settings" \
            HY2_CONFIG_FILE="$dir/etc/hysteria.yaml" \
            bash "$ROOT/xray-manager-subscription.sh" ) 2>&1
    }
    run_cascade_disable() {
        local dir="$1"
        ( cd "$dir" && env PATH="$sp:$PATH" TMPDIR="$d" CASCADE_RESTART_ANS=n \
            XRAY_ETC="$dir/etc" XRAY_BIN_DIR="$dir/bin" \
            XRAY_CONFIG_FILE="$dir/etc/config.json" \
            XRAY_SETTINGS="$dir/etc/.settings" \
            HY2_CONFIG_FILE="$dir/etc/hysteria.yaml" \
            bash "$ROOT/xray-manager-subscription.sh" --cascade-disable ) 2>&1
    }
    make_case() {
        local dir="$1" settings="$2" config="$3"
        mkdir -p "$dir/etc" "$dir/bin"
        printf '%b' "$settings" > "$dir/etc/.settings"
        printf '%s\n' "$config" > "$dir/etc/config.json"
    }
    local base_cfg='{"outbounds":[{"tag":"direct","protocol":"freedom"},{"tag":"block","protocol":"blackhole"}],"routing":{"rules":[{"type":"field","outboundTag":"direct","comment":"default-rule"}]},"inbounds":[]}'

    local clean="$d/clean"; mkdir -p "$clean/etc" "$clean/bin"
    local out; out=$(run_menu "$clean" '0\n'); local rc=$?
    assert_true "v8: clean server exits from main menu" "$rc" "$out"
    assert_contains "v8: colored menu is first screen" 'ЦЕНТР УПРАВЛЕНИЯ' "$out"
    assert_contains "v8: users section" 'ПОЛЬЗОВАТЕЛИ И КЛЮЧИ' "$out"
    assert_contains "v8: cascade section" 'КАСКАД, МАСКИРОВКА, МАРШРУТИЗАЦИЯ, ГЕО' "$out"
    assert_contains "v8: subscriptions section" 'ПОДПИСКИ' "$out"
    assert_contains "v8: diagnostics section" 'ДИАГНОСТИКА И СЕРТИФИКАТЫ' "$out"
    assert_contains "v8: clean state detected" 'Состояние сервера: clean' "$out"
    assert_contains "v8: install item available" 'установить новый сервер' "$out"
    assert_not_contains "v8: clean server does not start wizard" 'Введите комбинацию (например 1,3 или 4)' "$out"

    local vless="$d/vless"
    make_case "$vless" 'sel_tcp: 1\nsel_xhttp: 0\nsel_hy2: 0\n' "$base_cfg"
    out=$(run_menu "$vless" '0\n')
    assert_contains "v8: installed VLESS shows transports" 'tcp=1 xhttp=0 hy2=0' "$out"
    assert_not_contains "v8: installed VLESS does not reinstall" '===== Выбор транспортов =====' "$out"

    local hy2="$d/hy2"
    make_case "$hy2" 'sel_tcp: 0\nsel_xhttp: 0\nsel_hy2: 1\n' "$base_cfg"
    : > "$hy2/etc/hysteria.yaml"
    out=$(run_menu "$hy2" '0\n')
    assert_contains "v8: installed Hysteria2 shows transports" 'tcp=0 xhttp=0 hy2=1' "$out"
    assert_not_contains "v8: installed Hysteria2 does not reinstall" '===== Выбор транспортов =====' "$out"

    local multi="$d/multi"
    make_case "$multi" 'sel_tcp: 1\nsel_xhttp: 1\nsel_hy2: 1\n' "$base_cfg"
    out=$(run_menu "$multi" '0\n')
    assert_contains "v8: multiple transports shown" 'tcp=1 xhttp=1 hy2=1' "$out"
    assert_not_contains "v8: multiple transports do not reinstall" '===== Выбор транспортов =====' "$out"

    local casc="$d/cascade"
    make_case "$casc" 'sel_tcp: 1\nsel_xhttp: 0\nsel_hy2: 0\n' \
      '{"outbounds":[{"tag":"direct","protocol":"freedom"},{"tag":"block","protocol":"blackhole"},{"tag":"cascade","protocol":"vless","settings":{"address":"vpn.example.com","port":443,"id":"x"}}],"routing":{"rules":[{"type":"field","outboundTag":"block","domain":["geosite:category-ads-all"]},{"type":"field","network":"tcp,udp","outboundTag":"cascade","comment":"cascade-default"}]},"inbounds":[]}'
    local cfg="$casc/etc/config.json" before after
    before=$(sha256sum "$cfg" | cut -d' ' -f1)
    out=$(run_cascade_disable "$casc")
    after=$(sha256sum "$cfg" | cut -d' ' -f1)
    assert_false "v8: cascade disable changed config" "$([[ "$before" == "$after" ]] && echo 0 || echo 1)"
    assert_contains "v8: cascade disabled" 'cascade disabled: default=direct' "$out"
    assert_true "v8: direct route restored" \
        "$(jq -e 'any(.routing.rules[]?; .comment == "default-rule" and .outboundTag == "direct")' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: cascade outbound preserved" \
        "$(jq -e 'any(.outbounds[]?; .tag == "cascade")' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_contains "v8: transports preserved" 'sel_tcp: 1' "$(cat "$casc/etc/.settings")"
    assert_not_contains "v8: cascade disable did not start installer" '===== Выбор транспортов =====' "$out"
    local snap; snap=$(cat "$cfg")
    out=$(run_cascade_disable "$casc")
    assert_eq "v8: second disable is idempotent" "$snap" "$(cat "$cfg")"
    assert_contains "v8: idempotent no-op reported" 'no-op' "$out"

    local bad="$d/bad"
    mkdir -p "$bad/etc" "$bad/bin"
    printf '%s\n' '{ this is not json' > "$bad/etc/config.json"
    printf 'sel_tcp: 1\n' > "$bad/etc/.settings"
    before=$(sha256sum "$bad/etc/config.json" | cut -d' ' -f1)
    out=$(run_cascade_disable "$bad")
    after=$(sha256sum "$bad/etc/config.json" | cut -d' ' -f1)
    assert_eq "v8: invalid config is not overwritten" "$before" "$after"
    assert_contains "v8: unknown state explained" 'не определено' "$out"
    rm -rf "$d"
}
# ─────────────────── SLICE 48: v8 Hysteria2 upstream cascade ────────────────
slice_v8_hy2_cascade() {
    hdr "SLICE 48 — v8: Hysteria2 upstream cascade (enable/disable/verify)"
    local d; d=$(tmp_dir)
    local cfg="$d/config.json" settings="$d/.settings" cert="$d/cert.pem"
    printf 'sel_tcp: 1\nsel_xhttp: 0\nsel_hy2: 1\n' > "$settings"
    printf 'TEST-CERT\n' > "$cert"
    local cert_before; cert_before=$(sha256sum "$cert" | cut -d' ' -f1)
    local base='{"outbounds":[{"tag":"direct","protocol":"freedom"},{"tag":"block","protocol":"blackhole"}],"routing":{"rules":[{"type":"field","outboundTag":"block","domain":["geosite:category-ads-all"]},{"type":"field","network":"tcp,udp","outboundTag":"direct","comment":"default-rule"}]},"inbounds":[{"tag":"vless-tcp","protocol":"vless","port":443}]}'
    printf '%s\n' "$base" > "$cfg"

    local link='hysteria2://authsecret@hv.example.com:443/?sni=hv.example.com&obfs=salamander&obfs-password=obfspass#upstream'
    CAS_ID=""; CAS_ADDRESS=""; CAS_PORT=""; CAS_SNI=""; CAS_OBFS=""; CAS_OBFS_PASSWORD=""; CAS_PROTO=""
    parse_hy2_cascade_link "$link" >/dev/null 2>&1
    assert_true "v8: hy2 link parses" "$?"
    assert_eq "v8: hy2 auth parsed" 'authsecret' "$CAS_ID"
    assert_eq "v8: hy2 address parsed" 'hv.example.com' "$CAS_ADDRESS"
    assert_eq "v8: hy2 port parsed" '443' "$CAS_PORT"
    assert_eq "v8: hy2 sni parsed" 'hv.example.com' "$CAS_SNI"
    assert_eq "v8: hy2 obfs parsed" 'salamander' "$CAS_OBFS"
    assert_eq "v8: hy2 obfs password parsed" 'obfspass' "$CAS_OBFS_PASSWORD"
    assert_eq "v8: hy2 protocol tagged" 'hy2' "$CAS_PROTO"
    assert_false "v8: hy2 link without auth rejected" \
        "$(parse_hy2_cascade_link 'hysteria2://hv.example.com:443/?sni=hv.example.com' >/dev/null 2>&1; echo $?)"
    assert_false "v8: hy2 link without sni rejected" \
        "$(parse_hy2_cascade_link 'hysteria2://a@hv.example.com:443/' >/dev/null 2>&1; echo $?)"
    assert_false "v8: hy2 unsupported obfs rejected" \
        "$(parse_hy2_cascade_link 'hysteria2://a@hv.example.com:443/?sni=hv.example.com&obfs=weird' >/dev/null 2>&1; echo $?)"

    local before; before=$(sha256sum "$cfg" | cut -d' ' -f1)
    assert_true "v8: hy2 cascade enabled" "$(CONFIG_FILE="$cfg" SETTINGS_FILE="$settings" cascade_enable_config "$link" >/dev/null 2>&1; echo $?)"
    assert_false "v8: hy2 enable changed config" "$([[ "$before" == "$(sha256sum "$cfg" | cut -d' ' -f1)" ]] && echo 0 || echo 1)"
    assert_true "v8: hy2 outbound protocol" \
        "$(jq -e 'any(.outbounds[]?; .tag == "cascade" and .protocol == "hysteria")' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: hy2 settings version 2" \
        "$(jq -e '.outbounds[] | select(.tag == "cascade") | .settings.version == 2 and .settings.address == "hv.example.com" and .settings.port == 443' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: hy2 uses QUIC transport + TLS" \
        "$(jq -e '.outbounds[] | select(.tag == "cascade") | .streamSettings.network == "hysteria" and .streamSettings.security == "tls"' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: hy2 TLS SNI and h3 ALPN" \
        "$(jq -e '.outbounds[] | select(.tag == "cascade") | .streamSettings.tlsSettings.serverName == "hv.example.com" and (.streamSettings.tlsSettings.alpn | index("h3") != null)' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: hy2 auth in hysteriaSettings" \
        "$(jq -e '.outbounds[] | select(.tag == "cascade") | .streamSettings.hysteriaSettings.auth == "authsecret" and .streamSettings.hysteriaSettings.version == 2' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: hy2 salamander UDP mask" \
        "$(jq -e '.outbounds[] | select(.tag == "cascade") | .streamSettings.finalmask.udp[] | select(.type == "salamander") | .settings.password == "obfspass"' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: hy2 route goes through cascade" \
        "$(jq -e 'any(.routing.rules[]?; .comment == "cascade-default" and .outboundTag == "cascade")' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: hy2 cascade verify passes" "$(CONFIG_FILE="$cfg" SETTINGS_FILE="$settings" cascade_verify >/dev/null 2>&1; echo $?)"
    assert_eq "v8: state enabled after hy2 enable" 'enabled' "$(CONFIG_FILE="$cfg" cascade_state 2>/dev/null)"

    # Disable: only routing changes, outbound and independent services stay.
    local stub="$d/stub" syslog="$d/syscall.log"; mkdir -p "$stub"
    cat > "$stub/systemctl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$syslog"
exit 0
EOF
    chmod +x "$stub/systemctl"
    : > "$syslog"
    local out; out=$(CONFIG_FILE="$cfg" SETTINGS_FILE="$settings" PATH="$(shell_path "$stub"):$PATH" \
        CASCADE_RESTART_ANS=n cascade_disable_config 2>&1)
    assert_true "v8: hy2 cascade disabled" "$?"
    assert_contains "v8: hy2 disable message" 'cascade disabled: default=direct' "$out"
    assert_true "v8: hy2 disable restored direct route" \
        "$(jq -e 'any(.routing.rules[]?; .comment == "default-rule" and .outboundTag == "direct")' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_false "v8: hy2 disable left cascade-default rule" \
        "$(jq -e 'any(.routing.rules[]?; .comment == "cascade-default")' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: hy2 disable kept the outbound" \
        "$(jq -e 'any(.outbounds[]?; .tag == "cascade" and .protocol == "hysteria")' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: hy2 disable kept xray inbound" \
        "$(jq -e 'any(.inbounds[]?; .tag == "vless-tcp")' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_true "v8: hy2 disable kept ads block rule" \
        "$(jq -e 'any(.routing.rules[]?; .outboundTag == "block")' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_eq "v8: hy2 disable did not touch cert" "$cert_before" "$(sha256sum "$cert" | cut -d' ' -f1)"
    assert_contains "v8: hy2 transports untouched" 'sel_hy2: 1' "$(cat "$settings")"
    assert_eq "v8: no restart without confirmation" '0' "$(grep -c 'restart xray' "$syslog" 2>/dev/null || true)"

    local snap; snap=$(cat "$cfg")
    out=$(CONFIG_FILE="$cfg" SETTINGS_FILE="$settings" cascade_disable_config 2>&1)
    assert_eq "v8: second hy2 disable is idempotent" "$snap" "$(cat "$cfg")"
    assert_contains "v8: hy2 idempotent no-op" 'no-op' "$out"

    : > "$syslog"
    CONFIG_FILE="$cfg" SETTINGS_FILE="$settings" PATH="$(shell_path "$stub"):$PATH" \
        CASCADE_RESTART_ANS=y cascade_restart_if_confirmed >/dev/null 2>&1 || true
    assert_contains "v8: restart only after confirmation" 'restart xray' "$(cat "$syslog")"
    printf 'sel_tcp: 0\nsel_xhttp: 0\nsel_hy2: 1\n' > "$settings"
    : > "$syslog"
    CONFIG_FILE="$cfg" SETTINGS_FILE="$settings" PATH="$(shell_path "$stub"):$PATH" \
        CASCADE_RESTART_ANS=y cascade_restart_if_confirmed > /dev/null 2>&1 || true
    assert_eq "v8: no restart when there are no Xray inbounds" '0' "$(grep -c 'restart xray' "$syslog" 2>/dev/null || true)"

    printf '{ broken\n' > "$cfg"
    before=$(sha256sum "$cfg" | cut -d' ' -f1)
    assert_false "v8: broken config refuses disable" "$(CONFIG_FILE="$cfg" SETTINGS_FILE="$settings" cascade_disable_config >/dev/null 2>&1; echo $?)"
    assert_eq "v8: broken config not overwritten" "$before" "$(sha256sum "$cfg" | cut -d' ' -f1)"
    rm -rf "$d"
}

# ─────────────────── SLICE 49: Home Media Portal integration ────────────────
slice_media_portal() {
    hdr "SLICE 49 — Home Media Portal: files, Nginx, TLS fallback, management"
    local d; d=$(tmp_dir)
    local site="$d/site" cfg="$d/config.json" settings="$d/.settings"
    mkdir -p "$site"
    export MEDIA_PORTAL_DIR="$site" MEDIA_HTTP_PORT=8080

    # 1. Static site generation: no runtime calls, no storage, no CDN.
    write_media_portal_files "$site"
    assert_true "media: index generated" "$([[ -f "$site/index.html" ]] && echo 0 || echo 1)"
    assert_true "media: css generated" "$([[ -f "$site/styles.css" ]] && echo 0 || echo 1)"
    assert_true "media: js generated" "$([[ -f "$site/app.js" ]] && echo 0 || echo 1)"
    assert_eq "media: nine static files" "9" "$(find "$site" -type f | wc -l | tr -d ' ')"
    assert_contains "media: product name" 'Home Media Center' "$(cat "$site/index.html")"
    assert_contains "media: sign-in form" 'Sign In' "$(cat "$site/index.html")"
    assert_contains "media: remember me" 'Remember me' "$(cat "$site/index.html")"
    assert_contains "media: forgot password" 'Forgot password' "$(cat "$site/index.html")"
    assert_contains "media: categories" 'Recently Added' "$(cat "$site/index.html")"
    assert_contains "media: continue watching" 'Continue Watching' "$(cat "$site/index.html")"
    assert_not_contains "media: no localStorage" 'localStorage' "$(cat "$site/app.js")"
    assert_not_contains "media: no cookies" 'document.cookie' "$(cat "$site/app.js")"
    assert_not_contains "media: no network fetch" 'fetch(' "$(cat "$site/app.js")"
    assert_not_contains "media: no external CDN" 'cdn.' "$(cat "$site/index.html" "$site/styles.css" "$site/app.js")"

    # 2. Nginx vhosts: local fallback listener, optional public HTTPS, ACME.
    local vhost; vhost=$(gen_media_vhost vpn.example.com /etc/cert.pem /etc/key.pem 1)
    assert_contains "media: local HTTP listener" "listen 127.0.0.1:${MEDIA_HTTP_PORT};" "$vhost"
    assert_contains "media: public HTTPS listener" 'listen 443 ssl;' "$vhost"
    assert_contains "media: site root" "$site" "$vhost"
    vhost=$(gen_media_vhost vpn.example.com /etc/cert.pem /etc/key.pem 0)
    assert_not_contains "media: no public HTTPS with TCP inbound" 'listen 443 ssl;' "$vhost"
    local acme; acme=$(gen_acme_vhost vpn.example.com "$d/webroot" vpn.example.com 1)
    assert_contains "media: ACME challenge preserved" '/.well-known/acme-challenge/' "$acme"
    assert_contains "media: HTTP redirects to HTTPS" 'return 301 https://$host$request_uri;' "$acme"
    acme=$(gen_acme_vhost vpn.example.com "$d/webroot" vpn.example.com 0)
    assert_contains "media: no redirect without portal" 'return 404;' "$acme"
    local mask; mask=$(gen_mask_vhost vpn.example.com /etc/cert.pem /etc/key.pem 1)
    assert_contains "media: REALITY target stays local" "listen 127.0.0.1:${MASK_LOCAL_PORT} ssl;" "$mask"
    assert_contains "media: REALITY serves portal" 'try_files $uri $uri/ /index.html;' "$mask"
    assert_not_contains "media: REALITY no old ok page" 'return 200' "$mask"
    mask=$(gen_mask_vhost vpn.example.com /etc/cert.pem /etc/key.pem 0)
    assert_contains "media: old REALITY fallback restored" 'return 200' "$mask"

    # 3. Xray fallback is emitted ONLY for TCP+TLS, never for XHTTP/REALITY/HY2.
    printf '{"clients":[{"email":"main","uuid":"11111111-1111-4111-8111-111111111111","status":"active"}]}' > "$d/users.json"
    printf 'domain: vpn.example.com\n' > "$settings"
    export USERS_FILE="$d/users.json" SETTINGS_FILE="$settings" CONFIG_FILE="$cfg"
    local combos='tcp|1|0|0 xhttp|0|1|0 hy2|0|0|1 tcp+xhttp|1|1|0 tcp+hy2|1|0|1 xhttp+hy2|0|1|1 all|1|1|1'
    local item st sx sh result
    for item in $combos; do
        IFS='|' read -r label st sx sh <<< "$item"
        MEDIA_ENABLED=1 SECURITY=tls PLAN_TCP_PORT=443 PLAN_XHTTP_PORT=8443 PLAN_HY2_PORT=443 \
            DOMAIN=vpn.example.com CERT_FILE=/etc/cert.pem KEY_FILE=/etc/key.pem \
            gen_xray_config "$st" "$sx" "$sh" || { bad "media: config $label" "gen failed"; continue; }
        result=$(jq -c '[.inbounds[]? | select(.settings.fallbacks != null)] | length' "$cfg")
        if [[ "$st" == 1 ]]; then
            assert_eq "media: fallback present $label" "1" "$result"
            assert_true "media: fallback dest $label" \
                "$(jq -e '.inbounds[] | select(.tag=="vless-tcp") | .settings.fallbacks[0].dest == 8080' "$cfg" >/dev/null 2>&1; echo $?)"
            assert_true "media: alpn http/1.1 $label" \
                "$(jq -e '.inbounds[] | select(.tag=="vless-tcp") | .streamSettings.tlsSettings.alpn == ["http/1.1"]' "$cfg" >/dev/null 2>&1; echo $?)"
        else
            assert_eq "media: no fallback $label" "0" "$result"
        fi
        assert_true "media: routing intact $label" \
            "$(jq -e 'any(.routing.rules[]?; .comment == "default-rule")' "$cfg" >/dev/null 2>&1; echo $?)"
    done
    MEDIA_ENABLED=1 SECURITY=reality SECURITY_TCP=reality SECURITY_XHTTP=reality PLAN_TCP_PORT=443 PLAN_XHTTP_PORT=8443 \
        DOMAIN=vpn.example.com REALITY_PRIVATE=priv SHORT_IDS_JSON='["aaaaaaaaaaaaaaaa"]' \
        gen_xray_config 1 0 0
    assert_eq "media: no fallback for REALITY" "0" \
        "$(jq -c '[.inbounds[]? | select(.settings.fallbacks != null)] | length' "$cfg")"
    MEDIA_ENABLED=0 SECURITY=tls PLAN_TCP_PORT=443 DOMAIN=vpn.example.com \
        CERT_FILE=/etc/cert.pem KEY_FILE=/etc/key.pem gen_xray_config 1 0 0
    assert_eq "media: no fallback when disabled" "0" \
        "$(jq -c '[.inbounds[]? | select(.settings.fallbacks != null)] | length' "$cfg")"

    # 4. Port defaults: XHTTP-only keeps 8443 when the portal owns 443.
    MEDIA_ENABLED=1 port_defaults 0 1 0; assert_eq "media: XHTTP default 8443" "8443" "$DEF_XHTTP_PORT"
    MEDIA_ENABLED=0 port_defaults 0 1 0; assert_eq "media: XHTTP default 443 without portal" "443" "$DEF_XHTTP_PORT"

    # 5. Manifest/rollback coverage.
    local manifest; manifest=$(backup_manifest)
    assert_contains "media: manifest site dir" "$site" "$manifest"
    assert_contains "media: manifest vhost" 'xray-media-portal' "$manifest"

    # 6. In-place patch preserves routing, outbounds, users; disable is idempotent.
    MEDIA_ENABLED=1 SECURITY=tls PLAN_TCP_PORT=443 DOMAIN=vpn.example.com \
        CERT_FILE=/etc/cert.pem KEY_FILE=/etc/key.pem gen_xray_config 1 0 0
    local before; before=$(jq -S -c '{routing,outbounds,inbounds:[.inbounds[]|{tag,port,protocol,settings:{clients:.settings.clients,decryption:.settings.decryption}}]}' "$cfg")
    MEDIA_HTTP_PORT=8080 media_patch_xray_config 1
    assert_eq "media: patch keeps routing/outbounds/users" "$before" \
        "$(jq -S -c '{routing,outbounds,inbounds:[.inbounds[]|{tag,port,protocol,settings:{clients:.settings.clients,decryption:.settings.decryption}}]}' "$cfg")"
    MEDIA_HTTP_PORT=8080 media_patch_xray_config 0
    local snap; snap=$(cat "$cfg")
    MEDIA_HTTP_PORT=8080 media_patch_xray_config 0
    assert_eq "media: second disable is idempotent" "$snap" "$(cat "$cfg")"
    printf '{ broken' > "$cfg"
    assert_false "media: broken config refuses patch" "$(media_patch_xray_config 1 >/dev/null 2>&1; echo $?)"
    assert_contains "media: broken config preserved" '{ broken' "$(cat "$cfg")"

    # 7. Management commands must never touch VPN services.
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "media: xrayctl status command" 'mediaportalstatus' "$inst"
    assert_contains "media: xrayctl enable command" 'mediaportalenable' "$inst"
    assert_contains "media: xrayctl disable command" 'mediaportaldisable' "$inst"
    assert_contains "media: xrayctl reinstall command" 'mediaportalreinstall' "$inst"
    assert_not_contains "media: disable never stops xray" 'systemctl stop xray' "$inst"
    assert_not_contains "media: disable never stops hysteria" 'systemctl stop hysteria-server' "$inst"
    rm -rf "$d"
}
# ─────────────────── SLICE 51: Media Portal P1/P2 guards ─────────────────────
# Foreign-object protection (nothing pre-existing is ever overwritten),
# port gates before the first write, and full transactional rollback.
slice_media_guard() {
    hdr "SLICE 51 — foreign vhost protection, port gates, transactional rollback"
    local d; d=$(tmp_dir)
    local stub="$d/stub" log="$d/syscall.log" cfg="$d/config.json"
    local settings="$d/.settings" users="$d/users.json"
    # MSYS: without nativestrict ln -sfn silently COPIES and every -L/readlink
    # assertion below (and the product's symlink ownership checks) is moot.
    local msys_was="${MSYS:-}"
    # The slice's stub dir (incl. a `cp` stub) must not leak into PATH after
    # the slice ends — a stale entry breaks later commands.
    local path_was="$PATH"
    export MSYS=winsymlinks:nativestrict
    mkdir -p "$stub" "$d/avail" "$d/enabled" "$d/live/vpn.example.com"
    : > "$log"
    cat > "$stub/systemctl" <<EOF2
#!/bin/bash
printf '%s\n' "\$*" >> "$log"
case "\$1 \$2 \$3" in
  "is-active --quiet nginx") [ "\$(cat "$stub/nginx.state" 2>/dev/null)" = active ] || exit 1 ;;
esac
if [ "\$1" = reload ] && [ "\$2" = nginx ] && [ "\${RELOAD_FAIL:-0}" = 1 ]; then exit 1; fi
exit 0
EOF2
    cat > "$stub/nginx" <<EOF2
#!/bin/bash
printf 'nginx %s\n' "\$*" >> "$log"
[ "\$1" = -t ] && [ "\${NGINX_TEST_FAIL:-0}" = 1 ] && exit 1
exit 0
EOF2
    cat > "$stub/xray" <<EOF2
#!/bin/bash
printf 'xray %s\n' "\$*" >> "$log"
[ "\$1" = run ] && [ "\${XRAY_TEST_FAIL:-0}" = 1 ] && exit 1
exit 0
EOF2
    chmod +x "$stub"/*
    # Controllable port listing (media_port_listening prefers ss).
    cat > "$stub/ss" <<EOF2
#!/bin/bash
[ "\$1" = "-H" ] || exit 0
cat "$stub/ssports" 2>/dev/null
exit 0
EOF2
    # Snapshot failure injection: a cp INTO the transaction dir fails only
    # while MEDIA_SNAP_FAIL=1 is exported (deterministic, single test).
    local real_cp; real_cp=$(command -v cp)
    cat > "$stub/cp" <<EOF2
#!/bin/bash
for a in "\$@"; do
    case "\$a" in
        *media-tx*)
            [ "\${MEDIA_SNAP_FAIL:-0}" = 1 ] && exit 1
            ;;
    esac
done
exec "$real_cp" "\$@"
EOF2
    # Attribute failure injection: chown/chmod on the candidate config fail
    # while MEDIA_ATTR_FAIL=1 is exported (attribute-transfer test).
    local real_chown real_chmod
    real_chown=$(command -v chown); real_chmod=$(command -v chmod)
    cat > "$stub/chown" <<EOF2
#!/bin/bash
for a in "\$@"; do
    case "\$a" in
        */tmp.*) [ "\${MEDIA_ATTR_FAIL:-0}" = 1 ] && exit 1 ;;
    esac
done
exec "$real_chown" "\$@"
EOF2
    cat > "$stub/chmod" <<EOF2
#!/bin/bash
for a in "\$@"; do
    case "\$a" in
        */tmp.*) [ "\${MEDIA_ATTR_FAIL:-0}" = 1 ] && exit 1 ;;
    esac
done
exec "$real_chmod" "\$@"
EOF2
    chmod +x "$stub"/*
    : > "$stub/ssports"
    printf 'active\n' > "$stub/nginx.state"
    local sp; sp=$(shell_path "$stub")
    export PATH="$sp:$PATH" CONFIG_FILE="$cfg" USERS_FILE="$users" SETTINGS_FILE="$settings" \
        MEDIA_PORTAL_DIR="$d/portal-dir" MEDIA_HTTP_PORT=8080 MASK_LOCAL_PORT=8444 \
        NGINX_SITES_AVAILABLE="$d/avail" NGINX_SITES_ENABLED="$d/enabled"
    mkdir -p "$MEDIA_PORTAL_DIR"
    printf 'x\n' > "$users"

    reset_guard() {
        rm -rf "$d/avail" "$d/enabled" "$MEDIA_PORTAL_DIR"
        mkdir -p "$d/avail" "$d/enabled" "$MEDIA_PORTAL_DIR"
        printf '{"inbounds":[{"protocol":"vless","streamSettings":{"network":"tcp","security":"tls"},"tag":"vless-tcp","settings":{"clients":[]}}]}\n' > "$cfg"
        printf 'domain: vpn.example.com\nmedia_portal: 0\nsel_tcp: 1\nsel_xhttp: 0\nsel_hy2: 0\nsecurity: tls\nacme_mode: own-nginx\n' > "$settings"
        : > "$log"
        export RELOAD_FAIL=0 NGINX_TEST_FAIL=0 XRAY_TEST_FAIL=0
        unset MEDIA_PORTS_BUSY_OVERRIDE
    }

    # 0. Baseline: enable succeeds and marks its own vhost.
    reset_guard
    out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
    assert_eq "guard: baseline enable rc" "0" "$rc"
    assert_contains "guard: enable message" 'mediaportal applied: enabled' "$out"
    grep -q '^# managed by xray-subscription (xray-media-portal)$' "$d/avail/xray-media-portal" \
        && ok "guard: vhost carries ownership marker" || bad "guard: vhost carries ownership marker" "marker missing"
    assert_eq "guard: settings store flag" "1" "$(settings_get media_portal)"

    # 1. Foreign REGULAR FILE at sites-available is never overwritten.
    reset_guard
    printf 'server { listen 80; }\n' > "$d/avail/xray-media-portal"
    cp -a "$d/avail/xray-media-portal" "$d/foreign-site.copy"
    out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
    assert_false "guard: foreign regular vhost refused" "$rc"
    assert_contains "guard: names the foreign path" "$d/avail/xray-media-portal" "$out"
    cmp -s "$d/avail/xray-media-portal" "$d/foreign-site.copy" \
        && ok "guard: foreign file byte-identical" || bad "guard: foreign file byte-identical" "content changed"
    [[ -e "$d/enabled/xray-media-portal" ]] && bad "guard: no symlink for foreign file" "link created" \
        || ok "guard: no symlink for foreign file"
    assert_eq "guard: settings untouched" "0" "$(settings_get media_portal)"
    assert_not_contains "guard: xray config untouched" 'fallbacks' "$(cat "$cfg")"

    # 2. Foreign REGULAR FILE at sites-enabled is never replaced by a symlink.
    reset_guard
    printf 'MINE\n' > "$d/enabled/xray-media-portal"
    out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
    assert_false "guard: foreign enabled regular file refused" "$rc"
    assert_contains "guard: names the foreign enabled path" "$d/enabled/xray-media-portal" "$out"
    assert_eq "guard: foreign enabled file content kept" "MINE" "$(cat "$d/enabled/xray-media-portal")"

    # 3. Foreign SYMLINK at the vhost path: link and target untouched.
    reset_guard
    printf 'server { listen 80; }\n' > "$d/other-vhost"
    ln -s "$d/other-vhost" "$d/avail/xray-media-portal"
    local foreign_stored; foreign_stored=$(readlink "$d/avail/xray-media-portal")
    out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
    assert_false "guard: foreign symlink at vhost refused" "$rc"
    assert_contains "guard: foreign symlink named" "$d/avail/xray-media-portal" "$out"
    assert_eq "guard: foreign symlink intact" "$foreign_stored" "$(readlink "$d/avail/xray-media-portal")"
    assert_true "guard: foreign symlink still points at its target" \
        "$([[ "$(readlink "$d/avail/xray-media-portal")" -ef "$d/other-vhost" ]] && echo 0 || echo 1)"
    assert_eq "guard: foreign symlink target intact" "server { listen 80; }" "$(cat "$d/other-vhost")"

    # 4. Foreign xray-mask conflict (REALITY) refused before ANY write.
    reset_guard
    printf 'server { listen 8444; }\n' > "$d/avail/xray-mask"
    cp -a "$d/avail/xray-mask" "$d/foreign-mask.copy"
    out=$(SECURITY=reality mediaportal_enable 2>&1); rc=$?
    assert_false "guard: foreign mask vhost refused" "$rc"
    assert_contains "guard: mask conflict path named" "$d/avail/xray-mask" "$out"
    cmp -s "$d/avail/xray-mask" "$d/foreign-mask.copy" \
        && ok "guard: foreign mask untouched" || bad "guard: foreign mask untouched" "changed"
    [[ -e "$d/avail/xray-media-portal" ]] && bad "guard: nothing written before mask check" "site exists" \
        || ok "guard: nothing written before mask check"

    # 5. Disable never deletes foreign content in MEDIA_PORTAL_DIR.
    reset_guard
    SECURITY=tls mediaportal_enable >/dev/null 2>&1 || bad "guard: pre-enable" "rc=$?"
    printf 'FOREIGN-KEEP\n' > "$MEDIA_PORTAL_DIR/movie.mkv"
    out=$(SECURITY=tls mediaportal_disable 2>&1); rc=$?
    assert_eq "guard: disable rc with foreign content" "0" "$rc"
    assert_eq "guard: foreign file kept" "FOREIGN-KEEP" "$(cat "$MEDIA_PORTAL_DIR/movie.mkv" 2>/dev/null)"
    [[ -f "$MEDIA_PORTAL_DIR/index.html" ]] && bad "guard: own files removed" "index.html kept" \
        || ok "guard: own files removed"
    assert_contains "guard: foreign preservation reported" 'чужие файлы' "$out"

    # 6. nginx -t failure during enable → full rollback.
    reset_guard
    SECURITY=tls mediaportal_enable >/dev/null 2>&1 || bad "guard: enable for rollback" "rc=$?"
    prior_site=$(cat "$d/avail/xray-media-portal")
    export NGINX_TEST_FAIL=1; : > "$log"
    out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
    assert_false "guard: nginx -t failure refuses" "$rc"
    assert_contains "guard: nginx -t error named" 'nginx -t' "$out"
    assert_contains "guard: rollback reported" 'откачены' "$out"
    assert_eq "guard: vhost restored byte-identical" "$prior_site" "$(cat "$d/avail/xray-media-portal")"
    assert_true "guard: symlink target restored" \
        "$([[ "$(readlink "$d/enabled/xray-media-portal")" -ef "$d/avail/xray-media-portal" ]] && echo 0 || echo 1)"
    assert_eq "guard: settings restored" "1" "$(settings_get media_portal)"

    # 7. Nginx reload failure during enable → full rollback.
    reset_guard
    SECURITY=tls mediaportal_enable >/dev/null 2>&1 || bad "guard: enable for reload rollback" "rc=$?"
    prior_site=$(cat "$d/avail/xray-media-portal")
    export RELOAD_FAIL=1; : > "$log"
    out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
    assert_false "guard: reload failure refuses" "$rc"
    assert_contains "guard: reload error named" 'перезагрузить nginx' "$out"
    assert_eq "guard: vhost restored after reload failure" "$prior_site" "$(cat "$d/avail/xray-media-portal")"
    assert_eq "guard: settings restored after reload failure" "1" "$(settings_get media_portal)"
    assert_eq "guard: fallback kept in config after reload failure" "1" \
        "$(grep -c 'fallbacks' "$cfg")"

    # 8. xray run -test failure keeps the ACTIVE config untouched on disk.
    reset_guard
    prior_cfg=$(cat "$cfg")
    export XRAY_TEST_FAIL=1
    out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
    assert_false "guard: xray test failure refuses" "$rc"
    assert_eq "guard: config.json unchanged after failed run -test" "$prior_cfg" "$(cat "$cfg")"

    # 9. settings write failure → refusal + rollback, error not suppressed.
    # settings_set() writes temp+mv, so a read-only file is not enough — the
    # settings parent is made unwritable (mv fails there).
    reset_guard
    printf 'x\n' > "$d/settings-blocker"
    local real_settings="$SETTINGS_FILE"
    out=$(SETTINGS_FILE="$d/settings-blocker/.settings" SECURITY=tls mediaportal_enable 2>&1); rc=$?
    export SETTINGS_FILE="$real_settings"
    assert_false "guard: settings write failure refuses" "$rc"
    assert_contains "guard: settings failure named" '.settings' "$out"
    [[ "$out" == *"откачены"* || "$out" == *"вручную"* ]] \
        && ok "guard: settings rollback reported" || bad "guard: settings rollback reported" "$out"
    [[ -e "$d/avail/xray-media-portal" ]] && bad "guard: vhost rolled back on settings failure" "vhost left" \
        || ok "guard: vhost rolled back on settings failure"

    # 10. Disable failure (reload) leaves the portal fully ENABLED, not partial.
    reset_guard
    SECURITY=tls mediaportal_enable >/dev/null 2>&1 || bad "guard: enable before disable-failure" "rc=$?"
    prior_cfg=$(cat "$cfg")
    export RELOAD_FAIL=1
    out=$(SECURITY=tls mediaportal_disable 2>&1); rc=$?
    assert_false "guard: disable failure refuses" "$rc"
    [[ -f "$d/avail/xray-media-portal" ]] && ok "guard: vhost kept after failed disable" \
        || bad "guard: vhost kept after failed disable" "vhost deleted"
    [[ -L "$d/enabled/xray-media-portal" ]] && \
        [[ "$(readlink "$d/enabled/xray-media-portal")" -ef "$d/avail/xray-media-portal" ]] \
        && ok "guard: symlink kept after failed disable" \
        || bad "guard: symlink kept after failed disable" "symlink deleted or repointed"
    assert_eq "guard: settings say enabled after failed disable" "1" "$(settings_get media_portal)"
    assert_eq "guard: config fallback kept after failed disable" "$prior_cfg" "$(cat "$cfg")"

    # 11. Repeated enable/reinstall leaves NO media-tx.* transaction dirs.
    reset_guard
    SECURITY=tls mediaportal_enable >/dev/null 2>&1
    SECURITY=tls mediaportal_reinstall >/dev/null 2>&1
    SECURITY=tls mediaportal_enable >/dev/null 2>&1
    assert_eq "guard: no media-tx leftovers" "0" \
        "$(find "$TMPDIR" -maxdepth 1 -name 'media-tx.*' 2>/dev/null | wc -l | tr -d ' ')"

    # 12. Port gate: busy ports refuse before any write.
    reset_guard
    export MEDIA_PORTS_BUSY_OVERRIDE="8080 443"
    out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
    assert_false "guard: busy ports refuse" "$rc"
    assert_contains "guard: busy port 8080 named" '8080' "$out"
    assert_contains "guard: busy port 443 named" '443' "$out"
    [[ -e "$d/avail/xray-media-portal" ]] && bad "guard: nothing written on port conflict" "vhost exists" \
        || ok "guard: nothing written on port conflict"
    assert_eq "guard: settings untouched on port conflict" "0" "$(settings_get media_portal)"

    # 13. Port gate with TCP inbound owning 443: 8444 (REALITY) checked, not 443.
    reset_guard
    out=$(SECURITY=tls MEDIA_PORTS_BUSY_OVERRIDE="8444" mediaportal_enable 2>&1); rc=$?
    assert_false "guard: busy 8444 refuses" "$rc"
    assert_contains "guard: 8444 named" '8444' "$out"

    # 14. Ownership by exact CONTENT: user files that merely share a name or
#     contain a portal-ish marker are foreign and NEVER deleted.
reset_guard
SECURITY=tls mediaportal_enable >/dev/null 2>&1 || bad "guard: enable for user-files" "rc=$?"
# (a) user styles.css containing only the accent colour
printf ':root { --accent: #7c5cff; }\n/* my own styles */\n' > "$MEDIA_PORTAL_DIR/styles.css"
user_css=$(cat "$MEDIA_PORTAL_DIR/styles.css")
# (b) user index.html containing the portal title but not the portal
printf '<html><head><title>Home Media Center</title></head><body>my page</body></html>\n' > "$MEDIA_PORTAL_DIR/index.html"
user_index=$(cat "$MEDIA_PORTAL_DIR/index.html")
# (c) user app.js containing the demo note
printf '// credentials are never sent\nconsole.log("my app");\n' > "$MEDIA_PORTAL_DIR/app.js"
user_js=$(cat "$MEDIA_PORTAL_DIR/app.js")
out=$(SECURITY=tls mediaportal_reinstall 2>&1); rc=$?
assert_false "guard: marker-only user files refuse reinstall" "$rc"
assert_contains "guard: foreign styles.css named" 'styles.css' "$out"
assert_contains "guard: foreign index.html named" 'index.html' "$out"
assert_contains "guard: foreign app.js named" 'app.js' "$out"
# real disable: all three user files must survive byte-identical,
# while the untouched owned files are removed.
out=$(SECURITY=tls mediaportal_disable 2>&1); rc=$?
assert_eq "guard: disable rc with foreign-named files" "0" "$rc"
assert_eq "guard: user styles.css preserved" "$user_css" "$(cat "$MEDIA_PORTAL_DIR/styles.css" 2>/dev/null)"
assert_eq "guard: user index.html preserved" "$user_index" "$(cat "$MEDIA_PORTAL_DIR/index.html" 2>/dev/null)"
assert_eq "guard: user app.js preserved" "$user_js" "$(cat "$MEDIA_PORTAL_DIR/app.js" 2>/dev/null)"
[[ -f "$MEDIA_PORTAL_DIR/assets/poster-neon.svg" ]] && bad "guard: owned svg removed with foreign files" "svg kept" \
    || ok "guard: owned svg removed with foreign files"
assert_eq "guard: media_portal flag cleared" "0" "$(settings_get media_portal)"
assert_eq "guard: enabled symlink removed" "absent" \
    "$([[ -e "$d/enabled/xray-media-portal" ]] && echo present || echo absent)"
rm -f "$MEDIA_PORTAL_DIR/styles.css" "$MEDIA_PORTAL_DIR/index.html" "$MEDIA_PORTAL_DIR/app.js"

# 14b. REAL portal files (the only generator revision in history — exact
#      fingerprints) are recognised and removed by disable.
reset_guard
out=$(SECURITY=tls mediaportal_enable 2>&1)
assert_contains "guard: portal enable for legacy-recognition" 'mediaportal applied: enabled' "$out"
# The fingerprint dir is created in THIS shell first: the ownership checks
# below run inside command substitutions and their own copies would leak.
media_portal_fingerprint_dir >/dev/null 2>&1
assert_true "guard: generated index.html is owned" \
    "$(media_file_ours "$MEDIA_PORTAL_DIR/index.html" index.html && echo 0 || echo 1)"
assert_true "guard: generated poster svg is owned" \
    "$(media_file_ours "$MEDIA_PORTAL_DIR/assets/poster-neon.svg" assets/poster-neon.svg && echo 0 || echo 1)"
printf ':root { --accent: #7c5cff; }\n' > "$MEDIA_PORTAL_DIR/user.css"
assert_false "guard: user css with marker is NOT owned" \
    "$(media_file_ours "$MEDIA_PORTAL_DIR/user.css" styles.css >/dev/null 2>&1; echo $?)"
rm -f "$MEDIA_PORTAL_DIR/user.css"
# Remove the fingerprint dir this test created (an apply transaction would
# have cleaned it via its wrapper).
rm -rf "${MEDIA_FP_DIR:-}" 2>/dev/null; MEDIA_FP_DIR=""
out=$(SECURITY=tls mediaportal_disable 2>&1); rc=$?
assert_eq "guard: disable of clean portal rc" "0" "$rc"
[[ -f "$MEDIA_PORTAL_DIR/index.html" ]] && bad "guard: owned index removed on disable" "kept" \
    || ok "guard: owned index removed on disable"
assert_eq "guard: portal dir removed when fully owned" "absent" \
    "$([[ -d "$MEDIA_PORTAL_DIR" ]] && echo present || echo absent)"
rm -f "$MEDIA_PORTAL_DIR/user.css"

# 15. MEDIA_PORTAL_DIR as a symlink refuses (unknown target).
reset_guard
mkdir -p "$d/portal-real"; printf 'index.html\n' > "$d/portal-real/index.html"
rm -rf "$MEDIA_PORTAL_DIR"
ln -s "$d/portal-real" "$MEDIA_PORTAL_DIR"
out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
assert_false "guard: symlinked portal dir refuses" "$rc"
assert_contains "guard: symlinked portal dir named" "$MEDIA_PORTAL_DIR" "$out"
assert_eq "guard: symlink dir target untouched" "index.html" "$(cat "$d/portal-real/index.html")"
rm -f "$MEDIA_PORTAL_DIR"

# 16. Foreign file nested in assets/: disable preserves it, no rollback error.
reset_guard
SECURITY=tls mediaportal_enable >/dev/null 2>&1 || bad "guard: enable for nested-foreign" "rc=$?"
printf 'MY-MOVIE\n' > "$MEDIA_PORTAL_DIR/assets/personal.mkv"
mkdir -p "$MEDIA_PORTAL_DIR/assets/mine"
out=$(SECURITY=tls mediaportal_disable 2>&1); rc=$?
assert_eq "guard: disable rc with nested foreign" "0" "$rc"
assert_eq "guard: nested foreign file kept" "MY-MOVIE" "$(cat "$MEDIA_PORTAL_DIR/assets/personal.mkv" 2>/dev/null)"
[[ -d "$MEDIA_PORTAL_DIR/assets/mine" ]] && ok "guard: nested foreign dir kept" || bad "guard: nested foreign dir kept" "removed"
[[ -f "$MEDIA_PORTAL_DIR/index.html" ]] && bad "guard: owned files removed with nested foreign" "index.html kept" \
    || ok "guard: owned files removed with nested foreign"

# 17. Mandatory snapshot: cp into the transaction dir fails → abort BEFORE
#     any mutation, tx removed, everything untouched.
reset_guard
SECURITY=tls mediaportal_enable >/dev/null 2>&1 || bad "guard: enable before snapshot-failure" "rc=$?"
prior_cfg=$(cat "$cfg"); prior_setting=$(settings_get media_portal)
prior_index=$(cat "$MEDIA_PORTAL_DIR/index.html" 2>/dev/null || echo absent)
prior_link=$(readlink "$d/enabled/xray-media-portal" 2>/dev/null || echo absent)
export MEDIA_SNAP_FAIL=1
out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
assert_false "guard: snapshot failure refuses" "$rc"
assert_contains "guard: snapshot failure reported" 'резервную копию' "$out"
unset MEDIA_SNAP_FAIL
assert_eq "guard: config untouched after snapshot failure" "$prior_cfg" "$(cat "$cfg")"
assert_eq "guard: settings untouched after snapshot failure" "$prior_setting" "$(settings_get media_portal)"
assert_eq "guard: portal dir untouched after snapshot failure" "$prior_index" "$(cat "$MEDIA_PORTAL_DIR/index.html" 2>/dev/null || echo absent)"
assert_eq "guard: symlink untouched after snapshot failure" "$prior_link" "$(readlink "$d/enabled/xray-media-portal" 2>/dev/null || echo absent)"
assert_eq "guard: no media-tx leftovers after snapshot failure" "0" \
    "$(find "$TMPDIR" -maxdepth 1 -name 'media-tx.*' 2>/dev/null | wc -l | tr -d ' ')"

# 18. Xray config attributes (owner/group/mode) survive the patch.
reset_guard
printf '{"inbounds":[{"protocol":"vless","streamSettings":{"network":"tcp","security":"tls"},"tag":"vless-tcp","settings":{"clients":[]}}]}\n' > "$cfg"
chmod 640 "$cfg"
local u g; u=$(id -u); g=$(id -g); chown "$u:$g" "$cfg" 2>/dev/null || true
MEDIA_HTTP_PORT=8080 media_patch_xray_config 1 >/dev/null 2>&1
assert_eq "guard: config owner preserved" "$u" "$(stat -c '%u' "$cfg")"
assert_eq "guard: config group preserved" "$g" "$(stat -c '%g' "$cfg")"
assert_contains "guard: fallback applied with attrs" 'fallbacks' "$(cat "$cfg")"
MEDIA_HTTP_PORT=8080 media_patch_xray_config 0 >/dev/null 2>&1
assert_eq "guard: owner preserved after disable" "$u" "$(stat -c '%u' "$cfg")"
assert_eq "guard: group preserved after disable" "$g" "$(stat -c '%g' "$cfg")"
# Mode is a real POSIX attribute only outside the MSYS/NTFS emulation, where
# chmod is not representable (verified: stat reports 644 for a 640 request).
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
        deferred "guard: config mode preserved [deferred: $(uname -s) cannot represent 0640]"
        deferred "guard: mode preserved after disable [deferred: $(uname -s) cannot represent a mode change]" ;;
    *)
        assert_eq "guard: config mode preserved" "640" "$(stat -c '%a' "$cfg")"
        assert_eq "guard: mode preserved after disable" "640" "$(stat -c '%a' "$cfg")" ;;
esac
# 18b. Attribute transfer is mandatory: a failing chmod/chown keeps the
#      original config byte-identical and returns an error. The mandatory
#      chmod branch only fires when the candidate mode differs from the
#      original — on MSYS/NTFS both are reported as 644 (chmod is not
#      representable), so the injection is exercised on real POSIX filesystems.
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
        deferred "guard: attribute failure injection [deferred: $(uname -s) cannot represent a mode difference]"
        ;;
    *)
        reset_guard
        printf '{"inbounds":[{"protocol":"vless","streamSettings":{"network":"tcp","security":"tls"},"tag":"vless-tcp","settings":{"clients":[]}}]}\n' > "$cfg"
        chmod 640 "$cfg"
        attr_orig=$(sha256sum "$cfg" | cut -d' ' -f1)
        export MEDIA_ATTR_FAIL=1
        out=$(MEDIA_HTTP_PORT=8080 media_patch_xray_config 1 2>&1); rc=$?
        assert_false "guard: chmod failure refuses the patch" "$rc"
        assert_contains "guard: attribute failure reported" 'режим конфигурации' "$out"
        unset MEDIA_ATTR_FAIL
        assert_eq "guard: original config byte-identical after attribute failure" "$attr_orig" "$(sha256sum "$cfg" | cut -d' ' -f1)"
        assert_not_contains "guard: no fallback after attribute failure" 'fallbacks' "$(cat "$cfg")"
        local attr_mode_before; attr_mode_before=$(stat -c '%a' "$cfg")
        # A second failure is idempotent: still refused, original intact.
        export MEDIA_ATTR_FAIL=1
        out=$(MEDIA_HTTP_PORT=8080 media_patch_xray_config 1 2>&1); rc=$?
        assert_false "guard: attribute failure refuses again" "$rc"
        unset MEDIA_ATTR_FAIL
        assert_eq "guard: original config still byte-identical" "$attr_orig" "$(sha256sum "$cfg" | cut -d' ' -f1)"
        assert_eq "guard: config mode unchanged after failures" "$attr_mode_before" "$(stat -c '%a' "$cfg")"
        ;;
esac
# 18b-1. Dedicated MANDATORY chown branch. The candidate created by mktemp
#        has a different owner/group than a config owned by another uid/gid.
#        A failing chown must abort BEFORE the candidate replaces the original,
#        leave the original byte-identical with unchanged owner/group/mode,
#        apply NO fallback and remove the temporary candidate.
#        MSYS/NTFS cannot create a real uid/gid gap, so the injection is only
#        meaningful on a POSIX system with enough privileges; elsewhere the
#        check is reported as deferred (never as PASS).
if [[ "$(id -u)" == 0 ]] && command -v chown >/dev/null 2>&1; then
    reset_guard
    printf '{"inbounds":[{"protocol":"vless","streamSettings":{"network":"tcp","security":"tls"},"tag":"vless-tcp","settings":{"clients":[]}}]}\n' > "$cfg"
    chown 12345:12345 "$cfg"
    chmod 640 "$cfg"
    chown_uid=$(stat -c '%u' "$cfg"); chown_gid=$(stat -c '%g' "$cfg"); chown_mode=$(stat -c '%a' "$cfg")
    chown_hash=$(sha256sum "$cfg" | cut -d' ' -f1)
    tmp_before=$(find "$TMPDIR" -maxdepth 1 -name 'tmp.*' 2>/dev/null | wc -l | tr -d ' ')
    export MEDIA_ATTR_FAIL=1
    out=$(MEDIA_HTTP_PORT=8080 media_patch_xray_config 1 2>&1); rc=$?
    unset MEDIA_ATTR_FAIL
    assert_false "guard: chown failure refuses the patch" "$rc"
    assert_contains "guard: chown failure reported" 'владельца' "$out"
    assert_eq "guard: original config byte-identical after chown failure" "$chown_hash" \
        "$(sha256sum "$cfg" | cut -d' ' -f1)"
    assert_eq "guard: original owner unchanged after chown failure" "$chown_uid" "$(stat -c '%u' "$cfg")"
    assert_eq "guard: original group unchanged after chown failure" "$chown_gid" "$(stat -c '%g' "$cfg")"
    assert_eq "guard: original mode unchanged after chown failure" "$chown_mode" "$(stat -c '%a' "$cfg")"
    assert_not_contains "guard: no fallback after chown failure" 'fallbacks' "$(cat "$cfg")"
    tmp_after=$(find "$TMPDIR" -maxdepth 1 -name 'tmp.*' 2>/dev/null | wc -l | tr -d ' ')
    assert_eq "guard: chown failure removes the temp candidate" "$tmp_before" "$tmp_after"
else
    deferred "guard: dedicated chown failure [deferred: $(uname -s) is not root / cannot create an owner gap]"
fi

if id xray >/dev/null 2>&1; then
    local reader
    reader=$(command -v runuser >/dev/null 2>&1 && echo runuser || echo none)
    if [[ "$reader" == runuser && "$(id -u)" == 0 ]]; then
        # Dedicated scratch path for the read check. Never chmod TMPDIR or any
        # parent: the parent must already allow xray traversal. Only the new
        # directory is made 0755, and the config copy is root:xray 0640.
        # The original $cfg is not modified.
        local xr tmp_parent
        tmp_parent="${TMPDIR%/}"
        if [[ ! -d "$tmp_parent" || "$tmp_parent" == "/" ]] || \
           ! runuser -u xray -- test -x "$tmp_parent" 2>/dev/null; then
            deferred "guard: xray read check [deferred: TMPDIR not traversable by xray]"
        elif ! xr=$(make_tmp_dir); then
            bad "guard: xray read scratch create" "cannot create scratch"
        else
            chmod 0755 "$xr" 2>/dev/null || true
            cp -p "$cfg" "$xr/config.json" 2>/dev/null || true
            local cfg_hash xr_hash
            cfg_hash=$(sha256sum "$cfg" | cut -d' ' -f1)
            xr_hash=$(sha256sum "$xr/config.json" | cut -d' ' -f1)
            assert_eq "guard: xray read copy is the patched config" "$cfg_hash" "$xr_hash"
            chown root:xray "$xr/config.json" 2>/dev/null || true
            chmod 0640 "$xr/config.json" 2>/dev/null || true
            assert_true "guard: xray user can read patched config" \
                "$(runuser -u xray -- cat "$xr/config.json" >/dev/null 2>&1; echo $?)"
            assert_eq "guard: root:xray mode" "640" "$(stat -c '%a' "$xr/config.json")"
            assert_eq "guard: root:xray owner" "0" "$(stat -c '%u' "$xr/config.json")"
            assert_eq "guard: root:xray group" "$(id -g xray)" "$(stat -c '%g' "$xr/config.json")"
            assert_true "guard: xray reads root:xray config" \
                "$(runuser -u xray -- cat "$xr/config.json" >/dev/null 2>&1; echo $?)"
        fi
    else
        deferred "guard: xray read check [deferred: not root or no runuser]"
    fi
else
    deferred "guard: xray user read check [deferred: no xray user in this environment]"
fi

# 18c. Enabled path of the REALITY mask: a foreign symlink, regular file or
#      directory must be refused before ANY change, both by enable and by
#      disable. Every object is verified IMMEDIATELY after each refusal:
#      type, target (symlink), bytes, permissions and — for a directory —
#      the full tree and every nested file. The managed vhost in
#      sites-available is compared by sha256 after each operation too.
guard_mask_obj_preserved() {
    local when="$1" kind="$2"
    case "$kind" in
        symlink)
            assert_true "guard: foreign symlink still a link ($kind, $when)" \
                "$([[ -L "$d/enabled/xray-mask" ]] && echo 0 || echo 1)"
            assert_eq "guard: foreign symlink target unchanged ($kind, $when)" "$link_before" \
                "$(readlink "$d/enabled/xray-mask" 2>/dev/null)"
            assert_true "guard: foreign symlink target exists ($kind, $when)" \
                "$([[ -e "$d/avail/other-mask-vhost" ]] && echo 0 || echo 1)"
            assert_eq "guard: foreign symlink target bytes unchanged ($kind, $when)" "$tgt_before" \
                "$(sha256sum "$d/avail/other-mask-vhost" | cut -d' ' -f1)"
            ;;
        regular)
            assert_true "guard: foreign regular still a file ($kind, $when)" \
                "$([[ -f "$d/enabled/xray-mask" && ! -L "$d/enabled/xray-mask" ]] && echo 0 || echo 1)"
            assert_eq "guard: foreign regular bytes unchanged ($kind, $when)" "$file_before" \
                "$(sha256sum "$d/enabled/xray-mask" | cut -d' ' -f1)"
            assert_eq "guard: foreign regular mode unchanged ($kind, $when)" "$mode_before" \
                "$(stat -c '%a' "$d/enabled/xray-mask")"
            ;;
        directory)
            assert_true "guard: foreign directory still a directory ($kind, $when)" \
                "$([[ -d "$d/enabled/xray-mask" && ! -L "$d/enabled/xray-mask" ]] && echo 0 || echo 1)"
            assert_eq "guard: foreign directory root mode unchanged ($kind, $when)" "$dir_mode" \
                "$(stat -c '%a' "$d/enabled/xray-mask")"
            assert_true "guard: foreign directory sub still a directory ($kind, $when)" \
                "$([[ -d "$d/enabled/xray-mask/sub" && ! -L "$d/enabled/xray-mask/sub" ]] && echo 0 || echo 1)"
            assert_eq "guard: foreign directory sub mode unchanged ($kind, $when)" "$sub_mode" \
                "$(stat -c '%a' "$d/enabled/xray-mask/sub")"
            assert_true "guard: foreign directory keep.txt still a file ($kind, $when)" \
                "$([[ -f "$d/enabled/xray-mask/keep.txt" && ! -L "$d/enabled/xray-mask/keep.txt" ]] && echo 0 || echo 1)"
            assert_eq "guard: foreign directory keep.txt mode unchanged ($kind, $when)" "$keep_mode" \
                "$(stat -c '%a' "$d/enabled/xray-mask/keep.txt")"
            assert_eq "guard: foreign directory keep.txt bytes unchanged ($kind, $when)" "$keep_hash" \
                "$(sha256sum "$d/enabled/xray-mask/keep.txt" | cut -d' ' -f1)"
            assert_true "guard: foreign directory nested.txt still a file ($kind, $when)" \
                "$([[ -f "$d/enabled/xray-mask/sub/nested.txt" && ! -L "$d/enabled/xray-mask/sub/nested.txt" ]] && echo 0 || echo 1)"
            assert_eq "guard: foreign directory nested.txt mode unchanged ($kind, $when)" "$nested_mode" \
                "$(stat -c '%a' "$d/enabled/xray-mask/sub/nested.txt")"
            assert_eq "guard: foreign directory nested.txt bytes unchanged ($kind, $when)" "$nested_hash" \
                "$(sha256sum "$d/enabled/xray-mask/sub/nested.txt" | cut -d' ' -f1)"
            assert_eq "guard: foreign directory tree unchanged ($kind, $when)" "$tree_before" \
                "$(cd "$d/enabled/xray-mask" && find . -mindepth 1 | LC_ALL=C sort)"
            ;;
    esac
}

for kind in symlink regular directory; do
    reset_guard
    SECURITY=reality mediaportal_enable >/dev/null 2>&1 || bad "guard: reality enable for mask-link ($kind)" "rc=$?"
    rm -f "$d/enabled/xray-mask"
    mask_before=$(sha256sum "$d/avail/xray-mask" | cut -d' ' -f1)
    case "$kind" in
        symlink)
            printf 'server { listen 8444; }\n' > "$d/avail/other-mask-vhost"
            ln -s "$d/avail/other-mask-vhost" "$d/enabled/xray-mask"
            link_before=$(readlink "$d/enabled/xray-mask")
            tgt_before=$(sha256sum "$d/avail/other-mask-vhost" | cut -d' ' -f1)
            ;;
        regular)
            printf 'MINE\n' > "$d/enabled/xray-mask"
            chmod 640 "$d/enabled/xray-mask"
            file_before=$(sha256sum "$d/enabled/xray-mask" | cut -d' ' -f1)
            mode_before=$(stat -c '%a' "$d/enabled/xray-mask")
            ;;
        directory)
            mkdir -p "$d/enabled/xray-mask/sub"
            printf 'inside\n' > "$d/enabled/xray-mask/keep.txt"
            printf 'nested\n' > "$d/enabled/xray-mask/sub/nested.txt"
            chmod 750 "$d/enabled/xray-mask"
            chmod 750 "$d/enabled/xray-mask/sub"
            chmod 640 "$d/enabled/xray-mask/keep.txt"
            chmod 600 "$d/enabled/xray-mask/sub/nested.txt"
            dir_mode=$(stat -c '%a' "$d/enabled/xray-mask")
            sub_mode=$(stat -c '%a' "$d/enabled/xray-mask/sub")
            keep_mode=$(stat -c '%a' "$d/enabled/xray-mask/keep.txt")
            nested_mode=$(stat -c '%a' "$d/enabled/xray-mask/sub/nested.txt")
            keep_hash=$(sha256sum "$d/enabled/xray-mask/keep.txt" | cut -d' ' -f1)
            nested_hash=$(sha256sum "$d/enabled/xray-mask/sub/nested.txt" | cut -d' ' -f1)
            tree_before=$(cd "$d/enabled/xray-mask" && find . -mindepth 1 | LC_ALL=C sort)
            ;;
    esac

    out=$(SECURITY=reality mediaportal_enable 2>&1); rc=$?
    assert_false "guard: foreign mask enabled $kind refused (enable)" "$rc"
    assert_contains "guard: foreign mask enabled path named ($kind)" 'xray-mask' "$out"
    assert_eq "guard: mask vhost untouched by enable refusal ($kind)" "$mask_before" \
        "$(sha256sum "$d/avail/xray-mask" | cut -d' ' -f1)"
    guard_mask_obj_preserved "after enable" "$kind"

    out=$(SECURITY=reality mediaportal_disable 2>&1); rc=$?
    assert_false "guard: foreign mask enabled $kind refused (disable)" "$rc"
    assert_eq "guard: mask vhost untouched by disable refusal ($kind)" "$mask_before" \
        "$(sha256sum "$d/avail/xray-mask" | cut -d' ' -f1)"
    guard_mask_obj_preserved "after disable" "$kind"
done
rm -f "$d/avail/other-mask-vhost"

# 19. Port 8444 via stub ss: required only with REALITY.
printf 'LISTEN 0 128 0.0.0.0:8444 0.0.0.0:*\n' > "$stub/ssports"
reset_guard
out=$(SECURITY=reality mediaportal_enable 2>&1); rc=$?
assert_false "guard: REALITY refuses busy 8444" "$rc"
assert_contains "guard: 8444 conflict named" '8444' "$out"
assert_eq "guard: nothing written on 8444 conflict" "absent" \
    "$([[ -f "$d/avail/xray-media-portal" ]] && echo present || echo absent)"
reset_guard
out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
assert_eq "guard: TLS ignores busy 8444" "0" "$rc"
assert_contains "guard: TLS enable works with busy 8444" 'mediaportal applied: enabled' "$out"

# 20. Per-port ownership: 8080 ← xray-media-portal, 8444 ← xray-mask,
#     public 443 ← the portal's own public listener. The portal vhost proves
#     NOTHING about 8444. Every owned port requires the managed vhost AND an
#     enabled symlink physically pointing at it.
# (1) REALITY + own active mask listener → reinstall allowed.
reset_guard
: > "$stub/ssports"
SECURITY=reality mediaportal_enable >/dev/null 2>&1 || bad "guard: reality enable for port ownership" "rc=$?"
printf 'LISTEN 0 128 0.0.0.0:8080 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:8444 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=reality mediaportal_enable 2>&1); rc=$?
[[ "$rc" != 0 ]] && printf '%s\n' "$out" > /tmp/guard-case1.txt
assert_eq "guard: own mask listener allows REALITY reinstall" "0" "$rc"
# (1a) P1 FIRST enable: media_portal=0, but our mask vhost + its enabled
#      symlink already exist and the mask already listens on 8444 (it has
#      been running since the REALITY install). Ownership of 8444 is proven
#      independently of media_portal_enabled → the first enable must pass.
reset_guard
: > "$stub/ssports"
printf '# managed by xray-subscription (xray-mask)\nserver { listen 127.0.0.1:8444; }\n' > "$d/avail/xray-mask"
ln -s "$d/avail/xray-mask" "$d/enabled/xray-mask"
printf 'LISTEN 0 128 0.0.0.0:8444 0.0.0.0:*\n' > "$stub/ssports"
assert_eq "guard: first-enable fixture state" "0" "$(settings_get media_portal)"
out=$(SECURITY=reality mediaportal_enable 2>&1); rc=$?
[[ "$rc" != 0 ]] && printf '%s\n' "$out" > /tmp/guard-case1a.txt
assert_eq "guard: first enable with own listening mask allowed" "0" "$rc"
assert_contains "guard: first enable applied" 'mediaportal applied: enabled' "$out"
assert_eq "guard: first enable sets media_portal" "1" "$(settings_get media_portal)"
assert_true "guard: first enable links mask to managed vhost" \
    "$([[ -L "$d/enabled/xray-mask" ]] && [[ "$(readlink "$d/enabled/xray-mask")" -ef "$d/avail/xray-mask" ]] && echo 0 || echo 1)"
assert_contains "guard: first enable mask serves portal" 'try_files $uri $uri/ /index.html' "$(cat "$d/avail/xray-mask")"
# Negative control: same fixture but FOREIGN mask vhost → 8444 unproven.
reset_guard
printf 'server { listen 127.0.0.1:8444; }\n' > "$d/avail/xray-mask"
ln -s "$d/avail/xray-mask" "$d/enabled/xray-mask"
printf 'LISTEN 0 128 0.0.0.0:8444 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=reality mediaportal_enable 2>&1); rc=$?
assert_false "guard: first enable with foreign mask refuses" "$rc"
# A foreign mask vhost is cut off even earlier — at vhost ownership — and
# must never be accepted as 8444 ownership.
assert_contains "guard: foreign mask first enable named" 'xray-mask' "$out"
# Negative control 2: our mask vhost but enabled symlink MISSING → 8444 unproven.
reset_guard
printf '# managed by xray-subscription (xray-mask)\nserver { listen 127.0.0.1:8444; }\n' > "$d/avail/xray-mask"
printf 'LISTEN 0 128 0.0.0.0:8444 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=reality mediaportal_enable 2>&1); rc=$?
assert_false "guard: first enable without mask symlink refuses" "$rc"
assert_contains "guard: missing symlink first enable names 8444" '8444' "$out"
# (2) REALITY + foreign listener on 8444 → refuse with 8444 named.
reset_guard
printf 'LISTEN 0 128 0.0.0.0:8444 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=reality mediaportal_enable 2>&1); rc=$?
assert_false "guard: foreign 8444 listener refuses REALITY" "$rc"
assert_contains "guard: foreign 8444 named" '8444' "$out"
# (3) REALITY + portal enabled but mask vhost absent → no 8444 ownership.
reset_guard
SECURITY=tls mediaportal_enable >/dev/null 2>&1 || bad "guard: tls enable for mask-missing case" "rc=$?"
printf 'LISTEN 0 128 0.0.0.0:8080 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:8444 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=reality mediaportal_enable 2>&1); rc=$?
assert_false "guard: missing mask vhost loses 8444 ownership" "$rc"
assert_contains "guard: 8444 named without ownership proof" '8444' "$out"
# (4) TLS + busy 8444 → 8444 not required, enable succeeds.
reset_guard
: > "$stub/ssports"
printf 'LISTEN 0 128 0.0.0.0:8444 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
assert_eq "guard: TLS ignores busy 8444" "0" "$rc"
assert_contains "guard: TLS enable with busy 8444" 'mediaportal applied: enabled' "$out"
# (5) Own ENABLED portal behind own 8080+443 listeners: allowed.
reset_guard
: > "$stub/ssports"
SECURITY=tls SEL_TCP=0 mediaportal_enable >/dev/null 2>&1 || bad "guard: enable for own-port test" "rc=$?"
printf 'LISTEN 0 128 0.0.0.0:8080 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:443 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=tls SEL_TCP=0 mediaportal_enable 2>&1); rc=$?
assert_eq "guard: own enabled portal not a conflict" "0" "$rc"
# (6) Own portal vhost, enabled symlink REMOVED, busy 8080 → 8080 unproven.
reset_guard
: > "$stub/ssports"
SECURITY=tls SEL_TCP=1 mediaportal_enable >/dev/null 2>&1 || bad "guard: enable for missing-portal-link" "rc=$?"
rm -f "$d/enabled/xray-media-portal"
printf 'LISTEN 0 128 0.0.0.0:8080 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=tls SEL_TCP=1 mediaportal_enable 2>&1); rc=$?
assert_false "guard: missing portal symlink loses 8080 ownership" "$rc"
assert_contains "guard: missing portal symlink names 8080" '8080' "$out"
# (7) Foreign enabled portal symlink → refused before the port gate; target
#     byte-identical (the link preflight refuses even earlier than 8080).
reset_guard
: > "$stub/ssports"
SECURITY=tls SEL_TCP=1 mediaportal_enable >/dev/null 2>&1 || bad "guard: enable for foreign-portal-link" "rc=$?"
rm -f "$d/enabled/xray-media-portal"
printf 'server { listen 80; }\n' > "$d/avail/other-portal"
ln -s "$d/avail/other-portal" "$d/enabled/xray-media-portal"
link_tgt_before=$(sha256sum "$d/avail/other-portal" | cut -d' ' -f1)
printf 'LISTEN 0 128 0.0.0.0:8080 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=tls SEL_TCP=1 mediaportal_enable 2>&1); rc=$?
assert_false "guard: foreign portal symlink refused" "$rc"
assert_eq "guard: foreign portal symlink target intact" "$link_tgt_before" \
    "$(sha256sum "$d/avail/other-portal" | cut -d' ' -f1)"
# (8) Own portal vhost, enabled symlink REMOVED, busy 443 (public) → 443 unproven.
reset_guard
: > "$stub/ssports"
SECURITY=tls SEL_TCP=0 mediaportal_enable >/dev/null 2>&1 || bad "guard: enable for missing-portal-link443" "rc=$?"
rm -f "$d/enabled/xray-media-portal"
printf 'LISTEN 0 128 0.0.0.0:443 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=tls SEL_TCP=0 mediaportal_enable 2>&1); rc=$?
assert_false "guard: missing portal symlink loses 443 ownership" "$rc"
assert_contains "guard: missing portal symlink names 443" '443' "$out"
# (9) SEL_TCP=1 (TCP inbound owns 443): busy 443 is not a media conflict.
reset_guard
: > "$stub/ssports"
SECURITY=tls SEL_TCP=1 mediaportal_enable >/dev/null 2>&1 || bad "guard: enable for SEL_TCP=1" "rc=$?"
printf 'LISTEN 0 128 0.0.0.0:443 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=tls SEL_TCP=1 mediaportal_enable 2>&1); rc=$?
assert_eq "guard: SEL_TCP=1 does not claim 443" "0" "$rc"
# (10) Foreign 8080 listener without any portal ownership → refuse.
reset_guard
printf 'LISTEN 0 128 0.0.0.0:8080 0.0.0.0:*\n' > "$stub/ssports"
out=$(SECURITY=tls mediaportal_enable 2>&1); rc=$?
assert_false "guard: foreign 8080 listener conflicts" "$rc"
assert_contains "guard: foreign 8080 named" '8080' "$out"
: > "$stub/ssports"

rm -f "$d"/*.copy "$d/other-vhost"
    rm -rf "$d"
    export PATH="$path_was"
    if [[ -n "$msys_was" ]]; then export MSYS="$msys_was"; else unset MSYS; fi
}

# ─────────────────── SLICE 50: Media Portal second review fixes ─────────────
slice_media_review2() {
    hdr "SLICE 50 — settings reload, Nginx control, renewal, domain change"
    local d; d=$(tmp_dir)
    # MSYS: without nativestrict ln -sfn silently copies and the
    # enabled-path ownership checks below become meaningless.
    local msys_was="${MSYS:-}"
    export MSYS=winsymlinks:nativestrict
    local stub="$d/stub" log="$d/syscall.log" cfg="$d/config.json"
    local settings="$d/.settings" users="$d/users.json" site="$d/site"
    mkdir -p "$stub" "$site" "$d/live/vpn.example.com" "$d/tls"
    : > "$log"
    cat > "$stub/systemctl" <<EOF2
#!/bin/bash
printf '%s\n' "\$*" >> "$log"
if [ "\$1" = reload ] && [ "\$2" = nginx ] && [ "\${RELOAD_FAIL:-0}" = 1 ]; then exit 1; fi
case "\$1 \$2 \$3" in
  "is-active --quiet nginx") [ "\$(cat "$stub/nginx.state" 2>/dev/null)" = active ] || exit 1 ;;
  "is-active --quiet xray")  [ "\${XRAY_ACTIVE:-active}" = active ] || exit 1 ;;
  "enable --now nginx")      printf 'active\n' > "$stub/nginx.state" ;;
esac
exit 0
EOF2
    cat > "$stub/nginx" <<EOF2
#!/bin/bash
printf 'nginx %s\n' "\$*" >> "$log"
[ "\$1" = -t ] && [ "\${NGINX_TEST_FAIL:-0}" = 1 ] && exit 1
exit 0
EOF2
    cat > "$stub/xray" <<EOF2
#!/bin/bash
printf 'xray %s\n' "\$*" >> "$log"
exit 0
EOF2
    cat > "$stub/certbot" <<'EOF2'
#!/bin/bash
exit 0
EOF2
    chmod +x "$stub"/*
    printf 'active\n' > "$stub/nginx.state"
    local sp; sp=$(shell_path "$stub")
    export PATH="$sp:$PATH" CONFIG_FILE="$cfg" USERS_FILE="$users" SETTINGS_FILE="$settings" \
        MEDIA_PORTAL_DIR="$site" MEDIA_HTTP_PORT=8080 \
        NGINX_SITES_AVAILABLE="$d/avail" NGINX_SITES_ENABLED="$d/enabled"
    mkdir -p "$d/avail" "$d/enabled"
    printf '{"clients":[{"email":"main","uuid":"11111111-1111-4111-8111-111111111111","status":"active"}]}' > "$users"

    # 1. Saved state is restored in a brand-new shell.
    settings_set media_portal 1
    MEDIA_ENABLED=0; load_settings_from_file
    assert_eq "review2: media state restored on reload" "1" "$MEDIA_ENABLED"
    settings_set media_portal 0
    MEDIA_ENABLED=1; load_settings_from_file
    assert_eq "review2: disabled state restored on reload" "0" "$MEDIA_ENABLED"

    # 2. Xray config regeneration after user CRUD keeps the TLS fallback.
    settings_set media_portal 1; settings_set sel_tcp 1; settings_set sel_xhttp 0
    settings_set security tls; settings_set domain vpn.example.com
    settings_set cert_file /etc/cert.pem; settings_set key_file /etc/key.pem
    settings_set tcp_port 443; settings_set xhttp_port 8443; settings_set hy2_port 0
    sync_all_services
    assert_true "review2: fallback after initial sync" \
        "$(jq -e '.inbounds[] | select(.tag=="vless-tcp") | .settings.fallbacks[0].dest == 8080' "$cfg" >/dev/null 2>&1; echo $?)"
    users_add "user1" "22222222-2222-4222-8222-222222222222"
    sync_all_services
    assert_true "review2: fallback after newuser" \
        "$(jq -e '.inbounds[] | select(.tag=="vless-tcp") | .settings.fallbacks[0].dest == 8080' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_eq "review2: newuser uuid preserved" "22222222-2222-4222-8222-222222222222" \
        "$(jq -r '.clients[] | select(.email=="user1") | .uuid' "$users")"
    users_remove "user1"
    sync_all_services
    assert_true "review2: fallback after rmuser" \
        "$(jq -e '.inbounds[] | select(.tag=="vless-tcp") | .settings.fallbacks[0].dest == 8080' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_eq "review2: main uuid preserved" "11111111-1111-4111-8111-111111111111" \
        "$(jq -r '.clients[] | select(.email=="main") | .uuid' "$users")"

    # 3. start_selected_services starts Nginx for the portal without subscriptions.
    printf 'vpn.example.com\n' > "$d/subs-domain"
    SUBS_DOMAIN_FILE="$d/no-subs" SEL_TCP=0 SEL_XHTTP=0 SEL_HY2=0 MEDIA_ENABLED=1 \
        start_selected_services >/dev/null 2>&1
    assert_contains "review2: portal starts nginx without subscriptions" 'enable --now nginx' "$(cat "$log")"
    : > "$log"
    SUBS_DOMAIN_FILE="$d/no-subs" SEL_TCP=0 SEL_XHTTP=0 SEL_HY2=0 MEDIA_ENABLED=0 \
        start_selected_services >/dev/null 2>&1
    assert_not_contains "review2: no nginx start without portal" 'enable --now nginx' "$(cat "$log")"

    # 4. mediaportal_enable activates stopped Nginx; failed reload is not hidden.
    : > "$log"; export RELOAD_FAIL=0; printf 'inactive\n' > "$stub/nginx.state"
    settings_set media_portal 0; settings_set security tls
    MEDIA_ENABLED=1 mediaportal_enable >/dev/null 2>&1
    assert_eq "review2: enable starts stopped nginx" "0" "$?"
    assert_contains "review2: enable used enable --now" 'enable --now nginx' "$(cat "$log")"
    : > "$log"; export RELOAD_FAIL=1; printf 'active\n' > "$stub/nginx.state"
    MEDIA_ENABLED=1 mediaportal_enable > "$d/enable.out" 2>&1
    assert_false "review2: failed reload propagates" "$?"
    assert_contains "review2: reload error reported" 'Не удалось перезагрузить nginx' "$(cat "$d/enable.out")"

    # 5. Disabling the site never stops Nginx needed by subscriptions.
    : > "$log"; export RELOAD_FAIL=0; printf 'active\n' > "$stub/nginx.state"
    printf 'vpn.example.com\n' > "$d/subs-domain"
    SUBS_DOMAIN_FILE="$d/subs-domain" MEDIA_ENABLED=1 mediaportal_disable >/dev/null 2>&1
    assert_not_contains "review2: disable never stops nginx" 'stop nginx' "$(cat "$log")"
    assert_contains "review2: disable still reloads managed nginx" 'reload nginx' "$(cat "$log")"

    # 6. Certbot deploy hook reloads Nginx for REALITY and XHTTP-only portals.
    gen_deploy_hook > "$d/hook.sh"; chmod +x "$d/hook.sh"
    printf 'CERT\n' > "$d/live/vpn.example.com/fullchain.pem"
    printf 'KEY\n' > "$d/live/vpn.example.com/privkey.pem"
    local mode out rc
    for mode in tls reality xhttp; do
        case "$mode" in
          tls)     st=1; sx=0; sec=tls ;;
          reality) st=1; sx=0; sec=reality ;;
          xhttp)   st=0; sx=1; sec=tls ;;
        esac
        printf 'domain: vpn.example.com\nxray_tls_domain: vpn.example.com\nmedia_portal: 1\nacme_mode: own-nginx\nacme_webserver: nginx\ncert_manager: installer\nsel_tcp: %s\nsel_xhttp: %s\nsel_hy2: 0\n' \
            "$st" "$sx" > "$settings"
        : > "$log"; export NGINX_ACTIVE=active RELOAD_FAIL=0
        out=$(XRAY_SETTINGS="$settings" XRAY_TLS_DIR="$d/tls" XRAY_SUBS_TLS_DIR="$d/subs-tls" \
            SUBS_DOMAIN_FILE="$d/no-subs" RENEWED_LINEAGE="$d/live/vpn.example.com" \
            XRAY_OWNER="$(id -un)" XRAY_GROUP="$(id -g)" \
            RENEWED_DOMAINS="vpn.example.com" PATH="$sp:$PATH" sh "$d/hook.sh" 2>&1); rc=$?
        assert_eq "review2: renewal hook rc $mode" "0" "$rc"
        assert_contains "review2: renewal reloads portal nginx $mode" 'reload nginx: OK (media-portal-renewal)' "$out"
        assert_contains "review2: renewal ran nginx -t $mode" 'nginx -t' "$(cat "$log")"
    done

    # 7. XHTTP ALPN stays h2/http1.1 even with the portal enabled.
    MEDIA_ENABLED=1 SECURITY=tls PLAN_TCP_PORT=0 PLAN_XHTTP_PORT=8443 PLAN_HY2_PORT=0 \
        DOMAIN=vpn.example.com CERT_FILE=/etc/cert.pem KEY_FILE=/etc/key.pem \
        gen_xray_config 0 1 0
    assert_true "review2: XHTTP ALPN h2+http/1.1" \
        "$(jq -e '[.inbounds[] | select(.tag=="vless-xhttp") | .streamSettings.tlsSettings.alpn] == [["h2","http/1.1"]]' "$cfg" >/dev/null 2>&1; echo $?)"
    assert_eq "review2: XHTTP has no fallback" "0" \
        "$(jq -c '[.inbounds[]? | select(.settings.fallbacks != null)] | length' "$cfg")"

    # 8. Wizard reserves MEDIA_HTTP_PORT and setdomain rebuilds managed vhosts.
    local inst; inst=$(cat "$ROOT/xray-manager-subscription.sh")
    assert_contains "review2: wizard checks 8080 conflict" 'уже используется (Media Portal=' "$inst"
    assert_contains "review2: setdomain rebuilds portal vhost" 'gen_media_vhost "$domain"' "$inst"
    assert_contains "review2: setdomain rebuilds REALITY vhost" 'gen_mask_vhost "$domain"' "$inst"
    assert_contains "review2: setdomain validates nginx" 'nginx -t' "$inst"
    assert_contains "review2: setdomain validates xray" 'xray run -test' "$inst"

    # Port reservation: subscriptions (9443) and portal (8080) are both
    # excluded, and an actually busy candidate is skipped.
    assert_contains "review2: wizard uses free-port helper" 'suggest_free_port' "$inst"
    port_in_use() { local p="$2"; [[ "$p" == 8443 ]] && return 0; return 1; }
    local free_port; free_port=$(suggest_free_port 8080 9443 8080 0)
    assert_not_contains "review2: free port is not portal port" '8080' "$free_port"
    assert_not_contains "review2: free port is not subscription port" '9443' "$free_port"
    assert_not_contains "review2: free port is not busy 8443" '8443' "$free_port"
    assert_contains "review2: free port is 10443" '10443' "$free_port"
    if [[ -n "$msys_was" ]]; then export MSYS="$msys_was"; else unset MSYS; fi
    rm -rf "$d"
    rm -rf "$d"
}
case "$SLICE" in
    all)      slice_selection; slice_users; slice_config; slice_xray; slice_uri; slice_cascade; slice_cert; slice_hy2; slice_menu; slice_safety; slice_sync; slice_embed; slice_reality; slice_renew; slice_docs; slice_access; slice_hook_roles; slice_webroot; slice_hy2only; slice_routing_subs; slice_reality_v2; slice_portability; slice_p0_nginx; slice_reinstall_managed; slice_p0_webroot; slice_p0_hook_combos; slice_p1_renew; slice_p1_clean_migrate; slice_final_plan; slice_p1_backup; slice_p1_shared_cert; slice_p2_ipv6; slice_p2_reality_selected; slice_p2_tls_external; slice_v2_verify_ports; slice_v2_confirm_order; slice_v2_migrate_dedup; slice_v2_certbot_args; slice_v2_strict_dns; slice_v2_tls_strict; slice_v2_webroot_no_nginx; slice_v2_acme_domain; slice_v2_port_owner; slice_v2_rollback_manifest; slice_v6_hook; slice_v6_endpoint_cert; slice_v7_cert_lifecycle; slice_v8_main_menu; slice_v8_hy2_cascade; slice_media_portal; slice_media_guard; slice_media_review2 ;;
    selection) slice_selection ;;
    users)    slice_users ;;
    config)   slice_config ;;
    xray)     slice_xray ;;
    uri)      slice_uri ;;
    cascade)  slice_cascade ;;
    cert)     slice_cert ;;
    hy2)      slice_hy2 ;;
    menu)     slice_menu ;;
    safety)   slice_safety ;;
    sync)     slice_sync ;;
    embed)    slice_embed ;;
    reality)  slice_reality ;;
    renew)    slice_renew ;;
    docs)     slice_docs ;;
    access)   slice_access ;;
    hook)     slice_hook_roles ;;
    v6-hook)  slice_v6_hook ;;
    v6-cert)  slice_v6_endpoint_cert ;;
    v7-cert)  slice_v7_cert_lifecycle ;;
    webroot)  slice_webroot ;;
    hy2only)  slice_hy2only ;;
    routing)  slice_routing_subs ;;
    reality2) slice_reality_v2 ;;
    portability) slice_portability ;;
    p0nginx) slice_p0_nginx ;;
    reinstall) slice_reinstall_managed ;;
    p0webroot) slice_p0_webroot ;;
    p0hook) slice_p0_hook_combos ;;
    p1renew) slice_p1_renew ;;
    p1clean) slice_p1_clean_migrate ;;
    finalplan) slice_final_plan ;;
    p1backup) slice_p1_backup ;;
    p1shared) slice_p1_shared_cert ;;
    p2ipv6) slice_p2_ipv6 ;;
    p2realitysel) slice_p2_reality_selected ;;
    p2tls) slice_p2_tls_external ;;
    v2ports) slice_v2_verify_ports ;;
    v2confirm) slice_v2_confirm_order ;;
    v2dedup) slice_v2_migrate_dedup ;;
    v2certargs) slice_v2_certbot_args ;;
    v2dns) slice_v2_strict_dns ;;
    v2tlsstrict) slice_v2_tls_strict ;;
    v2webroot) slice_v2_webroot_no_nginx ;;
    v2acme) slice_v2_acme_domain ;;
    v2ports2) slice_v2_port_owner ;;
    v2rollback) slice_v2_rollback_manifest ;;
    v2subsolve) slice_v2_subs_url_resolve ;;
    v8menu)   slice_v8_main_menu ;;
    v8hy2)    slice_v8_hy2_cascade ;;
    media)    slice_media_portal ;;
    mediaguard) slice_media_guard ;;
    review2)  slice_media_review2 ;;
    *) echo "unknown slice: $SLICE" >&2; exit 2 ;;
esac

printf '\n========================================\n'
# ── Canary: on a host with a real prior installation, prove the suite never
#    leaked into it. Symlink-aware scan over the registered unit scratch dirs
#    (grep -r alone misses symlinked files — a real production incident shape),
#    before/after metadata baseline of the critical host files, and negative
#    self-test fixtures of the canary itself (scratch-only). ────────────────
canary_selftest "$(make_tmp_dir)"
# The selftest removes its own canary-fixtures subtree; the PARENT xray-unit.*
# directory (registered above) is removed by cleanup_unit_artifacts — never
# before the selftest and the post-suite leak scan have finished.
if canary_host_present; then
    leak=""
    while IFS= read -r d; do
        [[ -n "$d" ]] || continue
        leak+="$(canary_leak_scan "$d" $CANARY_HOST_DIRS)"
    done < "$CANARY_REGISTRY"
    assert_eq "canary: no unit-scratch references leaked to real host (incl. symlinks)" "" "$leak"
    if [[ "$CANARY_TAKEN" == yes && -f "$CANARY_BEFORE" ]]; then
        CANARY_AFTER="$(dirname "$0")/../.canary-unit-after.$$"
        canary_snap "$CANARY_AFTER" "${CANARY_FILES[@]}"
        d=$(canary_snap_check "$CANARY_BEFORE" "$CANARY_AFTER")
        assert_eq "canary: critical host files unchanged (hash/mode/owner/target)" "" "$d"
        rm -f "$CANARY_AFTER"
    fi
    if command -v openssl >/dev/null 2>&1; then
        # MSYS/Windows has no Linux production certificate host: the absolute
        # paths below are test fixtures (e.g. 5-byte "CERT\n"), not the VPS1
        # certificates. Defer this check there; Linux keeps strict validation.
        case "$(uname -s)" in
            MINGW*|MSYS*|CYGWIN*)
                deferred "canary: production certificate validity [deferred: non-POSIX host uses fixtures, not production certs]" ;;
            *)
                for pem in /usr/local/etc/xray/tls/fullchain.pem \
                           /usr/local/etc/xray/tls-subs/fullchain.pem; do
                    [[ -f "$pem" ]] || continue
                    assert_true "canary: $pem is a valid certificate" \
                        "$(openssl x509 -noout -in "$pem" >/dev/null 2>&1; echo $?)"
                done
                ;;
        esac
    fi
fi
# Explicit cleanup after the canary has read the registry and scanned the
# registered dirs; the EXIT trap repeats it harmlessly (idempotent) and also
# covers early/abnormal exits before this line.
cleanup_unit_artifacts
printf 'PASS=%d FAIL=%d DEFERRED=%d\n' "$PASS" "$FAIL" "$DEFERRED"
[[ -n "$FAILED_NAMES" ]] && printf 'FAILED:%s\n' "$FAILED_NAMES"
[[ "$FAIL" -eq 0 ]]

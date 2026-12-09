#!/usr/bin/env bash
# Full integration tests for run_install_wizard() in xray-manager-subscription.sh.
# Linux-only: the installer requires Ubuntu/Debian and /etc/os-release.
# CI runs this on ubuntu-24.04. No scenario is skipped.
set -uo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
INSTALLER="$REPO/xray-manager-subscription.sh"
CORE="$REPO/xray-core.sh"
# Load core helpers used by fixtures (write_media_portal_files/gen_media_vhost).
# No top-level dispatcher here; suite helpers below override same-named helpers.
# shellcheck source=xray-core.sh
source "$CORE"
JQ=${JQ:-jq}
PASS=0; FAIL=0; FAILED=()
ok() { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$PASS" "$1"; }
bad() {
    FAIL=$((FAIL + 1)); FAILED+=("$1")
    printf 'not ok %d - %s\n' "$((PASS + FAIL))" "$1"
    [[ $# -gt 1 ]] && printf '     %s\n' "$2"
    return 0
}
assert_eq() { [[ "$1" == "$2" ]] && ok "$3" || bad "$3" "expected [$2], got [$1]"; }
assert_ne() { [[ "$1" != "$2" ]] && ok "$3" || bad "$3" "values must differ, both [$1]"; }
assert_contains() { grep -Fq -- "$2" "$1" && ok "$3" || bad "$3" "missing [$2] in $1"; }
assert_file_eq() { cmp -s "$1" "$2" && ok "$3" || bad "$3" "$1 differs from $2"; }
assert_file_contains() { grep -Fq -- "$2" "$1" && ok "$3" || bad "$3" "$1 missing [$2]"; }
assert_json_eq() { "$JQ" -e "$2" "$1" >/dev/null 2>&1 && ok "$3" || bad "$3" "jq assertion failed: $2 on $1"; }
inbound_count() { "$JQ" -r --arg t "$1" '[.inbounds[]? | select(.tag==$t)] | length' "$2" 2>/dev/null; }
settings_get() { awk -F': ' -v k="$1" '$1==k {sub(/^[^:]*: /,""); print; exit}' "$2" 2>/dev/null; }
assert_no_service_disable() {
    if grep -qE 'disable --now (xray|hysteria-server)( |$)' "$TEST_LOG" 2>/dev/null; then
        bad "$1" "found: $(grep -E 'disable --now (xray|hysteria-server)( |$)' "$TEST_LOG" | head -3)"
    else ok "$1"; fi
}

if [[ "$(uname -s)" != "Linux" ]]; then
    printf 'FATAL: this suite is Linux-only (installer requires /etc/os-release and Linux tools).\n' >&2; exit 1
fi
for c in jq openssl curl python3 awk sed grep cmp tar; do
    command -v "$c" >/dev/null 2>&1 || { printf 'FATAL: required command not found: %s\n' "$c" >&2; exit 1; }
done
if [[ $EUID -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 || { printf 'FATAL: sudo is required to run the wizard as root.\n' >&2; exit 1; }
fi
# CI creates these via the "Create xray user/group" step. The isolated suite
# must never create real accounts: its groupadd/useradd stubs fail hard.
if ! getent group xray >/dev/null 2>&1 || ! id -u xray >/dev/null 2>&1; then
    printf 'FATAL: wizard suite requires a pre-created xray group and user.\n' >&2
    printf 'FATAL: CI must run the "Create xray user/group" step before this suite.\n' >&2
    exit 1
fi
ok "xray user/group precondition"
[[ -x "$INSTALLER" ]] || chmod +x "$INSTALLER"
python3 - "$INSTALLER" "$CORE" <<'PY' || { printf 'FATAL: embedded core out of sync with xray-core.sh\n' >&2; exit 1; }
import sys
from pathlib import Path
s = Path(sys.argv[1]).read_text(); cur = Path(sys.argv[2]).read_text()
marker = "cat > \"$1\" <<'XRAY_CORE_EOF'"
start = s.index(marker) + len(marker); start = s.index('\n', start) + 1
end = s.index("\nXRAY_CORE_EOF", start)
sys.exit(0 if s[start:end].replace('\r\n','\n').rstrip('\n') == cur.replace('\r\n','\n').rstrip('\n') else 1)
PY

WORK_ROOT="${TMPDIR:-/tmp}"
WORK=$(mktemp -d "$WORK_ROOT/xw-wizard.XXXXXX")
cleanup_work() {
    local rc=$?
    trap - EXIT
    if ! rm -rf "$WORK"; then
        printf 'FATAL: cannot remove WORK %s\n' "$WORK" >&2
        exit 1
    fi
    return "$rc"
}
trap cleanup_work EXIT

# A new wizard run must reset a stale webroot left by a previous run and use the
# production default when the caller provided no override. All files stay in $WORK.
check_acme_state_reset_and_default() {
    local d="$WORK/acme-default-check"
    rm -rf "$d"; mkdir -p "$d"
    (
        unset ACME_WEBROOT
        export XRAY_ETC="$d" SETTINGS_FILE="$d/no-settings" \
               NGINX_SITES_AVAILABLE="$d/avail" NGINX_SITES_ENABLED="$d/enab"
        # shellcheck source=xray-core.sh
        source "$CORE"
        have() { [[ "$1" == nginx ]]; }
        systemctl() { return 3; }
        port_in_use() { return 1; }
        [[ "$ACME_WEBROOT_DEFAULT" == /var/www/xray-acme ]] || exit 1
        ACME_WEBROOT="/srv/external-acme"
        ACME_MODE="managed-nginx"; ACME_MEDIA_MANAGED=1; ACME_DETECT_REASON="stale"
        reset_acme_state
        [[ "$ACME_MEDIA_MANAGED" == "0" ]] || exit 1
        [[ "$ACME_WEBROOT" == /var/www/xray-acme ]] || exit 1
        [[ "$ACME_MODE" == "" ]] || exit 1
        [[ "$ACME_DETECT_REASON" == "" ]] || exit 1
        detect_acme_mode
        [[ "$ACME_MODE" == own-nginx ]] || exit 1
        [[ "$ACME_WEBROOT" == /var/www/xray-acme ]] || exit 1
        gen_acme_vhost test.example.com "$ACME_WEBROOT" "" 0 > "$d/acme-vhost"
        grep -Fq 'root /var/www/xray-acme;' "$d/acme-vhost" || exit 1
    )
    assert_eq "$?" "0" "wizard resets ACME state; own-nginx vhost uses production default"

    # An explicit user override must survive the same reset.
    local custom="$WORK/acme-override"
    (
        export ACME_WEBROOT="$custom"
        export XRAY_ETC="$d" SETTINGS_FILE="$d/no-settings" \
               NGINX_SITES_AVAILABLE="$d/avail" NGINX_SITES_ENABLED="$d/enab"
        # shellcheck source=xray-core.sh
        source "$CORE"
        [[ "$ACME_WEBROOT_DEFAULT" == "$custom" ]] || exit 1
        ACME_WEBROOT="/srv/external-acme"
        ACME_MODE="managed-nginx"; ACME_MEDIA_MANAGED=1; ACME_DETECT_REASON="stale"
        reset_acme_state
        [[ "$ACME_MEDIA_MANAGED" == "0" ]] || exit 1
        [[ "$ACME_WEBROOT" == "$custom" ]] || exit 1
    )
    assert_eq "$?" "0" "user ACME webroot override survives wizard reset"
}
check_acme_state_reset_and_default

TRUNC="$WORK/installer-under-test.sh"
awk 'index($0, "case \"${1:-}\" in") == 1 { exit } { print }' "$INSTALLER" > "$TRUNC"
RUNNER="$WORK/runner.sh"
cat > "$RUNNER" <<'RUNNER_EOF'
#!/usr/bin/env bash
set -u
xw_abort() { printf 'RUNNER: %s\n' "$*" >&2; exit 1; }
xw_require_in() { # value root label
    local v="$1" root="$2" label="$3"
    [[ -n "$v" ]] || xw_abort "$label is empty"
    [[ "$v" == "$root" || "$v" == "$root"/* ]] || xw_abort "$label outside $root: $v"
}
[[ $EUID -eq 0 ]] || xw_abort "EUID=$EUID, expected 0"
[[ -n "${BASE:-}" && -d "$BASE" ]] || xw_abort "BASE is missing: ${BASE:-}"
[[ -n "${WORK:-}" && -d "$WORK" ]] || xw_abort "WORK is missing: ${WORK:-}"
xw_require_in "${HOME:-}" "$BASE/home" "HOME"
xw_require_in "${TMPDIR:-}" "$WORK/tmp" "TMPDIR"
xw_require_in "${XW_TRUNC:-}" "$WORK" "XW_TRUNC"
[[ "${XW_TRUNC:-}" == "$WORK/installer-under-test.sh" ]] || xw_abort "unexpected XW_TRUNC: ${XW_TRUNC:-}"
[[ -f "$XW_TRUNC" && -r "$XW_TRUNC" ]] || xw_abort "XW_TRUNC is not readable: ${XW_TRUNC:-}"
for v in XRAY_ETC BIN_DIR XRAY_BIN_DIR HY2_ETC HY2_BIN SYSTEMD_SYSTEM LE_LIVE \
         LE_RENEWAL_DIR LE_RENEWAL_HOOKS NGINX_SITES_AVAILABLE NGINX_SITES_ENABLED \
         NGINX_SUBS_SITE SUBS_WEBROOT SUBS_DOMAIN_FILE SUBS_SCHEME_FILE \
         MEDIA_PORTAL_DIR TLS_DIR BACKUP_ROOT SYSCTL_CONF SYSCTL_D SETTINGS_FILE \
         CONFIG_FILE USERS_FILE HY2_CONFIG_FILE TEST_STUB_BIN XW_TEST_LOG \
         XW_TEST_STATE CERT_LOG RENEW_LOG KEYS_FILE CERT_FILE KEY_FILE \
         SUBS_CERT_FILE SUBS_KEY_FILE ACME_WEBROOT; do
    xw_require_in "${!v-}" "$BASE" "$v"
done
[[ "${PATH%%:*}" == "$TEST_STUB_BIN" ]] || xw_abort "stub bin is not first in PATH: $PATH"
for c in apt-get curl groupadd useradd systemctl nginx certbot xray hysteria sysctl runuser; do
    resolved=$(command -v "$c" 2>/dev/null || true)
    [[ "$resolved" == "$TEST_STUB_BIN/$c" ]] || xw_abort "$c resolved to [$resolved], expected stub"
done
source "$XW_TRUNC"
declare -F run_install_wizard >/dev/null \
    || xw_abort "run_install_wizard was not defined by $XW_TRUNC"
public_ipv4() { printf '%s\n' "${XW_PUBLIC_IP:-203.0.113.10}"; }
dns_a() { printf '%s\n' "${XW_A_RECORDS:-203.0.113.10}"; }
dns_aaaa() { printf '%s\n' "${XW_AAAA_RECORDS:-}"; }
verify_served_cert_after_issue() { printf 'stub TLS endpoint verification OK\n'; return 0; }
verify_subs_url() { return 0; }
# The isolated wizard has no real HTTPS listener at XW_PUBLIC_IP; the endpoint
# probe is stubbed exactly like the subscription URL probe above.
wait_for_tls_endpoint() { printf 'stub TLS endpoint probe OK\n'; return 0; }
verify_external_tls() { return 0; }
port_in_use() {
    local proto=$1 port=$2
    case "$port" in
        80)   [[ "${XW_PORT_80:-0}" == 1 ]] && return 0 || return 1 ;;
        8443) [[ "${XW_PORT_8443:-0}" == 1 ]] && return 0 || return 1 ;;
        8080) [[ "${XW_PORT_8080:-0}" == 1 ]] && return 0 || return 1 ;;
        9443) [[ "${XW_PORT_9443:-0}" == 1 ]] && return 0 || return 1 ;;
        443)  if [[ "$proto" == udp ]]; then return 1; fi
              [[ "${XW_PORT_443:-0}" == 1 ]] && return 0 || return 1 ;;
        *) return 1 ;;
    esac
}
run_install_wizard
RUNNER_EOF
chmod +x "$RUNNER"
export XW_TRUNC="$TRUNC"

make_stubs() {
    local stubbin="$1"
    mkdir -p "$stubbin"
    cat > "$stubbin/systemctl" <<'STUB'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$XW_TEST_LOG"
cmd=$1; svc=${3:-$2}
case "$cmd" in
  is-active) [[ "$(cat "$XW_TEST_STATE/$svc" 2>/dev/null)" == active ]] && exit 0 || exit 3 ;;
  is-enabled) [[ "$(cat "$XW_TEST_STATE/$svc" 2>/dev/null)" == enabled || \
                 "$(cat "$XW_TEST_STATE/$svc" 2>/dev/null)" == active ]] && exit 0 || exit 3 ;;
  enable) if [[ "${2:-}" == --now ]]; then
              echo active > "$XW_TEST_STATE/$svc"
          else
              echo enabled > "$XW_TEST_STATE/$svc"
          fi
          exit 0 ;;
  disable) rm -f "$XW_TEST_STATE/$svc"; exit 0 ;;
  start)   echo active > "$XW_TEST_STATE/$svc"; exit 0 ;;
  restart) [[ "${XW_FAIL_RESTART:-0}" == 1 && "$svc" == xray ]] && exit 1
           echo active > "$XW_TEST_STATE/$svc"; exit 0 ;;
  reload)  exit 0 ;;
  daemon-reload) exit 0 ;;
  *) exit 0 ;;
esac
STUB
    # The installer verifies readability as xray using hard-coded production
    # paths. In the isolated fixture those paths must resolve inside the
    # scratch tree; the stub keeps the real assertion instead of bypassing it.
    cat > "$stubbin/runuser" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == -u && "${2:-}" == xray && "${3:-}" == -- && \
      "${4:-}" == test && "${5:-}" == -r ]]; then
    p=${6:-}
    case "$p" in
      /usr/local/etc/xray/config.json)        p="$XRAY_ETC/config.json" ;;
      /usr/local/etc/xray/tls/fullchain.pem)  p="$TLS_DIR/fullchain.pem" ;;
      /usr/local/etc/xray/tls/privkey.pem)    p="$TLS_DIR/privkey.pem" ;;
    esac
    [[ -r "$p" ]] && exit 0 || exit 1
fi
exit 0
STUB
    cat > "$stubbin/nginx" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == "-t" ]]; then
    [[ "${XW_NGINX_T_OK:-1}" == 1 ]] && exit 0
    echo "nginx: configuration file test failed (simulated)" >&2; exit 1
fi
exit 0
STUB
    cat > "$stubbin/certbot" <<'STUB'
#!/usr/bin/env bash
printf 'certbot %s\n' "$*" >> "$XW_TEST_LOG"
# Renewal dry-run has no -d domain; it is a separate mandatory check.
if [[ "${1:-}" == renew ]]; then
    [[ "${XW_CERTBOT_MODE:-ok}" != fail ]] || exit 1
    exit 0
fi
domain=""; webroot=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -d) domain=$2; shift 2 ;;
    -w) webroot=$2; shift 2 ;;
    *) shift ;;
  esac
done
[[ -n "$domain" && -n "$webroot" ]] || { echo "certbot stub: missing -d/-w" >&2; exit 2; }
if [[ "${XW_CERTBOT_MODE:-ok}" == fail ]]; then
    echo "certbot simulated failure for $domain" >&2; exit 1
fi
mkdir -p "$LE_LIVE/$domain" "$webroot/.well-known/acme-challenge"
openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$LE_LIVE/$domain/privkey.pem" \
    -out "$LE_LIVE/$domain/fullchain.pem" -days 2 \
    -subj "/CN=$domain" -addext "subjectAltName=DNS:$domain" >/dev/null 2>&1 || exit 1
printf '%s\n' "$domain" > "$webroot/.well-known/acme-challenge/stub-token"
exit 0
STUB
    cat > "$stubbin/xray" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  uuid) printf '%s\n' "${XW_UUID:-11111111-1111-1111-1111-111111111111}" ;;
  x25519) printf 'PrivateKey: %s\nPassword: %s\n' \
      'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' \
      'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=' ;;
  version) printf '%s\n' "Xray ${XW_XRAY_VERSION:-v26.11.9}" ;;
  run) [[ "${2:-}" == "-test" ]] && { [[ "${XW_XRAY_TEST_OK:-1}" == 1 ]] || exit 1; exit 0; } || exit 0 ;;
  *) exit 0 ;;
esac
STUB
    cat > "$stubbin/hysteria" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in version) printf '%s\n' "hysteria ${XW_HY2_VERSION:-app/v2.14.0}" ;; *) exit 0 ;; esac
STUB
    cat > "$stubbin/sysctl" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  -n) printf '%s\n' bbr ;;
  *) exit 0 ;;
esac
STUB
    cat > "$stubbin/apt-get" <<'STUB'
#!/usr/bin/env bash
printf 'apt-get %s\n' "$*" >> "$XW_TEST_LOG"
exit 0
STUB
    cat > "$stubbin/groupadd" <<'STUB'
#!/usr/bin/env bash
printf 'groupadd attempted in isolated test: %s\n' "$*" >&2
exit 1
STUB
    cat > "$stubbin/useradd" <<'STUB'
#!/usr/bin/env bash
printf 'useradd attempted in isolated test: %s\n' "$*" >&2
exit 1
STUB
    cat > "$stubbin/curl" <<'STUB'
#!/usr/bin/env bash
url=""; out=""; args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  case "${args[i]}" in
    http://*|https://*) url="${args[i]}" ;;
    -o) out="${args[i+1]}" ;;
  esac
done
if [[ "$url" == *"/.well-known/acme-challenge/"* ]]; then
    [[ "${XW_CHALLENGE_OK:-1}" == 1 ]] || exit 22
    printf '%s\n' "${url##*/}"; exit 0
fi
if [[ "$url" == *"/hysteria-linux-"* ]]; then
    [[ -n "$out" ]] || exit 2
    printf 'fake-hysteria\n' > "$out"
    chmod 755 "$out"
    exit 0
fi
if [[ "$url" == */hashes.txt ]]; then
    [[ -n "$out" ]] || exit 2
    h=$(printf 'fake-hysteria\n' | sha256sum | cut -d' ' -f1)
    printf '%s  hysteria-linux-amd64\n%s  hysteria-linux-arm64\n%s  hysteria-linux-arm\n' \
        "$h" "$h" "$h" > "$out"
    exit 0
fi
if [[ "$url" == "http://127.0.0.1:${MEDIA_HTTP_PORT:-8080}/" ]]; then
    printf '<html>Home Media Center</html>\n'
    exit 0
fi
printf 'curl stub: unexpected URL %s\n' "$url" >&2
printf 'curl-unexpected %s\n' "$*" >> "$XW_TEST_LOG"
exit 22
STUB
    chmod +x "$stubbin"/*
}

make_cert() {
    local domain=$1 cert=$2 key=$3
    mkdir -p "$(dirname "$cert")" "$(dirname "$key")"
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$key" -out "$cert" -days "${XW_CERT_DAYS:-30}" \
        -subj "/CN=$domain" -addext "subjectAltName=DNS:$domain" >/dev/null 2>&1
}

setup_fixture() {
    local mode="${1:-fresh}"
    BASE="$WORK/$mode-base"; export BASE
    export XRAY_ETC="$BASE/etc/xray" BIN_DIR="$BASE/bin" XRAY_BIN_DIR="$BASE/bin"
    export HY2_ETC="$BASE/etc/hysteria" HY2_BIN="$BASE/bin/hysteria"
    export SYSTEMD_SYSTEM="$BASE/systemd/system" LE_LIVE="$BASE/etc/letsencrypt/live"
    export LE_RENEWAL_DIR="$BASE/etc/letsencrypt/renewal"
    export LE_RENEWAL_HOOKS="$BASE/etc/letsencrypt/renewal-hooks/deploy"
    export ACME_WEBROOT="$BASE/acme"
    export NGINX_SITES_AVAILABLE="$BASE/etc/nginx/sites-available"
    export NGINX_SITES_ENABLED="$BASE/etc/nginx/sites-enabled"
    export NGINX_SUBS_SITE="$NGINX_SITES_AVAILABLE/xray-subscriptions"
    export SUBS_WEBROOT="$BASE/var/www/xray-subscriptions"
    export SUBS_DOMAIN_FILE="$XRAY_ETC/subscription-domain"
    export SUBS_SCHEME_FILE="$XRAY_ETC/subscription-scheme"
    export MEDIA_PORTAL_DIR="$BASE/var/www/xray-media-portal" TLS_DIR="$XRAY_ETC/tls"
    export MEDIA_HTTP_PORT=8080 SUBS_PORT=9443 SUBS_PORT_DEFAULT=9443
    export BACKUP_ROOT="$BASE/backups" CERT_LOG="$BASE/logs/certbot.log" RENEW_LOG="$BASE/logs/renew.log"
    export SYSCTL_CONF="$BASE/etc/sysctl.conf" SYSCTL_D="$BASE/etc/sysctl.d"
    export SETTINGS_FILE="$XRAY_ETC/.settings" CONFIG_FILE="$XRAY_ETC/config.json"
    export USERS_FILE="$XRAY_ETC/users.json" XRAY_SETTINGS="$SETTINGS_FILE"
    export HY2_CONFIG_FILE="$HY2_ETC/config.yaml"
    export HOME="$BASE/home" TMPDIR="$WORK/tmp"
    export TEST_STUB_BIN="$BASE/stubbin" TEST_LOG="$BASE/test.log" TEST_STATE="$BASE/state"
    export XW_TEST_LOG="$TEST_LOG" XW_TEST_STATE="$TEST_STATE"
    export XW_PUBLIC_IP=203.0.113.10 XW_A_RECORDS=203.0.113.10 XW_AAAA_RECORDS=
    export XW_CHALLENGE_OK=1 XW_CERTBOT_MODE=ok XW_NGINX_T_OK=1 XW_XRAY_TEST_OK=1 XW_FAIL_RESTART=0
    export XW_PORT_80=0 XW_PORT_443=0 XW_PORT_8443=0 XW_PORT_8080=0 XW_PORT_9443=0
    export XW_UUID=11111111-1111-1111-1111-111111111111
    if ! rm -rf "$BASE"; then
        printf 'FATAL: cannot remove previous fixture %s (ownership not restored?)\n' "$BASE" >&2
        exit 1
    fi
    mkdir -p "$XRAY_ETC" "$BIN_DIR" "$HY2_ETC" "$SYSTEMD_SYSTEM" \
        "$NGINX_SITES_AVAILABLE" "$NGINX_SITES_ENABLED" "$LE_LIVE" "$LE_RENEWAL_DIR" \
        "$LE_RENEWAL_HOOKS" "$SUBS_WEBROOT" "$MEDIA_PORTAL_DIR" "$BACKUP_ROOT" \
        "$SYSCTL_D" "$HOME" "$TMPDIR" "$BASE/logs" "$BASE/stubbin" "$BASE/state" "$TLS_DIR"
    make_stubs "$TEST_STUB_BIN"
    export PATH="$TEST_STUB_BIN:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin:$PATH"
    export JQ_BIN="$JQ"
    export DOMAIN="test.example.com" SUBS_DOMAIN="subs.example.com"
    export MAIN_UUID="$XW_UUID" OTHER_UUID="22222222-2222-2222-2222-222222222222"
    # The installer looks up the basic user by the literal name "main".
    export MAIN_EMAIL="main" OTHER_EMAIL="second@example.com"
    export KEYS_FILE="$XRAY_ETC/.keys"
    export CERT_FILE="$LE_LIVE/$DOMAIN/fullchain.pem" KEY_FILE="$LE_LIVE/$DOMAIN/privkey.pem"
    export SUBS_CERT_FILE="$LE_LIVE/$SUBS_DOMAIN/fullchain.pem" SUBS_KEY_FILE="$LE_LIVE/$SUBS_DOMAIN/privkey.pem"
    make_cert "$DOMAIN" "$CERT_FILE" "$KEY_FILE"
    make_cert "$SUBS_DOMAIN" "$SUBS_CERT_FILE" "$SUBS_KEY_FILE"
    # The installer reads .keys with "key: value" prefixes (shortsid, uuid,
    # PrivateKey, Password); the bare key=value form was never parsed.
    cat > "$KEYS_FILE" <<EOF
shortsid: 0123456789abcdef
uuid: $MAIN_UUID
PrivateKey: 00000000000000000000000000000000
Password: 11111111111111111111111111111111
EOF
    cat > "$XRAY_ETC/users.json" <<EOF
{"clients":[
 {"email":"$MAIN_EMAIL","uuid":"$MAIN_UUID","status":"active"},
 {"email":"$OTHER_EMAIL","uuid":"$OTHER_UUID","status":"active"}
]}
EOF
    chmod 600 "$XRAY_ETC/users.json" "$KEYS_FILE"
    : > "$TEST_LOG"
}

write_media_fixture() {
    local public="${1:-1}"
    write_media_portal_files "$MEDIA_PORTAL_DIR" >/dev/null 2>&1 || true
    gen_media_vhost "$DOMAIN" "$CERT_FILE" "$KEY_FILE" "$public" \
        > "$NGINX_SITES_AVAILABLE/xray-media-portal"
    ln -sfn "$NGINX_SITES_AVAILABLE/xray-media-portal" "$NGINX_SITES_ENABLED/xray-media-portal"
}

write_acme_fixture() {
    local media="${1:-1}" subs="${2:-1}"
    cat > "$NGINX_SITES_AVAILABLE/xray-acme" <<EOF
# managed by xray-subscription (xray-acme)
server {
    listen 80;
    server_name $DOMAIN;
    root $ACME_WEBROOT;
    location ^~ /.well-known/acme-challenge/ { root $ACME_WEBROOT; }
}
EOF
    ln -sfn "$NGINX_SITES_AVAILABLE/xray-acme" "$NGINX_SITES_ENABLED/xray-acme"
    [[ "$media" == 1 ]] && write_media_fixture 1
    if [[ "$subs" == 1 ]]; then
        cat > "$NGINX_SITES_AVAILABLE/xray-subscriptions" <<EOF
# managed by xray-subscription (xray-subscriptions)
server {
    listen $SUBS_PORT ssl;
    server_name $SUBS_DOMAIN;
    root $SUBS_WEBROOT;
    location /sub/ { alias $SUBS_WEBROOT/; }
}
EOF
        ln -sfn "$NGINX_SITES_AVAILABLE/xray-subscriptions" "$NGINX_SITES_ENABLED/xray-subscriptions"
    fi
}

write_settings() {
    cat > "$SETTINGS_FILE" <<EOF
domain: $DOMAIN
security: ${SECURITY_GLOBAL:-reality}
security_tcp: ${SECURITY_TCP:-reality}
security_xhttp: ${SECURITY_XHTTP:-reality}
sel_tcp: ${SEL_TCP:-0}
sel_xhttp: ${SEL_XHTTP:-1}
sel_hy2: ${SEL_HY2:-0}
tcp_port: ${TCP_PORT:-0}
xhttp_port: ${XHTTP_PORT:-8443}
hy2_port: ${HY2_PORT:-0}
acme_webroot: $ACME_WEBROOT
acme_mode: managed-nginx
acme_webserver: nginx
cert_manager: installer
email: admin@example.com
subs_port: $SUBS_PORT
media_portal: ${MEDIA_PORTAL_SETTING:-1}
mask_path: /mask
mask_local_port: 8444
shortid: 0123456789abcdef
reality_private: 00000000000000000000000000000000
reality_public: 11111111111111111111111111111111
shortids: ["0123456789abcdef","fedcba9876543210"]
hy2_obfs: no
hy2_obfs_password: stub-obfs-password
hy2_cert: $CERT_FILE
hy2_key: $KEY_FILE
xray_version: v26.11.9
hy2_version: app/v2.14.0
EOF
}

write_managed_xhttp() {
    cat > "$CONFIG_FILE" <<EOF
{"inbounds":[
 {"tag":"vless-xhttp","port":8443,"protocol":"vless",
  "settings":{"clients":[{"id":"$MAIN_UUID","email":"$MAIN_EMAIL","flow":""},{"id":"$OTHER_UUID","email":"$OTHER_EMAIL","flow":""}],"decryption":"none"},
  "streamSettings":{"network":"xhttp","security":"reality",
   "xhttpSettings":{"path":"/mask","host":"$DOMAIN","mode":"auto"},
   "realitySettings":{"show":false,"target":"127.0.0.1:8444","serverNames":["$DOMAIN"],
    "privateKey":"00000000000000000000000000000000","shortIds":["0123456789abcdef"],"spiderX":"/"}}}],
 "outbounds":[{"protocol":"freedom","tag":"direct"},{"protocol":"blackhole","tag":"block"}]}
EOF
    chmod 640 "$CONFIG_FILE"
}

run_wizard() {
    local input="$1" log="$2" rc
    local caller_uid caller_gid
    local -a wizard_env=()
    local line name
    caller_uid=$(id -u) || { printf 'FATAL: cannot determine caller UID\n' >&2; return 1; }
    caller_gid=$(id -g) || { printf 'FATAL: cannot determine caller GID\n' >&2; return 1; }
    if [[ ! -d "$WORK" || "$WORK" != "$WORK_ROOT"/xw-wizard.* ]]; then
        printf 'FATAL: WORK is not the mktemp scratch: %s\n' "$WORK" >&2
        return 1
    fi
    if [[ "$TRUNC" != "$WORK/installer-under-test.sh" || ! -f "$TRUNC" ]]; then
        printf 'FATAL: TRUNC does not point to the extracted installer: %s\n' "$TRUNC" >&2
        return 1
    fi
    # Pass every exported test variable explicitly: sudo resets the environment
    # and PATH/HOME/TMPDIR must stay inside the isolated fixture.
    while IFS= read -r line; do
        name=${line#declare -x }
        name=${name%%=*}
        case "$name" in
            PATH|HOME|TMPDIR|PWD|OLDPWD|SHLVL|_|BASH_FUNC_*) continue ;;
        esac
        wizard_env+=("$name=$(printenv "$name")")
    done < <(export -p)
    wizard_env+=("PATH=$PATH" "HOME=$HOME" "TMPDIR=$TMPDIR")
    wizard_env+=("WORK=$WORK" "XW_TRUNC=$TRUNC")

    if [[ $EUID -eq 0 ]]; then
        ( cd "$BASE" && env "${wizard_env[@]}" bash "$RUNNER" < "$input" ) > "$log" 2>&1
    else
        ( cd "$BASE" && sudo env "${wizard_env[@]}" bash "$RUNNER" < "$input" ) > "$log" 2>&1
    fi
    rc=$?
    # Restore the caller's ownership of the whole scratch tree. The wizard runs
    # as root and creates 0600 files; the parent suite must be able to read
    # them, remove the previous $BASE and finally remove $WORK.
    if [[ ! -d "$WORK" || "$WORK" != "$WORK_ROOT"/xw-wizard.* ]]; then
        printf 'FATAL: refusing chown: WORK is not the mktemp scratch: %s\n' "$WORK" >&2
        return 1
    fi
    local chown_ok=1
    if [[ $caller_uid -ne 0 ]]; then
        if ! sudo chown -R "$caller_uid:$caller_gid" "$WORK"; then
            printf 'FATAL: sudo chown -R %s:%s %s failed\n' "$caller_uid" "$caller_gid" "$WORK" >&2
            chown_ok=0
            rc=1
        fi
    fi
    if [[ $chown_ok -eq 1 ]]; then
        for f in "$SETTINGS_FILE" "$CONFIG_FILE" "$USERS_FILE"; do
            if [[ -e "$f" && ! -r "$f" ]]; then
                printf 'FATAL: parent process cannot read %s after ownership restore\n' "$f" >&2
                rc=1
            fi
        done
        if ! touch "$WORK/.xw-owner-check"; then
            printf 'FATAL: parent process cannot write to restored WORK %s\n' "$WORK" >&2
            rc=1
        else
            rm -f "$WORK/.xw-owner-check"
        fi
    fi
    if [[ $rc -ne 0 ]]; then
        printf '\n--- wizard failure log: %s ---\n' "$log" >&2
        cat "$log" >&2
        printf '\n--- end wizard failure log ---\n' >&2
    fi
    return "$rc"
}

scenario_a() {
    setup_fixture fresh
    rm -rf "$XRAY_ETC" "$HY2_ETC"
    printf '%s' $'4\n\n1\ntest.example.com\nadmin@example.com\n\n443\n8443\n443\ny\ny\n' > "$WORK/input.txt"
    run_wizard "$WORK/input.txt" "$WORK/a.log"; local rc=$?
    assert_eq "$rc" "0" "A: wizard exits 0"
    assert_eq "$(settings_get sel_tcp "$SETTINGS_FILE")" "1" "A: sel_tcp=1"
    assert_eq "$(settings_get sel_xhttp "$SETTINGS_FILE")" "1" "A: sel_xhttp=1"
    assert_eq "$(settings_get sel_hy2 "$SETTINGS_FILE")" "1" "A: sel_hy2=1"
    assert_eq "$(settings_get security_tcp "$SETTINGS_FILE")" "tls" "A: TCP tls"
    assert_eq "$(settings_get security_xhttp "$SETTINGS_FILE")" "tls" "A: XHTTP tls"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-tcp")) | length == 1' "A: one TCP inbound"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp")) | length == 1' "A: one XHTTP inbound"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-tcp"))[0].streamSettings.security == "tls"' "A: TCP tls in config"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].streamSettings.security == "tls"' "A: XHTTP tls in config"
    assert_eq "$(settings_get media_portal "$SETTINGS_FILE")" "1" "A: media portal enabled"
    assert_ne "$(settings_get acme_webroot "$SETTINGS_FILE")" "" "A: ACME webroot is not empty"
    assert_file_contains "$NGINX_SITES_ENABLED/xray-acme" "root $ACME_WEBROOT;" "A: ACME vhost uses selected webroot"
    assert_file_contains "$NGINX_SITES_ENABLED/xray-media-portal" "listen 127.0.0.1:8080" "A: media local listener"
    assert_eq "$(find "$NGINX_SITES_ENABLED" -maxdepth 1 -name 'xray-acme' | wc -l)" "1" "A: one ACME symlink"
    assert_file_exists "$KEYS_FILE" "A: .keys exists"
}

scenario_b() {
    setup_fixture managed
    export XW_PORT_80=1 XW_PORT_8443=1
    mkdir -p "$ACME_WEBROOT" "$SUBS_WEBROOT"
    printf 'old-acme\n' > "$ACME_WEBROOT/old-token"
    printf 'sub-old\n' > "$SUBS_WEBROOT/old-sub"
    cp "$XRAY_ETC/users.json" "$WORK/users.before"
    cp "$KEYS_FILE" "$WORK/keys.before"
    cp "$SUBS_WEBROOT/old-sub" "$WORK/subs.before"
    cp "$ACME_WEBROOT/old-token" "$WORK/acme.before"
    write_settings
    write_acme_fixture 1 1
    write_managed_xhttp
    printf '%s' $'2,3\n\ntest.example.com\nadmin@example.com\nsubs.example.com\n\n443\ny\nm\ny\n' > "$WORK/input.txt"
    run_wizard "$WORK/input.txt" "$WORK/b.log"; local rc=$?
    assert_eq "$rc" "0" "B: wizard exits 0"
    assert_eq "$(settings_get sel_tcp "$SETTINGS_FILE")" "0" "B: sel_tcp=0"
    assert_eq "$(settings_get sel_xhttp "$SETTINGS_FILE")" "1" "B: sel_xhttp=1"
    assert_eq "$(settings_get sel_hy2 "$SETTINGS_FILE")" "1" "B: sel_hy2=1"
    assert_eq "$(settings_get security_xhttp "$SETTINGS_FILE")" "reality" "B: existing XHTTP stays REALITY"
    assert_eq "$(settings_get subs_port "$SETTINGS_FILE")" "9443" "B: subs port preserved"
    assert_eq "$(settings_get acme_webroot "$SETTINGS_FILE")" "$ACME_WEBROOT" "B: acme webroot preserved"
    assert_eq "$(settings_get media_portal "$SETTINGS_FILE")" "1" "B: media portal preserved"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp")) | length == 1' "B: one XHTTP inbound"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].streamSettings.security == "reality"' "B: XHTTP stays REALITY"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].settings.clients | map(.id) | index("'$MAIN_UUID'") != null' "B: main UUID preserved in XHTTP"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].port == 8443' "B: XHTTP port preserved"
    assert_file_contains "$NGINX_SITES_ENABLED/xray-media-portal" "listen 443 ssl" "B: media public HTTPS preserved"
    assert_file_contains "$NGINX_SITES_ENABLED/xray-media-portal" "listen 127.0.0.1:8080" "B: media local listener preserved"
    assert_file_contains "$NGINX_SITES_ENABLED/xray-subscriptions" "listen 9443 ssl" "B: subs vhost 9443 preserved"
    assert_file_contains "$NGINX_SITES_ENABLED/xray-subscriptions" "/sub/" "B: subs /sub/ preserved"
    assert_file_eq "$SUBS_WEBROOT/old-sub" "$WORK/subs.before" "B: subscription file preserved"
    assert_file_eq "$ACME_WEBROOT/old-token" "$WORK/acme.before" "B: ACME webroot file preserved"
    assert_file_eq "$XRAY_ETC/users.json" "$WORK/users.before" "B: users.json preserved"
    assert_file_eq "$KEYS_FILE" "$WORK/keys.before" "B: .keys preserved"
    assert_eq "$(find "$NGINX_SITES_AVAILABLE" -maxdepth 1 -name 'xray-acme' | wc -l)" "1" "B: one ACME site"
    assert_eq "$(find "$NGINX_SITES_ENABLED" -maxdepth 1 -name 'xray-acme' | wc -l)" "1" "B: one ACME symlink"
    assert_contains "$WORK/b.log" "Управляемый Nginx/ACME найден" "B: managed Nginx detected"
}

scenario_c() {
    setup_fixture managed
    export XW_PORT_80=1 XW_PORT_8443=1
    rm -f "$NGINX_SITES_AVAILABLE/xray-media-portal" "$NGINX_SITES_ENABLED/xray-media-portal"
    write_settings
    write_acme_fixture 0 1
    write_managed_xhttp
    printf '%s' $'2,3\nn\ntest.example.com\nadmin@example.com\n\n\n443\ny\nm\ny\n' > "$WORK/input.txt"
    run_wizard "$WORK/input.txt" "$WORK/c.log"; local rc=$?
    assert_eq "$rc" "0" "C: wizard exits 0"
    assert_eq "$(settings_get sel_tcp "$SETTINGS_FILE")" "0" "C: sel_tcp=0"
    assert_eq "$(settings_get sel_xhttp "$SETTINGS_FILE")" "1" "C: sel_xhttp=1"
    assert_eq "$(settings_get sel_hy2 "$SETTINGS_FILE")" "1" "C: sel_hy2=1"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp")) | length == 1' "C: XHTTP still present"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].streamSettings.security == "reality"' "C: XHTTP stays REALITY"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].port == 8443' "C: XHTTP port preserved"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].settings.clients | map(.id) | index("'$MAIN_UUID'") != null' "C: UUID preserved"
    assert_no_service_disable "C: xray/hysteria not disabled"
}

scenario_d() {
    setup_fixture managed
    export XW_PORT_80=1 XW_PORT_8443=1
    write_settings
    write_acme_fixture 0 1
    write_managed_xhttp
    cp "$XRAY_ETC/users.json" "$WORK/users.before"
    cp "$KEYS_FILE" "$WORK/keys.before"
    printf '%s' $'1,2\nn\n2\ntest.example.com\nadmin@example.com\n\n443\n\ny\nm\ny\n' > "$WORK/input.txt"
    run_wizard "$WORK/input.txt" "$WORK/d.log"; local rc=$?
    assert_eq "$rc" "0" "D: wizard exits 0"
    assert_eq "$(settings_get sel_tcp "$SETTINGS_FILE")" "1" "D: sel_tcp=1"
    assert_eq "$(settings_get sel_xhttp "$SETTINGS_FILE")" "1" "D: sel_xhttp=1"
    assert_eq "$(settings_get security_tcp "$SETTINGS_FILE")" "reality" "D: new TCP REALITY"
    assert_eq "$(settings_get security_xhttp "$SETTINGS_FILE")" "reality" "D: existing XHTTP stays REALITY"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-tcp")) | length == 1' "D: TCP inbound present"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp")) | length == 1' "D: XHTTP inbound present"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-tcp"))[0].streamSettings.security == "reality"' "D: TCP REALITY"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].streamSettings.security == "reality"' "D: XHTTP still REALITY"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-tcp"))[0].settings.clients | map(.id) | index("'$MAIN_UUID'") != null' "D: TCP has main UUID"
    assert_file_eq "$WORK/users.before" "$XRAY_ETC/users.json" "D: users.json unchanged"
    assert_file_eq "$WORK/keys.before" "$KEYS_FILE" "D: .keys unchanged"
}

scenario_e() {
    setup_fixture managed
    export XW_PORT_80=1 XW_PORT_8443=1
    write_settings
    write_acme_fixture 0 1
    write_managed_xhttp
    cp "$XRAY_ETC/users.json" "$WORK/users.before"
    printf '%s' $'4\nn\n1\ntest.example.com\nadmin@example.com\n\n443\n8443\n443\ny\nm\ny\n' > "$WORK/input.txt"
    run_wizard "$WORK/input.txt" "$WORK/e.log"; local rc=$?
    assert_eq "$rc" "0" "E: wizard exits 0"
    assert_eq "$(settings_get sel_tcp "$SETTINGS_FILE")" "1" "E: sel_tcp=1"
    assert_eq "$(settings_get sel_xhttp "$SETTINGS_FILE")" "1" "E: sel_xhttp=1"
    assert_eq "$(settings_get sel_hy2 "$SETTINGS_FILE")" "1" "E: sel_hy2=1"
    assert_eq "$(settings_get security_tcp "$SETTINGS_FILE")" "tls" "E: new TCP TLS"
    assert_eq "$(settings_get security_xhttp "$SETTINGS_FILE")" "reality" "E: existing XHTTP stays REALITY"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-tcp")) | length == 1' "E: TCP inbound present"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp")) | length == 1' "E: XHTTP inbound present"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-tcp"))[0].streamSettings.security == "tls"' "E: TCP TLS"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].streamSettings.security == "reality"' "E: XHTTP REALITY preserved"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].settings.clients | map(.id) | index("'$OTHER_UUID'") != null' "E: second UUID preserved in XHTTP"
    assert_json_eq "$CONFIG_FILE" '.inbounds | map(select(.tag=="vless-xhttp"))[0].port == 8443' "E: XHTTP port preserved"
    assert_file_eq "$WORK/users.before" "$XRAY_ETC/users.json" "E: users.json unchanged"
    assert_no_service_disable "E: xray/hysteria not disabled"
}

scenario_f() {
    setup_fixture foreign
    export XW_PORT_80=1
    mkdir -p "$ACME_WEBROOT" "$SUBS_WEBROOT"
    cat > "$NGINX_SITES_AVAILABLE/xray-acme" <<EOF
# foreign provider
server { listen 80; server_name $DOMAIN; root $BASE/foreign-webroot; location / { return 200 "foreign"; } }
EOF
    ln -sfn "$NGINX_SITES_AVAILABLE/xray-acme" "$NGINX_SITES_ENABLED/xray-acme"
    cat > "$NGINX_SITES_AVAILABLE/xray-media-portal" <<EOF
# foreign media
server { listen 8080; root $BASE/foreign-media; }
EOF
    ln -sfn "$NGINX_SITES_AVAILABLE/xray-media-portal" "$NGINX_SITES_ENABLED/xray-media-portal"
    cat > "$NGINX_SITES_AVAILABLE/xray-subscriptions" <<EOF
# foreign subs
server { listen 9443 ssl; root $BASE/foreign-subs; }
EOF
    ln -sfn "$NGINX_SITES_AVAILABLE/xray-subscriptions" "$NGINX_SITES_ENABLED/xray-subscriptions"
    cp "$NGINX_SITES_AVAILABLE/xray-acme" "$WORK/foreign.acme"
    cp "$NGINX_SITES_AVAILABLE/xray-media-portal" "$WORK/foreign.media"
    cp "$NGINX_SITES_AVAILABLE/xray-subscriptions" "$WORK/foreign.subs"
    rm -f "$SETTINGS_FILE" "$CONFIG_FILE"
    printf '%s\n' '3' 'y' 'test.example.com' 'admin@example.com' '' '443' 'n' > "$WORK/input.txt"
    run_wizard "$WORK/input.txt" "$WORK/f1.log"; local rc=$?
    assert_ne "$rc" "0" "F1: foreign setup stops before changes"
    if grep -q "Установка прекращена до изменений\|Смешанную схему" "$WORK/f1.log"; then
        ok "F1: wizard stops on foreign port 80 with media enabled"
    else bad "F1: wizard stops on foreign port 80 with media enabled" "see $WORK/f1.log"; fi
    assert_file_eq "$NGINX_SITES_AVAILABLE/xray-acme" "$WORK/foreign.acme" "F1: foreign ACME vhost untouched"
    assert_file_eq "$NGINX_SITES_AVAILABLE/xray-media-portal" "$WORK/foreign.media" "F1: foreign media vhost untouched"
    assert_file_eq "$NGINX_SITES_AVAILABLE/xray-subscriptions" "$WORK/foreign.subs" "F1: foreign subs vhost untouched"
    export XW_CHALLENGE_OK=0
    FOREIGN_WEBROOT="$BASE/foreign-webroot"
    mkdir -p "$FOREIGN_WEBROOT/.well-known/acme-challenge"
    printf 'stub-token\n' > "$FOREIGN_WEBROOT/.well-known/acme-challenge/stub-token"
    printf '%s\n' '3' 'y' 'test.example.com' 'admin@example.com' '' '443' 'y' "$FOREIGN_WEBROOT" > "$WORK/input.txt"
    run_wizard "$WORK/input.txt" "$WORK/f2.log"; rc=$?
    export XW_CHALLENGE_OK=1
    assert_ne "$rc" "0" "F2: HTTP-01 failure stops before changes"
    if grep -q "HTTP-01 недоступен\|HTTP-01" "$WORK/f2.log"; then
        ok "F2: wizard refuses when existing-webroot HTTP-01 is unavailable"
    else bad "F2: wizard refuses when existing-webroot HTTP-01 is unavailable" "see $WORK/f2.log"; fi
    assert_file_eq "$NGINX_SITES_AVAILABLE/xray-acme" "$WORK/foreign.acme" "F2: foreign ACME vhost untouched"
    assert_file_eq "$NGINX_SITES_AVAILABLE/xray-media-portal" "$WORK/foreign.media" "F2: foreign media vhost untouched"
    assert_file_eq "$NGINX_SITES_AVAILABLE/xray-subscriptions" "$WORK/foreign.subs" "F2: foreign subs vhost untouched"
}

g_case() {
    local label="$1" input="$2" log="$3"
    local nginx_t_ok="$4" certbot_mode="$5" fail_restart="$6"
    # A valid certificate is reused on reinstall; G2 must still reach the
    # injected Certbot failure, so its fixture certificate has to be short-lived.
    if [[ "$certbot_mode" == fail ]]; then
        export XW_CERT_DAYS=5
    else
        export XW_CERT_DAYS=30
    fi
    setup_fixture managed
    export XW_PORT_80=1 XW_PORT_8443=1
    export XW_NGINX_T_OK="$nginx_t_ok"
    export XW_CERTBOT_MODE="$certbot_mode"
    export XW_FAIL_RESTART="$fail_restart"
    mkdir -p "$ACME_WEBROOT" "$SUBS_WEBROOT"
    write_settings
    write_acme_fixture 1 1
    write_managed_xhttp
    snapshot_fixture
    run_wizard "$input" "$log"; local rc=$?
    assert_ne "$rc" "0" "$label: failure propagates"
    assert_fixture_unchanged "$label: fixture restored after failure"
}

scenario_g() {
    printf '%s' $'2,3\ny\ntest.example.com\nadmin@example.com\nsubs.example.com\n\n443\ny\nm\ny\n' > "$WORK/input.txt"
    g_case "G1" "$WORK/input.txt" "$WORK/g1.log" 0 ok 0
    g_case "G2" "$WORK/input.txt" "$WORK/g2.log" 1 fail 0
    g_case "G3" "$WORK/input.txt" "$WORK/g3.log" 1 ok 1
    assert_contains "$WORK/g1.log" "Некорректная конфигурация nginx для ACME" "G1: nginx -t failure reached"
    assert_contains "$WORK/g1.log" "Откат" "G1: rollback attempted"
    assert_contains "$WORK/g2.log" "Не удалось получить сертификат Let's Encrypt" "G2: certbot failure reached"
    assert_contains "$WORK/g2.log" "Откат" "G2: rollback attempted"
    assert_contains "$WORK/g3.log" "Не удалось запустить xray." "G3: service restart failure reached"
    assert_contains "$WORK/g3.log" "Откат" "G3: rollback attempted"
}

assert_file_exists() { [[ -f "$1" ]] && ok "$2" || bad "$2" "missing file: $1"; }
snapshot_fixture() {
    SNAP_DIR="$WORK/snapshot-$$"; rm -rf "$SNAP_DIR"; mkdir -p "$SNAP_DIR"
    for d in "$XRAY_ETC" "$HY2_ETC" "$NGINX_SITES_AVAILABLE" "$NGINX_SITES_ENABLED" \
             "$SUBS_WEBROOT" "$MEDIA_PORTAL_DIR" "$SYSTEMD_SYSTEM" "$TEST_STATE"; do
        [[ -d "$d" ]] && cp -a "$d" "$SNAP_DIR/$(basename "$d")"
    done
    for f in "$SETTINGS_FILE" "$CONFIG_FILE" "$KEYS_FILE"; do
        [[ -f "$f" ]] && cp -a "$f" "$SNAP_DIR/$(basename "$f")"
    done
}
assert_fixture_unchanged() {
    local label="$1" okflag=1 d
    for d in "$XRAY_ETC" "$HY2_ETC" "$NGINX_SITES_AVAILABLE" "$NGINX_SITES_ENABLED" \
             "$SUBS_WEBROOT" "$MEDIA_PORTAL_DIR" "$SYSTEMD_SYSTEM" "$TEST_STATE"; do
        [[ -d "$d" ]] || continue
        if ! diff -r "$SNAP_DIR/$(basename "$d")" "$d" >/dev/null 2>&1; then
            bad "$label" "changed: $d"; okflag=0
        fi
    done
    for f in "$SETTINGS_FILE" "$CONFIG_FILE" "$KEYS_FILE"; do
        [[ -f "$f" ]] || continue
        if ! cmp -s "$SNAP_DIR/$(basename "$f")" "$f"; then
            bad "$label" "changed: $f"; okflag=0
        fi
    done
    [[ $okflag -eq 1 ]] && ok "$label"
}

scenario_a; scenario_b; scenario_c; scenario_d; scenario_e; scenario_f; scenario_g
printf '\nWIZARD TEST PASS=%d FAIL=%d DEFERRED=0\n' "$PASS" "$FAIL"
if [[ $FAIL -ne 0 ]]; then
    printf 'Failures:\n'; printf '  - %s\n' "${FAILED[@]}"; exit 1
fi
exit 0
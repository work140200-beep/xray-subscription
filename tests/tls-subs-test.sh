#!/usr/bin/env bash
# Real tests for verify_served_cert_after_issue() and verify_subs_url().
# They use a local TLS endpoint (Python) and a private CA, no stubs of the
# functions under test. Run on Linux CI (and any POSIX host with python3/openssl/curl).
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CORE="$ROOT/xray-core.sh"
JQ=${JQ:-jq}
# shellcheck source=../xray-core.sh
source "$CORE"
PASS=0; FAIL=0; FAILED=()
ok() { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$PASS" "$1"; }
bad() {
    FAIL=$((FAIL + 1)); FAILED+=("$1")
    printf 'not ok %d - %s\n' "$((PASS + FAIL))" "$1"
    [[ $# -gt 1 ]] && printf '     %s\n' "$2"
    return 0
}
assert_eq() { [[ "$1" == "$2" ]] && ok "$3" || bad "$3" "expected [$2], got [$1]"; }
assert_ne() { [[ "$1" != "$2" ]] && ok "$3" || bad "$3" "values must differ: [$1]"; }
assert_contains() { printf '%s' "$1" | grep -Fq -- "$2" && ok "$3" || bad "$3" "missing [$2] in output"; }
assert_zero() { [[ "$1" == "0" ]] && ok "$2" || bad "$2" "expected exit 0, got [$1]"; }
assert_nonzero() { [[ "$1" != "0" ]] && ok "$2" || bad "$2" "expected nonzero exit"; }
files_in() { find "$1" -mindepth 1 -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' '; }
free_port() {
    python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
}

if command -v cygpath >/dev/null 2>&1; then
    # MSYS: a relative workdir keeps the shell and Python on the same paths.
    WORK=$(mktemp -d "./.tls-subs.XXXXXX")
else
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/tls-subs.XXXXXX")
fi
SERVER_PIDS=()
cleanup() {
    local p
    for p in "${SERVER_PIDS[@]:-}"; do [[ -n "$p" ]] && kill "$p" 2>/dev/null || true; done
    [[ ${KEEP:-0} == 1 ]] || rm -rf "$WORK"
}
trap cleanup EXIT

# ── Private CA and two leaves: subs.example.com (good) and wrong.example.com.
openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$WORK/ca.key" -out "$WORK/ca.crt" -days 2 \
    -subj "/CN=Test CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1 || {
        printf 'FATAL: cannot create CA\n' >&2; exit 1; }
make_leaf() {
    local name=$1 cn=$2 san=$3 out=$4
    openssl req -newkey rsa:2048 -nodes -keyout "$WORK/$name.key" \
        -out "$WORK/$name.csr" -subj "/CN=$cn" >/dev/null 2>&1 || return 1
    printf 'subjectAltName=%s\n' "$san" > "$WORK/$name.ext"
    openssl x509 -req -in "$WORK/$name.csr" -CA "$WORK/ca.crt" \
        -CAkey "$WORK/ca.key" -CAcreateserial -out "$WORK/$out" \
        -days 2 -extfile "$WORK/$name.ext" >/dev/null 2>&1 || return 1
}
make_leaf good subs.example.com "DNS:subs.example.com" good.crt || exit 1
make_leaf wrong wrong.example.com "DNS:wrong.example.com" wrong.crt || exit 1

# The core's verify_subs_url relies on the system CA store. Run it through a
# tiny curl wrapper that explicitly trusts the test CA, so the test does not
# depend on CURL_CA_BUNDLE or on modifying the system trust store.
REAL_CURL=$(command -v curl)
CA_FOR_CURL=$WORK/ca.crt
case "$REAL_CURL" in
    *curl.exe)
        if command -v cygpath >/dev/null 2>&1; then
            CA_FOR_CURL=$(cygpath -w "$(pwd)/$WORK/ca.crt")
        fi
        ;;
esac
mkdir -p "$WORK/curlbin"
CURL_EXTRA=""
if command -v cygpath >/dev/null 2>&1; then
    CURL_EXTRA="--ssl-no-revoke"
fi
export CURL_EXTRA
cat > "$WORK/curlbin/curl" <<'SH'
#!/bin/sh
exec "$REAL_CURL" --cacert "$CA_FOR_CURL" $CURL_EXTRA "$@"
SH
chmod +x "$WORK/curlbin/curl"
export REAL_CURL CA_FOR_CURL
PATH="$WORK/curlbin:$PATH"

# A tiny TLS server: the cert function only needs the handshake; /sub/<token>
# maps to the webroot file so verify_subs_url can fetch its probe.
start_server() {
    local port=$1 cert=$2 key=$3 webroot=$4 log=$5
    python3 - "$port" "$cert" "$key" "$webroot" >"$log" 2>&1 <<'PY' &
import http.server, os, ssl, sys
port, cert, key, webroot = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
print("ARGV", sys.argv, file=sys.stderr, flush=True)
print("FILES", os.path.exists(cert), os.path.exists(key), file=sys.stderr, flush=True)

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path.startswith("/sub/"):
            name = path[len("/sub/"):]
            try:
                with open(os.path.join(webroot, name), "rb") as fh:
                    data = fh.read()
            except OSError:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        else:
            self.send_error(404)

    def log_message(self, *args):
        pass

httpd = http.server.HTTPServer(("127.0.0.1", port), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
httpd.serve_forever()
PY
    SERVER_PIDS+=("$!")
    local i ready=0
    for ((i=0; i<100; i++)); do
        if printf '\n' | openssl s_client -connect "127.0.0.1:$port" -servername subs.example.com >/dev/null 2>&1; then
            ready=1
            break
        fi
        sleep 0.05
    done
    if [[ $ready -ne 1 ]] || ! kill -0 "$!" 2>/dev/null; then
        printf 'FATAL: TLS server failed to start (see %s)\n' "$log" >&2
        return 1
    fi
}
stop_server() {
    local pid=$1
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
}

# ── verify_served_cert_after_issue: success with matching certificate.
port=$(free_port)
webroot="$WORK/subs-good"; mkdir -p "$webroot"
start_server "$port" "$WORK/good.crt" "$WORK/good.key" "$webroot" "$WORK/good-server.log" || exit 1
cat > "$WORK/settings" <<'EOF'
acme_webserver: nginx
cert_manager: installer
EOF
export SETTINGS_FILE="$WORK/settings"
export XRAY_SUBS_CERT_FILE="$WORK/good.crt"
export SUBS_PORT="$port"
out=$(verify_served_cert_after_issue subs.example.com 2>&1); rc=$?
assert_zero "$rc" "verify_served_cert_after_issue: matching certificate accepted"
[[ $rc -ne 0 ]] && printf 'CERT OUT: %s\n' "$out"
stop_server "${SERVER_PIDS[-1]}"

# ── verify_served_cert_after_issue: wrong certificate on the endpoint.
port=$(free_port)
webroot="$WORK/subs-wrong"; mkdir -p "$webroot"
start_server "$port" "$WORK/wrong.crt" "$WORK/wrong.key" "$webroot" "$WORK/wrong-server.log" || exit 1
export SUBS_PORT="$port"
out=$(verify_served_cert_after_issue subs.example.com 2>&1); rc=$?
assert_nonzero "$rc" "verify_served_cert_after_issue: wrong certificate rejected"
assert_contains "$out" "не совпадает" "verify_served_cert_after_issue: mismatch reported"
stop_server "${SERVER_PIDS[-1]}"

# ── verify_served_cert_after_issue: no HTTPS endpoint.
port=$(free_port)
export SUBS_PORT="$port"
out=$(verify_served_cert_after_issue subs.example.com 2>&1); rc=$?
assert_nonzero "$rc" "verify_served_cert_after_issue: unavailable endpoint rejected"
assert_contains "$out" "не совпадает" "verify_served_cert_after_issue: unavailable reported as mismatch"

# ── verify_subs_url: successful fetch of the probe through /sub/.
port=$(free_port)
webroot="$WORK/subs-ok"; mkdir -p "$webroot"
start_server "$port" "$WORK/good.crt" "$WORK/good.key" "$webroot" "$WORK/ok-server.log" || exit 1
out=$(verify_subs_url subs.example.com "$port" "$webroot" 2>&1); rc=$?
assert_zero "$rc" "verify_subs_url: successful /sub/ fetch"
assert_eq "$(files_in "$webroot")" "0" "verify_subs_url: no leftover probe file"
stop_server "${SERVER_PIDS[-1]}"

# ── verify_subs_url: certificate does not match the requested domain.
port=$(free_port)
webroot="$WORK/subs-badcrt"; mkdir -p "$webroot"
start_server "$port" "$WORK/wrong.crt" "$WORK/wrong.key" "$webroot" "$WORK/badcrt-server.log" || exit 1
out=$(verify_subs_url subs.example.com "$port" "$webroot" 2>&1); rc=$?
assert_nonzero "$rc" "verify_subs_url: wrong certificate rejected"
assert_eq "$(files_in "$webroot")" "0" "verify_subs_url: no leftover probe file after TLS failure"
stop_server "${SERVER_PIDS[-1]}"

# ── verify_subs_url: endpoint unavailable.
port=$(free_port)
webroot="$WORK/subs-down"; mkdir -p "$webroot"
out=$(verify_subs_url subs.example.com "$port" "$webroot" 2>&1); rc=$?
assert_nonzero "$rc" "verify_subs_url: unavailable endpoint rejected"
assert_eq "$(files_in "$webroot")" "0" "verify_subs_url: no leftover probe file when endpoint is down"

# ── No temporary files are left behind by the certificate check either.
before=$(find "$WORK" -maxdepth 1 -type f | sort)
out=$(verify_served_cert_after_issue subs.example.com 2>&1); rc=$?
assert_nonzero "$rc" "verify_served_cert_after_issue: still rejected after server stop"
after=$(find "$WORK" -maxdepth 1 -type f | sort)
assert_eq "$before" "$after" "verify_served_cert_after_issue: no temp files added"

printf '\nTLS/SUBS PASS=%d FAIL=%d DEFERRED=0 DURATION=%ss\n' \
    "$PASS" "$FAIL" "$((SECONDS))"
if [[ $FAIL -ne 0 ]]; then
    printf 'Failures:\n'
    printf '  - %s\n' "${FAILED[@]}"
    exit 1
fi
exit 0
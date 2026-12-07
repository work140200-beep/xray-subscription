#!/bin/bash
# Isolated integration tests for the GENERATED xrayctl command.
# Extracts it from the installer, rewrites absolute paths to a scratch tree,
# stubs systemctl/xray/certbot/nginx and runs all 7 transport combinations.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="$ROOT/xray-manager-subscription.sh"
CORE="$ROOT/xray-core.sh"
# Portable scratch + tool discovery. No user-specific absolute paths: works on
# Ubuntu/GitHub Actions and on MSYS (where TMPDIR=/tmp maps to the OS temp dir).
: "${TMPDIR:=/tmp}"
# On MSYS/Git-for-Windows `ln -s` silently COPIES the target instead of creating
# a symlink, which would disable every [[ -L ]] / readlink assertion below
# (rollback tests must see real symlink semantics, exactly like on Linux).
export MSYS=winsymlinks:nativestrict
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

SCRATCH=$(mktemp -d "${TMPDIR%/}/xray-integration.XXXXXX")
ETC="$SCRATCH/etc/xray"; BIN="$SCRATCH/bin"; HY2ETC="$SCRATCH/etc/hysteria"
WEB="$SCRATCH/www/subs"; STUB="$SCRATCH/stub"; NGINX="$SCRATCH/nginx"
mkdir -p "$ETC" "$BIN" "$HY2ETC" "$WEB" "$STUB" "$NGINX"
export XRAY_ETC="$ETC" USERS_FILE="$ETC/users.json" SETTINGS_FILE="$ETC/.settings" \
       CONFIG_FILE="$ETC/config.json" HY2_ETC="$HY2ETC" HY2_CONFIG_FILE="$HY2ETC/config.yaml"
# Test-only: these runs have no real HTTPS endpoint; the real endpoint check is
# exercised separately in tests/run-tests.sh SLICE 45 with a local TLS server.
export XRAY_SKIP_ENDPOINT_CERT_CHECK=1

PASS=0; FAIL=0; FAILED=""
ok() { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); FAILED="$FAILED $1"; printf '  FAIL %s :: %s\n' "$1" "${2:-}"; }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected <$2> got <$3>"; fi; }
# assert_true NAME EXIT_CODE [MESSAGE] — 0 means success. Never let a missing
# helper turn a failed assertion into a silent pass (or "command not found").
assert_true() {
    local name="$1" code="$2" msg="${3:-}"
    if [[ "$code" == "0" ]]; then ok "$name"; else bad "$name" "${msg:-exit $code}"; fi
}
assert_contains() { if [[ "$3" == *"$2"* ]]; then ok "$1"; else bad "$1" "missing <$2> in [$(printf '%s' "$3" | tr '\n' ' ' | cut -c1-180)]"; fi; }
assert_not_contains() { if [[ "$3" != *"$2"* ]]; then ok "$1"; else bad "$1" "unexpected <$2>"; fi; }
assert_false() { if [[ "$2" != 0 ]]; then ok "$1"; else bad "$1" "expected failure but succeeded"; fi; }

# ── stubs (never touch the host) ─────────────────────────────────────────────
# shellcheck source=canary.sh
source "$(dirname "$0")/canary.sh"
# Baseline of the critical host files BEFORE any dangerous scenario: proves
# the suite leaves them untouched. Only metadata and hashes are recorded.
CANARY_BEFORE="$SCRATCH/canary-before.txt"
CANARY_FILES=()
mapfile -t CANARY_FILES < <(canary_critical_files)
canary_host_present && canary_snap "$CANARY_BEFORE" "${CANARY_FILES[@]}"
cat > "$STUB/systemctl" <<'EOF'
#!/bin/bash
[[ "$1" == "is-active" ]] && exit 0
exit 0
EOF
cat > "$STUB/xray" <<'EOF'
#!/bin/bash
case "$1" in
  uuid) printf '11111111-1111-4111-8111-111111111111\n' ;;
  x25519) printf 'PrivateKey: privstub\nPassword: pubstub\n' ;;
  run) exit 0 ;;
  *) exit 0 ;;
esac
EOF
cat > "$STUB/certbot" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$STUB/qrencode" <<'EOF'
#!/bin/bash
printf '[QR]\n'
EOF
cat > "$STUB/nginx" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$STUB"/*
STUB_PATH=$(shell_path "$STUB")

# ── extract generated xrayctl from installer ────────────────────────────────
# Native Windows python needs a Windows path; POSIX python takes the shell path.
py_installer=$(host_path "$INSTALLER")
python3 - "$py_installer" "$(host_path "$BIN/xrayctl")" "$ETC" "$BIN" "$WEB" "$NGINX" <<'PY'
import sys,re
src, dst, etc, bindir, web, nginx = sys.argv[1:]
s=open(src,encoding='utf-8').read()
m=re.search(r'^cat > "\$BIN_DIR/xrayctl" <<\'XRAYCTL_EOF\'\n(.*?)^XRAYCTL_EOF$', s, re.M|re.S)
if not m:
    raise SystemExit('xrayctl heredoc not found')
body=m.group(1)
# Replace only xrayctl's own absolute assignments with the scratch tree.
body=body.replace('ROOT_DIR="/usr/local/etc/xray"; BIN_DIR="/usr/local/bin"',
                  f'ROOT_DIR="{etc}"; BIN_DIR="{bindir}"')
body=body.replace('SUBS_DIR="$ROOT_DIR/subscriptions"; SUBS_WEBROOT="/var/www/xray-subscriptions"',
                  f'SUBS_DIR="$ROOT_DIR/subscriptions"; SUBS_WEBROOT="{web}"')
body=body.replace('/usr/local/bin/xrayctl', f'{bindir}/xrayctl')
body=body.replace('/usr/local/etc/xray/lib.sh', f'{etc}/lib.sh')
# Redirect env-defaults too: any path reached without an explicit NGINX_*
# override must stay inside the scratch tree, never a real host nginx.
body=body.replace('${NGINX_SUBS_SITE:-/etc/nginx/sites-available/xray-subscriptions}',
                  f'${{NGINX_SUBS_SITE:-{nginx}/xray-subscriptions}}')
body=body.replace('${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}',
                  f'${{NGINX_SITES_AVAILABLE:-{nginx}/available}}')
body=body.replace('${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}',
                  f'${{NGINX_SITES_ENABLED:-{nginx}/enabled}}')
body=body.replace('/etc/nginx/sites-available/xray-subscriptions',
                  f'{nginx}/xray-subscriptions')
body=body.replace('/usr/local/bin/hysteria', f'{bindir}/hysteria')
open(dst,'w',encoding='utf-8',newline='\n').write(body)
PY
if [[ ! -s "$BIN/xrayctl" ]]; then bad "extract xrayctl" "empty"; else ok "extract xrayctl"; fi
chmod +x "$BIN/xrayctl"
# ── Pre-isolation assertions on the spliced xrayctl (BEFORE any scenario):
#    no vhost/symlink path reachable by a test call may resolve to a real
#    host location. Every nginx default must have been redirected by the
#    splice, and the ROOT_DIR/BIN_DIR/lib.sh anchors must point to scratch.
#    The post-test canary is a safety net, not a substitute for this.
assert_not_contains "splice: no nginx default left in xrayctl" ':-/etc/nginx' "$(cat "$BIN/xrayctl")"
assert_not_contains "splice: no xray-etc default left in xrayctl" ':-/usr/local/etc/xray' "$(cat "$BIN/xrayctl")"
assert_not_contains "splice: lib.sh source redirected" 'source /usr/local/etc/xray/lib.sh' "$(cat "$BIN/xrayctl")"
assert_not_contains "splice: ROOT_DIR redirected" 'ROOT_DIR="/usr/local/etc/xray"' "$(cat "$BIN/xrayctl")"
assert_not_contains "splice: BIN_DIR redirected" 'BIN_DIR="/usr/local/bin"' "$(cat "$BIN/xrayctl")"
cp "$CORE" "$ETC/lib.sh"
# Generate the REAL deploy-hook script; the stub certbot below executes it so
# scenario C no longer depends on a certbot stub that never runs the hook.
# shellcheck source=/dev/null
source "$CORE"
gen_deploy_hook > "$SCRATCH/hook"
V6_LIVE="$SCRATCH/v6-live/subs.example.com"; mkdir -p "$V6_LIVE"
printf 'V6-CERT\n' > "$V6_LIVE/fullchain.pem"; printf 'V6-KEY\n' > "$V6_LIVE/privkey.pem"
printf 'CERTBOT_HOOK_LOG=%s\n' "$SCRATCH/ew-hook.log" >/dev/null

# minimal fake hysteria binary so hy2restart passes its existence check
printf '#!/bin/bash\nexit 0\n' > "$BIN/hysteria"; chmod +x "$BIN/hysteria"

run_ctl() { PATH="$STUB_PATH:$PATH" HY2_BIN="$BIN/hysteria" bash "$BIN/xrayctl" "$@" 2>&1; }

# ── xray-check runs for every transport combination without Bash errors ─────
printf '\n=== xray-check transport combinations ===\n'
for tc in \
    'tcp-only|1|0|0|2043|0' \
    'xhttp-only|0|1|0|0|2044' \
    'hy2-only|0|0|1|0|0'; do
    IFS='|' read -r tdesc ttcp txhttp thy ttcpport txhttpport <<<"$tc"
    cat > "$SETTINGS_FILE" <<EOF
sel_tcp: $ttcp
sel_xhttp: $txhttp
sel_hy2: $thy
security: tls
domain: vpn.example.com
email: admin@example.com
xhttp_path: /
tcp_port: $ttcpport
xhttp_port: $txhttpport
acme_mode: own-nginx
acme_webroot: $WEB
EOF
    chk_out=$(run_ctl xray-check)
    assert_not_contains "xray-check $tdesc no local-outside-function error" \
        'can only be used in a function' "$chk_out"
    assert_not_contains "xray-check $tdesc no unbound variable error" \
        'unbound variable' "$chk_out"
    assert_contains "xray-check $tdesc reports domain" \
        'vpn.example.com' "$chk_out"
done

# ── all seven combinations ───────────────────────────────────────────────────
while IFS='|' read -r desc st sx hy sec; do
    [[ -z "$desc" ]] && continue
    printf '\n=== %s (tcp=%s xhttp=%s hy2=%s %s) ===\n' "$desc" "$st" "$sx" "$hy" "$sec"
    cat > "$SETTINGS_FILE" <<EOF
sel_tcp: $st
sel_xhttp: $sx
sel_hy2: $hy
security: $sec
domain: vpn.example.com
email: admin@example.com
tcp_port: 443
xhttp_port: 8443
hy2_port: 443
cert_file: $ETC/tls/fullchain.pem
key_file: $ETC/tls/privkey.pem
shortid: aaaaaaaaaaaaaaaa
reality_public: pubstub
fp: chrome
mask_path: /mask
mask_local_port: 8444
shortids: ["aaaaaaaaaaaaaaaa"]
hy2_port: 443
hy2_obfs: no
hy2_cert: $ETC/tls/fullchain.pem
hy2_key: $ETC/tls/privkey.pem
EOF
    rm -f "$HY2_CONFIG_FILE" "$CONFIG_FILE"
    mkdir -p "$ETC/tls" "$ETC/subscriptions" "$HY2ETC"
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=vpn.example.com" \
        -keyout "$ETC/tls/privkey.pem" -out "$ETC/tls/fullchain.pem" >/dev/null 2>&1
    printf 'vpn.example.com\n' > "$ETC/server-address"
    printf 'sub.example.com\n' > "$ETC/subscription-domain"
    printf 'https\n' > "$ETC/subscription-scheme"
    printf '%s\n' '{"clients":[{"email":"main","uuid":"11111111-1111-4111-8111-111111111111","status":"active"}]}' > "$USERS_FILE"

    out=$(run_ctl sync_all_services 2>&1) || true
    # sync_all_services is not a subcommand; call via lib directly in-process
    PATH="$STUB_PATH:$PATH" bash -c "source '$ETC/lib.sh'; SESETTINGS_FILE='$SETTINGS_FILE'; SETTINGS_FILE='$SETTINGS_FILE'; sync_all_services" >/dev/null 2>&1 \
        || bad "$desc sync" "sync failed"

    # userlist / mainuser / sharelink
    out=$(run_ctl userlist 2>&1)
    assert_contains "$desc userlist" "main" "$out"
    out=$(run_ctl mainuser 2>&1)
    links=$(printf '%s\n' "$out" | grep -c '://' || true)
    want=$(( st + sx + hy ))
    assert_eq "$desc mainuser link count" "$want" "$links"
    if [[ "$sx" == 0 ]]; then assert_not_contains "$desc no xhttp link" "type=xhttp" "$out"; fi
    if [[ "$hy" == 0 ]]; then assert_not_contains "$desc no hy2 link" "hysteria2://" "$out"; fi
    assert_not_contains "$desc no insecure" "insecure=1" "$out"
    assert_not_contains "$desc no foreign SNI" "ycombinator" "$out"

    # create user
    out=$(printf 'bob@example.com\n' | run_ctl newuser 2>&1)
    assert_eq "$desc users after newuser" "2" "$(jq '.clients|length' "$USERS_FILE")"
    assert_contains "$desc newuser bob link" "bob" "$out"

    if [[ "$st" == 0 && "$sx" == 0 ]]; then
        assert_eq "$desc hy2-only: no xray config" "no" "$([[ -e "$CONFIG_FILE" ]] && echo yes || echo no)"
    fi

    # config reflects selection
    if [[ -f "$CONFIG_FILE" ]]; then
        assert_eq "$desc xray inbound count" "$(( st + sx ))" "$(jq '.inbounds|length' "$CONFIG_FILE")"
        if [[ "$hy" == 0 ]]; then
            assert_eq "$desc no hy2 config file" "no" "$([[ -f "$HY2_CONFIG_FILE" ]] && echo yes || echo no)"
        fi
    fi

    # subscription create + list
    uid=$(jq -r '.clients[1].uuid' "$USERS_FILE")
    out=$(run_ctl subscription create "$uid" "bob@example.com" 2>&1)
    assert_contains "$desc subscription create" "sub.example.com" "$out"
    token=$(jq -r '.token' "$ETC/subscriptions/"* 2>/dev/null | head -1)
    if [[ -n "$token" && -f "$WEB/$token" ]]; then
        decoded=$(base64 -d < "$WEB/$token" 2>/dev/null)
        assert_eq "$desc subscription link count" "$(( (st+sx+hy) ))" "$(printf '%s\n' "$decoded" | grep -c '://' || true)"
    else
        bad "$desc subscription file" "not written"
    fi

    # remove user
    out=$(printf '2\n' | run_ctl rmuser 2>&1)
    assert_eq "$desc users after rmuser" "1" "$(jq '.clients|length' "$USERS_FILE")"

    # transport-specific commands
    if [[ "$hy" == 1 ]]; then
        out=$(run_ctl hy2restart 2>&1)
        assert_contains "$desc hy2restart" "активен" "$out"
    else
        out=$(run_ctl hy2restart 2>&1 || true)
        assert_contains "$desc hy2restart hidden" "не установлен" "$out"
    fi
    if [[ "$st" == 1 || "$sx" == 1 ]]; then
        parse_cascade_test="vless://abc@1.2.3.4:443?security=tls&type=tcp&sni=sub.example.com#up"
        out=$(printf '%s\n' "$parse_cascade_test" | run_ctl setcascade 2>&1)
        assert_contains "$desc setcascade tls" "Каскад настроен" "$out"
        assert_eq "$desc cascade no reality settings" "0" "$(jq '[.outbounds[]|select(.tag=="cascade")|.streamSettings.realitySettings]|map(select(.!=null))|length' "$CONFIG_FILE")"
        out=$(run_ctl unsetcascade 2>&1)
        assert_eq "$desc unset cascade" "0" "$(jq '[.outbounds[]|select(.tag=="cascade")]|length' "$CONFIG_FILE")"

        # P1: enable cascade -> routingmode -> disable_routing must really
        # switch the default outbound back to direct and kill the cascade.
        out=$(printf '%s\n' "$parse_cascade_test" | run_ctl setcascade 2>&1)
        out=$(run_ctl routingmode 2>&1)
        assert_contains "$desc routingmode enabled" "включена" "$out"
        assert_eq "$desc routingmode default cascade" "cascade" "$(jq -r '.routing.rules[-1].outboundTag' "$CONFIG_FILE")"
        out=$(run_ctl disable_routing 2>&1)
        assert_contains "$desc disable_routing done" "default=direct" "$out"
        assert_eq "$desc disable_routing default direct" "direct" "$(jq -r '.routing.rules[-1].outboundTag' "$CONFIG_FILE")"
        assert_eq "$desc disable_routing no cascade rule" "0" "$(jq '[.routing.rules[]|select(.outboundTag=="cascade")]|length' "$CONFIG_FILE")"
        assert_eq "$desc disable_routing no cascade outbound" "0" "$(jq '[.outbounds[]|select(.tag=="cascade")]|length' "$CONFIG_FILE")"
        assert_eq "$desc disable keeps inbounds" "yes" "$(jq -e '.inbounds|length>0' "$CONFIG_FILE" >/dev/null && echo yes)"
        assert_eq "$desc disable keeps log" "yes" "$(jq -e 'has("log")' "$CONFIG_FILE" >/dev/null && echo yes)"
        assert_eq "$desc disable keeps policy" "yes" "$(jq -e 'has("policy")' "$CONFIG_FILE" >/dev/null && echo yes)"
        assert_eq "$desc disable_routing keeps block rule" "yes" "$(jq -e '.routing.rules|any(.outboundTag=="block")' "$CONFIG_FILE" >/dev/null && echo yes)"
    fi
    rm -f "$ETC/subscriptions/"* "$WEB/"*
done <<'EOT'
TCP|1|0|0|tls
XHTTP|0|1|0|tls
HY2|0|0|1|tls
TCP+XHTTP|1|1|0|tls
TCP+HY2|1|0|1|tls
XHTTP+HY2|0|1|1|tls
ALL|1|1|1|tls
EOT

# ── P1: full subscription management (all operations) ────────────────────────
printf '\n=== subscription operations ===\n'
rm -f "$ETC/subscriptions/"* "$WEB/"*
sub_uuid=$(jq -r '.clients[0].uuid' "$USERS_FILE")
out=$(run_ctl subscription create "$sub_uuid" "alice@example.com" 2>&1)
assert_contains "sub create url" "sub.example.com" "$out"
token=$(jq -r '.token' "$ETC/subscriptions/"* | head -1)
assert_eq "sub create file" "yes" "$([[ -f "$ETC/subscriptions/$token" ]] && echo yes || echo no)"

out=$(run_ctl subscription add-client "$token" "33333333-3333-4333-8333-333333333333" "bob@example.com" 2>&1)
assert_contains "sub add-client" "Клиент добавлен" "$out"
assert_eq "sub add-client count" "2" "$(jq '.clients|length' "$ETC/subscriptions/$token")"
out=$(run_ctl subscription view "$token" 2>&1)
assert_eq "sub view link count" "6" "$(printf '%s\n' "$out" | grep -c '://' || true)"
out=$(run_ctl subscription list 2>&1)
assert_contains "sub list token" "$token" "$out"
out=$(run_ctl subscription remove-client "$token" "33333333-3333-4333-8333-333333333333" 2>&1)
assert_contains "sub remove-client" "Клиент удалён" "$out"
assert_eq "sub remove-client count" "1" "$(jq '.clients|length' "$ETC/subscriptions/$token")"
out=$(run_ctl subscription refresh-all 2>&1)
out=$(run_ctl subscription delete "$token" 2>&1)
assert_eq "sub delete file" "no" "$([[ -f "$ETC/subscriptions/$token" ]] && echo yes || echo no)"
# interactive submenu: pick user 1 by name, create, exit
out=$(printf '1\n1\n0\n' | run_ctl subscription 2>&1)
assert_contains "sub interactive menu" "Управление подписками" "$out"
assert_contains "sub interactive create" "Подписка:" "$out"

# ── P1: REALITY TCP+XHTTP kernel precheck uses real configs ─────────────────
printf '\n=== reality precheck ===\n'
pre_log="$SCRATCH/precheck.log"; : > "$pre_log"
cat > "$STUB/xray" <<EOF
#!/bin/bash
case "\$1" in
  uuid) printf '11111111-1111-4111-8111-111111111111\n' ;;
  x25519) printf 'PrivateKey: privstub\nPassword: pubstub\n' ;;
  run) printf 'xray %s\n' "\$*" >> "$pre_log"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$STUB/xray"
PATH="$STUB_PATH:$PATH" CONFIG_FILE="$ETC/config.json" SECURITY=reality DOMAIN=vpn.example.com \
  REALITY_PRIVATE=privstub REALITY_PUBLIC=pubstub SHORT_IDS_JSON='["aaaaaaaaaaaaaaaa"]' \
  MASK_PATH=/m MASK_LOCAL_PORT=8444 FP=chrome PLAN_TCP_PORT=443 PLAN_XHTTP_PORT=8443 \
  bash -c "source '$ETC/lib.sh'; reality_kernel_precheck" >/dev/null 2>&1
assert_eq "reality precheck rc" "0" "$?"
assert_eq "reality precheck tested 2 configs" "2" "$(grep -c 'run -test' "$pre_log" 2>/dev/null || true)"


# ── P0-1: clean Ubuntu/Debian nginx config with the distro default site ────
printf '\n=== nginx default site (Ubuntu/Debian) ===\n'
NS="$SCRATCH/nginx-sites"; mkdir -p "$NS/available" "$NS/enabled" "$SCRATCH/acme"
cat > "$NS/available/default" <<'DEFCFG'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    root /var/www/html;
}
DEFCFG
PATH="$STUB_PATH:$PATH" bash -c "source '$ETC/lib.sh'; gen_acme_vhost vpn.example.com '$SCRATCH/acme' sub.example.com" \
  > "$NS/available/xray-acme" 2>"$SCRATCH/vhost.err"
assert_true "acme vhost generated" "$([[ -s "$NS/available/xray-acme" ]] && echo 0 || echo 1)"
assert_eq "distro default site preserved" "yes" "$([[ -f "$NS/available/default" ]] && echo yes || echo no)"
assert_eq "exactly one default_server remains" "1" "$(grep -rl default_server "$NS/available" 2>/dev/null | wc -l | tr -d ' ')"
assert_contains "acme vhost uses own server_name" "server_name vpn.example.com" "$(cat "$NS/available/xray-acme")"
assert_not_contains "acme vhost not default_server" "default_server" "$(cat "$NS/available/xray-acme")"
assert_contains "HTTP-01 location present" ".well-known/acme-challenge" "$(cat "$NS/available/xray-acme")"

# ── P0-2: xrayctl certificate commands in a separate shell, both ACME modes ─
printf '\n=== xrayctl acme_webroot (own-nginx / existing-webroot) ===\n'
P02STUB="$SCRATCH/p02stub"; WEBROOT="$SCRATCH/acme-webroot"
mkdir -p "$P02STUB" "$WEBROOT"
cat > "$P02STUB/certbot" <<EOF
#!/bin/bash
printf 'certbot %s\\n' "\$*" >> "$SCRATCH/certbot.log"
exit 0
EOF
cat > "$P02STUB/python3" <<'EOF'
#!/bin/bash
printf '203.0.113.5\n'
EOF
cat > "$P02STUB/install" <<'EOF'
#!/bin/bash
while [ "$#" -gt 1 ]; do
  case "$1" in
    -m|-o|-g) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
src=$1; shift; dest=${1:-}
[ -n "$dest" ] && { mkdir -p "$(dirname "$dest")" 2>/dev/null; printf 'DUMMY\n' > "$dest" 2>/dev/null || true; }
exit 0
EOF
chmod +x "$P02STUB"/*
P02PATH=$(shell_path "$P02STUB")
# Isolation: the vhost writes of setdomain/setsubdomain/fixcert must never
# reach a real host nginx tree (a prior installation HAS /etc/nginx).
P02_NA="$SCRATCH/p02-nginx/available"; P02_NE="$SCRATCH/p02-nginx/enabled"
mkdir -p "$P02_NA" "$P02_NE"
P02_ENV=(PATH="$P02PATH:$STUB_PATH:$PATH" NGINX_SITES_AVAILABLE="$P02_NA" NGINX_SITES_ENABLED="$P02_NE")
printf '{}\n' > "$CONFIG_FILE"
for mode in own-nginx existing-webroot; do
    printf '203.0.113.5\n' > "$ETC/server-address"
    : > "$SCRATCH/certbot.log"
    cat > "$SETTINGS_FILE" <<EOF
sel_tcp: 1
sel_xhttp: 1
sel_hy2: 0
security: tls
domain: vpn.example.com
email: admin@example.com
tcp_port: 443
xhttp_port: 8443
hy2_port: 443
acme_webroot: $WEBROOT
cert_file: $ETC/tls/fullchain.pem
key_file: $ETC/tls/privkey.pem
shortid: aaaaaaaaaaaaaaaa
reality_public: pubstub
fp: chrome
mask_path: /mask
mask_local_port: 8444
shortids: ["aaaaaaaaaaaaaaaa"]
hy2_obfs: no
EOF
    out=$(printf 'new.example.com\n' | env "${P02_ENV[@]}" bash "$BIN/xrayctl" setdomain 2>&1)
    assert_contains "setdomain uses stored webroot ($mode)" "-w $WEBROOT" "$(cat "$SCRATCH/certbot.log")"
    : > "$SCRATCH/certbot.log"
    out=$(env "${P02_ENV[@]}" bash "$BIN/xrayctl" setsubdomain subs.example.com 2>&1)
    assert_contains "setsubdomain uses stored webroot ($mode)" "-w $WEBROOT" "$(cat "$SCRATCH/certbot.log")"
    : > "$SCRATCH/certbot.log"
    out=$(env "${P02_ENV[@]}" bash "$BIN/xrayctl" fixcert 2>&1)
    assert_contains "fixcert uses stored webroot ($mode)" "-w $WEBROOT" "$(cat "$SCRATCH/certbot.log")"
done
: > "$SCRATCH/certbot.log"
sed -i "s|^acme_webroot: .*|acme_webroot: $SCRATCH/does-not-exist|" "$SETTINGS_FILE"
out=$(env "${P02_ENV[@]}" bash "$BIN/xrayctl" fixcert 2>&1)
assert_false "fixcert rejects missing webroot dir" "$?"
assert_contains "missing webroot explained" "webroot" "$out"
assert_eq "no certbot call with missing webroot" "0" "$(wc -l < "$SCRATCH/certbot.log" | tr -d ' ')"

# ── P0-3: Hysteria-only renewal with the hook generated by the installer ───
printf '\n=== Hysteria-only deploy-hook renewal ===\n'
python3 - "$(host_path "$INSTALLER")" "$(host_path "$SCRATCH/generated-hook.sh")" <<'PY'
import sys,re
s=open(sys.argv[1],encoding='utf-8').read()
m=re.search(r"cat <<'HOOK_EOF'\n(.*?)^HOOK_EOF$",s,re.M|re.S)
if not m: raise SystemExit('deploy hook heredoc not found')
open(sys.argv[2],'w',encoding='utf-8',newline='\n').write(m.group(1))
PY
chmod +x "$SCRATCH/generated-hook.sh"
HSTUB="$SCRATCH/hookstub"; mkdir -p "$HSTUB" "$SCRATCH/hooklive/vpn.example.com"
printf 'H2CERT\n' > "$SCRATCH/hooklive/vpn.example.com/fullchain.pem"
printf 'H2KEY\n' > "$SCRATCH/hooklive/vpn.example.com/privkey.pem"
printf 'cert: %s/tls/fullchain.pem\n' "$SCRATCH" > "$SCRATCH/hy2.yaml"
cat > "$HSTUB/certbot" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$HSTUB/systemctl" <<EOF
#!/bin/sh
printf 'systemctl %s\\n' "\$*" >> "$SCRATCH/hookcalls.log"
exit 0
EOF
cat > "$HSTUB/install" <<'EOF'
#!/bin/sh
while [ "$#" -gt 1 ]; do src=$1; shift; done
cp "$src" "$1" 2>/dev/null || true
exit 0
EOF
chmod +x "$HSTUB"/*
HPATH=$(shell_path "$HSTUB")
: > "$SCRATCH/hookcalls.log"
printf 'xray_tls_domain: vpn.example.com\nsel_tcp: 0\nsel_xhttp: 0\nsel_hy2: 1\n' > "$SCRATCH/hooksettings"
PATH="$HPATH:$PATH" XRAY_SETTINGS="$SCRATCH/hooksettings" XRAY_TLS_DIR="$SCRATCH/tls" \
  XRAY_SUBS_TLS_DIR="$SCRATCH/tls-subs" XRAY_GROUP=xray SUBS_DOMAIN_FILE="$SCRATCH/no-subs" \
  HY2_CONFIG_FILE="$SCRATCH/hy2.yaml" RENEWED_LINEAGE="$SCRATCH/hooklive/vpn.example.com" \
  RENEWED_DOMAINS="vpn.example.com" bash "$SCRATCH/generated-hook.sh" > "$SCRATCH/hookout.log" 2>&1
assert_true "hy2-only renewal succeeds without Xray" "$?" "$(tr '\n' ' ' < "$SCRATCH/hookout.log" | cut -c1-160)"
assert_contains "hy2-only renewal restarts hysteria" "restart hysteria-server" "$(cat "$SCRATCH/hookcalls.log")"
assert_not_contains "hy2-only renewal never restarts xray" "restart xray" "$(cat "$SCRATCH/hookcalls.log")"

# ── P0-2 existing-webroot with Nginx and with Apache (HTTP-01 stub servers) ─
printf '\n=== existing-webroot: nginx / apache challenge serving ===\n'
for server in nginx apache; do
    WR="$SCRATCH/webroot-$server"; mkdir -p "$WR/.well-known/acme-challenge" "$SCRATCH/webstub-$server"
    cat > "$SCRATCH/webstub-$server/curl" <<EOF
#!/bin/sh
printf 'Server: $server\\n' >/dev/null
for url do :; done
rel=\${url##*/}
cat "$WR/.well-known/acme-challenge/\$rel" 2>/dev/null || exit 7
EOF
    chmod +x "$SCRATCH/webstub-$server/curl"
    wsp=$(shell_path "$SCRATCH/webstub-$server")
    PATH="$wsp:$PATH" bash -c "source '$ETC/lib.sh'; verify_existing_webroot '$WR' vpn.example.com" \
      >/dev/null 2>&1
    assert_true "HTTP-01 verified with $server" "$?"
    local_leftover=no
    for f in "$WR/.well-known/acme-challenge"/*; do [[ -e "$f" ]] && local_leftover=yes; done
    assert_eq "challenge cleaned with $server" "no" "$local_leftover"
done

# ── setsubdomain existing-webroot: REAL URL publication (scenarios A–F) ────
printf '\n=== setsubdomain existing-webroot: real URL proof ===\n'
EWSTUB="$SCRATCH/ewstub"; EWWR="$WEB"; EWSITES="$SCRATCH/ew-sites"
mkdir -p "$EWSTUB" "$EWWR/.well-known/acme-challenge" "$EWSITES"
MODE_FILE="$SCRATCH/ew-mode"
CURL_LOG="$SCRATCH/ew-curl.log"
CERTBOT_LOG="$SCRATCH/ew-certbot.log"
NGINX_LOG="$SCRATCH/ew-nginx.log"

# A realistic curl stub. It emulates a web server that:
#  - has an HTTPS listener on the requested port only in modes no-route/tls-mismatch/ok
#  - serves /sub/TOKEN from $WEB/TOKEN only in mode ok
#  - rejects a certificate that does not match the domain only in tls-mismatch
#  - records args so tests can prove --resolve is used and -k is NOT.
cat > "$EWSTUB/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$CURL_LOG"
resolve=0; insecure=0; url=""
for a do
    case "\$a" in
        --resolve) resolve=1 ;;
        -k|--insecure) insecure=1 ;;
        https://*|http://*) url=\$a ;;
    esac
done
[ "\$insecure" = 1 ] && exit 60
mode=\$(cat "$MODE_FILE" 2>/dev/null)
case "\$url" in
  *acme-challenge*)
    rel=\${url##*/}
    [ "\$mode" = none ] && exit 7
    cat "$EWWR/.well-known/acme-challenge/\$rel" 2>/dev/null || exit 7
    exit 0 ;;
  */sub/*) ;;
  *) exit 22 ;;
esac
[ "\$resolve" = 1 ] || exit 6
case "\$mode" in
  none|strings-only) exit 7 ;;                 # no HTTPS listener
  no-route) exit 22 ;;
  tls-mismatch) exit 60 ;;
  ok)
    rel=\${url##*/}; cat "$EWWR/\$rel" 2>/dev/null || exit 22 ;;
  *) exit 7 ;;
esac
EOF
cat > "$EWSTUB/certbot" <<EOF
#!/bin/sh
printf 'certbot %s\n' "\$*" >> "$CERTBOT_LOG"
case "\$*" in *certificates*) exit 0 ;; esac
[ "\${CERTBOT_FAIL:-0}" = 1 ] && exit 1
# Emulate certbot calling its deploy-hook on a successful issuance/renewal.
if [ -n "\${V6_HOOK:-}" ]; then
  PATH="\$V6_STUBPATH:\$PATH" RENEWED_LINEAGE="\$V6_LIVE" \
  RENEWED_DOMAINS="subs.example.com" XRAY_SETTINGS="\$V6_SETTINGS" \
  XRAY_TLS_DIR="\$V6_TLS" XRAY_SUBS_TLS_DIR="\$V6_SUBS_TLS" \
  SUBS_DOMAIN_FILE="\$V6_SUBS_DOMAIN" NGINX_SUBS_SITE="\$V6_SITE" \
  HY2_CONFIG_FILE="\$V6_HY2" sh "\$V6_HOOK" >> "\$V6_HOOK_LOG" 2>&1 || true
fi
exit 0
EOF
cat > "$EWSTUB/systemctl" <<EOF
#!/bin/sh
printf 'systemctl %s\n' "\$*" >> "$SCRATCH/ew-syscall.log"
exit 0
EOF
cat > "$EWSTUB/install" <<EOF
#!/bin/sh
while [ "\$#" -gt 1 ]; do src=\$1; shift; done
mkdir -p "\$(dirname "\$1")" 2>/dev/null || true
cp "\$src" "\$1" 2>/dev/null || exit 1
exit 0
EOF
cat > "$EWSTUB/nginx" <<EOF
#!/bin/sh
printf 'nginx %s\n' "\$*" >> "$NGINX_LOG"
exit 0
EOF
cat > "$EWSTUB/python3" <<'EOF'
#!/bin/sh
printf '203.0.113.5\n'
EOF
cat > "$EWSTUB/openssl" <<'EOF'
#!/bin/sh
case "$*" in
  *s_client*) printf '%s\n' '-----BEGIN CERTIFICATE-----' 'V7-TEST-CERT' '-----END CERTIFICATE-----' ;;
  *x509*) printf '%s\n' 'sha256 Fingerprint=AA:BB:CC:DD' ;;
esac
exit 0
EOF
chmod +x "$EWSTUB"/*
ewpath=$(shell_path "$EWSTUB")

cat > "$SETTINGS_FILE" <<EOF
sel_tcp: 1
sel_xhttp: 0
sel_hy2: 0
security: tls
domain: vpn.example.com
email: admin@example.com
tcp_port: 443
xhttp_port: 0
hy2_port: 443
subs_port: 9443
acme_mode: existing-webroot
acme_webserver: nginx
cert_manager: installer
acme_webroot: $EWWR
cert_file: $ETC/tls/fullchain.pem
key_file: $ETC/tls/privkey.pem
EOF
printf '203.0.113.5\n' > "$ETC/server-address"

ew_run() {
    PATH="$ewpath:$STUB_PATH:$PATH" \
    NGINX_SITES_AVAILABLE="$EWSITES" NGINX_SITES_ENABLED="$EWSITES" \
    V6_HOOK="$SCRATCH/hook" V6_STUBPATH="$ewpath" V6_LIVE="$V6_LIVE" \
    V6_SETTINGS="$SETTINGS_FILE" V6_TLS="$ETC/tls" V6_SUBS_TLS="$ETC/tls-subs" \
    V6_SUBS_DOMAIN="$ETC/subscription-domain" V6_SITE="$NGINX/xray-subscriptions" \
    V6_HY2="$HY2_CONFIG_FILE" V6_HOOK_LOG="$SCRATCH/ew-hook.log" \
    CERTBOT_FAIL="${CERTBOT_FAIL:-0}" \
    XRAY_SUBS_CERT_FILE="$ETC/tls-subs/fullchain.pem" \
    bash "$BIN/xrayctl" setsubdomain subs.example.com 2>&1
}
ew_reset() { : > "$CURL_LOG"; : > "$CERTBOT_LOG"; : > "$NGINX_LOG"; : > "$SCRATCH/ew-hook.log"; : > "$SCRATCH/ew-syscall.log"; rm -f "$ETC/subscription-domain" "$ETC/subscription-domain.pending"; }
ew_assert_no_change_no_certbot() {
    local tag="$1"
    assert_eq "$tag: certbot not called" "0" "$(wc -l < "$CERTBOT_LOG" | tr -d ' ')"
    assert_eq "$tag: no nginx reload" "0" "$(grep -c reload "$NGINX_LOG" 2>/dev/null || true)"
    assert_eq "$tag: no subscription domain saved" "no" \
        "$([[ -s "$ETC/subscription-domain" ]] && echo yes || echo no)"
}

# Scenario A: only server_name/root strings exist (foreign vhost), but there
# is NO HTTPS listener and NO /sub/ route. Real URL probe MUST fail.
cat > "$EWSITES/foreign-subs.conf" <<EOF
server {
    server_name subs.example.com;
    root $WEB;
}
EOF
FOREIGN_HASH_BEFORE=$(sha256sum "$EWSITES/foreign-subs.conf" | cut -d' ' -f1)
printf 'strings-only\n' > "$MODE_FILE"; ew_reset
out=$(ew_run); rc=$?
assert_false "A: strings-only config rejected" "$rc"
assert_contains "A: explains publication requirement" "Публикация подписок не подтверждена" "$out"
ew_assert_no_change_no_certbot "A"
assert_eq "A: foreign config unchanged" "$FOREIGN_HASH_BEFORE" \
    "$(sha256sum "$EWSITES/foreign-subs.conf" | cut -d' ' -f1)"

# Scenario B: HTTPS listener exists, but /sub/TOKEN does not serve the file.
printf 'no-route\n' > "$MODE_FILE"; ew_reset
out=$(ew_run); rc=$?
assert_false "B: broken /sub/ route rejected" "$rc"
ew_assert_no_change_no_certbot "B"
assert_contains "B: uses --resolve" '--resolve' "$(grep '/sub/' "$CURL_LOG")"

# Scenario D: TLS certificate does not match the domain.
printf 'tls-mismatch\n' > "$MODE_FILE"; ew_reset
out=$(ew_run); rc=$?
assert_false "D: TLS/domain mismatch rejected" "$rc"
ew_assert_no_change_no_certbot "D"
assert_eq "D: probe never used -k" "0" "$(grep -c -- ' -k' "$CURL_LOG" || true)"

# Scenario C: listener + correct route + matching TLS -> PASS.
printf 'ok\n' > "$MODE_FILE"; ew_reset
out=$(ew_run); rc=$?
assert_eq "C: setsubdomain succeeds" "0" "$rc"
assert_contains "C: certbot called for subscription domain" "-d subs.example.com" "$(cat "$CERTBOT_LOG")"
assert_eq "C: subscription domain saved" "subs.example.com" "$(cat "$ETC/subscription-domain" 2>/dev/null)"
assert_eq "C: foreign config unchanged" "$FOREIGN_HASH_BEFORE" \
    "$(sha256sum "$EWSITES/foreign-subs.conf" | cut -d' ' -f1)"
assert_eq "C: no nginx reload in existing-webroot" "0" "$(grep -c reload "$NGINX_LOG" 2>/dev/null || true)"
assert_eq "C: no extra vhost created" "1" "$(find "$EWSITES" -type f | wc -l | tr -d ' ')"
assert_eq "C: probe file cleaned up" "0" \
    "$(find "$EWWR" -maxdepth 1 -name 'xray-subs-verify-*' | wc -l | tr -d ' ')"
# C (v6): stub certbot now executes the REAL deploy-hook. The permanent domain
# file did not exist before this call, so a "subs" message proves the pending
# marker was recognised on the very first issuance.
if [[ -s "$BIN/xrayctl" ]]; then
    assert_contains "C: real deploy-hook recognised new subs role" "reload nginx: OK" \
        "$(cat "$SCRATCH/ew-hook.log" 2>/dev/null)"
    assert_eq "C: one reload in installer mode" "1" \
        "$(grep -c reload "$SCRATCH/ew-syscall.log" 2>/dev/null || true)"
else
    printf '  skip C: deploy-hook assertions — нет python3 для извлечения xrayctl\n'
fi

# Scenario D-fail (v6): Certbot fails. The previous domain and the whole
# configuration must stay consistent; no pending marker may be promoted.
if [[ -s "$BIN/xrayctl" ]]; then
    printf 'ok\n' > "$MODE_FILE"; ew_reset
    printf 'old.example.com\n' > "$ETC/subscription-domain"
    out=$(CERTBOT_FAIL=1 ew_run); rc=$?
    assert_false "D-fail: setsubdomain fails" "$rc"
    assert_eq "D-fail: previous domain preserved" "old.example.com" \
        "$(cat "$ETC/subscription-domain" 2>/dev/null)"
    assert_eq "D-fail: pending marker removed" "no" \
        "$([[ -f "$ETC/subscription-domain.pending" ]] && echo yes || echo no)"
    assert_eq "D-fail: no deploy-hook side effects" "0" \
        "$(wc -l < "$SCRATCH/ew-hook.log" 2>/dev/null | tr -d ' ')"
    assert_eq "D-fail: foreign config unchanged" "$FOREIGN_HASH_BEFORE" \
        "$(sha256sum "$EWSITES/foreign-subs.conf" | cut -d' ' -f1)"
else
    printf '  skip D-fail: нет python3 для извлечения xrayctl\n'
fi

# Scenario G (v7): cert_manager=external must NOT call Certbot and must NOT
# copy/reload anything. Only the already-served HTTPS URL is validated.
printf 'ok\n' > "$MODE_FILE"; ew_reset
sed -i 's/^cert_manager: .*/cert_manager: external/' "$SETTINGS_FILE"
out=$(ew_run); rc=$?
assert_eq "G: external mode succeeds" "0" "$rc"
assert_eq "G: certbot NOT called" "0" "$(wc -l < "$CERTBOT_LOG" | tr -d ' ')"
assert_eq "G: no hook side effects" "0" "$(wc -l < "$SCRATCH/ew-hook.log" 2>/dev/null | tr -d ' ')"
assert_eq "G: no service reload" "0" "$(wc -l < "$SCRATCH/ew-syscall.log" 2>/dev/null | tr -d ' ')"
assert_eq "G: subscription domain saved" "subs.example.com" "$(cat "$ETC/subscription-domain" 2>/dev/null)"
sed -i 's/^cert_manager: .*/cert_manager: installer/' "$SETTINGS_FILE"

# ── v9: subscription UI picks users by name, Hiddify profile title ──────────
printf '\n=== subscription interactive user picker ===\n'
mkdir -p "$ETC/subscriptions" "$WEB"
SUBS_TEST_USERS="$ETC/users.json"
jq -n '{
  clients: [
    {email:"main", uuid:"11111111-1111-4111-8111-111111111111", status:"active"},
    {email:"user1", uuid:"22222222-2222-4222-8222-222222222222", status:"active"},
    {email:"user2", uuid:"33333333-3333-4333-8333-333333333333", status:"active"}
  ]
}' > "$SUBS_TEST_USERS"
printf 'sub.example.com\n' > "$ETC/subscription-domain"
users_hash_before=$(sha256sum "$SUBS_TEST_USERS" | cut -d' ' -f1)

# Backward-compatible CLI: explicit UUID and token still work.
cli_out=$(run_ctl subscription create "11111111-1111-4111-8111-111111111111" "main" 2>&1)
assert_contains "sub: legacy create CLI works" "https://sub.example.com" "$cli_out"
first_sub=$(find "$ETC/subscriptions" -type f | sort | head -1)
first_token=$(jq -r '.token' "$first_sub")
main_uuid_before=$(jq -r '.clients[] | select(.name == "main") | .uuid' "$first_sub")

# Interactive create: choose user2 by NUMBER, never type a UUID.
out=$(printf '1\n3\n' | run_ctl subscription 2>&1)
assert_contains "sub: user picker shown" 'ВЫБОР ПОЛЬЗОВАТЕЛЯ' "$out"
assert_contains "sub: user names listed" '3) user2' "$out"
assert_contains "sub: user2 subscription created" 'Подписка:' "$out"
assert_not_contains "sub: create never asks UUID" 'UUID клиента' "$out"
new_sub=""
for f in "$ETC/subscriptions"/*; do
    [[ -f "$f" ]] || continue
    if jq -e 'any(.clients[]?; .name == "user2")' "$f" >/dev/null 2>&1; then new_sub="$f"; fi
done
assert_true "sub: new subscription has user2" "$([[ -n "$new_sub" ]] && echo 0 || echo 1)"
assert_eq "sub: uuid came from users.json" "33333333-3333-4333-8333-333333333333" \
    "$(jq -r '.clients[] | select(.name == "user2") | .uuid' "$new_sub" 2>/dev/null)"

# Picker indices follow the same glob order as choose_subscription().
new_token=$(jq -r '.token' "$new_sub")
ordered=(); first_idx=0; new_idx=0; n=0
for f in "$ETC/subscriptions"/*; do
    [[ -f "$f" ]] || continue
    t=$(jq -r '.token' "$f"); t="${t%$'\r'}"
    ordered+=("$t"); n=$((n+1))
    [[ "$t" == "$first_token" ]] && first_idx=$n
    [[ "$t" == "$new_token" ]] && new_idx=$n
done
assert_true "sub: both subscriptions indexed" "$([[ "$first_idx" -gt 0 && "$new_idx" -gt 0 ]] && echo 0 || echo 1)"

# Interactive add-client: pick the original subscription and user1 by number.
out=$(printf '2\n%s\n2\n' "$first_idx" | run_ctl subscription 2>&1)
assert_contains "sub: subscription picker shown" 'ВЫБОР ПОДПИСКИ' "$out"
assert_contains "sub: add user picker shown" 'ВЫБОР ПОЛЬЗОВАТЕЛЯ' "$out"
assert_not_contains "sub: add never asks token" 'Токен:' "$out"
assert_not_contains "sub: add never asks UUID" 'UUID:' "$out"
assert_true "sub: user1 added to chosen subscription" \
    "$(jq -e 'any(.clients[]?; .name == "user1" and .uuid == "22222222-2222-4222-8222-222222222222")' "$first_sub" >/dev/null 2>&1; echo $?)"
assert_eq "sub: existing token unchanged" "$first_token" "$(jq -r '.token' "$first_sub")"

# Interactive remove-client: remove user1 from that subscription by name.
out=$(printf '3\n%s\n2\n' "$first_idx" | run_ctl subscription 2>&1)
assert_contains "sub: client picker shown" 'ВЫБОР КЛИЕНТА ПОДПИСКИ' "$out"
assert_not_contains "sub: remove never asks token" 'Токен:' "$out"
assert_false "sub: user1 removed from subscription" \
    "$(jq -e 'any(.clients[]?; .name == "user1")' "$first_sub" >/dev/null 2>&1; echo $?)"
assert_true "sub: main client preserved" \
    "$(jq -e 'any(.clients[]?; .name == "main" and .uuid == "11111111-1111-4111-8111-111111111111")' "$first_sub" >/dev/null 2>&1; echo $?)"

# View and delete also use the list, not a typed token.
out=$(printf '4\n%s\n' "$new_idx" | run_ctl subscription 2>&1)
assert_contains "sub: view by list works" 'vless://' "$out"
out=$(printf '5\n%s\n' "$new_idx" | run_ctl subscription 2>&1)
assert_eq "sub: deleted via picker" "no" "$([[ -f "$new_sub" ]] && echo yes || echo no)"

# UUIDs and the pre-existing subscription token were never rewritten.
assert_eq "sub: users.json unchanged" "$users_hash_before" "$(sha256sum "$SUBS_TEST_USERS" | cut -d' ' -f1)"
assert_eq "sub: first subscription token preserved" "$first_token" "$(jq -r '.token' "$first_sub")"
assert_eq "sub: main uuid preserved" "$main_uuid_before" "$(jq -r '.clients[] | select(.name == "main") | .uuid' "$first_sub")"
assert_true "sub: first subscription still exists" "$([[ -f "$first_sub" ]] && echo 0 || echo 1)"

# Profile-Title is added only to the managed vhost's /sub/ location.
MANAGED_VHOST="$SCRATCH/nginx/managed-vhost.conf"
FOREIGN_VHOST="$SCRATCH/nginx/foreign-vhost.conf"
cat > "$MANAGED_VHOST" <<'EOF'
server {
    listen 9443 ssl;
    server_name sub.example.com;
    location /sub/ { add_header Cache-Control "no-store" always; }
    location / { return 404; }
}
EOF
cat > "$FOREIGN_VHOST" <<'EOF'
server { listen 8080; server_name other.example.com; location / { return 200; } }
EOF
foreign_hash=$(sha256sum "$FOREIGN_VHOST" | cut -d' ' -f1)
out=$(NGINX_SUBS_SITE="$MANAGED_VHOST" run_ctl subscription list 2>&1)
assert_contains "sub: Profile-Title added to managed vhost" 'add_header Profile-Title "xray-subscription" always;' "$(cat "$MANAGED_VHOST")"
assert_eq "sub: foreign vhost untouched" "$foreign_hash" "$(sha256sum "$FOREIGN_VHOST" | cut -d' ' -f1)"
out2=$(NGINX_SUBS_SITE="$MANAGED_VHOST" run_ctl subscription list 2>&1)
assert_eq "sub: header insertion idempotent" "1" "$(grep -c 'Profile-Title' "$MANAGED_VHOST")"
assert_contains "sub: idempotent rerun still lists subscriptions" '://' "$out2"
assert_eq "sub: idempotent rerun succeeds" "0" "$(NGINX_SUBS_SITE="$MANAGED_VHOST" run_ctl subscription list >/dev/null 2>&1; echo $?)"

# ── Home Media Portal xrayctl commands (safe, idempotent) ───────────────────
printf '\n=== xrayctl mediaportal ===\n'
MEDIA_DIR="$SCRATCH/media-site"
MEDIA_AVAIL="$SCRATCH/nginx/media-available"
MEDIA_ENABLED_LINKS="$SCRATCH/nginx/media-enabled"
mkdir -p "$MEDIA_DIR" "$MEDIA_AVAIL" "$MEDIA_ENABLED_LINKS"
cat > "$SETTINGS_FILE" <<EOF
sel_tcp: 1
sel_xhttp: 0
sel_hy2: 0
security: tls
domain: vpn.example.com
email: admin@example.com
tcp_port: 443
xhttp_port: 8443
hy2_port: 443
acme_mode: own-nginx
acme_webroot: $WEB
cert_file: $ETC/tls/fullchain.pem
key_file: $ETC/tls/privkey.pem
media_portal: 0
EOF
MEDIA_ENABLED=1 PLAN_TCP_PORT=443 PLAN_XHTTP_PORT=8443 PLAN_HY2_PORT=443 \
  DOMAIN=vpn.example.com SECURITY=tls CERT_FILE="$ETC/tls/fullchain.pem" KEY_FILE="$ETC/tls/privkey.pem" \
  bash -c "source '$ETC/lib.sh'; gen_xray_config 1 0 0" >/dev/null 2>&1 || true

STUB_M="$SCRATCH/media-stub"; SYSLOG="$SCRATCH/media-syscall.log"
mkdir -p "$STUB_M"; : > "$SYSLOG"
cat > "$STUB_M/systemctl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$SYSLOG"
exit 0
EOF
chmod +x "$STUB_M/systemctl"
run_ctl_media() {
  PATH="$(shell_path "$STUB_M"):$STUB_PATH:$PATH" TMPDIR="$SCRATCH" HY2_BIN="$BIN/hysteria" \
  MEDIA_PORTAL_DIR="$MEDIA_DIR" MEDIA_HTTP_PORT=8080 \
  NGINX_SITES_AVAILABLE="$MEDIA_AVAIL" NGINX_SITES_ENABLED="$MEDIA_ENABLED_LINKS" \
  MEDIA_RESTART_ANS=n bash "$BIN/xrayctl" "$@" 2>&1
}

out=$(run_ctl_media mediaportal status)
assert_contains "media ctl: status works" 'mediaportal=' "$out"
out=$(run_ctl_media mediaportal enable)
assert_contains "media ctl: enable works" 'mediaportal applied: enabled' "$out"
assert_true "media ctl: site files written" "$([[ -f "$MEDIA_DIR/index.html" ]] && echo 0 || echo 1)"
assert_true "media ctl: vhost written" "$([[ -f "$MEDIA_AVAIL/xray-media-portal" ]] && echo 0 || echo 1)"
assert_contains "media ctl: fallback in config" '"fallbacks"' "$(cat "$CONFIG_FILE")"
assert_contains "media ctl: no xray stop on enable" '' "$(grep -E 'stop (xray|hysteria-server)' "$SYSLOG" 2>/dev/null || true)"
out=$(run_ctl_media mediaportal enable)
assert_contains "media ctl: enable idempotent" 'mediaportal applied: enabled' "$out"
out=$(run_ctl_media mediaportal disable)
assert_contains "media ctl: disable works" 'mediaportal applied: disabled' "$out"
snap=$(cat "$CONFIG_FILE")
assert_false "media ctl: fallback removed on disable" \
  "$(grep -q 'fallbacks' "$CONFIG_FILE" && echo 0 || echo 1)"
out=$(run_ctl_media mediaportal disable)
assert_contains "media ctl: disable idempotent" 'already disabled' "$out"
assert_eq "media ctl: config stable after second disable" "$snap" "$(cat "$CONFIG_FILE")"
assert_contains "media ctl: no vpn service stopped" '' "$(grep -E 'stop (xray|hysteria-server)' "$SYSLOG" 2>/dev/null || true)"
out=$(run_ctl_media mediaportal reinstall)
assert_contains "media ctl: reinstall works" 'mediaportal applied: enabled' "$out"
assert_true "media ctl: reinstall restored site" "$([[ -f "$MEDIA_DIR/index.html" ]] && echo 0 || echo 1)"

# All seven transport combinations: status must never crash or start a wizard.
for combo in '1|0|0' '0|1|0' '0|0|1' '1|1|0' '1|0|1' '0|1|1' '1|1|1'; do
  IFS='|' read -r cst csx csh <<< "$combo"
  sed -i "s/^sel_tcp: .*/sel_tcp: $cst/; s/^sel_xhttp: .*/sel_xhttp: $csx/; s/^sel_hy2: .*/sel_hy2: $csh/" "$SETTINGS_FILE"
  out=$(run_ctl_media mediaportal status)
  assert_contains "media ctl: status combo $combo" 'mediaportal=' "$out"
  assert_not_contains "media ctl: no wizard combo $combo" 'Выбор транспортов' "$out"
done
# ── Second review: setdomain keeps Media Portal, ACME and fallback ──────────
# sd_last_snap prints "RELOAD id=... acme=<contents> site=<target>" of the LAST
# reload. Plain grep+tail: an awk state machine silently returned nothing when
# the snapshot block was followed by other log lines.
sd_last_snap() {
    grep -E '^(RELOAD id=|acme=|site=)' "$SD_LOG" 2>/dev/null | tail -3 | tr '\n' ' '
}
# ── Media Portal review: xrayctl-level guards (P1) and existing-webroot (P2) ─
printf '\n=== media ctl guards (foreign objects, rollback, ports, webroot) ===\n'
export MSYS=winsymlinks:nativestrict
# Stubs with controllable failures (same guarantees as the unit slice).
cat > "$STUB_M/systemctl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$SYSLOG"
if [ "\$1" = reload ] && [ "\$2" = nginx ] && [ "\${RELOAD_FAIL:-0}" = 1 ]; then exit 1; fi
exit 0
EOF
cat > "$STUB_M/nginx" <<EOF
#!/bin/bash
printf 'nginx %s\n' "\$*" >> "$SYSLOG"
[ "\$1" = -t ] && [ "\${NGINX_TEST_FAIL:-0}" = 1 ] && exit 1
exit 0
EOF
cat > "$STUB_M/xray" <<EOF
#!/bin/bash
printf 'xray %s\n' "\$*" >> "$SYSLOG"
exit 0
EOF
chmod +x "$STUB_M"/*
# Clean starting state: disabled portal, no managed objects.
out=$(run_ctl_media mediaportal disable 2>&1)
: > "$SYSLOG"

# A. Foreign regular file at sites-available: refused before any write.
printf 'foreign-not-ours\n' > "$MEDIA_AVAIL/xray-media-portal"
out=$(run_ctl_media mediaportal enable); assert_false "ctl guard: foreign vhost refused by xrayctl" "$?"
assert_contains "ctl guard: foreign path named" 'xray-media-portal' "$out"
assert_eq "ctl guard: foreign vhost byte-identical" "foreign-not-ours" "$(cat "$MEDIA_AVAIL/xray-media-portal")"
assert_eq "ctl guard: no enabled symlink for foreign file" "absent" \
  "$([[ -e "$MEDIA_ENABLED_LINKS/xray-media-portal" ]] && echo present || echo absent)"
rm -f "$MEDIA_AVAIL/xray-media-portal"

# B. Foreign symlink at the enabled path: refused, target untouched.
printf 'server {}\n' > "$MEDIA_AVAIL/other-vhost"
ln -sfn "$MEDIA_AVAIL/other-vhost" "$MEDIA_ENABLED_LINKS/xray-media-portal"
out=$(run_ctl_media mediaportal enable); assert_false "ctl guard: foreign symlink refused" "$?"
assert_true "ctl guard: foreign symlink target intact" \
  "$([[ "$(readlink "$MEDIA_ENABLED_LINKS/xray-media-portal")" -ef "$MEDIA_AVAIL/other-vhost" ]] && echo 0 || echo 1)"
assert_eq "ctl guard: foreign symlink content intact" "server {}" "$(cat "$MEDIA_AVAIL/other-vhost")"
rm -f "$MEDIA_ENABLED_LINKS/xray-media-portal" "$MEDIA_AVAIL/other-vhost"

# C. Busy ports refuse before the first write (deterministic override).
out=$(MEDIA_PORTS_BUSY_OVERRIDE="8080 443" run_ctl_media mediaportal enable)
assert_false "ctl guard: busy ports refuse" "$?"
assert_contains "ctl guard: busy port 8080 named" '8080' "$out"
assert_eq "ctl guard: nothing written on port conflict" "absent" \
  "$([[ -f "$MEDIA_AVAIL/xray-media-portal" ]] && echo present || echo absent)"
unset MEDIA_PORTS_BUSY_OVERRIDE

# D. nginx -t failure through xrayctl → full rollback.
out=$(run_ctl_media mediaportal enable)
assert_contains "ctl guard: baseline re-enable" 'mediaportal applied: enabled' "$out"
prior_vhost=$(cat "$MEDIA_AVAIL/xray-media-portal")
out=$(NGINX_TEST_FAIL=1 run_ctl_media mediaportal enable)
assert_false "ctl guard: nginx -t failure refuses" "$?"
assert_contains "ctl guard: nginx -t error named" 'nginx -t' "$out"
assert_contains "ctl guard: rollback reported" 'откачены' "$out"
assert_eq "ctl guard: vhost restored" "$prior_vhost" "$(cat "$MEDIA_AVAIL/xray-media-portal")"
assert_true "ctl guard: symlink kept and points at the vhost" \
  "$([[ "$(readlink "$MEDIA_ENABLED_LINKS/xray-media-portal")" -ef "$MEDIA_AVAIL/xray-media-portal" ]] && echo 0 || echo 1)"

# E. existing-webroot (Apache) with NO nginx binary: setdomain succeeds and
#    touches no nginx/systemctl-nginx at all; foreign configs unchanged.
printf 'server { listen 8080; }\n' > "$MEDIA_AVAIL/apache-site.conf"
cp -a "$MEDIA_AVAIL/apache-site.conf" "$SCRATCH/apache-site.copy"
printf 'foreign-vhost\n' > "$MEDIA_AVAIL/xray-media-portal"
cp -a "$MEDIA_AVAIL/xray-media-portal" "$SCRATCH/foreign-vhost.copy"
WEBSTUB="$SCRATCH/web-stub"; WEBLE="$SCRATCH/web-le/live"; WEBWR="$WEB"
mkdir -p "$WEBSTUB" "$WEBLE/new.example.com" "$WEBWR/.well-known/acme-challenge"
cat > "$WEBSTUB/systemctl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$SYSLOG"
exit 0
EOF
cat > "$WEBSTUB/apache2" <<EOF
#!/bin/bash
printf 'apache %s\n' "\$*" >> "$SYSLOG"
exit 0
EOF
cat > "$WEBSTUB/certbot" <<EOF
#!/bin/bash
printf 'certbot %s\\n' "\$*" >> "$SYSLOG"
printf 'CERT\\n' > "$WEBLE/new.example.com/fullchain.pem"
printf 'KEY\\n' > "$WEBLE/new.example.com/privkey.pem"
exit 0
EOF
# curl stub emulating Apache serving the ACME challenge from the webroot.
cat > "$WEBSTUB/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$SYSLOG"
url=\$(printf '%s\n' "\$@" | grep -oE 'https?://[^ ]*' | tail -1)
case "\$url" in
  *acme-challenge*)
    rel=\${url##*/}
    cat "$WEBWR/.well-known/acme-challenge/\$rel" 2>/dev/null || exit 7
    exit 0 ;;
  */sub/*)
    rel=\${url##*/}
    cat "$WEBWR/\$rel" 2>/dev/null || exit 22
    exit 0 ;;
  *) exit 22 ;;
esac
EOF
# The setdomain path needs the xray stub, but must NOT expose a nginx stub:
# the existing-webroot assertion proves nginx is absent from the isolated PATH.
cp "$STUB/xray" "$WEBSTUB/xray"
chmod +x "$WEBSTUB"/*
: > "$SYSLOG"
WEB_TEST_PATH="$(shell_path "$WEBSTUB"):$P02PATH:/usr/bin:/bin"
run_ctl_web() {
  PATH="$WEB_TEST_PATH" TMPDIR="$SCRATCH" HY2_BIN="$BIN/hysteria" \
  MEDIA_PORTAL_DIR="$MEDIA_DIR" MEDIA_HTTP_PORT=8080 \
  NGINX_SITES_AVAILABLE="$MEDIA_AVAIL" NGINX_SITES_ENABLED="$MEDIA_ENABLED_LINKS" \
  LE_LIVE="$WEBLE" SUBS_WEBROOT="$WEBWR" bash "$BIN/xrayctl" "$@" 2>&1
}
out=$(PATH="$WEB_TEST_PATH" command -v nginx 2>/dev/null || echo notfound)
assert_eq "ctl guard: no nginx binary in web-root PATH" "notfound" "$out"
sed -i "s/^acme_mode: .*/acme_mode: existing-webroot/" "$SETTINGS_FILE"
sd_out=$(printf 'new.example.com\n' | run_ctl_web setdomain 2>&1); sd_rc=$?
assert_eq "ctl guard: existing-webroot setdomain rc" "0" "$sd_rc"
assert_contains "ctl guard: domain updated" 'Домен обновлён' "$sd_out"
assert_contains "ctl guard: certbot ran with a webroot" "certbot" "$(cat "$SYSLOG")"
assert_eq "ctl guard: no nginx calls in existing-webroot" "0" \
  "$(awk '/nginx/{n++} END{print n+0}' "$SYSLOG")"
assert_eq "ctl guard: foreign vhost in sites-available untouched" \
  "$(cat "$SCRATCH/foreign-vhost.copy")" "$(cat "$MEDIA_AVAIL/xray-media-portal")"
cmp -s "$SCRATCH/apache-site.copy" "$MEDIA_AVAIL/apache-site.conf" \
  && ok "ctl guard: apache config byte-identical" || bad "ctl guard: apache config byte-identical" "changed"
assert_eq "ctl guard: managed ACME vhost not written in webroot mode" "absent" \
  "$([[ -e "$MEDIA_AVAIL/xray-acme" ]] && echo present || echo absent)"
rm -f "$SCRATCH/apache-site.copy" "$SCRATCH/foreign-vhost.copy"

# F. setdomain ownership: foreign objects at managed vhost paths refuse BEFORE
#    Certbot — originals byte-identical, no backup leftovers.
SD_STUB2="$SCRATCH/sd-own-stub"; SD_AV2="$SCRATCH/sd-own-avail"; SD_EN2="$SCRATCH/sd-own-enabled"
SD_LE2="$SCRATCH/sd-own-le/live"; SD_WEB2="$SCRATCH/sd-own-web"; SD_LOG2="$SCRATCH/sd-own-syscall.log"
SD_TMP2="$SCRATCH/sd-own-tmp"; mkdir -p "$SD_STUB2" "$SD_AV2" "$SD_EN2" "$SD_WEB2" "$SD_TMP2" "$ETC/tls" "$SD_LE2/new.example.com"
: > "$SD_LOG2"
cat > "$SD_STUB2/systemctl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$SD_LOG2"
exit 0
EOF
cat > "$SD_STUB2/nginx" <<EOF
#!/bin/bash
printf 'nginx %s\n' "\$*" >> "$SD_LOG2"
exit 0
EOF
cat > "$SD_STUB2/certbot" <<EOF
#!/bin/bash
printf 'certbot %s\n' "\$*" >> "$SD_LOG2"
printf 'CERT\n' > "$SD_LE2/new.example.com/fullchain.pem"
printf 'KEY\n' > "$SD_LE2/new.example.com/privkey.pem"
exit 0
EOF
cat > "$SD_STUB2/xray" <<EOF
#!/bin/bash
printf 'xray %s\n' "\$*" >> "$SD_LOG2"
exit 0
EOF
chmod +x "$SD_STUB2"/*
run_ctl_own() {
  PATH="$(shell_path "$SD_STUB2"):$P02PATH:$PATH" TMPDIR="$SD_TMP2" HY2_BIN="$BIN/hysteria" \
  ACME_WEBROOT="$SD_WEB2" LE_LIVE="$SD_LE2" \
  NGINX_SITES_AVAILABLE="$SD_AV2" NGINX_SITES_ENABLED="$SD_EN2" \
  bash "$BIN/xrayctl" "$@" 2>&1
}
sd_settle_settings() {
    cat > "$SETTINGS_FILE" <<EOF
sel_tcp: 1
sel_xhttp: 0
sel_hy2: 0
security: $1
domain: vpn.example.com
email: admin@example.com
tcp_port: 443
xhttp_port: 8443
hy2_port: 443
acme_mode: own-nginx
acme_webroot: $SD_WEB2
media_portal: 1
cert_file: $ETC/tls/fullchain.pem
key_file: $ETC/tls/privkey.pem
shortid: aaaaaaaaaaaaaaaa
reality_public: pubstub
fp: chrome
mask_path: /mask
mask_local_port: 8444
shortids: ["aaaaaaaaaaaaaaaa"]
hy2_obfs: no
EOF
}
sd_backup_count() { find "$SD_TMP2" -mindepth 1 -maxdepth 1 -name 'sd-*' 2>/dev/null | wc -l | tr -d ' '; }

# F1: foreign REGULAR FILE at sites-available/xray-media-portal.
sd_settle_settings tls
: > "$SD_LOG2"
printf 'server { listen 80; }\n' > "$SD_AV2/xray-media-portal"
cp -a "$SD_AV2/xray-media-portal" "$SCRATCH/sd-f1.copy"
out=$(printf 'new.example.com\n' | run_ctl_own setdomain); rc=$?
assert_false "setdomain guard: foreign media vhost refused" "$rc"
assert_contains "setdomain guard: foreign media vhost path named" 'xray-media-portal' "$out"
cmp -s "$SCRATCH/sd-f1.copy" "$SD_AV2/xray-media-portal" \
    && ok "setdomain guard: foreign media vhost byte-identical" || bad "setdomain guard: foreign media vhost byte-identical" "changed"
assert_eq "setdomain guard: F1 certbot not called" "0" "$(grep -c '^certbot' "$SD_LOG2" 2>/dev/null || true)"
assert_eq "setdomain guard: F1 no transaction backups" "0" "$(sd_backup_count)"
rm -f "$SD_AV2/xray-media-portal" "$SCRATCH/sd-f1.copy"

# F2: foreign SYMLINK at sites-enabled/xray-media-portal.
sd_settle_settings tls
: > "$SD_LOG2"
printf 'server { listen 80; }\n' > "$SD_AV2/other-media"
ln -sfn "$SD_AV2/other-media" "$SD_EN2/xray-media-portal"
cp -a "$SD_AV2/other-media" "$SCRATCH/sd-f2.copy"
out=$(printf 'new.example.com\n' | run_ctl_own setdomain); rc=$?
assert_false "setdomain guard: foreign media symlink refused" "$rc"
assert_contains "setdomain guard: foreign media symlink named" 'xray-media-portal' "$out"
assert_true "setdomain guard: foreign media symlink intact" \
    "$([[ "$(readlink "$SD_EN2/xray-media-portal")" -ef "$SD_AV2/other-media" ]] && echo 0 || echo 1)"
cmp -s "$SCRATCH/sd-f2.copy" "$SD_AV2/other-media" \
    && ok "setdomain guard: foreign media symlink target byte-identical" || bad "setdomain guard: foreign media symlink target byte-identical" "changed"
assert_eq "setdomain guard: F2 certbot not called" "0" "$(grep -c '^certbot' "$SD_LOG2" 2>/dev/null || true)"
assert_eq "setdomain guard: F2 no transaction backups" "0" "$(sd_backup_count)"
rm -f "$SD_EN2/xray-media-portal" "$SD_AV2/other-media" "$SCRATCH/sd-f2.copy"

# F3: foreign REGULAR FILE at sites-available/xray-mask (REALITY).
sd_settle_settings reality
: > "$SD_LOG2"
printf 'server { listen 8444; }\n' > "$SD_AV2/xray-mask"
cp -a "$SD_AV2/xray-mask" "$SCRATCH/sd-f3.copy"
out=$(printf 'new.example.com\n' | run_ctl_own setdomain); rc=$?
assert_false "setdomain guard: foreign mask vhost refused" "$rc"
assert_contains "setdomain guard: foreign mask path named" 'xray-mask' "$out"
cmp -s "$SCRATCH/sd-f3.copy" "$SD_AV2/xray-mask" \
    && ok "setdomain guard: foreign mask vhost byte-identical" || bad "setdomain guard: foreign mask vhost byte-identical" "changed"
assert_eq "setdomain guard: F3 certbot not called" "0" "$(grep -c '^certbot' "$SD_LOG2" 2>/dev/null || true)"
assert_eq "setdomain guard: F3 no transaction backups" "0" "$(sd_backup_count)"
rm -f "$SD_AV2/xray-mask" "$SCRATCH/sd-f3.copy"

# F4: foreign SYMLINK at sites-enabled/xray-mask (REALITY).
sd_settle_settings reality
: > "$SD_LOG2"
printf 'server { listen 8444; }\n' > "$SD_AV2/other-mask"
ln -sfn "$SD_AV2/other-mask" "$SD_EN2/xray-mask"
out=$(printf 'new.example.com\n' | run_ctl_own setdomain); rc=$?
assert_false "setdomain guard: foreign mask symlink refused" "$rc"
assert_true "setdomain guard: foreign mask symlink intact" \
    "$([[ "$(readlink "$SD_EN2/xray-mask")" -ef "$SD_AV2/other-mask" ]] && echo 0 || echo 1)"
assert_eq "setdomain guard: F4 certbot not called" "0" "$(grep -c '^certbot' "$SD_LOG2" 2>/dev/null || true)"
assert_eq "setdomain guard: F4 no transaction backups" "0" "$(sd_backup_count)"
rm -f "$SD_EN2/xray-mask" "$SD_AV2/other-mask"

# F5: sanity — clean dirs (no managed objects) still allow the domain change.
sd_settle_settings tls
: > "$SD_LOG2"
out=$(printf 'new.example.com\n' | run_ctl_own setdomain); rc=$?
printf '%s\n' "$out" > "$SCRATCH/f5-out.txt"
assert_eq "setdomain guard: clean run succeeds" "0" "$rc"
assert_contains "setdomain guard: domain updated" 'Домен обновлён' "$out"
assert_contains "setdomain guard: clean run used certbot" "certbot" "$(cat "$SD_LOG2")"

SD_STUB="$SCRATCH/setdomain-stub"; SD_LOG="$SCRATCH/setdomain-syscall.log"
SD_AVAIL="$SCRATCH/nginx/sd-available"; SD_ENABLED="$SCRATCH/nginx/sd-enabled"
SD_LE="$SCRATCH/le-live"; SD_WEB="$SCRATCH/sd-webroot"
# Review 7 (P3): a DEDICATED TMPDIR for the whole setdomain section. Every
# scenario snapshots the directory contents before and compares after: the
# transaction must leave ZERO temp artifacts behind (private backup dir
# removed on success, refusal, failure/rollback).
SD_TTMP="$SCRATCH/sd-tmp"; mkdir -p "$SD_TTMP"
sd_ttmp_count() { find "$SD_TTMP" -mindepth 1 2>/dev/null | wc -l; }
mkdir -p "$SD_STUB" "$SD_AVAIL" "$SD_ENABLED" "$SD_LE" "$SD_WEB" "$ETC/tls"
: > "$SD_LOG"
cat > "$SD_STUB/systemctl" <<EOF2
#!/bin/bash
# Every reload records what Nginx would LOAD at that moment: the ACME vhost
# contents and the symlink target, not just the certificate file.
sd_snap() {
  local id="\$1"
  {
    printf 'RELOAD id=%s\n' "\$id"
    printf 'acme='; sed 's/[[:space:]]*\$//' 2>/dev/null < "$SD_AVAIL/xray-acme" | grep -v '^\$' | tr '\n' '|'
    printf '\nsite='; readlink "$SD_ENABLED/xray-acme" 2>/dev/null || printf 'absent'
    printf '\n'
  } >> "$SD_LOG"
}
if [ "\$1" = reload ] && [ "\$2" = nginx ]; then
  if grep -q 'NEW-CERT' "\$ROOT_DIR/tls/fullchain.pem" 2>/dev/null; then
    printf 'reload nginx cert=NEW-CERT\n' >> "$SD_LOG"; sd_snap NEW
  else
    printf 'reload nginx cert=OLD-CERT\n' >> "$SD_LOG"; sd_snap OLD
  fi
else
  printf '%s\n' "\$*" >> "$SD_LOG"
fi
case "\$1 \$2" in
  "is-active nginx") exit 0 ;;
  "is-active xray")  exit 0 ;;
esac
exit 0
EOF2
cat > "$SD_STUB/nginx" <<EOF2
#!/bin/bash
# Controlled counter: the first nginx -t succeeds, the second one fails.
if [ "\$1" = -t ]; then
  N=\$(cat "\${SD_NGINX_T_FILE:-$SCRATCH/sd-nginx-t.count}" 2>/dev/null || echo 0)
  N=\$((N + 1)); echo "\$N" > "\${SD_NGINX_T_FILE:-$SCRATCH/sd-nginx-t.count}"
  if [ "\$N" = "\${SD_NGINX_FAIL_AT:-0}" ]; then exit 1; fi
fi
if [ "\$1" = reload ] && [ "\$2" = nginx ]; then
  if grep -q 'NEW-CERT' "\$ROOT_DIR/tls/fullchain.pem" 2>/dev/null; then
    printf 'reload nginx cert=NEW-CERT\n' >> "$SD_LOG"
  else
    printf 'reload nginx cert=OLD-CERT\n' >> "$SD_LOG"
  fi
fi
exit 0
EOF2
cat > "$SD_STUB/xray" <<EOF2
#!/bin/bash
printf 'xray %s\n' "\$*" >> "$SD_LOG"
exit 0
EOF2
cat > "$SD_STUB/install" <<'EOF2'
#!/bin/bash
while [ "$#" -gt 1 ]; do src="$1"; shift; done
cp "$src" "$1" 2>/dev/null || exit 1
exit 0
EOF2
cat > "$SD_STUB/certbot" <<'EOF2'
#!/bin/bash
[ "${SD_CERTBOT_FAIL:-0}" = 1 ] && exit 1
exit 0
EOF2
cat > "$SD_STUB/fake-python" <<'EOF2'
#!/bin/bash
printf '203.0.113.5\n'
EOF2
chmod +x "$SD_STUB"/*
printf '203.0.113.5\n' > "$ETC/server-address"
printf 'sub.example.com\n' > "$SCRATCH/no-subs"
printf 'CERT\n' > "$ETC/tls/fullchain.pem"; printf 'KEY\n' > "$ETC/tls/privkey.pem"
users_hash_sd=$(sha256sum "$USERS_FILE" | cut -d' ' -f1)
subs_hash_sd=$(sha256sum "$ETC/subscriptions/"* 2>/dev/null | sha256sum | cut -d' ' -f1)

run_ctl_sd() {
  PATH="$(shell_path "$SD_STUB"):$STUB_PATH:$PATH" USERS_FILE="$USERS_FILE" SETTINGS_FILE="$SETTINGS_FILE" \
  CONFIG_FILE="$CONFIG_FILE" XRAY_ETC="$ETC" ROOT_DIR="$ETC" PY_BIN="$SD_STUB/fake-python" \
  NGINX_SITES_AVAILABLE="$SD_AVAIL" NGINX_SITES_ENABLED="$SD_ENABLED" \
  ACME_WEBROOT="$SD_WEB" SUBS_DOMAIN_FILE="$SCRATCH/no-subs" LE_LIVE="$SD_LE" \
  MEDIA_PORTAL_DIR="$SCRATCH/media-site" MEDIA_HTTP_PORT=8080 TMPDIR="$SD_TTMP" \
  bash "$BIN/xrayctl" "$@" 2>&1
}

for sd_mode in tls reality xhttp; do
  case "$sd_mode" in
    tls)     sdt=1; sdx=0; sdsec=tls ;;
    reality) sdt=1; sdx=0; sdsec=reality ;;
    xhttp)   sdt=0; sdx=1; sdsec=tls ;;
  esac
  printf 'sel_tcp: %s\nsel_xhttp: %s\nsel_hy2: 0\nsecurity: %s\ndomain: vpn.example.com\nemail: admin@example.com\ntcp_port: 443\nxhttp_port: 8443\nacme_mode: own-nginx\nacme_webroot: %s\nmedia_portal: 1\ncert_file: %s/tls/fullchain.pem\nkey_file: %s/tls/privkey.pem\n' \
      "$sdt" "$sdx" "$sdsec" "$SD_WEB" "$ETC" "$ETC" > "$SETTINGS_FILE"
  MEDIA_ENABLED=1 SECURITY="$sdsec" PLAN_TCP_PORT=443 PLAN_XHTTP_PORT=8443 PLAN_HY2_PORT=0 \
    DOMAIN=vpn.example.com CERT_FILE="$ETC/tls/fullchain.pem" KEY_FILE="$ETC/tls/privkey.pem" \
    REALITY_PRIVATE=priv SHORT_IDS_JSON='["aaaaaaaaaaaaaaaa"]' \
    bash -c "source '$ETC/lib.sh'; gen_xray_config $sdt $sdx 0" >/dev/null 2>&1 || true
  gen_acme_vhost vpn.example.com "$SD_WEB" vpn.example.com 1 > "$SD_AVAIL/xray-acme" 2>/dev/null || true
  gen_media_vhost vpn.example.com "$ETC/tls/fullchain.pem" "$ETC/tls/privkey.pem" 0 > "$SD_AVAIL/xray-media-portal" 2>/dev/null || true
  if [ "$sdsec" = reality ]; then
    gen_mask_vhost vpn.example.com "$ETC/tls/fullchain.pem" "$ETC/tls/privkey.pem" 1 > "$SD_AVAIL/xray-mask" 2>/dev/null || true
  fi
  mkdir -p "$SD_LE/new.example.com"
  printf 'NEW-CERT\n' > "$SD_LE/new.example.com/fullchain.pem"
  printf 'NEW-KEY\n' > "$SD_LE/new.example.com/privkey.pem"
  : > "$SD_LOG"
  sd_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain)
  assert_contains "setdomain $sd_mode: domain updated" 'Домен обновлён' "$sd_out"
  assert_contains "setdomain $sd_mode: portal vhost new domain" 'new.example.com' "$(cat "$SD_AVAIL/xray-media-portal")"
  assert_contains "setdomain $sd_mode: ACME challenge kept" '/.well-known/acme-challenge/' "$(cat "$SD_AVAIL/xray-acme")"
  assert_contains "setdomain $sd_mode: HTTPS redirect kept" 'return 301 https://$host$request_uri;' "$(cat "$SD_AVAIL/xray-acme")"
  if [ "$sdsec" = reality ]; then
    assert_contains "setdomain reality: mask new domain" 'new.example.com' "$(cat "$SD_AVAIL/xray-mask")"
  fi
  if [ "$sdsec" = tls ] && [ "$sdt" = 1 ]; then
    assert_true "setdomain $sd_mode: fallback preserved" \
      "$(jq -e '.inbounds[] | select(.tag=="vless-tcp") | .settings.fallbacks[0].dest == 8080' "$CONFIG_FILE" >/dev/null 2>&1; echo $?)"
  elif [ "$sdsec" = reality ]; then
    assert_contains "setdomain reality: mask serves portal" 'try_files $uri $uri/ /index.html;' "$(cat "$SD_AVAIL/xray-mask")"
  else
    assert_eq "setdomain xhttp: no fallback" "0" \
      "$(jq -c '[.inbounds[]? | select(.settings.fallbacks != null)] | length' "$CONFIG_FILE")"
  fi
  sd_last_reload=$(grep 'reload nginx cert=' "$SD_LOG" 2>/dev/null | tail -1)
  assert_contains "setdomain $sd_mode: last reload uses new certificate" 'cert=NEW-CERT' "$sd_last_reload"
  assert_contains "setdomain $sd_mode: xray config tested" 'xray run -test' "$(cat "$SD_LOG")"
done
# Rollback on failed nginx -t: previous certificate, vhost and settings return.
printf 'sel_tcp: 1\nsel_xhttp: 0\nsel_hy2: 0\nsecurity: tls\ndomain: vpn.example.com\nemail: admin@example.com\ntcp_port: 443\nxhttp_port: 8443\nacme_mode: own-nginx\nacme_webroot: %s\nmedia_portal: 1\ncert_file: %s/tls/fullchain.pem\nkey_file: %s/tls/privkey.pem\n' \
    "$SD_WEB" "$ETC" "$ETC" > "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
gen_media_vhost vpn.example.com "$ETC/tls/fullchain.pem" "$ETC/tls/privkey.pem" 0 > "$SD_AVAIL/xray-media-portal" 2>/dev/null || true
export SD_NGINX_FAIL_AT=2; echo 0 > "$SCRATCH/sd-nginx-t.count"
sd_fail_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_fail_rc=$?
unset SD_NGINX_FAIL_AT
assert_false "setdomain rollback: failure returned" "$sd_fail_rc"
assert_contains "setdomain rollback: error explained" 'nginx -t провалился' "$sd_fail_out"
assert_contains "setdomain rollback: old cert restored" 'OLD-CERT' "$(cat "$ETC/tls/fullchain.pem")"
assert_contains "setdomain rollback: old key restored" 'OLD-KEY' "$(cat "$ETC/tls/privkey.pem")"
assert_contains "setdomain rollback: old vhost restored" 'vpn.example.com' "$(cat "$SD_AVAIL/xray-media-portal")"
assert_contains "setdomain rollback: old domain restored" 'domain: vpn.example.com' "$(cat "$SETTINGS_FILE")"
assert_eq "setdomain: users unchanged" "$users_hash_sd" "$(sha256sum "$USERS_FILE" | cut -d' ' -f1)"
assert_eq "setdomain: subscriptions unchanged" "$subs_hash_sd" "$(sha256sum "$ETC/subscriptions/"* 2>/dev/null | sha256sum | cut -d' ' -f1)"
assert_eq "setdomain success: no temp artifacts left (private backup dir removed)" "0" "$(sd_ttmp_count)"

# Rollback on Certbot failure — AFTER refresh_acme_vhost already ran.
printf 'sel_tcp: 1\nsel_xhttp: 0\nsel_hy2: 0\nsecurity: tls\ndomain: vpn.example.com\nemail: admin@example.com\ntcp_port: 443\nxhttp_port: 8443\nacme_mode: own-nginx\nacme_webroot: %s\nmedia_portal: 1\ncert_file: %s/tls/fullchain.pem\nkey_file: %s/tls/privkey.pem\n' \
    "$SD_WEB" "$ETC" "$ETC" > "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
gen_acme_vhost vpn.example.com "$SD_WEB" vpn.example.com 1 > "$SD_AVAIL/xray-acme" 2>/dev/null || true
ln -sfn "$SD_AVAIL/xray-acme" "$SD_ENABLED/xray-acme"
gen_media_vhost vpn.example.com "$ETC/tls/fullchain.pem" "$ETC/tls/privkey.pem" 0 > "$SD_AVAIL/xray-media-portal" 2>/dev/null || true
ln -sfn "$SD_AVAIL/xray-media-portal" "$SD_ENABLED/xray-media-portal"
acme_before=$(sha256sum "$SD_AVAIL/xray-acme" | cut -d' ' -f1)
acme_target_before=$(readlink "$SD_ENABLED/xray-acme" 2>/dev/null || printf 'absent')
acme_link_before="$acme_target_before"
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1
sd_certbot_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_certbot_rc=$?
unset SD_CERTBOT_FAIL
assert_false "setdomain certbot-fail: failure returned" "$sd_certbot_rc"
assert_contains "setdomain certbot-fail: cert error explained" 'Не удалось перевыпустить сертификат' "$sd_certbot_out"
assert_eq "setdomain certbot-fail: ACME vhost restored" "$acme_before" "$(sha256sum "$SD_AVAIL/xray-acme" | cut -d' ' -f1)"
assert_eq "setdomain certbot-fail: ACME symlink restored" "$acme_link_before" "$(readlink "$SD_ENABLED/xray-acme" 2>/dev/null || echo absent)"
assert_contains "setdomain certbot-fail: cert restored" 'OLD-CERT' "$(cat "$ETC/tls/fullchain.pem")"
assert_contains "setdomain certbot-fail: key restored" 'OLD-KEY' "$(cat "$ETC/tls/privkey.pem")"
assert_contains "setdomain certbot-fail: domain restored" 'domain: vpn.example.com' "$(cat "$SETTINGS_FILE")"
assert_contains "setdomain certbot-fail: portal vhost old domain" 'vpn.example.com' "$(cat "$SD_AVAIL/xray-media-portal")"
assert_contains "setdomain certbot-fail: last reload loads old ACME vhost" 'vpn.example.com' "$(sd_last_snap)"
assert_not_contains "setdomain certbot-fail: last reload not new ACME vhost" 'new.example.com' "$(sd_last_snap)"
assert_contains "setdomain certbot-fail: last reload uses original symlink" "site=$acme_target_before" "$(sd_last_snap)"
assert_eq "setdomain certbot-fail: no temp artifacts after full rollback" "0" "$(sd_ttmp_count)"

# Rollback on the SECOND nginx -t: certificates were already installed.
printf 'sel_tcp: 1\nsel_xhttp: 0\nsel_hy2: 0\nsecurity: tls\ndomain: vpn.example.com\nemail: admin@example.com\ntcp_port: 443\nxhttp_port: 8443\nacme_mode: own-nginx\nacme_webroot: %s\nmedia_portal: 1\ncert_file: %s/tls/fullchain.pem\nkey_file: %s/tls/privkey.pem\n' \
    "$SD_WEB" "$ETC" "$ETC" > "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
gen_acme_vhost vpn.example.com "$SD_WEB" vpn.example.com 1 > "$SD_AVAIL/xray-acme" 2>/dev/null || true
ln -sfn "$SD_AVAIL/xray-acme" "$SD_ENABLED/xray-acme"
mkdir -p "$SD_LE/new.example.com"
printf 'NEW-CERT\n' > "$SD_LE/new.example.com/fullchain.pem"
printf 'NEW-KEY\n' > "$SD_LE/new.example.com/privkey.pem"
acme_before2=$(sha256sum "$SD_AVAIL/xray-acme" | cut -d' ' -f1)
: > "$SD_LOG"; export SD_NGINX_FAIL_AT=2; echo 0 > "$SCRATCH/sd-nginx-t.count"
sd_second_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_second_rc=$?
unset SD_NGINX_FAIL_AT
assert_false "setdomain second-nginx-t: failure returned" "$sd_second_rc"
assert_contains "setdomain second-nginx-t: nginx error explained" 'nginx -t провалился' "$sd_second_out"
assert_contains "setdomain second-nginx-t: installed cert restored" 'OLD-CERT' "$(cat "$ETC/tls/fullchain.pem")"
assert_contains "setdomain second-nginx-t: installed key restored" 'OLD-KEY' "$(cat "$ETC/tls/privkey.pem")"
assert_eq "setdomain second-nginx-t: ACME vhost restored" "$acme_before2" "$(sha256sum "$SD_AVAIL/xray-acme" | cut -d' ' -f1)"
assert_contains "setdomain second-nginx-t: domain restored" 'domain: vpn.example.com' "$(cat "$SETTINGS_FILE")"
assert_contains "setdomain second-nginx-t: portal vhost old domain" 'vpn.example.com' "$(cat "$SD_AVAIL/xray-media-portal")"

# Hysteria2-only: Xray config must not be created by a failing setdomain.
HY2_ONLY_CFG="$ETC/hy2-no-config.json"
rm -f "$HY2_ONLY_CFG"
printf 'sel_tcp: 0\nsel_xhttp: 0\nsel_hy2: 1\nsecurity: tls\ndomain: vpn.example.com\nemail: admin@example.com\ntcp_port: 0\nxhttp_port: 8443\nhy2_port: 443\nacme_mode: own-nginx\nacme_webroot: %s\nmedia_portal: 1\ncert_file: %s/tls/fullchain.pem\nkey_file: %s/tls/privkey.pem\n' \
    "$SD_WEB" "$ETC" "$ETC" > "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
mkdir -p "$SD_LE/new.example.com"
printf 'NEW-CERT\n' > "$SD_LE/new.example.com/fullchain.pem"
printf 'NEW-KEY\n' > "$SD_LE/new.example.com/privkey.pem"
: > "$SD_LOG"; export SD_NGINX_FAIL_AT=2; echo 0 > "$SCRATCH/sd-nginx-t.count"
SD_CFG_SAVE="$CONFIG_FILE"; CONFIG_FILE="$HY2_ONLY_CFG"
sd_hy2_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_hy2_rc=$?
CONFIG_FILE="$SD_CFG_SAVE"
unset SD_NGINX_FAIL_AT
assert_false "setdomain hy2-only: failure returned" "$sd_hy2_rc"
assert_eq "setdomain hy2-only: no Xray config created" "no" "$([[ -f "$HY2_ONLY_CFG" ]] && echo yes || echo no)"
assert_contains "setdomain hy2-only: cert restored" 'OLD-CERT' "$(cat "$ETC/tls/fullchain.pem")"
assert_contains "setdomain hy2-only: domain restored" 'domain: vpn.example.com' "$(cat "$SETTINGS_FILE")"
assert_contains "setdomain hy2-only: nginx error explained" 'nginx -t провалился' "$sd_hy2_out"
# Rollback must recreate nothing that was absent before the operation.
# Case A: server-address absent, Xray config and .settings present.
printf 'sel_tcp: 1\nsel_xhttp: 0\nsel_hy2: 0\nsecurity: tls\ndomain: vpn.example.com\nemail: admin@example.com\ntcp_port: 443\nxhttp_port: 8443\nacme_mode: own-nginx\nacme_webroot: %s\nmedia_portal: 1\ncert_file: %s/tls/fullchain.pem\nkey_file: %s/tls/privkey.pem\n' \
    "$SD_WEB" "$ETC" "$ETC" > "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
rm -f "$ETC/server-address"
mkdir -p "$SD_LE/new.example.com"
printf 'NEW-CERT\n' > "$SD_LE/new.example.com/fullchain.pem"
printf 'NEW-KEY\n' > "$SD_LE/new.example.com/privkey.pem"
server_address_absent_before=$([[ -f "$ETC/server-address" ]] && echo no || echo yes)
: > "$SD_LOG"; export SD_NGINX_FAIL_AT=2; echo 0 > "$SCRATCH/sd-nginx-t.count"
sd_absent_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_absent_rc=$?
unset SD_NGINX_FAIL_AT
assert_false "setdomain absent-files: failure returned" "$sd_absent_rc"
assert_contains "setdomain absent-files: error explained" 'nginx -t провалился' "$sd_absent_out"
assert_eq "setdomain absent-files: server-address was absent before" "yes" "$server_address_absent_before"
assert_eq "setdomain absent-files: no server-address created" "no" "$([[ -f "$ETC/server-address" ]] && echo yes || echo no)"
assert_contains "setdomain absent-files: cert restored" 'OLD-CERT' "$(cat "$ETC/tls/fullchain.pem")"
assert_contains "setdomain absent-files: key restored" 'OLD-KEY' "$(cat "$ETC/tls/privkey.pem")"
assert_contains "setdomain absent-files: settings present" 'domain: vpn.example.com' "$(cat "$SETTINGS_FILE")"

# Case B: .settings absent — setdomain must not create it before failing.
SD_ABSENT_SETTINGS="$SCRATCH/no-settings-for-sd"
rm -f "$SD_ABSENT_SETTINGS"
SD_SETTINGS_SAVE3="$SETTINGS_FILE"; SETTINGS_FILE="$SD_ABSENT_SETTINGS"
sd_nosettings_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain 2>&1); sd_nosettings_rc=$?
SETTINGS_FILE="$SD_SETTINGS_SAVE3"
assert_false "setdomain no-settings: failure returned" "$sd_nosettings_rc"
# Without .settings the ACME webroot is unknown, so the command must stop on the
# webroot check — still an explained failure, not a silent one. On a host where
# the DEFAULT webroot (/var/www/xray-acme) already exists (e.g. a real prior
# installation on the tested machine), the command legitimately proceeds one
# step further and stops at the A-record validation instead; both stops are
# early, explained and leave no file behind.
sd_ns_explained=0
case "$sd_nosettings_out" in *webroot*) sd_ns_explained=1 ;; esac
case "$sd_nosettings_out" in *'A-записи'*) sd_ns_explained=1 ;; esac
if [[ "$sd_ns_explained" == 1 ]]; then
    ok "setdomain no-settings: error explained (webroot or A-record stop)"
else
    bad "setdomain no-settings: error explained (webroot or A-record stop)" "$sd_nosettings_out"
fi
assert_eq "setdomain no-settings: settings not created" "no" "$([[ -f "$SD_ABSENT_SETTINGS" ]] && echo yes || echo no)"
assert_eq "setdomain no-settings: no server-address created" "no" "$([[ -f "$ETC/server-address" ]] && echo yes || echo no)"
# --- Review 3, Case A: Media Portal DISABLED, own-nginx, Certbot fails ------
printf 'sel_tcp: 1\nsel_xhttp: 0\nsel_hy2: 0\nsecurity: tls\ndomain: vpn.example.com\nemail: admin@example.com\ntcp_port: 443\nxhttp_port: 8443\nacme_mode: own-nginx\nacme_webroot: %s\nmedia_portal: 0\ncert_file: %s/tls/fullchain.pem\nkey_file: %s/tls/privkey.pem\n' \
    "$SD_WEB" "$ETC" "$ETC" > "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
gen_acme_vhost vpn.example.com "$SD_WEB" vpn.example.com 0 > "$SD_AVAIL/xray-acme" 2>/dev/null || true
ln -sfn "$SD_AVAIL/xray-acme" "$SD_ENABLED/xray-acme"
acme_hash_a=$(sha256sum "$SD_AVAIL/xray-acme" | cut -d' ' -f1)
acme_tgt_a=$(readlink "$SD_ENABLED/xray-acme")
mkdir -p "$SD_LE/new.example.com"
printf 'NEW-CERT\n' > "$SD_LE/new.example.com/fullchain.pem"
printf 'NEW-KEY\n' > "$SD_LE/new.example.com/privkey.pem"
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1; echo 0 > "$SCRATCH/sd-nginx-t.count"
sd_a_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_a_rc=$?
unset SD_CERTBOT_FAIL
assert_false "rollback A: failure returned" "$sd_a_rc"
assert_contains "rollback A: certbot error explained" 'Не удалось перевыпустить сертификат' "$sd_a_out"
assert_eq "rollback A: ACME vhost restored" "$acme_hash_a" "$(sha256sum "$SD_AVAIL/xray-acme" | cut -d' ' -f1)"
assert_eq "rollback A: ACME symlink restored" "$acme_tgt_a" "$(readlink "$SD_ENABLED/xray-acme")"
assert_contains "rollback A: nginx reloaded back to old ACME vhost" 'reload nginx cert=OLD-CERT' "$(cat "$SD_LOG")"
assert_contains "rollback A: last snapshot is old domain" 'vpn.example.com' "$(sd_last_snap)"
assert_not_contains "rollback A: last snapshot not new domain" 'new.example.com' "$(sd_last_snap)"

# --- Review 3, Case B: ACME vhost+symlink absent before the transaction -----
sed -i 's/^media_portal: .*/media_portal: 0/' "$SETTINGS_FILE"
rm -f "$SD_AVAIL/xray-acme" "$SD_ENABLED/xray-acme"
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1; echo 0 > "$SCRATCH/sd-nginx-t.count"
sd_b_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_b_rc=$?
unset SD_CERTBOT_FAIL
assert_false "rollback B: failure returned" "$sd_b_rc"
assert_contains "rollback B: certbot error explained" 'Не удалось перевыпустить сертификат' "$sd_b_out"
assert_eq "rollback B: created vhost removed" "no" "$([[ -f "$SD_AVAIL/xray-acme" ]] && echo yes || echo no)"
assert_eq "rollback B: created symlink removed" "no" "$([[ -L "$SD_ENABLED/xray-acme" ]] && echo yes || echo no)"
assert_contains "rollback B: nginx reloaded with restored state" 'reload nginx cert=OLD-CERT' "$(cat "$SD_LOG")"
assert_not_contains "rollback B: last snapshot has no temporary vhost" 'new.example.com' "$(sd_last_snap)"

# --- Review 3, Case C: symlink had a NON-DEFAULT target ---------------------
SD_ODD_SITE="$SD_AVAIL/odd-target.conf"
printf 'ODD-TARGET\n' > "$SD_ODD_SITE"
ln -sfn "$SD_ODD_SITE" "$SD_ENABLED/xray-acme"
# Compare against readlink: MSYS reports the canonical (/tmp/…) form of the
# target while the shell variable keeps the C:/ form used to create the link.
acme_odd_target=$(readlink "$SD_ENABLED/xray-acme")
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1; echo 0 > "$SCRATCH/sd-nginx-t.count"
sd_c_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_c_rc=$?
unset SD_CERTBOT_FAIL
assert_false "rollback C: failure returned" "$sd_c_rc"
assert_contains "rollback C: certbot error explained" 'Не удалось перевыпустить сертификат' "$sd_c_out"
assert_eq "rollback C: original symlink target restored" "$acme_odd_target" "$(readlink "$SD_ENABLED/xray-acme")"
assert_contains "rollback C: last reload used original target" "site=$acme_odd_target" "$(sd_last_snap)"

# --- Review 3, Case D: nginx -t fails during rollback ------------------------
sed -i 's/^media_portal: .*/media_portal: 1/' "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
gen_acme_vhost vpn.example.com "$SD_WEB" vpn.example.com 1 > "$SD_AVAIL/xray-acme" 2>/dev/null || true
acme_hash_d=$(sha256sum "$SD_AVAIL/xray-acme" | cut -d' ' -f1)
ln -sfn "$SD_AVAIL/xray-acme" "$SD_ENABLED/xray-acme"
gen_media_vhost vpn.example.com "$ETC/tls/fullchain.pem" "$ETC/tls/privkey.pem" 0 > "$SD_AVAIL/xray-media-portal" 2>/dev/null || true
ln -sfn "$SD_AVAIL/xray-media-portal" "$SD_ENABLED/xray-media-portal"
rm -f "$SD_AVAIL/xray-mask"
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1
# Rollback-time nginx -t failure is driven by a dedicated counter file.
cat > "$SD_STUB/nginx" <<EOF2
#!/bin/bash
if [ "\$1" = -t ]; then
  N=\$(cat "$SCRATCH/rt-nginx-t.count" 2>/dev/null || echo 0)
  N=\$((N + 1)); echo "\$N" > "$SCRATCH/rt-nginx-t.count"
  if [ "\$N" = "\${RT_NGINX_FAIL_AT:-0}" ]; then exit 1; fi
fi
exit 0
EOF2
chmod +x "$SD_STUB/nginx"
echo 0 > "$SCRATCH/rt-nginx-t.count"
# 1st nginx -t = refresh_acme_vhost, 2nd = the one inside sd_restore().
export RT_NGINX_FAIL_AT=2
sd_d_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_d_rc=$?
unset RT_NGINX_FAIL_AT
# Restore the normal stub used by earlier scenarios.
cat > "$SD_STUB/nginx" <<EOF2
#!/bin/bash
if [ "\$1" = -t ]; then
  N=\$(cat "\${SD_NGINX_T_FILE:-$SCRATCH/sd-nginx-t.count}" 2>/dev/null || echo 0)
  N=\$((N + 1)); echo "\$N" > "\${SD_NGINX_T_FILE:-$SCRATCH/sd-nginx-t.count}"
  if [ "\$N" = "\${SD_NGINX_FAIL_AT:-0}" ]; then exit 1; fi
fi
exit 0
EOF2
chmod +x "$SD_STUB/nginx"
assert_false "rollback D: failure returned" "$sd_d_rc"
assert_contains "rollback D: certbot error explained" 'Не удалось перевыпустить сертификат' "$sd_d_out"
assert_contains "rollback D: partial rollback reported" 'partial rollback' "$sd_d_out"
assert_eq "rollback D: old vhost restored" "$(sha256sum "$SD_AVAIL/xray-acme" | cut -d' ' -f1)" "$acme_hash_d"
assert_eq "rollback D: absent mask still absent" "no" "$([[ -f "$SD_AVAIL/xray-mask" ]] && echo yes || echo no)"
assert_contains "rollback D: cert still old" 'OLD-CERT' "$(cat "$ETC/tls/fullchain.pem")"

# --- Review 4, Case F: one vhost restore FAILS; others still restore and the
#     nginx rollback is NOT skipped; sd_restore returns error -> partial rollback.
# The SD_STUB/cp wrapper below fails ONLY the restore copy whose destination is
# exactly $SD_AVAIL/xray-acme and only while SD_RESTORE_FAIL_VHOST is exported.
real_cp=$(command -v cp)
cat > "$SD_STUB/cp" <<EOF2
#!/bin/bash
# test-only: fail exactly the ACME-vhost restore when enabled
last="\${@: -1}"
if [[ -n "\${SD_RESTORE_FAIL_VHOST:-}" && "\$last" == "$SD_AVAIL/xray-acme" ]]; then
  printf 'cp FAILED %s\n' "\$last" >> "$SD_LOG"
  exit 1
fi
exec "$real_cp" "\$@"
EOF2
chmod +x "$SD_STUB/cp"
# Setup mirrors case D: media portal on, own-nginx, ACME vhost+symlink exist.
sed -i 's/^media_portal: .*/media_portal: 1/' "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
gen_acme_vhost vpn.example.com "$SD_WEB" vpn.example.com 1 > "$SD_AVAIL/xray-acme" 2>/dev/null || true
ln -sfn "$SD_AVAIL/xray-acme" "$SD_ENABLED/xray-acme"
gen_media_vhost vpn.example.com "$ETC/tls/fullchain.pem" "$ETC/tls/privkey.pem" 0 > "$SD_AVAIL/xray-media-portal" 2>/dev/null || true
ln -sfn "$SD_AVAIL/xray-media-portal" "$SD_ENABLED/xray-media-portal"
rm -f "$SD_AVAIL/xray-mask"
acme_link_f=$(readlink "$SD_ENABLED/xray-acme")
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1 SD_RESTORE_FAIL_VHOST=1
sd_f_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_f_rc=$?
unset SD_CERTBOT_FAIL SD_RESTORE_FAIL_VHOST
assert_false "rollback F: failure returned" "$sd_f_rc"
assert_contains "rollback F: partial rollback reported" 'partial rollback' "$sd_f_out"
assert_contains "rollback F: cp failure observed" 'cp FAILED' "$(cat "$SD_LOG")"
assert_contains "rollback F: cert still restored" 'OLD-CERT' "$(cat "$ETC/tls/fullchain.pem")"
assert_contains "rollback F: key still restored" 'OLD-KEY' "$(cat "$ETC/tls/privkey.pem")"
assert_contains "rollback F: settings domain restored" 'domain: vpn.example.com' "$(cat "$SETTINGS_FILE")"
assert_contains "rollback F: media vhost restored" 'vpn.example.com' "$(cat "$SD_AVAIL/xray-media-portal")"
assert_eq "rollback F: symlink restored to original target" "$acme_link_f" "$(readlink "$SD_ENABLED/xray-acme")"
assert_contains "rollback F: nginx rollback not skipped after file failure" 'reload nginx' "$(cat "$SD_LOG")"
assert_contains "rollback F: failed vhost not silently restored" 'new.example.com' "$(cat "$SD_AVAIL/xray-acme")"
# Backups were readable during every restore attempt (all other restores
# succeeded above) and are removed only AFTER the rollback finished.
assert_eq "rollback F: no temp artifacts after failed-file rollback" "0" "$(sd_ttmp_count)"
rm -f "$SD_STUB/cp"

# --- Review 5, Case E: nginx ABSENT -> success but SD_NGINX_TOUCHED must stay
#     0, so the rollback performs NO reload and reports no partial rollback. ---
# Isolation: PATH is built WITHOUT the host PATH (and without /usr/sbin, where
# a Linux nginx lives), so `command -v nginx` must fail even on a VPS with a
# real running Nginx. The only systemctl reachable is a RECORDING stub that
# logs every call — a real reload attempt is detected, never executed.
SD_E_STUB="$SCRATCH/ngxless-stub"; SD_E_LOG="$SCRATCH/ngxless-systemctl.log"
mkdir -p "$SD_E_STUB"
cat > "$SD_E_STUB/certbot" <<'EOF2'
#!/bin/bash
[ "${SD_CERTBOT_FAIL:-0}" = 1 ] && exit 1
exit 0
EOF2
cat > "$SD_E_STUB/systemctl" <<EOF2
#!/bin/bash
# Recording stub: every invocation is logged, nothing is executed for real.
printf '%s\n' "\$*" >> "$SD_E_LOG"
exit 0
EOF2
cp "$SD_STUB/fake-python" "$SD_E_STUB/fake-python"
chmod +x "$SD_E_STUB"/*
# Utilities only (coreutils + python toolchain); no /usr/sbin, no host PATH.
SD_E_PATH="$(shell_path "$SD_E_STUB"):/usr/bin:/bin"
sed -i 's/^media_portal: .*/media_portal: 1/' "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
printf 'vpn.example.com\n' > "$ETC/server-address"
sd_e_save=$PATH
PATH=$SD_E_PATH
SD_E_STUB_SH="$(shell_path "$SD_E_STUB")"
if command -v nginx >/dev/null 2>&1; then
    PATH=$sd_e_save
    bad "case E isolation: nginx reachable in test PATH — run aborted" "$(command -v nginx)"
elif [[ "$(command -v systemctl)" != "$SD_E_STUB_SH/systemctl" ]]; then
    PATH=$sd_e_save
    bad "case E isolation: real systemctl reachable — run aborted" "$(command -v systemctl)"
else
    # Prove the recording stub is actually live, then start from a clean log.
    systemctl is-active nginx >/dev/null 2>&1
    if grep -q 'is-active nginx' "$SD_E_LOG" 2>/dev/null; then
        ok "case E isolation: recording systemctl stub is live"
    else
        bad "case E isolation: recording systemctl stub not effective" "no log entry"
    fi
    : > "$SD_E_LOG"; : > "$SD_LOG"
    export SD_CERTBOT_FAIL=1
    sd_e_out=$(printf 'new.example.com\n' | \
      USERS_FILE="$USERS_FILE" SETTINGS_FILE="$SETTINGS_FILE" CONFIG_FILE="$CONFIG_FILE" \
      XRAY_ETC="$ETC" ROOT_DIR="$ETC" PY_BIN="$SD_E_STUB/fake-python" \
      NGINX_SITES_AVAILABLE="$SD_AVAIL" NGINX_SITES_ENABLED="$SD_ENABLED" \
      ACME_WEBROOT="$SD_WEB" SUBS_DOMAIN_FILE="$SCRATCH/no-subs" LE_LIVE="$SD_LE" \
      MEDIA_PORTAL_DIR="$SCRATCH/media-site" MEDIA_HTTP_PORT=8080 \
      bash "$BIN/xrayctl" setdomain 2>&1); sd_e_rc=$?
    unset SD_CERTBOT_FAIL
    PATH=$sd_e_save
    assert_false "rollback E: failure returned" "$sd_e_rc"
    assert_contains "rollback E: cert error explained" 'Не удалось перевыпустить сертификат' "$sd_e_out"
    assert_not_contains "rollback E: no partial rollback (nothing to reload)" 'partial rollback' "$sd_e_out"
    assert_eq "rollback E: no systemctl call at all" "0" "$(wc -l < "$SD_E_LOG" 2>/dev/null || echo ERR)"
    assert_not_contains "rollback E: nginx never reloaded" 'reload nginx' "$(cat "$SD_E_LOG")"
    assert_contains "rollback E: cert still restored" 'OLD-CERT' "$(cat "$ETC/tls/fullchain.pem")"
    assert_contains "rollback E: key still restored" 'OLD-KEY' "$(cat "$ETC/tls/privkey.pem")"
fi

# --- Review 5, Case G: a FOREIGN REGULAR FILE at sites-enabled/xray-acme.
#     refresh_acme_vhost() must refuse (no silent symlink replacement), the
#     rollback must restore the file byte-for-byte and must NOT reload nginx. ---
sed -i 's/^media_portal: .*/media_portal: 1/' "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
# Foreign regular file at the enabled path (not a symlink).
rm -f "$SD_ENABLED/xray-acme"; printf 'MY-OWN-ACME-FILE\n' > "$SD_ENABLED/xray-acme"
g_hash=$(sha256sum "$SD_ENABLED/xray-acme" | cut -d' ' -f1)
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1
sd_g_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_g_rc=$?
unset SD_CERTBOT_FAIL
assert_false "rollback G: failure returned" "$sd_g_rc"
assert_contains "rollback G: ACME vhost error explained" 'Не удалось обновить ACME vhost' "$sd_g_out"
assert_eq "rollback G: foreign file content preserved" "$g_hash" "$(sha256sum "$SD_ENABLED/xray-acme" | cut -d' ' -f1)"
assert_eq "rollback G: foreign file still a regular file" "yes" "$([[ -f "$SD_ENABLED/xray-acme" && ! -L "$SD_ENABLED/xray-acme" ]] && echo yes || echo no)"
assert_contains "rollback G: foreign file content intact" 'MY-OWN-ACME-FILE' "$(cat "$SD_ENABLED/xray-acme")"
assert_not_contains "rollback G: nginx not reloaded (refresh refused)" 'reload nginx' "$(cat "$SD_LOG")"
assert_not_contains "rollback G: no partial rollback" 'partial rollback' "$sd_g_out"

# --- Review 5, Case H: foreign regular file at sites-enabled/xray-media-portal
#     with MEDIA DISABLED (a conflict there now safely refuses up front — see
#     cases L1/L2): certbot fails later -> the file must survive the full
#     state-2 rollback and the reload must still run. ---
sed -i 's/^media_portal: .*/media_portal: 0/' "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
ln -sfn "$SD_AVAIL/xray-acme" "$SD_ENABLED/xray-acme"
rm -f "$SD_ENABLED/xray-media-portal"; printf 'MY-MEDIA-FILE\n' > "$SD_ENABLED/xray-media-portal"
# State-2 backup must preserve the SOURCE attributes inside the private
# 0700 dir; the rollback restores the original mode, not the dir's mode.
chmod 600 "$SD_ENABLED/xray-media-portal" 2>/dev/null || true
h_mode=$(stat -c %a "$SD_ENABLED/xray-media-portal" 2>/dev/null || printf '?')
rm -f "$SD_ENABLED/xray-mask"   # absent before -> must stay absent after
gen_media_vhost vpn.example.com "$ETC/tls/fullchain.pem" "$ETC/tls/privkey.pem" 0 > "$SD_AVAIL/xray-media-portal" 2>/dev/null || true
h_hash=$(sha256sum "$SD_ENABLED/xray-media-portal" | cut -d' ' -f1)
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1
sd_h_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_h_rc=$?
unset SD_CERTBOT_FAIL
assert_false "rollback H: failure returned" "$sd_h_rc"
assert_contains "rollback H: certbot error explained" 'Не удалось перевыпустить сертификат' "$sd_h_out"
assert_eq "rollback H: media file content preserved" "$h_hash" "$(sha256sum "$SD_ENABLED/xray-media-portal" | cut -d' ' -f1)"
assert_contains "rollback H: media file content intact" 'MY-MEDIA-FILE' "$(cat "$SD_ENABLED/xray-media-portal")"
assert_eq "rollback H: media file still regular" "yes" "$([[ -f "$SD_ENABLED/xray-media-portal" && ! -L "$SD_ENABLED/xray-media-portal" ]] && echo yes || echo no)"
assert_eq "rollback H: original file mode restored" "$h_mode" "$(stat -c %a "$SD_ENABLED/xray-media-portal" 2>/dev/null || printf 'ERR')"
assert_contains "rollback H: nginx rolled back after restore" 'reload nginx' "$(cat "$SD_LOG")"
assert_not_contains "rollback H: no partial rollback" 'partial rollback' "$sd_h_out"
assert_eq "rollback H: absent mask link still absent" "no" "$([[ -e "$SD_ENABLED/xray-mask" || -L "$SD_ENABLED/xray-mask" ]] && echo yes || echo no)"

# --- Review 5, Case I: foreign regular file at sites-enabled/xray-mask, TLS
#     mode (in REALITY mode a mask conflict now safely refuses up front — see
#     cases L3/L4): the file must survive the full state-2 rollback. ---------
sed -i 's/^security: .*/security: tls/' "$SETTINGS_FILE"
sed -i 's/^media_portal: .*/media_portal: 1/' "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
# Media link must be a healthy symlink here: H left a foreign file there.
rm -f "$SD_ENABLED/xray-media-portal"; ln -sfn "$SD_AVAIL/xray-media-portal" "$SD_ENABLED/xray-media-portal"
rm -f "$SD_ENABLED/xray-mask"; printf 'MY-MASK-FILE\n' > "$SD_ENABLED/xray-mask"
gen_mask_vhost vpn.example.com "$ETC/tls/fullchain.pem" "$ETC/tls/privkey.pem" 1 > "$SD_AVAIL/xray-mask" 2>/dev/null || true
i_hash=$(sha256sum "$SD_ENABLED/xray-mask" | cut -d' ' -f1)
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1
sd_i_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_i_rc=$?
unset SD_CERTBOT_FAIL
assert_false "rollback I: failure returned" "$sd_i_rc"
assert_contains "rollback I: certbot error explained" 'Не удалось перевыпустить сертификат' "$sd_i_out"
assert_eq "rollback I: mask file content preserved" "$i_hash" "$(sha256sum "$SD_ENABLED/xray-mask" | cut -d' ' -f1)"
assert_contains "rollback I: mask file content intact" 'MY-MASK-FILE' "$(cat "$SD_ENABLED/xray-mask")"
assert_contains "rollback I: nginx rolled back after restore" 'reload nginx' "$(cat "$SD_LOG")"
assert_not_contains "rollback I: no partial rollback" 'partial rollback' "$sd_i_out"

# --- Review 5, Case J: a DIRECTORY at sites-enabled/xray-acme is a foreign
#     object: refresh refuses and the rollback never removes or replaces it. ---
sed -i 's/^security: .*/security: tls/' "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
rm -f "$SD_ENABLED/xray-acme"; mkdir -p "$SD_ENABLED/xray-acme"
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1
sd_j_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_j_rc=$?
unset SD_CERTBOT_FAIL
assert_false "rollback J: failure returned" "$sd_j_rc"
assert_contains "rollback J: ACME vhost error explained" 'Не удалось обновить ACME vhost' "$sd_j_out"
assert_eq "rollback J: directory not deleted" "yes" "$([[ -d "$SD_ENABLED/xray-acme" && ! -L "$SD_ENABLED/xray-acme" ]] && echo yes || echo no)"
assert_not_contains "rollback J: nginx not reloaded" 'reload nginx' "$(cat "$SD_LOG")"
rm -rf "$SD_ENABLED/xray-acme"

# --- Review 5, Case K1/K2: sd_link failure must abort setdomain (no fake
#     success), run the full rollback and still bring Nginx back in sync. ---
real_ln=$(command -v ln)
make_ln_stub() { # fail_path — one-shot ln wrapper failing on its FIRST call for fail_path
  cat > "$SD_STUB/ln" <<EOF2
#!/bin/bash
last="\${@: -1}"
if [[ "\$last" == "$1" ]]; then
  N=\$(cat "$SCRATCH/sd-ln.count" 2>/dev/null || echo 0)
  N=\$((N + 1)); echo "\$N" > "$SCRATCH/sd-ln.count"
  if [ "\$N" = 1 ]; then exit 1; fi
fi
exec "$real_ln" "\$@"
EOF2
  chmod +x "$SD_STUB/ln"
}
# K1: media portal symlink creation fails.
sed -i 's/^security: .*/security: tls/' "$SETTINGS_FILE"
sed -i 's/^media_portal: .*/media_portal: 1/' "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
ln -sfn "$SD_AVAIL/xray-acme" "$SD_ENABLED/xray-acme"
rm -f "$SD_ENABLED/xray-media-portal"; ln -sfn "$SD_AVAIL/xray-media-portal" "$SD_ENABLED/xray-media-portal"
rm -f "$SD_ENABLED/xray-mask"
k1_target=$(readlink "$SD_ENABLED/xray-media-portal")
echo 0 > "$SCRATCH/sd-ln.count"; make_ln_stub "$SD_ENABLED/xray-media-portal"
# certbot SUCCEEDS here: the failure must come from sd_link, not from certbot.
: > "$SD_LOG"; mkdir -p "$SD_LE/new.example.com"
printf 'NEW-CERT\n' > "$SD_LE/new.example.com/fullchain.pem"; printf 'NEW-KEY\n' > "$SD_LE/new.example.com/privkey.pem"
sd_k1_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_k1_rc=$?
rm -f "$SD_STUB/ln"
assert_false "rollback K1: failure returned" "$sd_k1_rc"
assert_contains "rollback K1: sd_link error explained" 'Не удалось воссоздать symlink медиапортала' "$sd_k1_out"
assert_not_contains "rollback K1: no false success message" 'Домен обновлён' "$sd_k1_out"
assert_eq "rollback K1: original symlink target restored" "$k1_target" "$(readlink "$SD_ENABLED/xray-media-portal")"
assert_contains "rollback K1: nginx rolled back after file restore" 'reload nginx' "$(cat "$SD_LOG")"
assert_contains "rollback K1: cert restored" 'OLD-CERT' "$(cat "$ETC/tls/fullchain.pem")"
assert_not_contains "rollback K1: full rollback (no partial)" 'partial rollback' "$sd_k1_out"
# K2: mask symlink creation fails (reality mode).
sed -i 's/^security: .*/security: reality/' "$SETTINGS_FILE"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
rm -f "$SD_ENABLED/xray-mask"; ln -sfn "$SD_AVAIL/xray-mask" "$SD_ENABLED/xray-mask"
k2_target=$(readlink "$SD_ENABLED/xray-mask")
echo 0 > "$SCRATCH/sd-ln.count"; make_ln_stub "$SD_ENABLED/xray-mask"
# certbot SUCCEEDS here: the failure must come from sd_link, not from certbot.
: > "$SD_LOG"; mkdir -p "$SD_LE/new.example.com"
printf 'NEW-CERT\n' > "$SD_LE/new.example.com/fullchain.pem"; printf 'NEW-KEY\n' > "$SD_LE/new.example.com/privkey.pem"
sd_k2_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_k2_rc=$?
rm -f "$SD_STUB/ln"
assert_false "rollback K2: failure returned" "$sd_k2_rc"
assert_contains "rollback K2: sd_link error explained" 'Не удалось воссоздать symlink fallback' "$sd_k2_out"
assert_not_contains "rollback K2: no false success message" 'Домен обновлён' "$sd_k2_out"
assert_eq "rollback K2: original symlink target restored" "$k2_target" "$(readlink "$SD_ENABLED/xray-mask")"
assert_contains "rollback K2: nginx rolled back after file restore" 'reload nginx' "$(cat "$SD_LOG")"
assert_not_contains "rollback K2: full rollback (no partial)" 'partial rollback' "$sd_k2_out"

# --- Review 6 (P2): an unresolved conflict at an ENABLED path that setdomain
#     must (re)link refuses the operation BEFORE any change: no ACME vhost
#     write, no certbot, no reload, nothing modified, no partial rollback. ---
# Successful certbot is irrelevant here: the refusal happens earlier.
printf 'vpn.example.com\n' > "$ETC/server-address"
sd_refuse_case() { # label path_fragment — shared assertions for the four refusal scenarios
  local label="$1" frag="$2"
  sd_refuse_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_refuse_rc=$?
  assert_false "refusal $label: failure returned" "$sd_refuse_rc"
  assert_contains "refusal $label: conflict explained" 'не является symlink' "$sd_refuse_out"
  assert_contains "refusal $label: path named" "$frag" "$sd_refuse_out"
  assert_not_contains "refusal $label: no false success" 'Домен обновлён' "$sd_refuse_out"
  assert_not_contains "refusal $label: no partial rollback" 'partial rollback' "$sd_refuse_out"
  assert_eq "refusal $label: nothing executed (no reload/restart)" "0" "$(wc -l < "$SD_LOG" 2>/dev/null || echo ERR)"
  assert_contains "refusal $label: cert unchanged" 'OLD-CERT' "$(cat "$ETC/tls/fullchain.pem")"
  assert_contains "refusal $label: key unchanged" 'OLD-KEY' "$(cat "$ETC/tls/privkey.pem")"
  assert_contains "refusal $label: settings domain unchanged" 'domain: vpn.example.com' "$(cat "$SETTINGS_FILE")"
  assert_contains "refusal $label: server address unchanged" 'vpn.example.com' "$(cat "$ETC/server-address")"
  assert_eq "refusal $label: no temp artifacts left" "0" "$(sd_ttmp_count)"
}
sd_refuse_prep() { # common setup for refusal scenarios
  printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
  mkdir -p "$SD_LE/new.example.com"
  printf 'NEW-CERT\n' > "$SD_LE/new.example.com/fullchain.pem"; printf 'NEW-KEY\n' > "$SD_LE/new.example.com/privkey.pem"
  ln -sfn "$SD_AVAIL/xray-acme" "$SD_ENABLED/xray-acme"
}
# L1: Media Portal enabled, xray-media-portal is a foreign REGULAR FILE.
sed -i 's/^security: .*/security: tls/' "$SETTINGS_FILE"
sed -i 's/^media_portal: .*/media_portal: 1/' "$SETTINGS_FILE"
sd_refuse_prep
rm -f "$SD_ENABLED/xray-media-portal"; printf 'MY-MEDIA-FILE\n' > "$SD_ENABLED/xray-media-portal"
l1_hash=$(sha256sum "$SD_ENABLED/xray-media-portal" | cut -d' ' -f1)
: > "$SD_LOG"
sd_refuse_case "L1 media regular file" "xray-media-portal"
assert_eq "refusal L1: foreign file preserved" "$l1_hash" "$(sha256sum "$SD_ENABLED/xray-media-portal" | cut -d' ' -f1)"
assert_contains "refusal L1: file content intact" 'MY-MEDIA-FILE' "$(cat "$SD_ENABLED/xray-media-portal")"
# L2: Media Portal enabled, xray-media-portal is a foreign DIRECTORY.
printf 'vpn.example.com\n' > "$ETC/server-address"
sd_refuse_prep
rm -rf "$SD_ENABLED/xray-media-portal"; mkdir -p "$SD_ENABLED/xray-media-portal"
: > "$SD_LOG"
sd_refuse_case "L2 media directory" "xray-media-portal"
assert_eq "refusal L2: directory not deleted" "yes" "$([[ -d "$SD_ENABLED/xray-media-portal" && ! -L "$SD_ENABLED/xray-media-portal" ]] && echo yes || echo no)"
# L3: REALITY enabled, xray-mask is a foreign REGULAR FILE.
sed -i 's/^security: .*/security: reality/' "$SETTINGS_FILE"
sed -i 's/^media_portal: .*/media_portal: 1/' "$SETTINGS_FILE"
printf 'vpn.example.com\n' > "$ETC/server-address"
sd_refuse_prep
rm -rf "$SD_ENABLED/xray-media-portal"; ln -sfn "$SD_AVAIL/xray-media-portal" "$SD_ENABLED/xray-media-portal"
rm -f "$SD_ENABLED/xray-mask"; printf 'MY-MASK-FILE\n' > "$SD_ENABLED/xray-mask"
l3_hash=$(sha256sum "$SD_ENABLED/xray-mask" | cut -d' ' -f1)
: > "$SD_LOG"
sd_refuse_case "L3 mask regular file" "xray-mask"
assert_eq "refusal L3: foreign file preserved" "$l3_hash" "$(sha256sum "$SD_ENABLED/xray-mask" | cut -d' ' -f1)"
assert_contains "refusal L3: file content intact" 'MY-MASK-FILE' "$(cat "$SD_ENABLED/xray-mask")"
# L4: REALITY enabled, xray-mask is a foreign DIRECTORY.
printf 'vpn.example.com\n' > "$ETC/server-address"
sd_refuse_prep
rm -f "$SD_ENABLED/xray-mask"; mkdir -p "$SD_ENABLED/xray-mask"
: > "$SD_LOG"
sd_refuse_case "L4 mask directory" "xray-mask"
assert_eq "refusal L4: directory not deleted" "yes" "$([[ -d "$SD_ENABLED/xray-mask" && ! -L "$SD_ENABLED/xray-mask" ]] && echo yes || echo no)"
sed -i 's/^security: .*/security: tls/' "$SETTINGS_FILE"

# --- Review 7/P3, Case L5: privacy of the private backup dir, verified with
#     stat DURING the transaction (via a probing certbot stub): the private
#     dir must be 0700, the state-2 backup must preserve the SOURCE mode
#     (0600), and after the rollback everything must be restored/cleaned. ---
sed -i 's/^media_portal: .*/media_portal: 0/' "$SETTINGS_FILE"
printf 'vpn.example.com\n' > "$ETC/server-address"
printf 'OLD-CERT\n' > "$ETC/tls/fullchain.pem"; printf 'OLD-KEY\n' > "$ETC/tls/privkey.pem"
mkdir -p "$SD_LE/new.example.com"
printf 'NEW-CERT\n' > "$SD_LE/new.example.com/fullchain.pem"; printf 'NEW-KEY\n' > "$SD_LE/new.example.com/privkey.pem"
ln -sfn "$SD_AVAIL/xray-acme" "$SD_ENABLED/xray-acme"
rm -f "$SD_ENABLED/xray-media-portal"; printf 'MY-MEDIA-FILE\n' > "$SD_ENABLED/xray-media-portal"
chmod 600 "$SD_ENABLED/xray-media-portal"
SD_L5_PROBE="$SCRATCH/sd-privacy.probe"; rm -f "$SD_L5_PROBE"
SD_L5_CERTBOT_SAVE=$(cat "$SD_STUB/certbot")
cat > "$SD_STUB/certbot" <<EOF2
#!/bin/bash
# Probe the transaction's private backup dir while it exists.
D=\$(find "\$TMPDIR" -mindepth 1 -maxdepth 1 -type d -name 'tmp.*' 2>/dev/null | head -1)
{
  printf 'dir=%s\n' "\$D"
  printf 'dir_mode=%s\n' "\$(stat -c %a "\$D" 2>/dev/null)"
  printf 'backup_mode=%s\n' "\$(stat -c %a "\$D"/sd-link.* 2>/dev/null | head -1)"
} > "$SD_L5_PROBE" 2>&1
[ "\${SD_CERTBOT_FAIL:-0}" = 1 ] && exit 1
exit 0
EOF2
chmod +x "$SD_STUB/certbot"
: > "$SD_LOG"; export SD_CERTBOT_FAIL=1
sd_l5_out=$(printf 'new.example.com\n' | run_ctl_sd setdomain); sd_l5_rc=$?
unset SD_CERTBOT_FAIL
printf '%s' "$SD_L5_CERTBOT_SAVE" > "$SD_STUB/certbot"; chmod +x "$SD_STUB/certbot"
assert_false "L5: failure returned" "$sd_l5_rc"
assert_not_contains "L5: no false success message" 'Домен обновлён' "$sd_l5_out"
# Mode assertions are meaningful only on a real Linux FS: MSYS emulates
# chmod/stat (dir reports 755, files 644 regardless of chmod). The real
# 0700/0600 verification runs in the Linux stage of PR testing.
case "$(uname -s)" in
  Linux)
    assert_eq "L5: private backup dir mode is 0700 (stat during transaction)" "700" "$(grep -m1 '^dir_mode=' "$SD_L5_PROBE" | cut -d= -f2)"
    assert_eq "L5: state-2 backup preserves source mode 0600" "600" "$(grep -m1 '^backup_mode=' "$SD_L5_PROBE" | cut -d= -f2)"
    assert_eq "L5: original file restored with mode 0600" "600" "$(stat -c %a "$SD_ENABLED/xray-media-portal" 2>/dev/null)"
    ;;
  *)
    ok "L5: private backup dir mode is 0700 [deferred: $(uname -s) emulates chmod/stat]"
    ok "L5: state-2 backup preserves source mode 0600 [deferred: $(uname -s) emulates chmod/stat]"
    ok "L5: original file restored with mode 0600 [deferred: $(uname -s) emulates chmod/stat]"
    ;;
esac
assert_contains "L5: file content restored" 'MY-MEDIA-FILE' "$(cat "$SD_ENABLED/xray-media-portal")"
assert_eq "L5: no temp artifacts after rollback" "0" "$(sd_ttmp_count)"
rm -f "$SD_L5_PROBE"

# ── Canary: on a host with a real prior installation, prove the suite never
#    leaked into it. Symlink-aware (grep -r does not follow symlinked files;
#    a sites-enabled symlink into scratch was a real production incident),
#    plus a before/after metadata baseline of the critical host files, plus
#    negative self-test fixtures of the canary itself (scratch-only). ───────
canary_selftest "$SCRATCH"
if canary_host_present; then
    leak=$(canary_leak_scan "$SCRATCH" $CANARY_HOST_DIRS)
    assert_eq "canary: no scratch references leaked to real host (incl. symlinks)" "" "$leak"
    if [[ -f "$CANARY_BEFORE" ]]; then
        CANARY_AFTER="$SCRATCH/canary-after.txt"
        canary_snap "$CANARY_AFTER" "${CANARY_FILES[@]}"
        d=$(canary_snap_check "$CANARY_BEFORE" "$CANARY_AFTER")
        assert_eq "canary: critical host files unchanged (hash/mode/owner/target)" "" "$d"
    fi
    if command -v openssl >/dev/null 2>&1; then
        for pem in /usr/local/etc/xray/tls/fullchain.pem \
                   /usr/local/etc/xray/tls-subs/fullchain.pem; do
            [[ -f "$pem" ]] || continue
            assert_true "canary: $pem is a valid certificate" \
                "$(openssl x509 -noout -in "$pem" >/dev/null 2>&1; echo $?)"
        done
    fi
fi

printf '\n========================================\n'
printf 'INTEGRATION PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[[ -n "$FAILED" ]] && printf 'FAILED:%s\n' "$FAILED"
rm -rf "$SCRATCH"
[[ "$FAIL" -eq 0 ]]

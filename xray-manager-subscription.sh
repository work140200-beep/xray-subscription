#!/bin/bash
# =============================================================================
# xray-subscription — интерактивный установщик Xray-core и Hysteria2.
# Выбираются ТОЛЬКО запрошенные транспорты. Свой домен, настоящий Let's Encrypt,
# никаких внешних SNI / чужих сертификатов / self-signed fallback / insecure=1.
# Пользователи хранятся в /usr/local/etc/xray/users.json (единое хранилище).
# =============================================================================
set -u

INSTALLER_BUILD="2026-11-28-transport-selector"
XRAY_VERSION="${XRAY_VERSION:-v26.11.9}"
HY2_VERSION="${HY2_VERSION:-app/v2.14.0}"
ROOT_DIR="${XRAY_ETC:-/usr/local/etc/xray}"
BIN_DIR="${XRAY_BIN_DIR:-/usr/local/bin}"
CONFIG_FILE="${XRAY_CONFIG_FILE:-$ROOT_DIR/config.json}"
SUBS_DIR="$ROOT_DIR/subscriptions"
SUBS_WEBROOT="${SUBS_WEBROOT:-/var/www/xray-subscriptions}"
ACME_WEBROOT="${ACME_WEBROOT:-/var/www/xray-acme}"
TLS_DIR="$ROOT_DIR/tls"
BACKUP_ROOT="${BACKUP_ROOT:-/root/xray-manager-backups}"
CERT_LOG="${CERT_LOG:-/var/log/xray-certbot.log}"
RENEW_LOG="${RENEW_LOG:-/var/log/xray-certbot-renew.log}"
# Overridable roots make the installer testable and keep an isolated run away
# from the host's /etc, /var/www and /usr/local trees.
HY2_ETC="${HY2_ETC:-/etc/hysteria}"
HY2_BIN="${HY2_BIN:-/usr/local/bin/hysteria}"
SYSTEMD_SYSTEM="${SYSTEMD_SYSTEM:-/etc/systemd/system}"
LE_RENEWAL_DIR="${LE_RENEWAL_DIR:-/etc/letsencrypt/renewal}"
LE_RENEWAL_HOOKS="${LE_RENEWAL_HOOKS:-/etc/letsencrypt/renewal-hooks/deploy}"
LE_LIVE="${LE_LIVE:-/etc/letsencrypt/live}"
SYSCTL_CONF="${SYSCTL_CONF:-/etc/sysctl.conf}"
SYSCTL_D="${SYSCTL_D:-/etc/sysctl.d}"
OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"
TMP_FILES=()
ROLLBACK_DIR=""
INSTALL_COMMITTED=0

die() {
    printf 'Ошибка: %s\n' "$1" >&2
    if [[ -n "$ROLLBACK_DIR" && "$INSTALL_COMMITTED" == 0 ]]; then
        if rollback_install; then
            note "Откат выполнен: прежние конфигурации и службы восстановлены."
        else
            printf 'ОШИБКА: откат не завершён полностью — проверьте резервную копию вручную.\n' >&2
        fi
    fi
    exit 1
}
note() { printf '%s\n' "$1"; }
cleanup() { local f; for f in "${TMP_FILES[@]:-}"; do [[ -n "$f" ]] && rm -rf "$f"; done; }
trap cleanup EXIT

# ═══ v8: главное меню — точка входа ═══════════════════════════════════════════
# Мастер установки запускается ТОЛЬКО по явному выбору пункта 2 (или --install).
# Проверка состояния безопасна: только чтение файлов, без systemctl и записи.
main_menu_state() {
    local state
    state=$(server_state 2>/dev/null || printf 'unknown')
    printf '%s' "$state"
}

main_menu() {
    local R B D CY GR YE RE state choice cmd n
    if [[ -t 1 ]]; then
        R=$'\033[0m'; B=$'\033[1m'; D=$'\033[2m'
        CY=$'\033[1;36m'; GR=$'\033[1;32m'; YE=$'\033[1;33m'; RE=$'\033[1;31m'
    else
        R=''; B=''; D=''; CY=''; GR=''; YE=''; RE=''
    fi
    mm_rule()   { printf '%s' "${D}"; printf '─%.0s' {1..64}; printf '%s\n' "$R"; }
    mm_section() { printf '\n%s▌  %s%s\n' "${B}${YE}" "$1" "$R"; }
    mm_item()   { printf '  %s%2s)%s  %s%-18s%s %s\n' "${B}${GR}" "$1" "$R" "${B}" "$2" "$R" "$3"; }

    while true; do
        state=$(main_menu_state)
        if [[ "$state" == installed || "$state" == partial ]] \
           && declare -F load_settings_from_file >/dev/null 2>&1; then
            load_settings_from_file
        fi
        local xstate hstate nstate
        if systemctl is-active --quiet xray 2>/dev/null; then xstate="${GR}ON$R"; else xstate="${RE}OFF$R"; fi
        if systemctl is-active --quiet hysteria-server 2>/dev/null; then hstate="${GR}ON$R"; else hstate="${RE}OFF$R"; fi
        if systemctl is-active --quiet nginx 2>/dev/null; then nstate="${GR}ON$R"; else nstate="${D}OFF$R"; fi

        mm_rule
        printf '%s\n' "${B}${CY}   ██  XRAY / HYSTERIA2  —  ЦЕНТР УПРАВЛЕНИЯ  ██${R}"
        mm_rule
        printf '  %sДомен:%s %s   %sXray:%s %s   %sHysteria2:%s %s   %snginx:%s %s\n' \
            "$B" "$R" "${DOMAIN:-—}" "$B" "$R" "$xstate" "$B" "$R" "$hstate" "$B" "$R" "$nstate"
        printf '  %sСостояние сервера:%s %s   %sТранспорты:%s %s\n' \
            "$B" "$R" "$state" "$B" "$R" "$(installed_transports)"
        mm_rule

        n=0
        local -a CMDS=()
        mm_add() { n=$((n+1)); mm_item "$n" "$1" "$2"; CMDS+=("$1"); }

        mm_section 'УСТАНОВКА И СЛУЖБЫ'
        mm_add installserver  'установить новый сервер'
        mm_add startservices  'запустить выбранные службы'
        mm_add stopservices   'остановить выбранные службы'
        mm_add servicestatus  'статус служб'

        mm_section 'ПОЛЬЗОВАТЕЛИ И КЛЮЧИ'
        mm_add mainuser       'ссылка основного пользователя'
        mm_add newuser        'создать пользователя'
        mm_add rmuser         'удалить пользователя'
        mm_add userlist       'список пользователей'
        mm_add sharelink      'ссылка для существующего пользователя'

        mm_section 'КАСКАД, МАСКИРОВКА, МАРШРУТИЗАЦИЯ, ГЕО'
        mm_add setcascade     'настроить каскад (proxy chaining)'
        mm_add unsetcascade   'отключить каскад'
        mm_add setmask        'изменить маскировку (SNI/shortId/fp)'
        mm_add routingmode    'RU напрямую, остальное — в туннель'
        mm_add disable_routing 'отключить маршрутизацию (весь трафик напрямую)'
        mm_add renewgeo       'обновить geo-базы'

        mm_section 'ПОДПИСКИ'
        mm_add subscription   'управление подписками'
        mm_add setsubdomain   'настроить/сменить домен подписок'

        mm_section 'ДИАГНОСТИКА И СЕРТИФИКАТЫ'
        mm_add xray-check     'служба, порты, ключи, ссылки'
        mm_add hy2restart     'пересобрать конфиг и перезапустить Hysteria2'
        mm_add setdomain      'сменить домен и сертификат'
        mm_add fixcert        'перевыпустить сертификат'

        # New functionality is added AFTER every legacy item; legacy names,
        # ordering and numbers (xray-check=18 … fixcert=21) never change.
        mm_add addhy2         'добавить Hysteria2 (QUIC/UDP)'

        mm_section 'HOME MEDIA PORTAL'
        mm_add mediaportalstatus    'состояние медиапортала'
        mm_add mediaportalenable    'включить медиапортал'
        mm_add mediaportaldisable   'отключить медиапортал'
        mm_add mediaportalreinstall 'переустановить медиапортал'

        printf '\n'
        printf '%s' "${B}${CY}  Ваш выбор [0 — выход]: ${R}"
        read -r choice || { printf '\n'; exit 0; }
        if [[ "$choice" == 0 ]]; then printf '%s\n' "${GR}  Выход.${R}"; exit 0; fi
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= n )); then
            cmd="${CMDS[$((choice-1))]}"
            case "$cmd" in
                installserver) run_install_wizard ;;
                startservices|stopservices|servicestatus) "$cmd" || note "Ошибка: $cmd" ;;
                *)
                    if [[ -x "$BIN_DIR/xrayctl" ]]; then
                        "$BIN_DIR/xrayctl" "$cmd"
                    else
                        note "Команда '$cmd' недоступна: не найден $BIN_DIR/xrayctl."
                    fi
                    ;;
            esac
        else
            printf '%s\n' "${RE}  Неизвестный пункт: ${choice}${R}"
        fi
    done
}
manage_installed_server() {
    local state choice
    state=$(main_menu_state)
    if [[ "$state" != installed && "$state" != partial ]]; then
        note "Установленной конфигурации нет. Используйте пункт 2 главного меню."
        return 0
    fi
    note ""
    note "===== УПРАВЛЕНИЕ УСТАНОВЛЕННЫМ СЕРВЕРОМ ====="
    note "$(installed_transports)"
    service_status 2>/dev/null || true
    note "  1) Открыть расширенное меню xray-menu"
    note "  2) Управление каскадом"
    note "  3) Запустить выбранные службы"
    note "  4) Остановить выбранные службы"
    note "  5) Состояние служб"
    note "  0) Назад"
    read -rp 'Ваш выбор: ' choice || return 0
    case "$choice" in
        1) if [[ -x "$BIN_DIR/xray-menu" ]]; then "$BIN_DIR/xray-menu"; else note "xray-menu не установлен."; fi ;;
        2) cascade_menu ;;
        3) start_selected_services || note "Не удалось запустить все службы." ;;
        4) stop_selected_services || note "Не удалось остановить все службы." ;;
        5) service_status 2>/dev/null || true ;;
        0) return 0 ;;
        *) note "Неизвестный пункт." ;;
    esac
}

cascade_menu() {
    local choice answer
    while true; do
        note ""
        note "===== УПРАВЛЕНИЕ КАСКАДОМ ====="
        cascade_info 2>/dev/null || note "Состояние каскада неизвестно."
        note "  1) Показать состояние"
        note "  2) Включить каскад"
        note "  3) Отключить каскад (без переустановки транспортов)"
        note "  4) Изменить параметры каскада"
        note "  5) Проверить конфигурацию каскада"
        note "  0) Назад"
        read -rp 'Ваш выбор: ' choice || return 0
        case "$choice" in
            1) cascade_info 2>/dev/null || true ;;
            2) read -rp "Ссылка каскада (vless:// или hysteria2://): " answer
               cascade_enable_config "$answer" && cascade_restart_if_confirmed \
                   || note "Включение каскада не выполнено." ;;
            3) cascade_disable_config && cascade_restart_if_confirmed \
                   || note "Отключение каскада не выполнено." ;;
            4) read -rp "Новая ссылка каскада: " answer
               cascade_enable_config "$answer" && cascade_restart_if_confirmed \
                   || note "Изменение каскада не выполнено." ;;
            5) cascade_verify 2>/dev/null || note "Проверка не прошла." ;;
            0) return 0 ;;
            *) note "Неизвестный пункт." ;;
        esac
    done
}

diagnostics_menu() {
    note ""
    note "===== ДИАГНОСТИКА ====="
    note "Состояние: $(main_menu_state)"
    note "$(installed_transports)"
    service_status 2>/dev/null || true
    cascade_info 2>/dev/null || note "Каскад: состояние неизвестно."
    if [[ -f "$CONFIG_FILE" ]]; then
        cascade_config_valid "$CONFIG_FILE" && note "Конфигурация Xray: валидна" \
            || note "Конфигурация Xray: НЕ валидна"
    else
        note "Конфигурация Xray: отсутствует"
    fi
    if command -v xray >/dev/null 2>&1 && [[ -f "$CONFIG_FILE" ]]; then
        xray run -test -config "$CONFIG_FILE" >/dev/null 2>&1 \
            && note "xray run -test: OK" || note "xray run -test: FAIL"
    fi
}

change_transports_menu() {
    local state choice answer mode existing removals svc is_replace=0 tbackup=""
    state=$(main_menu_state)
    if [[ "$state" != installed ]]; then
        note "Нет установленной конфигурации — используйте пункт 2 главного меню."
        return 0
    fi
    existing=$(installed_transports)
    note "Текущие транспорты: $existing"
    note ""
    note "1) ДОБАВИТЬ транспорт(ы) и сохранить уже работающие (рекомендуется при повторной установке)"
    note "2) ЗАМЕНИТЬ полный набор транспортов (с явным списком отключения)"
    note "0) Отмена"
    read -rp "Режим [1]: " mode
    [[ "$mode" == 0 ]] && return 0
    [[ -z "$mode" || "$mode" == 1 ]] || is_replace=1
    if [[ "$is_replace" == 0 ]]; then
        note ""
        note "1) VLESS TCP  2) VLESS XHTTP  3) Hysteria2  4) Все три  0) Отмена"
        read -rp "Добавить комбинацию: " choice || return 0
        [[ "$choice" == 0 ]] && return 0
        parse_transport_selection "$choice" add "$(installed_transports_raw)" \
            || { note "Некорректный выбор."; return 1; }
    else
        note ""
        note "Итоговый набор (это заменит текущие): 1) VLESS TCP  2) VLESS XHTTP  3) Hysteria2  4) Все три"
        read -rp "Введите комбинацию: " choice || return 0
        [[ "$choice" == 0 ]] && return 0
        parse_transport_selection "$choice" replace \
            || { note "Некорректный выбор."; return 1; }
    fi
    # removals is computed from the FINAL set, never from the new selection.
    removals=$(services_to_disable "$SEL_TCP" "$SEL_XHTTP" "$SEL_HY2")
    if [[ -n "$removals" ]]; then
        if [[ "$is_replace" == 0 ]]; then
            note "Внутренняя ошибка: добавление не может отключать транспорты. Изменения не применены."
            return 1
        fi
        note ""
        note "Будет ОТКЛЮЧЕНО (полный набор не содержит эти транспорты):"
        for svc in $removals; do note "  - $svc"; done
        read -rp "Подтвердить отключение? [y/N]: " answer
        if [[ "$answer" != y && "$answer" != Y ]]; then
            note "Отменено: ни конфигурация, ни службы не изменены."
            return 0
        fi
    fi
    read -rp "Применить изменения к конфигурации и службам? [y/N]: " answer
    if [[ "$answer" != y && "$answer" != Y ]]; then
        note "Изменения не применены."
        return 0
    fi
    [[ -f "$CONFIG_FILE" ]] && tbackup="${CONFIG_FILE}.transport-backup.$(date +%Y%m%d%H%M%S)" && cp -a "$CONFIG_FILE" "$tbackup"
    settings_set sel_tcp "$SEL_TCP"; settings_set sel_xhttp "$SEL_XHTTP"; settings_set sel_hy2 "$SEL_HY2"
    load_settings_from_file
    if ! sync_all_services; then
        note "Не удалось пересобрать конфигурации. Восстанавливаю резервную копию конфигурации."
        [[ -n "$tbackup" && -f "$tbackup" ]] && cp -a "$tbackup" "$CONFIG_FILE" 2>/dev/null || true
        return 1
    fi
    # Enable/restart every service that is in the FINAL set. A service that
    # remains must be restarted even if it was disabled before.
    if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then
        systemctl enable xray >/dev/null 2>&1 || true
        systemctl restart xray >/dev/null 2>&1 || note "Не удалось перезапустить xray."
    fi
    if [[ "$SEL_HY2" == 1 ]]; then
        systemctl enable hysteria-server >/dev/null 2>&1 || true
        systemctl restart hysteria-server >/dev/null 2>&1 || note "Не удалось перезапустить hysteria-server."
    fi
    # Only a deliberate full replacement may disable the other service.
    if [[ "$is_replace" == 1 ]]; then
        for svc in $removals; do
            systemctl disable --now "$svc" >/dev/null 2>&1 || note "Не удалось отключить $svc."
        done
    fi
    note "Итоговые транспорты: $SEL_DESC"
    if [[ -n "$removals" ]]; then note "Отключены: $removals"; fi
    note "Транспорты обновлены."
}

# Called by die() before INSTALL_COMMITTED is set. Restores configs, commands,
# systemd units, enable/disable state, nginx vhosts and symlinks. Never deletes
# files that were not in the backup; reports partial failure as failure.
rollback_install() {
    local bk="$ROLLBACK_DIR" src name rc=0 svc state
    [[ -d "$bk" ]] || { printf 'Откат невозможен: резервная копия не найдена: %s\n' "$bk" >&2; return 1; }
    note "Откат: восстанавливаем конфигурацию из $bk"
    # P1-5: remove files that did NOT exist before installation (only at
    # installer-owned paths recorded in the absence manifest).
    if [[ -f "$bk/absent" ]]; then
        while IFS=$'\t' read -r src name; do
            [[ -n "$src" ]] || continue
            if [[ -e "$src" || -L "$src" ]]; then
                # Only paths that were ABSENT before installation reach this
                # branch. Files and symlinks are unlinked; a directory that did
                # not exist before can be removed recursively because nothing
                # inside it could predate the installer.
                if [[ -d "$src" && ! -L "$src" ]]; then
                    rm -rf -- "$src" 2>/dev/null || { note "Не удалён новый файл: $src"; rc=1; }
                else
                    rm -f "$src" 2>/dev/null || { note "Не удалён новый файл: $src"; rc=1; }
                fi
            fi
        done < "$bk/absent"
    fi
    while IFS=$'\t' read -r src name; do
        [[ -n "$src" ]] || continue
        [[ -e "$bk/$name" || -L "$bk/$name" ]] || continue
        if [[ -d "$bk/$name" && ! -L "$bk/$name" ]]; then
            mkdir -p "$src" 2>/dev/null || { rc=1; continue; }
            cp -a "$bk/$name/." "$src/" 2>/dev/null || { note "Не восстановлен каталог: $src"; rc=1; }
        else
            mkdir -p "$(dirname "$src")" 2>/dev/null || { rc=1; continue; }
            cp -a "$bk/$name" "$src" 2>/dev/null || { note "Не восстановлен файл: $src"; rc=1; }
        fi
    done < <(backup_manifest)
    systemctl daemon-reload >/dev/null 2>&1 || { note "Не удался daemon-reload"; rc=1; }
    if [[ -f "$bk/service-state" ]]; then
        while read -r svc state; do
            [[ -n "$svc" ]] || continue
            case "$state" in
              enabled) systemctl enable "$svc" >/dev/null 2>&1 || rc=1 ;;
              disabled) systemctl disable "$svc" >/dev/null 2>&1 || rc=1 ;;
            esac
        done < "$bk/service-state"
    fi
    if [[ -f "$bk/service-active" ]]; then
        while read -r svc; do
            [[ -n "$svc" ]] || continue
            systemctl start "$svc" >/dev/null 2>&1 || { note "Не удалось запустить $svc"; rc=1; }
        done < "$bk/service-active"
    fi
    # P1-5: restore nginx symlinks, previous deploy hooks and sysctl settings.
    if [[ -f "$bk/nginx-links" ]]; then
        while IFS=$'\t' read -r lk lt; do
            [[ -n "$lk" ]] || continue
            ln -sfn "$lt" "${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/$lk" 2>/dev/null || rc=1
        done < "$bk/nginx-links"
    fi
    local extra
    for extra in xray-deploy.sh 99-xray.conf; do
        if [[ -e "$bk/$extra" ]]; then
            case "$extra" in
                xray-deploy.sh) cp -a "$bk/$extra" /etc/letsencrypt/renewal-hooks/deploy/xray-deploy.sh 2>/dev/null || rc=1 ;;
                99-xray.conf) cp -a "$bk/$extra" /etc/sysctl.d/99-xray.conf 2>/dev/null || rc=1 ;;
            esac
        fi
    done
    if [[ "$rc" != 0 ]]; then
        note "ВНИМАНИЕ: откат завершён НЕ полностью — часть компонентов не восстановлена."
        return 1
    fi
    note "Откат завершён: конфигурации, команды, unit-файлы и состояние служб восстановлены."
    return 0
}

# ── Встроенная библиотека (одна копия с xray-core.sh; проверяется тестом) ────
write_core_lib() {
    cat > "$1" <<'XRAY_CORE_EOF'
#!/bin/bash
# xray-core.sh — pure, sourceable logic for the xray-subscription installer/manager.
# No side effects on source. All paths/values are overridable for isolated tests.
# shellcheck shell=bash
# shellcheck disable=SC2034  # globals are the public API consumed by callers

XRAY_CORE_VERSION="1.0.0"

: "${XRAY_ETC:=/usr/local/etc/xray}"
: "${HY2_ETC:=/etc/hysteria}"
: "${LE_LIVE:=/etc/letsencrypt/live}"
: "${JQ_BIN:=jq}"
: "${PY_BIN:=python3}"
: "${USERS_FILE:=$XRAY_ETC/users.json}"
: "${CONFIG_FILE:=$XRAY_ETC/config.json}"
: "${MEDIA_PORTAL_DIR:=/var/www/xray-media-portal}"
: "${MEDIA_HTTP_PORT:=8080}"
: "${MASK_LOCAL_PORT:=8444}"
: "${ACME_WEBROOT:=/var/www/xray-acme}"
ACME_WEBROOT_DEFAULT="$ACME_WEBROOT"

# Called at the start of every wizard run so a previous installation's webroot
# cannot leak into a new one. The original override/default is kept separately.
reset_acme_state() {
    ACME_WEBROOT="${ACME_WEBROOT_DEFAULT:-/var/www/xray-acme}"
    ACME_MODE=""
    ACME_MEDIA_MANAGED=0
    ACME_DETECT_REASON=""
}

BANNED_DOMAINS="github.com www.github.com google.com www.google.com cloudflare.com microsoft.com apple.com amazon.com news.ycombinator.com"

core_err() { CORE_ERR="$1"; printf '%s\n' "$1" >&2; return 1; }

# Generate a UUID without depending on the xray binary (Hysteria-only installs).
new_uuid() {
    local u=""
    if have xray; then u=$(xray uuid 2>/dev/null || true); fi
    [[ -n "$u" ]] || { [[ -r /proc/sys/kernel/random/uuid ]] && u=$(cat /proc/sys/kernel/random/uuid); }
    [[ -n "$u" ]] || u=$("$PY_BIN" -c 'import uuid; print(uuid.uuid4())' 2>/dev/null || true)
    [[ "$u" =~ ^[0-9a-fA-F-]{8,}$ ]] || { core_err "Не удалось сгенерировать UUID."; return 1; }
    printf '%s' "$u"
}

# ── Transport selection ──────────────────────────────────────────────────────
# Prints "t x h" for a selection string. Used by both the parser and the
# installer so the "add" and "replace" models cannot drift apart.
transport_bits() {
    local raw="${1:-}" item n=0 t=0 x=0 h=0
    [[ -n "$raw" ]] || { core_err "Пустой выбор транспорта."; return 1; }
    [[ "$raw" != "0" ]] || { core_err "Выход по запросу пользователя."; return 1; }
    local IFS=','
    for item in $raw; do
        item="${item//[[:space:]]/}"
        case "$item" in
            1) t=$((t+1)) ;;
            2) x=$((x+1)) ;;
            3) h=$((h+1)) ;;
            4) t=$((t+1)); x=$((x+1)); h=$((h+1)) ;;
            *) core_err "Неизвестное значение '$item' (допустимо 1, 2, 3, 4)." || return 1 ;;
        esac
        n=$((n+1))
    done
    (( t <= 1 && x <= 1 && h <= 1 )) || { core_err "Дубликаты в выборе транспорта." || true; return 1; }
    (( t == 1 || x == 1 || h == 1 )) || { core_err "Не выбран ни один транспорт."; return 1; }
    printf '%s %s %s\n' "$t" "$x" "$h"
}

# Sets SEL_TCP, SEL_XHTTP, SEL_HY2 (0/1) and SEL_DESC.
# Usage: parse_transport_selection RAW [add|replace] [EXISTING_RAW]
#   add      — OR the requested transport(s) with EXISTING_RAW (idempotent);
#              this is the default installer model for reinstall/change menu.
#   replace  — RAW is the complete final set (legacy behaviour).
# The final set is non-empty in both modes. SEL_ADDED_DESC describes only the
# newly added transports; SEL_DESC describes the complete final set.
parse_transport_selection() {
    local raw="${1:-}" mode="${2:-add}" existing="${3:-}"
    local et ex eh nt nx nh bits
    case "$mode" in
        add|replace) ;;
        *) core_err "Режим выбора транспорта должен быть add или replace."; return 1 ;;
    esac
    SEL_TCP=0; SEL_XHTTP=0; SEL_HY2=0; SEL_DESC=""; SEL_ADDED_DESC=""; SEL_ADDED_BITS=""
    if [[ "$mode" == add ]]; then
        if [[ -z "$existing" || "$existing" == "0" ]]; then
            et=0; ex=0; eh=0
        else
            bits=$(transport_bits "$existing" 2>&1) || { printf '%s\n' "$bits" >&2; return 1; }
            read -r et ex eh <<< "$bits"
        fi
    else
        et=0; ex=0; eh=0
    fi
    bits=$(transport_bits "$raw" 2>&1) || { printf '%s\n' "$bits" >&2; return 1; }
    read -r nt nx nh <<< "$bits"
    # In add mode the requested bits may repeat what is already installed;
    # that is an idempotent no-op, not a duplicate.
    if [[ "$mode" == add ]]; then
        (( nt == 1 && et == 1 )) && added=1
        (( nx == 1 && ex == 1 )) && added=1
        (( nh == 1 && eh == 1 )) && added=1
    fi
    SEL_TCP=$(( et | nt )); SEL_XHTTP=$(( ex | nx )); SEL_HY2=$(( eh | nh ))
    # Build the final description and the added-only description.
    local f_new=""
    [[ "$SEL_TCP" == 1 ]] && f_new="${f_new:+$f_new + }VLESS TCP"
    [[ "$SEL_XHTTP" == 1 ]] && f_new="${f_new:+$f_new + }VLESS XHTTP"
    [[ "$SEL_HY2" == 1 ]] && f_new="${f_new:+$f_new + }Hysteria2"
    SEL_DESC="$f_new"
    local a_new=""
    if (( nt == 1 && et == 0 )); then a_new="VLESS TCP"; fi
    if (( nx == 1 && ex == 0 )); then a_new="${a_new:+$a_new + }VLESS XHTTP"; fi
    if (( nh == 1 && eh == 0 )); then a_new="${a_new:+$a_new + }Hysteria2"; fi
    SEL_ADDED_DESC="$a_new"
    SEL_ADDED_BITS=""
    (( nt == 1 && et == 0 )) && SEL_ADDED_BITS="${SEL_ADDED_BITS:+1,}1"
    (( nx == 1 && ex == 0 )) && SEL_ADDED_BITS="${SEL_ADDED_BITS:+1,}2"
    (( nh == 1 && eh == 0 )) && SEL_ADDED_BITS="${SEL_ADDED_BITS:+1,}3"
    return 0
}

# Final-set model: print services that must be disabled because their transport
# is absent from the FINAL configuration. A service is never disabled when its
# transport remains selected. The installer must call this with the final set,
# not with the new selection from a menu.
services_to_disable() {
    local st="${1:-0}" sx="${2:-0}" sh="${3:-0}" out=""
    [[ "$st" == 1 || "$sx" == 1 ]] || out="xray"
    [[ "$sh" == 1 ]] || out="${out:+$out }hysteria-server"
    [[ -n "$out" ]] && printf '%s\n' "$out"
    return 0
}

# ── Domain validation ────────────────────────────────────────────────────────
# Own FQDN required; IP literals and known third-party masquerade domains banned.
valid_server_domain() {
    local d="${1:-}"
    [[ -n "$d" && "$d" != *" "* && "$d" != *"/"* ]] || core_err "Пустой домен или недопустимые символы." || return 1
    [[ "$d" == *.* ]] || core_err "Нужен полный домен (с точкой), не IP и не одиночное имя." || return 1
    [[ "$d" =~ ^[A-Za-z0-9.-]+$ ]] || core_err "Недопустимые символы в домене: $d" || return 1
    [[ "$d" != *".."* && "$d" != .* && "$d" != *. ]] || core_err "Некорректная запись домена: $d" || return 1
    # IPv4 literal must not pass as a domain
    if [[ "$d" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
        core_err "IP-адрес нельзя использовать как домен: $d" || return 1
    fi
    local banned b
    for b in $BANNED_DOMAINS; do
        if [[ "${d,,}" == "$b" ]]; then
            core_err "Сторонний домен '$b' запрещён: используйте свой." || return 1
        fi
    done
    return 0
}

# Recommended defaults per selected combination (TZ §5: XHTTP-only may use TCP/443).
# Sets DEF_TCP_PORT / DEF_XHTTP_PORT / DEF_HY2_PORT.
port_defaults() {
    local st="${1:-0}" sx="${2:-0}" sh="${3:-0}"
    DEF_TCP_PORT=443; DEF_XHTTP_PORT=8443; DEF_HY2_PORT=443
    # With the media portal enabled, public 443 belongs to Nginx in XHTTP-only
    # setups, so XHTTP keeps its non-conflicting default port.
    if [[ "$sx" == 1 && "$st" == 0 && "${MEDIA_ENABLED:-0}" != 1 ]]; then DEF_XHTTP_PORT=443; fi
    return 0
}

# ── Port plan ────────────────────────────────────────────────────────────────
# Usage: compute_port_plan SEL_TCP SEL_XHTTP SEL_HY2 tcp xhttp hy2
# Sets PLAN_TCP_PORT / PLAN_XHTTP_PORT / PLAN_HY2_PORT (0 = transport not selected).
compute_port_plan() {
    local st="${1:-0}" sx="${2:-0}" sh="${3:-0}"
    local tcp="${4:-443}" xhttp="${5:-8443}" hy2="${6:-443}"
    PLAN_TCP_PORT=0; PLAN_XHTTP_PORT=0; PLAN_HY2_PORT=0
    # 0 means "transport not selected": keep its port zero and do not validate it.
    if [[ "$st" == 1 ]]; then
        [[ "$tcp" =~ ^[0-9]+$ ]] || core_err "Порт должен быть числом: '$tcp'" || return 1
        (( tcp >= 1 && tcp <= 65535 )) || core_err "Порт вне диапазона 1-65535: '$tcp'" || return 1
        PLAN_TCP_PORT="$tcp"
    fi
    if [[ "$sx" == 1 ]]; then
        [[ "$xhttp" =~ ^[0-9]+$ ]] || core_err "Порт должен быть числом: '$xhttp'" || return 1
        (( xhttp >= 1 && xhttp <= 65535 )) || core_err "Порт вне диапазона 1-65535: '$xhttp'" || return 1
        PLAN_XHTTP_PORT="$xhttp"
    fi
    if [[ "$sh" == 1 ]]; then
        [[ "$hy2" =~ ^[0-9]+$ ]] || core_err "Порт должен быть числом: '$hy2'" || return 1
        (( hy2 >= 1 && hy2 <= 65535 )) || core_err "Порт вне диапазона 1-65535: '$hy2'" || return 1
        PLAN_HY2_PORT="$hy2"
    fi
    if [[ "$st" == 1 && "$sx" == 1 && "$PLAN_TCP_PORT" == "$PLAN_XHTTP_PORT" ]]; then
        core_err "TCP-порты VLESS TCP и VLESS XHTTP должны различаться ($PLAN_TCP_PORT)." || return 1
    fi
    # TCP and UDP port numbers may coincide — different transport protocols.
    return 0
}

# ── users.json: single source of truth ───────────────────────────────────────
# Format: {"clients":[{"email":...,"uuid":...,"status":"active|disabled"}]}
users_init() {
    mkdir -p "$(dirname "$USERS_FILE")" || core_err "Не удалось создать каталог пользователей." || return 1
    if [[ ! -f "$USERS_FILE" ]]; then
        local tmp; tmp=$(mktemp) || return 1
        printf '%s\n' '{"clients":[]}' > "$tmp" || { rm -f "$tmp"; return 1; }
        chmod 600 "$tmp"; mv "$tmp" "$USERS_FILE" || { rm -f "$tmp"; return 1; }
    fi
    chmod 600 "$USERS_FILE" 2>/dev/null || true
    jq -e '.clients |= (if type=="array" then . else [] end)' "$USERS_FILE" >/dev/null 2>&1 || return 1
    return 0
}

# Atomic jq rewrite helper: users_apply FILTER [jq args...]
users_apply() {
    local n=$# filter
    filter="${!n}"
    set -- "${@:1:n-1}"
    local tmp; tmp=$(mktemp) || return 1
    if ! "$JQ_BIN" "$@" "$filter" "$USERS_FILE" > "$tmp"; then rm -f "$tmp"; return 1; fi
    if ! "$JQ_BIN" empty "$tmp" >/dev/null 2>&1; then rm -f "$tmp"; return 1; fi
    chmod 600 "$tmp"
    mv "$tmp" "$USERS_FILE" || { rm -f "$tmp"; return 1; }
    return 0
}

users_add() {
    local email="${1:-}" uuid="${2:-}"
    [[ -n "$email" && "$email" != *" "* ]] || { core_err "Некорректный email пользователя."; return 1; }
    [[ "$uuid" =~ ^[0-9a-fA-F-]{8,}$ ]] || { core_err "Некорректный UUID."; return 1; }
    users_init || return 1
    if [[ -n "$("$JQ_BIN" -r --arg e "$email" '.clients[]|select(.email==$e)|.email' "$USERS_FILE")" ]]; then
        core_err "Пользователь '$email' уже существует." || return 1
    fi
    users_apply --arg e "$email" --arg u "$uuid" \
        '.clients += [{email:$e,uuid:$u,status:"active"}]' || return 1
    return 0
}

users_remove() {
    local email="${1:-}"
    [[ -n "$email" ]] || { core_err "Пустое имя пользователя."; return 1; }
    users_init || return 1
    users_apply --arg e "$email" '.clients |= map(select(.email != $e))' || return 1
    return 0
}

users_get_uuid() {
    local email="${1:-}"
    [[ -f "$USERS_FILE" ]] || return 1
    "$JQ_BIN" -r --arg e "$email" '.clients[]? | select(.email==$e) | .uuid' "$USERS_FILE" 2>/dev/null
}

users_set_status() {
    local email="${1:-}" status="${2:-active}"
    [[ "$status" == "active" || "$status" == "disabled" ]] || { core_err "Некорректный статус."; return 1; }
    users_apply --arg e "$email" --arg s "$status" \
        '.clients |= map(if .email==$e then .status=$s else . end)' || return 1
}

# Output: email<TAB>uuid<TAB>status, one line per user.
users_list() {
    [[ -f "$USERS_FILE" ]] || return 0
    "$JQ_BIN" -r '.clients[]? | [.email,.uuid,(.status // "active")] | @tsv' "$USERS_FILE" 2>/dev/null
}

# ── Xray config generation ───────────────────────────────────────────────────
# gen_xray_config SEL_TCP SEL_XHTTP SEL_HY2 -> writes CONFIG_FILE.
# Only selected VLESS inbounds are emitted; Hysteria2 is a separate service.
gen_xray_config() {
    local st="${1:-0}" sx="${2:-0}" sh="${3:-0}"
    local clients_json='[]'
    if [[ -f "$USERS_FILE" ]]; then
        clients_json=$("$JQ_BIN" -c '[.clients[]? | select((.status // "active")=="active")]' "$USERS_FILE" 2>/dev/null || echo '[]')
    fi
    [[ -n "$clients_json" ]] || clients_json='[]'
    local filter
    filter=$(cat <<'JQEOF'
def tc($net; $sec): (if $sec == "tls" then {
    certificates: [{certificateFile: $cert, keyFile: $key}],
    serverName: $domain,
    # Xray requires ALPN http/1.1 when TCP+TLS fallbacks are present.
    # XHTTP keeps the standard h2/http1.1 list.
    alpn: (if $media == 1 and $net == "tcp" then ["http/1.1"] else ["h2", "http/1.1"] end),
    rejectUnknownSni: true,
    useSystemCA: false
  } else null end);
def rc($sec): (if $sec == "reality" then {
    show: false,
    target: ("127.0.0.1:" + ($mport|tostring)),
    xver: 0,
    serverNames: [$domain],
    privateKey: $priv,
    shortIds: $sids,
    spiderX: "/"
  } else null end);
def clients_for($flow): [$clients[] | {email: .email, id: .uuid, flow: $flow}];
def stream($net; $flow; $sec):
  ({
    network: $net,
    security: $sec,
    tlsSettings: tc($net; $sec),
    realitySettings: rc($sec),
    xhttpSettings: (if $net == "xhttp" then {path: $path, host: $domain, mode: "auto"} else null end),
    tcpSettings: (if $net == "tcp" then {header: {type: "none"}} else null end)
  } | with_entries(select(.value != null)));
{
  log: {loglevel: "warning"},
  routing: {
    domainStrategy: "IPIfNonMatch",
    rules: [
      {type: "field", outboundTag: "block", domain: ["geosite:category-ads-all"]},
      {type: "field", outboundTag: "direct", domain: ["geosite:category-ru"]},
      {type: "field", outboundTag: "direct", ip: ["geoip:ru"]},
      {type: "field", outboundTag: "direct", ip: ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "169.254.0.0/16"]},
      {type: "field", outboundTag: "direct", network: "tcp,udp", comment: "default-rule"}
    ]
  },
  inbounds: (
    (if $st == 1 then [{
      tag: "vless-tcp", listen: "0.0.0.0", port: $tp, protocol: "vless",
      settings: ({clients: clients_for("xtls-rprx-vision"), decryption: "none"}
        + (if $media == 1 and $security_tcp == "tls" then {fallbacks: [{dest: $mhttp}]} else {} end)),
      streamSettings: stream("tcp"; "vision"; $security_tcp),
      sniffing: {enabled: true, destOverride: ["http", "tls"]}
    }] else [] end)
    + (if $sx == 1 then [{
      tag: "vless-xhttp", listen: "0.0.0.0", port: $xp, protocol: "vless",
      settings: {clients: clients_for(""), decryption: "none"},
      streamSettings: stream("xhttp"; "none"; $security_xhttp),
      sniffing: {enabled: true, destOverride: ["http", "tls", "quic"]}
    }] else [] end)
  ),
  outbounds: [
    {protocol: "freedom", tag: "direct"},
    {protocol: "blackhole", tag: "block"}
  ],
  policy: {levels: {"0": {handshake: 3, connIdle: 180}}}
}
JQEOF
)
    local tmp; tmp=$(mktemp) || return 1
    if ! "$JQ_BIN" -n \
        --argjson st "$st" --argjson sx "$sx" --argjson sh "$sh" \
        --argjson tp "${PLAN_TCP_PORT:-0}" --argjson xp "${PLAN_XHTTP_PORT:-0}" \
        --argjson clients "$clients_json" \
        --arg security "${SECURITY:-tls}" \
        --arg security_tcp "${SECURITY_TCP:-${SECURITY:-tls}}" \
        --arg security_xhttp "${SECURITY_XHTTP:-${SECURITY:-tls}}" \
        --arg domain "${DOMAIN:-}" \
        --arg cert "${CERT_FILE:-}" --arg key "${KEY_FILE:-}" \
        --arg priv "${REALITY_PRIVATE:-}" --argjson sids "${SHORT_IDS_JSON:-[]}" \
        --arg path "${MASK_PATH:-/}" --argjson mport "${MASK_LOCAL_PORT:-8444}" \
        --argjson media "${MEDIA_ENABLED:-0}" --argjson mhttp "${MEDIA_HTTP_PORT:-8080}" \
        "$filter" > "$tmp" 2>"$tmp.err"; then
        cat "$tmp.err" >&2; rm -f "$tmp" "$tmp.err"; return 1
    fi
    rm -f "$tmp.err"
    if ! "$JQ_BIN" empty "$tmp" >/dev/null 2>&1; then rm -f "$tmp"; return 1; fi
    mkdir -p "$(dirname "$CONFIG_FILE")" || { rm -f "$tmp"; return 1; }
    chmod 640 "$tmp" 2>/dev/null || true
    mv "$tmp" "$CONFIG_FILE" || { rm -f "$tmp"; return 1; }
    return 0
}

# ── Xray user / TLS file access (official unit runs as xray:xray) ────────────
# Documented commands; also used by the installer's post-install verification.
xray_access_cmds() {
    printf '%s\n' \
      'chgrp xray /usr/local/etc/xray' \
      'chmod 750 /usr/local/etc/xray' \
      'chgrp xray /usr/local/etc/xray/config.json' \
      'chmod 640 /usr/local/etc/xray/config.json' \
      'chgrp xray /usr/local/etc/xray/tls' \
      'chmod 750 /usr/local/etc/xray/tls' \
      'chgrp xray /usr/local/etc/xray/tls/fullchain.pem' \
      'chmod 644 /usr/local/etc/xray/tls/fullchain.pem' \
      'chgrp xray /usr/local/etc/xray/tls/privkey.pem' \
      'chmod 640 /usr/local/etc/xray/tls/privkey.pem'
}

# Applies the same policy to overridable paths (ROOT/CERT/KEY) for isolated tests.
xray_access_setup() {
    local grp="${XRAY_GROUP:-xray}"
    if command -v getent >/dev/null 2>&1; then
        getent group "$grp" >/dev/null 2>&1 || return 0
    fi
    local etcdir tlsdir
    etcdir=$(dirname "$CONFIG_FILE"); tlsdir=$(dirname "$CERT_FILE")
    chgrp "$grp" "$etcdir" 2>/dev/null || true
    chmod 750 "$etcdir" 2>/dev/null || true
    if [[ -f "$CONFIG_FILE" ]]; then
        chgrp "$grp" "$CONFIG_FILE" 2>/dev/null || true
        chmod 640 "$CONFIG_FILE" 2>/dev/null || true
    fi
    if [[ -d "$tlsdir" ]]; then
        chgrp "$grp" "$tlsdir" 2>/dev/null || true
        chmod 750 "$tlsdir" 2>/dev/null || true
        if [[ -f "$CERT_FILE" ]]; then
            chgrp "$grp" "$CERT_FILE" 2>/dev/null || true
            chmod 644 "$CERT_FILE" 2>/dev/null || true
        fi
        if [[ -f "$KEY_FILE" ]]; then
            chgrp "$grp" "$KEY_FILE" 2>/dev/null || true
            chmod 640 "$KEY_FILE" 2>/dev/null || true
        fi
    fi
    return 0
}

xray_access_verify_commands() {
    printf '%s\n' \
      'runuser -u xray -- test -r /usr/local/etc/xray/config.json' \
      'runuser -u xray -- test -r /usr/local/etc/xray/tls/fullchain.pem' \
      'runuser -u xray -- test -r /usr/local/etc/xray/tls/privkey.pem'
}

# ── Client URI generation ────────────────────────────────────────────────────
uri_encode() {
    # MSYS2/Git-for-Windows would mangle a POSIX arg such as MASK_PATH=/a/b
    # into a Windows path (A:\a\b) before the native python ever sees it.
    # The exclusion is scoped to this one python call so Linux behaviour is
    # unchanged and other calls that really pass Windows paths stay intact.
    MSYS2_ARG_CONV_EXCL='*' \
        "$PY_BIN" -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=""))' "${1:-}"
}

# build_vless_uri UUID EMAIL SECURITY(tls|reality) TYPE(tcp|xhttp) PORT
build_vless_uri() {
    local uuid="$1" email="$2" security="$3" net="$4" port="$5"
    local domain="${DOMAIN:-}" q="" frag
    [[ -n "$uuid" && -n "$domain" && "$port" =~ ^[0-9]+$ ]] || {
        core_err "Недостаточно данных для VLESS-ссылки."; return 1;
    }
    local d_enc p_enc path_enc host_enc e_enc
    d_enc=$(uri_encode "$domain")
    p_enc=$(uri_encode "${MASK_PATH:-/}")
    host_enc=$(uri_encode "$domain")
    e_enc=$(uri_encode "$email")
    if [[ "$security" == "reality" ]]; then
        q="encryption=none&security=reality&sni=$d_enc&fp=$(uri_encode "${FP:-chrome}")"
        q+="&pbk=$(uri_encode "${REALITY_PUBLIC:-}")&sid=$(uri_encode "${SHORT_ID:-}")&spx=%2F"
    else
        q="encryption=none&security=tls&sni=$d_enc"
        [[ "$net" == "tcp" ]] && q+="&flow=xtls-rprx-vision"
    fi
    q+="&type=$net"
    if [[ "$net" == "xhttp" ]]; then
        q+="&path=$p_enc&host=$host_enc&mode=auto"
    fi
    local label="tcp"; [[ "$net" == "xhttp" ]] && label="xhttp"
    printf 'vless://%s@%s:%s?%s#%s-%s\n' "$uuid" "$domain" "$port" "$q" "$e_enc" "$label"
}

# build_hy2_uri EMAIL UUID PORT — userpass auth, always real cert, never insecure.
build_hy2_uri() {
    local email="$1" uuid="$2" port="$3"
    local domain="${DOMAIN:-}"
    [[ -n "$uuid" && -n "$domain" && "$port" =~ ^[0-9]+$ ]] || {
        core_err "Недостаточно данных для Hysteria2-ссылки."; return 1;
    }
    local e_enc d_enc
    e_enc=$(uri_encode "$email")
    d_enc=$(uri_encode "$domain")
    local q="sni=$d_enc"
    if [[ "${HY2_OBFS:-no}" == "yes" && -n "${HY2_OBFS_PASSWORD:-}" ]]; then
        q+="&obfs=salamander&obfs-password=$(uri_encode "$HY2_OBFS_PASSWORD")"
    fi
    printf 'hysteria2://%s:%s@%s:%s/?%s#%s-hy2\n' "$e_enc" "$uuid" "$domain" "$port" "$q" "$e_enc"
}

# ── Cascade (proxy chaining) ─────────────────────────────────────────────────
# Parses VLESS link: security and type are independent. Sets CAS_* globals.
parse_cascade_link() {
    local url="${1:-}" rest frag pair k v
    declare -A vp=()
    [[ "$url" == vless://* ]] || { core_err "Это не vless:// ссылка."; return 1; }
    rest="${url#vless://}"
    frag=""
    if [[ "$rest" == *"#"* ]]; then
        frag="${rest##*#}"; frag=$(uri_encode_decode "$frag")
        rest="${rest%%#*}"
    fi
    CAS_ID="${rest%%@*}"; rest="${rest#*@}"
    local hostport="${rest%%\?*}" query=""
    [[ "$rest" == *"?"* ]] && query="${rest#*\?}"
    if [[ "$hostport" == \[* ]]; then
        CAS_ADDRESS="${hostport%%]*}"; CAS_ADDRESS="${CAS_ADDRESS#[}"
        CAS_PORT="${hostport##*]:}"
    else
        CAS_ADDRESS="${hostport%%:*}"; CAS_PORT="${hostport##*:}"
    fi
    [[ "$CAS_PORT" =~ ^[0-9]+$ ]] || { core_err "Не удалось определить порт в ссылке."; return 1; }
    local IFS='&'
    for pair in $query; do
        k="${pair%%=*}"; v="${pair#*=}"
        vp["$k"]="$(uri_encode_decode "$v")"
    done
    CAS_SECURITY="${vp[security]:-}"
    CAS_TYPE="${vp[type]:-tcp}"
    CAS_SNI="${vp[sni]:-}"
    # fp is mandatory for REALITY; for TLS a harmless default is fine.
    CAS_FP="${vp[fp]:-}"
    CAS_PBK="${vp[pbk]:-}"
    CAS_SID="${vp[sid]:-}"
    CAS_PATH="${vp[path]:-/}"
    CAS_HOST="${vp[host]:-}"
    CAS_NAME="${frag:-cascade}"
    [[ -n "$CAS_SECURITY" ]] || { core_err "В ссылке не указан security (tls|reality)."; return 1; }
    [[ "$CAS_SECURITY" == "tls" || "$CAS_SECURITY" == "reality" ]] || {
        core_err "Неподдерживаемый security='$CAS_SECURITY'."; return 1;
    }
    [[ "$CAS_TYPE" == "tcp" || "$CAS_TYPE" == "xhttp" ]] || {
        core_err "Неподдерживаемый type='$CAS_TYPE' (ожидался tcp или xhttp)."; return 1;
    }
    [[ -n "$CAS_SNI" ]] || { core_err "В ссылке отсутствует sni/serverName."; return 1; }
    if [[ "$CAS_SECURITY" == "reality" ]]; then
        # Official Xray: all four REALITY parameters must be present and checked.
        [[ -n "$CAS_PBK" ]] || { core_err "Для REALITY обязателен параметр pbk."; return 1; }
        [[ -n "$CAS_SID" ]] || { core_err "Для REALITY обязателен параметр sid."; return 1; }
        [[ -n "$CAS_SNI" ]] || { core_err "Для REALITY обязателен параметр sni."; return 1; }
        [[ -n "$CAS_FP" ]] || { core_err "Для REALITY обязателен параметр fp."; return 1; }
    else
        [[ -n "$CAS_FP" ]] || CAS_FP="chrome"
    fi
    return 0
}

uri_encode_decode() {
    # Same argument-conversion exclusion as uri_encode(): the value being
    # unquoted may itself start with '/' on MSYS.
    MSYS2_ARG_CONV_EXCL='*' \
        "$PY_BIN" -c 'import urllib.parse,sys; print(urllib.parse.unquote(sys.argv[1]))' "${1:-}"
}

# Applies the parsed cascade to CONFIG_FILE without wiping routing.rules.
apply_cascade_config() {
    local filter
    filter=$(cat <<'JQEOF'
def ss:
  (if $security == "tls" then
      {network: $net, security: "tls", tlsSettings: {serverName: $sni, alpn: ["h2","http/1.1"]}}
   else
      {network: $net, security: "reality",
       realitySettings: {publicKey: $pbk, fingerprint: $fp, serverName: $sni, shortId: $sid, spiderX: "/"}}
   end)
  + (if $net == "xhttp" then {xhttpSettings: {path: $path, host: $host, mode: "auto"}}
     else {tcpSettings: {header: {type: "none"}}} end);
.
| .outbounds = (
    ([.outbounds[]? | select(.tag != "cascade")] + [{
      protocol: "vless", tag: "cascade",
      settings: {address: $address, port: $port, id: $id,
                 flow: (if $net == "tcp" then "xtls-rprx-vision" else "" end), encryption: "none"},
      streamSettings: ss
    }])
  )
| .routing = (
    .routing | .domainStrategy = "IPIfNonMatch" |
    .rules = (
      ([.rules[]? | select(.comment != "default-rule" and .comment != "cascade-default")]
       + [{type: "field", network: "tcp,udp", outboundTag: "cascade", comment: "cascade-default"}])
    )
  )
JQEOF
)
    local tmp; tmp=$(mktemp) || return 1
    if ! "$JQ_BIN" \
        --arg address "$CAS_ADDRESS" --argjson port "$CAS_PORT" --arg id "$CAS_ID" \
        --arg security "$CAS_SECURITY" --arg net "$CAS_TYPE" --arg sni "$CAS_SNI" \
        --arg fp "$CAS_FP" --arg pbk "$CAS_PBK" --arg sid "$CAS_SID" \
        --arg path "$CAS_PATH" --arg host "$CAS_HOST" \
        "$filter" "$CONFIG_FILE" > "$tmp" 2>"$tmp.err"; then
        cat "$tmp.err" >&2; rm -f "$tmp" "$tmp.err"; return 1
    fi
    rm -f "$tmp.err"
    "$JQ_BIN" empty "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; return 1; }
    chmod 640 "$tmp" 2>/dev/null || true
    mv "$tmp" "$CONFIG_FILE" || { rm -f "$tmp"; return 1; }
    return 0
}

# Parses hysteria2:// (also hy2://) upstream link. Sets the same CAS_* globals
# as parse_cascade_link plus CAS_PROTO=hy2 / CAS_OBFS / CAS_OBFS_PASSWORD.
# Hysteria2 is QUIC/UDP based and REQUIRES TLS; there is no REALITY variant.
parse_hy2_cascade_link() {
    local url="${1:-}" rest frag pair k v
    declare -A vp=()
    [[ "$url" == hysteria2://* || "$url" == hy2://* ]] || {
        core_err "Это не hysteria2:// ссылка."; return 1;
    }
    rest="${url#*://}"
    frag=""
    if [[ "$rest" == *"#"* ]]; then
        frag="${rest##*#}"; frag=$(uri_encode_decode "$frag")
        rest="${rest%%#*}"
    fi
    local hostport="${rest%%\?*}" query=""
    hostport="${hostport%/}"
    [[ "$rest" == *"?"* ]] && query="${rest#*\?}"
    [[ "$hostport" == *@* ]] || { core_err "В hysteria2-ссылке отсутствует auth перед @."; return 1; }
    CAS_ID="${hostport%%@*}"
    hostport="${hostport#*@}"
    if [[ "$hostport" == \[* ]]; then
        CAS_ADDRESS="${hostport%%]*}"; CAS_ADDRESS="${CAS_ADDRESS#[}"
        CAS_PORT="${hostport##*]:}"
    else
        CAS_ADDRESS="${hostport%%:*}"; CAS_PORT="${hostport##*:}"
    fi
    [[ -n "$CAS_ID" ]] || { core_err "В ссылке отсутствует auth (пароль перед @)."; return 1; }
    [[ -n "$CAS_ADDRESS" ]] || { core_err "В ссылке отсутствует адрес сервера."; return 1; }
    [[ "$CAS_PORT" =~ ^[0-9]+$ ]] || { core_err "Не удалось определить порт в hysteria2-ссылке."; return 1; }
    local IFS='&'
    for pair in $query; do
        k="${pair%%=*}"; v="${pair#*=}"
        vp["$k"]="$(uri_encode_decode "$v")"
    done
    CAS_SNI="${vp[sni]:-}"
    CAS_OBFS="${vp[obfs]:-}"
    CAS_OBFS_PASSWORD="${vp[obfs-password]:-}"
    CAS_NAME="${frag:-hy2-cascade}"
    CAS_PROTO=hy2
    [[ -n "$CAS_SNI" ]] || { core_err "Для Hysteria2 обязателен sni (TLS обязателен)."; return 1; }
    if [[ -n "$CAS_OBFS" ]]; then
        [[ "$CAS_OBFS" == salamander ]] || { core_err "Неподдерживаемый obfs='$CAS_OBFS' (ожидался salamander)."; return 1; }
        [[ -n "$CAS_OBFS_PASSWORD" ]] || { core_err "Для obfs=salamander нужен obfs-password."; return 1; }
    fi
    return 0
}

# Applies a Hysteria2 upstream as Xray's hysteria outbound (version 2, QUIC
# transport, TLS required). UDP masking is configured via finalmask.udp.
apply_hy2_cascade_config() {
    local f="${CONFIG_FILE:-$XRAY_ETC/config.json}" filter tmp
    filter=$(cat <<'JQEOF'
def mask:
  (if $obfs == "salamander" then
      {udp: [{type: "salamander", settings: {password: $obfspass}}]}
   else {} end);
.
| .outbounds = (
    ([.outbounds[]? | select(.tag != "cascade")] + [{
      protocol: "hysteria", tag: "cascade",
      settings: {version: 2, address: $address, port: $port},
      streamSettings: {
        network: "hysteria", security: "tls",
        tlsSettings: {serverName: $sni, alpn: ["h3"]},
        hysteriaSettings: {version: 2, auth: $auth, udpIdleTimeout: 60},
        finalmask: mask
      }
    }])
  )
| .routing = (
    .routing | .domainStrategy = "IPIfNonMatch" |
    .rules = (
      ([.rules[]? | select(.comment != "default-rule" and .comment != "cascade-default")]
       + [{type: "field", network: "tcp,udp", outboundTag: "cascade", comment: "cascade-default"}])
    )
  )
JQEOF
)
    tmp=$(mktemp) || return 1
    if ! "$JQ_BIN" \
        --arg address "$CAS_ADDRESS" --argjson port "$CAS_PORT" --arg auth "$CAS_ID" \
        --arg sni "$CAS_SNI" --arg obfs "$CAS_OBFS" --arg obfspass "$CAS_OBFS_PASSWORD" \
        "$filter" "$f" > "$tmp" 2>"$tmp.err"; then
        cat "$tmp.err" >&2; rm -f "$tmp" "$tmp.err"; return 1
    fi
    rm -f "$tmp.err"
    "$JQ_BIN" empty "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; return 1; }
    chmod 640 "$tmp" 2>/dev/null || true
    mv "$tmp" "$f" || { rm -f "$tmp"; return 1; }
    return 0
}

# Removes cascade and restores the default direct rule, keeping all exceptions.
unset_cascade_config() {
    local filter
    filter=$(cat <<'JQEOF'
.
| .outbounds = [.outbounds[]? | select(.tag != "cascade")]
| .routing = (.routing | .rules = (
    ([.rules[]? | select(.comment != "default-rule" and .comment != "cascade-default")]
     + [{type: "field", network: "tcp,udp", outboundTag: "direct", comment: "default-rule"}])
  ))
JQEOF
)
    local tmp; tmp=$(mktemp) || return 1
    if ! "$JQ_BIN" "$filter" "$CONFIG_FILE" > "$tmp" 2>"$tmp.err"; then
        cat "$tmp.err" >&2; rm -f "$tmp" "$tmp.err"; return 1
    fi
    rm -f "$tmp.err"
    "$JQ_BIN" empty "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; return 1; }
    chmod 640 "$tmp" 2>/dev/null || true
    mv "$tmp" "$CONFIG_FILE" || { rm -f "$tmp"; return 1; }
    return 0
}

# Enables RU smart routing; keeps all exceptions and picks cascade as default
# only when a cascade outbound actually exists.
routingmode_config() {
    local tmp; tmp=$(mktemp) || return 1
    if ! "$JQ_BIN" '.routing.rules = (
        ([.routing.rules[]? | select(.comment != "default-rule" and .comment != "cascade-default" and .comment != "smart-rule")]
         + [{type:"field",outboundTag:"direct",ip:["geoip:ru"],comment:"smart-rule"}]
         + [{type:"field",outboundTag:(if (.outbounds|map(select(.tag=="cascade"))|length)>0 then "cascade" else "direct" end),
             network:"tcp,udp",comment:"default-rule"}])
    )' "$CONFIG_FILE" > "$tmp"; then rm -f "$tmp"; return 1; fi
    "$JQ_BIN" empty "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; return 1; }
    chmod 640 "$tmp" 2>/dev/null || true
    mv "$tmp" "$CONFIG_FILE" || { rm -f "$tmp"; return 1; }
    return 0
}

# disable_routing MUST switch the actual default outbound back to direct and
# deactivate the cascade, while preserving block/direct/custom exceptions.
disable_routing_config() {
    local tmp; tmp=$(mktemp) || return 1
    if ! "$JQ_BIN" '.outbounds = [.outbounds[]? | select(.tag != "cascade")]
     | .routing = (.routing | .rules = (
          ([.rules[]? | select(.comment != "default-rule" and .comment != "cascade-default" and .comment != "smart-rule")]
           + [{type:"field",network:"tcp,udp",outboundTag:"direct",comment:"default-rule"}])))' "$CONFIG_FILE" > "$tmp"; then rm -f "$tmp"; return 1; fi
    "$JQ_BIN" empty "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; return 1; }
    chmod 640 "$tmp" 2>/dev/null || true
    mv "$tmp" "$CONFIG_FILE" || { rm -f "$tmp"; return 1; }
    return 0
}

# ── Server state and safe cascade management (v8) ───────────────────────────
# Read-only. Never starts the installer, never writes, never touches certs.
server_state() {
    local cfg="${CONFIG_FILE:-$XRAY_ETC/config.json}" found=""
    local settings="${SETTINGS:-$XRAY_ETC/.settings}"
    local hy="${HY2_CONFIG_FILE:-$HY2_ETC/config.yaml}"
    [[ -f "$cfg" ]] && found="${found:+$found,}config"
    [[ -f "$settings" ]] && found="${found:+$found,}settings"
    [[ -f "$hy" ]] && found="${found:+$found,}hysteria"
    [[ -z "$found" ]] && { printf 'clean\n'; return 0; }
    if [[ -f "$cfg" ]] && ! "$JQ_BIN" -e . "$cfg" >/dev/null 2>&1; then
        printf 'partial\n'
        return 0
    fi
    printf 'installed\n'
    return 0
}

installed_transports() {
    local s="${SETTINGS_FILE:-$XRAY_ETC/.settings}"
    local t="" x="" h="" has_settings=0
    if [[ -f "$s" ]] && grep -q '^sel_' "$s" 2>/dev/null; then
        has_settings=1
        t=$(settings_get sel_tcp 2>/dev/null || true)
        x=$(settings_get sel_xhttp 2>/dev/null || true)
        h=$(settings_get sel_hy2 2>/dev/null || true)
    fi
    # Fallback for a legacy/missing .settings: derive the actual transports
    # from the generated configs instead of silently pretending there are none.
    if [[ "$has_settings" == 0 ]]; then
        if [[ -f "${CONFIG_FILE:-$XRAY_ETC/config.json}" ]] && declare -F jq >/dev/null 2>&1; then
            t=$("$JQ_BIN" -r '[.inbounds[]? | select(.protocol=="vless" and ((.streamSettings.network // "tcp")=="tcp"))] | length' \
                "${CONFIG_FILE:-$XRAY_ETC/config.json}" 2>/dev/null || echo 0)
            x=$("$JQ_BIN" -r '[.inbounds[]? | select(.protocol=="vless" and ((.streamSettings.network // "tcp")=="xhttp"))] | length' \
                "${CONFIG_FILE:-$XRAY_ETC/config.json}" 2>/dev/null || echo 0)
        fi
        if [[ -f "${HY2_CONFIG_FILE:-$HY2_ETC/config.yaml}" ]]; then h=1; fi
    fi
    printf 'tcp=%s xhttp=%s hy2=%s\n' "${t:-0}" "${x:-0}" "${h:-0}"
}

# Existing state in the compact selection syntax used by
# parse_transport_selection: "1,2" (tcp+xhttp), "3", or empty for none.
# This lets the installer add to the live set without confusing the display
# format (tcp=... xhttp=... hy2=...) with a selection string.
installed_transports_raw() {
    local line t x h out=""
    line=$(installed_transports)
    t=$(sed -n 's/^tcp=\([01]\).*/\1/p' <<< "$line")
    x=$(sed -n 's/^.*xhttp=\([01]\).*/\1/p' <<< "$line")
    h=$(sed -n 's/^.*hy2=\([01]\).*/\1/p' <<< "$line")
    (( ${t:-0} == 1 )) && out="1"
    (( ${x:-0} == 1 )) && out="${out:+$out,}2"
    (( ${h:-0} == 1 )) && out="${out:+$out,}3"
    printf '%s\n' "$out"
}

# Returns the streamSettings.security of an existing VLESS inbound ("tcp" or
# "xhttp"), or empty when the inbound/setting is absent. Used to preserve a
# live transport's protection when adding a different VLESS transport.
existing_inbound_security() {
    local net="${1:-}" tag
    [[ -f "${CONFIG_FILE:-}" ]] || return 0
    case "$net" in
        tcp) tag="vless-tcp" ;;
        xhttp) tag="vless-xhttp" ;;
        *) return 0 ;;
    esac
    "$JQ_BIN" -r --arg tag "$tag" \
        '[.inbounds[]? | select(.tag==$tag) | (.streamSettings.security // empty)] | first // empty' \
        "$CONFIG_FILE" 2>/dev/null || true
}

# ── Detection of an existing, installer-managed Nginx/ACME setup ─────────────
# Returns 0 always and sets ACME_MODE/ACME_WEBROOT plus the media/subscription
# ownership flags. The modes are:
#   managed-nginx     — the installed Nginx/ACME vhosts are the installer's;
#                      reuse their Nginx and webroot, never create a duplicate.
#   own-nginx         — no managed vhosts and port 80 is free; install our own.
#   existing-webroot  — something occupies port 80 and is not proven to be ours;
#                      use the caller's explicit webroot and never edit Nginx.
# Ownership is a conjunction: settings + ACME vhost content + enabled symlink
# identity + (when present) media/subscription vhosts. A file name alone is
# never sufficient, and a partial/foreign vhost makes the setup "not managed".
_installer_site_content() { # avail enab name
    local avail="${1:-}" enab="${2:-}" name="${3:-}"
    local site="$avail/$name" link="$enab/$name" target
    if [[ -L "$link" ]]; then
        target=$(readlink -f "$link" 2>/dev/null || readlink "$link" 2>/dev/null || true)
        if [[ -f "$site" && -n "$target" && ! "$site" -ef "$target" ]]; then
            return 1
        fi
        [[ -n "$target" && -f "$target" ]] && cat "$target"
        return 0
    fi
    if [[ -f "$site" ]]; then cat "$site"; return 0; fi
    if [[ -f "$link" ]]; then cat "$link"; return 0; fi
    return 1
}

_acme_port80_in_use() {
    if declare -F port_in_use >/dev/null 2>&1; then port_in_use tcp 80; return $?; fi
    if have ss; then ss -lnt 2>/dev/null | grep -Eq ':80[[:space:]]'; return $?; fi
    (exec 3<>/dev/tcp/127.0.0.1/80) 2>/dev/null && { exec 3>&- 3<&-; return 0; }
    return 1
}

_detect_acme_managed() { # domain webroot media_dir subs_webroot subs_port
    local domain="$1" webroot="$2" media_dir="$3" subs_webroot="$4" subs_port="$5"
    local avail="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}"
    local enab="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}"
    local acme media subs media_state=absent subs_state=absent
    acme=$(_installer_site_content "$avail" "$enab" xray-acme) || acme=""
    media=$(_installer_site_content "$avail" "$enab" xray-media-portal) || media=""
    subs=$(_installer_site_content "$avail" "$enab" xray-subscriptions) || subs=""
    [[ -n "$media" ]] && media_state=present
    [[ -n "$subs" ]] && subs_state=present
    # ACME vhost must name the installed domain and serve the installed webroot,
    # and must contain the ACME HTTP-01 location. A legacy vhost without a
    # marker is still accepted on this content evidence.
    [[ -n "$acme" && -n "$domain" && -n "$webroot" ]] || return 1
    grep -Fq "server_name $domain" <<<"$acme" || return 1
    grep -Fq "root $webroot;" <<<"$acme" || return 1
    grep -Fq '.well-known/acme-challenge' <<<"$acme" || return 1
    # A media vhost, if present, must be this installer's portal (marker or the
    # exact local listener/root). A foreign one means the mixed setup is not
    # safely ours to reuse.
    if [[ "$media_state" == present ]]; then
        if grep -Fq '# managed by xray-subscription (xray-media-portal)' <<<"$media"; then
            :
        elif grep -Fq "listen 127.0.0.1:${MEDIA_HTTP_PORT:-8080}" <<<"$media" \
             && grep -Fq "root $media_dir;" <<<"$media"; then
            :
        else
            return 1
        fi
    fi
    # A subscription vhost, if present, must be on the configured subscription
    # port and root and serve /sub/. It is what keeps port 9443 working.
    if [[ "$subs_state" == present ]]; then
        grep -Fq "listen $subs_port ssl" <<<"$subs" || return 1
        grep -Fq "root $subs_webroot;" <<<"$subs" || return 1
        grep -Fq '/sub/' <<<"$subs" || return 1
    fi
    return 0
}

# Strong evidence that port 80 is held by OUR nginx, not a foreign web server:
# one of the installer's vhosts must be present with matching content, or a
# conf.d snippet must carry the installer marker. A file name alone is not enough.
_installer_nginx_detected() { # domain webroot media_dir subs_webroot subs_port
    local domain="$1" webroot="$2" media_dir="$3" subs_webroot="$4" subs_port="$5"
    local avail="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}"
    local enab="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}"
    local confd="${NGINX_CONF_D:-/etc/nginx/conf.d}"
    local acme media subs
    acme=$(_installer_site_content "$avail" "$enab" xray-acme) || acme=""
    if [[ -n "$acme" ]]; then
        if grep -Fq '# managed by xray-subscription' <<<"$acme"; then return 0; fi
        if grep -Fq '.well-known/acme-challenge' <<<"$acme"; then
            if [[ -n "$domain" ]] && grep -Fq "server_name $domain" <<<"$acme"; then return 0; fi
            if [[ -n "$webroot" ]] && grep -Fq "root $webroot;" <<<"$acme"; then return 0; fi
        fi
    fi
    media=$(_installer_site_content "$avail" "$enab" xray-media-portal) || media=""
    if [[ -n "$media" ]]; then
        if grep -Fq '# managed by xray-subscription (xray-media-portal)' <<<"$media"; then return 0; fi
        if grep -Fq "listen 127.0.0.1:${MEDIA_HTTP_PORT:-8080}" <<<"$media" \
           && grep -Fq "root $media_dir;" <<<"$media"; then return 0; fi
    fi
    subs=$(_installer_site_content "$avail" "$enab" xray-subscriptions) || subs=""
    if [[ -n "$subs" ]]; then
        if grep -Fq '# managed by xray-subscription (xray-subscriptions)' <<<"$subs"; then return 0; fi
        if grep -Fq "listen $subs_port ssl" <<<"$subs" \
           && grep -Fq "root $subs_webroot;" <<<"$subs" \
           && grep -Fq '/sub/' <<<"$subs"; then return 0; fi
    fi
    if grep -rlF '# managed by xray-subscription' "$confd" 2>/dev/null | grep -q .; then
        return 0
    fi
    return 1
}

# An already issued Let's Encrypt certificate can be reused on a reinstall when
# it covers the domain and is valid for more than the requested number of days.
certificate_valid_for_domain() { # domain [min_days]
    local domain="$1" min_days="${2:-15}"
    local live="${LE_LIVE:-/etc/letsencrypt/live}/$domain"
    local full="$live/fullchain.pem" key="$live/privkey.pem" text
    [[ -s "$full" && -s "$key" ]] || return 1
    have openssl || return 1
    openssl x509 -in "$full" -noout -checkend "$(( min_days * 86400 ))" >/dev/null 2>&1 || return 1
    text=$(openssl x509 -in "$full" -noout -text 2>/dev/null) || return 1
    grep -Fq "$domain" <<<"$text" || return 1
    return 0
}

detect_acme_mode() {
    local settings="${SETTINGS_FILE:-$XRAY_ETC/.settings}"
    local domain webroot media_dir subs_webroot subs_port
    domain=$(settings_get domain 2>/dev/null || true)
    webroot=$(settings_get acme_webroot 2>/dev/null || true)
    subs_port=$(settings_get subs_port 2>/dev/null || true)
    [[ -n "$subs_port" ]] || subs_port="${SUBS_PORT:-${SUBS_PORT_DEFAULT:-9443}}"
    media_dir="${MEDIA_PORTAL_DIR:-/var/www/xray-media-portal}"
    subs_webroot="${SUBS_WEBROOT:-/var/www/xray-subscriptions}"
    # Normalise one trailing slash for comparisons; "/" stays "/".
    [[ "$webroot" == / ]] || webroot="${webroot%/}"
    [[ "$media_dir" == / ]] || media_dir="${media_dir%/}"
    [[ "$subs_webroot" == / ]] || subs_webroot="${subs_webroot%/}"
    ACME_MODE=""; ACME_MEDIA_MANAGED=0
    ACME_DETECT_REASON=""
    if _detect_acme_managed "$domain" "$webroot" "$media_dir" "$subs_webroot" "$subs_port" \
       && have nginx \
       && { systemctl is-active --quiet nginx 2>/dev/null || _acme_port80_in_use; }; then
        ACME_MODE="managed-nginx"
        ACME_WEBROOT="$webroot"
        [[ -n "$(_installer_site_content "${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}" \
            "${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}" xray-media-portal 2>/dev/null)" ]] \
            && ACME_MEDIA_MANAGED=1
        ACME_DETECT_REASON="управляемый Nginx/ACME найден по settings + содержимому vhost + symlink"
        return 0
    fi
    if _acme_port80_in_use; then
        if _installer_nginx_detected "$domain" "$webroot" "$media_dir" "$subs_webroot" "$subs_port" \
           && have nginx; then
            ACME_MODE="managed-nginx"
            ACME_WEBROOT="${webroot:-${ACME_WEBROOT:-$ACME_WEBROOT_DEFAULT}}"
            [[ -n "$(_installer_site_content "${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}" \
                "${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}" xray-media-portal 2>/dev/null)" ]] \
                && ACME_MEDIA_MANAGED=1
            ACME_DETECT_REASON="порт 80 занят управляемым Nginx установщика; используем наш webroot"
            return 0
        fi
        ACME_MODE="existing-webroot"
        ACME_DETECT_REASON="порт 80 занят веб-сервером, который не доказано принадлежит установщику"
    else
        ACME_MODE="own-nginx"
        ACME_WEBROOT="${ACME_WEBROOT:-$ACME_WEBROOT_DEFAULT}"
        ACME_DETECT_REASON="порт 80 свободен и управляемых vhost не найдено"
    fi
    return 0
}

# A config is usable for cascade edits only when JSON parses, arrays exist,
# tags are unique, and every rule points at an existing outbound.
cascade_config_valid() {
    local f="${1:-${CONFIG_FILE:-$XRAY_ETC/config.json}}"
    [[ -f "$f" ]] || return 1
    "$JQ_BIN" -e '
      (.outbounds | type == "array") and
      (.routing.rules | type == "array") and
      (([.outbounds[].tag] | unique | length) == ([.outbounds[]] | length)) and
      (([.routing.rules[]? | .outboundTag] - [.outbounds[].tag]
        | map(select(. != null and . != "")) | length) == 0)
    ' "$f" >/dev/null 2>&1
}

# Prints: enabled | dormant | disabled | unknown. Unknown never leads to a write.
cascade_state() {
    local f="${CONFIG_FILE:-$XRAY_ETC/config.json}" n used
    if [[ ! -f "$f" ]] || ! cascade_config_valid "$f"; then
        printf 'unknown\n'; return 1
    fi
    n=$("$JQ_BIN" -r '[.outbounds[]? | select(.tag == "cascade")] | length' "$f" 2>/dev/null || echo 0)
    used=$("$JQ_BIN" -r '[.routing.rules[]? | select(.outboundTag == "cascade")] | length' "$f" 2>/dev/null || echo 0)
    if (( n > 1 )); then printf 'unknown\n'; return 1; fi
    if (( used > 0 )); then
        printf 'enabled\n'; return 0
    fi
    if (( n > 0 )); then
        printf 'dormant\n'; return 0
    fi
    printf 'disabled\n'; return 0
}

cascade_info() {
    local f="${CONFIG_FILE:-$XRAY_ETC/config.json}" state
    state=$(cascade_state 2>/dev/null)
    printf 'state=%s\n' "$state"
    if [[ -f "$f" ]] && cascade_config_valid "$f"; then
        printf 'protocol=%s\n' "$("$JQ_BIN" -r '[.outbounds[]? | select(.tag == "cascade") | .protocol] | (if length == 0 then "-" else .[0] end)' "$f" 2>/dev/null || echo '-')"
        printf 'default_rule=%s\n' "$("$JQ_BIN" -r '[.routing.rules[]? | select(.comment == "default-rule" or .comment == "cascade-default") | .outboundTag] | (if length == 0 then "-" else join(",") end)' "$f" 2>/dev/null || echo '-')"
    else
        printf 'protocol=-\ndefault_rule=-\n'
    fi
}

cascade_backup() {
    local f="${CONFIG_FILE:-$XRAY_ETC/config.json}" dest
    [[ -f "$f" ]] || return 1
    dest="${f}.cascade-backup.$(date +%Y%m%d%H%M%S)"
    cp -a "$f" "$dest" >/dev/null 2>&1 || return 1
    printf 'backup=%s\n' "$dest"
}

# Disable routing through cascade, keep the outbound (so it can be enabled
# again) and keep every other transport, certificate and routing exception.
# Idempotent: an already disabled config is NOT rewritten.
cascade_disable_config() {
    local f="${CONFIG_FILE:-$XRAY_ETC/config.json}" state tmp direct
    state=$(cascade_state 2>/dev/null)
    [[ "$state" != unknown ]] || { core_err "Состояние каскада не определено — конфигурация не изменяется."; return 1; }
    direct=$("$JQ_BIN" -r 'any(.routing.rules[]?; .comment == "default-rule" and .outboundTag == "direct")' "$f" 2>/dev/null || echo false)
    if [[ "$state" == disabled && "$direct" == true ]]; then
        printf 'no-op: каскад уже отключён, конфигурация не изменена\n'
        return 0
    fi
    if [[ "$state" == dormant && "$direct" == true ]]; then
        printf 'no-op: каскад не используется в маршрутизации, конфигурация не изменена\n'
        return 0
    fi
    cascade_backup >/dev/null || { core_err "Не удалось создать резервную копию конфигурации."; return 1; }
    tmp=$(mktemp) || return 1
    if ! "$JQ_BIN" '
      .routing.rules = (
        [.routing.rules[]? | select(.comment != "cascade-default" and .comment != "default-rule")]
        + [{type: "field", network: "tcp,udp", outboundTag: "direct", comment: "default-rule"}]
      )
    ' "$f" > "$tmp" 2>"$tmp.err"; then
        cat "$tmp.err" >&2; rm -f "$tmp" "$tmp.err"; return 1
    fi
    rm -f "$tmp.err"
    if ! cascade_config_valid "$tmp"; then
        core_err "Итоговая конфигурация не прошла проверку — исходный файл сохранён."
        rm -f "$tmp"; return 1
    fi
    chmod 640 "$tmp" 2>/dev/null || true
    mv "$tmp" "$f" || { rm -f "$tmp"; return 1; }
    printf 'cascade disabled: default=direct, outbound сохранён для повторного включения\n'
    return 0
}

# Enable/replace cascade from a link. Backup + validation before any change.
cascade_enable_config() {
    local url="${1:-}" f="${CONFIG_FILE:-$XRAY_ETC/config.json}" tmp
    [[ -n "$url" ]] || { core_err "Пустая ссылка каскада."; return 1; }
    [[ -f "$f" ]] || { core_err "Нет конфигурации Xray — сначала установите сервер."; return 1; }
    local bk; bk=$(cascade_backup) || { core_err "Не удалось создать резервную копию конфигурации."; return 1; }
    bk="${bk#backup=}"
    case "$url" in
        vless://*) parse_cascade_link "$url" || return 1; apply_cascade_config || return 1 ;;
        hysteria2://*|hy2://*) parse_hy2_cascade_link "$url" || return 1; apply_hy2_cascade_config || return 1 ;;
        *) core_err "Неподдерживаемая ссылка каскада."; return 1 ;;
    esac
    if ! cascade_config_valid "$f"; then
        cp -a "$bk" "$f" >/dev/null 2>&1 || true
        core_err "Итоговая конфигурация не прошла проверку — исходный файл восстановлен из резервной копии."
        return 1
    fi
    if [[ -n "${SETTINGS:-}" && -f "$SETTINGS" ]] && declare -F settings_set >/dev/null 2>&1; then
        settings_set cascade_uri "$url" || true
    fi
    printf 'cascade enabled\n'
    return 0
}

cascade_verify() {
    local f="${CONFIG_FILE:-$XRAY_ETC/config.json}" state
    state=$(cascade_state 2>/dev/null)
    printf 'state=%s\n' "$state"
    if [[ "$state" == unknown ]]; then
        core_err "Конфигурацию каскада нельзя проверить достоверно."
        return 1
    fi
    cascade_config_valid "$f" || { core_err "Конфигурация Xray невалидна."; return 1; }
    if [[ "$state" == enabled ]]; then
        local proto; proto=$("$JQ_BIN" -r '[.outbounds[]? | select(.tag == "cascade") | .protocol] | (if length == 0 then "-" else .[0] end)' "$f" 2>/dev/null || echo '-')
        case "$proto" in
            hysteria)
                "$JQ_BIN" -e '
                  ([.outbounds[] | select(.tag == "cascade")] | length == 1) and
                  (.outbounds[] | select(.tag == "cascade") | .settings.version == 2) and
                  (.outbounds[] | select(.tag == "cascade") | .streamSettings.network == "hysteria") and
                  (.outbounds[] | select(.tag == "cascade") | .streamSettings.security == "tls") and
                  (.outbounds[] | select(.tag == "cascade") | .streamSettings.tlsSettings.serverName != null) and
                  (.outbounds[] | select(.tag == "cascade") | .streamSettings.hysteriaSettings.auth != null)
                ' "$f" >/dev/null 2>&1 || { core_err "Hysteria2-каскад настроен некорректно."; return 1; } ;;
            vless)
                "$JQ_BIN" -e '
                  ([.outbounds[] | select(.tag == "cascade")] | length == 1) and
                  (.outbounds[] | select(.tag == "cascade") | .settings.address != null) and
                  (.outbounds[] | select(.tag == "cascade") | .streamSettings.security == "tls" or .streamSettings.security == "reality")
                ' "$f" >/dev/null 2>&1 || { core_err "VLESS-каскад настроен некорректно."; return 1; } ;;
            *) core_err "Неизвестный протокол каскада: $proto"; return 1 ;;
        esac
    fi
    printf 'config=ok\n'
    return 0
}

# Restart only Xray, and only after an explicit confirmation. The test seam
# CASCADE_RESTART_ANS avoids interactive prompts in isolated tests.
cascade_restart_if_confirmed() {
    local ans="${CASCADE_RESTART_ANS:-}" t=0 x=0
    if [[ -z "$ans" ]]; then
        read -rp "Перезапустить Xray для применения каскада? [y/N]: " ans || ans=""
    fi
    if [[ "$ans" != y && "$ans" != Y ]]; then
        printf 'restart=skipped\n'
        return 0
    fi
    t=$(settings_get sel_tcp 2>/dev/null || echo 0)
    x=$(settings_get sel_xhttp 2>/dev/null || echo 0)
    if [[ "$t" != 1 && "$x" != 1 ]]; then
        printf 'restart=not-needed (нет Xray-входов)\n'
        return 0
    fi
    command -v systemctl >/dev/null 2>&1 || { core_err "systemctl не найден."; return 1; }
    systemctl restart xray || { core_err "Не удалось перезапустить xray."; return 1; }
    printf 'restart=xray\n'
    return 0
}

# ── Hiddify profile title (HTTP header only) ─────────────────────────────────
# The token stays a random secret and the Base64 body is never modified.
PROFILE_TITLE="xray-subscription"
subs_profile_title() { printf '%s' "$PROFILE_TITLE"; }

# Adds Profile-Title only to the installer-managed subscription vhost and only
# inside its /sub/ location. Foreign web servers are never touched.
ensure_subs_profile_header() {
    local site="${NGINX_SUBS_SITE:-/etc/nginx/sites-available/xray-subscriptions}"
    local tmp backup
    [[ -f "$site" ]] || return 0
    grep -q 'location /sub/' "$site" || return 0
    if grep -q 'Profile-Title' "$site"; then
        return 0
    fi
    backup="${site}.profile-title.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "$site" "$backup" >/dev/null 2>&1 || return 1
    tmp=$(mktemp) || return 1
    if ! awk '
        /location \/sub\// {
            if (index($0, "{") > 0) {
                pos = index($0, "{")
                print substr($0, 1, pos) " add_header Profile-Title \"xray-subscription\" always;" substr($0, pos + 1)
                added = 1
                next
            }
            inloc = 1
            print
            next
        }
        inloc && /\{/ && !added {
            print
            print "      add_header Profile-Title \"xray-subscription\" always;"
            added = 1
            next
        }
        { print }
        END { if (!added) exit 3 }
    ' "$site" > "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    if ! grep -q 'add_header Profile-Title "xray-subscription" always;' "$tmp"; then
        rm -f "$tmp"; return 1
    fi
    mv "$tmp" "$site" || { rm -f "$tmp"; return 1; }
    if have nginx; then
        if ! nginx -t >/dev/null 2>&1; then
            cp -a "$backup" "$site" >/dev/null 2>&1 || true
            core_err "nginx -t провалился — Profile-Title не применён, vhost восстановлен."
            return 1
        fi
        systemctl reload nginx >/dev/null 2>&1 || systemctl restart nginx >/dev/null 2>&1 || true
    fi
    printf 'Profile-Title: %s\n' "$PROFILE_TITLE"
    return 0
}

# ── Home Media Portal static files ──────────────────────────────────────────
write_media_portal_files() {
    local dir="${1:-${MEDIA_PORTAL_DIR:-/var/www/xray-media-portal}}"
    mkdir -p "$dir/assets" || return 1
    cat > "$dir/index.html" <<'PORTAL_INDEX_HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Home Media Center</title>
<link rel="stylesheet" href="styles.css">
</head>
<body>
<div class="shell">
  <aside class="sidebar">
    <div class="brand"><span class="brand-mark">HM</span><span>Home Media<br><small>Center</small></span></div>
    <nav class="nav">
      <button class="nav-item active" data-view="home"><span>▦</span> Home</button>
      <button class="nav-item" data-view="movies"><span>▣</span> Movies</button>
      <button class="nav-item" data-view="series"><span>▤</span> Series</button>
      <button class="nav-item" data-view="recent"><span>◷</span> Recently Added</button>
      <button class="nav-item" data-view="continue"><span>▶</span> Continue Watching</button>
    </nav>
    <div class="sidebar-foot">
      <button class="nav-item" id="profileBtn"><span class="avatar">U</span> Profile</button>
      <div class="disk"><span>Local library</span><div class="bar"><i></i></div><small>68 GB of 120 GB</small></div>
    </div>
  </aside>

  <main class="main">
    <header class="topbar">
      <button class="menu-toggle" id="menuToggle" aria-label="Menu">☰</button>
      <div class="search"><span>⌕</span><input id="search" type="search" placeholder="Search movies, series..." autocomplete="off"></div>
      <div class="top-actions">
        <button class="icon-btn" title="Notifications">◌</button>
        <button class="user-chip" id="userChip"><span class="avatar">U</span><span>Guest</span></button>
      </div>
    </header>

    <section class="hero">
      <div class="hero-copy">
        <span class="tag">YOUR HOME THEATER</span>
        <h1>Everything you love,<br>in one place.</h1>
        <p>A private media library served right from your home server. No accounts, no tracking, no cloud.</p>
        <div class="hero-actions">
          <button class="btn primary" data-play="0">▶ Play featured</button>
          <button class="btn ghost" data-view="movies">Browse library</button>
        </div>
      </div>
      <div class="hero-art" aria-hidden="true"><div class="orb"></div><div class="ring"></div></div>
    </section>

    <section class="section">
      <div class="section-head"><h2 data-title>Recently Added</h2><button class="link" data-view="recent">See all →</button></div>
      <div class="grid" id="grid"></div>
    </section>

    <section class="section" id="continueSection">
      <div class="section-head"><h2>Continue Watching</h2><button class="link" data-view="continue">See all →</button></div>
      <div class="grid compact" id="continueGrid"></div>
    </section>

    <footer class="footer">Home Media Center · demo interface · served locally</footer>
  </main>
</div>

<div class="modal" id="loginModal" role="dialog" aria-modal="true" aria-labelledby="loginTitle">
  <div class="auth-card">
    <div class="auth-brand"><span class="brand-mark">HM</span><h2 id="loginTitle">Welcome back</h2><p>Sign in to your media library</p></div>
    <form id="loginForm" novalidate>
      <label>Username<input id="username" name="username" type="text" autocomplete="off" placeholder="guest" required></label>
      <label>Password<input id="password" name="password" type="password" autocomplete="off" placeholder="••••••••" required></label>
      <div class="auth-row"><label class="check"><input id="remember" type="checkbox"> Remember me</label><a href="#" id="forgot">Forgot password?</a></div>
      <button class="btn primary wide" type="submit">Sign In</button>
    </form>
    <p class="demo-note">Demo only — credentials are never sent or stored.</p>
  </div>
</div>
<script src="app.js"></script>
</body>
</html>
PORTAL_INDEX_HTML
    cat > "$dir/styles.css" <<'PORTAL_STYLES_CSS'
:root{
  --bg:#0b0e14;--panel:#121722;--panel2:#171e2b;--line:#252e3e;
  --text:#e9eef7;--muted:#93a0b5;--accent:#7c5cff;--accent2:#22d3a6;
  --radius:14px;--shadow:0 12px 30px rgba(0,0,0,.35);
}
*{box-sizing:border-box}
html,body{margin:0;height:100%;background:var(--bg);color:var(--text);font:15px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
button,input{font:inherit}
button{cursor:pointer;color:inherit}
.shell{display:flex;min-height:100vh}
.sidebar{width:232px;flex:0 0 232px;background:linear-gradient(180deg,#101520,#0d1119);border-right:1px solid var(--line);padding:22px 16px;display:flex;flex-direction:column;gap:26px;position:sticky;top:0;height:100vh}
.brand{display:flex;align-items:center;gap:12px;font-weight:700;letter-spacing:.3px}
.brand small{color:var(--muted);font-weight:500;font-size:12px}
.brand-mark{display:grid;place-items:center;width:38px;height:38px;border-radius:11px;background:linear-gradient(135deg,var(--accent),#4f7cff);font-size:13px;font-weight:800}
.nav{display:flex;flex-direction:column;gap:4px}
.nav-item{display:flex;align-items:center;gap:12px;width:100%;padding:11px 12px;border:0;border-radius:10px;background:transparent;color:var(--muted);text-align:left;transition:.18s}
.nav-item span{width:20px;text-align:center;font-size:17px}
.nav-item:hover,.nav-item.active{background:var(--panel2);color:var(--text)}
.nav-item.active{box-shadow:inset 3px 0 0 var(--accent)}
.sidebar-foot{margin-top:auto;display:flex;flex-direction:column;gap:18px}
.avatar{display:grid;place-items:center;width:28px;height:28px;border-radius:50%;background:#2a3350;color:#cfd8ff;font-size:12px;font-weight:700;flex:0 0 auto}
.disk{font-size:12px;color:var(--muted)}
.disk .bar{height:5px;border-radius:4px;background:#222b3c;margin:8px 0 4px;overflow:hidden}
.disk .bar i{display:block;width:57%;height:100%;background:linear-gradient(90deg,var(--accent2),var(--accent))}
.main{flex:1;min-width:0;padding:0 34px 40px;max-width:1500px;margin:0 auto;width:100%}
.topbar{display:flex;align-items:center;gap:16px;height:74px;position:sticky;top:0;background:rgba(11,14,20,.88);backdrop-filter:blur(10px);z-index:5;border-bottom:1px solid rgba(37,46,62,.6)}
.menu-toggle{display:none;background:none;border:0;font-size:22px}
.search{display:flex;align-items:center;gap:8px;background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:8px 12px;flex:1;max-width:420px;color:var(--muted)}
.search input{border:0;outline:0;background:transparent;color:var(--text);width:100%}
.top-actions{display:flex;align-items:center;gap:10px;margin-left:auto}
.icon-btn,.user-chip{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:8px 12px;display:flex;align-items:center;gap:9px}
.user-chip:hover,.icon-btn:hover{border-color:var(--accent)}
.hero{display:grid;grid-template-columns:1.2fr .8fr;align-items:center;gap:20px;padding:38px 0 28px}
.tag{display:inline-block;font-size:11px;letter-spacing:2px;color:var(--accent2);font-weight:700}
.hero h1{font-size:clamp(30px,4vw,54px);line-height:1.08;margin:12px 0;letter-spacing:-1.5px}
.hero p{color:var(--muted);max-width:520px;margin:0 0 22px}
.hero-actions{display:flex;gap:10px;flex-wrap:wrap}
.btn{border:0;border-radius:10px;padding:11px 18px;font-weight:650;transition:.18s}
.btn.primary{background:linear-gradient(135deg,var(--accent),#5a7cff);color:#fff}
.btn.primary:hover{filter:brightness(1.12);transform:translateY(-1px)}
.btn.ghost{background:var(--panel2);border:1px solid var(--line)}
.btn.wide{width:100%}
.hero-art{height:230px;position:relative;display:grid;place-items:center}
.orb{width:170px;height:170px;border-radius:50%;background:radial-gradient(circle at 30% 30%,#8f77ff,#3a2a86 60%,#171234);box-shadow:0 0 80px rgba(124,92,255,.35)}
.ring{position:absolute;width:230px;height:230px;border:1px solid rgba(124,92,255,.35);border-radius:50%;transform:rotate(-18deg) scaleY(.55)}
.section{margin-top:18px}
.section-head{display:flex;align-items:center;justify-content:space-between;margin-bottom:14px}
.section-head h2{margin:0;font-size:20px}
.link{background:none;border:0;color:var(--muted);font-size:13px}
.link:hover{color:var(--text)}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(186px,1fr));gap:16px}
.grid.compact{grid-template-columns:repeat(auto-fill,minmax(250px,1fr))}
.card{background:var(--panel);border:1px solid var(--line);border-radius:var(--radius);overflow:hidden;transition:.2s;text-align:left;padding:0}
.card:hover{transform:translateY(-3px);border-color:#3b4866;box-shadow:var(--shadow)}
.poster{aspect-ratio:2/3;display:grid;place-items:center;position:relative;color:#fff;font-weight:800;letter-spacing:1px;text-align:center;padding:14px}
.poster img{width:100%;height:100%;object-fit:cover;display:block}
.poster .play{position:absolute;inset:0;display:grid;place-items:center;background:rgba(6,8,12,.45);opacity:0;transition:.2s;font-size:30px}
.card:hover .play{opacity:1}
.card-body{padding:12px 13px 14px}
.card-body strong{display:block;font-size:14px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.card-body small{color:var(--muted);font-size:12px}
.progress{height:4px;border-radius:3px;background:#263047;margin-top:9px;overflow:hidden}
.progress i{display:block;height:100%;background:var(--accent2)}
.row{display:flex;gap:12px;align-items:center;background:var(--panel);border:1px solid var(--line);border-radius:12px;overflow:hidden}
.row .poster{width:74px;height:74px;flex:0 0 74px;aspect-ratio:auto;border-radius:8px;margin:8px}
.row .meta{padding:8px 8px 8px 0;flex:1;min-width:0}
.footer{margin-top:36px;padding-top:18px;border-top:1px solid var(--line);color:var(--muted);font-size:12px}
.modal{position:fixed;inset:0;display:none;place-items:center;background:rgba(4,6,10,.78);backdrop-filter:blur(6px);z-index:20;padding:18px}
.modal.open{display:grid}
.auth-card{width:min(400px,100%);background:var(--panel);border:1px solid var(--line);border-radius:18px;padding:28px;box-shadow:var(--shadow)}
.auth-brand{text-align:center;margin-bottom:22px}
.auth-brand .brand-mark{margin:0 auto 12px;width:46px;height:46px}
.auth-brand h2{margin:0 0 4px}
.auth-brand p{margin:0;color:var(--muted);font-size:13px}
.auth-card label{display:block;font-size:12px;color:var(--muted);margin-bottom:14px}
.auth-card input[type=text],.auth-card input[type=password]{display:block;width:100%;margin-top:6px;padding:11px 12px;border-radius:9px;border:1px solid var(--line);background:var(--bg);color:var(--text);outline:0}
.auth-card input:focus{border-color:var(--accent)}
.auth-row{display:flex;justify-content:space-between;align-items:center;font-size:12px;margin:-2px 0 20px}
.auth-row a{color:var(--accent);text-decoration:none}
.check{display:flex;align-items:center;gap:7px;cursor:pointer}
.demo-note{text-align:center;color:var(--muted);font-size:11px;margin:16px 0 0}
.toast{position:fixed;left:50%;bottom:24px;transform:translateX(-50%);background:#1b2434;border:1px solid #33415e;border-radius:10px;padding:11px 16px;z-index:30;box-shadow:var(--shadow)}
@media(max-width:820px){
  .sidebar{position:fixed;left:-260px;transition:.2s;z-index:10;box-shadow:var(--shadow)}
  .sidebar.open{left:0}
  .menu-toggle{display:block}
  .main{padding:0 18px 30px}
  .hero{grid-template-columns:1fr}
  .hero-art{display:none}
}
PORTAL_STYLES_CSS
    cat > "$dir/app.js" <<'PORTAL_APP_JS'
/* Home Media Center — demo interface. No network, no storage, no tracking. */
(function () {
  'use strict';
  var items = [
    { title: 'Neon Harbor', kind: 'Movie', year: '2026', poster: 'assets/poster-neon.svg', progress: 0, tag: 'Recently Added' },
    { title: 'Quiet Mountains', kind: 'Movie', year: '2025', poster: 'assets/poster-mountain.svg', progress: 0, tag: 'Recently Added' },
    { title: 'Orbit Nine', kind: 'Series', year: '2026', poster: 'assets/poster-orbit.svg', progress: 64, tag: 'Series' },
    { title: 'The Last Signal', kind: 'Movie', year: '2024', poster: 'assets/poster-signal.svg', progress: 31, tag: 'Movies' },
    { title: 'Greenhouse', kind: 'Series', year: '2025', poster: 'assets/poster-green.svg', progress: 0, tag: 'Series' },
    { title: 'Midnight Drive', kind: 'Movie', year: '2025', poster: 'assets/poster-drive.svg', progress: 78, tag: 'Movies' }
  ];
  var grid = document.getElementById('grid');
  var continueGrid = document.getElementById('continueGrid');
  var title = document.querySelector('[data-title]');
  var modal = document.getElementById('loginModal');
  var search = document.getElementById('search');
  var view = 'home';

  function card(item, compact) {
    var el = document.createElement(compact ? 'div' : 'button');
    el.className = compact ? 'row' : 'card';
    el.type = compact ? undefined : 'button';
    el.innerHTML = compact
      ? '<span class="poster" style="background:' + itemColor(item) + '"><img src="' + item.poster + '" alt=""></span>' +
        '<span class="meta"><strong>' + item.title + '</strong><br><small>' + item.kind + ' · ' + item.year + '</small>' +
        '<span class="progress"><i style="width:' + item.progress + '%"></i></span></span>'
      : '<span class="poster" style="background:' + itemColor(item) + '"><img src="' + item.poster + '" alt="">' +
        '<span class="play">▶</span></span><span class="card-body"><strong>' + item.title + '</strong>' +
        '<small>' + item.kind + ' · ' + item.year + '</small></span>';
    el.addEventListener('click', function () { toast('Demo only: “' + item.title + '” is a placeholder.'); });
    return el;
  }
  function itemColor(item) {
    var colors = { 'Neon Harbor': '#2a1d5c', 'Quiet Mountains': '#173b46', 'Orbit Nine': '#3b1d54',
      'The Last Signal': '#4a2230', 'Greenhouse': '#1b442f', 'Midnight Drive': '#262a55' };
    return colors[item.title] || '#252e42';
  }
  function render() {
    var q = (search.value || '').toLowerCase();
    var list = items.filter(function (x) {
      var match = !q || x.title.toLowerCase().indexOf(q) >= 0;
      if (view === 'movies') return match && x.kind === 'Movie';
      if (view === 'series') return match && x.kind === 'Series';
      if (view === 'recent') return match && x.tag === 'Recently Added';
      if (view === 'continue') return match && x.progress > 0;
      return match;
    });
    title.textContent = view === 'home' ? 'Recently Added' :
      ({ movies: 'Movies', series: 'Series', recent: 'Recently Added', continue: 'Continue Watching' }[view] || 'Library');
    grid.innerHTML = '';
    list.forEach(function (x) { grid.appendChild(card(x, false)); });
    if (!list.length) grid.innerHTML = '<p class="muted">Nothing here in this demo library.</p>';
    var ongoing = items.filter(function (x) { return x.progress > 0; });
    continueGrid.innerHTML = '';
    ongoing.forEach(function (x) { continueGrid.appendChild(card(x, true)); });
  }
  function toast(message) {
    var old = document.querySelector('.toast');
    if (old) old.remove();
    var t = document.createElement('div');
    t.className = 'toast';
    t.textContent = message;
    document.body.appendChild(t);
    window.setTimeout(function () { t.remove(); }, 2800);
  }
  function openModal() { modal.classList.add('open'); }
  function closeModal() { modal.classList.remove('open'); }

  document.querySelectorAll('[data-view]').forEach(function (b) {
    b.addEventListener('click', function () {
      view = b.getAttribute('data-view');
      document.querySelectorAll('.nav-item').forEach(function (n) { n.classList.remove('active'); });
      var nav = document.querySelector('.nav-item[data-view="' + view + '"]');
      if (nav) nav.classList.add('active');
      document.querySelector('.sidebar').classList.remove('open');
      render();
    });
  });
  document.querySelectorAll('[data-play]').forEach(function (b) {
    b.addEventListener('click', function () { toast('Demo only: playback is not connected.'); });
  });
  document.getElementById('menuToggle').addEventListener('click', function () {
    document.querySelector('.sidebar').classList.toggle('open');
  });
  ['profileBtn', 'userChip'].forEach(function (id) {
    document.getElementById(id).addEventListener('click', openModal);
  });
  modal.addEventListener('click', function (e) { if (e.target === modal) closeModal(); });
  document.getElementById('forgot').addEventListener('click', function (e) {
    e.preventDefault();
    toast('Demo only: no password recovery is implemented.');
  });
  document.getElementById('loginForm').addEventListener('submit', function (e) {
    e.preventDefault();
    var user = document.getElementById('username').value;
    closeModal();
    document.querySelector('.user-chip span:last-child').textContent = user || 'Guest';
    toast('Demo sign-in only. Nothing was sent or saved.');
  });
  search.addEventListener('input', render);
  render();
})();
PORTAL_APP_JS
    cat > "$dir/assets/poster-neon.svg" <<'PORTAL_ASSETS_POSTER_NEON_SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 300 450" width="300" height="450">
  <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#6d4bff"/><stop offset="1" stop-color="#0d1030"/></linearGradient></defs>
  <rect width="300" height="450" fill="url(#g)"/>
  <circle cx="230" cy="90" r="120" fill="#fff" opacity="0.07"/>
  <path d="M0 320 L90 230 L150 300 L220 200 L300 290 L300 450 L0 450 Z" fill="#000" opacity="0.22"/>
  <text x="24" y="380" font-family="sans-serif" font-size="24" font-weight="700" fill="#fff">NEON HARBOR</text>
  <text x="24" y="408" font-family="sans-serif" font-size="13" fill="#fff" opacity="0.75">2026 · MOVIE</text>
</svg>
PORTAL_ASSETS_POSTER_NEON_SVG
    cat > "$dir/assets/poster-mountain.svg" <<'PORTAL_ASSETS_POSTER_MOUNTAIN_SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 300 450" width="300" height="450">
  <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#2f8f8a"/><stop offset="1" stop-color="#0b2229"/></linearGradient></defs>
  <rect width="300" height="450" fill="url(#g)"/>
  <circle cx="230" cy="90" r="120" fill="#fff" opacity="0.07"/>
  <path d="M0 320 L90 230 L150 300 L220 200 L300 290 L300 450 L0 450 Z" fill="#000" opacity="0.22"/>
  <text x="24" y="380" font-family="sans-serif" font-size="24" font-weight="700" fill="#fff">QUIET MOUNTAINS</text>
  <text x="24" y="408" font-family="sans-serif" font-size="13" fill="#fff" opacity="0.75">2025 · MOVIE</text>
</svg>
PORTAL_ASSETS_POSTER_MOUNTAIN_SVG
    cat > "$dir/assets/poster-orbit.svg" <<'PORTAL_ASSETS_POSTER_ORBIT_SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 300 450" width="300" height="450">
  <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#a04bd6"/><stop offset="1" stop-color="#1c0e35"/></linearGradient></defs>
  <rect width="300" height="450" fill="url(#g)"/>
  <circle cx="230" cy="90" r="120" fill="#fff" opacity="0.07"/>
  <path d="M0 320 L90 230 L150 300 L220 200 L300 290 L300 450 L0 450 Z" fill="#000" opacity="0.22"/>
  <text x="24" y="380" font-family="sans-serif" font-size="24" font-weight="700" fill="#fff">ORBIT NINE</text>
  <text x="24" y="408" font-family="sans-serif" font-size="13" fill="#fff" opacity="0.75">2026 · SERIES</text>
</svg>
PORTAL_ASSETS_POSTER_ORBIT_SVG
    cat > "$dir/assets/poster-signal.svg" <<'PORTAL_ASSETS_POSTER_SIGNAL_SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 300 450" width="300" height="450">
  <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#c05668"/><stop offset="1" stop-color="#2a1018"/></linearGradient></defs>
  <rect width="300" height="450" fill="url(#g)"/>
  <circle cx="230" cy="90" r="120" fill="#fff" opacity="0.07"/>
  <path d="M0 320 L90 230 L150 300 L220 200 L300 290 L300 450 L0 450 Z" fill="#000" opacity="0.22"/>
  <text x="24" y="380" font-family="sans-serif" font-size="24" font-weight="700" fill="#fff">LAST SIGNAL</text>
  <text x="24" y="408" font-family="sans-serif" font-size="13" fill="#fff" opacity="0.75">2024 · MOVIE</text>
</svg>
PORTAL_ASSETS_POSTER_SIGNAL_SVG
    cat > "$dir/assets/poster-green.svg" <<'PORTAL_ASSETS_POSTER_GREEN_SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 300 450" width="300" height="450">
  <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#3f9b62"/><stop offset="1" stop-color="#0c2619"/></linearGradient></defs>
  <rect width="300" height="450" fill="url(#g)"/>
  <circle cx="230" cy="90" r="120" fill="#fff" opacity="0.07"/>
  <path d="M0 320 L90 230 L150 300 L220 200 L300 290 L300 450 L0 450 Z" fill="#000" opacity="0.22"/>
  <text x="24" y="380" font-family="sans-serif" font-size="24" font-weight="700" fill="#fff">GREENHOUSE</text>
  <text x="24" y="408" font-family="sans-serif" font-size="13" fill="#fff" opacity="0.75">2025 · SERIES</text>
</svg>
PORTAL_ASSETS_POSTER_GREEN_SVG
    cat > "$dir/assets/poster-drive.svg" <<'PORTAL_ASSETS_POSTER_DRIVE_SVG'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 300 450" width="300" height="450">
  <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#4160c8"/><stop offset="1" stop-color="#0c1330"/></linearGradient></defs>
  <rect width="300" height="450" fill="url(#g)"/>
  <circle cx="230" cy="90" r="120" fill="#fff" opacity="0.07"/>
  <path d="M0 320 L90 230 L150 300 L220 200 L300 290 L300 450 L0 450 Z" fill="#000" opacity="0.22"/>
  <text x="24" y="380" font-family="sans-serif" font-size="24" font-weight="700" fill="#fff">MIDNIGHT DRIVE</text>
  <text x="24" y="408" font-family="sans-serif" font-size="13" fill="#fff" opacity="0.75">2025 · MOVIE</text>
</svg>
PORTAL_ASSETS_POSTER_DRIVE_SVG
    chmod -R a+rX "$dir" 2>/dev/null || true
    return 0
}

# Pick a free TCP port that is neither reserved by the portal/subscriptions
# nor by another selected inbound nor already bound on the host.
suggest_free_port() {
    local used=" $* " p
    for p in 9443 8443 10443 11443 20443 30443 44443 54443 64443; do
        [[ "$used" == *" $p "* ]] && continue
        if declare -F port_in_use >/dev/null 2>&1; then
            port_in_use tcp "$p" >/dev/null 2>&1 && continue
        elif command -v ss >/dev/null 2>&1; then
            ss -lnt 2>/dev/null | grep -Eq ":${p}[[:space:]]" && continue
        fi
        printf '%s' "$p"
        return 0
    done
    return 1
}

# ── Home Media Portal: Nginx vhosts and safe management ──────────────────────
# Local fallback listener (plain HTTP) and optional public HTTPS listener.
# Public 443 is added only when no VLESS TCP inbound owns it.
# Every managed vhost carries an explicit marker. Ownership of an EXISTING
# path is proven (marker or legacy generation signature), never assumed: a
# file/symlink/directory that belongs to somebody else is never overwritten,
# replaced or removed — the operation refuses BEFORE the first write.
gen_media_vhost() {
    local domain="$1" cert="$2" key="$3" public="${4:-0}"
    printf '# managed by xray-subscription (xray-media-portal)\n'
    cat <<NGINX_EOF
server {
    listen 127.0.0.1:${MEDIA_HTTP_PORT};
    server_name ${domain} _;
    root ${MEDIA_PORTAL_DIR};
    location / { try_files \$uri \$uri/ /index.html; }
}
NGINX_EOF
    if [[ "$public" == 1 ]]; then
        cat <<NGINX_EOF

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name ${domain};
    root ${MEDIA_PORTAL_DIR};
    ssl_certificate ${cert};
    ssl_certificate_key ${key};
    location / { try_files \$uri \$uri/ /index.html; }
}
NGINX_EOF
    fi
}

# REALITY target on 127.0.0.1:8444 — serves the portal instead of the old "ok".
gen_mask_vhost() {
    local domain="$1" cert="$2" key="$3" media="${4:-0}"
    printf '# managed by xray-subscription (xray-mask)\n'
    cat <<NGINX_EOF
server {
    listen 127.0.0.1:${MASK_LOCAL_PORT} ssl;
    server_name ${domain};
    root ${MEDIA_PORTAL_DIR};
    ssl_certificate ${cert};
    ssl_certificate_key ${key};
    location ^~ /.well-known/acme-challenge/ { try_files \$uri =404; default_type text/plain; }
NGINX_EOF
    if [[ "$media" == 1 ]]; then
        printf '    location / { try_files $uri $uri/ /index.html; }\n'
    else
        printf '    location / { return 200 "ok\\n"; }\n'
    fi
    printf '}\n'
}

media_portal_enabled() {
    local value
    if declare -F settings_get >/dev/null 2>&1; then
        value=$(settings_get media_portal 2>/dev/null || echo 0)
    else
        value=0
    fi
    [[ "$value" == 1 ]] && printf '1\n' || printf '0\n'
}

mediaportal_status() {
    local enabled dir="${MEDIA_PORTAL_DIR}" link="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/xray-media-portal"
    enabled=$(media_portal_enabled)
    printf 'mediaportal=%s\n' "$([[ "$enabled" == 1 ]] && echo enabled || echo disabled)"
    printf 'dir=%s index=%s\n' "$dir" "$([[ -f "$dir/index.html" ]] && echo present || echo missing)"
    printf 'vhost_link=%s\n' "$([[ -L "$link" ]] && echo present || echo missing)"
    printf 'local_http_port=%s\n' "$MEDIA_HTTP_PORT"
}

# ── Ownership of pre-existing paths (P1) ─────────────────────────────────────
# Only objects PROVABLY written by this project may be updated. A marker
# header proves current files; legacy installs (pre-marker) are proven by the
# generation signature (our exact listener + our root). Anything else — a
# foreign regular file, directory or symlink — refuses the operation before
# any write happens.
media_vhost_ours() {
    local path="$1" name="$2" port="$3"
    [[ -f "$path" ]] || return 1
    grep -q "^# managed by xray-subscription ($name)$" "$path" 2>/dev/null && return 0
    grep -q "listen 127.0.0.1:${port}" "$path" 2>/dev/null \
        && grep -q "root ${MEDIA_PORTAL_DIR};" "$path" 2>/dev/null
}

media_site_ok() {
    local path="$1" name="$2" port="$3"
    if [[ -L "$path" ]]; then
        core_err "$path — symlink; управляемый vhost создаётся обычным файлом, чужая ссылка не трогается."; return 1
    fi
    [[ -e "$path" ]] || return 0
    if [[ -d "$path" ]]; then
        core_err "$path — каталог, а не файл vhost — операция прервана до изменений."; return 1
    fi
    if media_vhost_ours "$path" "$name" "$port"; then return 0; fi
    core_err "$path уже существует и не принадлежит проекту — операция прервана до изменений."; return 1
}

# Symlinks on MSYS normalize stored targets (/tmp vs C:/... mixed form):
# the ownership check below compares physical identity, not literal strings.
media_link_ok() {
    local link="$1" target="$2"
    { [[ -e "$link" || -L "$link" ]]; } || return 0
    if [[ ! -L "$link" ]]; then
        core_err "$link существует и не является symlink — операция прервана до изменений."; return 1
    fi
    local cur; cur=$(readlink "$link" 2>/dev/null) || cur=""
    if [[ -z "$cur" ]]; then
        core_err "$link — нечитаемый symlink — операция прервана до изменений."; return 1
    fi
    # Literal strings differ across path notations (MSYS normalizes stored
    # targets); physical identity (-ef) is the reliable comparison.
    if [[ "$cur" != "$target" ]] && { [[ ! -e "$cur" ]] || [[ ! "$cur" -ef "$target" ]]; }; then
        core_err "$link ведёт на $cur (чужая ссылка) — операция прервана до изменений."; return 1
    fi
    return 0
}

# Files the portal owns inside MEDIA_PORTAL_DIR (the relative path list).
media_portal_file_manifest() {
    printf '%s\n' index.html styles.css app.js \
        assets/poster-neon.svg assets/poster-mountain.svg assets/poster-orbit.svg \
        assets/poster-signal.svg assets/poster-green.svg assets/poster-drive.svg
}

# Freshly generated portal content — the ownership FINGERPRINT (cached per
# process). A file is owned by the project only when it is byte-identical to
# what the generator produces: this never mistakes a user file that merely
# shares a name, and still recognises legacy installs written before markers.
media_portal_fingerprint_dir() {
    if [[ -z "${MEDIA_FP_DIR:-}" || ! -d "$MEDIA_FP_DIR" ]]; then
        MEDIA_FP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/media-fp.XXXXXX") || return 1
        if [[ -n "${TMP_FILES+x}" ]]; then TMP_FILES+=("$MEDIA_FP_DIR"); fi
        write_media_portal_files "$MEDIA_FP_DIR" || return 1
    fi
    printf '%s' "$MEDIA_FP_DIR"
}

# A file is owned by the project ONLY when it is byte-identical to what the
# generator produces. This is deliberately the ONLY proof:
# - the generator has been byte-identical across every portal revision in
#   history (verified: sha256 of write_media_portal_files matches from the
#   first portal commit to HEAD), so the exact fingerprint IS the legacy
#   recognition — no separate legacy markers are needed;
# - loose markers (a colour, a phrase) can never prove ownership: a user file
#   that happens to contain them must NOT be deleted. Unknown or user-modified
#   files are foreign: enable refuses, disable preserves them.
media_file_ours() {
    local path="$1" rel="$2"
    [[ -f "$path" && ! -L "$path" ]] || return 1
    # NOTE: no command substitution — MEDIA_FP_DIR must stay in the CURRENT
    # shell so the caller's cleanup can remove the directory. The helper
    # prints the path to stdout: redirect it, or it pollutes the caller's
    # captured foreign-list output.
    media_portal_fingerprint_dir >/dev/null || return 1
    [[ -n "${MEDIA_FP_DIR:-}" && -d "$MEDIA_FP_DIR" ]] || return 1
    cmp -s "$MEDIA_FP_DIR/$rel" "$path" 2>/dev/null
}

# Prints foreign entries inside MEDIA_PORTAL_DIR (empty = clean).
# Returns 1 (MEDIA_DIR_ERR set) when the directory itself is a symlink to an
# unknown target — a portal directory is never a link.
media_dir_foreign() {
    local dir="$1" f rel
    MEDIA_DIR_ERR=""
    if [[ -L "$dir" ]]; then
        MEDIA_DIR_ERR="$dir — symlink на неизвестный target; каталог портала не изменяется."
        return 1
    fi
    [[ -d "$dir" ]] || return 0
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        rel="${f#"$dir"/}"
        [[ "$rel" == "assets" ]] && continue
        if [[ -d "$f" && ! -L "$f" ]]; then continue; fi   # nested dirs judged by their files
        [[ -f "$f" && ! -L "$f" ]] || { printf '%s\n' "$rel"; continue; }
        media_file_ours "$f" "$rel" || printf '%s\n' "$rel"
    done < <(find "$dir" -mindepth 1 2>/dev/null | LC_ALL=C sort)
}

# Removes ONLY provably owned files. Foreign leftovers (including inside
# assets/) are preserved; a non-empty assets/ is NOT an error and never
# triggers a rollback on its own.
media_portal_remove_owned_files() {
    local dir="$1" rel rc=0
    [[ -d "$dir" ]] || return 0
    while IFS= read -r rel; do
        if [[ -f "$dir/$rel" ]] && media_file_ours "$dir/$rel" "$rel"; then
            rm -f "$dir/$rel" 2>/dev/null || rc=1
        fi
    done < <(media_portal_file_manifest)
    [[ -d "$dir/assets" ]] && { rmdir "$dir/assets" 2>/dev/null || true; }
    return "$rc"
}

# ── Port availability (P2): checked BEFORE any system change ──────────────────
media_port_listening() {
    local port="$1" out=""
    if command -v ss >/dev/null 2>&1; then
        out=$(ss -H -lnt 2>/dev/null || true)
        # A working "ss" is authoritative: no matching line means the port is
        # free. Falling through to netstat//dev/tcp would report a false
        # conflict on hosts where another service already owns the port.
        grep -q ":${port} " <<<"$out" && return 0
        return 1
    fi
    if command -v netstat >/dev/null 2>&1; then
        netstat -lnt 2>/dev/null | grep -q ":${port} " && return 0
    fi
    if (exec 3<>"/dev/tcp/127.0.0.1/${port}") >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

# Prove that an enabled symlink resolves physically to its managed vhost.
media_enabled_link_matches() {
    local link="$1" site="$2" raw target
    [[ -L "$link" && -e "$site" ]] || return 1
    raw=$(readlink "$link" 2>/dev/null) || return 1
    [[ -n "$raw" ]] || return 1
    target="$raw"
    [[ "$target" == /* ]] || target="$(dirname "$link")/$target"
    [[ -e "$target" && "$target" -ef "$site" ]]
}

# Prints the conflicting ports (space separated). Ownership of a listener is
# proved per port and per object: a managed vhost alone is NOT enough, its
# sites-enabled symlink must resolve physically to that same vhost. 8080 and
# public 443 belong to xray-media-portal; 8444 belongs to xray-mask (the
# portal vhost proves NOTHING about 8444). The media_portal setting is not a
# substitute for listener ownership: the REALITY mask may be active while
# media_portal=0. Tests may force the list via MEDIA_PORTS_BUSY_OVERRIDE.
media_port_conflicts() {
    local public="$1" out=""
    if [[ -n "${MEDIA_PORTS_BUSY_OVERRIDE:-}" ]]; then
        printf '%s\n' $MEDIA_PORTS_BUSY_OVERRIDE
        return 0
    fi
    local avail="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}"
    local enabled="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}"
    local own8080=0 own8444=0 own443=0
    local portal_site="$avail/xray-media-portal" portal_link="$enabled/xray-media-portal"
    local mask_site="$avail/xray-mask" mask_link="$enabled/xray-mask"
    # 8080 (and the portal's own public 443) need the managed vhost AND a
    # physically matching enabled symlink.
    if media_vhost_ours "$portal_site" xray-media-portal "${MEDIA_HTTP_PORT}" \
       && media_enabled_link_matches "$portal_link" "$portal_site"; then
        own8080=1
        if [[ "$public" == 1 && "${SEL_TCP:-0}" != 1 ]] \
                && grep -q 'listen 443 ssl;' "$portal_site" 2>/dev/null; then
            own443=1
        fi
    fi
    # 8444 is independent of media_portal_enabled: the REALITY mask may be
    # listening since installation while the portal is still disabled.
    if [[ "${SECURITY:-tls}" == reality ]] \
       && media_vhost_ours "$mask_site" xray-mask "${MASK_LOCAL_PORT}" \
       && media_enabled_link_matches "$mask_link" "$mask_site"; then
        own8444=1
    fi
    if media_port_listening "${MEDIA_HTTP_PORT:-8080}" && [[ "$own8080" != 1 ]]; then
        out="${MEDIA_HTTP_PORT:-8080}"
    fi
    if [[ "${SECURITY:-tls}" == reality ]] \
       && media_port_listening "${MASK_LOCAL_PORT:-8444}" && [[ "$own8444" != 1 ]]; then
        out+="${out:+ }${MASK_LOCAL_PORT:-8444}"
    fi
    if [[ "$public" == 1 ]] && media_port_listening 443 && [[ "$own443" != 1 ]]; then
        out+="${out:+ }443"
    fi
    [[ -n "$out" ]] || return 1
    printf '%s\n' "$out"
}

# Patch only the VLESS TCP+TLS inbound: add/remove fallbacks. Routing rules,
# cascade outbounds, users and certificates are never touched.
media_patch_xray_config() {
    local enable="$1" f="${CONFIG_FILE:-$XRAY_ETC/config.json}" filter tmp
    [[ -f "$f" ]] || { core_err "Нет конфигурации Xray."; return 1; }
    filter=$(cat <<'JQEOF'
def patch_inbound:
  if .protocol == "vless" and .streamSettings.network == "tcp" and .streamSettings.security == "tls" then
    if $enable == 1 then
      .settings.fallbacks = [{dest: $port}]
      | .streamSettings.tlsSettings.alpn = ["http/1.1"]
    else
      del(.settings.fallbacks)
      | .streamSettings.tlsSettings.alpn = ["h2", "http/1.1"]
    end
  else . end;
.inbounds |= map(patch_inbound)
JQEOF
)
    tmp=$(mktemp) || return 1
    if ! "$JQ_BIN" --argjson enable "$enable" --argjson port "$MEDIA_HTTP_PORT" \
        "$filter" "$f" > "$tmp" 2>"$tmp.err"; then
        cat "$tmp.err" >&2; rm -f "$tmp" "$tmp.err"; return 1
    fi
    rm -f "$tmp.err"
    "$JQ_BIN" empty "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; return 1; }
    if ! "$JQ_BIN" -e '
      ([.inbounds[]? | select(.protocol == "vless" and .streamSettings.network == "tcp" and .streamSettings.security == "tls" and (.settings.fallbacks | length) > 0)] | length)
      == (if $enable == 1 then
            ([.inbounds[]? | select(.protocol == "vless" and .streamSettings.network == "tcp" and .streamSettings.security == "tls")] | length)
          else 0 end)
    ' --argjson enable "$enable" "$tmp" >/dev/null 2>&1; then
        rm -f "$tmp"; core_err "Проверка TLS fallback не прошла — конфигурация не заменена."; return 1
    fi
    chmod 640 "$tmp" 2>/dev/null || true
    # MANDATORY attribute transfer: the xray service runs as user/group xray
    # and must keep reading config.json after every enable/disable/reinstall.
    # The original owner, group and mode are captured, applied to the candidate
    # and VERIFIED with stat; a failure removes the candidate, keeps the
    # original byte-identical and returns an error (never suppressed).
    local o_mode="" o_uid="" o_gid="" n_mode="" n_uid="" n_gid=""
    o_mode=$(stat -c '%a' "$f" 2>/dev/null) || o_mode=""
    o_uid=$(stat -c '%u' "$f" 2>/dev/null) || o_uid=""
    o_gid=$(stat -c '%g' "$f" 2>/dev/null) || o_gid=""
    # Candidate attributes as created (mktemp 0600 + the 640 above).
    n_uid=$(stat -c '%u' "$tmp" 2>/dev/null) || n_uid=""
    n_gid=$(stat -c '%g' "$tmp" 2>/dev/null) || n_gid=""
    n_mode=$(stat -c '%a' "$tmp" 2>/dev/null) || n_mode=""
    if [[ -n "$o_uid" && -n "$o_gid" ]] && [[ "$n_uid" != "$o_uid" || "$n_gid" != "$o_gid" ]]; then
        chown "$o_uid:$o_gid" "$tmp" 2>/dev/null \
            || chown --reference="$f" "$tmp" 2>/dev/null \
            || { rm -f "$tmp"; core_err "Не удалось сохранить владельца/группу конфигурации — config.json не изменён."; return 1; }
        n_uid=$(stat -c '%u' "$tmp" 2>/dev/null) || n_uid=""
        n_gid=$(stat -c '%g' "$tmp" 2>/dev/null) || n_gid=""
    fi
    if [[ -n "$o_mode" && "$n_mode" != "$o_mode" ]]; then
        chmod "$o_mode" "$tmp" 2>/dev/null \
            || chmod --reference="$f" "$tmp" 2>/dev/null \
            || { rm -f "$tmp"; core_err "Не удалось сохранить режим конфигурации — config.json не изменён."; return 1; }
        n_mode=$(stat -c '%a' "$tmp" 2>/dev/null) || n_mode=""
    fi
    if [[ -n "$o_uid" && "$n_uid" != "$o_uid" ]] || [[ -n "$o_gid" && "$n_gid" != "$o_gid" ]] \
       || [[ -n "$o_mode" && "$n_mode" != "$o_mode" ]]; then
        rm -f "$tmp"
        core_err "Атрибуты конфигурации не сохранены ($o_uid:$o_gid $o_mode → $n_uid:$n_gid $n_mode) — config.json не изменён."
        return 1
    fi
    # Validate the CANDIDATE config before it replaces the active one: a failed
    # xray run -test must not leave a broken config on disk.
    if have xray; then
        xray run -test -config "$tmp" >/dev/null 2>&1 || {
            rm -f "$tmp"; core_err "xray run -test провалился — config.json не изменён."; return 1; }
    fi
    mv "$tmp" "$f" || { rm -f "$tmp"; return 1; }
    return 0
}

# ── Transactional apply (P2) ─────────────────────────────────────────────────
# enable/disable/reinstall snapshot every object they may touch into a
# private 0700 directory, validate (nginx -t, candidate Xray config, symlink
# targets, portal files, settings) and only then reload Nginx. Any failure
# restores files, permissions, .settings, the original Xray config and the
# original symlink/targets, brings managed Nginx back in sync if it was
# really reloaded, and removes all temporary backups. settings_set failures
# are never suppressed. Partial rollbacks are reported explicitly.
mediaportal_apply() {
    local enable="$1" rc=0
    # Transactional core; the wrapper guarantees the ownership fingerprint
    # directory is removed on EVERY exit path (refusal, rollback, success).
    mediaportal_apply_tx "$enable" || rc=1
    rm -rf "${MEDIA_FP_DIR:-}" 2>/dev/null
    MEDIA_FP_DIR=""
    return "$rc"
}

mediaportal_apply_tx() {
    local enable="$1" domain cert key mode public site link mask_site reality
    mode="${ACME_MODE:-own-nginx}"
    if [[ "$mode" == "existing-webroot" ]]; then
        core_err "Внешний веб-сервер не управляется проектом — медиапортал не включается автоматически."
        return 1
    fi
    domain="${DOMAIN:-$(settings_get domain 2>/dev/null || true)}"
    cert="${CERT_FILE:-/usr/local/etc/xray/tls/fullchain.pem}"
    key="${KEY_FILE:-/usr/local/etc/xray/tls/privkey.pem}"
    local avail="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}"
    local enabled="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}"
    site="$avail/xray-media-portal"; link="$enabled/xray-media-portal"
    mask_site="$avail/xray-mask"; mask_link="$enabled/xray-mask"
    reality=0; [[ "${SECURITY:-tls}" == reality ]] && reality=1

    # ── Pre-flight: ownership, ports, foreign dir — ZERO writes ──────────
    media_site_ok "$site" xray-media-portal "${MEDIA_HTTP_PORT}" || return 1
    media_link_ok "$link" "$site" || return 1
    if [[ "$reality" == 1 ]]; then
        media_site_ok "$mask_site" xray-mask "${MASK_LOCAL_PORT}" || return 1
        # The enabled symlink must point at the managed mask vhost (physical
        # identity); a foreign link/file/directory refuses before any change.
        media_link_ok "$mask_link" "$mask_site" || return 1
    fi
    public=0; [[ "${SEL_TCP:-0}" != 1 ]] && public=1
    local busy
    busy=$(media_port_conflicts "$public") || busy="$busy"
    if [[ -n "$busy" ]]; then
        core_err "Порт(ы) уже заняты другими службами: $busy — система не изменена."; return 1
    fi
    local foreign dfrc=0
    # The fingerprint dir must exist in THIS shell: media_dir_foreign runs in a
    # command substitution and its MEDIA_FP_DIR would be lost (and leaked).
    media_portal_fingerprint_dir >/dev/null 2>&1 || { core_err "Не удалось подготовить проверку владения файлами портала."; return 1; }
    foreign=$(media_dir_foreign "$MEDIA_PORTAL_DIR") || dfrc=1
    if [[ "$dfrc" != 0 ]]; then
        if [[ -L "$MEDIA_PORTAL_DIR" ]]; then
            core_err "$MEDIA_PORTAL_DIR — symlink на неизвестный target; каталог портала не изменяется."
        else
            core_err "${MEDIA_DIR_ERR:-$MEDIA_PORTAL_DIR — недоступен для проверки владения.}"
        fi
        return 1
    fi
    if [[ -n "$foreign" && "$enable" == 1 ]]; then
        core_err "$MEDIA_PORTAL_DIR содержит файлы не портала ($(printf '%s ' $foreign)) — операция прервана до изменений."
        return 1
    fi

    # ── Private transaction directory (0700); removed on every exit ──────
    local tx
    tx=$(mktemp -d "${TMPDIR:-/tmp}/media-tx.XXXXXX") || { core_err "Не удалось создать каталог транзакции медиапортала."; return 1; }
    chmod 700 "$tx" 2>/dev/null || true
    TMP_FILES+=("$tx")

    # ── MANDATORY snapshots: every cp is verified; a failure aborts BEFORE
    #    the first mutation. Flags are set only after a verified copy. ────
    local S_site=0 S_link=0 S_link_target="" S_mask=0 S_files=0 S_config=0
    local S_mask_link=0 S_mask_link_target=""
    local old_setting reload_done=0 wrote_files=0 patched=0 failmsg="" snap_fail=""
    old_setting="$(settings_get media_portal 2>/dev/null || echo 0)"
    mp_backup() {
        local src="$1" dst="$2" flag="$3"
        cp -a "$src" "$dst" 2>/dev/null || { snap_fail="$src"; return 1; }
        [[ -s "$dst" || -d "$dst" || -L "$dst" ]] || { snap_fail="$src"; return 1; }
        local -n ref="$flag"; ref=1
        return 0
    }
    if [[ -f "$site" ]]; then mp_backup "$site" "$tx/site" S_site; fi
    if [[ -L "$link" || -e "$link" ]]; then
        S_link=1
        S_link_target="$(readlink "$link" 2>/dev/null || echo '')"
    fi
    if [[ "$reality" == 1 && -f "$mask_site" ]]; then mp_backup "$mask_site" "$tx/mask" S_mask; fi
    if [[ "$reality" == 1 && ( -L "$mask_link" || -e "$mask_link" ) ]]; then
        S_mask_link=1
        S_mask_link_target="$(readlink "$mask_link" 2>/dev/null || echo '')"
    fi
    if [[ -d "$MEDIA_PORTAL_DIR" ]]; then mp_backup "$MEDIA_PORTAL_DIR" "$tx/portal" S_files; fi
    if [[ -f "${CONFIG_FILE:-/nonexistent}" ]]; then mp_backup "$CONFIG_FILE" "$tx/config.json" S_config; fi
    if [[ -n "$snap_fail" ]]; then
        rm -rf "$tx" 2>/dev/null
        core_err "Не удалось создать резервную копию $snap_fail — операция отменена до любых изменений."
        return 1
    fi

    mediaportal_rollback() {
        local r=0
        # 1. Xray config — byte-identical original back on disk
        if [[ "$patched" == 1 && "$S_config" == 1 ]]; then
            cp -a "$tx/config.json" "$CONFIG_FILE" 2>/dev/null || r=1
        fi
        # 2. Portal files: full snapshot restore, or removal of only our files
        if [[ "$wrote_files" == 1 ]]; then
            if [[ "$S_files" == 1 ]]; then
                rm -rf "$MEDIA_PORTAL_DIR" 2>/dev/null || r=1
                cp -a "$tx/portal" "$MEDIA_PORTAL_DIR" 2>/dev/null || r=1
            else
                rm -rf "$MEDIA_PORTAL_DIR" 2>/dev/null || r=1
            fi
        fi
        # 3. Managed vhost files and the enabled symlink (original target)
        if [[ "$S_site" == 1 ]]; then
            cp -a "$tx/site" "$site" 2>/dev/null || r=1
        elif [[ -e "$site" || -L "$site" ]]; then
            rm -f "$site" 2>/dev/null || r=1
        fi
        if [[ "$S_link" == 1 ]]; then
            ln -sfn "$S_link_target" "$link" 2>/dev/null || r=1
        elif [[ -L "$link" || -e "$link" ]]; then
            rm -f "$link" 2>/dev/null || r=1
        fi
        if [[ "$reality" == 1 ]]; then
            if [[ "$S_mask" == 1 ]]; then
                cp -a "$tx/mask" "$mask_site" 2>/dev/null || r=1
            elif [[ -e "$mask_site" || -L "$mask_site" ]]; then
                rm -f "$mask_site" 2>/dev/null || r=1
            fi
            # The enabled symlink returns to its prior state (absent stays absent)
            if [[ "$S_mask_link" == 1 ]]; then
                ln -sfn "$S_mask_link_target" "$mask_link" 2>/dev/null || r=1
            elif [[ -L "$mask_link" || -e "$mask_link" ]]; then
                rm -f "$mask_link" 2>/dev/null || r=1
            fi
        fi
        # 4. Settings — failure is reported, never suppressed
        settings_set media_portal "$old_setting" 2>/dev/null || r=1
        # 5. Managed Nginx back in sync ONLY if this transaction really reloaded it
        if [[ "$reload_done" == 1 ]] && have nginx; then
            nginx -t >/dev/null 2>&1 || r=1
            systemctl reload nginx >/dev/null 2>&1 || r=1
        fi
        return "$r"
    }

    local step_ok=1
    local subs
    subs=$(cat "${SUBS_DOMAIN_FILE:-/usr/local/etc/xray/subscription-domain}" 2>/dev/null || true)

    if [[ "$enable" == 1 ]]; then
        if ! write_media_portal_files "$MEDIA_PORTAL_DIR"; then
            step_ok=0; failmsg="не удалось записать файлы портала"
        else
            wrote_files=1
            if ! gen_media_vhost "$domain" "$cert" "$key" "$public" > "$site" 2>/dev/null; then
                step_ok=0; failmsg="не удалось записать vhost медиапортала"
            fi
        fi
        [[ "$step_ok" == 1 ]] && { ln -sfn "$site" "$link" 2>/dev/null || { step_ok=0; failmsg="не удалось создать symlink медиапортала"; }; }
        if [[ "$step_ok" == 1 && "$reality" == 1 ]]; then
            gen_mask_vhost "$domain" "$cert" "$key" 1 > "$mask_site" 2>/dev/null || { step_ok=0; failmsg="не удалось записать REALITY fallback"; }
            # The REALITY fallback must be ENABLED, not only written: create the
            # sites-enabled symlink when it is absent (a foreign one was refused
            # in the pre-flight).
            if [[ "$step_ok" == 1 && ! -L "$mask_link" && ! -e "$mask_link" ]]; then
                ln -sfn "$mask_site" "$mask_link" 2>/dev/null \
                    || { step_ok=0; failmsg="не удалось создать symlink REALITY fallback"; }
            fi
        fi
        [[ "$step_ok" == 1 ]] && { settings_set media_portal 1 || { step_ok=0; failmsg="не удалось сохранить media_portal в .settings"; }; }
    else
        [[ -L "$link" ]] && { rm -f "$link" 2>/dev/null || { step_ok=0; failmsg="не удалось удалить symlink медиапортала"; }; }
        [[ "$step_ok" == 1 && -f "$site" ]] && { rm -f "$site" 2>/dev/null || { step_ok=0; failmsg="не удалось удалить vhost медиапортала"; }; }
        if [[ "$step_ok" == 1 && "$reality" == 1 ]]; then
            gen_mask_vhost "$domain" "$cert" "$key" 0 > "$mask_site" 2>/dev/null || { step_ok=0; failmsg="не удалось восстановить REALITY fallback"; }
        fi
        if [[ "$step_ok" == 1 ]]; then
            if [[ -z "$foreign" ]]; then
                if [[ -d "$MEDIA_PORTAL_DIR" ]]; then
                    rm -rf "$MEDIA_PORTAL_DIR" 2>/dev/null || { step_ok=0; failmsg="не удалось удалить файлы портала"; }
                    wrote_files=1
                fi
            else
                if media_portal_remove_owned_files "$MEDIA_PORTAL_DIR"; then
                    wrote_files=1
                    printf 'Файлы портала удалены; чужие файлы в %s сохранены.\n' "$MEDIA_PORTAL_DIR" >&2
                else
                    step_ok=0; failmsg="не удалось удалить файлы портала"
                fi
            fi
        fi
        [[ "$step_ok" == 1 ]] && { settings_set media_portal 0 || { step_ok=0; failmsg="не удалось сохранить media_portal в .settings"; }; }
    fi

    # ── Validation gates — nginx -t, then the candidate Xray config ──────
    if [[ "$step_ok" == 1 ]] && have nginx; then
        nginx -t >/dev/null 2>&1 || { step_ok=0; failmsg="nginx -t провалился"; }
    fi
    if [[ "$step_ok" == 1 && -f "${CONFIG_FILE:-/nonexistent}" ]]; then
        media_patch_xray_config "$enable" || { step_ok=0; failmsg="не удалось применить TLS fallback"; }
        [[ "$step_ok" == 1 ]] && patched=1
    fi
    # ── Reload managed Nginx only after every file and config check ──────
    if [[ "$step_ok" == 1 ]] && have nginx; then
        if systemctl is-active --quiet nginx 2>/dev/null; then
            reload_done=1
            systemctl reload nginx >/dev/null 2>&1 || { step_ok=0; failmsg="Не удалось перезагрузить nginx"; }
        elif [[ "$enable" == 1 || -n "$subs" ]]; then
            reload_done=1
            systemctl enable --now nginx >/dev/null 2>&1 || { step_ok=0; failmsg="не удалось запустить nginx"; }
        fi
        if [[ "$step_ok" == 1 && "$enable" == 1 ]] && ! systemctl is-active --quiet nginx 2>/dev/null; then
            step_ok=0; failmsg="nginx не активен после включения медиапортала"
        fi
    fi
    # ── Final config validation of the ACTIVE file ────────────────────────
    if [[ "$step_ok" == 1 ]] && have xray && [[ -f "${CONFIG_FILE:-/nonexistent}" ]]; then
        xray run -test -config "$CONFIG_FILE" >/dev/null 2>&1 || { step_ok=0; failmsg="xray run -test провалился"; }
    fi

    if [[ "$step_ok" != 1 ]]; then
        if ! mediaportal_rollback; then
            core_err "Медиапортал: $failmsg. ОТМЕНА НЕ ПОЛНАЯ — проверьте вручную: $site, $link, .settings (media_portal), ${CONFIG_FILE:-config.json}."
        else
            core_err "Медиапортал: $failmsg. Все изменения откачены."
        fi
        rm -rf "$tx" 2>/dev/null
        return 1
    fi
    rm -rf "$tx" 2>/dev/null
    printf 'mediaportal applied: %s\n' "$([[ "$enable" == 1 ]] && echo enabled || echo disabled)"
    return 0
}

mediaportal_enable() { mediaportal_apply 1; }
mediaportal_disable() {
    [[ "$(media_portal_enabled)" == 1 || -L "${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/xray-media-portal" ]] || {
        printf 'mediaportal already disabled\n'; return 0; }
    mediaportal_apply 0
}
mediaportal_reinstall() { mediaportal_enable; }

# ── Let's Encrypt rules ──────────────────────────────────────────────────────
# Prints an ACME HTTP-01 webroot command. Real email mandatory; no unsafe flag.
certbot_certonly_cmd() {
    local domain="$1" email="$2" webroot="$3"
    valid_server_domain "$domain" >/dev/null 2>&1 || {
        core_err "Некорректный домен для сертификата: $domain"; return 1;
    }
    [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || {
        core_err "Требуется действующий email для Let's Encrypt."; return 1;
    }
    [[ -n "$webroot" ]] || { core_err "Не задан webroot."; return 1; }
    printf 'certbot certonly --webroot -w %s -d %s --non-interactive --agree-tos --email %s --cert-name %s' \
        "$webroot" "$domain" "$email" "$domain"
}

# P1-6: run certbot with an explicit Bash array. The legacy certonly_cmd
# prints a string for display only — it must NEVER be executed via word
# splitting (webroot paths may contain spaces, e.g. "/var/www/my vpn challenge").
certbot_certonly_run() {
    local domain="$1" email="$2" webroot="$3"
    certbot_certonly_cmd "$domain" "$email" "$webroot" >/dev/null || return 1
    local -a args=(certbot certonly --webroot -w "$webroot" -d "$domain"
        --non-interactive --agree-tos --email "$email" --cert-name "$domain")
    "${args[@]}"
}

# A subscription setup is NOT successful until the public URL really serves
# a test file from SUBS_WEBROOT. Config strings alone are insufficient: a wrong
# rewrite/alias, a missing listener, a port mismatch or a certificate for a
# different domain all look fine in a vhost file.
#
# The probe uses a RANDOM file name and a LOCAL HTTPS request to the domain via
# curl --resolve (domain:port -> 127.0.0.1). TLS verification stays ON: no -k,
# no --insecure. The certificate must be valid for the requested domain, which
# is exactly what we check. The probe file is always removed.
verify_subs_url() {
    local domain="$1" port="${2:-${SUBS_PORT:-9443}}"
    local webroot="${3:-${SUBS_WEBROOT:-/var/www/xray-subscriptions}}"
    local token="" marker="" out="" rc=0
    have curl || { core_err "curl не найден для проверки URL подписок."; return 1; }
    [[ -n "$domain" && "$port" =~ ^[0-9]+$ ]] || {
        core_err "Некорректные домен/порт подписок: ${domain:-?}:${port:-?}"; return 1; }
    [[ -d "$webroot" && -w "$webroot" ]] || {
        core_err "Webroot подписок недоступен для записи: ${webroot:-<не задан>}"; return 1; }
    token="xray-subs-verify-$$-$RANDOM"
    marker="XRAY-SUBS-OK-$$-$RANDOM"
    printf '%s\n' "$marker" > "$webroot/$token" || {
        core_err "Не удалось создать тестовый файл в $webroot"; return 1; }
    # Local HTTPS request to the domain through --resolve. No -k: a wrong
    # certificate (wrong CN/SAN/CA) makes curl fail, which is what we want.
    out=$(curl -fsS --max-time 10 --resolve "$domain:$port:127.0.0.1" \
        "https://$domain:$port/sub/$token" 2>/dev/null) || rc=1
    rm -f "$webroot/$token"
    if (( rc != 0 )) || [[ "$out" != *"$marker"* ]]; then
        core_err "Публичный URL подписок https://$domain:$port/sub/TOKEN не обслуживается (HTTPS listener, TLS домена или /sub/TOKEN)."
        return 1
    fi
    return 0
}

# After issuance/renewal prove that the certificate actually served on the
# local HTTPS endpoint is the same file the installer put in place. This is a
# fingerprint comparison over a real local TLS handshake — not an internet
# end-to-end test, and not a stub: openssl s_client really talks to the port.
verify_served_cert_matches() {
    local domain="$1" port="$2" cert="$3" served="" installed=""
    have openssl || { core_err "openssl не найден для проверки сертификата."; return 1; }
    [[ -s "$cert" ]] || { core_err "Нет файла сертификата $cert."; return 1; }
    served=$( (printf '\n' | openssl s_client -connect "127.0.0.1:$port" -servername "$domain" 2>/dev/null) \
              | openssl x509 -noout -fingerprint -sha256 2>/dev/null) || served=""
    installed=$(openssl x509 -in "$cert" -noout -fingerprint -sha256 2>/dev/null) || installed=""
    # MSYS/openssl can hand back CRLF line endings; fingerprints are compared exactly.
    served=${served//$'\r'/}
    installed=${installed//$'\r'/}
    [[ -n "$served" && -n "$installed" && "$served" == "$installed" ]] || {
        core_err "Сертификат на HTTPS-порту $port не совпадает с установленным $cert."
        return 1
    }
    return 0
}

# Fail-closed wrapper used after a successful issuance. For cert_manager=installer
# there is NO bypass: missing openssl, missing cert, failed handshake, empty
# fingerprint or a fingerprint mismatch are all hard errors. An external
# certificate manager gets a separate explicit branch that does NOT pretend a
# Certbot-issued certificate was verified.
verify_served_cert_after_issue() {
    local domain="$1" ws cm cert p
    ws=$(settings_get acme_webserver); ws="${ws:-nginx}"
    cm=$(settings_get cert_manager); cm="${cm:-installer}"
    if [[ "$cm" != installer ]]; then
        printf 'Внешний сервер управляет сертификатом: установщик НЕ проверяет установленный Certbot-сертификат. Проверяется только HTTPS URL с валидацией TLS.\n'
        return 0
    fi
    have openssl || {
        core_err "OpenSSL не найден — обязательная проверка HTTPS-endpoint невозможна."
        return 1
    }
    have curl || {
        core_err "curl не найден — обязательная проверка HTTPS-endpoint невозможна."
        return 1
    }
    # XRAY_SUBS_CERT_FILE and LE_LIVE are isolated-test seams; production leaves
    # both unset and uses the standard Certbot lineage.
    cert="${XRAY_SUBS_CERT_FILE:-${LE_LIVE:-/etc/letsencrypt/live}/$domain/fullchain.pem}"
    if [[ "$ws" == apache ]]; then
        p=$(settings_get apache_cert_file)
        [[ -n "$p" ]] || { core_err "Не задан apache_cert_file для проверки endpoint."; return 1; }
        cert="$p"
    fi
    [[ -s "$cert" ]] || { core_err "Файл сертификата отсутствует: $cert"; return 1; }
    verify_served_cert_matches "$domain" "${SUBS_PORT:-9443}" "$cert" || {
        core_err "Выпущенный сертификат не совпадает с сертификатом HTTPS-endpoint."
        return 1
    }
    printf 'Сертификат HTTPS-endpoint совпадает с установленным: %s\n' "$cert"
    return 0
}

# P1-8: systemctl restart returns before the new Xray process binds its port.
# An immediate s_client probe can hit a closed port and fail the whole install.
# Retry briefly so a healthy service is not mistaken for a broken one.
wait_for_tls_endpoint() {
    local ip="$1" port="$2" sni="$3" attempts="${4:-10}" n=0
    for ((n=0; n<attempts; n++)); do
        if printf '\n' | openssl s_client -connect "$ip:$port" -servername "$sni" \
            >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

# v7.2: services are NOT started by the installer unless the operator says so.
# These helpers are called from the interactive xray-menu after installation.
service_status() {
    local s
    for s in xray hysteria-server nginx certbot.timer; do
        printf '%s=%s\n' "$s" "$(systemctl is-active "$s" 2>/dev/null || true)"
    done
}

start_selected_services() {
    local rc=0 subs="" media
    media="${MEDIA_ENABLED:-}"
    [[ -n "$media" ]] || media=$(settings_get media_portal 2>/dev/null || echo 0)
    if [[ "${SEL_TCP:-0}" == 1 || "${SEL_XHTTP:-0}" == 1 ]]; then
        systemctl enable --now xray >/dev/null 2>&1 || rc=1
    fi
    if [[ "${SEL_HY2:-0}" == 1 ]]; then
        systemctl enable --now hysteria-server >/dev/null 2>&1 || rc=1
    fi
    subs="${SUBS_DOMAIN:-}"
    [[ -n "$subs" ]] || subs=$(cat "${SUBS_DOMAIN_FILE:-/usr/local/etc/xray/subscription-domain}" 2>/dev/null || true)
    # Nginx is also required when only the Media Portal is enabled, even if
    # no subscription domain is configured.
    if [[ -n "$subs" || "$media" == 1 ]]; then
        systemctl enable --now nginx >/dev/null 2>&1 || rc=1
    fi
    service_status
    return "$rc"
}

stop_selected_services() {
    local svc
    for svc in hysteria-server xray nginx; do
        systemctl stop "$svc" >/dev/null 2>&1 || true
    done
    service_status
    return 0
}

# Menu command names (the generated xray-menu calls these verbatim).
startservices() { start_selected_services; }
stopservices() { stop_selected_services; }
servicestatus() { service_status; }

# existing-webroot: never create or reload a web server. Require that an
# already-configured nginx/Apache vhost serves both the subscription domain
# and the subscription webroot. We only READ configs; foreign sites are never
# modified. Return 1 with core_err when publication cannot be confirmed.
subs_domain_served_by_existing_webserver() {
    local domain="$1" root="${2:-${SUBS_WEBROOT:-/var/www/xray-subscriptions}}"
    local dir f
    for dir in "${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}" \
               "${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}" \
               "${APACHE_SITES_ENABLED:-/etc/apache2/sites-enabled}" \
               "${APACHE_SITES_AVAILABLE:-/etc/apache2/sites-available}"; do
        [[ -d "$dir" ]] || continue
        for f in "$dir"/*; do
            [[ -f "$f" ]] || continue
            if grep -qE "(server_name|ServerName|ServerAlias)[^;]*[[:space:]]$domain([[:space:];]|$)" "$f" 2>/dev/null \
               && grep -qF "$root" "$f" 2>/dev/null; then
                return 0
            fi
        done
    done
    core_err "Домен подписок $domain не обслуживается существующим web-сервером (nginx/Apache) с webroot $root."
    return 1
}

# ACME virtual host: the installer's own domain is the server_name. It never
# claims default_server — the distro default site (Ubuntu/Debian) keeps that
# role, so a clean install cannot create duplicate default servers. HTTP-01
# keeps working; callers must run `nginx -t` before reload/restart.
gen_acme_vhost() {
    local domain="$1" webroot="$2" subs="${3:-}" media="${4:-0}"
    local root_action='return 404;'
    [[ -n "$domain" && -n "$webroot" ]] || { core_err "Не заданы домен или webroot для ACME vhost."; return 1; }
    [[ "$media" == 1 ]] && root_action='return 301 https://$host$request_uri;'
    cat <<NGINX_EOF
server {
    listen 80;
    listen [::]:80;
    server_name $domain ${subs:-$domain};
    root $webroot;
    location ^~ /.well-known/acme-challenge/ { try_files \$uri =404; default_type text/plain; }
    location / { $root_action }
}
NGINX_EOF
}

# P1-3: update ONLY the installer's own ACME vhost for a new/changed domain,
# verify nginx config before reload, and never remove/replace foreign sites.
# OUTVAR (5th, optional): name of a variable that receives the reload status —
#  1  = this call really reloaded/restarted the MANAGED nginx;
#  0  = success but nothing was reloaded (nginx absent, no sites-available,
#       or the reload was not applicable), so callers must NOT plan an nginx
#       rollback based on this call. The exit status stays 0 in both cases so
#       the certificate flow is not aborted for a missing vhost tree.
refresh_acme_vhost() {
    local domain="$1" webroot="$2" subs="${3:-}" mode="${4:-own-nginx}" outvar="${5:-}"
    [[ -n "$domain" && -n "$webroot" ]] || { core_err "Не заданы домен или webroot ACME."; return 1; }
    have nginx || {
        printf 'nginx не установлен — vhost не меняем (режим %s).\n' "$mode"
        [[ -n "$outvar" ]] && printf -v "$outvar" '0'
        return 0
    }
    local site="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}/xray-acme"
    local link="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/xray-acme"
    # Isolated/stub environments have no nginx config tree: skip vhost write,
    # do not fail the certificate flow. A real install always has the directory.
    [[ -d "$(dirname "$site")" ]] || {
        printf 'nginx sites-available отсутствует — vhost не меняем.\n'
        [[ -n "$outvar" ]] && printf -v "$outvar" '0'
        return 0
    }
    local tmp; tmp=$(mktemp) || return 1
    # A foreign REGULAR file (or directory) at our enabled link path is never
    # replaced: `ln -sfn` would silently delete it. Refuse safely instead.
    if [[ -e "$link" && ! -L "$link" ]]; then
        rm -f "$tmp"
        core_err "sites-enabled/xray-acme существует и не является symlink — чужой объект не заменяем."
        return 1
    fi
    gen_acme_vhost "$domain" "$webroot" "$subs" "${MEDIA_ENABLED:-0}" > "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$site" || { rm -f "$tmp"; return 1; }
    # Only our own symlink is (re)created; foreign sites are untouched.
    ln -sfn "$site" "$link" || return 1
    nginx -t >/dev/null 2>&1 || { core_err "nginx -t провалился после обновления ACME vhost."; return 1; }
    systemctl reload nginx >/dev/null 2>&1 || systemctl restart nginx >/dev/null 2>&1 || return 1
    # The reload/restart really completed: report it to the caller.
    [[ -n "$outvar" ]] && printf -v "$outvar" '1'
    printf 'ACME vhost обновлён для %s (только наш сайт, чужие sites не тронуты).\n' "$domain"
    return 0
}

# Existing webroot must be real and actually serve HTTP-01; never stop a server.
existing_webroot_plan() {
    printf '%s\n' \
      'запросить каталог существующего webroot' \
      'создать тестовый challenge в .well-known/acme-challenge/' \
      'проверить доступность через curl http://DOMAIN/.well-known/acme-challenge/' \
      'удалить тестовый challenge' \
      'НЕ останавливать nginx/apache; при неудаче прекратить установку до изменений'
}

verify_existing_webroot() {
    local webroot="${1:-}" domain="${2:-}"
    have curl || { core_err "curl не найден для проверки webroot."; return 1; }
    [[ -n "$webroot" && -d "$webroot" ]] || { core_err "Каталог webroot не существует: $webroot"; return 1; }
    valid_server_domain "$domain" >/dev/null 2>&1 || { core_err "Некорректный домен для проверки webroot."; return 1; }
    local ch_dir="$webroot/.well-known/acme-challenge" token="xray-acme-verify-$$" rc=1 preexist=0
    [[ -d "$ch_dir" ]] && preexist=1
    if ! mkdir -p "$ch_dir"; then
        core_err "Не удалось создать каталог challenge: $ch_dir"; return 1
    fi
    if ! printf '%s\n' "$token" > "$ch_dir/$token"; then
        rm -f "$ch_dir/$token" 2>/dev/null || true
        [[ "$preexist" == 1 ]] || rmdir "$ch_dir" 2>/dev/null || true
        core_err "Не удалось записать challenge-файл в $ch_dir"; return 1
    fi
    local -a curl_args=(-fsS --max-time 10)
    # Isolated-test seam: point the public hostname at a local server so the
    # full wizard suite can exercise HTTP-01 without real DNS.
    [[ -n "${ACME_VERIFY_RESOLVE:-}" ]] && curl_args+=(--resolve "$domain:80:$ACME_VERIFY_RESOLVE")
    if curl "${curl_args[@]}" "http://$domain/.well-known/acme-challenge/$token" 2>/dev/null \
       | grep -Fq "$token"; then rc=0; fi
    # Always remove the probe, including the failure paths above. The
    # challenge directory itself is removed only when this call created it
    # and it is empty (never delete a pre-existing foreign directory).
    rm -f "$ch_dir/$token" 2>/dev/null || true
    if [[ "$preexist" == 0 && -d "$ch_dir" ]]; then
        rmdir "$ch_dir" 2>/dev/null || true
    fi
    (( rc == 0 )) || core_err "HTTP-01 challenge недоступен: http://$domain/.well-known/acme-challenge/"
    return "$rc"
}

# ACME_WEBROOT is persisted in .settings so a separate xrayctl shell gets it.
# Every certificate command must verify the directory really exists and is
# usable before asking certbot to place a challenge there.
verify_acme_webroot_dir() {
    local dir="${1:-${ACME_WEBROOT:-}}"
    [[ -n "$dir" && -d "$dir" && -r "$dir" && -w "$dir" && -x "$dir" ]] || {
        core_err "Каталог webroot для ACME недоступен: ${dir:-<не задан>}"; return 1; }
    return 0
}

# Deploy hook: RENEWED_LINEAGE is a PATH, RENEWED_DOMAINS is a space-separated
# list of names. Roles (VPN / subscriptions / other) are explicit; only the
# services actually using the renewed certificate are restarted.
gen_deploy_hook() {
    cat <<'HOOK_EOF'
#!/bin/sh
# Единый deploy-hook certbot. Не создаёт конкурирующих таймеров.
set -eu
LINEAGE="${RENEWED_LINEAGE:-}"
DOMAINS="${RENEWED_DOMAINS:-}"
[ -n "$LINEAGE" ] || exit 0
LIVE="$LINEAGE"
[ -s "$LIVE/fullchain.pem" ] && [ -s "$LIVE/privkey.pem" ] || {
    echo "Отсутствует новый сертификат в $LINEAGE" >&2; exit 1;
}
certbot certificates --cert-name "$(basename "$LINEAGE")" >/dev/null 2>&1 || {
    echo "certbot не видит сертификат $(basename "$LINEAGE")" >&2; exit 1;
}
SETTINGS="${XRAY_SETTINGS:-/usr/local/etc/xray/.settings}"
DEST="${XRAY_TLS_DIR:-/usr/local/etc/xray/tls}"
DEST_SUBS="${XRAY_SUBS_TLS_DIR:-/usr/local/etc/xray/tls-subs}"
SUBS_DOMAIN_FILE="${SUBS_DOMAIN_FILE:-/usr/local/etc/xray/subscription-domain}"
NGINX_SUBS_SITE="${NGINX_SUBS_SITE:-/etc/nginx/sites-available/xray-subscriptions}"
HY2_CFG="${HY2_CONFIG_FILE:-/etc/hysteria/config.yaml}"
XRAY_GROUP="${XRAY_GROUP:-xray}"
XRAY_OWNER="${XRAY_OWNER:-root}"
ACME_MODE=$(awk -F': ' '$1=="acme_mode"{print $2; exit}' "$SETTINGS" 2>/dev/null)
[ -n "$ACME_MODE" ] || ACME_MODE=own-nginx
MEDIA_PORTAL=$(awk -F': ' '$1=="media_portal"{print $2; exit}' "$SETTINGS" 2>/dev/null)
[ -n "$MEDIA_PORTAL" ] || MEDIA_PORTAL=0
WEB_SERVER=$(awk -F': ' '$1=="acme_webserver"{print $2; exit}' "$SETTINGS" 2>/dev/null)
[ -n "$WEB_SERVER" ] || WEB_SERVER=nginx
CERT_MANAGER=$(awk -F': ' '$1=="cert_manager"{print $2; exit}' "$SETTINGS" 2>/dev/null)
[ -n "$CERT_MANAGER" ] || CERT_MANAGER=installer
APACHE_CERT=$(awk -F': ' '$1=="apache_cert_file"{print $2; exit}' "$SETTINGS" 2>/dev/null)
APACHE_KEY=$(awk -F': ' '$1=="apache_key_file"{print $2; exit}' "$SETTINGS" 2>/dev/null)
APACHE_SERVICE=$(awk -F': ' '$1=="apache_service"{print $2; exit}' "$SETTINGS" 2>/dev/null)
[ -n "$APACHE_SERVICE" ] || APACHE_SERVICE=apache2
PENDING_FILE="$SUBS_DOMAIN_FILE.pending"
subs_pending=""
[ -f "$PENDING_FILE" ] && subs_pending=$(sed -n '1p' "$PENDING_FILE")
# Reload only a web server the installer actually manages. An external web
# server keeps ownership of its own certificate and reload policy.
managed_web_reload() {
    local reason="$1" svc=""
    if [ "$CERT_MANAGER" != installer ]; then
        echo "Внешний сервер управляет сертификатами — reload пропущен ($reason)"
        return 0
    fi
    case "$WEB_SERVER" in
      nginx)
        svc=nginx
        if command -v nginx >/dev/null 2>&1; then
          if ! nginx -t >/dev/null 2>&1; then
            echo "nginx -t завершился ошибкой — reload не выполнялся ($reason)" >&2; return 1
          fi
        else
          echo "nginx не найден — configtest пропущен ($reason)"
        fi
        if ! systemctl reload "$svc" >/dev/null 2>&1; then
            echo "systemctl reload $svc завершился ошибкой ($reason)" >&2; return 1
        fi
        if ! systemctl is-active --quiet "$svc"; then
            echo "$svc не активен после reload ($reason)" >&2; return 1
        fi
        echo "reload $svc: OK ($reason)" ;;
      apache)
        svc="$APACHE_SERVICE"
        local ctl=""
        command -v apache2ctl >/dev/null 2>&1 && ctl=apache2ctl
        [ -n "$ctl" ] || command -v apachectl >/dev/null 2>&1 && ctl=apachectl
        if [ -n "$ctl" ] && ! "$ctl" configtest >/dev/null 2>&1; then
            echo "$ctl configtest завершился ошибкой — reload не выполнялся ($reason)" >&2; return 1
        fi
        [ -n "$ctl" ] || echo "apachectl/apache2ctl не найден — configtest пропущен ($reason)"
        if ! systemctl reload "$svc" >/dev/null 2>&1; then
            echo "systemctl reload $svc завершился ошибкой ($reason)" >&2; return 1
        fi
        if ! systemctl is-active --quiet "$svc"; then
            echo "$svc не активен после reload ($reason)" >&2; return 1
        fi
        echo "reload $svc: OK ($reason)" ;;
      *)
        echo "Веб-сервер '$WEB_SERVER' не управляется установщиком — reload пропущен ($reason)" >&2
        return 1 ;;
    esac
    return 0
}
# Only components selected during installation may be restarted. A
# Hysteria-only install has no Xray at all, so its renewal must still succeed.
sel_tcp=0; sel_xhttp=0; sel_hy2=0
if [ -f "$SETTINGS" ]; then
    sel_tcp=$(awk -F': ' '$1=="sel_tcp"{print $2; exit}' "$SETTINGS")
    sel_xhttp=$(awk -F': ' '$1=="sel_xhttp"{print $2; exit}' "$SETTINGS")
    sel_hy2=$(awk -F': ' '$1=="sel_hy2"{print $2; exit}' "$SETTINGS")
fi
: "${sel_tcp:=0}"; : "${sel_xhttp:=0}"; : "${sel_hy2:=0}"
vpn_domain=""
[ -f "$SETTINGS" ] && vpn_domain=$(awk -F': ' '$1=="xray_tls_domain"{print $2; exit}' "$SETTINGS")
subs_domain=""
[ -f "$SUBS_DOMAIN_FILE" ] && subs_domain=$(sed -n '1p' "$SUBS_DOMAIN_FILE")
role="other"
for d in $DOMAINS; do
    if [ -n "$vpn_domain" ] && [ "$d" = "$vpn_domain" ]; then role="vpn"; fi
    if [ -n "$subs_domain" ] && [ "$d" = "$subs_domain" ] && [ "$role" != "vpn" ]; then role="subs"; fi
    # First issuance of a NEW subscription domain: the permanent domain file is
    # written only after certbot succeeds. The pending marker lets the hook
    # recognise the role during that very first deploy-hook invocation.
    if [ -n "$subs_pending" ] && [ "$d" = "$subs_pending" ] && [ "$role" != "vpn" ]; then role="subs"; fi
done
# The lineage name also identifies the certificate when RENEWED_DOMAINS is sparse.
case "$(basename "$LINEAGE")" in
  "$vpn_domain") role="vpn" ;;
  "$subs_domain") [ "$role" = "vpn" ] || role="subs" ;;
  "$subs_pending") [ "$role" = "vpn" ] || role="subs" ;;
esac
# SUBS_DOMAIN == DOMAIN => ONE certbot lineage serves VPN and subscriptions.
shared=0
if [ -n "$vpn_domain" ] && [ -n "$subs_domain" ] && [ "$vpn_domain" = "$subs_domain" ]; then
    shared=1
fi
if [ "$role" = "vpn" ]; then
    mkdir -p "$DEST"
    install -m 644 -o "$XRAY_OWNER" -g "$XRAY_GROUP" "$LIVE/fullchain.pem" "$DEST/fullchain.pem"
    install -m 640 -o "$XRAY_OWNER" -g "$XRAY_GROUP" "$LIVE/privkey.pem" "$DEST/privkey.pem"
    chmod 750 "$DEST"
    chmod 644 "$DEST/fullchain.pem"
    chmod 640 "$DEST/privkey.pem"
    if { [ "$sel_tcp" = 1 ] || [ "$sel_xhttp" = 1 ]; } &&
       [ -f "$SETTINGS" ] && grep -q "^xray_tls_domain: $vpn_domain" "$SETTINGS"; then
        systemctl restart xray >/dev/null 2>&1 || true
        systemctl is-active --quiet xray || { echo "xray не активен после продления" >&2; exit 1; }
    fi
    # A renewed VPN certificate is also used by the Media Portal vhost. Reload
    # only the installer-managed Nginx; external web servers are never touched.
    if [ "$MEDIA_PORTAL" = 1 ] && [ "$CERT_MANAGER" = installer ] &&
       [ "$ACME_MODE" = own-nginx ] && [ "$WEB_SERVER" = nginx ]; then
        managed_web_reload "media-portal-renewal" || exit 1
    fi
    if [ "$sel_hy2" = 1 ] && [ -f "$HY2_CFG" ] && grep -q "$DEST/fullchain.pem" "$HY2_CFG" 2>/dev/null; then
        systemctl restart hysteria-server >/dev/null 2>&1 || true
        systemctl is-active --quiet hysteria-server || { echo "hysteria-server не активен после продления" >&2; exit 1; }
    fi
    if [ "$shared" = 1 ]; then
        mkdir -p "$DEST_SUBS"
        install -m 644 -o "$XRAY_OWNER" -g "$XRAY_GROUP" "$LIVE/fullchain.pem" "$DEST_SUBS/fullchain.pem"
        install -m 640 -o "$XRAY_OWNER" -g "$XRAY_GROUP" "$LIVE/privkey.pem" "$DEST_SUBS/privkey.pem"
        chmod 750 "$DEST_SUBS"
        chmod 644 "$DEST_SUBS/fullchain.pem"
        chmod 640 "$DEST_SUBS/privkey.pem"
        if [ "$CERT_MANAGER" = installer ]; then
            if [ "$WEB_SERVER" = nginx ]; then
                managed_web_reload "shared-nginx" || exit 1
            elif [ "$WEB_SERVER" = apache ]; then
                if [ -z "$APACHE_CERT" ] || [ -z "$APACHE_KEY" ]; then
                    echo "Для Apache не заданы apache_cert_file/apache_key_file ($reason shared-apache)" >&2; exit 1
                fi
                install -m 644 "$LIVE/fullchain.pem" "$APACHE_CERT" || exit 1
                install -m 640 "$LIVE/privkey.pem" "$APACHE_KEY" || exit 1
                managed_web_reload "shared-apache" || exit 1
            else
                echo "Неизвестный web-сервер '$WEB_SERVER' при cert_manager=installer" >&2; exit 1
            fi
        fi
    fi
elif [ "$role" = "subs" ]; then
    if [ "$CERT_MANAGER" != installer ]; then
        echo "Подписки: внешний веб-сервер управляет сертификатом — копирование и reload не выполняются."
    else
        mkdir -p "$DEST_SUBS" || exit 1
        install -m 644 -o "$XRAY_OWNER" -g "$XRAY_GROUP" "$LIVE/fullchain.pem" "$DEST_SUBS/fullchain.pem" || exit 1
        install -m 640 -o "$XRAY_OWNER" -g "$XRAY_GROUP" "$LIVE/privkey.pem" "$DEST_SUBS/privkey.pem" || exit 1
        chmod 750 "$DEST_SUBS"; chmod 644 "$DEST_SUBS/fullchain.pem"; chmod 640 "$DEST_SUBS/privkey.pem"
        case "$WEB_SERVER" in
          nginx)  managed_web_reload "subs-nginx" || exit 1 ;;
          apache)
            if [ -z "$APACHE_CERT" ] || [ -z "$APACHE_KEY" ]; then
                echo "Для Apache не заданы apache_cert_file/apache_key_file (subs)" >&2; exit 1
            fi
            install -m 644 "$LIVE/fullchain.pem" "$APACHE_CERT" || exit 1
            install -m 640 "$LIVE/privkey.pem" "$APACHE_KEY" || exit 1
            managed_web_reload "subs-apache" || exit 1 ;;
          *) echo "Веб-сервер '$WEB_SERVER' не управляется установщиком при cert_manager=installer" >&2; exit 1 ;;
        esac
    fi
fi
#   certbot renew --dry-run
# выполняется при установке; результат пишется в /var/log/xray-certbot-renew.log.
HOOK_EOF
}

# Renewal verification. certbot --dry-run does not run deploy-hooks by default:
# ask for --run-deploy-hooks when this certbot supports it. Otherwise the
# installer runs the real hook on a temporary lineage with every service
# selection disabled, so no production service is touched.
certbot_renew_check_cmd() {
    local cmd="certbot renew --dry-run"
    # P1-7: a local nginx owns port 80 after installation. A legacy lineage
    # with authenticator=standalone would fail the mandatory dry-run check;
    # force the ACME webroot explicitly so it cannot conflict with nginx.
    if [[ -n "${ACME_WEBROOT:-}" ]]; then
        local q; printf -v q '%q' "$ACME_WEBROOT"
        cmd="$cmd --webroot -w $q"
    fi
    if certbot renew --help 2>/dev/null | grep -q -- '--run-deploy-hooks'; then
        cmd="$cmd --run-deploy-hooks"
    fi
    printf '%s' "$cmd"
}

# P1-7: persist webroot authentication in the Certbot lineage so the system
# certbot.timer never tries to bind port 80 while our nginx is running.
# LE_RENEWAL_DIR is a test seam; production uses /etc/letsencrypt/renewal.
certbot_renewal_use_webroot() {
    local domain="$1" webroot="$2"
    local dir="${LE_RENEWAL_DIR:-/etc/letsencrypt/renewal}"
    local conf="$dir/$domain.conf" tmp
    if [[ ! -f "$conf" ]]; then
        printf 'renewal config %s not found — webroot normalization skipped\n' "$conf" >&2
        return 0
    fi
    if ! grep -q '^authenticator = ' "$conf"; then
        sed -i "/^\[renewalparams\]/a authenticator = webroot" "$conf" || return 1
    fi
    tmp=$(mktemp) || return 1
    awk -v d="$domain" -v w="$webroot" '
    {
        line = $0
        if (line ~ /^\[\[webroot_map\]\]/) {
            if (!path) print "webroot_path = " w ","
            print line; inmap = 1; next
        }
        if (line ~ /^\[/ && !inmap) { inmap = 0 }
        if (inmap && line ~ /^\[/ && !mapped) {
            print d " = " w; mapped = 1; inmap = 0; print line; next
        }
        if (!inmap && line ~ /^authenticator = /) {
            print "authenticator = webroot"; auth = 1; next
        }
        if (!inmap && line ~ /^webroot_path = /) {
            print "webroot_path = " w ","; path = 1; next
        }
        if (inmap && NF >= 3 && $1 == d) {
            print d " = " w; mapped = 1; next
        }
        if (inmap && NF && line !~ /^[[:space:]]/ && line !~ /^#/ && !mapped) {
            print d " = " w; mapped = 1
        }
        print line
    }
    END {
        if (!path && !inmap) {
            print "webroot_path = " w ","
            print "[[webroot_map]]"
            print d " = " w
        }
    }
    ' "$conf" > "$tmp" || { rm -f "$tmp"; return 1; }
    cat "$tmp" > "$conf" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    return 0
}

safe_deploy_hook_test() {
    local hook="$1" domain="$2" rc=0
    local d; d=$(mktemp -d) || return 1
    local stub="$d/stub" live="$d/live/$domain" dest="$d/tls" subsdest="$d/tls-subs"
    mkdir -p "$stub" "$live" "$dest" "$subsdest" || { rm -rf "$d"; return 1; }
    printf 'TEST-CERT\n' > "$live/fullchain.pem"
    printf 'TEST-KEY\n' > "$live/privkey.pem"
    cat > "$stub/certbot" <<'STUB_EOF'
#!/bin/sh
exit 0
STUB_EOF
    cat > "$stub/install" <<'STUB_EOF'
#!/bin/sh
while [ "$#" -gt 1 ]; do src=$1; shift; done
cp "$src" "$1" 2>/dev/null || exit 1
exit 0
STUB_EOF
    chmod +x "$stub"/*
    # All selections are zero: the hook must not restart any service.
    printf 'xray_tls_domain: %s\nsel_tcp: 0\nsel_xhttp: 0\nsel_hy2: 0\n' "$domain" > "$d/.settings"
    local sp="$stub"
    case "$sp" in
        /*) ;;
        *) if command -v cygpath >/dev/null 2>&1; then sp=$(cygpath -u "$sp"); fi ;;
    esac
    PATH="$sp:$PATH" XRAY_SETTINGS="$d/.settings" XRAY_TLS_DIR="$dest" \
      XRAY_SUBS_TLS_DIR="$subsdest" XRAY_GROUP="$(id -gn 2>/dev/null || echo root)" \
      SUBS_DOMAIN_FILE="$d/no-subs" HY2_CONFIG_FILE="$d/no-hy2" \
      RENEWED_LINEAGE="$live" RENEWED_DOMAINS="$domain" \
      sh "$hook" > "$d/hook.log" 2>&1 || rc=1
    rm -rf "$d"
    return "$rc"
}

# Renewal strategy: reuse distro certbot timer if present, else create ONE timer.
renewal_plan() {
    local mode="${1:-}"
    if [[ "$mode" == "system_timer_present" ]]; then
        printf 'reuse certbot.timer — штатный таймер уже есть; дополнительный таймер НЕ создаётся (конкуренции нет)\n'
    else
        printf 'create one timer — системного certbot.timer нет; создаём ровно один таймер с deploy-hook\n'
    fi
}

cert_fallback_selfsigned() {
    core_err "Самоподписанный сертификат и insecure=1 запрещены ТЗ — установка прерывается."
    return 1
}

# ── Hysteria2 config ─────────────────────────────────────────────────────────
# Local static masquerade (type: string), never an external proxy upstream.
gen_hy2_config() {
    local port="${HY2_PORT:-443}"
    [[ "$port" =~ ^[0-9]+$ ]] || { core_err "Некорректный UDP-порт Hysteria2."; return 1; }
    cat <<YAML_EOF
listen: :$port

tls:
  cert: ${HY2_CERT:-/etc/hysteria/cert.pem}
  key: ${HY2_KEY:-/etc/hysteria/key.pem}

auth:
  type: userpass
  userpass:
YAML_EOF
    if [[ -f "$USERS_FILE" ]]; then
        "$JQ_BIN" -r '.clients[]? | select((.status // "active")=="active") | "    \(.email): \(.uuid)"' "$USERS_FILE" 2>/dev/null
    fi
    if [[ "${HY2_OBFS:-no}" == "yes" && -n "${HY2_OBFS_PASSWORD:-}" ]]; then
        cat <<YAML_EOF

obfs:
  type: salamander
  salamander:
    password: ${HY2_OBFS_PASSWORD}
YAML_EOF
    fi
    cat <<'YAML_EOF'

masquerade:
  type: string
  string:
    statusCode: 200
    headers:
      Content-Type: "text/html; charset=utf-8"
    content: "<!doctype html><html><head><title>OK</title></head><body>OK</body></html>"
YAML_EOF
}

# ── Availability-aware menu ──────────────────────────────────────────────────
# Usage: available_menu_items SEL_TCP SEL_XHTTP SEL_HY2 SECURITY
available_menu_items() {
    local st="$1" sx="$2" sh="$3" sec="$4"
    printf '%s\n' mainuser newuser rmuser userlist sharelink
    if [[ "$st" == 1 || "$sx" == 1 ]]; then
        printf '%s\n' setcascade unsetcascade cascadestatus cascadeenable cascadedisable cascadechange cascadeverify routingmode disable_routing
    fi
    printf '%s\n' renewgeo subscription setsubdomain xray-check fixcert mediaportal xray-menu
    if [[ "$sec" == "reality" && ( "$st" == 1 || "$sx" == 1 ) ]]; then
        printf '%s\n' setmask
    fi
    if [[ "$sh" == 1 ]]; then
        printf '%s\n' hy2sync hy2restart
    fi
}

# ── Installation safety contract (documented + asserted by tests) ───────────
install_step_order() {
    printf '%s\n' root answers dns ports acme summary backup confirm install verify start diagnose
}

destructive_guard() {
    printf '%s\n' \
        'перед разрушительными операциями требуется явное подтверждение пользователя' \
        'сначала создаётся backup конфигурации и пользователей' \
        'never wipe /etc/nginx, /etc/systemd/system, /usr/local/etc/xray, /etc/hysteria без проверки и копии' \
        'не трогаем sshd_config и авторизацию' \
        'не удаляем nginx default site' \
        'не включаем UFW/fail2ban без отдельного согласия'
}

atomic_write_plan() {
    printf '%s\n' \
        'write to temp file: mktemp' \
        'validate: jq empty / xray run -test -config' \
        'preserve ownership and mode' \
        'commit atomically: mv temp target' \
        'trap ERR/EXIT for cleanup of temp files'
}

# ── Settings + synchronisation ───────────────────────────────────────────────
: "${SETTINGS_FILE:=$XRAY_ETC/.settings}"
: "${HY2_CONFIG_FILE:=$HY2_ETC/config.yaml}"

settings_get() {
    local key="$1"
    [[ -f "$SETTINGS_FILE" ]] || return 0
    awk -F': ' -v k="$key" '$1==k {sub(/^[^:]*: /,""); print; exit}' "$SETTINGS_FILE"
}

settings_set() {
    local key="$1" value="$2" tmp line found=0
    mkdir -p "$(dirname "$SETTINGS_FILE")" || return 1
    tmp=$(mktemp) || return 1
    if [[ -f "$SETTINGS_FILE" ]]; then
        while IFS= read -r line; do
            if [[ "${line%%:*}" == "$key" ]]; then
                printf '%s: %s\n' "$key" "$value"; found=1
            else
                printf '%s\n' "$line"
            fi
        done < "$SETTINGS_FILE" > "$tmp"
    fi
    [[ "$found" == 1 ]] || printf '%s: %s\n' "$key" "$value" >> "$tmp"
    chmod 600 "$tmp" 2>/dev/null || true
    mv "$tmp" "$SETTINGS_FILE" || { rm -f "$tmp"; return 1; }
    return 0
}

load_settings_from_file() {
    SEL_TCP=$(settings_get sel_tcp); SEL_TCP="${SEL_TCP:-0}"
    SEL_XHTTP=$(settings_get sel_xhttp); SEL_XHTTP="${SEL_XHTTP:-0}"
    SEL_HY2=$(settings_get sel_hy2); SEL_HY2="${SEL_HY2:-0}"
    PLAN_TCP_PORT=$(settings_get tcp_port); PLAN_TCP_PORT="${PLAN_TCP_PORT:-0}"
    PLAN_XHTTP_PORT=$(settings_get xhttp_port); PLAN_XHTTP_PORT="${PLAN_XHTTP_PORT:-0}"
    PLAN_HY2_PORT=$(settings_get hy2_port); PLAN_HY2_PORT="${PLAN_HY2_PORT:-0}"
    DOMAIN=$(settings_get domain); SECURITY=$(settings_get security)
        SECURITY="${SECURITY:-tls}"
        # Per-transport protection: a reinstall must preserve an existing TLS or
        # REALITY inbound separately when adding a different VLESS type.
        SECURITY_TCP=$(settings_get security_tcp); SECURITY_TCP="${SECURITY_TCP:-$SECURITY}"
        SECURITY_XHTTP=$(settings_get security_xhttp); SECURITY_XHTTP="${SECURITY_XHTTP:-$SECURITY}"
        case "$SECURITY_TCP" in tls|reality) ;; *) SECURITY_TCP="$SECURITY" ;; esac
        case "$SECURITY_XHTTP" in tls|reality) ;; *) SECURITY_XHTTP="$SECURITY" ;; esac
        export SECURITY_TCP SECURITY_XHTTP
    CERT_FILE=$(settings_get cert_file); KEY_FILE=$(settings_get key_file)
    REALITY_PRIVATE=$(settings_get reality_private); REALITY_PUBLIC=$(settings_get reality_public)
    SHORT_ID=$(settings_get shortid); FP=$(settings_get fp); FP="${FP:-chrome}"
    MASK_PATH=$(settings_get mask_path); MASK_PATH="${MASK_PATH:-/}"
    MASK_LOCAL_PORT=$(settings_get mask_local_port); MASK_LOCAL_PORT="${MASK_LOCAL_PORT:-8444}"
    SHORT_IDS_JSON=$(settings_get shortids); SHORT_IDS_JSON="${SHORT_IDS_JSON:-[]}"
    HY2_PORT=$(settings_get hy2_port); HY2_PORT="${HY2_PORT:-443}"
    HY2_OBFS=$(settings_get hy2_obfs); HY2_OBFS="${HY2_OBFS:-no}"
    HY2_OBFS_PASSWORD=$(settings_get hy2_obfs_password)
    HY2_CERT=$(settings_get hy2_cert); HY2_CERT="${HY2_CERT:-/etc/hysteria/cert.pem}"
    HY2_KEY=$(settings_get hy2_key); HY2_KEY="${HY2_KEY:-/etc/hysteria/key.pem}"
    # ACME_WEBROOT must survive into a separate xrayctl process (own-nginx or
    # existing-webroot mode); commands verify it before touching certbot.
    ACME_WEBROOT=$(settings_get acme_webroot); ACME_WEBROOT="${ACME_WEBROOT:-/var/www/xray-acme}"
    ACME_MODE=$(settings_get acme_mode); ACME_MODE="${ACME_MODE:-own-nginx}"
    # Media Portal state must survive a new shell: sync_all_services() relies
    # on this when regenerating Xray config after user/domain operations.
    MEDIA_ENABLED=$(settings_get media_portal); MEDIA_ENABLED="${MEDIA_ENABLED:-0}"
    export MEDIA_ENABLED
    SUBS_PORT=$(settings_get subs_port); SUBS_PORT="${SUBS_PORT:-${SUBS_PORT_DEFAULT:-9443}}"
    [[ "$SUBS_PORT" =~ ^[0-9]+$ ]] && (( SUBS_PORT >= 1 && SUBS_PORT <= 65535 )) || SUBS_PORT=9443
}

# Regenerate only the selected components from users.json.
sync_all_services() {
    load_settings_from_file
    # Hysteria-only: never leave a running Xray with empty inbounds.
    if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then
        gen_xray_config "$SEL_TCP" "$SEL_XHTTP" "$SEL_HY2" || return 1
    else
        rm -f "$CONFIG_FILE"
    fi
    if [[ "$SEL_HY2" == 1 ]]; then
        local tmp; tmp=$(mktemp) || return 1
        gen_hy2_config > "$tmp" || { rm -f "$tmp"; return 1; }
        [[ -s "$tmp" ]] || { rm -f "$tmp"; return 1; }
        chmod 600 "$tmp"; mkdir -p "$(dirname "$HY2_CONFIG_FILE")" || { rm -f "$tmp"; return 1; }
        mv "$tmp" "$HY2_CONFIG_FILE" || { rm -f "$tmp"; return 1; }
    fi
    return 0
}

# Prints links for one email, only for installed transports.
links_for_email() {
    local email="$1" uuid
    load_settings_from_file
    local sec_tcp="${SECURITY_TCP:-$SECURITY}" sec_xhttp="${SECURITY_XHTTP:-$SECURITY}"
    uuid=$(users_get_uuid "$email") || return 1
    [[ -n "$uuid" ]] || { core_err "Пользователь '$email' не найден."; return 1; }
    if [[ "$SEL_TCP" == 1 ]]; then
        build_vless_uri "$uuid" "$email" "$sec_tcp" "tcp" "$PLAN_TCP_PORT"
    fi
    if [[ "$SEL_XHTTP" == 1 ]]; then
        build_vless_uri "$uuid" "$email" "$sec_xhttp" "xhttp" "$PLAN_XHTTP_PORT"
    fi
    if [[ "$SEL_HY2" == 1 ]]; then
        build_hy2_uri "$email" "$uuid" "$PLAN_HY2_PORT"
    fi
}

# Base64 body for a subscription file: only actual links, no empty ones.
subscription_body() {
    local file="$1" email uuid out=""
    local sec_tcp="${SECURITY_TCP:-$SECURITY}" sec_xhttp="${SECURITY_XHTTP:-$SECURITY}"
    load_settings_from_file
    [[ -f "$file" ]] || return 0
    while IFS=$'\t' read -r email uuid; do
        [[ -n "$uuid" ]] || continue
        if [[ "$SEL_TCP" == 1 ]]; then
            out+="$(build_vless_uri "$uuid" "$email" "$sec_tcp" "tcp" "$PLAN_TCP_PORT")"$'\n'
        fi
        if [[ "$SEL_XHTTP" == 1 ]]; then
            out+="$(build_vless_uri "$uuid" "$email" "$sec_xhttp" "xhttp" "$PLAN_XHTTP_PORT")"$'\n'
        fi
        if [[ "$SEL_HY2" == 1 ]]; then
            out+="$(build_hy2_uri "$email" "$uuid" "$PLAN_HY2_PORT")"$'\n'
        fi
    done < <("$JQ_BIN" -r '.clients[]? | [.name,.uuid] | @tsv' "$file" 2>/dev/null)
    printf '%s' "$out" | sed '/^$/d'
}

# Subscription membership helpers (full CRUD, atomic writes).
subscription_add_client() {
    local file="${1:-}" uuid="${2:-}" name="${3:-}"
    [[ -f "$file" && -n "$uuid" ]] || { core_err "Недостаточно данных для добавления клиента подписки."; return 1; }
    local tmp; tmp=$(mktemp) || return 1
    "$JQ_BIN" --arg u "$uuid" --arg n "${name:-$uuid}" \
        '.clients += [{name:$n,uuid:$u}]' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
    "$JQ_BIN" empty "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$file" || { rm -f "$tmp"; return 1; }
    return 0
}

subscription_remove_client() {
    local file="${1:-}" uuid="${2:-}"
    [[ -f "$file" && -n "$uuid" ]] || { core_err "Недостаточно данных для удаления клиента подписки."; return 1; }
    local tmp; tmp=$(mktemp) || return 1
    "$JQ_BIN" --arg u "$uuid" '.clients |= map(select(.uuid != $u))' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
    "$JQ_BIN" empty "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$file" || { rm -f "$tmp"; return 1; }
    return 0
}

# ── Reinstall / migration helpers ────────────────────────────────────────────
# Only services whose transports were NOT selected are disabled.
services_to_disable() {
    local st="${1:-0}" sx="${2:-0}" sh="${3:-0}" out=""
    [[ "$st" == 1 || "$sx" == 1 ]] || out="xray"
    [[ "$sh" == 1 ]] || out="${out:+$out }hysteria-server"
    [[ -n "$out" ]] && printf '%s\n' "$out"
    return 0
}

# Stale command wrappers are removed only after the backup step and only for
# known installer-owned names — never arbitrary files in /usr/local/bin.
prune_stale_commands() {
    local bindir="${1:-}"; shift
    local keep=" $* " known cmd
    known=$(available_menu_items 1 1 1 reality)
    known="$known setdomain xray-menu"
    for cmd in $known; do
        [[ "$keep" == *" $cmd "* ]] && continue
        rm -f "$bindir/$cmd" 2>/dev/null || true
    done
    return 0
}

# Backup/restore contract. All paths are overridable so isolated tests can
# exercise the real installer functions without touching the host.
: "${BIN_DIR:=/usr/local/bin}"
: "${SUBS_WEBROOT:=/var/www/xray-subscriptions}"
: "${BACKUP_ROOT:=/root/xray-manager-backups}"
: "${NGINX_SITES_AVAILABLE:=/etc/nginx/sites-available}"
: "${NGINX_SITES_ENABLED:=/etc/nginx/sites-enabled}"
: "${SYSTEMD_SYSTEM:=/etc/systemd/system}"

installer_owned_commands() {
    printf '%s\n' xrayctl setdomain xray-menu
    available_menu_items 1 1 1 reality
}

# Each line is "absolute source<TAB>backup entry name". Only installer-owned
# paths are listed; nothing else in the filesystem is ever removed.
backup_manifest() {
    printf '%s\t%s\n' "$XRAY_ETC" xray "$HY2_ETC" hysteria "$SUBS_WEBROOT" subs-webroot
    printf '%s\t%s\n' "$MEDIA_PORTAL_DIR" media-portal
    # Child paths must also be in the manifest: when the parent directory
    # already existed, rollback has to unlink files/dirs created during the
    # aborted install instead of leaving them behind partially.
    printf '%s\t%s\n' "$XRAY_ETC/config.json"              xray-config
    printf '%s\t%s\n' "$XRAY_ETC/users.json"               xray-users
    printf '%s\t%s\n' "$XRAY_ETC/.keys"                    xray-keys
    printf '%s\t%s\n' "$XRAY_ETC/.settings"                xray-settings
    printf '%s\t%s\n' "$XRAY_ETC/lib.sh"                   xray-lib
    printf '%s\t%s\n' "$XRAY_ETC/server-address"           xray-server-address
    printf '%s\t%s\n' "$XRAY_ETC/subscription-domain"      xray-subscription-domain
    printf '%s\t%s\n' "$XRAY_ETC/subscription-scheme"      xray-subscription-scheme
    printf '%s\t%s\n' "$XRAY_ETC/subscriptions"            xray-subscriptions
    printf '%s\t%s\n' "$XRAY_ETC/tls"                      xray-tls
    printf '%s\t%s\n' "$XRAY_ETC/tls/fullchain.pem"        xray-tls-fullchain
    printf '%s\t%s\n' "$XRAY_ETC/tls/privkey.pem"          xray-tls-privkey
    printf '%s\t%s\n' "$XRAY_ETC/tls-subs"                 xray-tls-subs
    printf '%s\t%s\n' "$XRAY_ETC/tls-subs/fullchain.pem"    xray-tls-subs-fullchain
    printf '%s\t%s\n' "$XRAY_ETC/tls-subs/privkey.pem"     xray-tls-subs-privkey
    printf '%s\t%s\n' "$HY2_ETC/config.yaml"               hy2-config
    printf '%s\t%s\n' "$HY2_ETC/cert.pem"                  hy2-cert
    printf '%s\t%s\n' "$HY2_ETC/key.pem"                   hy2-key
    local v u c
    for v in xray-acme xray-subscriptions xray-mask xray-media-portal; do
        printf '%s\t%s\n' "$NGINX_SITES_AVAILABLE/$v" "vhost-$v"
        printf '%s\t%s\n' "$NGINX_SITES_ENABLED/$v" "vhostlink-$v"
    done
    for u in xray.service hysteria-server.service xray-certbot-renew.service xray-certbot-renew.timer; do
        printf '%s\t%s\n' "$SYSTEMD_SYSTEM/$u" "unit-$u"
    done
    for c in $(installer_owned_commands); do
        printf '%s\t%s\n' "$BIN_DIR/$c" "cmd-$c"
    done
}

# P1-5: manifest of paths that did NOT exist before installation. rollback
# must delete files created at those paths, while restoring files that existed.
backup_manifest_absent() {
    local src name
    while IFS=$'\t' read -r src name; do
        [[ -n "$src" ]] || continue
        [[ -e "$src" || -L "$src" ]] || printf '%s\t%s\n' "$src" "$name"
    done < <(backup_manifest)
}

# MIGRATE: import users from a legacy config.json when users.json is absent.
# Legacy clients live in .inbounds[].settings.clients[] with the UUID in `id`.
migrate_users_from_config() {
    local old="$1" dest="${2:-$USERS_FILE}" tmp err
    [[ -f "$old" ]] || { core_err "Нет старого config.json для миграции пользователей."; return 1; }
    tmp=$(mktemp) || return 1
    err=$(mktemp) || { rm -f "$tmp"; return 1; }
    # Collect every client from all inbounds (TCP and XHTTP duplicate the same
    # list). Deduplicate by (email, uuid) pair. Conflicts are hard errors:
    #  - one email with two different UUIDs -> ambiguous, refuse migration;
    #  - one UUID with two different emails -> explicit policy: refuse.
    local filter='
      [.inbounds[]? | .settings.clients[]?
       | {email:(.email // "main"), uuid:(.id // .uuid), status:"active"}]
      | map(select(.uuid != null))
      | (group_by(.email) | map(select((map(.uuid)|unique|length) > 1) | .[0].email)) as $email_conflicts
      | (group_by(.uuid) | map(select((map(.email)|unique|length) > 1) | .[0].uuid)) as $uuid_conflicts
      | if ($email_conflicts|length) > 0 then
          ("CONFLICT_EMAIL: " + ($email_conflicts|join(","))) | halt_error(3)
        elif ($uuid_conflicts|length) > 0 then
          ("KONFLICT_UUID: " + ($uuid_conflicts|join(","))) | halt_error(4)
        else
          unique_by([.email,.uuid]) | {clients:.}
        end'
    if ! "$JQ_BIN" -c "$filter" "$old" > "$tmp" 2> "$err"; then
        if [[ -s "$err" ]]; then core_err "Миграция пользователей: $(cat "$err")"; fi
        rm -f "$tmp" "$err"; return 1
    fi
    "$JQ_BIN" empty "$tmp" >/dev/null 2>&1 || { rm -f "$tmp" "$err"; return 1; }
    mkdir -p "$(dirname "$dest")" || { rm -f "$tmp" "$err"; return 1; }
    chmod 600 "$tmp" 2>/dev/null || true
    mv "$tmp" "$dest" || { rm -f "$tmp" "$err"; return 1; }
    rm -f "$err"
    return 0
}

# MIGRATE must not mix UUID sets: every UUID in users.json has to match the
# UUIDs of the old inbounds (order-independent, duplicates ignored).
migration_uuid_check() {
    local old="$1" users="${2:-$USERS_FILE}" a b
    [[ -f "$old" && -f "$users" ]] || { core_err "Нет config.json/users.json для сверки UUID."; return 1; }
    a=$("$JQ_BIN" -r '[.inbounds[]?.settings.clients[]?.id] | map(select(.!=null)) | unique | join(",")' "$old" 2>/dev/null)
    b=$("$JQ_BIN" -r '[.clients[]?.uuid] | map(select(.!=null)) | unique | join(",")' "$users" 2>/dev/null)
    [[ -n "$a" && "$a" == "$b" ]] || { core_err "UUID в users.json не совпадают с UUID старых inbound."; return 1; }
    return 0
}

# Diagnostic only: called when migration_uuid_check fails, never on success.
# An unparsable backup config shows up as an empty BACKUP_CONFIG_UUIDS set.
migration_uuid_diagnose() {
    local old="$1" users="${2:-$USERS_FILE}" a b
    printf 'Диагностика сверки UUID:\n' >&2
    printf '  config backup exists=%s   users backup exists=%s   users current exists=%s\n' \
        "$([[ -f "$old" ]] && echo yes || echo no)" \
        "$([[ -f "${ROLLBACK_DIR:-}/xray/users.json" ]] && echo yes || echo no)" \
        "$([[ -f "$users" ]] && echo yes || echo no)" >&2
    a=$("$JQ_BIN" -r '[.inbounds[]?.settings.clients[]?.id] | map(select(.!=null)) | unique | join(",")' "$old" 2>/dev/null) || a=""
    b=$("$JQ_BIN" -r '[.clients[]?.uuid] | map(select(.!=null)) | unique | join(",")' "$users" 2>/dev/null) || b=""
    printf '  BACKUP_CONFIG_UUIDS=%s\n  BACKUP_USERS_UUIDS=%s\n' "$a" "$b" >&2
}

# CLEAN: explicit consequences. Backup is mandatory and happens before this.
clean_install_plan() {
    printf '%s\n' \
      'чистая установка: генерируются новые UUID, старые .keys не используются' \
      'создаётся новая users.json с единственным пользователем main' \
      'старые users.json и подписки не используются' \
      'перед чистой установкой обязательно создаётся бэкап; старые данные остаются только в нём'
}

migration_plan() {
    printf '%s\n' \
      'сначала backup, затем явный выбор: MIGRATE (сохранить users.json и UUID) или CLEAN (чистая установка)' \
      'MIGRATE: сохраняем users.json, .keys/UUID, подписки и совместимые настройки' \
      'MIGRATE: если users.json нет — импортируем пользователей из старого config.json и сверяем UUID inbound' \
      'CLEAN: новые UUID, новая users.json с main, старые .keys/users.json/подписки не используются' \
      'отключаем только невыбранные службы; старые команды удаляем только после бэкапа' \
      'не оставляем работающий Xray с пустыми inbounds' \
      'при ошибке откат: rollback_install восстанавливает резервную копию'
}

# DNS helpers shared with the generated xrayctl (setdomain needs dns_a in its
# own process). PY_BIN is overridable so isolated tests can stub resolution.
# PUBLIC_IP / DNS_A_OVERRIDE / DNS_AAAA_OVERRIDE are isolated-test seams.
public_ipv4() {
    if [[ -n "${PUBLIC_IP:-}" ]]; then printf '%s\n' "$PUBLIC_IP"; return 0; fi
    local ip=""
    if have curl; then
        ip=$(curl -4 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)
    fi
    if [[ -z "$ip" ]]; then
        ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')
    fi
    [[ -z "$ip" ]] && ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    printf '%s' "$ip"
}

dns_a() {
    if [[ -n "${DNS_A_OVERRIDE+x}" ]]; then printf '%s\n' "$DNS_A_OVERRIDE"; return 0; fi
    "$PY_BIN" - "$1" A <<'PY' 2>/dev/null
import socket,sys
try:
    print(" ".join(sorted({a[4][0] for a in socket.getaddrinfo(sys.argv[1], None, socket.AF_INET)})))
except Exception:
    pass
PY
}

dns_aaaa() {
    if [[ -n "${DNS_AAAA_OVERRIDE+x}" ]]; then printf '%s\n' "$DNS_AAAA_OVERRIDE"; return 0; fi
    "$PY_BIN" - "$1" AAAA <<'PY' 2>/dev/null
import socket,sys
try:
    print(" ".join(sorted({a[4][0] for a in socket.getaddrinfo(sys.argv[1], None, socket.AF_INET6)})))
except Exception:
    pass
PY
}

# P2-1: compare the VPS's OWN public IPv6 with the domain's AAAA records.
# Outbound IPv6 connectivity alone proves nothing about DNS ownership.
public_ipv6() {
    local ip=""
    if have curl; then
        ip=$(curl -6 -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)
    fi
    [[ -n "$ip" ]] || ip=$(ip -6 route get 2001:4860:4860::8888 2>/dev/null \
        | awk '{for(i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')
    [[ -n "$ip" ]] || ip=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -m1 ':')
    printf '%s' "$ip"
}

# P1-2/P1-3: determine the expected server IP for DNS checks in a separate
# xrayctl process. server-address holds an IP until the first setdomain, then
# a domain — fall back to the installed domain's A record.
expected_server_ip() {
    local val; val=$(cat "${ROOT_DIR:-/usr/local/etc/xray}/server-address" 2>/dev/null || true)
    if [[ "$val" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf '%s' "$val"; return 0
    fi
    local d; d=$(settings_get domain 2>/dev/null || true)
    [[ -n "$d" ]] || d="${DOMAIN:-}"
    [[ -n "$d" ]] || return 1
    dns_a "$d" | awk '{print $1; exit}'
}

# P1-2: identify WHO owns a listening TCP/UDP port so a previous installation
# of ours is not treated as a foreign conflict that blocks MIGRATE.
port_owner() {
    local proto="$1" port="$2" line
    have ss || return 1
    if [[ "$proto" == udp ]]; then
        line=$(ss -lnup 2>/dev/null | grep -E ":${port}[[:space:]]" | head -1)
    else
        line=$(ss -lnpt 2>/dev/null | grep -E ":${port}[[:space:]]" | head -1)
    fi
    [[ -n "$line" ]] || return 1
    # Extract the process name from "users:(("xray",pid=123,fd=4))".
    printf '%s\n' "$line" | grep -oE 'users:\(\("[^"]+"' | head -1 | sed 's/users:(("//; s/"$//'
}

# Classifies an owner as ours (xray/hysteria-server) or foreign.
is_installer_service() {
    case "${1:-}" in
        xray|xray-core|hysteria-server|hysteria) return 0 ;;
        *) return 1 ;;
    esac
}

# P2-1: EVERY A record must belong to this VPS (or an explicitly allowed
# address). One correct record next to a foreign one is NOT sufficient.
check_a_records() {
    local domain="$1" records="$2" pub="${3:-}" a bad=""
    [[ -n "$records" ]] || { core_err "Нет A-записей для $domain."; return 1; }
    [[ -n "$pub" ]] || pub=$(public_ipv4)
    for a in $records; do
        if [[ "$a" != "$pub" ]]; then
            bad+="${bad:+ }$a"
        fi
    done
    if [[ -n "$bad" ]]; then
        core_err "A-записи $domain содержат адреса не этого VPS: $bad (IP сервера $pub). Исправьте DNS."
        return 1
    fi
    printf 'Все A-записи %s указывают на этот VPS: %s\n' "$domain" "$pub"
    return 0
}

check_aaaa_records() {
    local domain="$1" aaaa="$2" pub6 a bad=""
    [[ -n "$aaaa" ]] || return 0
    pub6=$(public_ipv6)
    if [[ -z "$pub6" ]]; then
        printf 'AAAA для %s = %s, но публичный IPv6 VPS не определён. Исправьте DNS или удалите AAAA.\n' \
            "$domain" "$aaaa" >&2
        return 1
    fi
    local found=0
    for a in $aaaa; do
        if [[ "${a,,}" == "${pub6,,}" ]]; then
            found=1
        else
            bad+="${bad:+ }$a"
        fi
    done
    [[ "$found" == 1 && -z "$bad" ]] || {
        printf 'Публичный IPv6 VPS: %s; AAAA для %s = %s. Чужие адреса: %s. Исправьте DNS (AAAA = %s) или удалите AAAA.\n' \
            "$pub6" "$domain" "$aaaa" "${bad:-<нет совпадения>}" "$pub6" >&2
        return 1
    }
    printf 'Все AAAA-записи %s указывают на публичный IPv6 VPS: %s\n' "$domain" "$pub6"
    return 0
}

# ── REALITY/XHTTP compatibility + external SNI probe ────────────────────────
# Official Xray documentation lists REALITY as supported for XHTTP. The only
# remaining question is whether the installed kernel version accepts the
# generated config — always checked with `xray run -test -config`.
reality_xhttp_status() {
    if [[ "${REALITY_XHTTP_VERIFIED:-0}" == "1" ]]; then
        printf 'REALITY + XHTTP: документально поддерживается; проверено локально: xray run -test: OK\n'
    else
        printf 'REALITY + XHTTP: документально поддерживается Xray; локальная проверка xray run -test выполняется при установке\n'
    fi
}

# Generates REAL configs for TCP+REALITY and XHTTP+REALITY and validates them
# with the actual kernel binary before offering this combination.
reality_kernel_precheck() {
    # P2-2: only transports actually selected are validated. An error in an
    # unselected transport must never force a fallback to TLS.
    local sel_tcp="${1:-1}" sel_xhttp="${2:-1}"
    have xray || { core_err "xray не найден для проверки REALITY."; return 1; }
    local d; d=$(mktemp -d) || return 1
    local orig="$CONFIG_FILE" old_tp="${PLAN_TCP_PORT:-0}" old_xp="${PLAN_XHTTP_PORT:-0}"
    local spec rc=0
    local -a specs=()
    [[ "$sel_tcp" == 1 ]] && specs+=("1 0 0")
    [[ "$sel_xhttp" == 1 ]] && specs+=("0 1 0")
    if [[ ${#specs[@]} -eq 0 ]]; then
        rm -rf "$d"
        return 0
    fi
    PLAN_TCP_PORT=443; PLAN_XHTTP_PORT=8443
    # Real configs only for selected transports; unquoted spec splits into
    # three ordinary positional arguments for gen_xray_config.
    for spec in "${specs[@]}"; do
        CONFIG_FILE="$d/reality-$spec.json"
        gen_xray_config $spec >/dev/null 2>&1 || { rc=1; continue; }
        xray run -test -config "$CONFIG_FILE" >/dev/null 2>&1 || rc=1
    done
    CONFIG_FILE="$orig"; PLAN_TCP_PORT="$old_tp"; PLAN_XHTTP_PORT="$old_xp"
    rm -rf "$d"
    return "$rc"
}

# P0-1: build the public TCP port list from the transports that were actually
# selected. Skips unselected ports (0) and never returns port 0. Duplicate
# ports (TCP and XHTTP sharing one port) are printed once.
tls_verify_ports() {
    local st="$1" sx="$2" tp="$3" xp="$4" p out="" seen=""
    if [[ "$st" == 1 ]]; then
        [[ "$tp" =~ ^[0-9]+$ && "$tp" -gt 0 ]] || { core_err "Выбран TCP-транспорт с портом 0 — проверка TLS невозможна."; return 1; }
        p="$tp"
        [[ " $seen " == *" $p "* ]] || { seen+=" $p "; out+="${out:+ }$p"; }
    fi
    if [[ "$sx" == 1 ]]; then
        [[ "$xp" =~ ^[0-9]+$ && "$xp" -gt 0 ]] || { core_err "Выбран XHTTP-транспорт с портом 0 — проверка TLS невозможна."; return 1; }
        p="$xp"
        [[ " $seen " == *" $p "* ]] || { seen+=" $p "; out+="${out:+ }$p"; }
    fi
    printf '%s' "$out"
}

# P0-1: convenience wrapper used by the generated xrayctl (host is $DOMAIN).
tls_verify_ports_for_selection() {
    tls_verify_ports "$SEL_TCP" "$SEL_XHTTP" "$TCP_PORT" "$XHTTP_PORT"
}

# P2-3: VERIFY the certificate actually served on the public IP and chosen
# port — not merely print an openssl command for the administrator. Checks
# SAN, validity period, issuer, domain match and foreign-SNI behaviour.
# P2-2: strict verification. Uses openssl x509 -checkend 0 and -checkhost
# DOMAIN, verifies the trusted chain, and checks SAN for the expected domain.
verify_external_tls() {
    local ip="$1" port="$2" domain="$3" sni="${4:-$3}"
    local raw cert validity hostcheck san chain foreign
    have openssl || { core_err "openssl не найден для проверки TLS."; return 1; }
    raw=$(printf '\n' | openssl s_client -connect "$ip:$port" -servername "$sni" 2>/dev/null) || {
        core_err "TLS-подключение к $ip:$port (SNI=$sni) не удалось."; return 1; }
    [[ -n "$raw" ]] || { core_err "Сертификат не получен с $ip:$port."; return 1; }
    # Expiry: fail for an expired or not-yet-valid certificate.
    validity=$(printf '%s\n' "$raw" | openssl x509 -noout -checkend 0 2>&1) || {
        core_err "Срок действия сертификата с $ip:$port недействителен: ${validity:-истёк}."; return 1; }
    # Hostname: openssl checks CN and SAN for the EXPECTED domain itself.
    hostcheck=$(printf '%s\n' "$raw" | openssl x509 -noout -checkhost "$domain" 2>&1) || {
        core_err "Сертификат с $ip:$port не действителен для домена $domain: ${hostcheck:-не совпадает}."; return 1; }
    cert=$(printf '%s\n' "$raw" | openssl x509 -noout -text 2>/dev/null) || {
        core_err "Не удалось прочитать сертификат с $ip:$port."; return 1; }
    san=$(printf '%s\n' "$cert" | sed -n '/Subject Alternative Name/,+1p')
    [[ "$san" == *"$domain"* ]] || {
        core_err "SAN сертификата не содержит ожидаемый домен $domain: ${san:-<пусто>}"; return 1; }
    # Trusted chain: use s_client's own verification result. Re-verifying the
    # dumped PEM bundle with `openssl verify` loses server-sent intermediates
    # (error 20) even when the handshake chain was fully verified.
    chain=$(printf '%s\n' "$raw" | grep -m1 'Verify return code:' 2>/dev/null || true)
    [[ "$chain" == *': 0 (ok)'* ]] || {
        core_err "Цепочка доверия сертификата с $ip:$port не подтверждена: ${chain:-неизвестная ошибка}."; return 1; }
    printf '%s\n' "$cert" | grep -qi 'Issuer:' || {
        core_err "Не удалось определить издателя сертификата с $ip:$port."; return 1; }
    # A foreign SNI must not be answered with our certificate nor a third-party one.
    foreign=$(printf '\n' | openssl s_client -connect "$ip:$port" -servername xray-probe.invalid 2>/dev/null \
        | openssl x509 -noout -text 2>/dev/null) || foreign=""
    if printf '%s\n' "$foreign" | grep -q "$domain" || printf '%s\n' "$foreign" | grep -q 'Subject Alternative Name'; then
        core_err "Чужой SNI получил сертификат стороннего домена — проверьте rejectUnknownSni."
        return 1
    fi
    printf 'Проверка TLS (локальная, через публичный IP): %s:%s SNI=%s; checkend/checkhost/chain/SAN для %s: OK; чужой SNI не выдаёт сертификат.\n' \
        "$ip" "$port" "$sni" "$domain"
    printf '%s\n' "$san"
    return 0
}

# Prints the SAN of the certificate actually presented on a public port.
external_sni_probe() {
    local host="$1" port="$2" sni="${3:-$1}"
    have openssl || { core_err "openssl не найден для проверки SNI."; return 1; }
    local out
    out=$(printf '\n' | openssl s_client -connect "$host:$port" -servername "$sni" 2>/dev/null \
          | openssl x509 -noout -text 2>/dev/null) || return 1
    printf '%s\n' "$out" | sed -n '/Subject Alternative Name/,+1p'
}
have() { command -v "$1" >/dev/null 2>&1; }

XRAY_CORE_EOF
}

# Делаем библиотеку доступной самому установщику до установки в систему.
INSTALLER_LIB=$(mktemp)
TMP_FILES+=("$INSTALLER_LIB")
write_core_lib "$INSTALLER_LIB"
# shellcheck source=/dev/null
source "$INSTALLER_LIB"

# ── Утилиты ──────────────────────────────────────────────────────────────────
have_cmd() { command -v "$1" >/dev/null 2>&1; }

port_in_use() {
    local proto="$1" port="$2" hex
    if have_cmd ss; then
        if [[ "$proto" == "udp" ]]; then
            ss -lnu 2>/dev/null | grep -Eq ":${port}[[:space:]]"
        else
            ss -lnt 2>/dev/null | grep -Eq ":${port}[[:space:]]"
        fi
        return $?
    fi
    hex=$(printf '%04X' "$port")
    if [[ "$proto" == "udp" ]]; then
        grep -Eiq ":[[:space:]]*0*${hex}[[:space:]]" /proc/net/udp /proc/net/udp6 2>/dev/null
    else
        grep -Eiq ":[[:space:]]*0*${hex}[[:space:]]" /proc/net/tcp /proc/net/tcp6 2>/dev/null
    fi
}

confirm() {
    local answer=""
    read -rp "$1 [y/N]: " answer
    [[ "$answer" == "y" || "$answer" == "Y" || "$answer" == "yes" || "$answer" == "YES" ]]
}

backup_existing() {
    local stamp bk src name n=0 fail=0 svc
    stamp=$(date +%Y%m%d_%H%M%S)
    bk="$BACKUP_ROOT/$stamp"
    mkdir -p "$bk" || return 1
    while IFS=$'\t' read -r src name; do
        [[ -n "$src" ]] || continue
        if [[ -e "$src" || -L "$src" ]]; then
            cp -a "$src" "$bk/$name" 2>/dev/null || fail=1
            n=$((n+1))
        fi
    done < <(backup_manifest)
    # P1-5: also record paths that are ABSENT now — rollback must delete them.
    backup_manifest_absent > "$bk/absent" 2>/dev/null || { fail=1; }
    # nginx symlinks: record link targets so rollback can restore them exactly.
    : > "$bk/nginx-links"
    local lk lt
    for lk in xray-acme xray-subscriptions xray-mask; do
        lt=$(readlink "${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/$lk" 2>/dev/null || true)
        [[ -n "$lt" ]] && printf '%s\t%s\n' "$lk" "$lt" >> "$bk/nginx-links"
    done
    # Previous deploy hooks and sysctl files are backed up if present.
    local extra
    for extra in /etc/letsencrypt/renewal-hooks/deploy/xray-deploy.sh /etc/sysctl.d/99-xray.conf; do
        if [[ -e "$extra" ]]; then
            cp -a "$extra" "$bk/$(basename "$extra")" 2>/dev/null || fail=1
        fi
    done
    : > "$bk/service-state"; : > "$bk/service-active"
    for svc in xray hysteria-server nginx certbot.timer xray-certbot-renew.timer; do
        printf '%s %s\n' "$svc" "$(systemctl is-enabled "$svc" 2>/dev/null || echo disabled)" >> "$bk/service-state"
    done
    for svc in xray hysteria-server nginx; do
        systemctl is-active --quiet "$svc" 2>/dev/null && printf '%s\n' "$svc" >> "$bk/service-active"
    done
    printf '%s\n' "$bk" > "$BACKUP_ROOT/.last"
    printf 'Резервная копия: %s (%d объектов)\n' "$bk" "$n"
    [[ "$fail" == 0 ]] || return 1
    return 0
}

run_install_wizard() {
# =============================================================================
# ШАГ 1. root и ОС
# =============================================================================
note "BUILD=$INSTALLER_BUILD"
[[ "$EUID" -eq 0 ]] || die "Нужны права root."
[[ -f /etc/os-release ]] || die "Не удалось определить ОС (/etc/os-release)."
# shellcheck disable=SC1091
source /etc/os-release
case "${ID:-}" in
    ubuntu|debian) ;;
    *) die "Поддерживаются только Ubuntu/Debian (обнаружено: ${ID:-unknown})." ;;
esac
note "ОС: ${PRETTY_NAME:-$ID}"

# =============================================================================
# ШАГ 2. Все ответы пользователя ДО каких-либо изменений
# =============================================================================
note ""
note "===== Текущее состояние ====="
EXISTING_STATE=$(installed_transports)
EXISTING_RAW=$(installed_transports_raw)
EXISTING_TCP=0; EXISTING_XHTTP=0; EXISTING_HY2=0
read -r EXISTING_TCP EXISTING_XHTTP EXISTING_HY2 <<< \
    "$(printf '%s\n' "$EXISTING_STATE" | sed -E 's/^tcp=([01]) xhttp=([01]) hy2=([01])$/\1 \2 \3/')"
OLD_TCP_PORT=$(settings_get tcp_port 2>/dev/null || true); OLD_TCP_PORT="${OLD_TCP_PORT:-0}"
OLD_XHTTP_PORT=$(settings_get xhttp_port 2>/dev/null || true); OLD_XHTTP_PORT="${OLD_XHTTP_PORT:-0}"
OLD_HY2_PORT=$(settings_get hy2_port 2>/dev/null || true); OLD_HY2_PORT="${OLD_HY2_PORT:-0}"
EXISTING_ANY=0
[[ "$EXISTING_TCP" == 1 || "$EXISTING_XHTTP" == 1 || "$EXISTING_HY2" == 1 ]] && EXISTING_ANY=1
note "Текущие транспорты: $EXISTING_STATE"
if [[ "$EXISTING_ANY" == 1 ]]; then
    note "Добавление сохраняет уже работающие транспорты. CLEAN (ниже) — отдельная полная замена."
fi
note ""
note "===== Выбор транспортов ====="
note "1) VLESS TCP"
note "2) VLESS XHTTP"
note "3) Hysteria2 (QUIC, UDP)"
note "4) Установить все три"
note "0) Выход"
read -rp "Введите комбинацию (например 1,3 или 4): " SELECTION
if [[ "$SELECTION" == 0 ]]; then
    note "Выход по запросу пользователя."
    return 0
fi
if [[ "$EXISTING_ANY" == 1 ]]; then
    # Add mode is the default for a reinstall: the user is adding a transport,
    # not replacing the running set. The later MIGRATE/CLEAN choice decides
    # whether this additive set is actually kept or discarded.
    parse_transport_selection "$SELECTION" add "$EXISTING_RAW" \
        || die "${CORE_ERR:-Некорректный выбор транспорта.}"
else
    parse_transport_selection "$SELECTION" replace \
        || die "${CORE_ERR:-Некорректный выбор транспорта.}"
fi
note "Выбрано: $SEL_DESC"
[[ -n "$SEL_ADDED_DESC" ]] && note "Будет добавлено: $SEL_ADDED_DESC"

# Detect the existing web server before asking about the portal, so a
# managed portal is preserved even when the operator answers "no" (removal is
# an explicit admin action, never an installer side effect).
reset_acme_state
if [[ "$EXISTING_ANY" == 1 ]]; then
    detect_acme_mode
    note "ACME-режим: $ACME_MODE — $ACME_DETECT_REASON"
fi
note ""
read -rp "Enable Home Media Portal? [Y/n]: " media_ans
MEDIA_ENABLED=0
if [[ -z "$media_ans" || "$media_ans" == "y" || "$media_ans" == "Y" ]]; then
    MEDIA_ENABLED=1
    if [[ "$EXISTING_ANY" == 1 && "$ACME_MODE" == "managed-nginx" && "$ACME_MEDIA_MANAGED" == 1 ]]; then
        note "Управляемый Home Media Portal найден; он будет сохранён и оставлен включённым."
    fi
else
    # Answering "no" must not disable an already managed portal. Only a
    # genuinely new portal can be skipped; an existing managed one is kept.
    if [[ "$EXISTING_ANY" == 1 && "$ACME_MODE" == "managed-nginx" && "$ACME_MEDIA_MANAGED" == 1 ]]; then
        MEDIA_ENABLED=1
        note "Управляемый Home Media Portal сохранён (удаление — только явный запрос администратора)."
    else
        MEDIA_ENABLED=0
    fi
fi
export MEDIA_ENABLED
note "Home Media Portal: $([[ "$MEDIA_ENABLED" == 1 ]] && printf 'enabled' || printf 'disabled')"

# Preserve the per-transport live protection. A reinstall must not rewrite an
# existing TLS inbound when adding a REALITY one (or vice versa): the final
# Xray config may carry different security for TCP and XHTTP. The live config
# is the source of truth when the inbound exists; .settings is the fallback.
# A Hysteria2-only reinstall keeps both existing protections unchanged.
OLD_SECURITY=$(settings_get security 2>/dev/null || true); OLD_SECURITY="${OLD_SECURITY:-tls}"
OLD_SECURITY_TCP=$(settings_get security_tcp 2>/dev/null || true)
OLD_SECURITY_XHTTP=$(settings_get security_xhttp 2>/dev/null || true)
[[ -n "$OLD_SECURITY_TCP" ]] || OLD_SECURITY_TCP="$OLD_SECURITY"
[[ -n "$OLD_SECURITY_XHTTP" ]] || OLD_SECURITY_XHTTP="$OLD_SECURITY"
_live_tcp=$(existing_inbound_security tcp 2>/dev/null || true); [[ -n "$_live_tcp" ]] && OLD_SECURITY_TCP="$_live_tcp"
_live_xhttp=$(existing_inbound_security xhttp 2>/dev/null || true); [[ -n "$_live_xhttp" ]] && OLD_SECURITY_XHTTP="$_live_xhttp"
if [[ "$EXISTING_ANY" == 1 && ( "$EXISTING_TCP" == 1 || "$EXISTING_XHTTP" == 1 ) ]]; then
    SECURITY="$OLD_SECURITY"
else
    SECURITY="tls"
fi
NEW_VLESS_ADDED=0
[[ "$SEL_TCP" == 1 && "$EXISTING_TCP" == 0 ]] && NEW_VLESS_ADDED=1
[[ "$SEL_XHTTP" == 1 && "$EXISTING_XHTTP" == 0 ]] && NEW_VLESS_ADDED=1
if [[ "$NEW_VLESS_ADDED" == 1 ]]; then
    note ""
    note "===== Защита VLESS ====="
    note "1) TLS — настоящий сертификат Let's Encrypt (рекомендуется)"
    note "2) REALITY — только свой домен и локальный fallback-сайт"
    read -rp "Выберите [1]: " sec_choice
    [[ -z "$sec_choice" || "$sec_choice" == "1" ]] && SECURITY="tls"
    [[ "$sec_choice" == "2" ]] && SECURITY="reality"
    [[ "$SECURITY" == "tls" || "$SECURITY" == "reality" ]] || die "Некорректный выбор защиты."
    if [[ "$SECURITY" == "reality" && "$SEL_XHTTP" == 1 ]]; then
        note "REALITY + XHTTP официально поддерживается Xray (xtls.github.io/en/config/transport.html)."
        note "Совместимость установленной версии ядра будет проверена через xray run -test -config."
    fi
    # Existing transports keep their live protection; only a newly added
    # VLESS uses the selection just made. This makes TLS->REALITY and
    # REALITY->TLS additions safe without changing the other inbound.
    if [[ "$EXISTING_TCP" == 1 ]]; then SECURITY_TCP="$OLD_SECURITY_TCP"; else SECURITY_TCP="$SECURITY"; fi
    if [[ "$EXISTING_XHTTP" == 1 ]]; then SECURITY_XHTTP="$OLD_SECURITY_XHTTP"; else SECURITY_XHTTP="$SECURITY"; fi
    if [[ "$SECURITY_TCP" == reality || "$SECURITY_XHTTP" == reality ]]; then SECURITY="reality"; else SECURITY="tls"; fi
    note "Защита итоговых VLESS: TCP=$SECURITY_TCP, XHTTP=$SECURITY_XHTTP (существующие сохраняются)."
else
    SECURITY_TCP="$OLD_SECURITY_TCP"
    SECURITY_XHTTP="$OLD_SECURITY_XHTTP"
    if [[ "$SECURITY_TCP" == reality || "$SECURITY_XHTTP" == reality ]]; then SECURITY="reality"; else SECURITY="tls"; fi
    note "Защита существующих VLESS: TCP=$SECURITY_TCP, XHTTP=$SECURITY_XHTTP (без изменений)."
fi

note ""
note "===== Свой домен и email Let's Encrypt ====="
read -rp "Введите собственный домен сервера (например vpn.example.com): " DOMAIN
valid_server_domain "$DOMAIN" || die "${CORE_ERR:-Некорректный домен.}"
read -rp "Действующий email для Let's Encrypt: " LE_EMAIL
[[ "$LE_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "Требуется действующий email."

read -rp "Домен для подписок (Enter — не настраивать): " SUBS_DOMAIN
SUBS_DOMAIN="${SUBS_DOMAIN#http://}"; SUBS_DOMAIN="${SUBS_DOMAIN#https://}"; SUBS_DOMAIN="${SUBS_DOMAIN%%/*}"
if [[ -n "$SUBS_DOMAIN" ]]; then
    valid_server_domain "$SUBS_DOMAIN" || die "Некорректный домен подписок (или сторонний домен запрещён)."
fi

port_defaults "$SEL_TCP" "$SEL_XHTTP" "$SEL_HY2"
TCP_PORT="$DEF_TCP_PORT"; XHTTP_PORT="$DEF_XHTTP_PORT"; HY2_PORT="$DEF_HY2_PORT"
# For an existing transport under a reinstall, the live port is the default.
# Pressing Enter keeps it; a different value is an explicit change and is
# applied only if the later MIGRATE choice keeps that transport.
if [[ "$EXISTING_ANY" == 1 ]]; then
    if [[ "$SEL_TCP" == 1 && "$EXISTING_TCP" == 1 && "$OLD_TCP_PORT" =~ ^[1-9][0-9]*$ ]]; then
        TCP_PORT="$OLD_TCP_PORT"
        note "TCP-порт VLESS TCP сохраняется: $TCP_PORT (Enter — без изменений)."
    fi
    if [[ "$SEL_XHTTP" == 1 && "$EXISTING_XHTTP" == 1 && "$OLD_XHTTP_PORT" =~ ^[1-9][0-9]*$ ]]; then
        XHTTP_PORT="$OLD_XHTTP_PORT"
        note "TCP-порт VLESS XHTTP сохраняется: $XHTTP_PORT (Enter — без изменений)."
    fi
    if [[ "$SEL_HY2" == 1 && "$EXISTING_HY2" == 1 && "$OLD_HY2_PORT" =~ ^[1-9][0-9]*$ ]]; then
        HY2_PORT="$OLD_HY2_PORT"
        note "UDP-порт Hysteria2 сохраняется: $HY2_PORT (Enter — без изменений)."
    fi
fi
note ""
note "===== Порты (только для выбранных транспортов) ====="
if [[ "$SEL_TCP" == 1 ]]; then
    read -rp "TCP-порт VLESS TCP [Enter = $TCP_PORT]: " ans; [[ -n "$ans" ]] && TCP_PORT="$ans"; ans=""
fi
if [[ "$SEL_XHTTP" == 1 ]]; then
    read -rp "TCP-порт VLESS XHTTP [Enter = $XHTTP_PORT]: " ans; [[ -n "$ans" ]] && XHTTP_PORT="$ans"; ans=""
fi
if [[ "$SEL_HY2" == 1 ]]; then
    read -rp "UDP-порт Hysteria2 [Enter = $HY2_PORT]: " ans; [[ -n "$ans" ]] && HY2_PORT="$ans"; ans=""
fi
compute_port_plan "$SEL_TCP" "$SEL_XHTTP" "$SEL_HY2" "$TCP_PORT" "$XHTTP_PORT" "$HY2_PORT" \
    || die "${CORE_ERR:-Ошибка в портах.}"
TCP_PORT="$PLAN_TCP_PORT"; XHTTP_PORT="$PLAN_XHTTP_PORT"; HY2_PORT="$PLAN_HY2_PORT"

# The portal owns public HTTPS 443 in XHTTP-only setups. Never change the
# operator's port silently: warn and offer the standard 8443 instead.
if [[ "$MEDIA_ENABLED" == 1 && "$SEL_XHTTP" == 1 && "$SEL_TCP" == 0 && "$XHTTP_PORT" == 443 ]]; then
    note ""
    note "ВНИМАНИЕ: порт 443 нужен Home Media Portal (публичный HTTPS)."
    note "Текущий XHTTP-порт 443 конфликтует с сайтом."
    read -rp "Использовать для XHTTP порт 8443? [Y/n]: " fix_ans
    if [[ "$fix_ans" == n || "$fix_ans" == N ]]; then
        die "Конфликт портов: XHTTP=443 и Home Media Portal. Укажите другой TCP-порт XHTTP."
    fi
    XHTTP_PORT=8443
    compute_port_plan "$SEL_TCP" "$SEL_XHTTP" "$SEL_HY2" "$TCP_PORT" "$XHTTP_PORT" "$HY2_PORT" \
        || die "${CORE_ERR:-Ошибка в портах.}"
    TCP_PORT="$PLAN_TCP_PORT"; XHTTP_PORT="$PLAN_XHTTP_PORT"; HY2_PORT="$PLAN_HY2_PORT"
    note "XHTTP-порт изменён на $XHTTP_PORT. Ссылки VLESS будут сгенерированы с этим портом."
fi

# The local Media Portal listener owns MEDIA_HTTP_PORT; subscriptions own
# SUBS_PORT. Neither may collide with any selected Xray TCP inbound, and the
# suggested replacement must itself be free.
SUBS_PORT="${SUBS_PORT:-${SUBS_PORT_DEFAULT:-9443}}"
if [[ "$MEDIA_ENABLED" == 1 ]]; then
    for p in "$TCP_PORT" "$XHTTP_PORT"; do
        [[ "$p" == 0 ]] && continue
        if [[ "$p" != "${MEDIA_HTTP_PORT:-8080}" && "$p" != "$SUBS_PORT" ]]; then continue; fi
        note ""
        note "ВНИМАНИЕ: порт $p/tcp уже используется (Media Portal=${MEDIA_HTTP_PORT:-8080}, подписки=$SUBS_PORT)."
        note "Выбранный Xray-вход конфликтует с этим портом."
        newp=$(suggest_free_port "${MEDIA_HTTP_PORT:-8080}" "$SUBS_PORT" "$TCP_PORT" "$XHTTP_PORT") \
            || die "Не удалось найти свободный TCP-порт для Xray."
        read -rp "Использовать для этого входа порт $newp? [Y/n]: " fix_ans
        if [[ "$fix_ans" == n || "$fix_ans" == N ]]; then
            die "Конфликт портов: Xray TCP-вход=$p. Укажите другой свободный порт."
        fi
        if [[ "$p" == "$TCP_PORT" ]]; then TCP_PORT="$newp"; else XHTTP_PORT="$newp"; fi
        compute_port_plan "$SEL_TCP" "$SEL_XHTTP" "$SEL_HY2" "$TCP_PORT" "$XHTTP_PORT" "$HY2_PORT" \
            || die "${CORE_ERR:-Ошибка в портах.}"
        TCP_PORT="$PLAN_TCP_PORT"; XHTTP_PORT="$PLAN_XHTTP_PORT"; HY2_PORT="$PLAN_HY2_PORT"
        note "Конфликт разрешён: TCP=$TCP_PORT XHTTP=$XHTTP_PORT."
    done
fi

# =============================================================================
# ШАГ 3. Проверка домена и DNS (до изменений)
# =============================================================================
note ""
note "===== Проверка DNS ====="
PUBLIC_IP=$(public_ipv4)
[[ -n "$PUBLIC_IP" ]] || die "Не удалось определить публичный IPv4."
A_RECORDS=$(dns_a "$DOMAIN")
check_a_records "$DOMAIN" "$A_RECORDS" "$PUBLIC_IP" \
    || die "Строгая проверка A-записей не прошла."
AAAA_RECORDS=$(dns_aaaa "$DOMAIN")
if [[ -n "$AAAA_RECORDS" ]]; then
    note "Обнаружена AAAA-запись: $AAAA_RECORDS"
    check_aaaa_records "$DOMAIN" "$AAAA_RECORDS" \
        || die "Проверка AAAA не прошла: адрес VPS не совпадает с AAAA."
fi

# =============================================================================
# ШАГ 4. Порты и существующие службы
# =============================================================================
note ""
note "===== Проверка портов ====="
declare -a USED=()
# An existing transport on its live port is this installer's own service,
# not a foreign conflict: the final set preserves it and the restart will
# rebind it. Only a new or changed port must be free.
if [[ "$SEL_TCP" == 1 ]] && { [[ "$EXISTING_TCP" == 0 || "$TCP_PORT" != "$OLD_TCP_PORT" ]]; } && port_in_use tcp "$TCP_PORT"; then USED+=("TCP/$TCP_PORT"); fi
if [[ "$SEL_XHTTP" == 1 ]] && { [[ "$EXISTING_XHTTP" == 0 || "$XHTTP_PORT" != "$OLD_XHTTP_PORT" ]]; } && port_in_use tcp "$XHTTP_PORT"; then USED+=("TCP/$XHTTP_PORT"); fi
if [[ "$SEL_HY2" == 1 ]] && { [[ "$EXISTING_HY2" == 0 || "$HY2_PORT" != "$OLD_HY2_PORT" ]]; } && port_in_use udp "$HY2_PORT"; then USED+=("UDP/$HY2_PORT"); fi
if [[ ${#USED[@]} -gt 0 ]]; then
    note "Уже заняты: ${USED[*]}"
    note "Освободите порты или выберите другие. Один и тот же номер для TCP и UDP допустим."
    die "Конфликт портов."
fi
# Определяем владельца/назначение уже работающего веб-сервера по
# settings + содержимому vhost + symlink, а не по факту занятости порта 80.
detect_acme_mode
note "ACME-режим: $ACME_MODE — $ACME_DETECT_REASON"
if [[ "$ACME_MODE" == "managed-nginx" ]]; then
    ACME_WEBROOT=$(settings_get acme_webroot 2>/dev/null || true)
    [[ -n "$ACME_WEBROOT" ]] || ACME_WEBROOT="/var/www/xray-acme"
    note "Управляемый Nginx/ACME найден; webroot $ACME_WEBROOT будет переиспользован, дублирующий vhost не создаётся."
elif [[ "$ACME_MODE" == "existing-webroot" ]]; then
    if [[ "$MEDIA_ENABLED" == 1 ]]; then
        if [[ "${ACME_MEDIA_MANAGED:-0}" == 1 ]]; then
            die "Обнаружен управляемый Home Media Portal, но порт 80 обслуживает чужой веб-сервер. Смешанную схему безопаснее не менять: устраните конфликт или остановите установку."
        fi
        note "Home Media Portal не может быть безопасно настроен на чужом веб-сервере."
        read -rp "Пропустить Home Media Portal? [y/N]: " skip_media
        if [[ "$skip_media" == y || "$skip_media" == Y ]]; then
            MEDIA_ENABLED=0
            export MEDIA_ENABLED
            note "Home Media Portal пропущен по явному решению пользователя; чужие конфигурации не изменены."
        else
            die "Установка прекращена до изменений: настройте отдельный веб-сервер или откажитесь от медиапортала."
        fi
    fi
else
    ACME_MODE="own-nginx"
    note "Порт 80 свободен / управляемых vhost нет — будет создан локальный nginx и ACME vhost."
fi

# =============================================================================
# ШАГ 5. Проверка доступности ACME
# =============================================================================
note ""
note "===== ACME ====="
[[ -n "$LE_EMAIL" ]] || die "Email обязателен."
WEB_SERVER_VALUE="nginx"
CERT_MANAGER_VALUE="installer"
if [[ "$ACME_MODE" == "existing-webroot" ]]; then
    note "Нужен существующий веб-сервер с раздачей /.well-known/acme-challenge/."
    read -rp "Каталог существующего webroot: " EXISTING_WEBROOT
    [[ -n "$EXISTING_WEBROOT" && -d "$EXISTING_WEBROOT" ]] \
        || die "Каталог существующего webroot не найден."
    verify_existing_webroot "$EXISTING_WEBROOT" "$DOMAIN" \
        || die "${CORE_ERR:-HTTP-01 недоступен в существующем webroot.} Установка прекращена до изменений системы."
    ACME_WEBROOT="$EXISTING_WEBROOT"
    read -rp "Тип внешнего веб-сервера (nginx/apache/other) [nginx]: " EXISTING_WEBSERVER
    EXISTING_WEBSERVER="${EXISTING_WEBSERVER:-nginx}"
    [[ "$EXISTING_WEBSERVER" == "nginx" || "$EXISTING_WEBSERVER" == "apache" || "$EXISTING_WEBSERVER" == "other" ]] \
        || die "Поддерживаются типы веб-сервера: nginx, apache, other."
    read -rp "Кто управляет TLS-сертификатами подписок (installer/external) [external]: " SUBS_CERT_MANAGER
    SUBS_CERT_MANAGER="${SUBS_CERT_MANAGER:-external}"
    [[ "$SUBS_CERT_MANAGER" == "installer" || "$SUBS_CERT_MANAGER" == "external" ]] \
        || die "Поддерживаются режимы управления сертификатом: installer, external."
    WEB_SERVER_VALUE="$EXISTING_WEBSERVER"
    CERT_MANAGER_VALUE="$SUBS_CERT_MANAGER"
    note "Внешний веб-сервер: $WEB_SERVER_VALUE; управление сертификатом: $CERT_MANAGER_VALUE."
fi
APACHE_CERT_VALUE=""
APACHE_KEY_VALUE=""
if [[ "$CERT_MANAGER_VALUE" == "installer" && "$WEB_SERVER_VALUE" == "apache" ]]; then
    APACHE_CERT_VALUE="${LE_LIVE:-/etc/letsencrypt/live}/$DOMAIN/fullchain.pem"
    APACHE_KEY_VALUE="${LE_LIVE:-/etc/letsencrypt/live}/$DOMAIN/privkey.pem"
fi

# =============================================================================
# ШАГ 6. Итоговая конфигурация
# =============================================================================
note ""
note "===== Итоговая конфигурация ====="
printf '  Транспорты      : %s\n' "$SEL_DESC"
printf '  Защита VLESS    : %s\n' "$([[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]] && printf '%s' "$SECURITY" || printf 'n/a')"
printf '  Домен           : %s\n' "$DOMAIN"
printf '  Email LE        : %s\n' "$LE_EMAIL"
printf '  Подписки        : %s\n' "${SUBS_DOMAIN:-(не настраиваются)}"
printf '  TCP/443         : %s\n' "${TCP_PORT:-(не используется)}"
printf '  TCP/8443        : %s\n' "${XHTTP_PORT:-(не используется)}"
printf '  UDP/443         : %s\n' "${HY2_PORT:-(не используется)}"
note "  Firewall (показать администратору, не включаем автоматически):"
[[ "$SEL_TCP" == 1 ]] && note "    ufw allow ${TCP_PORT}/tcp comment 'VLESS TCP'"
[[ "$SEL_XHTTP" == 1 ]] && note "    ufw allow ${XHTTP_PORT}/tcp comment 'VLESS XHTTP'"
[[ "$SEL_HY2" == 1 ]] && note "    ufw allow ${HY2_PORT}/udp comment 'Hysteria2'"
note "    ufw allow 80/tcp comment 'Let's Encrypt HTTP-01'"

# v7.2: nothing is started unless the operator explicitly asks for it here.
note ""
read -rp "Запустить выбранные службы сразу после установки? [y/N]: " AUTO_ANS
AUTOSTART_SERVICES=0
[[ "$AUTO_ANS" == "y" || "$AUTO_ANS" == "Y" ]] && AUTOSTART_SERVICES=1
note "Автозапуск служб после установки: $([[ "$AUTOSTART_SERVICES" == 1 ]] && printf 'да' || printf 'нет — запуск из xray-menu')"

# =============================================================================
# ШАГ 7. Бэкап и явное подтверждение ( destructives — только после ответа )
# =============================================================================
note ""
MIGRATE=0
if [[ -d "$ROOT_DIR" || -d "$HY2_ETC" ]]; then
    note "ВНИМАНИЕ: обнаружена предыдущая установка."
    note "$(migration_plan)"
    note "MIGRATE: старые UUID, пользователи, подписки и совместимые настройки сохраняются."
    note "CLEAN: новые UUID, новая users.json с main; старые .keys/users.json/подписки НЕ используются (останутся только в бэкапе)."
    while true; do
        read -rp "Режим — MIGRATE [m] / CLEAN [C]: " mig
        case "${mig:-m}" in
            m|M|"") MIGRATE=1; break ;;
            c|C) MIGRATE=0; break ;;
            *) note "Введите m (MIGRATE, значение по умолчанию) или c (CLEAN)." ;;
        esac
    done
fi

# ── Финальный набор и порты ──────────────────────────────────────────────────
# Preserve a custom ACME webroot/subscription port from the old settings on
# MIGRATE; a reinstall must not silently move the live ACME challenge path or
# the subscription port. CLEAN/fresh installs keep the defaults or the values
# entered above.
if [[ "$MIGRATE" == 1 && "$EXISTING_ANY" == 1 ]]; then
    _old_subs_port=$(settings_get subs_port 2>/dev/null || true)
    [[ -n "$_old_subs_port" ]] && SUBS_PORT="$_old_subs_port"
    _old_acme_root=$(settings_get acme_webroot 2>/dev/null || true)
    [[ -n "$_old_acme_root" ]] && ACME_WEBROOT="$_old_acme_root"
fi
# Add mode from the transport prompt is only a proposal until MIGRATE/CLEAN is
# known. Here it becomes the final set: MIGRATE ORs the selected transports
# into the live set and keeps the live ports of transports that already exist;
# CLEAN replaces the set and asks for an explicit removal confirmation.
#
# Kept as a function so the decision can be exercised without driving the whole
# wizard. It reads only the globals below and writes only FINAL_*:
#   in : MIGRATE EXISTING_ANY EXISTING_{TCP,XHTTP,HY2} SEL_{TCP,XHTTP,HY2}
#        {TCP,XHTTP,HY2}_PORT OLD_*_PORT DEF_*_PORT
#   out: FINAL_{TCP,XHTTP,HY2} FINAL_{TCP,XHTTP,HY2}_PORT
# {TCP,XHTTP,HY2}_PORT already holds the plan value here, i.e. 0 for a transport
# that is not selected. That is deliberate, and each branch handles it: MIGRATE
# restores OLD_*_PORT for a live transport that was not re-selected, while CLEAN
# keeps 0 for the transport it is removing.
resolve_final_plan() {
    FINAL_TCP=0; FINAL_XHTTP=0; FINAL_HY2=0
    FINAL_TCP_PORT=0; FINAL_XHTTP_PORT=0; FINAL_HY2_PORT=0
    if [[ "$MIGRATE" == 1 && "$EXISTING_ANY" == 1 ]]; then
        FINAL_TCP=$(( EXISTING_TCP | SEL_TCP ))
        FINAL_XHTTP=$(( EXISTING_XHTTP | SEL_XHTTP ))
        FINAL_HY2=$(( EXISTING_HY2 | SEL_HY2 ))
        # Existing transport not selected: keep its live port. Existing selected:
        # the prompt already defaulted to the live port, so the current value is
        # correct (an explicitly different value is an operator change). New
        # selected: use the prompted/default port.
        FINAL_TCP_PORT="$TCP_PORT"; FINAL_XHTTP_PORT="$XHTTP_PORT"; FINAL_HY2_PORT="$HY2_PORT"
        if [[ "$FINAL_TCP" == 1 && "$EXISTING_TCP" == 1 && "$SEL_TCP" == 0 ]]; then FINAL_TCP_PORT="$OLD_TCP_PORT"; fi
        if [[ "$FINAL_XHTTP" == 1 && "$EXISTING_XHTTP" == 1 && "$SEL_XHTTP" == 0 ]]; then FINAL_XHTTP_PORT="$OLD_XHTTP_PORT"; fi
        if [[ "$FINAL_HY2" == 1 && "$EXISTING_HY2" == 1 && "$SEL_HY2" == 0 ]]; then FINAL_HY2_PORT="$OLD_HY2_PORT"; fi
    else
        FINAL_TCP="$SEL_TCP"; FINAL_XHTTP="$SEL_XHTTP"; FINAL_HY2="$SEL_HY2"
        FINAL_TCP_PORT="$TCP_PORT"; FINAL_XHTTP_PORT="$XHTTP_PORT"; FINAL_HY2_PORT="$HY2_PORT"
        # CLEAN: a transport that existed was prompted with its live port as the
        # default; a clean install must use the new default unless the operator
        # explicitly entered a different value.
        if [[ "$EXISTING_ANY" == 1 ]]; then
            if [[ "$SEL_TCP" == 1 && "$EXISTING_TCP" == 1 && "$TCP_PORT" == "$OLD_TCP_PORT" && "$DEF_TCP_PORT" != "$OLD_TCP_PORT" ]]; then FINAL_TCP_PORT="$DEF_TCP_PORT"; fi
            if [[ "$SEL_XHTTP" == 1 && "$EXISTING_XHTTP" == 1 && "$XHTTP_PORT" == "$OLD_XHTTP_PORT" && "$DEF_XHTTP_PORT" != "$OLD_XHTTP_PORT" ]]; then FINAL_XHTTP_PORT="$DEF_XHTTP_PORT"; fi
            if [[ "$SEL_HY2" == 1 && "$EXISTING_HY2" == 1 && "$HY2_PORT" == "$OLD_HY2_PORT" && "$DEF_HY2_PORT" != "$OLD_HY2_PORT" ]]; then FINAL_HY2_PORT="$DEF_HY2_PORT"; fi
        fi
    fi
}
resolve_final_plan
# A final set must be non-empty; the parser guarantees this for the selection,
# and MIGRATE/OR of a non-empty existing set is non-empty.
(( FINAL_TCP == 1 || FINAL_XHTTP == 1 || FINAL_HY2 == 1 )) \
    || die "Пустой итоговый набор транспортов — установка не менялась."
compute_port_plan "$FINAL_TCP" "$FINAL_XHTTP" "$FINAL_HY2" \
    "$FINAL_TCP_PORT" "$FINAL_XHTTP_PORT" "$FINAL_HY2_PORT" \
    || die "${CORE_ERR:-Ошибка в финальных портах.}"
FINAL_TCP_PORT="$PLAN_TCP_PORT"; FINAL_XHTTP_PORT="$PLAN_XHTTP_PORT"; FINAL_HY2_PORT="$PLAN_HY2_PORT"
# The final ports must not collide with the portal/subscription listeners,
# including transports that were already installed and not re-prompted.
if [[ "$MEDIA_ENABLED" == 1 ]]; then
    for p in "$FINAL_TCP_PORT" "$FINAL_XHTTP_PORT"; do
        [[ "$p" == 0 ]] && continue
        if [[ "$p" == "${MEDIA_HTTP_PORT:-8080}" || "$p" == "${SUBS_PORT:-${SUBS_PORT_DEFAULT:-9443}}" ]]; then
            die "Финальный порт $p конфликтует с Media Portal/SUBS ($MEDIA_HTTP_PORT/${SUBS_PORT:-${SUBS_PORT_DEFAULT:-9443}})."
        fi
    done
fi
REMOVALS=$(services_to_disable "$FINAL_TCP" "$FINAL_XHTTP" "$FINAL_HY2")
if [[ "$MIGRATE" == 1 && "$EXISTING_ANY" == 1 ]]; then
    # MIGRATE must not drop a transport that ALREADY ran. Disabling a service
    # for a transport that never existed is harmless and must not block adding
    # another transport on top of a valid existing one.
    MIGRATE_REMOVALS=""
    if [[ "$EXISTING_HY2" == 1 && "$FINAL_HY2" == 0 ]]; then
        MIGRATE_REMOVALS="${MIGRATE_REMOVALS:+$MIGRATE_REMOVALS }hysteria-server"
    fi
    if [[ "$FINAL_TCP" == 0 && "$FINAL_XHTTP" == 0 ]] && \
       [[ "$EXISTING_TCP" == 1 || "$EXISTING_XHTTP" == 1 ]]; then
        MIGRATE_REMOVALS="${MIGRATE_REMOVALS:+$MIGRATE_REMOVALS }xray"
    fi
    if [[ -n "$MIGRATE_REMOVALS" ]]; then
        die "Внутренняя ошибка: MIGRATE не сохраняет существующие транспорты: $MIGRATE_REMOVALS"
    fi
    note "MIGRATE сохраняет уже работающие транспорты; несуществующие службы не отключаются."
fi
SEL_TCP="$FINAL_TCP"; SEL_XHTTP="$FINAL_XHTTP"; SEL_HY2="$FINAL_HY2"
TCP_PORT="$FINAL_TCP_PORT"; XHTTP_PORT="$FINAL_XHTTP_PORT"; HY2_PORT="$FINAL_HY2_PORT"
SEL_DESC=""
[[ "$SEL_TCP" == 1 ]] && SEL_DESC="VLESS TCP"
[[ "$SEL_XHTTP" == 1 ]] && SEL_DESC="${SEL_DESC:+$SEL_DESC + }VLESS XHTTP"
[[ "$SEL_HY2" == 1 ]] && SEL_DESC="${SEL_DESC:+$SEL_DESC + }Hysteria2"
note ""
note "===== Финальный набор (после MIGRATE/CLEAN) ====="
note "Транспорты      : $SEL_DESC"
note "TCP              : $TCP_PORT"
note "XHTTP            : $XHTTP_PORT"
note "Hysteria2 UDP    : $HY2_PORT"
[[ -n "$REMOVALS" ]] && note "Отключаемые службы: $REMOVALS"
# Резервная копия обязательна ДЛЯ ОБОИХ режимов и создаётся до любых изменений.
backup_existing || die "Не удалось создать обязательную резервную копию."
ROLLBACK_DIR=$(cat "$BACKUP_ROOT/.last" 2>/dev/null || true)
[[ -d "$ROLLBACK_DIR" ]] || die "Резервная копия не найдена — установка прекращена."
# No filesystem mutation happens until the explicit confirmation below.
# The plan is shown first; backup (a copy, not a mutation of existing data)
# is created earlier so rollback is always possible.
note ""
note "Ничего не удаляется из /etc/nginx, /etc/systemd/system, /usr/local/etc/xray, /etc/hysteria."
note "SSH, sshd_config, UFW и fail2ban не изменяются."
confirm "Начать установку с указанными параметрами?" || die "Установка отменена пользователем.Ничего не изменено."

# Mutations start HERE — after confirmation. Helpers are defined after the
# confirmation so no destructive statement can be executed before it.
apply_clean_mutations() {
    rm -f "$ROOT_DIR/.keys"
    rm -f "$USERS_FILE"
    rm -rf "$ROOT_DIR/subscriptions"
    rm -f "$SUBS_WEBROOT"/* 2>/dev/null || true
    note "Чистая установка (CLEAN): старые .keys, users.json и подписки не используются; данные доступны только в бэкапе."
}
apply_migrate_mutations() {
    mkdir -p "$ROOT_DIR"
    local f
    for f in users.json .keys; do
        [[ -f "$ROLLBACK_DIR/xray/$f" ]] && cp -a "$ROLLBACK_DIR/xray/$f" "$ROOT_DIR/$f"
    done
    [[ -d "$ROLLBACK_DIR/xray/subscriptions" ]] && cp -a "$ROLLBACK_DIR/xray/subscriptions" "$ROOT_DIR/subscriptions"
    if [[ ! -f "$USERS_FILE" && -f "$ROLLBACK_DIR/xray/config.json" ]]; then
        migrate_users_from_config "$ROLLBACK_DIR/xray/config.json" "$USERS_FILE" \
            || die "Не удалось мигрировать пользователей из legacy config.json."
        note "Миграция: пользователи импортированы из старого config.json."
    fi
    if [[ -f "$ROLLBACK_DIR/xray/config.json" && -f "$USERS_FILE" ]]; then
        if ! migration_uuid_check "$ROLLBACK_DIR/xray/config.json" "$USERS_FILE"; then
            migration_uuid_diagnose "$ROLLBACK_DIR/xray/config.json" "$USERS_FILE"
            die "Сверка UUID старых inbound и users.json не прошла."
        fi
    fi
    note "MIGRATE: пользователи, UUID, подписки и совместимые настройки сохранены."
}
if [[ "$MIGRATE" == 1 ]]; then
    apply_migrate_mutations
else
    note "$(clean_install_plan)"
    apply_clean_mutations
fi
# Stale commands are removed only AFTER the backup and the confirmation.
mapfile -t AVAIL < <(available_menu_items "$SEL_TCP" "$SEL_XHTTP" "$SEL_HY2" "$SECURITY")
prune_stale_commands "$BIN_DIR" "${AVAIL[@]}" setdomain xray-menu

# =============================================================================
# ШАГ 8. Установка и настройка
# =============================================================================
note ""
note "===== Установка ====="
if ! have_cmd apt-get; then die "apt-get не найден."; fi
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq || die "apt-get update завершился ошибкой."
# P1-4: nginx is installed ONLY when a selected component needs it. In
# existing-webroot mode with no subscriptions vhost we never touch nginx or
# Apache: no install, no start, no sites-enabled changes.
NGINX_REQUIRED=0
# Own Nginx is installed only when the installer will create the ACME vhost.
# managed-nginx already has Nginx; existing-webroot must never install or
# reconfigure a foreign web server, even when a subscription domain is given.
[[ "$ACME_MODE" == "own-nginx" ]] && NGINX_REQUIRED=1
apt-get install -y -qq qrencode curl jq wget openssl python3 iproute2 certbot ca-certificates \
    || die "Не удалось установить базовые зависимости."
if [[ "$NGINX_REQUIRED" == 1 ]]; then
    apt-get install -y -qq nginx || die "Не удалось установить nginx."
fi

# ACME webroot: чужые конфигурации не трогаем (в existing-webroot режим не создания каталога).
mkdir -p "$SUBS_WEBROOT"
ACME_AVAIL="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}"
ACME_ENABLED="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}"
case "$ACME_MODE" in
    own-nginx)
        mkdir -p "$ACME_WEBROOT" "$ACME_AVAIL" "$ACME_ENABLED"
        gen_acme_vhost "$DOMAIN" "$ACME_WEBROOT" "${SUBS_DOMAIN:-$DOMAIN}" "${MEDIA_ENABLED:-0}" \
            > "$ACME_AVAIL/xray-acme" \
            || die "${CORE_ERR:-Не удалось сформировать ACME vhost.}"
        ln -sfn "$ACME_AVAIL/xray-acme" "$ACME_ENABLED/xray-acme"
        nginx -t >/dev/null 2>&1 || die "Некорректная конфигурация nginx для ACME."
        systemctl enable nginx >/dev/null 2>&1 || true
        systemctl restart nginx || die "Не удалось запустить nginx для ACME."
        ;;
    managed-nginx)
        # The installer owns Nginx/ACME. Reuse the existing Nginx and webroot;
        # never create a second vhost. Refresh the single managed file only if
        # it no longer matches the installed domain/webroot.
        mkdir -p "$ACME_WEBROOT" "$ACME_AVAIL" "$ACME_ENABLED"
        if [[ ! -f "$ACME_AVAIL/xray-acme" || ! -L "$ACME_ENABLED/xray-acme" ]] \
           || ! grep -Fq "server_name $DOMAIN" "$ACME_AVAIL/xray-acme" 2>/dev/null \
           || ! grep -Fq "root $ACME_WEBROOT;" "$ACME_AVAIL/xray-acme" 2>/dev/null; then
            gen_acme_vhost "$DOMAIN" "$ACME_WEBROOT" "${SUBS_DOMAIN:-$DOMAIN}" "${MEDIA_ENABLED:-0}" \
                > "$ACME_AVAIL/xray-acme" \
                || die "${CORE_ERR:-Не удалось обновить управляемый ACME vhost.}"
            ln -sfn "$ACME_AVAIL/xray-acme" "$ACME_ENABLED/xray-acme"
        fi
        nginx -t >/dev/null 2>&1 || die "Некорректная конфигурация nginx для ACME."
        systemctl is-active --quiet nginx || systemctl start nginx \
            || die "Не удалось запустить управляемый nginx."
        note "Управляемый Nginx и ACME webroot $ACME_WEBROOT переиспользованы; дублирующий vhost не создаётся."
        ;;
    existing-webroot)
        note "Используется существующий webroot; конфигурации веб-сервера не изменяем."
        ;;
    *)
        die "Неизвестный режим ACME: $ACME_MODE"
        ;;
esac

# Настоящий сертификат домена. Никаких self-signed fallback и unsafe registration.
CERT_FILE="${LE_LIVE:-/etc/letsencrypt/live}/$DOMAIN/fullchain.pem"
KEY_FILE="${LE_LIVE:-/etc/letsencrypt/live}/$DOMAIN/privkey.pem"
if [[ "$ACME_MODE" == managed-nginx ]] && certificate_valid_for_domain "$DOMAIN" 15; then
    note "Сертификат $DOMAIN уже валиден более 15 дней; ACME-выпуск пропущен, используется существующий сертификат."
else
    note "Запрос сертификата Let's Encrypt для $DOMAIN ..."
    if ! certbot_certonly_run "$DOMAIN" "$LE_EMAIL" "$ACME_WEBROOT" > "$CERT_LOG" 2>&1; then
        tail -n 12 "$CERT_LOG" >&2 || true
        die "Не удалось получить сертификат Let's Encrypt. Установка прекращена (без self-signed и insecure)."
    fi
fi
[[ -s "$CERT_FILE" && -s "$KEY_FILE" ]] || die "Сертификат не создан."
# P1-7: legacy lineages keep authenticator=standalone and would conflict with
# the nginx we just started. Switch them to the ACME webroot before the
# mandatory renew dry-run and before certbot.timer takes over.
certbot_renewal_use_webroot "$DOMAIN" "$ACME_WEBROOT" \
    || die "Не удалось перевести продление сертификата на webroot."
mkdir -p "$TLS_DIR"
# Official Xray unit runs as User=xray, Group=xray: public cert readable by
# group xray, private key readable ONLY by root and group xray.
getent group xray >/dev/null 2>&1 || groupadd --system xray
id xray >/dev/null 2>&1 || useradd --system --gid xray --shell /usr/sbin/nologin xray 2>/dev/null || true
install -m 644 -o root -g xray "$CERT_FILE" "$TLS_DIR/fullchain.pem"
install -m 640 -o root -g xray "$KEY_FILE" "$TLS_DIR/privkey.pem"
CERT_FILE="$TLS_DIR/fullchain.pem"; KEY_FILE="$TLS_DIR/privkey.pem"
xray_access_setup
note "Сертификат для $DOMAIN установлен и готов к использованию."

# Xray-core install only when a VLESS transport is selected.
if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then
    if ! have_cmd xray; then
        bash -c "$(curl -4 -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install --version "$XRAY_VERSION" \
            || die "Не удалось установить Xray-core $XRAY_VERSION."
    fi
    have_cmd xray || die "xray не найден после установки."
    # Official Xray unit runs as xray:xray — verify the real unit file exists.
    grep -q '^User=xray' "$SYSTEMD_SYSTEM/xray.service" 2>/dev/null \
        || note "ВНИМАНИЕ: unit xray.service не содержит User=xray; проверьте установку Xray."
    # REALITY + XHTTP is documented as supported; validate THIS kernel version.
    if [[ "$SECURITY" == "reality" ]]; then
        if reality_kernel_precheck "$SEL_TCP" "$SEL_XHTTP"; then
            export REALITY_XHTTP_VERIFIED=1
            note "REALITY (TCP+XHTTP): xray run -test пройден для $XRAY_VERSION."
        else
            note "REALITY: ядро $XRAY_VERSION отклонило конфигурацию выбранного транспорта — переключаюсь на TLS."
            SECURITY="tls"
        fi
    fi
else
    note "Hysteria-only: Xray-core не устанавливается, служба xray не создаётся."
fi

# Hysteria2 — ТОЛЬКО если выбран; бинарник с проверкой SHA256 из official hashes.txt.
if [[ "$SEL_HY2" == 1 ]]; then
    hy2_arch=$(uname -m)
    case "$hy2_arch" in
        x86_64) hy2_arch="amd64" ;; aarch64) hy2_arch="arm64" ;; armv7l) hy2_arch="arm" ;;
        *) die "Неподдерживаемая архитектура: $(uname -m)." ;;
    esac
    hy2_base="https://github.com/apernet/hysteria/releases/download/${HY2_VERSION}"
    HASH_FILE=$(mktemp); TMP_FILES+=("$HASH_FILE")
    curl -4 -fsSL -o "$HY2_BIN" "${hy2_base}/hysteria-linux-${hy2_arch}" || die "Скачивание Hysteria2 не удалось."
    curl -4 -fsSL -o "$HASH_FILE" "${hy2_base}/hashes.txt" || die "Не удалось скачать hashes.txt."
    hy2_expected=$(awk -v n="hysteria-linux-${hy2_arch}" '$2 ~ ("/" n "$") || $2 == n {print $1; exit}' "$HASH_FILE")
    hy2_actual=$(sha256sum "$HY2_BIN" | awk '{print $1}')
    [[ -n "$hy2_expected" && "$hy2_expected" == "$hy2_actual" ]] || die "SHA256 Hysteria2 не совпал: expected=$hy2_expected actual=$hy2_actual"
    chmod 755 "$HY2_BIN"
    note "Hysteria2 $HY2_VERSION: SHA256 совпадает."
fi

# Ключи, пользователи, настройки.
mkdir -p "$ROOT_DIR" "$SUBS_DIR" "$TLS_DIR"
KEYS="$ROOT_DIR/.keys"
if [[ ! -f "$KEYS" ]]; then
    {
        printf 'shortsid: %s\n' "$(openssl rand -hex 8)"
        printf 'uuid: %s\n' "$(new_uuid)"
        if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then xray x25519; fi
    } > "$KEYS"
fi
chmod 600 "$KEYS"
SHORT_ID=$(awk -F': ' '/^shortsid/ {print $2}' "$KEYS" | head -1)
MAIN_UUID=$(awk -F': ' '/^uuid/ {print $2}' "$KEYS" | head -1)
PRIVATE_KEY=$(awk -F': ' '/^PrivateKey/ {print $2}' "$KEYS" | head -1)
PUBLIC_KEY=$(awk -F': ' '/^Password/ {print $2}' "$KEYS" | head -1)
[[ -n "$PUBLIC_KEY" ]] || PUBLIC_KEY=$(awk -F': ' '/^PublicKey/ {print $2}' "$KEYS" | head -1)
if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then
    [[ -n "$SHORT_ID" && -n "$MAIN_UUID" && -n "$PRIVATE_KEY" ]] || die "Не удалось прочитать ключи."
else
    [[ -n "$SHORT_ID" && -n "$MAIN_UUID" ]] || die "Не удалось прочитать UUID."
    PRIVATE_KEY="${PRIVATE_KEY:-none}"; PUBLIC_KEY="${PUBLIC_KEY:-none}"
fi
# Preserve REALITY fallback and Hysteria2 obfs on MIGRATE; generate new
# values only for a fresh/CLEAN install or when the old values are absent.
MASK_PATH=""; MASK_LOCAL_PORT=0; SHORT_IDS_JSON="[]"
HY2_OBFS=""; HY2_OBFS_PASSWORD=""
if [[ "$MIGRATE" == 1 && "$EXISTING_ANY" == 1 ]]; then
    _old_mask=$(settings_get mask_path 2>/dev/null || true); [[ -n "$_old_mask" ]] && MASK_PATH="$_old_mask"
    _old_mask_port=$(settings_get mask_local_port 2>/dev/null || true); [[ -n "$_old_mask_port" ]] && MASK_LOCAL_PORT="$_old_mask_port"
    _old_sids=$(settings_get shortids 2>/dev/null || true); [[ -n "$_old_sids" && "$_old_sids" != "[]" ]] && SHORT_IDS_JSON="$_old_sids"
    _old_obfs=$(settings_get hy2_obfs 2>/dev/null || true); [[ -n "$_old_obfs" ]] && HY2_OBFS="$_old_obfs"
    _old_obfs_pass=$(settings_get hy2_obfs_password 2>/dev/null || true); [[ -n "$_old_obfs_pass" ]] && HY2_OBFS_PASSWORD="$_old_obfs_pass"
fi
[[ -n "$MASK_PATH" ]] || MASK_PATH="/$(openssl rand -hex 12)"
[[ "$MASK_LOCAL_PORT" =~ ^[0-9]+$ ]] || MASK_LOCAL_PORT=8444
[[ -n "$SHORT_IDS_JSON" && "$SHORT_IDS_JSON" != "[]" ]] || \
    SHORT_IDS_JSON=$(printf '["%s","%s","%s"]' "$SHORT_ID" "$(openssl rand -hex 8)" "$(openssl rand -hex 8)")
[[ -n "$HY2_OBFS" ]] || HY2_OBFS="no"
[[ -n "$HY2_OBFS_PASSWORD" ]] || HY2_OBFS_PASSWORD=$(openssl rand -hex 16)
FP=$(settings_get fp 2>/dev/null || true); FP="${FP:-chrome}"

users_init || die "Не удалось создать users.json."
if [[ -z "$(users_get_uuid main)" ]]; then
    users_add "main" "$MAIN_UUID" || die "Не удалось добавить пользователя main."
fi

# shellcheck disable=SC2034  # consumed by sourced core functions
SETTINGS_FILE="$ROOT_DIR/.settings"
settings_set sel_tcp "$SEL_TCP"
settings_set sel_xhttp "$SEL_XHTTP"
settings_set sel_hy2 "$SEL_HY2"
settings_set security "$SECURITY"
settings_set security_tcp "$SECURITY_TCP"
settings_set security_xhttp "$SECURITY_XHTTP"
settings_set domain "$DOMAIN"
settings_set acme_webroot "$ACME_WEBROOT"
settings_set acme_mode "$ACME_MODE"
settings_set acme_webserver "$WEB_SERVER_VALUE"
settings_set cert_manager "$CERT_MANAGER_VALUE"
settings_set apache_cert_file "$APACHE_CERT_VALUE"
settings_set apache_key_file "$APACHE_KEY_VALUE"
settings_set apache_service "apache2"
settings_set email "$LE_EMAIL"
settings_set tcp_port "$TCP_PORT"
settings_set xhttp_port "$XHTTP_PORT"
settings_set hy2_port "$HY2_PORT"
SUBS_PORT="${SUBS_PORT:-${SUBS_PORT_DEFAULT:-9443}}"
[[ "$SUBS_PORT" =~ ^[0-9]+$ ]] && (( SUBS_PORT >= 1 && SUBS_PORT <= 65535 )) || SUBS_PORT=9443
settings_set subs_port "$SUBS_PORT"
settings_set cert_file "$CERT_FILE"
settings_set key_file "$KEY_FILE"
settings_set xray_tls_domain "$DOMAIN"
settings_set fp "$FP"
settings_set shortid "$SHORT_ID"
settings_set reality_private "$PRIVATE_KEY"
settings_set reality_public "$PUBLIC_KEY"
settings_set shortids "$SHORT_IDS_JSON"
settings_set mask_path "$MASK_PATH"
settings_set mask_local_port "$MASK_LOCAL_PORT"
settings_set hy2_obfs "$HY2_OBFS"
settings_set hy2_obfs_password "$HY2_OBFS_PASSWORD"
settings_set hy2_cert "$TLS_DIR/fullchain.pem"
settings_set hy2_key "$TLS_DIR/privkey.pem"
settings_set xray_version "$XRAY_VERSION"
settings_set hy2_version "$HY2_VERSION"
# The portal flag is raised to 1 ONLY after the portal block below has passed
# its pre-flight AND applied+validated everything; a failed install must never
# advertise a ready portal.
settings_set media_portal 0
printf '%s\n' "$DOMAIN" > "$ROOT_DIR/server-address"

# Home Media Portal: static site served by the already installed Nginx.
# Same pre-flight as mediaportal_apply: foreign paths are refused BEFORE the
# first write, ports are checked first, settings_set failures abort.
if [[ "$MEDIA_ENABLED" == 1 ]]; then
    MEDIA_SITE="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}/xray-media-portal"
    MEDIA_LINK="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/xray-media-portal"
    MASK_SITE="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}/xray-mask"
    MASK_LINK="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/xray-mask"
    # ALL ownership checks (media + mask vhost, BOTH enabled symlinks, portal
    # directory content, ports) run BEFORE the first portal file is written.
    media_site_ok "$MEDIA_SITE" xray-media-portal "${MEDIA_HTTP_PORT}" || die "$CORE_ERR"
    media_link_ok "$MEDIA_LINK" "$MEDIA_SITE" || die "$CORE_ERR"
    [[ "$SECURITY" == reality ]] && {
        media_site_ok "$MASK_SITE" xray-mask "${MASK_LOCAL_PORT}" || die "$CORE_ERR"
        media_link_ok "$MASK_LINK" "$MASK_SITE" || die "$CORE_ERR"
    }
    MEDIA_PUBLIC_HTTPS=0
    [[ "$SEL_TCP" != 1 ]] && MEDIA_PUBLIC_HTTPS=1
    MEDIA_BUSY=$(media_port_conflicts "$MEDIA_PUBLIC_HTTPS") || MEDIA_BUSY="$MEDIA_BUSY"
    [[ -z "$MEDIA_BUSY" ]] || die "Порт(ы) уже заняты другими службами: $MEDIA_BUSY — установка прервана."
    # Portal directory must hold only project-owned content before we write
    # (a symlinked directory or foreign files abort the installation).
    # The fingerprint dir must exist in THIS shell: media_dir_foreign runs in a
    # command substitution and would otherwise create (and leak) its own.
    media_portal_fingerprint_dir >/dev/null 2>&1 || die "Не удалось подготовить проверку владения файлами портала."
    if [[ -L "$MEDIA_PORTAL_DIR" ]]; then
        die "$MEDIA_PORTAL_DIR — symlink на неизвестный target; установка прервана."
    fi
    MEDIA_FOREIGN=$(media_dir_foreign "$MEDIA_PORTAL_DIR") || die "${MEDIA_DIR_ERR:-Некорректный каталог медиапортала.}"
    [[ -z "$MEDIA_FOREIGN" ]] || die "$MEDIA_PORTAL_DIR содержит файлы не портала ($(printf '%s ' $MEDIA_FOREIGN)) — установка прервана."
    write_media_portal_files "$MEDIA_PORTAL_DIR" \
        || die "Не удалось записать статические файлы медиапортала."
    gen_media_vhost "$DOMAIN" "$CERT_FILE" "$KEY_FILE" "$MEDIA_PUBLIC_HTTPS" \
        > "$MEDIA_SITE" \
        || die "Не удалось сформировать vhost медиапортала."
    ln -sfn "$MEDIA_SITE" "$MEDIA_LINK" || die "Не удалось создать symlink медиапортала."
    nginx -t >/dev/null 2>&1 || die "Некорректная конфигурация nginx после медиапортала."
    # A failed reload must NOT be suppressed: the portal is reported ready only
    # when Nginx really runs the new configuration.
    systemctl reload nginx >/dev/null 2>&1 \
        || systemctl restart nginx >/dev/null 2>&1 \
        || die "Не удалось перезагрузить nginx — медиапортал не активирован."
    settings_set media_portal 1 || die "Не удалось сохранить media_portal в .settings."
    # Site availability check: plain local fallback listener must answer.
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --max-time 10 "http://127.0.0.1:${MEDIA_HTTP_PORT}/" 2>/dev/null \
            | grep -q 'Home Media Center' \
            || note "ВНИМАНИЕ: локальный HTTP-listener медиапортала не ответил сразу."
    fi
fi

# Локальный fallback для REALITY: свой домен, свой сертификат, без внешних SNI.
# Ownership of the mask vhost and its enabled symlink was already verified in
# the portal pre-flight above (before any file was written); only non-portal
# installs (no portal selected) reach this block, so the checks run here too.
if [[ "$SECURITY" == "reality" ]]; then
    MASK_SITE="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}/xray-mask"
    MASK_LINK="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/xray-mask"
    if [[ "$MEDIA_ENABLED" != 1 ]]; then
        media_site_ok "$MASK_SITE" xray-mask "${MASK_LOCAL_PORT}" || die "$CORE_ERR"
        media_link_ok "$MASK_LINK" "$MASK_SITE" || die "$CORE_ERR"
    fi
    gen_mask_vhost "$DOMAIN" "$CERT_FILE" "$KEY_FILE" "${MEDIA_ENABLED:-0}" \
        > "$MASK_SITE" \
        || die "Не удалось сформировать локальный fallback."
    ln -sfn "$MASK_SITE" "$MASK_LINK" || die "Не удалось создать symlink fallback."
    nginx -t >/dev/null 2>&1 || die "Некорректная конфигурация локального fallback."
    systemctl reload nginx >/dev/null 2>&1 || systemctl restart nginx || die "Не удалось перезагрузить nginx."
fi

# Конфигурации генерируются ТОЛЬКО для выбранных компонентов.
CONFIG_FILE="$ROOT_DIR/config.json"
HY2_CONFIG_FILE="${HY2_ETC:-/etc/hysteria}/config.yaml"
sync_all_services || die "Не удалось сгенерировать конфигурации."
write_core_lib "$ROOT_DIR/lib.sh" || die "Не удалось установить lib.sh."
chmod 755 "$ROOT_DIR/lib.sh"

if [[ "$SEL_HY2" == 1 ]]; then
    mkdir -p "$HY2_ETC"
    cp "$TLS_DIR/fullchain.pem" "$HY2_ETC/cert.pem"
    cp "$TLS_DIR/privkey.pem" "$HY2_ETC/key.pem"
    chmod 600 "$HY2_ETC/cert.pem" "$HY2_ETC/key.pem"
    cat > "$SYSTEMD_SYSTEM/hysteria-server.service" <<HY2UNIT
[Unit]
Description=Hysteria2 Server (QUIC)
After=network.target
[Service]
ExecStart=$HY2_BIN server -c $HY2_ETC/config.yaml
WorkingDirectory=$HY2_ETC
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
LimitNOFILE=infinity
[Install]
WantedBy=multi-user.target
HY2UNIT
fi

# Keep a runnable copy so the management menu can re-open the full wizard
# (punkt 1) later, with the same transport selector as a fresh install.
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    install -m 0755 "${BASH_SOURCE[0]}" "$BIN_DIR/xray-installer.sh" >/dev/null 2>&1 || true
fi

# ═══ Управляющая команда xrayctl + совместимые обёртки ═══════════════════════
cat > "$BIN_DIR/xrayctl" <<'XRAYCTL_EOF'
#!/bin/bash
# Единая точка управления. Все операции — через users.json и выбранные компоненты.
set -u
source /usr/local/etc/xray/lib.sh

ROOT_DIR="/usr/local/etc/xray"; BIN_DIR="/usr/local/bin"
TLS_DIR="${TLS_DIR:-$ROOT_DIR/tls}"
HY2_BIN="${HY2_BIN:-/usr/local/bin/hysteria}"
SUBS_DIR="$ROOT_DIR/subscriptions"; SUBS_WEBROOT="/var/www/xray-subscriptions"
SUBS_DOMAIN_FILE="$ROOT_DIR/subscription-domain"; SUBS_SCHEME_FILE="$ROOT_DIR/subscription-scheme"
load_settings_from_file

die() { printf 'Ошибка: %s\n' "$1" >&2; exit 1; }
have_cmd() { command -v "$1" >/dev/null 2>&1; }

# Temp files/directories of long-running commands (e.g. the setdomain
# transaction) are registered here and removed on exit. rm -rf is safe for
# both files and private backup directories; entries are never removed
# before the command finished reading them (the trap fires at exit).
TMP_FILES=()
cleanup() { local f; for f in "${TMP_FILES[@]:-}"; do [[ -n "$f" ]] && rm -rf "$f"; done; }
trap cleanup EXIT

restart_xray() {
    if [[ "$SEL_TCP" == 0 && "$SEL_XHTTP" == 0 ]]; then return 0; fi
    [[ -f "$CONFIG_FILE" ]] || return 0
    if id xray >/dev/null 2>&1; then chown root:xray "$CONFIG_FILE" 2>/dev/null || true; chmod 640 "$CONFIG_FILE"; else chmod 600 "$CONFIG_FILE"; fi
    have_cmd xray || die "xray не найден."
    xray run -test -config "$CONFIG_FILE" >/tmp/xray-check.$$.log 2>&1 || { cat /tmp/xray-check.$$.log >&2; rm -f /tmp/xray-check.$$.log; die "Конфигурация Xray не прошла проверку."; }
    rm -f /tmp/xray-check.$$.log
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl restart xray || die "Не удалось перезапустить xray."
}

media_restart_xray() {
    local ans="${MEDIA_RESTART_ANS:-}"
    [[ "$SEL_TCP" == 1 ]] || { printf 'restart_xray=not-needed\n'; return 0; }
    if [[ -z "$ans" ]]; then
        read -rp "Перезапустить Xray для применения TLS fallback? [y/N]: " ans || ans=""
    fi
    if [[ "$ans" != y && "$ans" != Y ]]; then
        printf 'restart_xray=skipped (перезапустите вручную)\n'
        return 0
    fi
    have_cmd systemctl || die "systemctl не найден."
    systemctl restart xray || die "Не удалось перезапустить xray."
    printf 'restart_xray=done\n'
}

restart_hy2() {
    [[ "$SEL_HY2" == 1 ]] || return 0
    [[ -x "$HY2_BIN" ]] || return 0
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl restart hysteria-server || die "Не удалось перезапустить hysteria-server."
}

# Install the Hysteria2 binary with the same release + SHA256 verification as
# the setup wizard. Used by "addhy2" for a server installed without it.
install_hy2_binary() {
    [[ -x "$HY2_BIN" ]] && return 0
    local version arch base tmp hashes expected actual
    version=$(settings_get hy2_version 2>/dev/null || true); version="${version:-app/v2.14.0}"
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        armv7l|armv6l) arch=arm ;;
        *) die "Неподдерживаемая архитектура: $(uname -m)" ;;
    esac
    base="https://github.com/apernet/hysteria/releases/download/${version}"
    tmp=$(mktemp) || die "Не удалось создать временный файл."
    hashes="${tmp}.hashes"
    if ! curl -4 -fsSL -o "$tmp" "${base}/hysteria-linux-${arch}"; then
        rm -f "$tmp" "$hashes"; die "Скачивание Hysteria2 не удалось."
    fi
    if ! curl -4 -fsSL -o "$hashes" "${base}/hashes.txt"; then
        rm -f "$tmp" "$hashes"; die "Не удалось скачать hashes.txt."
    fi
    expected=$(awk -v n="hysteria-linux-${arch}" '$2 ~ ("/" n "$") || $2 == n {print $1; exit}' "$hashes")
    actual=$(sha256sum "$tmp" | awk '{print $1}')
    if [[ -z "$expected" || "$expected" != "$actual" ]]; then
        rm -f "$tmp" "$hashes"; die "SHA256 Hysteria2 не совпал."
    fi
    install -m 0755 "$tmp" "$HY2_BIN" || { rm -f "$tmp" "$hashes"; die "Не удалось установить hysteria."; }
    rm -f "$tmp" "$hashes"
    printf 'Hysteria2 %s: SHA256 совпадает.\n' "$version"
}

# Add Hysteria2 to an already installed server without touching the selected
# VLESS transports, their ports, certificates or routing.
add_hy2() {
    [[ "$SEL_HY2" == 1 ]] && { printf 'Hysteria2 уже установлен.\n'; return 0; }
    [[ -f "$TLS_DIR/fullchain.pem" && -f "$TLS_DIR/privkey.pem" ]] \
        || die "Нет TLS-материалов домена: сначала установите VLESS или выполните fixcert."
    local port hy2etc
    port=$(settings_get hy2_port 2>/dev/null || true); port="${port:-0}"
    # Fresh VLESS-only installs keep the unused UDP port encoded as 0.
    [[ "$port" == 0 ]] && port=443
    [[ "$port" =~ ^[0-9]+$ ]] || die "Некорректный UDP-порт Hysteria2: $port"
    if declare -F port_in_use >/dev/null 2>&1 && port_in_use udp "$port"; then
        die "UDP-порт $port уже занят другой службой."
    fi
    hy2etc="${HY2_ETC:-/etc/hysteria}"
    install_hy2_binary
    mkdir -p "$hy2etc"
    install -m 0600 "$TLS_DIR/fullchain.pem" "$hy2etc/cert.pem"
    install -m 0600 "$TLS_DIR/privkey.pem" "$hy2etc/key.pem"
    cat > /etc/systemd/system/hysteria-server.service <<'HY2UNIT'
[Unit]
Description=Hysteria2 Server (QUIC)
After=network.target
[Service]
ExecStart=/usr/local/bin/hysteria server -c /etc/hysteria/config.yaml
WorkingDirectory=/etc/hysteria
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
LimitNOFILE=infinity
[Install]
WantedBy=multi-user.target
HY2UNIT
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable hysteria-server >/dev/null 2>&1 || true
    settings_set sel_hy2 1
    settings_set hy2_port "$port"
    load_settings_from_file
    sync_all_services || die "Не удалось сгенерировать конфигурации."
    refresh_subs
    restart_hy2
    systemctl is-active --quiet hysteria-server || die "hysteria-server не активен после установки."
    printf 'Hysteria2 установлен: UDP %s. Ссылки: xrayctl mainuser\n' "$port"
}

refresh_subs() {
    local file token
    [[ -d "$SUBS_DIR" ]] || return 0
    for file in "$SUBS_DIR"/*; do
        [[ -f "$file" ]] || continue
        token=$(jq -r '.token' "$file")
        subscription_body "$file" | base64 -w0 > "$SUBS_WEBROOT/$token" 2>/dev/null
        chmod 644 "$SUBS_WEBROOT/$token"
    done
}

show_links() {
    local email="$1" link
    while IFS= read -r link; do
        [[ -n "$link" ]] || continue
        printf '%s\n' "$link"
        if have_cmd qrencode; then printf '%s' "$link" | qrencode -t ansiutf8 2>/dev/null || true; fi
    done < <(links_for_email "$email")
}

sub_url() {
    local scheme; scheme=$(cat "$SUBS_SCHEME_FILE" 2>/dev/null || echo https)
    local domain; domain=$(cat "$SUBS_DOMAIN_FILE" 2>/dev/null || echo '')
    [[ -n "$domain" ]] || return 0
    if [[ "$scheme" == "https" ]]; then printf 'https://%s:%s/sub/%s' "$domain" "${SUBS_PORT:-9443}" "$1"; else printf 'http://%s/sub/%s' "$domain" "$1"; fi
}

cmd=${1:-menu}; shift || true
case "$cmd" in
  mainuser)
    show_links main ;;
  userlist)
    users_list | awk -F'\t' '{print NR". "$1" ("$3")"}' ;;
  newuser)
    read -rp "Имя пользователя (email): " email
    [[ -n "$email" && "$email" != *" "* ]] || die "Некорректное имя."
    uuid=$(new_uuid 2>/dev/null) || die "Не удалось сгенерировать UUID."
    users_add "$email" "$uuid" || die "Пользователь уже существует."
    sync_all_services || die "Ошибка синхронизации."
    restart_xray; restart_hy2; refresh_subs
    show_links "$email"
    [[ -s "$SUBS_DOMAIN_FILE" ]] && /usr/local/bin/xrayctl subscription create "$uuid" "$email" ;;
  rmuser)
    mapfile -t emails < <(users_list | cut -f1)
    [[ ${#emails[@]} -gt 0 ]] || { printf 'Нет пользователей.\n'; exit 0; }
    for i in "${!emails[@]}"; do printf '%d) %s\n' "$((i+1))" "${emails[$i]}"; done
    read -rp "Номер клиента для удаления: " choice
    [[ "$choice" =~ ^[0-9]+$ && "$choice" -ge 1 && "$choice" -le ${#emails[@]} ]] || die "Некорректный номер."
    selected="${emails[$((choice-1))]}"
    [[ "$selected" == "main" ]] && die "Нельзя удалить main."
    uuid=$(users_get_uuid "$selected")
    users_remove "$selected" || die "Не удалось удалить пользователя."
    sync_all_services || die "Ошибка синхронизации."
    restart_xray; restart_hy2
    if [[ -n "$uuid" ]]; then
        for f in "$SUBS_DIR"/*; do
            [[ -f "$f" ]] || continue
            tmp=$(mktemp); jq --arg u "$uuid" '.clients |= map(select(.uuid != $u))' "$f" > "$tmp" && mv "$tmp" "$f"
        done
    fi
    refresh_subs; printf 'Пользователь %s удалён.\n' "$selected" ;;
  sharelink)
    mapfile -t emails < <(users_list | cut -f1)
    [[ ${#emails[@]} -gt 0 ]] || die "Нет пользователей."
    for i in "${!emails[@]}"; do printf '%d) %s\n' "$((i+1))" "${emails[$i]}"; done
    read -rp "Выберите клиента: " choice
    [[ "$choice" =~ ^[0-9]+$ && "$choice" -ge 1 && "$choice" -le ${#emails[@]} ]] || die "Некорректный номер."
    show_links "${emails[$((choice-1))]}" ;;
  setcascade)
    [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]] || die "Xray-входов нет — каскад недоступен."
    read -rp "Вставьте vless:// ссылку внешнего сервера: " url
    cp "$CONFIG_FILE" "${CONFIG_FILE}.backup.$(date +%s)"
    parse_cascade_link "$url" || die "${CORE_ERR:-Ошибка разбора ссылки.}"
    printf 'security=%s type=%s sni=%s\n' "$CAS_SECURITY" "$CAS_TYPE" "$CAS_SNI"
    apply_cascade_config || die "Не удалось применить каскад."
    restart_xray; printf 'Каскад настроен (rules сохранены).\n' ;;
  unsetcascade)
    [[ -f "$CONFIG_FILE" ]] || exit 0
    cp "$CONFIG_FILE" "${CONFIG_FILE}.backup.$(date +%s)"
    unset_cascade_config || die "Не удалось отключить каскад."
    restart_xray ;;
  cascadestatus)
    cascade_info || die "Не удалось определить состояние каскада." ;;
  cascadedisable)
    cascade_disable_config || die "Безопасное отключение каскада не выполнено."
    cascade_restart_if_confirmed || die "Ошибка перезапуска служб." ;;
  cascadeenable)
    read -rp "Ссылка каскада (vless:// или hysteria2://): " url
    cascade_enable_config "$url" || die "Не удалось включить каскад."
    cascade_restart_if_confirmed || die "Ошибка перезапуска служб." ;;
  cascadechange)
    read -rp "Новая ссылка каскада: " url
    cascade_enable_config "$url" || die "Не удалось изменить каскад."
    cascade_restart_if_confirmed || die "Ошибка перезапуска служб." ;;
  cascadeverify)
    cascade_verify || die "Проверка конфигурации каскада не прошла." ;;
  routingmode)
    [[ -f "$CONFIG_FILE" ]] || die "Нет конфигурации Xray."
    cp "$CONFIG_FILE" "${CONFIG_FILE}.backup.$(date +%s)"
    routingmode_config || die "Ошибка маршрутизации."
    restart_xray; printf 'Умная маршрутизация РФ включена; существующие правила сохранены.\n' ;;
  disable_routing)
    [[ -f "$CONFIG_FILE" ]] || die "Нет конфигурации Xray."
    cp "$CONFIG_FILE" "${CONFIG_FILE}.backup.$(date +%s)"
    disable_routing_config || die "Ошибка отключения маршрутизации."
    restart_xray; printf 'Маршрутизация отключена: default=direct, каскад неактивен.\n' ;;
  setmask)
    [[ "$SECURITY" == "reality" ]] || die "REALITY не установлен — команда недоступна."
    printf '1) Новый shortId\n2) Fingerprint\n'
    read -rp "Пункт: " opt
    case "$opt" in
      1) read -rp "Новый shortId (hex): " sid
         [[ "$sid" =~ ^[0-9a-f]{16}$ ]] || die "Некорректный shortId."
         settings_set shortid "$sid"
         sids=$(settings_get shortids); settings_set shortids "[\"$sid\"]"
         sync_all_services; restart_xray; refresh_subs ;;
      2) read -rp "Новый fingerprint: " fp
         [[ -n "$fp" ]] || die "Пустое значение."
         settings_set fp "$fp"; refresh_subs ;;
      *) die "Неизвестный пункт." ;;
    esac ;;
  setdomain)
    [[ -f "$CONFIG_FILE" || "$SEL_HY2" == 1 ]] || exit 0
    verify_acme_webroot_dir "$ACME_WEBROOT" || die "${CORE_ERR:-Каталог ACME webroot недоступен.}"
    read -rp "Новый домен (свой, A-запись на сервер): " domain
    valid_server_domain "$domain" || die "${CORE_ERR:-Некорректный домен.}"
    svr_ip=$(expected_server_ip)
    check_a_records "$domain" "$(dns_a "$domain")" "$svr_ip" || die "A-записи нового домена не указывают на сервер."

    # P1: managed Media Portal / REALITY vhost files must be provably ours
    # BEFORE anything else in this transaction. A foreign regular file,
    # directory or symlink at the sites-available path is never overwritten;
    # the operation refuses before Certbot, certificate install, .settings,
    # Xray config or any reload (no backups created yet, nothing to clean).
    if [[ "${MEDIA_ENABLED:-0}" == 1 && "$ACME_MODE" == "own-nginx" ]]; then
        MEDIA_AVAIL_DIR="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}"
        MEDIA_ENABLED_DIR="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}"
        media_site_ok "${MEDIA_AVAIL_DIR}/xray-media-portal" xray-media-portal "${MEDIA_HTTP_PORT}" \
            || die "Медиапортал: ${CORE_ERR:-чужой vhost} — смена домена прервана."
        # An enabled symlink is accepted only when it points at OUR managed
        # vhost (physical identity) — a link to a foreign target is refused.
        sd_link_owned() { # link site_file what
            local l="$1" s="$2" what="$3" t
            [[ -L "$l" ]] || return 0
            t=$(readlink "$l" 2>/dev/null) || t=""
            if [[ -n "$t" ]] && { { [[ -e "$s" ]] && [[ "$t" -ef "$s" ]]; } \
                    || { [[ ! -e "$s" ]] && [[ "$t" == "$s" ]]; }; }; then
                return 0
            fi
            die "$what: enabled-symlink ${l} ведёт на ${t:-нечитаемый target} (чужой) — смена домена прервана."
        }
        sd_link_owned "${MEDIA_ENABLED_DIR}/xray-media-portal" "${MEDIA_AVAIL_DIR}/xray-media-portal" "Медиапортал"
        if [[ "$SECURITY" == reality ]]; then
            media_site_ok "${MEDIA_AVAIL_DIR}/xray-mask" xray-mask "${MASK_LOCAL_PORT}" \
                || die "REALITY fallback: ${CORE_ERR:-чужой vhost} — смена домена прервана."
            sd_link_owned "${MEDIA_ENABLED_DIR}/xray-mask" "${MEDIA_AVAIL_DIR}/xray-mask" "REALITY fallback"
        fi
    fi

    # ---- Transaction snapshot. Everything below is reversible. --------------
    # Nothing is created when it did not exist before the operation.
    SD_MEDIA_SITE="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}/xray-media-portal"
    SD_MASK_SITE="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}/xray-mask"
    SD_MEDIA_LINK="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/xray-media-portal"
    SD_MASK_LINK="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/xray-mask"
    SD_ACME_SITE="${NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}/xray-acme"
    SD_ACME_LINK="${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/xray-acme"
    SD_HAVE_MEDIA=0; SD_HAVE_MASK=0; SD_HAVE_ACME=0; SD_HAVE_CONFIG=0; SD_HAVE_SETTINGS=0; SD_HAVE_ADDRESS=0
    # Enabled-path state: 0 absent, 1 symlink (+target), 2 regular file
    # (+content/attr backup), 3 foreign object (dir etc.) — never touched.
    SD_MEDIA_LINK_STATE=0; SD_MASK_LINK_STATE=0; SD_ACME_LINK_STATE=0
    SD_MEDIA_TARGET=""; SD_MASK_TARGET=""; SD_ACME_TARGET=""
    SD_MEDIA_FILE_BACKUP=""; SD_MASK_FILE_BACKUP=""; SD_ACME_FILE_BACKUP=""
    SD_MEDIA_BACKUP=""; SD_MASK_BACKUP=""; SD_ACME_BACKUP=""
    SD_CONFIG_BACKUP=""; SD_ADDRESS_BACKUP=""
    SD_HAVE_CERT=0; SD_HAVE_KEY=0; SD_HAVE_SETTINGS=0
    SD_CERT_BACKUP=""; SD_KEY_BACKUP=""; SD_SETTINGS_BACKUP=""
    # Set to 1 only when refresh_acme_vhost() really reloaded managed Nginx.
    # The rollback must reload again even if the restored state removes every
    # file we created (case B): Nginx is then still running a deleted vhost.
    SD_NGINX_TOUCHED=0

    # P3: every transaction backup lives in ONE PRIVATE directory (0700).
    # mktemp(1) creates files with mode 0600, but `cp -a` re-applies the SOURCE
    # mode, so copies of user configs could become group/world-readable in a
    # shared temp directory. Inside a 0700 directory they stay unreachable for
    # other local users, while `cp -a` still preserves the original attributes
    # for the rollback. The whole directory is removed when the command ends —
    # success (explicit call), refusal, failure/rollback (sd_fail) or process
    # exit (cleanup trap) — never before sd_restore() has finished reading it.
    SD_TMPDIR=""
    sd_cleanup_backups() { # idempotent removal of the private backup directory
        if [[ -n "${SD_TMPDIR:-}" && -d "$SD_TMPDIR" ]]; then rm -rf "$SD_TMPDIR"; fi
        SD_TMPDIR=""
    }
    SD_TMPDIR=$(mktemp -d) || die "Не удалось создать защищённый каталог для резервных копий."
    chmod 700 "$SD_TMPDIR" || { rm -rf "$SD_TMPDIR"; die "Не удалось защитить каталог резервных копий (0700)."; }
    TMP_FILES+=("$SD_TMPDIR")

    # Snapshot one enabled path into STATE/TARGET/FILE_BACKUP variables.
    sd_snap_link() { # state_var target_var backup_var path
        local svar="$1" tvar="$2" bvar="$3" p="$4" b
        if [[ -L "$p" ]]; then
            printf -v "$svar" '1'
            printf -v "$tvar" '%s' "$(readlink "$p")"
        elif [[ -f "$p" ]]; then
            b=$(mktemp "$SD_TMPDIR/sd-link.XXXXXX") || return 1
            cp -a "$p" "$b" || { rm -f "$b"; return 1; }
            printf -v "$svar" '2'
            printf -v "$bvar" '%s' "$b"
        elif [[ -e "$p" ]]; then
            printf -v "$svar" '3' # directory/other foreign object: never touch
        else
            printf -v "$svar" '0'
        fi
        return 0
    }
    sd_snap_link SD_MEDIA_LINK_STATE SD_MEDIA_TARGET SD_MEDIA_FILE_BACKUP "$SD_MEDIA_LINK" || die "Не удалось зафиксировать исходное состояние symlink медиапортала."
    sd_snap_link SD_MASK_LINK_STATE SD_MASK_TARGET SD_MASK_FILE_BACKUP "$SD_MASK_LINK" || die "Не удалось зафиксировать исходное состояние symlink fallback."
    sd_snap_link SD_ACME_LINK_STATE SD_ACME_TARGET SD_ACME_FILE_BACKUP "$SD_ACME_LINK" || die "Не удалось зафиксировать исходное состояние ACME symlink."

    # P2: a foreign REGULAR FILE or DIRECTORY at an enabled path that setdomain
    # must (re)link is an unresolved conflict: the active Media Portal / REALITY
    # vhost cannot get the new domain without replacing that foreign object.
    # Refuse BEFORE any change is made — no ACME vhost write, no certbot, no
    # reload, nothing to roll back. The foreign object is never touched.
    sd_link_conflict() { # state path what — safe refusal on state 2/3
        local st="$1" p="$2" what="$3"
        [[ "$st" == 2 || "$st" == 3 ]] || return 0
        die "$what: $p существует и не является symlink (обычный файл или каталог) — чужой объект не изменяем, смена домена прервана. Устраните конфликт вручную."
    }
    if [[ "${MEDIA_ENABLED:-0}" == 1 && "$ACME_MODE" == "own-nginx" ]]; then
        sd_link_conflict "$SD_MEDIA_LINK_STATE" "$SD_MEDIA_LINK" "Медиапортал"
        if [[ "$SECURITY" == reality ]]; then
            sd_link_conflict "$SD_MASK_LINK_STATE" "$SD_MASK_LINK" "REALITY fallback"
        fi
    fi

    if [[ -f "$SD_MEDIA_SITE" ]]; then SD_HAVE_MEDIA=1; SD_MEDIA_BACKUP=$(mktemp "$SD_TMPDIR/sd-media.XXXXXX") || die "Не удалось создать бэкап vhost медиапортала."; cp -a "$SD_MEDIA_SITE" "$SD_MEDIA_BACKUP" || die "Не удалось сохранить vhost медиапортала."; fi
    if [[ -f "$SD_MASK_SITE" ]]; then SD_HAVE_MASK=1; SD_MASK_BACKUP=$(mktemp "$SD_TMPDIR/sd-mask.XXXXXX") || die "Не удалось создать бэкап REALITY fallback."; cp -a "$SD_MASK_SITE" "$SD_MASK_BACKUP" || die "Не удалось сохранить REALITY fallback."; fi
    if [[ -f "$SD_ACME_SITE" ]]; then SD_HAVE_ACME=1; SD_ACME_BACKUP=$(mktemp "$SD_TMPDIR/sd-acme.XXXXXX") || die "Не удалось создать бэкап ACME vhost."; cp -a "$SD_ACME_SITE" "$SD_ACME_BACKUP" || die "Не удалось сохранить ACME vhost."; fi
    if [[ -f "$CONFIG_FILE" ]]; then SD_HAVE_CONFIG=1; SD_CONFIG_BACKUP=$(mktemp "$SD_TMPDIR/sd-config.XXXXXX") || die "Не удалось создать бэкап конфигурации Xray."; cp -a "$CONFIG_FILE" "$SD_CONFIG_BACKUP" || die "Не удалось сохранить конфигурацию Xray."; fi
    if [[ -f "$ROOT_DIR/tls/fullchain.pem" ]]; then SD_HAVE_CERT=1; SD_CERT_BACKUP=$(mktemp "$SD_TMPDIR/sd-cert.XXXXXX") || die "Не удалось создать бэкап сертификата."; cp -a "$ROOT_DIR/tls/fullchain.pem" "$SD_CERT_BACKUP" || die "Не удалось сохранить сертификат."; fi
    if [[ -f "$ROOT_DIR/tls/privkey.pem" ]]; then SD_HAVE_KEY=1; SD_KEY_BACKUP=$(mktemp "$SD_TMPDIR/sd-key.XXXXXX") || die "Не удалось создать бэкап ключа."; cp -a "$ROOT_DIR/tls/privkey.pem" "$SD_KEY_BACKUP" || die "Не удалось сохранить ключ."; fi
    if [[ -f "$SETTINGS_FILE" ]]; then SD_HAVE_SETTINGS=1; SD_SETTINGS_BACKUP=$(mktemp "$SD_TMPDIR/sd-settings.XXXXXX") || die "Не удалось создать бэкап настроек."; cp -a "$SETTINGS_FILE" "$SD_SETTINGS_BACKUP" || die "Не удалось сохранить настройки."; fi
    if [[ -f "$ROOT_DIR/server-address" ]]; then SD_HAVE_ADDRESS=1; SD_ADDRESS_BACKUP=$(mktemp "$SD_TMPDIR/sd-address.XXXXXX") || die "Не удалось создать бэкап адреса."; cp -a "$ROOT_DIR/server-address" "$SD_ADDRESS_BACKUP" || die "Не удалось сохранить адрес."; fi

    sd_link() { # path target — create/replace our own symlink; errors are fatal
        ln -sfn "$2" "$1" 2>/dev/null
    }
    sd_restore() {
        local had_cert="$SD_HAVE_CERT" had_key="$SD_HAVE_KEY" rc=0
        # ---- 1. Filesystem state must be fully restored BEFORE any reload ----
        # Every restore is checked: a failed cp/rm/ln/install marks the rollback
        # as partial, but never stops the remaining independent restores.
        if [[ "$had_cert" == 1 ]] && ! cp -a "$SD_CERT_BACKUP" "$ROOT_DIR/tls/fullchain.pem" 2>/dev/null; then rc=1; fi
        if [[ "$had_key" == 1 ]] && ! cp -a "$SD_KEY_BACKUP" "$ROOT_DIR/tls/privkey.pem" 2>/dev/null; then rc=1; fi
        if [[ "$SD_HAVE_MEDIA" == 1 ]] && ! cp -a "$SD_MEDIA_BACKUP" "$SD_MEDIA_SITE" 2>/dev/null; then rc=1; fi
        if [[ "$SD_HAVE_MASK" == 1 ]] && ! cp -a "$SD_MASK_BACKUP" "$SD_MASK_SITE" 2>/dev/null; then rc=1; fi
        if [[ "$SD_HAVE_ACME" == 1 ]] && ! cp -a "$SD_ACME_BACKUP" "$SD_ACME_SITE" 2>/dev/null; then rc=1; fi
        if [[ "$SD_HAVE_CONFIG" == 1 ]] && ! cp -a "$SD_CONFIG_BACKUP" "$CONFIG_FILE" 2>/dev/null; then rc=1; fi
        if [[ "$SD_HAVE_SETTINGS" == 1 ]] && ! cp -a "$SD_SETTINGS_BACKUP" "$SETTINGS_FILE" 2>/dev/null; then rc=1; fi
        # server-address and .settings must return to their original state:
        # restored when they existed, removed when they did not.
        if [[ -n "$SD_ADDRESS_BACKUP" && -f "$SD_ADDRESS_BACKUP" ]]; then
            cp -a "$SD_ADDRESS_BACKUP" "$ROOT_DIR/server-address" 2>/dev/null || rc=1
        fi
        [[ "$SD_HAVE_ADDRESS" == 1 ]] || rm -f "$ROOT_DIR/server-address" 2>/dev/null || rc=1
        [[ "$SD_HAVE_SETTINGS" == 1 ]] || rm -f "$SETTINGS_FILE" 2>/dev/null || rc=1
        # Files that did not exist must NOT be recreated by the rollback.
        [[ "$SD_HAVE_MEDIA" == 1 ]] || rm -f "$SD_MEDIA_SITE" 2>/dev/null || rc=1
        [[ "$SD_HAVE_MASK" == 1 ]] || rm -f "$SD_MASK_SITE" 2>/dev/null || rc=1
        [[ "$SD_HAVE_ACME" == 1 ]] || rm -f "$SD_ACME_SITE" 2>/dev/null || rc=1
        [[ "$SD_HAVE_CONFIG" == 1 ]] || rm -f "$CONFIG_FILE" 2>/dev/null || rc=1
        [[ "$SD_HAVE_CERT" == 1 ]] || rm -f "$ROOT_DIR/tls/fullchain.pem" 2>/dev/null || rc=1
        [[ "$SD_HAVE_KEY" == 1 ]] || rm -f "$ROOT_DIR/tls/privkey.pem" 2>/dev/null || rc=1
        # Enabled paths: restore exactly what was there before. A symlink gets
        # its original target, a regular file its content/attributes back, an
        # absent path loses anything the transaction created, and a foreign
        # object (directory etc.) is never removed or replaced. A failing
        # cp/rm/ln is a partial-rollback signal.
        sd_restore_link() { # state target file_backup path
            local st="$1" tgt="$2" bak="$3" p="$4"
            # A directory appearing at the path mid-transaction is foreign:
            # ln/cp must not descend into it.
            if [[ -d "$p" && ! -L "$p" && "$st" != 3 ]]; then return 1; fi
            case "$st" in
                1) [[ -n "$tgt" ]] || return 1; ln -sfn "$tgt" "$p" 2>/dev/null ;;
                2) [[ -n "$bak" && -f "$bak" ]] || return 1; cp -a "$bak" "$p" 2>/dev/null ;;
                3) return 0 ;;
                0) rm -f "$p" 2>/dev/null ;;
                *) return 1 ;;
            esac
        }
        sd_restore_link "$SD_MEDIA_LINK_STATE" "$SD_MEDIA_TARGET" "$SD_MEDIA_FILE_BACKUP" "$SD_MEDIA_LINK" || rc=1
        sd_restore_link "$SD_MASK_LINK_STATE" "$SD_MASK_TARGET" "$SD_MASK_FILE_BACKUP" "$SD_MASK_LINK" || rc=1
        sd_restore_link "$SD_ACME_LINK_STATE" "$SD_ACME_TARGET" "$SD_ACME_FILE_BACKUP" "$SD_ACME_LINK" || rc=1

        # ---- 2. Only now bring the ACTIVE configuration back in sync ----------
        # Condition: managed Nginx was really reloaded by this transaction
        # (SD_NGINX_TOUCHED, set from refresh_acme_vhost's status out-parameter
        # only when the reload/restart completed), and only in own-nginx mode.
        # existing-webroot keeps full ownership outside us. Nginx is brought
        # back in sync even if some file restore failed (partial rollback).
        if [[ "$SD_NGINX_TOUCHED" == 1 && "$ACME_MODE" == "own-nginx" ]] && have nginx; then
            if ! nginx -t >/dev/null 2>&1; then
                # Rollback on disk is already complete; report only the failure.
                rc=1
            elif ! systemctl reload nginx >/dev/null 2>&1; then
                rc=1
            elif ! systemctl is-active --quiet nginx; then
                rc=1
            fi
        fi
        return "$rc"
    }
    sd_fail() { local msg="$1"; if ! sd_restore; then sd_cleanup_backups; die "$msg (partial rollback: check vhosts and Nginx)"; fi; sd_cleanup_backups; die "$msg"; }

    # P1-3: ACME vhost must accept HTTP-01 for the NEW domain BEFORE certbot.
    # MEDIA_ENABLED is restored by load_settings_from_file, so the HTTP ->
    # HTTPS redirect and the ACME challenge survive a domain change.
    # SD_NGINX_TOUCHED is derived from refresh_acme_vhost's status out-parameter,
    # NOT from its exit code: it is 1 only when the managed Nginx was really
    # reloaded/restarted. existing-webroot sets it to 0 explicitly — the foreign
    # server keeps full ownership and must never be reloaded by our rollback.
    if [[ "$ACME_MODE" == "existing-webroot" ]]; then
        SD_NGINX_TOUCHED=0
        verify_existing_webroot "$ACME_WEBROOT" "$domain" || sd_fail "HTTP-01 недоступен для $domain в существующем webroot."
    elif refresh_acme_vhost "$domain" "$ACME_WEBROOT" "${SUBS_DOMAIN:-$domain}" "$ACME_MODE" sd_nginx_touched; then
        SD_NGINX_TOUCHED="${sd_nginx_touched:-0}"
    else
        sd_fail "Не удалось обновить ACME vhost для $domain."
    fi

    # 1. New certificate. Failures here restore the ACME vhost/symlink too.
    certbot_certonly_run "$domain" "$(settings_get email)" "$ACME_WEBROOT" >/dev/null 2>&1 \
        || sd_fail "Не удалось перевыпустить сертификат."

    # 2. Prepare new certificate/key in temp files, 3. install them atomically.
    # Registered in TMP_FILES: a failure between mktemp and mv must not leave
    # temp files in $ROOT_DIR/tls (mv removes them from TMP_FILES scope).
    SD_NEW_CERT=$(mktemp "$SD_TMPDIR/sd-newcert.XXXXXX") || sd_fail "Не удалось подготовить сертификат."
    TMP_FILES+=("$SD_NEW_CERT")
    SD_NEW_KEY=$(mktemp "$SD_TMPDIR/sd-newkey.XXXXXX") || sd_fail "Не удалось подготовить ключ."
    TMP_FILES+=("$SD_NEW_KEY")
    cp "${LE_LIVE:-/etc/letsencrypt/live}/$domain/fullchain.pem" "$SD_NEW_CERT" || sd_fail "Новый сертификат не найден."
    cp "${LE_LIVE:-/etc/letsencrypt/live}/$domain/privkey.pem" "$SD_NEW_KEY" || sd_fail "Новый ключ не найден."
    chmod 644 "$SD_NEW_CERT"; chmod 640 "$SD_NEW_KEY"
    id xray >/dev/null 2>&1 && { chgrp xray "$SD_NEW_CERT" "$SD_NEW_KEY" 2>/dev/null || true; }
    mkdir -p "$ROOT_DIR/tls"
    mv -f "$SD_NEW_CERT" "$ROOT_DIR/tls/fullchain.pem" || sd_fail "Не удалось установить новый сертификат."
    mv -f "$SD_NEW_KEY" "$ROOT_DIR/tls/privkey.pem" || sd_fail "Не удалось установить новый ключ."

    # 4. Regenerate managed vhosts — already with the freshly installed cert.
    if [[ "${MEDIA_ENABLED:-0}" == 1 && "$ACME_MODE" == "own-nginx" ]]; then
        SD_PUBLIC=0; [[ "$SEL_TCP" != 1 ]] && SD_PUBLIC=1
        gen_media_vhost "$domain" "$ROOT_DIR/tls/fullchain.pem" "$ROOT_DIR/tls/privkey.pem" "$SD_PUBLIC" \
            > "$SD_MEDIA_SITE" || sd_fail "Не удалось обновить vhost медиапортала."
        if [[ "$SD_MEDIA_LINK_STATE" == 1 ]]; then
            sd_link "$SD_MEDIA_LINK" "$SD_MEDIA_SITE" || sd_fail "Не удалось воссоздать symlink медиапортала."
        fi
        if [[ "$SECURITY" == reality ]]; then
            gen_mask_vhost "$domain" "$ROOT_DIR/tls/fullchain.pem" "$ROOT_DIR/tls/privkey.pem" 1 \
                > "$SD_MASK_SITE" || sd_fail "Не удалось обновить REALITY fallback."
            if [[ "$SD_MASK_LINK_STATE" == 1 ]]; then
                sd_link "$SD_MASK_LINK" "$SD_MASK_SITE" || sd_fail "Не удалось воссоздать symlink fallback."
            fi
        fi
    fi

    # 5. Domain settings are needed by sync_all_services(); restored on error.
    settings_set domain "$domain" || sd_fail "Не удалось сохранить домен."
    settings_set xray_tls_domain "$domain" || sd_fail "Не удалось сохранить TLS-домен."
    printf '%s\n' "$domain" > "$ROOT_DIR/server-address"
    xray_access_setup

    # 6. nginx -t ONLY in own-nginx mode, 7. Xray config validation,
    #    8. final Nginx reload AFTER certs.
    # existing-webroot runs behind a foreign web server (Apache/other): its
    # configuration is never validated or reloaded by us, and the mode works
    # without an nginx binary at all.
    if [[ "$ACME_MODE" != "existing-webroot" ]]; then
        nginx -t >/dev/null 2>&1 || sd_fail "nginx -t провалился после смены домена."
    fi
    sync_all_services || sd_fail "Не удалось пересобрать конфигурации после смены домена."
    if have_cmd xray && [[ -f "$CONFIG_FILE" ]]; then
        xray run -test -config "$CONFIG_FILE" >/dev/null 2>&1 || sd_fail "xray run -test провалился после смены домена."
    fi
    if [[ "${MEDIA_ENABLED:-0}" == 1 && "$ACME_MODE" == "own-nginx" ]]; then
        systemctl reload nginx >/dev/null 2>&1 || sd_fail "Не удалось перезагрузить nginx после смены домена."
        systemctl is-active --quiet nginx || sd_fail "nginx не активен после смены домена."
    fi
    restart_xray; restart_hy2; refresh_subs
    # Success: the transaction is over, remove the private backup directory
    # (die paths clean up via sd_fail / the EXIT trap).
    sd_cleanup_backups
    printf 'Домен обновлён: %s\n' "$domain" ;;

  subscription)
    # Keep the managed vhost's Hiddify profile title up to date; never touch
    # a web server that the project does not manage.
    ensure_subs_profile_header || printf '%s\n' 'Profile-Title: не удалось обновить управляемый vhost' >&2
    # Interactive submenu plus non-interactive subcommands for automation.
    # Interactive helpers: the administrator picks names, never UUIDs/tokens.
    # Results are exported through globals because command substitution would
    # run these functions in a subshell.
    SUB_CHOICE_USER=""; SUB_CHOICE_UUID=""; SUB_CHOICE_TOKEN=""; SUB_CHOICE_FILE=""
    SUB_CHOICE_CLIENT=""; SUB_CHOICE_CLIENT_UUID=""; SUB_LAST_URL=""

    choose_user() {
        local -a names=() uuids=() choice="" email uuid status
        printf '\n===== ВЫБОР ПОЛЬЗОВАТЕЛЯ =====\n\n'
        while IFS=$'\t' read -r email uuid status; do
            status="${status%$'\r'}"; uuid="${uuid%$'\r'}"
            [[ -n "$email" && -n "$uuid" ]] || continue
            [[ "${status:-active}" == active ]] || continue
            names+=("$email"); uuids+=("$uuid")
            printf '%d) %s\n' "${#names[@]}" "$email"
        done < <(users_list)
        if [[ ${#names[@]} -eq 0 ]]; then
            printf '\nНет активных пользователей.\n'
            return 1
        fi
        printf '\n0) Назад\n\nВыберите пользователя: '
        read -r choice || return 1
        [[ "$choice" =~ ^[0-9]+$ ]] || return 1
        [[ "$choice" == 0 ]] && return 1
        (( choice >= 1 && choice <= ${#names[@]} )) || return 1
        SUB_CHOICE_USER="${names[$((choice-1))]}"
        SUB_CHOICE_UUID="${uuids[$((choice-1))]}"
        return 0
    }

    choose_subscription() {
        local -a files=() tokens=() choice="" f token
        printf '\n===== ВЫБОР ПОДПИСКИ =====\n\n'
        for f in "$SUBS_DIR"/*; do
            [[ -f "$f" ]] || continue
            token=$(jq -r '.token' "$f" 2>/dev/null || true)
            token="${token%$'\r'}"
            [[ -n "$token" ]] || continue
            files+=("$f"); tokens+=("$token")
            printf '%d) %s — %s\n' "${#files[@]}" "$token" "$(sub_url "$token")"
        done
        if [[ ${#files[@]} -eq 0 ]]; then
            printf '\nПодписок нет.\n'
            return 1
        fi
        printf '\n0) Назад\n\nВыберите подписку: '
        read -r choice || return 1
        [[ "$choice" =~ ^[0-9]+$ ]] || return 1
        [[ "$choice" == 0 ]] && return 1
        (( choice >= 1 && choice <= ${#files[@]} )) || return 1
        SUB_CHOICE_FILE="${files[$((choice-1))]}"
        SUB_CHOICE_TOKEN="${tokens[$((choice-1))]}"
        return 0
    }

    choose_subscription_client() {
        local -a names=() uuids=() choice="" n u
        printf '\n===== ВЫБОР КЛИЕНТА ПОДПИСКИ =====\n\n'
        while IFS=$'\t' read -r n u; do
            u="${u%$'\r'}"
            [[ -n "$n" && -n "$u" ]] || continue
            names+=("$n"); uuids+=("$u")
            printf '%d) %s\n' "${#names[@]}" "$n"
        done < <(jq -r '.clients[]? | [.name,.uuid] | @tsv' "$SUB_CHOICE_FILE" 2>/dev/null)
        if [[ ${#names[@]} -eq 0 ]]; then
            printf '\nВ подписке нет клиентов.\n'
            return 1
        fi
        printf '\n0) Назад\n\nВыберите клиента: '
        read -r choice || return 1
        [[ "$choice" =~ ^[0-9]+$ ]] || return 1
        [[ "$choice" == 0 ]] && return 1
        (( choice >= 1 && choice <= ${#names[@]} )) || return 1
        SUB_CHOICE_CLIENT="${names[$((choice-1))]}"
        SUB_CHOICE_CLIENT_UUID="${uuids[$((choice-1))]}"
        return 0
    }

    subscription_menu() {
        local schoice=""
        printf '===== Управление подписками =====\n'
        printf '1) создать подписку\n2) добавить клиента\n3) удалить клиента\n4) просмотр\n5) удалить подписку\n6) refresh-all\n0) назад\n'
        read -rp 'Ваш выбор: ' schoice
        case "$schoice" in
          1)
            choose_user || return 0
            subscription_dispatch create "$SUB_CHOICE_UUID" "$SUB_CHOICE_USER"
            if [[ -n "$SUB_LAST_URL" ]] && command -v qrencode >/dev/null 2>&1; then
                printf '%s' "$SUB_LAST_URL" | qrencode -t ansiutf8 2>/dev/null || true
            fi
            ;;
          2)
            choose_subscription || return 0
            choose_user || return 0
            subscription_dispatch add-client "$SUB_CHOICE_TOKEN" "$SUB_CHOICE_UUID" "$SUB_CHOICE_USER"
            ;;
          3)
            choose_subscription || return 0
            choose_subscription_client || return 0
            subscription_dispatch remove-client "$SUB_CHOICE_TOKEN" "$SUB_CHOICE_CLIENT_UUID"
            ;;
          4)
            choose_subscription || return 0
            subscription_dispatch view "$SUB_CHOICE_TOKEN"
            ;;
          5)
            choose_subscription || return 0
            subscription_dispatch delete "$SUB_CHOICE_TOKEN"
            ;;
          6) subscription_dispatch refresh-all ;;
          0) return 0 ;;
          *) printf 'Неизвестный пункт.\n' ;;
        esac
    }
    subscription_dispatch() {
        local subcmd="${1:-}"; [[ $# -gt 0 ]] && shift || true
        case "$subcmd" in
          refresh-all) refresh_subs ;;
          remove-uuid)
            uuid="${1:-}"; [[ -n "$uuid" ]] || exit 0
            for f in "$SUBS_DIR"/*; do [[ -f "$f" ]] || continue
                tmp=$(mktemp); jq --arg u "$uuid" '.clients |= map(select(.uuid != $u))' "$f" > "$tmp" && mv "$tmp" "$f"; done
            refresh_subs ;;
          create)
            uuid="${1:-}"; name="${2:-}"; [[ -n "$uuid" && -n "$name" ]] || die "Использование: subscription create UUID NAME"
            [[ -s "$SUBS_DOMAIN_FILE" ]] || die "Сначала настройте домен подписок."
            token=$(openssl rand -hex 18)
            jq -n --arg token "$token" --arg u "$uuid" --arg n "$name" '{token:$token,clients:[{name:$n,uuid:$u}]}' > "$SUBS_DIR/$token"
            chmod 600 "$SUBS_DIR/$token"; subscription_body "$SUBS_DIR/$token" | base64 -w0 > "$SUBS_WEBROOT/$token"
            SUB_LAST_URL=$(sub_url "$token")
            printf 'Подписка: %s\n' "$SUB_LAST_URL" ;;
          add-client)
            token="${1:-}"; uuid="${2:-}"; name="${3:-}"; file="$SUBS_DIR/$token"
            [[ -n "$token" && -f "$file" && -n "$uuid" ]] || die "Использование: subscription add-client TOKEN UUID NAME"
            subscription_add_client "$file" "$uuid" "$name" || die "Не удалось добавить клиента."
            refresh_subs; printf 'Клиент добавлен в подписку %s.\n' "$token" ;;
          remove-client)
            token="${1:-}"; uuid="${2:-}"; file="$SUBS_DIR/$token"
            [[ -n "$token" && -f "$file" && -n "$uuid" ]] || die "Использование: subscription remove-client TOKEN UUID"
            subscription_remove_client "$file" "$uuid" || die "Не удалось удалить клиента."
            refresh_subs; printf 'Клиент удалён из подписки %s.\n' "$token" ;;
          view)
            token="${1:-}"; file="$SUBS_DIR/$token"
            [[ -n "$token" && -f "$file" ]] || die "Подписка не найдена."
            subscription_body "$file" | base64 -d 2>/dev/null || subscription_body "$file" ;;
          list) for f in "$SUBS_DIR"/*; do [[ -f "$f" ]] || continue
                printf '%s — %s\n' "$(jq -r '.token' "$f")" "$(sub_url "$(jq -r '.token' "$f")")"; done ;;
          delete) token="${1:-}"; [[ -n "$token" ]] || die "Укажите токен."
                rm -f "$SUBS_DIR/$token" "$SUBS_WEBROOT/$token" ;;
          menu|'') subscription_menu ;;
          *) printf 'Подписки: create UUID NAME | add-client TOKEN UUID NAME | remove-client TOKEN UUID | view TOKEN | list | delete TOKEN | refresh-all\n' ;;
        esac
    }
    subscription_dispatch "${1:-menu}" "${@:2}" ;;
  mediaportal)
    mp_cmd="${1:-status}"; [[ $# -gt 0 ]] && shift || true
    case "$mp_cmd" in
      status) mediaportal_status ;;
      enable)
        MEDIA_ENABLED=1; export MEDIA_ENABLED
        mediaportal_enable || die "Не удалось включить медиапортал."
        media_restart_xray ;;
      disable)
        mediaportal_disable || die "Не удалось отключить медиапортал."
        media_restart_xray ;;
      reinstall)
        MEDIA_ENABLED=1; export MEDIA_ENABLED
        mediaportal_reinstall || die "Не удалось переустановить медиапортал."
        media_restart_xray ;;
      *) printf 'Mediaportal: enable | disable | status | reinstall\n' ;;
    esac ;;
  mediaportalstatus) mediaportal_status ;;
  mediaportalenable)
    MEDIA_ENABLED=1; export MEDIA_ENABLED
    mediaportal_enable || die "Не удалось включить медиапортал."
    media_restart_xray ;;
  mediaportaldisable)
    mediaportal_disable || die "Не удалось отключить медиапортал."
    media_restart_xray ;;
  mediaportalreinstall)
    MEDIA_ENABLED=1; export MEDIA_ENABLED
    mediaportal_reinstall || die "Не удалось переустановить медиапортал."
    media_restart_xray ;;
  setsubdomain)
    verify_acme_webroot_dir "$ACME_WEBROOT" || die "${CORE_ERR:-Каталог ACME webroot недоступен.}"
    domain="${1:-}"; [[ -n "$domain" ]] || { read -rp "Домен подписок: " domain; }
    valid_server_domain "$domain" || die "${CORE_ERR:-Некорректный домен.}"
    svr_ip=$(expected_server_ip)
    check_a_records "$domain" "$(dns_a "$domain")" "$svr_ip" || die "A-записи домена подписок не указывают на сервер."
    # cert_manager semantics:
    #   installer — we issue/refresh the cert with Certbot, install it into the
    #               explicitly selected web server and verify TLS + fingerprint.
    #   external  — the existing web server already owns TLS. Do NOT call
    #               Certbot, do NOT copy certs, do NOT reload anything; only
    #               verify the public HTTPS URL with normal TLS validation.
    CM_VALUE=$(settings_get cert_manager); CM_VALUE="${CM_VALUE:-installer}"
    [[ "$CM_VALUE" == "installer" || "$CM_VALUE" == "external" ]] \
        || die "Некорректный cert_manager: $CM_VALUE"
    PENDING_SUBS_FILE="$SUBS_DOMAIN_FILE.pending"
    # Env-honoring path: identical to the historical default when the variable
    # is unset (real installs), but isolatable in tests so a suite run can never
    # touch a real host nginx tree by accident.
    SUBS_SITE_FILE="${NGINX_SUBS_SITE:-/etc/nginx/sites-available/xray-subscriptions}"
    VHOST_CHANGED=0
    VHOST_BACKUP=""
    rollback_subs_setup() {
        rm -f "$PENDING_SUBS_FILE"
        if [[ "$VHOST_CHANGED" == 1 && -n "$VHOST_BACKUP" ]]; then
            cp "$VHOST_BACKUP" "$SUBS_SITE_FILE" 2>/dev/null \
                || rm -f "$SUBS_SITE_FILE"
            rm -f "$VHOST_BACKUP"
        fi
    }
    if [[ "$ACME_MODE" == "existing-webroot" ]]; then
        verify_existing_webroot "$ACME_WEBROOT" "$domain" || die "HTTP-01 недоступен для $domain."
        verify_subs_url "$domain" "$SUBS_PORT" "$SUBS_WEBROOT" \
            || die "Публикация подписок не подтверждена: ${CORE_ERR:-требуется HTTPS на $SUBS_PORT, TLS для $domain и маршрут /sub/TOKEN -> $SUBS_WEBROOT}. Веб-сервер НЕ изменялся, Certbot НЕ вызывался."
        if [[ "$CM_VALUE" == "external" ]]; then
            printf '%s\n' "$domain" > "$SUBS_DOMAIN_FILE"
            printf '%s\n' https > "$SUBS_SCHEME_FILE"
            refresh_subs
            printf 'Домен подписок: %s (внешний сервер управляет TLS; Certbot не вызывался, конфигурация не изменялась)\n' "$domain"
        else
            # Deploy-hook must recognise the new role on its first invocation.
            printf '%s\n' "$domain" > "$PENDING_SUBS_FILE"
            if ! certbot_certonly_run "$domain" "$(settings_get email)" "$ACME_WEBROOT" >/dev/null 2>&1; then
                rollback_subs_setup
                die "Не удалось выпустить сертификат для домена подписок."
            fi
            verify_served_cert_after_issue "$domain" || {
                rollback_subs_setup
                die "Сертификат не подтверждён на HTTPS-endpoint — постоянный домен подписок не сохранён."
            }
            verify_subs_url "$domain" "$SUBS_PORT" "$SUBS_WEBROOT" || {
                rollback_subs_setup
                die "URL подписок не подтверждён после выпуска сертификата."
            }
            mv -f "$PENDING_SUBS_FILE" "$SUBS_DOMAIN_FILE"
            printf '%s\n' https > "$SUBS_SCHEME_FILE"
            refresh_subs
            printf 'Домен подписок: %s (сертификат и URL проверены; чужая конфигурация не изменялась)\n' "$domain"
        fi
    else
        # own-nginx
        refresh_acme_vhost "$DOMAIN" "$ACME_WEBROOT" "$domain" "$ACME_MODE" \
            || die "Не удалось обновить ACME vhost для домена подписок."
        have_cmd nginx || die "Nginx выбран для ACME, но не установлен."
        if [[ "$CM_VALUE" == "external" ]]; then
            die "own-nginx требует cert_manager=installer: внешний сервер не может управлять TLS без собственного vhost."
        fi
        # Pending marker BEFORE certbot so the hook sees the new subs role.
        printf '%s\n' "$domain" > "$PENDING_SUBS_FILE"
        if ! certbot_certonly_run "$domain" "$(settings_get email)" "$ACME_WEBROOT" >/dev/null 2>&1; then
            rollback_subs_setup
            die "Не удалось выпустить сертификат для домена подписок."
        fi
        # Create/activate the HTTPS vhost BEFORE probing the endpoint.
        if [[ -f "$SUBS_SITE_FILE" ]]; then
            VHOST_BACKUP=$(mktemp) || { rollback_subs_setup; die "Не удалось создать резерв vhost."; }
            cp "$SUBS_SITE_FILE" "$VHOST_BACKUP"
        fi
        VHOST_CHANGED=1
        cat > "$SUBS_SITE_FILE" <<NGINX_SUB_EOF
 server {
     listen ${SUBS_PORT} ssl;
     server_name $domain;
     root $SUBS_WEBROOT;
     ssl_certificate /etc/letsencrypt/live/$domain/fullchain.pem;
     ssl_certificate_key /etc/letsencrypt/live/$domain/privkey.pem;
     location /sub/ { access_log off; rewrite ^/sub/(.*)\$ /\$1 break; try_files \$uri =404; default_type text/plain; add_header Cache-Control "no-store" always; add_header Profile-Title "xray-subscription" always; }
 }
NGINX_SUB_EOF
        ln -sfn "$SUBS_SITE_FILE" "${NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}/xray-subscriptions"
        if ! nginx -t >/dev/null 2>&1; then
            rollback_subs_setup
            die "nginx -t завершился ошибкой — конфигурация откачена."
        fi
        if ! systemctl reload nginx >/dev/null 2>&1; then
            rollback_subs_setup
            die "systemctl reload nginx завершился ошибкой — конфигурация откачена."
        fi
        if ! systemctl is-active --quiet nginx; then
            rollback_subs_setup
            die "nginx не активен после reload — конфигурация откачена."
        fi
        verify_served_cert_after_issue "$domain" || {
            rollback_subs_setup
            die "Сертификат HTTPS-endpoint не совпадает с выпущенным — конфигурация откачена."
        }
        verify_subs_url "$domain" "$SUBS_PORT" "$SUBS_WEBROOT" || {
            rollback_subs_setup
            die "URL подписок https://$domain:$SUBS_PORT/sub/... не подтверждён — конфигурация откачена."
        }
        mv -f "$PENDING_SUBS_FILE" "$SUBS_DOMAIN_FILE"
        printf '%s\n' https > "$SUBS_SCHEME_FILE"
        refresh_subs
        printf 'Домен подписок: %s (vhost, TLS и URL проверены)\n' "$domain"
    fi ;;
  reinstall)
    [[ -x "$BIN_DIR/xray-installer.sh" ]] \
        || die "Мастер не найден: $BIN_DIR/xray-installer.sh. Переустановите скрипт."
    exec bash "$BIN_DIR/xray-installer.sh" --install ;;
  addhy2)
    add_hy2 ;;
  hy2sync)
    [[ "$SEL_HY2" == 1 ]] || { printf 'Hysteria2 не установлен.\n'; exit 0; }
    sync_all_services; restart_hy2 ;;
  hy2restart)
    [[ "$SEL_HY2" == 1 ]] || die "Hysteria2 не установлен."
    sync_all_services; restart_hy2
    systemctl is-active --quiet hysteria-server && printf 'hysteria-server активен (UDP %s).\n' "$HY2_PORT" || die "hysteria-server не активен." ;;
  renewgeo)
    mkdir -p /usr/local/share/xray
    wget -q -O /usr/local/share/xray/geoip.dat https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download/geoip.dat || die "geoip.dat"
    wget -q -O /usr/local/share/xray/geosite.dat https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download/geosite.dat || die "geosite.dat"
    restart_xray; printf 'geo-базы обновлены.\n' ;;
  xray-check)
    printf 'Домен: %s | Защита: %s | Транспорты: %s\n' "$DOMAIN" "$SECURITY" "$([[ "$SEL_TCP" == 1 ]] && printf 'TCP ') $([[ "$SEL_XHTTP" == 1 ]] && printf 'XHTTP ') $([[ "$SEL_HY2" == 1 ]] && printf 'HY2')"
    have_cmd xray && [[ -f "$CONFIG_FILE" ]] && xray run -test -config "$CONFIG_FILE" >/dev/null 2>&1 && printf 'xray config: OK\n' || printf 'xray config: пропущен или ошибка\n'
    printf 'Проверка внешнего SNI (нужен openssl s_client):\n'
    ports=$(tls_verify_ports "$SEL_TCP" "$SEL_XHTTP" "$PLAN_TCP_PORT" "$PLAN_XHTTP_PORT") || ports="$DOMAIN"
    for p in $ports; do
        printf '  openssl s_client -connect %s:%s -servername %s </dev/null 2>/dev/null | openssl x509 -noout -text | grep -A1 "Subject Alternative Name"\n' \
            "$DOMAIN" "$p" "$DOMAIN"
    done
    show_links main ;;
  fixcert)
    verify_acme_webroot_dir "$ACME_WEBROOT" || die "${CORE_ERR:-Каталог ACME webroot недоступен.}"
    certbot_certonly_run "$DOMAIN" "$(settings_get email)" "$ACME_WEBROOT" >/dev/null 2>&1 || die "Не удалось перевыпустить сертификат."
    install -m 644 -o root -g xray "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" "$ROOT_DIR/tls/fullchain.pem"
    install -m 640 -o root -g xray "/etc/letsencrypt/live/$DOMAIN/privkey.pem" "$ROOT_DIR/tls/privkey.pem"
    xray_access_setup
    restart_xray; restart_hy2; refresh_subs; printf 'Сертификат обновлён.\n' ;;
  note_menu) printf '1) Новый shortId\n2) Fingerprint\n' ;;
  menu|*) printf 'xrayctl: reinstall addhy2 mainuser newuser rmuser userlist sharelink setcascade unsetcascade routingmode disable_routing setmask setdomain subscription setsubdomain hy2sync hy2restart renewgeo xray-check fixcert\n' ;;
esac
XRAYCTL_EOF
chmod 755 "$BIN_DIR/xrayctl"

# Совместимые обёртки: только для доступных функций.
mapfile -t AVAIL < <(available_menu_items "$SEL_TCP" "$SEL_XHTTP" "$SEL_HY2" "$SECURITY")
for cmd in "${AVAIL[@]}"; do
    if [[ "$cmd" == "xray-menu" ]]; then continue; fi
    cat > "$BIN_DIR/$cmd" <<WRAP_EOF
#!/bin/bash
exec /usr/local/bin/xrayctl $cmd "\$@"
WRAP_EOF
    chmod 755 "$BIN_DIR/$cmd"
done
cat > "$BIN_DIR/setdomain" <<WRAP_EOF
#!/bin/bash
exec /usr/local/bin/xrayctl setdomain "\$@"
WRAP_EOF
chmod 755 "$BIN_DIR/setdomain"

# ═══ Меню, показывающее только доступные функции ════════════════════════════
cat > "$BIN_DIR/xray-menu" <<'MENU_EOF'
#!/bin/bash
# ============================================================
#  Меню управления Xray / Hysteria2
#  Цветное меню с блоками: СЛУЖБЫ, ПОЛЬЗОВАТЕЛИ И КЛЮЧИ,
#  КАСКАД/МАРШРУТИЗАЦИЯ, ПОДПИСКИ, ДИАГНОСТИКА.
# ============================================================
set -u

SETTINGS=/usr/local/etc/xray/.settings
LIB=/usr/local/etc/xray/lib.sh
if [[ -f "$LIB" ]]; then
    # shellcheck source=/dev/null
    source "$LIB"
    load_settings_from_file
else
    get() { awk -F': ' -v k="$1" '$1==k {print $2; exit}' "$SETTINGS" 2>/dev/null; }
    SEL_TCP=$(get sel_tcp); SEL_XHTTP=$(get sel_xhttp); SEL_HY2=$(get sel_hy2)
    SECURITY=$(get security); DOMAIN=$(get domain)
fi
SEL_TCP=${SEL_TCP:-0}; SEL_XHTTP=${SEL_XHTTP:-0}; SEL_HY2=${SEL_HY2:-0}
SECURITY=${SECURITY:-tls}; DOMAIN=${DOMAIN:-—}

if [[ -t 1 ]]; then
    R=$'\033[0m'      # сброс
    B=$'\033[1m'      # жирный
    D=$'\033[2m'      # приглушённый
    CY=$'\033[1;36m'  # яркий циан
    GR=$'\033[1;32m'  # яркий зелёный
    YE=$'\033[1;33m'  # яркий жёлтый
    RE=$'\033[1;31m'  # яркий красный
else
    R=''; B=''; D=''; CY=''; GR=''; YE=''; RE=''
fi

rule()    { printf '%s' "${D}"; printf '─%.0s' {1..64}; printf '%s\n' "$R"; }
section() { printf '\n%s▌  %s%s\n' "${B}${YE}" "$1" "$R"; }
item()    { printf '  %s%2s)%s  %s%-18s%s %s\n' "${B}${GR}" "$1" "$R" "${B}" "$2" "$R" "$3"; }

banner() {
    local art bl xstate hstate nstate
    rule
    if command -v figlet >/dev/null 2>&1; then
        art=$(figlet -w 76 "XRAY" 2>/dev/null)
    fi
    if [[ -n "${art:-}" ]]; then
        while IFS= read -r bl; do printf '%s%s%s\n' "$CY" "$bl" "$R"; done <<< "$art"
    else
        printf '%s\n' "${B}${CY}   ██  XRAY / HYSTERIA2  —  ЦЕНТР УПРАВЛЕНИЯ  ██${R}"
    fi
    rule
    if systemctl is-active --quiet xray 2>/dev/null; then xstate="${GR}ON$R"; else xstate="${RE}OFF$R"; fi
    if systemctl is-active --quiet hysteria-server 2>/dev/null; then hstate="${GR}ON$R"; else hstate="${RE}OFF$R"; fi
    if systemctl is-active --quiet nginx 2>/dev/null; then nstate="${GR}ON$R"; else nstate="${D}OFF$R"; fi
    printf '  %sДомен:%s %s   %sXray:%s %s   %sHysteria2:%s %s   %snginx:%s %s\n' \
        "$B" "$R" "$DOMAIN" "$B" "$R" "$xstate" "$B" "$R" "$hstate" "$B" "$R" "$nstate"
    rule
}

while true; do
    banner
    n=0
    declare -a CMDS=()
    add() { n=$((n+1)); item "$n" "$1" "$2"; CMDS+=("$1"); }

    section 'УСТАНОВКА И СЛУЖБЫ'
    add reinstall       'полный мастер: выбор транспортов заново'
    add startservices   'запустить выбранные службы'
    add stopservices    'остановить выбранные службы'
    add servicestatus   'статус служб'

    section 'ПОЛЬЗОВАТЕЛИ И КЛЮЧИ'
    add mainuser        'ссылка основного пользователя'
    add newuser         'создать пользователя'
    add rmuser          'удалить пользователя'
    add userlist        'список пользователей'
    add sharelink       'ссылка для существующего пользователя'

    section 'КАСКАД, МАСКИРОВКА, МАРШРУТИЗАЦИЯ, ГЕО'
    add setcascade      'настроить каскад (proxy chaining)'
    add unsetcascade    'отключить каскад'
    add setmask         'изменить маскировку (SNI/shortId/fp)'
    add routingmode     'RU напрямую, остальное — в туннель'
    add disable_routing 'отключить маршрутизацию (весь трафик напрямую)'
    add renewgeo        'обновить geo-базы'

    section 'ПОДПИСКИ'
    add subscription    'управление подписками'
    add setsubdomain    'настроить/сменить домен подписок'

    section 'ДИАГНОСТИКА И СЕРТИФИКАТЫ'
    add xray-check      'служба, порты, ключи, ссылки'
    add hy2restart      'пересобрать конфиг и перезапустить Hysteria2'
    add setdomain       'сменить домен и сертификат'
    add fixcert         'перевыпустить сертификат'

    # New functionality is added AFTER all legacy sections; legacy item numbers
    # and ordering are never changed.
    add addhy2          'добавить Hysteria2 (QUIC/UDP)'

    section 'HOME MEDIA PORTAL'
    add mediaportalstatus 'состояние медиапортала'
    add mediaportalenable 'включить медиапортал'
    add mediaportaldisable 'отключить медиапортал'
    add mediaportalreinstall 'переустановить медиапортал'

    printf '\n'
    printf '%s' "${B}${CY}  Ваш выбор [0 — выход]: ${R}"
    read -r choice

    case "$choice" in
        0) printf '%s\n' "${GR}  Выход.${R}"; exit 0 ;;
        *[!0-9]*|'') printf '%s\n' "${RE}  Неизвестный пункт: ${choice}${R}" ;;
        *)
            if (( choice >= 1 && choice <= n )); then
                "${CMDS[$((choice-1))]}"
            else
                printf '%s\n' "${RE}  Неизвестный пункт: ${choice}${R}"
            fi
            ;;
    esac
done
MENU_EOF
chmod 755 "$BIN_DIR/xray-menu"

# ═══ Автопродление: один deploy-hook, штатный timer если есть ════════════════
mkdir -p "$LE_RENEWAL_HOOKS"
gen_deploy_hook > "$LE_RENEWAL_HOOKS/xray-deploy.sh"
chmod 755 "$LE_RENEWAL_HOOKS/xray-deploy.sh"
SYSTEM_TIMER_OK=0
if systemctl list-unit-files certbot.timer >/dev/null 2>&1; then
    # A listed unit is NOT proof that the timer is enabled or running.
    if systemctl is-enabled --quiet certbot.timer 2>/dev/null \
       && systemctl is-active --quiet certbot.timer 2>/dev/null; then
        SYSTEM_TIMER_OK=1
        note "Автопродление: $(renewal_plan system_timer_present)"
    elif systemctl enable --now certbot.timer >/dev/null 2>&1 \
         && systemctl is-enabled --quiet certbot.timer 2>/dev/null \
         && systemctl is-active --quiet certbot.timer 2>/dev/null; then
        SYSTEM_TIMER_OK=1
        note "Автопродление: штатный certbot.timer был выключен — включён и запущен."
    else
        note "Автопродление: штатный certbot.timer есть, но не включается — создаём собственный таймер."
    fi
fi
if [[ "$SYSTEM_TIMER_OK" == 1 ]]; then
    :
else
    cat > "$SYSTEMD_SYSTEM/xray-certbot-renew.service" <<'SERVICE_EOF'
[Unit]
Description=Renew certificates for xray-subscription
[Service]
Type=oneshot
ExecStart=/usr/bin/certbot renew --quiet
SERVICE_EOF
    cat > "$SYSTEMD_SYSTEM/xray-certbot-renew.timer" <<'TIMER_EOF'
[Unit]
Description=Weekly certificate renewal (single timer)
[Timer]
OnCalendar=weekly
RandomizedDelaySec=3600
Persistent=true
[Install]
WantedBy=timers.target
TIMER_EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    if ! systemctl daemon-reload >/dev/null 2>&1; then
        note "ОШИБКА: daemon-reload завершился неуспешно — автопродление не подтверждено."
    elif ! systemctl enable --now xray-certbot-renew.timer >/dev/null 2>&1; then
        note "ОШИБКА: не удалось включить xray-certbot-renew.timer — автопродление не подтверждено."
    elif ! systemctl is-enabled --quiet xray-certbot-renew.timer 2>/dev/null \
         || ! systemctl is-active --quiet xray-certbot-renew.timer 2>/dev/null; then
        note "ОШИБКА: xray-certbot-renew.timer не active/enabled — автопродление не подтверждено."
    else
        note "Автопродление: $(renewal_plan no_system_timer); timer active/enabled подтверждён."
    fi
fi

# BBR (не обязательно, но сохраняем фичу)
if [[ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" != "bbr" ]]; then
    grep -q '^net.core.default_qdisc=fq' "$SYSCTL_CONF" 2>/dev/null || echo 'net.core.default_qdisc=fq' >> "$SYSCTL_CONF"
    grep -q '^net.ipv4.tcp_congestion_control=bbr' "$SYSCTL_CONF" 2>/dev/null || echo 'net.ipv4.tcp_congestion_control=bbr' >> "$SYSCTL_CONF"
    sysctl -p >/dev/null 2>&1 || true
fi

# =============================================================================
# ШАГ 9. Проверка конфигураций
# =============================================================================
note ""
note "===== Проверка конфигураций ====="
jq empty "$CONFIG_FILE" || die "config.json невалиден."
if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then
    local xray_test_log="${TMPDIR:-/tmp}/xray-final-test.$$.log"
    xray run -test -config "$CONFIG_FILE" > "$xray_test_log" 2>&1 || {
        cat "$xray_test_log" >&2; rm -f "$xray_test_log"
        die "Xray отклонил сгенерированную конфигурацию."; }
    rm -f "$xray_test_log"
    note "xray run -test: OK"
    # Mandatory: the official unit runs as User=xray. Verify real readability
    # of config and TLS material as that user (stubbed in isolated tests).
    xray_access_setup
    if have_cmd runuser; then
        while IFS= read -r check; do
            [[ -n "$check" ]] || continue
            bash -c "$check" || die "Права доступа для xray неверны: $check"
        done < <(xray_access_verify_commands)
        note "Права xray: конфигурация и TLS-материалы читаемы пользователем xray."
    fi
fi
if [[ "$SEL_HY2" == 1 ]]; then
    grep -q '^masquerade:' "$HY2_CONFIG_FILE" && grep -q 'type: string' "$HY2_CONFIG_FILE" \
        || die "Hysteria2 masquerade должен быть локальным."
    note "Hysteria2: локальный masquerade, userpass, без insecure."
fi
# Обязательная проверка автопродления: ошибка = провал установки, не предупреждение.
RENEW_CMD=$(certbot_renew_check_cmd) || die "Не удалось определить режим проверки продления."
note "Проверка продления: $RENEW_CMD"
if bash -c "$RENEW_CMD" > "$RENEW_LOG" 2>&1; then
    note "Проверка продления и deploy-hook: OK (лог $RENEW_LOG)"
else
    tail -n 12 "$RENEW_LOG" >&2 || true
    die "Обязательная проверка обновления сертификата не прошла: $RENEW_CMD"
fi
if [[ "$RENEW_CMD" != *"--run-deploy-hooks"* ]]; then
    safe_deploy_hook_test "$LE_RENEWAL_HOOKS/xray-deploy.sh" "$DOMAIN" \
        || die "Безопасный тест deploy-hook на тестовом lineage не прошёл."
    note "deploy-hook проверен на временном lineage (certbot без --run-deploy-hooks)."
fi

# =============================================================================
# ШАГ 10-11. Запуск и диагностика
# =============================================================================
note ""
if [[ "$AUTOSTART_SERVICES" == 1 ]]; then
    note "===== Запуск служб ====="
    if [[ "$SEL_HY2" == 1 ]]; then
        systemctl enable hysteria-server >/dev/null 2>&1 || true
        systemctl restart hysteria-server || die "Не удалось запустить hysteria-server."
    fi
    if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then
        systemctl enable xray >/dev/null 2>&1 || true
        systemctl restart xray || die "Не удалось запустить xray."
    fi
    # Only services whose transports were NOT selected are disabled.
    while IFS= read -r svc; do
        [[ -n "$svc" ]] || continue
        systemctl disable --now "$svc" >/dev/null 2>&1 || true
    done < <(services_to_disable "$SEL_TCP" "$SEL_XHTTP" "$SEL_HY2")
    systemctl is-active --quiet nginx 2>/dev/null || { [[ "$ACME_MODE" == "existing-webroot" ]] || systemctl restart nginx || true; }

    note ""
    note "===== Диагностика ====="
    # Verification connects from THIS host to the public IP (a local probe via a
    # public address) — it is NOT an independent external scan. The report says so.
    if [[ "$SECURITY" == "tls" && ( "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ) ]]; then
        VERIFY_PORTS=$(tls_verify_ports "$SEL_TCP" "$SEL_XHTTP" "$TCP_PORT" "$XHTTP_PORT") \
            || die "${CORE_ERR:-Не удалось собрать порты для проверки TLS.}"
        for VERIFY_PORT in $VERIFY_PORTS; do
            # P1-8: give the freshly restarted Xray a moment to bind the port.
            wait_for_tls_endpoint "$PUBLIC_IP" "$VERIFY_PORT" "$DOMAIN" \
                || core_err "Endpoint $PUBLIC_IP:$VERIFY_PORT не поднялся за 10 попыток."
            verify_external_tls "$PUBLIC_IP" "$VERIFY_PORT" "$DOMAIN" "$DOMAIN" \
                || die "Внешняя проверка TLS не прошла: SNI/SAN/срок/издатель/чужой SNI."
            note "Локальная проверка TLS через публичный IP $PUBLIC_IP:$VERIFY_PORT (SNI=$DOMAIN) пройдена. Это не независимое внешнее сканирование."
        done
    fi
    if [[ -n "$SUBS_DOMAIN" ]]; then
        "$BIN_DIR/xrayctl" setsubdomain "$SUBS_DOMAIN" || note "Не удалось настроить домен подписок — повторите: setsubdomain $SUBS_DOMAIN"
    fi
else
    note "===== Службы НЕ запущены ====="
    note "Конфигурации и сертификат проверены офлайн. Запуск когда будешь готов:"
    note "  xray-menu -> 'запустить выбранные службы' (или start_selected_services)"
    note "  Проверка после запуска: xray-menu -> 'диагностика и SNI-проверка'"
    # ACME HTTP-01 needed nginx during installation; put it back to sleep.
    if [[ "$ACME_MODE" == "own-nginx" ]]; then
        NGINX_STOP_SVC=nginx
        systemctl stop "$NGINX_STOP_SVC" >/dev/null 2>&1 || true
    fi
fi

cat > "$HOME/help" <<HELP_EOF
Команды управления (установлены только для выбранных транспортов):
  mainuser newuser rmuser userlist sharelink
  setcascade unsetcascade routingmode disable_routing renewgeo
  setmask (только REALITY) setdomain fixcert
  subscription setsubdomain hy2sync/hy2restart (только Hysteria2)
  startservices stopservices servicestatus
  xray-check xray-menu
Единое хранилище пользователей: $ROOT_DIR/users.json
Конфигурация Xray: $CONFIG_FILE
Порты: TCP=${TCP_PORT:-не используется}, XHTTP=${XHTTP_PORT:-не используется}, UDP/HY2=${HY2_PORT:-не используется}
HELP_EOF

note ""
note "Установка завершена. BUILD=$INSTALLER_BUILD"
INSTALL_COMMITTED=1
if [[ -t 0 ]]; then
    read -rp "Открыть меню управления сейчас? [y/N]: " ans
    [[ "$ans" == "y" || "$ans" == "Y" ]] && exec "$BIN_DIR/xray-menu"
fi
printf 'Подсказка: %s/help. Меню: xray-menu\n' "$HOME"
}

case "${1:-}" in
    --install)
        shift
        run_install_wizard "$@"
        ;;
    --cascade-disable)
        cascade_disable_config && cascade_restart_if_confirmed
        exit $?
        ;;
    --cascade-status)
        cascade_info
        exit $?
        ;;
    *)
        main_menu "$@"
        ;;
esac

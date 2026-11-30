#!/bin/bash
# Устанавливает оформление/логику меню, соответствующее выбранным транспортам.
# Конфиги, ключи, пользователи и подписки не затрагиваются.
set -u
TARGET="/usr/local/bin/xray-menu"
BACKUP="${TARGET}.bak.$(date +%Y%m%d%H%M%S)"
[[ "$EUID" -eq 0 ]] || { echo "Нужны root-права: sudo bash $0" >&2; exit 1; }
TMP=$(mktemp) || exit 1
cat > "$TMP" <<'XRAY_MENU_EOF'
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
    local art bl addr xstate hstate nstate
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
    addr=$(head -n1 /usr/local/etc/xray/server-address 2>/dev/null || printf '%s' "$DOMAIN")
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
    if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then
        add setcascade      'настроить каскад (proxy chaining)'
        add unsetcascade    'отключить каскад'
        add cascadestatus   'состояние каскада'
        add cascadeenable   'включить или изменить каскад'
        add cascadedisable  'безопасное отключение каскада'
        add cascadeverify   'проверка конфигурации каскада'
        if [[ "$SECURITY" == reality ]]; then
            add setmask      'изменить маскировку (SNI/shortId/fp)'
        fi
        add routingmode     'RU напрямую, остальное — в туннель'
        add disable_routing 'отключить маршрутизацию (весь трафик напрямую)'
        add renewgeo        'обновить geo-базы'
    else
        printf '  %sне установлены TCP/XHTTP-транспорты%s\n' "$D" "$R"
    fi

    section 'ПОДПИСКИ'
    add subscription    'управление подписками'
    add setsubdomain    'настроить/сменить домен подписок'

    section 'ДИАГНОСТИКА И СЕРТИФИКАТЫ'
    add xray-check      'служба, порты, ключи, ссылки'
    if [[ "$SEL_HY2" == 1 ]]; then
        add hy2restart   'пересобрать конфиг и перезапустить Hysteria2'
    fi
    add setdomain       'сменить домен и сертификат'
    add fixcert         'перевыпустить сертификат'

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
XRAY_MENU_EOF
tr -d '\r' < "$TMP" > "${TMP}.clean" && mv "${TMP}.clean" "$TMP"
if ! bash -n "$TMP"; then
    echo "Ошибка: сгенерированное меню не прошло bash -n. Старый файл не изменён." >&2
    rm -f "$TMP"; exit 1
fi
if [[ -f "$TARGET" ]]; then cp -p "$TARGET" "$BACKUP"; echo "Резервная копия: $BACKUP"; fi
install -m 755 "$TMP" "$TARGET" || { rm -f "$TMP"; exit 1; }
rm -f "$TMP"
echo "Готово: $TARGET обновлён. Пункты соответствуют установленным транспортам."

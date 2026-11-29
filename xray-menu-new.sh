#!/bin/bash
# Интерактивное меню, показывающее только доступные функции.
# Читает выбранные транспорты и защиту из .settings (через lib.sh, если он есть).
set -u
SETTINGS=/usr/local/etc/xray/.settings
LIB=/usr/local/etc/xray/lib.sh
RED=$'\033[31m'; GREEN=$'\033[32m'; CYAN=$'\033[36m'; YELLOW=$'\033[33m'; NC=$'\033[0m'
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
SECURITY=${SECURITY:-tls}; DOMAIN=${DOMAIN:-}

print_item() { printf '  %s%2d)%s %s%-16s%s %s\n' "$CYAN" "$1" "$NC" "$GREEN" "$2" "$NC" "$3"; }
while true; do
    printf '\n%s===== XRAY / HYSTERIA2 =====%s\n' "$CYAN" "$NC"
    printf '%sДомен:%s %s | %sЗащита:%s %s\n' "$YELLOW" "$NC" "$DOMAIN" "$YELLOW" "$NC" "$SECURITY"
    n=0; declare -a CMDS=()
    add() { n=$((n+1)); print_item "$n" "$1" "$2"; CMDS+=("$1"); }
    add startservices 'запустить выбранные службы'
    add stopservices 'остановить выбранные службы'
    add servicestatus 'статус служб'
    add mainuser 'ссылки основного пользователя'
    add newuser 'создать пользователя'
    add rmuser 'удалить пользователя'
    add userlist 'список пользователей'
    add sharelink 'ссылки пользователя'
    if [[ "$SEL_TCP" == 1 || "$SEL_XHTTP" == 1 ]]; then
        add setcascade 'каскад (proxy chaining)'
        add unsetcascade 'отключить каскад'
        if [[ "$SECURITY" == "reality" ]]; then add setmask 'REALITY: shortId/fp'; fi
        add routingmode 'RU напрямую, остальное в туннель'
        add disable_routing 'отключить маршрутизацию'
    fi
    add renewgeo 'обновить geo-базы'
    add subscription 'управление подписками'
    add setsubdomain 'домен подписок'
    add xray-check 'диагностика и SNI-проверка'
    if [[ "$SEL_HY2" == 1 ]]; then add hy2restart 'перезапустить Hysteria2'; fi
    add setdomain 'сменить домен и сертификат'
    add fixcert 'перевыпустить сертификат'
    printf '  %s0)%s выход\n' "$CYAN" "$NC"
    read -rp $'Ваш выбор: ' choice
    [[ "$choice" == "0" ]] && exit 0
    if [[ "$choice" =~ ^[0-9]+$ && "$choice" -ge 1 && "$choice" -le "$n" ]]; then
        "${CMDS[$((choice-1))]}"
    else
        printf '%sНеизвестный пункт.%s\n' "$RED" "$NC"
    fi
done

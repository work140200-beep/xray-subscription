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
# Интерактивное меню, показывающее только доступные функции.
# Читает выбранные транспорты и защиту из .settings (через lib.sh, если он есть).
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
SECURITY=${SECURITY:-tls}; DOMAIN=${DOMAIN:-}

print_item() { printf '  %2d) %-16s %s\n' "$1" "$2" "$3"; }
while true; do
    printf '\n===== XRAY / HYSTERIA2 =====\n'
    printf 'Домен: %s | Защита: %s\n' "$DOMAIN" "$SECURITY"
    n=0; declare -a CMDS=()
    add() { n=$((n+1)); print_item "$n" "$1" "$2"; CMDS+=("$1"); }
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
    printf '   0) выход\n'
    read -rp 'Ваш выбор: ' choice
    [[ "$choice" == "0" ]] && exit 0
    if [[ "$choice" =~ ^[0-9]+$ && "$choice" -ge 1 && "$choice" -le "$n" ]]; then
        "${CMDS[$((choice-1))]}"
    else
        printf 'Неизвестный пункт.\n'
    fi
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

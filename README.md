# xray-subscription

Интерактивный установщик и менеджер **Xray-core** (VLESS TCP / VLESS XHTTP) и **Hysteria2** (QUIC) для чистых Ubuntu/Debian VPS.

Ключевое отличие этой версии: **устанавливаются только выбранные вами транспорты**. Несуществующие inbound, systemd-службы, порты и ссылки не создаются. Используется только **свой домен** и **настоящий сертификат Let's Encrypt**; внешние SNI, чужие сертификаты, self-signed fallback и `insecure=1` исключены.

## Возможности

- Выбор одной любой комбинации транспортов: TCP, XHTTP, Hysteria2.
- Защита VLESS: **TLS** (рекомендуется, по умолчанию) или **REALITY** (только свой домен и локальный fallback-сайт).
- Единое хранилище пользователей `/usr/local/etc/xray/users.json`: один UUID на пользователя для всех выбранных служб.
- Подписки только с реально установленными протоколами; токены не попадают в access-лог nginx.
- Каскад (proxy chaining) с независимым разбором `security` и `type`; TLS и REALITY; существующие российские правила маршрутизации сохраняются.
- geoip/geosite (`runetfreedom/russia-v2ray-rules-dat`), умная маршрутизация РФ.
- Один deploy-hook продления и **один** таймер; обязательная проверка `certbot renew --dry-run`.
- Резервное копирование, явное подтверждение перед destructive-операциями, атомарная запись конфигов и `trap` уборки временных файлов.
- Интерактивное меню, показывающее только доступные функции.

## Транспорт и защита — в чём разница

**Транспорт** — это как передаётся трафик: `tcp`, `xhttp` (Xray) или QUIC (Hysteria2, отдельный бинарник и служба).
**Защита** — это как подтверждается сервер: `tls` (сертификат вашего домена от Let's Encrypt) или `reality` (ключи X25519, свой домен в `serverNames`, локальный fallback с вашим же сертификатом).

Защита выбирается только для VLESS-транспортов. Hysteria2 всегда использует настоящий TLS-сертификат вашего домена. В TLS-ссылках **нет** параметров REALITY (`pbk`, `sid`, `fp`, `spx`); в REALITY-ссылках они есть.

> **REALITY + XHTTP официально поддерживается** Xray (XTLS `transport.html`: REALITY совместим с RAW/XHTTP/gRPC). Установщик дополнительно проверяет конкретную версию ядра через `xray run -test -config` для TCP+REALITY и XHTTP+REALITY; при отказе ядра автоматически используется TLS.

## Выбор транспортов

При чистой установке показывается меню:

```
1) VLESS TCP
2) VLESS XHTTP
3) Hysteria2 (QUIC, UDP)
4) Установить все три
0) Выход
```

Допустимый ввод: `1`, `2`, `3`, `1,2`, `1,3`, `2,3`, `1,2,3`, `4`. Пробелы игнорируются, дубликаты и неизвестные значения отвергаются. После ввода показывается итоговая таблица и требуется подтверждение.

Примеры:
- только XHTTP: `2` → один inbound `vless-xhttp`, TCP/443 по умолчанию;
- TCP + Hysteria2: `1,3` → TCP/443 и UDP/443 (один номер для разных протоколов допустим);
- всё: `4`.

## Требования к домену

- нужен **свой** FQDN, например `vpn.example.com`; IP вместо домена не принимается;
- A-запись должна указывать на публичный IPv4 этого VPS — проверяется до установки;
- если есть AAAA, IPv6 должен реально существовать и быть доступен на сервере, иначе запись нужно исправить;
- публичные/сторонние домены маскировки (`github.com`, `google.com`, `cloudflare.com`, `news.ycombinator.com` и т.п.) запрещены;
- отдельный домен подписок (например `sub.example.com`) опционален; для него выпускается отдельный сертификат.

DNS через DuckDNS не меняется.

## Порты и Let's Encrypt

| Служба | Рекомендуемый порт | Протокол |
|---|---|---|
| VLESS TCP | 443 | TCP |
| VLESS XHTTP | 8443 (443, если выбран только XHTTP) | TCP |
| Hysteria2 | 443 | UDP |
| Подписки | 9443 | TCP (HTTPS) |
| ACME HTTP-01 | 80 | TCP |

- порт 80 нужен для HTTP-01. Если он свободен, создаётся минимальный nginx-сайт только для `.well-known/acme-challenge/`. Если 80 занят чужим nginx/Apache, запрашивается каталог существующего webroot, создаётся тестовый challenge и проверяется его доступность по `http://<домен>/.well-known/acme-challenge/`; только после успеха запускается Certbot. Чужие службы не останавливаются; при провале проверки установка прекращается до изменений системы.
- Nginx не занимает 443, если там работает Xray/Hysteria2.
- SSH, `sshd_config`, UFW и fail2ban не изменяются. Правила firewall только **показываются**; включать их нужно вручную.
- TCP и UDP могут использовать один номер — это разные протоколы. Два TCP-входа обязаны иметь разные порты.

## Установка

```bash
curl -4 -sL "https://raw.githubusercontent.com/work140200-beep/xray-subscription/main/xray-manager-subscription.sh?v=$(date +%s)" -o /tmp/xray-manager.sh
sudo bash /tmp/xray-manager.sh
```

`?v=$(date +%s)` обходит кэш raw.githubusercontent.com. В начале работы печатается `BUILD=`; текущая сборка: `2026-11-28-transport-selector`.

Порядок работы установщика: проверка root/ОС → все вопросы → проверка DNS → проверка портов → проверка ACME → итоговая таблица → backup → **явное подтверждение** → установка → проверка конфигураций → запуск → диагностика. Службы не останавливаются и конфигурации не удаляются до подтверждения. При обнаружении предыдущей установки создаётся копия, а не удаление.

## Управление пользователями и ссылками

Все данные — в `/usr/local/etc/xray/users.json` (`email`, `uuid`, `status`). Один пользователь = один UUID во всех выбранных службах.

| Команда | Назначение |
|---|---|
| `mainuser` | ссылки и QR basic-пользователя `main` |
| `newuser` | создать пользователя во всех выбранных службах |
| `rmuser` | удалить пользователя из всех служб и подписок |
| `userlist` | список пользователей |
| `sharelink` | ссылки существующего пользователя |

Ссылки генерируются **только** для установленных транспортов, с собственным доменом в адресе и SNI, корректным URL-кодированием. `insecure=1` не используется никогда.

Hysteria2 использует `auth type: userpass` (имя = email, пароль = UUID), опциональный Salamander obfs и **локальную статическую страницу** в `masquerade` (`type: string`) вместо внешнего сайта.

## Подписки

`subscription create UUID NAME`, `subscription add-client TOKEN UUID NAME`, `subscription remove-client TOKEN UUID`, `subscription view TOKEN`, `subscription list`, `subscription delete TOKEN`, `subscription refresh-all` и интерактивное меню `xrayctl subscription` (создание, добавление/удаление клиента, просмотр, удаление подписки, refresh-all). В подписку попадают только реально установленные протоколы; при добавлении/удалении пользователя все подписки пересобираются. Раздача идёт с `access_log off`, токены не пишутся в логи.

## Каскад и маршрутизация

`setcascade` принимает `vless://`-ссылку и разбирает `security` (`tls` / `reality`) и `type` (`tcp` / `xhttp`) **независимо**:

- для TLS не требуются `pbk`/`sid`, outbound содержит `tlsSettings.serverName`;
- для REALITY требуются `pbk` и `sni`, outbound содержит `realitySettings`.

`unsetcascade` снимает каскад. Ни одна из этих команд не перезаписывает `routing.rules` целиком: удаляется/заменяется только правило по умолчанию (помечено `comment`), а правила `block`, `geosite:category-ru`, `geoip:ru`, приватные сети и пользовательские правила сохраняются. Правило по умолчанию всегда после исключений.

`routingmode` включает «RU напрямую, остальное в туннель», `disable_routing` снимает только добавленное правило. `renewgeo` обновляет geo-базы.

## Сертификаты и продление

- `certbot certonly --webroot -w ... -d <домен> --email <ваш email>`; `--register-unsafely-without-email` **не используется**.
- Ключ и цепочка копируются в `/usr/local/etc/xray/tls/`: `fullchain.pem` — `root:xray 644`, `privkey.pem` — `root:xray 640`. Каталог `750 root:xray`: пользователь `xray` (штатный unit XTLS) читает оба файла, посторонние — нет.
- Один deploy-hook `/etc/letsencrypt/renewal-hooks/deploy/xray-deploy.sh` использует `RENEWED_LINEAGE` как путь и `RENEWED_DOMAINS` только как список имён. Различаются основной VPN-сертификат (`/usr/local/etc/xray/tls`), сертификат домена подписок (`/usr/local/etc/xray/tls-subs`) и прочие сертификаты; перезапускаются только Xray, Hysteria2 или nginx, реально использующие обновлённый сертификат. Права `root:xray` сохраняются после продления.
- Если штатный `certbot.timer` есть — он используется, дополнительный таймер не создаётся. Иначе создаётся ровно один таймер.
- При установке выполняется `certbot renew --dry-run` (лог `/var/log/xray-certbot-renew.log`).
- `fixcert` повторяет выпуск вручную. `setdomain` меняет домен, перевыпускает сертификат и обновляет все конфигурации и ссылки.

## Защита от чужого сертификата

- `tlsSettings.rejectUnknownSni: true` для VLESS; сертификат — только `fullchain.pem`/`privkey.pem` вашего домена.
- Для REALITY `target` всегда локальный (`127.0.0.1:<port>`), `serverNames` — только ваш домен.
- Внешняя проверка: `openssl s_client -connect <domain>:<port> -servername <domain>` должен показать SAN вашего домена; запрос с неправильным SNI не должен выдавать сертификат третьей стороны.
- `xray-check` печатает готовую команду проверки. TLS сам по себе не делает VPN «разрешённым» правилами хостера — требования провайдера нужно уточнять отдельно.

## Резервное копирование и восстановление

Перед изменениями создаётся копия в `/root/xray-manager-backups/<timestamp>/` (путь последней копии — `/root/xray-manager-backups/.last`). При обнаружении предыдущей установки предлагается явный выбор: **миграция** (сохраняются `users.json`, UUID из `.keys`, подписки и настройки) или **чистая установка**. Отключаются только невыбранные службы; старые команды удаляются только после бэкапа. При ошибке до завершения установки выполняется автоматический `rollback_install`. `config.json` пишется через `mktemp` + `mv`, права фиксируются (`root:xray 640`). Проверка прав: `runuser -u xray -- test -r ...` для конфигурации, сертификата и ключа.

## Диагностика

`xray-check` — конфигурация, слушающие порты, статус служб, ссылки и подсказка для внешнего SNI-теста. `xray-menu` — меню только с доступными пунктами; если Hysteria2 не установлен, `hy2restart`/`hy2sync` не показываются; если REALITY не установлен, не показываются команды REALITY.

## Ограничения

- Требуется VPS с systemd, root и Ubuntu/Debian.
- По памяти VPS: минимально рекомендуется 1 ГБ RAM (Xray + nginx + certbot; Hysteria2 добавляет потребление). На 512 МБ возможны OOM при обновлениях.
- REALITY + XHTTP считается поддерживаемым; работоспособность конкретной версии ядра подтверждается локальной проверкой `xray run -test -config`.
- Установщик не настраивает firewall автоматически и не меняет DNS.
- Проверка AAAA требует работающего IPv6-выхода с сервера.

## Структура на сервере

```
/usr/local/etc/xray/config.json        — конфигурация Xray (только выбранные inbound)
/usr/local/etc/xray/users.json         — единое хранилище пользователей
/usr/local/etc/xray/.settings          — выбранные транспорты, домен, порты, версии
/usr/local/etc/xray/.keys              — ключи (600)
/usr/local/etc/xray/tls/               — сертификат (644) и ключ (640), владелец root:xray
/usr/local/etc/xray/lib.sh             — общая библиотека (та же, что xray-core.sh в репозитории)
/usr/local/etc/xray/subscriptions/     — данные подписок
/usr/local/bin/xrayctl                 — все команды управления
/usr/local/bin/xray-menu               — меню
/etc/hysteria/config.yaml              — только если выбран Hysteria2
/etc/letsencrypt/renewal-hooks/deploy/xray-deploy.sh — единый deploy-hook
```

## Разработка и тесты

Тесты изолированы и не меняют VPS:

```bash
bash tests/run-tests.sh all          # 200+ юнит-тестов, 7 комбинаций, jq, xray -test
bash tests/integration-test.sh       # 105 integration-тестов generated xrayctl со стабами
bash -n xray-core.sh xray-manager-subscription.sh
shellcheck xray-core.sh xray-manager-subscription.sh
```

Для тестов на Windows требуются `jq`, `shellcheck`, `xray` в каталоге из переменной `TOOLS_DIR` (по умолчанию `C:/Users/Administrator/AppData/Local/Temp/xray-tools`).

## Лицензия

Используйте на свой страх и риск.

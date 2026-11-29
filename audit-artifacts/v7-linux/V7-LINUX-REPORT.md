# V7 Linux audit report

Выполнено на экспериментальном тестовом VPS как на временном Linux-runner. Ничего не менялось вне временных каталогов.
К VPS не применялись установка, миграция, реальный ACME, перезапуск Xray/Hysteria2, изменения firewall/DNS/systemd/пользователей.

## Окружение

Ubuntu 24.04.5 LTS, kernel 6.8.0-151-generic, root, /tmp: 20G free.
Bash 5.2.21, Python 3.12.3, jq 1.7, OpenSSL 3.0.13, ShellCheck 0.10.0
(установлен локально в /tmp/xray-v7-tools), git 2.43.0,
Xray 26.11.9 linux/amd64 (системный бинарник, не заменялся).

## Изоляция

Три независимых дерева от одного base commit
`ad85ec5e563c84d69bb6c9586e48d2fe5161ea30` в `/tmp/xray-v7-audit/trees/{v5,v6,v7}`.
SHA256 патчей проверены и совпали с ожидаемыми.
Все тесты пишут только в `/tmp/xray-v7-audit-*`; системные пути не трогаются.

## Результаты

v5: unit 543/0, integration 232/0, shellcheck 13 warning (exit 1).
v6: unit 562/0, integration 239/0, shellcheck 13 warning (exit 1).
v7: unit 573/0, integration 244/0, shellcheck 13 warning (exit 1).
bash -n и apply-check: exit 0 для всех трёх.
git diff --check: exit 2 для всех трёх (унаследованный trailing whitespace
в .gitattributes строк patch).

## Special scenarios (v7-special-scenarios.log)

Runtime:
- SLICE 44: реальный generated deploy-hook со stub systemctl/certbot/nginx —
  роли, webserver type, ownership, Apache/Nginx, повторное продление.
- SLICE 45: реальный локальный TLS handshake через openssl s_server/s_client
  и сравнение fingerprint (не интернет end-to-end).
- SLICE 46: fail-closed без openssl, закрытый порт, configtest fail,
  reload fail, inactive service, propagation в exit code hook.
- INTEGRATION: сценарии A–G через реальный xrayctl, включая external без
  Certbot и rollback при ошибке.

Static (помечены STATIC в логе, НЕ runtime): проверки timer is-enabled/
is-active, enable --now, shared cert, hy2-only, rollback pending,
own-nginx nginx -t, VHOST_BACKUP.

## Что НЕ делалось

- Реальные ACME/Certbot выпуски и продления.
- Реальные перезапуски Xray/Hysteria2 и изменение их конфигурации.
- Тест на чистой Ubuntu/Debian с реальным nginx/apache/systemd timer —
  требуется отдельно.

## Состояние служб

До и после: xray=active, hysteria-server=inactive. Изменений нет.

## Итог

Linux-прогон завершён успешно, необъяснённых FAIL нет. Статус v7 —
READY FOR FURTHER REVIEW. Публикация в GitHub не выполнялась.

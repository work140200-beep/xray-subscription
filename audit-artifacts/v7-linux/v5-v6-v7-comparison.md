# Сравнение v5 / v6 / v7 (одно Linux-окружение, одинаковые команды)

Среда: Ubuntu 24.04.5 LTS, kernel 6.8.0-151-generic, Bash 5.2.21,
Python 3.12.3, jq 1.7, OpenSSL 3.0.13, ShellCheck 0.10.0,
Xray 26.11.9 linux/amd64. См. `linux-environment.txt`.

| Версия | UNIT | INTEGRATION | ShellCheck | bash -n | git diff --check | apply-check |
|---|---|---|---|---|---|---|
| v5 | PASS=543 FAIL=0 | PASS=232 FAIL=0 | 13 warning (SC2015=2, SC2016=9, SC2086=2) | exit 0 | exit 2 (унаследованный trailing whitespace в .gitattributes) | exit 0 |
| v6 | PASS=562 FAIL=0 | PASS=239 FAIL=0 | 13 warning, идентично v5 | exit 0 | exit 2 (тот же) | exit 0 |
| v7 | PASS=573 FAIL=0 | PASS=244 FAIL=0 | 13 warning, идентично v5/v6 | exit 0 | exit 2 (тот же) | exit 0 |

## Выводы

- v6 добавил 19 unit и 7 integration проверок относительно v5.
- v7 добавил 11 unit и 5 integration проверок относительно v6; FAIL=0.
- Ни один ShellCheck warning не появился в v6/v7: коды и количество
  совпадают с v5 (SC2015=2, SC2016=9, SC2086=2). Exit ShellCheck = 1
  унаследован от v5.
- `git diff --check` exit 2 вызван строками `+*.sh text eol=lf` /
  `+*.md text eol=lf` в `.gitattributes` patch — это унаследованное
  содержимое, не изменившееся в v7; код не правился намеренно.
- Состояние служб до и после: xray=active, hysteria-server=inactive.
- Реальные VPS-конфигурации, пользователи, подписки и firewall не менялись.

## Оговорка про v7 integration

В ходе прогона были исправлены 4 теста v6, которые ожидали Certbot
в режиме `cert_manager=external`. После исправления семантики external
эти ожидания стали неверными; тесты обновлены под новую семантику и
добавлен отдельный сценарий G (external: Certbot не вызывается).
Все 4 FAIL были объяснены и устранены, не скрыты.
# Артефакты аудита v6 (2026-11-29)

Ветка `audit/v6-review-2026-11-29`, созданная от `main`
`ad85ec5e563c84d69bb6c9586e48d2fe5161ea30`.

Это материалы для независимого чтения, а не сертификат готовности.

## Файлы

| Имя | Размер | SHA256 | Назначение |
|---|---:|---|---|
| `xray-subscription-final-v6.patch` | 503337 | `3e9533398f0b09878e954b4123d53d7acd6926b124b0905f8964aca90e6f0b4f` | Дифф v6 от base commit; deploy-hook, roles, webserver ownership, pending-домен, endpoint-проверка, тесты |
| `v6-unit.log` | 30918 | `bb7f3107c4cd4779216b5638e22e62c921d70843ad2a180187bc33f344cbdbb5` | Лог `bash tests/run-tests.sh` в окружении MSYS/Windows |
| `v6-integration.log` | 9317 | `ed033289b3251b9f1641236e598506e3ad21b90263e7b89aa1a6c5ab0cfe78b9` | Лог `bash tests/integration-test.sh` в окружении MSYS/Windows |
| `bash-n.log` | 0 | `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855` | Пустой = `bash -n` exit 0 для всех шести shell-файлов |
| `diff-check.log` | 0 | `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855` | Пустой = `git diff --check` exit 0 |
| `shellcheck.log` | 26566 | `6fb3ebc792628baff951ab42774c1c6a23a0afaa3bfbcbfefefb3ea8ad1e5804` | Полный вывод ShellCheck (41 warning) |
| `embed-check.log` | 22 | `5d9bf91c89dccc522ac47d598b012f2a52d076acc9ded63c76d9ce2430db371e` | `embed_identical=True` — встроенная библиотека равна `xray-core.sh` |
| `V6-REPORT.md` | — | — | Объяснение расхождения счётчиков, что проверено и что нет |

## Статус проверок

| Проверка | Результат |
|---|---|
| `bash -n` (6 файлов) | exit 0 |
| `git diff --check` | exit 0 |
| `git apply --check` патча на чистом клоне base commit | exit 0 |
| Embedded library | идентична `xray-core.sh` |
| ShellCheck | 41 warning; exit 1 унаследован от v5; новых warning нет |
| Unit (MSYS) | v5 baseline `493/34` → v6 `512/34`; 19 новых прошли |
| Integration (MSYS) | v5 baseline `57/38` → v6 `57/38`; без новых failures |
| Unit (опубликованный v5 лог) | `542/0` — другой environment, не сравнивается напрямую |
| Integration (опубликованный v5 лог) | `232/0` — другой environment, не сравнивается напрямую |
| SLICE 44 (реальный hook + stub systemctl/certbot/install) | `PASS=15 FAIL=0` |
| SLICE 45 (настоящий локальный TLS через openssl) | `PASS=2 FAIL=0` |
| Реальные Certbot/ACME/nginx/apache/systemd | НЕ проверялись |
| VPS | НЕ проверялись (запрещено) |

## Расхождение счётчиков

Подробно — в `V6-REPORT.md`. Коротко:

- Опубликованные v5-логи (`542/0`, `232/0`) получены в Linux-окружении с
  `python3` и Linux-бинарником `xray`.
- Здесь запускались `bash tests/run-tests.sh` и
  `bash tests/integration-test.sh` в MSYS/Windows, где нет `python3`, а `xray`
  — нативный `windows/amd64`. Отсюда 34 unit- и 38 integration-ошибок.
- Корректное сравнение: **только v5 baseline в этом же окружении** (`493/34`
  и `57/38`) против v6 (`512/34` и `57/38`). Старые логи не менялись.

## ShellCheck: 41 warning, все уже были в v5

Все warning'и находятся в `shellcheck.log` в полном виде. Разбивка по кодам:

| Код | Количество | Пример строки |
|---|---:|---|
| `SC2015` | 4 | `A && B || C` не if-then-else |
| `SC2016` | 34 | `$var` внутри одиночных кавычек (в основном jq-фильтры и литеральные строки в тестах) |
| `SC2086` | 2 | кавычки вокруг переменной |
| `SC2323` | 1 | лишние скобки в `$(( (x) ))` |

**Ни один warning не появился в v6.** Нормализованное сравнение
(`In ... line N:` + `SCxxxx (...)`) v5 и v6: 76 строк против 76, `diff = 0`.
Распределение по кодам в v5 и v6 идентично: `SC2015=4`, `SC2016=34`,
`SC2086=2`, `SC2323=1`. Exit 1 унаследован от v5, новых проблем не добавлено.

## Secret scan

Проверены все файлы: приватные ключи, пароли, API/GitHub-токены, токены
подписок, UUID пользователей, клиентские ссылки, реальные IP и домены
тестовых VPS — не найдены. `xray-vps-test` не включался.

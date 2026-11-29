# V7 Linux artifacts manifest

Среда: Ubuntu 24.04.5 LTS (experimental VPS as test runner), Bash 5.2.21,
Python 3.12.3, jq 1.7, OpenSSL 3.0.13, ShellCheck 0.10.0, Xray 26.11.9 linux/amd64.
Base commit: ad85ec5e563c84d69bb6c9586e48d2fe5161ea30.
Никаких реальных ACME-выпусков, перезапусков VPN-служб и изменений main/веток.

| Имя | Размер | SHA256 |
|---|---:|---|| linux-environment.txt | 430 | 8a749f2a4202fc9d3e62606cc9633b890e2ffd002b03506a49459a00b6014ede |
| service-state-before-after.txt | 107 | b87be703c4c1d6c60fc90e97b6957b0f535b5a532b4c699f998e53e66548c71f |
| v5-linux-integration.log | 8935 | 09a6c034b0c8f854ccc99dfe37f22b21a7e321884358f989d597fccde2ea3293 |
| v5-linux-shellcheck.log | 2633 | eafaa1594f881ad43da27ee18bc368f38728253b7d15bf8ef015f27af42457e9 |
| v5-linux-unit.log | 21466 | 555341b5e5526bbdf96a4e8346f86fb6ba8b356f6182bca05207e76a5bc61dae |
| v5-v6-v7-comparison.md | 2331 | af800ac69c9fd9387f82fd5723eb83fcb29c466120df1f438315f1a09312b8f9 |
| v6-linux-integration.log | 9234 | 1c0a8273697f116094f47871c0cb07736f60e8a2ece6e56186454f872366aaea |
| v6-linux-shellcheck.log | 2633 | 02bbdca543b7312b67909ac9d2388748ecc00ddf8288ca35127bde45d85227c7 |
| v6-linux-unit.log | 22418 | fe73f7536ad547ac4c56b4764b8fb8692b59cb2d0e5df42845e169d0dab6965e |
| v7-linux-integration.log | 9379 | 66156795c6bb4cbdba302130c25b28e09afa2c9dde0a7198182e675ac494c6d9 |
| V7-LINUX-REPORT.md | 3147 | ea618e58f960f99e35af70cefd1b64fefd8167d1784856e3760c128e2fb9821d |
| v7-linux-shellcheck.log | 2633 | af0b51b6171befc6c08efa9a7d1e22e0586ed3dc42d0e3bda32fd36b4cc87b31 |
| v7-linux-unit.log | 22948 | ad05536947bdee4d32ce56e0533eb6c53e1223224b66938207fa90909c37b205 |
| v7-special-scenarios.log | 12866 | 3fbb294cd1a180c42ace01f2c002f10379a023bce2f1d150f96a4ed21f03c051 |
## Secret scan

Приватные ключи, токены, пароли, реальные UUID, IP и домены реальных серверов
в артефактах отсутствуют. Только синтетические тестовые данные.

## State

xray=active, hysteria-server=inactive — до и после прогона без изменений.
## Публикационная правка

При первоначальном secret scan в `V7-LINUX-REPORT.md` было обнаружено
упоминание реального IP экспериментального VPS. До публикации оно заменено
на нейтральное описание «экспериментальный тестовый VPS». Локальный оригинал
отчёта не изменялся; в публикационную копию внесена только эта правка.

SHA256 патча `xray-subscription-final-v7.patch` =
`e11515ae132c554781caf2a5ec6cf2ef556f18dd236e58fe240080aa33c8d147`.
Прежнее значение `54b845...` устарело: после первоначальной сборки патча были
внесены изменения в тесты external, добавлен scenario G и test seam
`XRAY_SUBS_CERT_FILE`; финальная версия прошла Linux-прогон 573/0 и 244/0.
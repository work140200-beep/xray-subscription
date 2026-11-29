# v6 — deploy-hook cert-ownership fix: report

Base commit: `ad85ec5e563c84d69bb6c9586e48d2fe5161ea30`
Patch: `xray-subscription-final-v6.patch`
Patch SHA256: `3e9533398f0b09878e954b4123d53d7acd6926b124b0905f8964aca90e6f0b4f`
Apply-check on a clean clone of the base commit: exit 0.

No VPS access, no push, no PR, no changes to `main` or `audit/v5-review-2026-11-29`.

## 1. Why the test counters differ (IMPORTANT)

Published v5 artifacts claim:

- `final-unit.log`: `PASS=542 FAIL=0`
- `final-integration.log`: `INTEGRATION PASS=232 FAIL=0`

Tests run here for v6 produced:

- `v6-unit.log`: `PASS=512 FAIL=34`
- `v6-integration.log`: `INTEGRATION PASS=57 FAIL=38`

This is NOT a regression and NOT a rewriting of the old logs. The commands
and environments were different.

### Commands run here

```bash
bash tests/run-tests.sh        # unqualified "all" run inside MSYS/Windows
bash tests/integration-test.sh # same
```

### Environment here (MSYS/Windows, OpenCode)

```
bash --version: GNU bash 5.2.37(1)-release (x86_64-pc-msys)
xray: native Windows xray.exe 26.11.9 (windows/amd64)
python3: NOT INSTALLED (command not found)
shellcheck: native Windows shellcheck.exe
```

### Consequences visible in the logs

- Unit: six `xray run -test` assertions fail because the generated Linux-style
  paths cannot be opened by the native Windows `xray.exe`. `v6-unit.log`
  contains 6 `windows/amd64` lines.
- Integration: `tests/integration-test.sh: line 95: python3: command not found`.
  The Python step that extracts `xrayctl` from the installer never runs, so
  `extract xrayctl` fails and the generated `$BIN/xrayctl` does not exist.
  Almost every later integration assertion then fails with
  `bash: .../bin/xrayctl: No such file or directory`.
- These are environment failures inherited from v5, not caused by v6 code.

### Correct comparison

Only these two comparisons are valid:

1. **Same environment, v5 code before v6 edits vs v6 code after edits.**
   - Unit: baseline `PASS=493 FAIL=34` → v6 `PASS=512 FAIL=34`.
     All 19 new assertions pass; the 34 failures are identical.
   - Integration: baseline `PASS=57 FAIL=38` → v6 `PASS=57 FAIL=38`.
     No new failure and no new pass (new C/D assertions are skipped because
     `xrayctl` cannot be extracted without `python3`).
2. **Published v5 log vs published v5 code** (`542/0`, `232/0`) — those results
   come from the original Linux environment where `python3` and the Linux
   `xray` binary existed. They cannot be compared numerically with the MSYS
   run. No attempt was made to reproduce them here.

Old logs were neither edited nor "corrected".

## 2. What changed in v6

- `gen_deploy_hook()` reads `acme_mode`, `acme_webserver`, `cert_manager`,
  Apache cert/key paths and a pending subscription-domain marker.
- Deploy-hook role detection recognises the NEW subscription domain from the
  `.pending` marker on its very first issuance.
- `managed_web_reload()` reloads only a web server the installer owns. With
  `cert_manager=external` no copy and no reload happen at all.
- `role=subs` with Nginx reloads only when the managed vhost references the
  renewed certificate; with Apache it copies to configured Apache paths and
  reloads the configured Apache service.
- `setsubdomain` writes a pending marker before Certbot, removes it on failure
  and promotes it to the permanent domain only after success.
- New `verify_served_cert_matches()` compares a real local TLS fingerprint
  with the installed certificate. `XRAY_SKIP_ENDPOINT_CERT_CHECK=1` is a
  test-only escape hatch, never set by the installer.

## 3. Real checks performed

- `bash -n` on all six shell files: exit 0 (`bash-n.log` is empty).
- `git diff --check`: exit 0 (`diff-check.log` is empty).
- Embedded library equals `xray-core.sh`: `embed_identical=True`.
- ShellCheck: 41 warning lines — exactly the same count as the v5 baseline in
  this environment. No new warning was introduced. Exit code 1 is inherited
  from pre-existing info/style findings; the full 41 warnings are in
  `shellcheck.log`, and their origin is summarised in `V6-MANIFEST.md`.
- SLICE 45 uses a REAL `openssl s_server` and REAL `openssl s_client`
  fingerprint comparison: matching cert accepted, mismatched cert rejected.
  This is a local TLS check, not an internet end-to-end test.

## 4. Mock tests

- SLICE 44 executes the REAL generated hook with stub `systemctl`, `certbot`
  and `install`: scenarios A (Nginx existing-webroot), B (Apache), C (first
  issuance via pending marker), E (external ownership) and F (two renewals,
  no extra reload/restart). All 15 assertions pass.
- Integration C now calls the real hook from a stub Certbot, but because
  `python3` is absent the suite cannot extract `xrayctl`. New C/D assertions
  are skipped and are NOT counted as passes.
- D (Certbot failure) is verified only as a STATIC source check in unit
  SLICE 44; runtime verification is listed below as not performed.

## 5. Checks NOT performed

- Real Certbot, real ACME, real nginx/apache reload, real systemd.
- Runtime D scenario (Certbot failure through a real `xrayctl`).
- Any VPS test (explicitly forbidden).
- The 34 unit and 38 integration environment failures were not fixed — they
  are outside the v6 scope and were present at v5 baseline in this environment.

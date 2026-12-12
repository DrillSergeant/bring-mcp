# Fork: Betrieb auf Opsone

Fork von [vdeabreu/bring-mcp](https://github.com/vdeabreu/bring-mcp) für den Betrieb
als claude.ai Custom Connector auf einem Opsone Managed Server (Docker-Website),
nach dem Muster des Secondbrain Gateways (Pipeline, Deploy per Cron, WAF).
Upstream-Änderungen: `git fetch upstream && git merge upstream/main`.

## Entscheide (2026-12-12)

- Öffentlicher Fork, nur ein Nutzer (kein Zugang für weitere Personen)
- Schlanker Ablauf: Branch + PR im Fork (`gh pr create --repo DrillSergeant/bring-mcp`,
  nie gegen Upstream), kein OpenSpec
- Upstream-Code geprüft (v0.1.1): einsetzbar; einzige Lücke: keine gesperrten
  transitiven Abhängigkeiten → `uv.lock`

## Fortschritt (Branch `opsone-deploy`)

- [x] `uv.lock` (Hashes), Dockerfile mehrstufig mit `uv sync --frozen`, `.dockerignore`
- [x] `src/bring_mcp/check_config.py` + Test (Konfig-Prüfung ohne Netz, für Deploy-Skript)
- [x] Workflows nach Gateway-Muster: `checks.yml` (ruff, pytest, shellcheck, Image bauen,
      Grype, Image-/Deploy-Test), `ci.yml` (nur PR), `release.yml` (ersetzt PyPI-Release:
      ghcr `sha-<commit>` + `deploy`), `security.yml` + `scripts/report-security-scan.sh`;
      `dependabot.yml`: Ökosystem `uv` statt `pip`
- [ ] 👉 `deploy/bring-deploy.sh` (`checks.yml` ruft `deploy/test-image.sh bring-mcp:ci` und
      `deploy/test-deploy.sh` schon auf und shellcheckt `deploy/*.sh`: vor dem Push nötig) (aus `gateway-deploy.sh`: Port 8765, `/health`,
      `python -m bring_mcp.check_config`, `--read-only --tmpfs /tmp --cap-drop ALL`,
      `-e LISTEN_HOST=0.0.0.0 -e ALLOW_NON_LOOPBACK_LISTEN=true`), `deploy.conf.example`,
      `test-deploy.sh`, `test-image.sh`
- [ ] `docs/betrieb-opsone.md`: Website, DNS, `.htaccess` mit IP-Filter für `/mcp`
      (`<If>` + `Require ip`, prüfen ob Opsone das erlaubt), env-Datei,
      `FORWARDED_ALLOW_IPS` auf dem Server ermitteln (rootless Docker), WAF erst
      `DetectionOnly`, Cron
- [ ] AGENTS.md: Abschnitt zum Fork
- [ ] Repo-Einstellungen Fork: Actions, Issues, Dependabot-Alerts einschalten
- [ ] Push, PR im Fork, erstes Release, Package auf public
- [ ] Opsone einrichten, Connector in claude.ai, Test auf dem Handy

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
- Grype mit `only-fixed: true`: `python:3.15-slim` (Debian) hat immer Lücken high
  ohne Fix (perl, glibc, gcc-Laufzeit, ncurses, sqlite, util-linux); das Gate
  schlägt nur bei behebbaren an (Rebuild mit neuem Digest bzw. Abhängigkeit
  aktualisieren). Kein Distroless, weil es kein Python 3.15 liefert

## Fortschritt (Branch `opsone-deploy`)

- [x] `uv.lock` (Hashes), Dockerfile mehrstufig mit `uv sync --frozen`, `.dockerignore`
- [x] `src/bring_mcp/check_config.py` + Test (Konfig-Prüfung ohne Netz, für Deploy-Skript)
- [x] Workflows nach Gateway-Muster: `checks.yml` (ruff, pytest, shellcheck, Image bauen,
      Grype, Image-/Deploy-Test), `ci.yml` (nur PR), `release.yml` (ersetzt PyPI-Release:
      ghcr `sha-<commit>` + `deploy`), `security.yml` + `scripts/report-security-scan.sh`;
      `dependabot.yml`: Ökosystem `uv` statt `pip`
- [x] `deploy/bring-deploy.sh` (aus `gateway-deploy.sh`: Port 8765, `/health`,
      `python -m bring_mcp.check_config`, `--read-only --tmpfs /tmp --cap-drop ALL`,
      no-new-privileges, `LISTEN_HOST`/`PORT`/`ALLOW_NON_LOOPBACK_LISTEN` fest gesetzt),
      `deploy.conf.example` (`~/bring/deploy.conf`), `test-deploy.sh`, `test-image.sh`;
      beide Tests lokal grün (Docker Desktop via `docker:cli`), shellcheck sauber
- [x] `docs/betrieb-opsone.md`: Website, DNS, `.htaccess` mit IP-Filter für `/mcp`
      (`<If>` + `Require ip`, prüfen ob Opsone das erlaubt), env-Datei,
      `FORWARDED_ALLOW_IPS` auf dem Server ermitteln (rootless Docker), WAF erst
      `DetectionOnly`, Cron; Log-Rotation: `docker info -f '{{.LoggingDriver}}'` prüfen
      (Skript setzt keine `--log-opt`, da treiberabhängig). Beim Einrichten offen:
      `Require`/`<If>` in `.htaccess` erlaubt?, Adresse für `FORWARDED_ALLOW_IPS`,
      Log-Treiber, WAF-Ausnahmen → Ergebnisse in der Anleitung nachtragen
- [x] AGENTS.md: Abschnitt zum Fork (oben, Upstream-Abschnitte unverändert)
- [x] Repo-Einstellungen Fork (2026-12-12): Issues, Dependabot alerts und security
      updates ein; Actions per API ein, Token nur lesend
- [x] Workflows im Fork freigegeben (CI läuft auf PR)
- [x] PR [#1](https://github.com/DrillSergeant/bring-mcp/pull/1) gemergt (Merge-Commit),
      erstes Release grün, `ghcr.io/drillsergeant/bring-mcp:deploy` ohne Anmeldung
      abrufbar (geprüft 2026-12-12)
- [x] Opsone (2026-12-12): Docker-Website, `.htaccess` mit IP-Filter (geprüft:
      `/mcp` von aussen 403), WAF `DetectionOnly`, `~/bring/` mit Skript von `b8097f6`,
      `env`, erster Lauf ok, Cron alle 5 min; Log-Treiber `syslog`
- [x] TLS ok, Connector in claude.ai verbunden, `FORWARDED_ALLOW_IPS=172.16.0.1`
      (Fälschung geprüft)
- [x] Alle Werkzeuge im Web getestet, keine WAF-Treffer, WAF blockierend
- [x] Test auf dem Handy (2026-12-12): ok. Einrichtung abgeschlossen

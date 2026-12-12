# Betrieb auf Opsone

Anleitung für diesen Fork (siehe [FORK.md](../FORK.md)): bring-mcp als claude.ai Custom
Connector auf einem Opsone Managed Server, Website vom Typ Docker (rootless Docker).
Die CI veröffentlicht geprüfte Images auf ghcr.io; ein Cron-Job auf dem Server holt
alle 5 Minuten das Image hinter dem Tag `deploy` und startet es
([`deploy/bring-deploy.sh`](../deploy/bring-deploy.sh)). GitHub hat keinen Zugang zum
Server, der Server keinen Schreibzugang zu GitHub.

Vorlage: `docs/deployment.md` des Secondbrain Gateways (gleicher Server-Typ, dort
geprüfte Punkte sind hier übernommen und als solche markiert).

Platzhalter: `bring.example.ch` (Subdomain), `<owner>` (GitHub-Konto, im Image-Namen
in Kleinbuchstaben), `<commit>` (voller Commit-Hash).

## Übersicht

```text
merge main -> release.yml: Prüfungen, Image bauen und scannen,
              push ghcr.io/<owner>/bring-mcp:sha-<commit>, Tag deploy setzen
Server:       Apache (TLS, WAF, .htaccess: IP-Filter /mcp) -> 127.0.0.1:$WEBSITE_PORT
              -> Container bring-mcp :8765 -> Bring! API
              cron 5 min: bring-deploy.sh (pull, check_config, Start per Digest, /health)
              cron Sa 9:00: Staples (optional)
              ~/bring/: deploy.conf, env, pin, state, deploy.lock, deploy.log
              Volume bring-mcp-data an /data: bring-mcp.sqlite (OAuth-Tokens, Staples)
```

Container: `--read-only`, `--tmpfs /tmp`, `--cap-drop ALL`, `no-new-privileges`,
`--restart always`, Port nur auf `127.0.0.1`. `LISTEN_HOST=0.0.0.0`, `PORT=8765` und
`ALLOW_NON_LOOPBACK_LISTEN=true` setzt das Skript fest (Werte in `env` werden
überschrieben).

## 1. Voraussetzungen

- Erster grüner Lauf von `release.yml` auf `main`: Tags `sha-<commit>` und `deploy`
  existieren.
- Bring-Konto mit E-Mail und Passwort (bei Google-/Apple-Anmeldung zuerst in der
  Bring-App ein Passwort setzen).
- `MCP_PASSWORD` erzeugen (mind. 20 Zeichen): `openssl rand -base64 30`. Im
  Passwortmanager ablegen.

## 2. Package öffentlich stellen

Der Server holt das Image ohne Registry-Token. Einmalig nach dem ersten Release:
GitHub → Profil → **Packages** → `bring-mcp` → **Package settings** →
**Change visibility → Public**.

Prüfen ohne Anmeldung:

```sh
docker logout ghcr.io
docker pull ghcr.io/<owner>/bring-mcp:deploy
```

Das Image enthält keine Secrets (geprüft durch `deploy/test-image.sh` im Release-Job).

## 3. Website und Subdomain

1. Im Opsone-Cockpit eine Website vom Typ **Docker** anlegen, Domain
   `bring.example.ch`.
2. DNS: A- und AAAA-Record auf die IPv4- und IPv6-Adresse des Servers. Let's Encrypt
   stellt das Zertifikat danach automatisch aus.
3. Per SSH als Website-User anmelden (Schlüssel, kein root) und den Port notieren:

   ```sh
   echo "$WEBSITE_PORT"
   ```

## 4. `.htaccess`

Opsones Beispiel-`.htaccess` leitet alle Pfade an `127.0.0.1:${WEBSITE_PORT}` weiter
(beim Gateway unverändert verwendbar, geprüft 2026-12-03). Wirksamer Teil plus
IP-Filter für `/mcp`:

```apache
RewriteEngine  on
RewriteRule .* http://127.0.0.1:%{ENV:WEBSITE_PORT}%{REQUEST_URI} [P]
DirectoryIndex disabled

# Only Anthropic's outbound ranges may call /mcp, so a leaked token is useless
# from anywhere else. OAuth endpoints (/authorize, /login, /token, /register,
# /.well-known/...) stay open: the own browser uses them.
# Keep in sync with "Outbound IP addresses" on
# https://platform.claude.com/docs/en/api/ip-addresses (checked 2026-11).
<If "%{REQUEST_URI} =~ m#^/+mcp(/|$)#">
    Require ip 160.79.104.0/21 153.61.208.0/20
</If>
```

Die Sicherheits-Header der Beispiel-Datei stehen lassen. Liste der IP-Bereiche wie
in [`deploy/apache/bring-mcp.conf`](../deploy/apache/bring-mcp.conf) halten.

Geprüft 2026-12-12: Opsone erlaubt `Require` und `<If>` in `.htaccess`; Apache sieht
die echte Client-IP (Anfragen von aussen auf `/mcp` ergeben `403`, andere Pfade
gehen an den Container).

Prüfen von aussen (eigener Rechner, nicht aus den Anthropic-Bereichen):

```sh
for p in /mcp /mcp/ //mcp /%6Dcp; do
  curl -s -o /dev/null -w "$p %{http_code}\n" -X POST "https://bring.example.ch$p"
done                                                  # alle 403
curl -s https://bring.example.ch/.well-known/oauth-protected-resource/mcp   # JSON
curl -s https://bring.example.ch/health                                     # {"status":"ok"}
```

## 5. Verzeichnis `~/bring/`

```sh
mkdir -m 700 ~/bring
```

### `deploy.conf`

Vorlage: [`deploy/deploy.conf.example`](../deploy/deploy.conf.example).

```sh
IMAGE=ghcr.io/<owner>/bring-mcp
WEBSITE_PORT=<port aus Schritt 3>
HEALTH_TIMEOUT=60
```

```sh
chmod 600 ~/bring/deploy.conf
```

### `env`

Format von `docker --env-file`: `NAME=wert`, eine Zeile pro Variable, keine
Anführungszeichen (werden nicht entfernt). Variablen: README, Abschnitt
Konfiguration, und [`.env.example`](../.env.example).

```sh
BRING_EMAIL=<bring-konto>
BRING_PASSWORD=<bring-passwort>
MCP_PASSWORD=<aus Schritt 1>
PUBLIC_URL=https://bring.example.ch
FORWARDED_ALLOW_IPS=<aus Schritt 7>
# BRING_DEFAULT_LIST=Einkauf
```

Nicht setzen: `LISTEN_HOST`, `PORT`, `ALLOW_NON_LOOPBACK_LISTEN`, `DATA_DIR` (fest
im Skript bzw. Image). `FORWARDED_ALLOW_IPS` beim ersten Lauf weglassen (Standard
`127.0.0.1`, also kein `X-Forwarded-For` vertraut), siehe Schritt 7.

```sh
chmod 600 ~/bring/env
```

### Skript holen

Auf einem bestimmten Commit holen, lesen, ausführbar machen:

```sh
curl -fsSL -o ~/bring/bring-deploy.sh \
  https://raw.githubusercontent.com/<owner>/bring-mcp/<commit>/deploy/bring-deploy.sh
less ~/bring/bring-deploy.sh
chmod 700 ~/bring/bring-deploy.sh
command -v docker flock curl sha256sum
```

Das Skript aktualisiert sich nicht selbst. Neue Fassung auf dieselbe Weise holen,
Unterschied vorher prüfen.

## 6. Erster Lauf von Hand

```sh
~/bring/bring-deploy.sh
```

| Fall | Ausgabe | Exit-Code |
|------|---------|-----------|
| Gewechselt | `bring-deploy: deployed <tag> as <image>@sha256:…` (stdout) | 0 |
| Keine Änderung | keine | 0 |
| Fehler | `bring-deploy: error: …` (stderr), z.B. `check_config failed for deploy, old container keeps running: invalid configuration: MCP_PASSWORD …` | 1 |

Prüfen:

```sh
~/bring/bring-deploy.sh                        # zweiter Lauf: keine Ausgabe
docker ps                                      # bring-mcp läuft, (healthy)
docker logs bring-mcp 2>&1 | head -n 5         # "starting on 0.0.0.0:8765, public https://bring.example.ch"
curl -fsS https://bring.example.ch/health
```

Das Volume `bring-mcp-data` legt Docker beim ersten Start an und übernimmt dabei
den Besitzer von `/data` aus dem Image (UID 1000 im Container). Schlägt der Start
mit einem Schreibfehler auf `/data` fehl, `docker logs bring-mcp` lesen und hier
festhalten.

## 7. `FORWARDED_ALLOW_IPS` ermitteln

Der Server loggt die Client-IP bei Anmeldungen (`login ok from …`,
`wrong password from …`). uvicorn nimmt sie aus `X-Forwarded-For`, aber nur, wenn die
Verbindung von einer Adresse in `FORWARDED_ALLOW_IPS` kommt. Unter rootless Docker
kommen Verbindungen nicht von `127.0.0.1`, sondern von einer Adresse des
Docker-Netzes oder von RootlessKit; welche, ist vom Server abhängig.

Vorher die WAF auf `DetectionOnly` stellen (Schritt 9), sonst kann sie Login oder
MCP-Anfragen blocken.

1. Ohne `FORWARDED_ALLOW_IPS` (Schritt 5) den Connector in claude.ai hinzufügen
   (Schritt 10) und auf der Passwortseite einmal ein falsches Passwort eingeben.
2. `docker logs bring-mcp 2>&1 | grep 'wrong password'` zeigt jetzt die Adresse, von
   der Apache aus Sicht des Containers kommt (nicht die eigene IP).
3. Genau diese Adresse (oder das kleinste passende Netz, z.B. `/32`) in `~/bring/env`
   als `FORWARDED_ALLOW_IPS` eintragen, `~/bring/bring-deploy.sh` ausführen.
4. Nochmals falsches Passwort: Log zeigt jetzt die eigene öffentliche IP.
5. Fälschung prüfen: Der Login-Formular-POST mit gefälschtem Header muss weiterhin
   die echte IP loggen. Am einfachsten im Browser-Entwicklertool die
   `POST /login`-Anfrage als cURL kopieren, `-H 'X-Forwarded-For: 1.2.3.4'` ergänzen,
   ausführen; Log zeigt die eigene IP, nicht `1.2.3.4`. Apache hängt die echte IP
   rechts an, uvicorn nimmt den rechtesten nicht vertrauten Eintrag (beim Gateway
   geprüft: Apache setzt eine Stufe, 2026-12-04).

Nie `*`: dann nimmt uvicorn den linkesten Eintrag, den der Client selbst setzt.

Ergebnis 2026-12-12: Apache kommt von `172.16.0.1` (Gateway des Docker-Netzes),
also `FORWARDED_ALLOW_IPS=172.16.0.1`. Danach loggt der Server die echte IP, auch mit
gefälschtem `X-Forwarded-For` (geprüft).

## 8. Cron

```sh
crontab -e
```

```text
*/5 * * * * "$HOME"/bring/bring-deploy.sh >>"$HOME"/bring/deploy.log 2>&1
```

Opsone setzt in der Crontab `SHELL=` auf einen Wrapper (Ausgaben ins Syslog); die
Zeile stehen lassen, die Umleitung funktioniert darunter (beim Gateway geprüft
2026-12-03). Cron schickt keine Mail; Fehler stehen nur in `deploy.log`.

Optional Staples jeden Samstag um 9:00 (ohne LLM, siehe [deploy.md](deploy.md)):

```text
0 9 * * 6 docker exec bring-mcp python -m bring_mcp.staples >>"$HOME"/bring/staples.log 2>&1
```

Keine Überwachung, wie beim Gateway: Abstürze fängt `--restart always` ab, fehlerhafte
Images der Rollback; ein Ausfall fällt bei der nächsten Nutzung auf.

Deploy abschalten: Cron-Zeile entfernen; der laufende Container bleibt.

## 9. WAF zuerst `DetectionOnly`

Die WAF (ModSecurity mit OWASP CRS) prüft auch MCP-, OAuth- und Login-Anfragen;
Fehlalarme ergeben `403`. Vor dem ersten Test in `~/cnf/waf.conf`:

```text
SecRuleEngine DetectionOnly
```

```sh
waf-apply               # nach jeder Änderung, Ausgabe lesen
```

`waf-apply` ist ein zsh-Alias für `sudo /usr/local/vzscripts/waf-apply`; in `sh`
(z.B. `ssh host 'befehl'`) diesen Pfad direkt aufrufen.

Dann alle Werkzeuge mit der Claude-App testen (Schritt 10) und Treffer auswerten:

```sh
waf-filtered            # häufigste Regeln im aktuellen Error-Log
waf-filtered --all
waf-why "<pfad oder Request-ID>"
```

Zu erwarten (aus der Gateway-Erfahrung, hier nicht geprüft):

- `POST /mcp` mit Artikelnamen und Specs (`ARGS:params.arguments.*`); kurze Texte,
  vermutlich weniger Treffer als beim Gateway. Bei Treffern dieselbe Form der
  Ausnahme wie im Gateway (`ctl:ruleRemoveTargetByTag=OWASP_CRS;ARGS:…` für genau die
  Freitext-Argumente, Pfad `/mcp` statt `/`), inklusive der `params._meta…`-Varianten.
- `POST /login` mit `MCP_PASSWORD` (Base64 mit `+`, `/`, `=`): sollte keine Regel
  auslösen; sonst nur das Passwortfeld ausnehmen.
- `fetch_recipe` übergibt eine URL: Regeln gegen URLs in Argumenten (RFI) möglich.
  Ausnahme nur für dieses Argument.

Ausnahmen eng halten, nicht Regel 949110 abschalten, WAF nie ganz abschalten. Danach
`SecRuleEngine DetectionOnly` entfernen, `waf-apply`, Test wiederholen. Eingetragene
Ausnahmen hier dokumentieren.

Ergebnis 2026-12-12: Alle Werkzeuge (inkl. `fetch_recipe` mit URL), Login und OAuth
lösten keine Regel aus; keine Ausnahmen nötig, WAF wieder blockierend (Opsone-Vorgabe).

## 10. Connector in claude.ai

Einstellungen → Connectors → Custom Connector hinzufügen →
`https://bring.example.ch/mcp`. Die Passwortseite öffnet sich (zeigt **Claude** als
anfragenden Client und **claude.ai** als Ziel); `MCP_PASSWORD` eingeben.

Test (Web, dann Handy): Listen anzeigen, Artikel hinzufügen, ändern, abhaken,
entfernen, Rezept-URL, Staples. Danach `docker logs bring-mcp` (jeder Werkzeugaufruf
wird mit Argumenten geloggt) und `waf-filtered`.

## Betrieb

### Logs und Rotation

Das Skript setzt keine `--log-opt` (Optionen hängen vom Treiber ab). Einmalig prüfen:

```sh
docker info -f '{{.LoggingDriver}}'
cat ~/.config/docker/daemon.json 2>/dev/null   # log-opts von rootless Docker
```

Geprüft 2026-12-12: `syslog`, also nichts zu tun.

- `local`: rotiert selbst (Standard 5 × 20 MB). Nichts zu tun.
- `journald`/`syslog`: Rotation durch das System. Nichts zu tun.
- `json-file` ohne `max-size`: Log wächst unbegrenzt. Dann im Skript
  `--log-opt max-size=10m --log-opt max-file=5` ergänzen (Änderung per PR).

Ergebnis hier festhalten.

### Konfiguration ändern

`~/bring/env` bearbeiten. Der nächste Lauf erkennt die Änderung am Hash in
`~/bring/state`, prüft mit `check_config` und startet neu; sofort durch Aufruf von
Hand. Bei einem Fehler läuft der alte Container weiter: Ausgabe bzw. `deploy.log`
prüfen.

### Rollback mit `pin`

```sh
echo sha-<commit> >~/bring/pin
~/bring/bring-deploy.sh
```

Solange `pin` existiert, übernimmt das Skript keine neuen Releases. Nur kurz
verwenden: Der tägliche Scan (`security.yml`) prüft das Image hinter `deploy`. Fehler
mit einem Commit auf `main` beheben, dann:

```sh
rm ~/bring/pin
~/bring/bring-deploy.sh
```

### Zugriff entziehen

- Alle claude.ai-Tokens widerrufen (löscht auch die Staples):

  ```sh
  docker rm -f bring-mcp
  docker volume rm bring-mcp-data
  ~/bring/bring-deploy.sh
  ```

  Danach den Connector in claude.ai neu verbinden.
- `MCP_PASSWORD` wechseln: neuen Wert in `env`, nächster Lauf startet neu.
  Bestehende Tokens bleiben gültig; zusätzlich wie oben widerrufen.
- Bring-Zugang ganz kappen: Bring-Passwort ändern.
- `Too many attempts` ohne eigene Fehleingabe: jemand sperrt absichtlich. 15 Minuten
  warten oder `docker restart bring-mcp`.

### Snapshots

Opsone erstellt täglich einen Snapshot (30 Tage); das Home liegt unter
`~/backup/<zeitstempel>/`. Beim Gateway geprüft (2026-12-03/04): Das Datenverzeichnis
von rootless Docker und benannte Volumes liegen im Snapshot. `~/bring/` (env,
deploy.conf) liegt im Home.

Nach einer Wiederherstellung können widerrufene Tokens wieder gültig sein und eine
alte `env` zurückkommen: `env` prüfen; falls seither Tokens widerrufen wurden, wie
unter "Zugriff entziehen" das Volume neu anlegen. Eine verlorene Datenbank heisst
nur: Connector neu verbinden, Staples neu setzen.

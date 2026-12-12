#!/bin/sh
# Test of deploy/bring-deploy.sh against the local Docker daemon with a local
# registry (FORK.md), modelled on the Secondbrain Gateway's test-deploy.sh.
#
# Usage: sh deploy/test-deploy.sh   (builds the images itself)
#
# Prüft (Deutsch, wie im Gateway):
# - "Neuer Commit auf main": `deploy` zeigt auf A, dann auf B; der Lauf startet
#   jeweils genau diesen Digest (Label revision = Commit von B). Der Container
#   läuft read-only, ohne Capabilities, Port nur auf 127.0.0.1; die Daten in
#   /data (OAuth-Datenbank) bleiben beim Wechsel erhalten.
# - Zweiter Lauf ohne Änderung: Exit 0, keine Ausgabe.
# - "Konfiguration geändert": gültige Änderung der env-Datei bei gleichem Image
#   startet einen neuen Container mit der neuen Konfiguration; LISTEN_HOST und
#   PORT aus der env-Datei ändern nichts (das Skript setzt sie).
# - "Ungültige Konfiguration": neues Image mit ungültiger env-Datei (zu kurzes
#   MCP_PASSWORD bzw. von docker nicht lesbare Zeile): Fehler, der bisherige
#   Container läuft unverändert weiter.
# - "Neues Image startet nicht": Image ohne Server auf dem Port: Fehler, der
#   bisherige Digest läuft wieder und /health antwortet.
# - "Deployment festgehalten": `pin` mit älterem Tag startet diesen; ein
#   verschobenes `deploy` ändert nichts; ohne `pin` folgt der Lauf wieder
#   `deploy`.
# - Keine Ausgabe des Skripts enthält einen Wert aus einer der env-Dateien.
#
# Everything uses unique names (registry, container, volume, image repository
# on a random local port), so a real `bring-mcp` container is never touched.
# Secrets are throwaway values generated at runtime. Needs: docker, openssl,
# curl, plus what bring-deploy.sh needs (flock, sha256sum), i.e. Linux. On
# Docker Desktop run it in a Linux container with the Docker socket and the
# host network, e.g.:
#   docker run --rm --network host -v /var/run/docker.sock:/var/run/docker.sock \
#     -v "$PWD:/src" -w /src docker:cli sh -c \
#     'apk add -q flock curl openssl && sh deploy/test-deploy.sh'
set -eu

cd "$(dirname "$0")/.."
script="$PWD/deploy/bring-deploy.sh"

# registry:2, pinned by digest.
registry_image=registry@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373

id="test-deploy-$(od -An -N4 -tx4 /dev/urandom | tr -d ' \n')"
container="$id-bring"
volume="$id-data"
registry="$id-registry"

tmp="$(mktemp -d)"
dir="$tmp/bring"
mkdir "$dir"
image=""
cleanup() {
	docker rm -f "$container" "$container-old" "$registry" >/dev/null 2>&1 || true
	docker volume rm "$volume" >/dev/null 2>&1 || true
	if [ -n "$image" ]; then
		for t in $(docker image ls --format '{{.Repository}}:{{.Tag}}' "$image" 2>/dev/null); do
			docker image rm "$t" >/dev/null 2>&1 || true
		done
	fi
	rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

fail() {
	echo "test-deploy: FAIL: $*" >&2
	if [ -s "$tmp/out" ] || [ -s "$tmp/err" ]; then
		echo "test-deploy: last run (exit $rc): stdout: $(cat "$tmp/out") stderr: $(cat "$tmp/err")" >&2
	fi
	exit 1
}
ok() {
	echo "test-deploy: ok: $*"
}

# --- Local registry and ports -------------------------------------------------

# Random high ports instead of docker-assigned ones: on Docker Desktop an
# ephemeral host port is not reachable from a --network host container.
random_port() {
	echo $((20000 + $(od -An -N2 -tu2 /dev/urandom | tr -d ' \n') % 40000))
}
reg_port="$(random_port)"
port="$(random_port)"
[ "$port" != "$reg_port" ] || port=$((reg_port + 1))
docker run -d --name "$registry" -p "127.0.0.1:$reg_port:5000" "$registry_image" >/dev/null
image="127.0.0.1:$reg_port/bring-mcp"

i=0
until curl -fs -o /dev/null --max-time 2 "http://127.0.0.1:$reg_port/v2/"; do
	i=$((i + 1))
	[ "$i" -lt 30 ] || fail "local registry not reachable"
	sleep 1
done

# --- Images: A, B (different commits) and one without a server --------------

commit_a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
commit_b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
tag_a="sha-$commit_a"
tag_b="sha-$commit_b"
tag_broken=sha-broken
for c in "$commit_a" "$commit_b"; do
	docker build -q --pull=false --build-arg REVISION="$c" -t "$image:sha-$c" . >/dev/null
done
# Same code and configuration (check_config passes), but the default command
# serves nothing, so /health never answers.
printf 'FROM %s\nCMD ["python", "-c", "import time; time.sleep(3600)"]\n' "$image:$tag_a" |
	docker build -q --pull=false -t "$image:$tag_broken" - >/dev/null

digest_of() { # <tag>: repo@digest as bring-deploy.sh resolves it
	for d in $(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$image:$1"); do
		case "$d" in "$image@sha256:"*) echo "$d" && return ;; esac
	done
}
for t in "$tag_a" "$tag_b" "$tag_broken"; do
	docker push -q "$image:$t" >/dev/null
done
ref_a="$(digest_of "$tag_a")"
ref_b="$(digest_of "$tag_b")"
ref_broken="$(digest_of "$tag_broken")"
[ -n "$ref_a" ] && [ -n "$ref_b" ] && [ -n "$ref_broken" ] || fail "no digests after push"
[ "$ref_a" != "$ref_b" ] && [ "$ref_a" != "$ref_broken" ] || fail "images do not differ"

# Moves the pointer tag like release.yml does (same manifest, no new build).
release() { # <tag>
	docker tag "$image:$1" "$image:deploy"
	docker push -q "$image:deploy" >/dev/null
}

# --- Operator files ----------------------------------------------------------

write_conf() { # <health timeout>
	cat >"$dir/deploy.conf" <<EOF
IMAGE=$image
WEBSITE_PORT=$port
HEALTH_TIMEOUT=$1
CONTAINER=$container
VOLUME=$volume
EOF
}
write_conf 30

n_env=0
write_env() { # <email> <mcp password> [extra line]
	cat >"$dir/env" <<EOF
BRING_EMAIL=$1
BRING_PASSWORD=$bring_password
MCP_PASSWORD=$2
PUBLIC_URL=https://bring.example.com
FORWARDED_ALLOW_IPS=172.16.0.0/12
EOF
	if [ "$#" -gt 2 ]; then
		echo "$3" >>"$dir/env"
	fi
	# Every env file used is kept for the final output check.
	n_env=$((n_env + 1))
	cp "$dir/env" "$tmp/env.$n_env"
}

bring_password="test-bring-$(openssl rand -hex 16)"
secret_1="test-mcp-$(openssl rand -hex 16)"
secret_2="test-mcp-$(openssl rand -hex 16)"
short_secret="short-$(openssl rand -hex 4)"

# --- Helpers -----------------------------------------------------------------

rc=0
: >"$tmp/all.log"
run_deploy() {
	rc=0
	BRING_DEPLOY_CONF="$dir/deploy.conf" sh "$script" >"$tmp/out" 2>"$tmp/err" || rc=$?
	cat "$tmp/out" "$tmp/err" >>"$tmp/all.log"
}
expect_deployed() { # <tag> <ref>
	[ "$rc" -eq 0 ] || fail "expected success"
	[ "$(cat "$tmp/out")" = "bring-deploy: deployed $1 as $2" ] || fail "unexpected stdout"
	[ ! -s "$tmp/err" ] || fail "unexpected stderr"
}
expect_silent() {
	[ "$rc" -eq 0 ] || fail "expected exit 0"
	[ ! -s "$tmp/out" ] && [ ! -s "$tmp/err" ] || fail "expected no output"
}
expect_error() { # <text in the error line>
	[ "$rc" -ne 0 ] || fail "expected an error"
	[ ! -s "$tmp/out" ] || fail "unexpected stdout"
	[ "$(wc -l <"$tmp/err")" -eq 1 ] || fail "expected one line on stderr"
	grep -qF -- "$1" "$tmp/err" || fail "stderr lacks: $1"
}
running_ref() {
	docker container inspect -f '{{.Config.Image}}' "$container" 2>/dev/null || true
}
container_id() {
	docker container inspect -f '{{.Id}}' "$container" 2>/dev/null || true
}
expect_running() { # <ref>
	[ "$(running_ref)" = "$1" ] || fail "running $(running_ref), expected $1"
	[ "$(docker container inspect -f '{{.State.Running}}' "$container")" = true ] ||
		fail "$container is not running"
	if docker container inspect "$container-old" >/dev/null 2>&1; then
		fail "$container-old left over"
	fi
	i=0
	until [ "$(curl -fs --max-time 2 "http://127.0.0.1:$port/health" 2>/dev/null)" = '{"status":"ok"}' ]; do
		i=$((i + 1))
		[ "$i" -lt 30 ] || fail "/health does not answer ok"
		sleep 1
	done
}

# --- Neuer Commit auf main ---------------------------------------------------

write_env test@example.com "$secret_1"
release "$tag_a"
run_deploy
expect_deployed deploy "$ref_a"
expect_running "$ref_a"
ok "first deployment starts deploy -> A by digest"

hc="$(docker container inspect -f \
	'{{.HostConfig.ReadonlyRootfs}} {{.HostConfig.CapDrop}} {{.HostConfig.SecurityOpt}} {{.HostConfig.Tmpfs}} {{.HostConfig.RestartPolicy.Name}}' \
	"$container")"
[ "$hc" = "true [ALL] [no-new-privileges:true] map[/tmp:] always" ] || fail "unexpected container settings: $hc"
bindings="$(docker container inspect -f '{{range $p, $b := .HostConfig.PortBindings}}{{$p}}={{range $b}}{{.HostIP}}:{{.HostPort}} {{end}}{{end}}' "$container")"
[ "$bindings" = "8765/tcp=127.0.0.1:$port " ] || fail "unexpected port bindings: $bindings"
ok "container read-only, no capabilities, no-new-privileges, /tmp tmpfs, port on 127.0.0.1 only"

# Marker next to the OAuth database, to check the volume outlives the switch.
docker exec "$container" sh -c 'echo kept >/data/marker'

run_deploy
expect_silent
ok "second run without change: exit 0, no output"

release "$tag_b"
run_deploy
expect_deployed deploy "$ref_b"
expect_running "$ref_b"
rev="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$(running_ref)")"
[ "$rev" = "$commit_b" ] || fail "running image has revision $rev, expected $commit_b"
[ "$(docker exec "$container" cat /data/marker)" = kept ] || fail "data in /data lost on switch"
docker exec "$container" test -f /data/bring-mcp.sqlite || fail "no database in /data"
ok "Neuer Commit auf main: deploy -> B runs B (revision label), /data kept"

# --- Konfiguration geändert --------------------------------------------------

before="$(container_id)"
# LISTEN_HOST and PORT in the env file must not take effect.
write_env test2@example.com "$secret_2" "LISTEN_HOST=127.0.0.1
PORT=9999"
run_deploy
expect_deployed deploy "$ref_b"
expect_running "$ref_b"
[ "$(container_id)" != "$before" ] || fail "no new container after config change"
docker container inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$container" |
	grep -qxF BRING_EMAIL=test2@example.com || fail "new container lacks the new config"
run_deploy
expect_silent
ok "Konfiguration geändert: same image, new container with new config, env cannot move the listener"

# --- Ungültige Konfiguration -------------------------------------------------

before="$(container_id)"
release "$tag_a"
write_env test2@example.com "$short_secret"
run_deploy
expect_error "check_config failed for deploy, old container keeps running: invalid configuration: "
[ "$(container_id)" = "$before" ] || fail "container replaced despite invalid config"
expect_running "$ref_b"
ok "Ungültige Konfiguration (short MCP_PASSWORD): error, B keeps running"

# A line docker itself rejects (exit 125); its message would quote the line.
write_env test2@example.com "$secret_2" "BAD NAME $secret_1=x"
run_deploy
expect_error "check_config could not run for deploy (exit 125), old container keeps running"
[ "$(container_id)" = "$before" ] || fail "container replaced despite unreadable env file"
expect_running "$ref_b"
ok "Ungültige Konfiguration (env file docker rejects): error, B keeps running"

write_env test2@example.com "$secret_2" "LISTEN_HOST=127.0.0.1
PORT=9999"
release "$tag_b"
run_deploy
expect_silent
[ "$(container_id)" = "$before" ] || fail "container replaced"

# --- Neues Image startet nicht -----------------------------------------------

write_conf 5
release "$tag_broken"
run_deploy
expect_error "$ref_broken not healthy within 5s; previous container restarted"
expect_running "$ref_b"
ok "Neues Image startet nicht: error, B restarted and /health answers"

release "$tag_b"
write_conf 30
run_deploy
expect_silent

# --- Deployment festgehalten -------------------------------------------------

echo "$tag_a" >"$dir/pin"
run_deploy
expect_deployed "$tag_a" "$ref_a"
expect_running "$ref_a"
release "$tag_broken"
run_deploy
expect_silent
expect_running "$ref_a"
rm "$dir/pin"
release "$tag_b"
run_deploy
expect_deployed deploy "$ref_b"
expect_running "$ref_b"
ok "Deployment festgehalten: pin runs A, moved deploy ignored, unpinned follows deploy"

# --- No env values in any output ---------------------------------------------

[ -s "$tmp/all.log" ] || fail "no output captured"
for f in "$tmp"/env.*; do
	# Values of at least 8 characters (shorter ones match by chance), except
	# the non-secret PUBLIC_URL (check_config may name it) and LISTEN_HOST
	# (127.0.0.1 is also the local registry in every image reference).
	grep -vE '^(PUBLIC_URL|LISTEN_HOST)=' "$f" | sed 's/^[^=]*=//' | while IFS= read -r v; do
		if [ "${#v}" -ge 8 ] && grep -qF -- "$v" "$tmp/all.log"; then
			echo leak
		fi
	done
done >"$tmp/leaks"
for s in "$secret_1" "$secret_2" "$short_secret" "$bring_password"; do
	if grep -qF -- "$s" "$tmp/all.log"; then
		echo leak >>"$tmp/leaks"
	fi
done
rc=0
: >"$tmp/out"
: >"$tmp/err"
[ ! -s "$tmp/leaks" ] || fail "deploy output contains values from the env file"
ok "no output of bring-deploy.sh contains a value from the env files"

echo "test-deploy: all scenarios passed"

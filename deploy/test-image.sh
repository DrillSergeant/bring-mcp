#!/bin/sh
# Container test for a built bring-mcp image (FORK.md), modelled on the
# Secondbrain Gateway's test-image.sh.
#
# Usage: deploy/test-image.sh <image>
#
# Prüft (Deutsch, wie im Gateway):
# - `python -m bring_mcp.check_config` mit der env-Datei meldet "config ok";
#   mit zu kurzem MCP_PASSWORD Exit 1 und eine Zeile "invalid configuration:",
#   ohne den Wert.
# - Das Image startet wie in bring-deploy.sh (read-only, /tmp als tmpfs, ohne
#   Capabilities, nur das Volume /data) nur mit Variablen aus einer env-Datei:
#   /health antwortet {"status":"ok"}, der HEALTHCHECK des Images wird
#   "healthy", der Prozess läuft als uid 1000, die Datenbank in /data hat
#   Modus 600, /mcp ohne Token gibt 401, die OAuth-Metadaten nennen
#   PUBLIC_URL. Das Log enthält "starting on 0.0.0.0:8765", aber keinen der
#   Test-Secret-Werte.
# - Inhalt des Images: unveränderte Layer des Basis-Images (Digest aus dem
#   Dockerfile) plus Layer, die nur /app/.venv, /data, /home/app und die
#   Benutzerdateien in /etc enthalten. Zusätzliche Env-Variablen nur PATH,
#   DATA_DIR und PYTHON*, Labels nur revision und source, keine Secrets in
#   Image-Config und History.
#
# Secrets are throwaway values generated at runtime (openssl). Bring's API host
# points to loopback, so nothing leaves the machine (login is lazy anyway).
# Needs: docker, openssl, curl, tar. On Docker Desktop run it in a Linux
# container with the Docker socket and the host network, e.g.:
#   docker run --rm --network host -v /var/run/docker.sock:/var/run/docker.sock \
#     -v "$PWD:/src" -w /src docker:cli sh -c \
#     'apk add -q curl openssl && sh deploy/test-image.sh bring-mcp:ci'
set -eu

if [ "$#" -ne 1 ]; then
	echo "usage: $0 <image>" >&2
	exit 2
fi
image="$1"

cd "$(dirname "$0")/.."

id="test-image-$(od -An -N4 -tx4 /dev/urandom | tr -d ' \n')"
volume="$id-data"
tmp="$(mktemp -d)"
cid=""
cleanup() {
	if [ -n "$cid" ]; then
		docker rm -f "$cid" >/dev/null 2>&1 || true
	fi
	docker volume rm "$volume" >/dev/null 2>&1 || true
	rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

fail() {
	echo "test-image: FAIL: $*" >&2
	exit 1
}
ok() {
	echo "test-image: ok: $*"
}

# --- Throwaway configuration -------------------------------------------------

mcp_password="test-mcp-$(openssl rand -hex 16)"
bring_password="test-bring-$(openssl rand -hex 16)"
short_password="short-$(openssl rand -hex 4)"

env_file="$tmp/bring.env"
cat >"$env_file" <<EOF
BRING_EMAIL=test@example.com
BRING_PASSWORD=$bring_password
MCP_PASSWORD=$mcp_password
PUBLIC_URL=https://bring.example.com
FORWARDED_ALLOW_IPS=172.16.0.0/12
EOF

assert_no_secrets() { # <file> <what>
	for s in "$mcp_password" "$bring_password" "$short_password"; do
		if grep -qF -- "$s" "$1"; then
			fail "$2 contains a secret value"
		fi
	done
}

# Same container settings as deploy/bring-deploy.sh.
set -- -e LISTEN_HOST=0.0.0.0 -e ALLOW_NON_LOOPBACK_LISTEN=true -e PORT=8765 \
	--read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true

# --- check_config ------------------------------------------------------------

out="$(docker run --rm --network none --env-file "$env_file" "$@" "$image" \
	python -m bring_mcp.check_config 2>&1)" || fail "check_config with env file: $out"
[ "$out" = "config ok" ] || fail "check_config with env file: unexpected output: $out"
ok "check_config with env file"

rc=0
docker run --rm --network none --env-file "$env_file" -e MCP_PASSWORD="$short_password" "$@" "$image" \
	python -m bring_mcp.check_config >"$tmp/short.out" 2>&1 || rc=$?
[ "$rc" -eq 1 ] || fail "check_config with short MCP_PASSWORD: exit $rc, expected 1"
if [ "$(wc -l <"$tmp/short.out")" -ne 1 ] || ! grep -q '^invalid configuration: ' "$tmp/short.out"; then
	fail "check_config with short MCP_PASSWORD: unexpected output: $(cat "$tmp/short.out")"
fi
assert_no_secrets "$tmp/short.out" "check_config output"
ok "check_config rejects a short MCP_PASSWORD without printing it"

# --- Start from env file only ------------------------------------------------

# A random high port instead of a docker-assigned one: on Docker Desktop an
# ephemeral host port is not reachable from a --network host container.
addr="127.0.0.1:$((20000 + $(od -An -N2 -tu2 /dev/urandom | tr -d ' \n') % 40000))"
cid="$(docker run -d --env-file "$env_file" "$@" -p "$addr:8765" -v "$volume:/data" \
	--health-interval 1s --add-host api.getbring.com:127.0.0.1 "$image")"

mounts="$(docker inspect -f '{{range .Mounts}}{{.Type}}:{{.Destination}} {{end}}' "$cid")"
[ "$mounts" = "volume:/data " ] || fail "unexpected mounts: $mounts"

body=""
i=0
while [ "$i" -lt 30 ]; do
	if [ "$(docker inspect -f '{{.State.Running}}' "$cid")" != "true" ]; then
		docker logs "$cid" >&2 || true
		fail "container exited"
	fi
	if body="$(curl -fsS --max-time 2 "http://$addr/health" 2>/dev/null)"; then
		break
	fi
	i=$((i + 1))
	sleep 1
done
[ "$body" = '{"status":"ok"}' ] || fail "/health did not answer ok (got: $body)"
ok "/health answers ok (env file only, read-only, no capabilities, only /data mounted)"

i=0
until [ "$(docker inspect -f '{{.State.Health.Status}}' "$cid")" = healthy ]; do
	i=$((i + 1))
	[ "$i" -lt 30 ] || fail "image HEALTHCHECK did not report healthy"
	sleep 1
done
ok "image HEALTHCHECK reports healthy"

[ "$(docker exec "$cid" id -u)" = 1000 ] || fail "process does not run as uid 1000"
[ "$(docker exec "$cid" stat -c %a /data/bring-mcp.sqlite)" = 600 ] || fail "database is not mode 600"
if docker exec "$cid" touch /app/x 2>/dev/null; then
	fail "root filesystem is writable"
fi
ok "runs as uid 1000, database mode 600, root filesystem read-only"

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -X POST \
	-H 'Content-Type: application/json' -d '{}' "http://$addr/mcp")"
[ "$code" = 401 ] || fail "/mcp without token answered $code, expected 401"
curl -fsS --max-time 5 "http://$addr/.well-known/oauth-authorization-server" >"$tmp/meta" ||
	fail "no OAuth metadata"
grep -qF '"issuer":"https://bring.example.com' "$tmp/meta" || fail "OAuth metadata does not name PUBLIC_URL"
ok "/mcp needs a token, OAuth metadata names PUBLIC_URL"

docker logs "$cid" >"$tmp/logs" 2>&1
grep -qF 'starting on 0.0.0.0:8765, public https://bring.example.com' "$tmp/logs" ||
	fail "log lacks the start line"
assert_no_secrets "$tmp/logs" "container log"
ok "log shows start and no secret values"

# --- Image content -----------------------------------------------------------

base="$(grep '^FROM ' Dockerfile | tail -n 1 | awk '{print $2}')"
case "$base" in
*@sha256:*) ;;
*) fail "runtime base image in Dockerfile is not pinned by digest: $base" ;;
esac
docker image inspect "$base" >/dev/null 2>&1 || docker pull -q "$base" >/dev/null

layers() { docker image inspect -f '{{range .RootFS.Layers}}{{println .}}{{end}}' "$1" | sed '/^$/d'; }
layers "$base" >"$tmp/base.layers"
layers "$image" >"$tmp/image.layers"
n_base="$(wc -l <"$tmp/base.layers")"
head -n "$n_base" "$tmp/image.layers" | cmp -s - "$tmp/base.layers" ||
	fail "image does not start with the unchanged layers of $base"
ok "base layers unchanged ($n_base layers of $base)"

docker save "$image" -o "$tmp/image.tar"
mkdir "$tmp/save"
tar -xf "$tmp/image.tar" -C "$tmp/save"
n_extra=$(($(wc -l <"$tmp/image.layers") - n_base))
tr ',' '\n' <"$tmp/save/manifest.json" | grep -o 'blobs/sha256/[0-9a-f]*' |
	sed '1d' | tail -n "$n_extra" >"$tmp/extra.blobs"
# (sed 1d drops the Config blob, which comes first in manifest.json.)
[ "$(wc -l <"$tmp/extra.blobs")" -eq "$n_extra" ] || fail "cannot map layers in docker save output"
: >"$tmp/extra.files"
while read -r blob; do
	tar -tf "$tmp/save/$blob" >>"$tmp/extra.files"
done <"$tmp/extra.blobs"
unexpected="$(grep -vxE 'app/|app/\.venv/.*|data/|home/|home/app/.*|etc/|etc/(passwd|group|shadow|gshadow|subuid|subgid)-?' \
	"$tmp/extra.files" || true)"
[ -z "$unexpected" ] || fail "image contains unexpected files: $(echo "$unexpected" | head -n 20 | tr '\n' ' ')"
grep -qx 'app/\.venv/bin/python' "$tmp/extra.files" || fail "image lacks /app/.venv/bin/python"
ok "image adds only /app/.venv, /data, /home/app and user files in /etc"

envs() { docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" | sed '/^$/d' | sort; }
envs "$base" >"$tmp/base.env"
for e in $(envs "$image" | grep -vxF -f "$tmp/base.env"); do
	case "${e%%=*}" in
	PATH | DATA_DIR | PYTHONUNBUFFERED | PYTHONDONTWRITEBYTECODE) ;;
	*) fail "unexpected environment variable: ${e%%=*}" ;;
	esac
done
labels() { docker image inspect -f '{{range $k, $v := .Config.Labels}}{{println $k}}{{end}}' "$1" | sed '/^$/d' | sort; }
labels "$base" >"$tmp/base.labels"
extra_labels="$(labels "$image" | grep -vxF -f "$tmp/base.labels" || true)"
for l in $extra_labels; do
	case "$l" in
	org.opencontainers.image.revision | org.opencontainers.image.source) ;;
	*) fail "unexpected label: $l" ;;
	esac
done
docker history --no-trunc --format '{{.CreatedBy}}' "$image" >"$tmp/history"
if grep -qE 'BRING_(EMAIL|PASSWORD)|MCP_PASSWORD' "$tmp/history"; then
	fail "image history mentions credentials"
fi
docker image inspect "$image" >"$tmp/inspect"
assert_no_secrets "$tmp/inspect" "image config"
ok "image config: only expected env and labels, no credentials"

echo "test-image: all checks passed for $image"

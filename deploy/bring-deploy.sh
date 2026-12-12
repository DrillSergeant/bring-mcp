#!/bin/sh
# Pull-based deployment of the bring-mcp image (FORK.md), ported from the
# Secondbrain Gateway's gateway-deploy.sh.
#
# Usage: deploy/bring-deploy.sh   (from cron, e.g. every 5 minutes)
#
# Reads operator settings from $BRING_DEPLOY_CONF (default
# ~/bring/deploy.conf, see deploy/deploy.conf.example). Per run, under flock:
#   1. target tag = content of the pin file, else "deploy"; pull, read digest
#   2. no change in digest (running container) and env file hash (state): exit
#      0 without output
#   3. python -m bring_mcp.check_config with the new image and the env file;
#      on error the old container keeps running
#   4. stop the old container, start the new one by digest
#   5. wait for /health; success: write state, remove old; else remove new,
#      restart old
# One line on stdout (success) or stderr (error). Output never contains values
# from the env file: docker errors for the env file are not passed through.
#
# The container runs read-only, without capabilities, with its OAuth database
# on a named volume. It listens on all interfaces inside its own network
# (LISTEN_HOST, PORT and ALLOW_NON_LOOPBACK_LISTEN are set here and override
# the env file); the port is published on 127.0.0.1 only.
#
# Needs: docker, flock, curl and sha256sum (coreutils; hashes the env file so
# that the state file never holds a copy of it).
set -eu
umask 077 # state and lock file

me=bring-deploy

fail() {
	echo "$me: error: $*" >&2
	exit 1
}

conf="${BRING_DEPLOY_CONF:-$HOME/bring/deploy.conf}"
[ -r "$conf" ] || fail "cannot read config $conf"
# shellcheck source=/dev/null
. "$conf"

: "${IMAGE:?IMAGE not set in $conf}"
: "${WEBSITE_PORT:?WEBSITE_PORT not set in $conf}"
BRING_DIR="${BRING_DIR:-$(dirname "$conf")}"
ENV_FILE="${ENV_FILE:-$BRING_DIR/env}"
PIN_FILE="${PIN_FILE:-$BRING_DIR/pin}"
STATE_FILE="${STATE_FILE:-$BRING_DIR/state}"
LOCK_FILE="${LOCK_FILE:-$BRING_DIR/deploy.lock}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-60}"
CONTAINER="${CONTAINER:-bring-mcp}"
VOLUME="${VOLUME:-bring-mcp-data}"
old="$CONTAINER-old"

case "$IMAGE" in
'' | *@* | *[!A-Za-z0-9./:_-]*) fail "IMAGE must be a repository without tag or digest" ;;
esac
case "${IMAGE##*/}" in *:*) fail "IMAGE must be a repository without tag or digest" ;; esac
case "$WEBSITE_PORT" in '' | *[!0-9]*) fail "WEBSITE_PORT must be a number" ;; esac
case "$HEALTH_TIMEOUT" in '' | *[!0-9]*) fail "HEALTH_TIMEOUT must be a number of seconds" ;; esac
[ -r "$ENV_FILE" ] || fail "cannot read env file $ENV_FILE"

# Settings fixed by the container layout, not by the operator.
set -- -e LISTEN_HOST=0.0.0.0 -e ALLOW_NON_LOOPBACK_LISTEN=true -e PORT=8765 \
	--read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true

# Overlapping runs abort.
exec 9>"$LOCK_FILE"
flock -n 9 || fail "another run holds $LOCK_FILE"

exists() { docker container inspect "$1" >/dev/null 2>&1; }

# A run killed between steps 4 and 5 leaves the previous container renamed:
# restore it, so the comparison below starts from a verified state.
if exists "$old"; then
	docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
	if ! docker rename "$old" "$CONTAINER" >/dev/null 2>&1 || ! docker start "$CONTAINER" >/dev/null 2>&1; then
		fail "cannot restore leftover container $old"
	fi
fi

# --- 1. Target -----------------------------------------------------------------

tag=deploy
if [ -f "$PIN_FILE" ]; then
	read -r tag <"$PIN_FILE" || [ -n "$tag" ] || fail "pin file $PIN_FILE is empty"
	case "$tag" in '' | *[!A-Za-z0-9_.-]*) fail "pin file $PIN_FILE holds no valid tag" ;; esac
fi
docker pull -q "$IMAGE:$tag" >/dev/null 2>&1 || fail "cannot pull $IMAGE:$tag"
ref=""
for d in $(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$IMAGE:$tag"); do
	case "$d" in "$IMAGE@sha256:"*) ref="$d" ;; esac
done
[ -n "$ref" ] || fail "no digest for $IMAGE:$tag"

# --- 2. Compare ----------------------------------------------------------------

env_hash="$(sha256sum <"$ENV_FILE")"
env_hash="${env_hash%% *}"
running=""
if exists "$CONTAINER"; then
	running="$(docker container inspect -f '{{.Config.Image}}' "$CONTAINER")"
fi
last=""
if [ -r "$STATE_FILE" ]; then
	read -r last <"$STATE_FILE" || true
fi
if [ "$running" = "$ref" ] && [ "$last" = "$ref $env_hash" ]; then
	exit 0
fi

# --- 3. Check the configuration with the new image ---------------------------

# check_config prints only variable names and the non-secret PUBLIC_URL and
# LISTEN_HOST. Exit codes other than 0 and 1 come from docker itself (e.g. env
# file parse errors, which may quote lines of the file), so their output is
# dropped.
rc=0
out="$(docker run --rm --pull never --network none --env-file "$ENV_FILE" "$@" \
	"$ref" python -m bring_mcp.check_config 2>&1)" || rc=$?
case "$rc" in
0) ;;
1) fail "check_config failed for $tag, old container keeps running: $(echo "$out" | grep '^invalid configuration:' | head -n 1)" ;;
*) fail "check_config could not run for $tag (exit $rc), old container keeps running" ;;
esac

# --- 4. Switch -----------------------------------------------------------------

had_old=no
if exists "$CONTAINER"; then
	docker stop "$CONTAINER" >/dev/null 2>&1 || fail "cannot stop $CONTAINER"
	docker rename "$CONTAINER" "$old" >/dev/null 2>&1 || fail "cannot rename $CONTAINER"
	had_old=yes
fi

rollback() {
	docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
	if [ "$had_old" = yes ]; then
		if docker rename "$old" "$CONTAINER" >/dev/null 2>&1 && docker start "$CONTAINER" >/dev/null 2>&1; then
			fail "$1; previous container restarted"
		fi
		fail "$1; restarting previous container failed too"
	fi
	fail "$1; no previous container"
}

docker run -d --pull never --name "$CONTAINER" --restart always \
	-p "127.0.0.1:$WEBSITE_PORT:8765" -v "$VOLUME:/data" \
	--env-file "$ENV_FILE" "$@" "$ref" >/dev/null 2>&1 ||
	rollback "cannot start $ref"

# --- 5. Wait for /health -----------------------------------------------------

deadline=$(($(date +%s) + HEALTH_TIMEOUT))
until curl -fs -o /dev/null --max-time 2 "http://127.0.0.1:$WEBSITE_PORT/health"; do
	[ "$(date +%s)" -lt "$deadline" ] || rollback "$ref not healthy within ${HEALTH_TIMEOUT}s"
	sleep 1
done

echo "$ref $env_hash" >"$STATE_FILE"
docker rm -f "$old" >/dev/null 2>&1 || true
echo "$me: deployed $tag as $ref"

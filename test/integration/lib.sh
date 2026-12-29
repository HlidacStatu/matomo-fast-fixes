#!/usr/bin/env bash
# Shared by the integration tests of server/matomo-update.sh (run.sh,
# major-upgrade.sh): a stack in WORK, a local registry that plays GHCR and
# helpers. Sourcing it installs the cleanup trap.

TEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_DIR=$(cd "$TEST_DIR/../.." && pwd)
# shellcheck source=test/integration/it.env
source "$TEST_DIR/it.env"

WORK="$TEST_DIR/work"
UPDATE="$REPO_DIR/server/matomo-update.sh"
IMAGE="$IT_REGISTRY/matomo"
TRACKED="$IMAGE:$IT_TRACKED_TAG"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

cleanup() {
  local status=$?
  if ((status != 0)) && [[ -d $WORK ]]; then
    echo "--- update log"
    cat "$WORK/log/update.log" 2>/dev/null || true
    echo "--- compose logs"
    (cd "$WORK" && docker compose logs --no-color --tail 200) || true
  fi
  if [[ -d $WORK ]]; then
    (cd "$WORK" && docker compose down -v --remove-orphans) >/dev/null 2>&1 || true
  fi
  docker rm -f "$IT_REGISTRY_CONTAINER" >/dev/null 2>&1 || true
  sudo -n rm -rf "$WORK" 2>/dev/null || rm -rf "$WORK"
  exit "$status"
}
trap cleanup EXIT

compose() {
  (cd "$WORK" && docker compose "$@")
}

# Prints the image ID the container of SERVICE runs.
running_image() {
  docker inspect --format '{{.Image}}' "$(compose ps -a -q "$1")"
}

image_id() {
  docker image inspect --format '{{.Id}}' "$1"
}

publish() {
  docker tag "$1" "$TRACKED"
  docker push -q "$TRACKED" >/dev/null
}

last_event() {
  tail -n1 "$WORK/log/update.log" | jq -r .event
}

# has_event EVENT [FROM_LINE] - succeeds when EVENT was logged (optionally after FROM_LINE).
has_event() {
  tail -n +"$((${2:-0} + 1))" "$WORK/log/update.log" | jq -e --arg e "$1" 'select(.event == $e)' >/dev/null
}

log_lines() {
  wc -l <"$WORK/log/update.log" | tr -d ' '
}

marker_value() {
  # shellcheck disable=SC2016
  compose exec -T db sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" mariadb -N -u"$MYSQL_USER" "$MYSQL_DATABASE" -e "SELECT v FROM it_marker"' 2>/dev/null || true
}

run_update() {
  local status=0
  "$UPDATE" "$WORK/matomo-update.env" >/dev/null || status=$?
  echo "$status"
}

start_registry() {
  docker run -d --name "$IT_REGISTRY_CONTAINER" -p "$IT_REGISTRY_BIND:5000" "$IT_REGISTRY_IMAGE" >/dev/null
}

# Creates the stack directory and the configuration of matomo-update.sh.
prepare_stack() {
  rm -rf "$WORK"
  mkdir -p "$WORK/data" "$WORK/log"
  cp "$REPO_DIR/server/compose.yml" "$WORK/compose.yml"
  cp "$TEST_DIR/compose.override.yml" "$WORK/compose.override.yml"
  cp "$REPO_DIR/server/matomo.env.example" "$WORK/matomo.env"
  printf 'IT_DB_PASSWORD=%s\n' "$IT_DB_PASSWORD" >>"$WORK/matomo.env"
  touch "$WORK/msmtpd.env" "$WORK/geoip-updater.env"
  sed -e "s|^COMPOSE_PROJECT_NAME=.*|COMPOSE_PROJECT_NAME=$IT_PROJECT_NAME|" \
    -e "s|^MATOMO_DB_DIR=.*|MATOMO_DB_DIR=$WORK/data/db|" \
    -e "s|^MATOMO_WEB_DIR=.*|MATOMO_WEB_DIR=$WORK/data/web|" \
    -e "s|^MATOMO_GEOIP_DIR=.*|MATOMO_GEOIP_DIR=$WORK/data/geoip-updater|" \
    -e "s|^MATOMO_IMAGE=.*|MATOMO_IMAGE=$TRACKED|" \
    -e "s|^MATOMO_START_PERIOD=.*|MATOMO_START_PERIOD=$IT_START_PERIOD|" \
    -e "s|^MYSQL_PASSWORD=.*|MYSQL_PASSWORD=$IT_DB_PASSWORD|" \
    "$REPO_DIR/server/.env.example" >"$WORK/.env"
  sed -e "s|^COMPOSE_DIR=.*|COMPOSE_DIR=$WORK|" \
    -e "s|^BACKUP_DIR=.*|BACKUP_DIR=$WORK/backups|" \
    -e "s|^STATE_DIR=.*|STATE_DIR=$WORK/state|" \
    -e "s|^LOG_FILE=.*|LOG_FILE=$WORK/log/update.log|" \
    -e "s|^LOCK_FILE=.*|LOCK_FILE=$WORK/update.lock|" \
    -e "s|^WAIT_TIMEOUT_SECONDS=.*|WAIT_TIMEOUT_SECONDS=$IT_WAIT_TIMEOUT_SECONDS|" \
    "$REPO_DIR/server/matomo-update.env.example" >"$WORK/matomo-update.env"
}

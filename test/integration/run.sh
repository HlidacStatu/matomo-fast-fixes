#!/usr/bin/env bash
# Integration test of server/matomo-update.sh against a real Docker stack.
#
# A local registry plays GHCR. Three variants of the candidate image are pushed
# to the tracked tag one after another:
#   v1     - initial deployment
#   v2     - a regular update: must be deployed, backup must be created
#   broken - healthcheck always fails and, on its first probe, drops a marker
#            table (simulating a destructive migration): the script must roll
#            back to v2, restore the database (marker table back) and block
#            the broken image so the next run skips it.
#
# Usage: test/integration/run.sh CANDIDATE_IMAGE
set -euo pipefail

[[ $# -eq 1 ]] || { echo "usage: $0 CANDIDATE_IMAGE" >&2; exit 1; }
CANDIDATE=$1

# shellcheck source=test/integration/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "--- preparing images"
start_registry

printf 'FROM %s\nLABEL it.variant=v1\n' "$CANDIDATE" | docker build -q -t "$IMAGE:v1" - >/dev/null
printf 'FROM %s\nLABEL it.variant=v2\n' "$CANDIDATE" | docker build -q -t "$IMAGE:v2" - >/dev/null
docker build -q -t "$IMAGE:broken" --build-arg "BASE=$CANDIDATE" -f "$TEST_DIR/broken.Dockerfile" "$TEST_DIR" >/dev/null

echo "--- preparing stack"
prepare_stack
publish "$IMAGE:v1"
compose up -d --wait --wait-timeout "$IT_WAIT_TIMEOUT_SECONDS"
# shellcheck disable=SC2016
compose exec -T db sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" mariadb -u"$MYSQL_USER" "$MYSQL_DATABASE" -e "CREATE TABLE it_marker (v INT); INSERT INTO it_marker VALUES (42);"'

echo "--- case 1: nothing new"
status=$(run_update)
[[ $status == 0 ]] || fail "expected exit 0, got $status"
[[ $(last_event) == no_update ]] || fail "expected no_update, got $(last_event)"

echo "--- case 2: regular update"
publish "$IMAGE:v2"
v2_id=$(image_id "$IMAGE:v2")
status=$(run_update)
[[ $status == 0 ]] || fail "expected exit 0, got $status"
[[ $(last_event) == update_succeeded ]] || fail "expected update_succeeded, got $(last_event)"
[[ $(running_image matomo) == "$v2_id" ]] || fail "matomo does not run v2"
[[ $(running_image cron) == "$v2_id" ]] || fail "cron does not run v2"
ls "$WORK"/backups/matomo-db-*.sql.gz >/dev/null || fail "no database backup"
ls "$WORK"/backups/matomo-config-*.tar.gz >/dev/null || fail "no config backup"
[[ $(marker_value) == 42 ]] || fail "marker table lost after update"

echo "--- case 3: broken update is rolled back"
publish "$IMAGE:broken"
broken_id=$(image_id "$IMAGE:broken")
mark=$(log_lines)
status=$(run_update)
[[ $status == 1 ]] || fail "expected exit 1, got $status"
has_event restore_succeeded "$mark" || fail "database was not restored"
[[ $(last_event) == rollback_succeeded ]] || fail "expected rollback_succeeded, got $(last_event)"
[[ $(running_image matomo) == "$v2_id" ]] || fail "matomo was not rolled back to v2"
[[ $(running_image cron) == "$v2_id" ]] || fail "cron was not rolled back to v2"
[[ $(marker_value) == 42 ]] || fail "marker table not restored"
grep -qF "$broken_id" "$WORK/state/blocked-images" || fail "broken image not blocked"

echo "--- case 4: blocked image is skipped"
mark=$(log_lines)
status=$(run_update)
[[ $status == 0 ]] || fail "expected exit 0, got $status"
has_event image_blocked "$mark" || fail "blocked image was not reported"
[[ $(last_event) == no_update ]] || fail "expected no_update, got $(last_event)"
[[ $(running_image matomo) == "$v2_id" ]] || fail "matomo does not run v2 anymore"

echo "integration test passed"

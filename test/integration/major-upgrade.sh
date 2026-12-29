#!/usr/bin/env bash
# Integration test of a Matomo major upgrade with server/matomo-update.sh on
# an INSTALLED Matomo with data (run.sh covers the script itself, but with a
# Matomo that is not installed, so without any database migration).
#
# Installs PREVIOUS_IMAGE through its web installer, tracks visits, activates
# a third-party plugin that supports only the previous major and then:
#   1. a MariaDB release that the new major does not support is refused
#      before anything changes (exit 2),
#   2. a broken build of the new major (migrates the database, then fails its
#      healthcheck) is rolled back: previous version, schema, config and data,
#   3. the candidate is deployed: migrated schema, visits and reports kept,
#      tracking, archiving, login page and cron work.
#
# Usage: test/integration/major-upgrade.sh PREVIOUS_IMAGE CANDIDATE_IMAGE
set -euo pipefail

[[ $# -eq 2 ]] || { echo "usage: $0 PREVIOUS_IMAGE CANDIDATE_IMAGE" >&2; exit 1; }
PREVIOUS=$1
CANDIDATE=$2

# shellcheck source=test/integration/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

VERSION_LABEL=org.opencontainers.image.version

image_label_version() {
  docker image inspect --format "{{ index .Config.Labels \"$VERSION_LABEL\" }}" "$1"
}

sql() {
  # shellcheck disable=SC2016
  compose exec -T db sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" mariadb -N -B -u"$MYSQL_USER" "$MYSQL_DATABASE" -e "$1"' sh "$1"
}

table_exists() {
  [[ $(sql "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = '$1'") == 1 ]]
}

db_core_version() {
  sql "SELECT option_value FROM matomo_option WHERE option_name = 'version_core'"
}

code_version() {
  # shellcheck disable=SC2016
  compose exec -T matomo php -r 'require "/var/www/matomo/core/Version.php"; echo \Piwik\Version::VERSION;'
}

config_ini() {
  compose exec -T matomo cat /data/config/config.ini.php
}

expect() {
  [[ $2 == "$3" ]] || fail "$1: expected '$3', got '$2'"
}

# installer_step ACTION [curl args] - submits one step of the web installer,
# which must answer with a redirect to the next step.
installer_step() {
  local action=$1 code
  shift
  code=$(curl -sS -o "$WORK/installer.html" -w '%{http_code}' -b "$WORK/cookies" -c "$WORK/cookies" \
    "$@" "$IT_MATOMO_URL/index.php?module=Installation&action=$action")
  if [[ $code != 302 ]]; then
    sed -e 's/<[^>]*>//g' "$WORK/installer.html" | grep -v '^[[:space:]]*$' | tail -n 40 >&2
    fail "installer step $action answered $code"
  fi
}

install_matomo() {
  curl -fsS -o /dev/null "$IT_MATOMO_URL/index.php?module=Installation&action=systemCheck"
  installer_step databaseSetup --data-urlencode type=InnoDB --data-urlencode host=db \
    --data-urlencode username=matomo --data-urlencode "password=$IT_DB_PASSWORD" \
    --data-urlencode dbname=matomo --data-urlencode tables_prefix=matomo_ \
    --data-urlencode 'adapter=PDO\MYSQL' --data-urlencode schema=Mariadb --data-urlencode submit=Next
  curl -fsS -o /dev/null "$IT_MATOMO_URL/index.php?module=Installation&action=tablesCreation"
  installer_step setupSuperUser --data-urlencode "login=$IT_MATOMO_USER" \
    --data-urlencode "password=$IT_MATOMO_PASSWORD" --data-urlencode "password_bis=$IT_MATOMO_PASSWORD" \
    --data-urlencode email=it@example.org --data-urlencode submit=Next
  installer_step firstWebsiteSetup --data-urlencode siteName=IT --data-urlencode url=http://example.org \
    --data-urlencode timezone=UTC --data-urlencode ecommerce=0 --data-urlencode submit=Next
  installer_step finished --data-urlencode submit=Continue
}

# track VISITOR_ID - one page view of a new visitor.
track() {
  curl -fsS -o /dev/null -A 'Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0' \
    "$IT_MATOMO_URL/matomo.php?idsite=1&rec=1&_id=$1&new_visit=1&url=http%3A%2F%2Fexample.org%2F&action_name=IT&send_image=0"
}

visits() {
  sql "SELECT COUNT(*) FROM matomo_log_visit"
}

archive() {
  compose exec -T matomo console core:invalidate-report-data --sites=1 --dates="$REPORT_DATE" --periods=day >/dev/null
  compose exec -T matomo console core:archive --force-idsites=1 >"$WORK/archive.log" 2>&1 ||
    { cat "$WORK/archive.log" >&2; fail "core:archive failed"; }
}

# Visits of the test day in the Reporting API.
reported_visits() {
  curl -fsS "$IT_MATOMO_URL/index.php" --data-urlencode module=API --data-urlencode method=VisitsSummary.getVisits \
    --data-urlencode idSite=1 --data-urlencode period=day --data-urlencode "date=$REPORT_DATE" \
    --data-urlencode format=json --data-urlencode "token_auth=$TOKEN" | jq -r '.value // tostring'
}

expect_login_page() {
  local page
  page=$(curl -fsS "$IT_MATOMO_URL/index.php") || fail "login page is not served"
  [[ $page == *'name="form_password"'* ]] || fail "index.php is not the login page"
}

old_version=$(image_label_version "$PREVIOUS")
new_version=$(image_label_version "$CANDIDATE")
echo "--- upgrade $old_version -> $new_version"
[[ ${old_version%%.*} -lt ${new_version%%.*} ]] || fail "$CANDIDATE is not a newer major than $PREVIOUS"

start_registry
docker build -q -t "$IMAGE:broken" --build-arg "BASE=$CANDIDATE" -f "$TEST_DIR/broken.Dockerfile" "$TEST_DIR" >/dev/null
prepare_stack
publish "$PREVIOUS"
compose up -d --wait --wait-timeout "$IT_WAIT_TIMEOUT_SECONDS"

echo "--- installing Matomo $old_version"
install_matomo
expect "installed version" "$(db_core_version)" "$old_version"
REPORT_DATE=$(date -u +%F)
for id in 1111111111111111 2222222222222222 3333333333333333; do track "$id"; done
expect "tracked visits" "$(visits)" 3
TOKEN=$(curl -fsS "$IT_MATOMO_URL/index.php" --data-urlencode module=API --data-urlencode format=json \
  --data-urlencode method=UsersManager.createAppSpecificTokenAuth --data-urlencode "userLogin=$IT_MATOMO_USER" \
  --data-urlencode "passwordConfirmation=$IT_MATOMO_PASSWORD" --data-urlencode description=it | jq -r '.value')
archive
expect "reported visits before the upgrade" "$(reported_visits)" 3
compose cp "$TEST_DIR/ItOldPlugin" matomo:/data/plugins/ItOldPlugin >/dev/null
compose exec -T matomo console plugin:activate ItOldPlugin >/dev/null
[[ $(config_ini) == *'Plugins[] = "ItOldPlugin"'* ]] || fail "third-party plugin is not active"
sql "CREATE TABLE it_marker (v INT); INSERT INTO it_marker VALUES (42);"
# The image sets some options whenever it starts on an installed Matomo; restart
# once so that the config compared after the rollback already has them.
compose restart matomo >/dev/null
compose up -d --wait --wait-timeout "$IT_WAIT_TIMEOUT_SECONDS"
config_before=$(config_ini)
old_id=$(running_image matomo)

echo "--- case 1: unsupported MariaDB is refused"
publish "$CANDIDATE"
cp "$WORK/.env" "$WORK/.env.supported"
sed -i "s|^MARIADB_IMAGE=.*|MARIADB_IMAGE=$IT_UNSUPPORTED_MARIADB_IMAGE|" "$WORK/.env"
containers=$(compose ps -q | sort)
expect "exit status" "$(run_update)" 2
expect "last event" "$(last_event)" database_unsupported
expect "containers" "$(compose ps -q | sort)" "$containers"
mv "$WORK/.env.supported" "$WORK/.env"

echo "--- case 2: broken major upgrade is rolled back"
publish "$IMAGE:broken"
mark=$(log_lines)
expect "exit status" "$(run_update)" 1
expect "last event" "$(last_event)" rollback_succeeded
has_event db_restore "$mark" || fail "database was not restored"
expect "running image" "$(running_image matomo)" "$old_id"
expect "code version" "$(code_version)" "$old_version"
expect "database version" "$(db_core_version)" "$old_version"
if table_exists matomo_log_page_view_time; then fail "table of the new major is left in the database"; fi
expect "config.ini.php" "$(config_ini)" "$config_before"
expect "marker table" "$(marker_value)" 42
expect "visits after the rollback" "$(visits)" 3
expect "reported visits after the rollback" "$(reported_visits)" 3
expect_login_page

echo "--- case 3: major upgrade"
publish "$CANDIDATE"
mark=$(log_lines)
expect "exit status" "$(run_update)" 0
expect "last event" "$(last_event)" update_succeeded
if has_event verify_partial "$mark"; then fail "Matomo was treated as not installed"; fi
expect "running image" "$(running_image matomo)" "$(image_id "$CANDIDATE")"
expect "cron image" "$(running_image cron)" "$(image_id "$CANDIDATE")"
expect "code version" "$(code_version)" "$new_version"
expect "database version" "$(db_core_version)" "$new_version"
expect "visits" "$(visits)" 3
expect "reported visits from the old archives" "$(reported_visits)" 3
expect_login_page
track 4444444444444444
expect "visits after new tracking" "$(visits)" 4
archive
expect "reported visits after archiving" "$(reported_visits)" 4
compose exec -T cron matomo_archive >/dev/null || fail "archiving in the cron sidecar failed"
expect "next run" "$(run_update)" 0
expect "last event" "$(last_event)" no_update

echo "major upgrade test passed ($old_version -> $new_version)"

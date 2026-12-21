#!/usr/bin/env bash
# Tests the helper script of the Mac starter app
# (macos/starter/potion-zeitgeist.sh), run by CI (.github/workflows/ci.yml).
#
#   .github/scripts/mac-starter-test.sh          checks without Docker: texts,
#                                                Docker detection, background jobs
#                                                (runs on the macOS runner with its
#                                                bash 3.2, and on Linux)
#   .github/scripts/mac-starter-test.sh IMAGE    also the whole Docker flow with
#                                                that image: first start, status,
#                                                backups, stop, update, port in use
#
# macOS runners cannot run Docker, so the Docker flow runs on Linux. The
# AppleScript part is only compiled (macos/build-starter.sh), not run.
set -euo pipefail

IMAGE="${1:-}"
SOURCE_DIR="$(pwd)"
HELPER="$SOURCE_DIR/macos/starter/potion-zeitgeist.sh"
APPLESCRIPT="$SOURCE_DIR/macos/starter/Potion Zeitgeist.applescript"
WORK="$(mktemp -d)"

export PZ_HOME="$WORK/home"
export PZ_BACKUP_DIR="$WORK/backups"
export PZ_LOG_FILE="$WORK/starter.log"
export PZ_COMPOSE_FILE="$SOURCE_DIR/docker-compose.yml"
export PZ_LANG=en

PROJECT="pzstarter$$"
TEST_TAG=ghcr.io/siggijava/potion_zeitgeist:starter-ci

helper() { /bin/bash "$HELPER" "$@"; }

step() { printf '\n=== %s\n' "$*"; }

fail() {
  echo "FAIL: $*" >&2
  if [ -f "$PZ_LOG_FILE" ]; then
    echo "--- starter log" >&2
    tail -n 80 "$PZ_LOG_FILE" >&2
  fi
  exit 1
}

cleanup() {
  if [ -n "$IMAGE" ] && [ -f "$PZ_HOME/docker-compose.yml" ]; then
    COMPOSE_PROJECT_NAME="$PROJECT" docker compose -f "$PZ_HOME/docker-compose.yml" \
      --project-directory "$PZ_HOME" down -v --remove-orphans >/dev/null 2>&1 || true
    docker image rm "$TEST_TAG" >/dev/null 2>&1 || true
  fi
  [ -n "${LISTENER:-}" ] && kill "$LISTENER" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

backup_count() {
  find "$PZ_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '20*' 2>/dev/null | wc -l | tr -d ' '
}

newest_backup() {
  find "$PZ_BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '20*' | sort | tail -n 1
}

# ---- Without Docker --------------------------------------------------------

step "Syntax ($(/bin/bash --version | head -n 1))"
/bin/bash -n "$HELPER"

step "Every text the app asks for exists in German and English"
keys="$(
  {
    grep -o 'msg("[a-z_]*")' "$APPLESCRIPT" | sed 's/msg("\(.*\)")/\1/'
    grep -o 'runJob("[a-z-]*", "[a-z_]*")' "$APPLESCRIPT" | sed 's/.*", "\(.*\)")/\1/'
    grep -o 'fail err_[a-z_]*' "$HELPER" | sed 's/fail //'
    grep -o 'backup_failed err_[a-z_]*' "$HELPER" | sed 's/backup_failed //'
  } | sort -u
)"
[ -n "$keys" ] || fail "no text keys found"
for key in $keys; do
  de="$(PZ_LANG=de helper msg "$key")"
  en="$(PZ_LANG=en helper msg "$key")"
  [ -n "$de" ] && [ "$de" != "$key" ] || fail "no German text for $key"
  [ -n "$en" ] && [ "$en" != "$key" ] || fail "no English text for $key"
  case "$key" in
    title | ok) ;;
    *) [ "$de" != "$en" ] || fail "German and English text of $key are the same" ;;
  esac
done
echo "$(echo "$keys" | wc -l | tr -d ' ') texts checked"

step "The address follows APP_PORT in .env"
mkdir -p "$PZ_HOME"
[ "$(helper url)" = http://localhost:4000 ] || fail "default url: $(helper url)"
echo 'APP_PORT = "4123"' >"$PZ_HOME/.env"
[ "$(helper url)" = http://localhost:4123 ] || fail "url with APP_PORT: $(helper url)"
rm "$PZ_HOME/.env"

step "Docker detection"
FAKE="$WORK/fake-bin"
mkdir -p "$FAKE"
cat >"$FAKE/docker" <<'EOF'
#!/bin/bash
case "$1" in
  info) [ "${FAKE_ENGINE:-up}" = up ] ;;
  compose) [ "${2:-}" = version ] && [ "${FAKE_COMPOSE:-yes}" = yes ] ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$FAKE/docker"
check_status() {
  set +e
  PATH="$FAKE:$PATH" FAKE_ENGINE="$1" FAKE_COMPOSE="$2" helper check 2>/dev/null
  status=$?
  set -e
  echo "$status"
}
[ "$(check_status up yes)" = 0 ] || fail "check with a running Docker"
[ "$(check_status down yes)" = 11 ] || fail "check with Docker not running"
[ "$(check_status up no)" = 13 ] || fail "check without Compose"
echo "ok: 0 ready, 11 not running, 13 no Compose"

step "Background jobs"
job="$(helper job-start url)"
[ -d "$job" ] || fail "job-start did not print a folder: $job"
result=@running
for _ in $(seq 1 50); do
  result="$(helper job-check "$job")" || fail "job-check failed"
  [ "$result" = @running ] || break
  sleep 0.2
done
[ "$result" = http://localhost:4000 ] || fail "job result: $result"
[ ! -e "$job" ] || fail "job folder was not removed"
set +e
helper job-check /etc >/dev/null 2>&1
status=$?
set -e
[ "$status" = 2 ] || fail "job-check accepted a folder that is not a job"
# A failing job passes on its status and message.
job="$(PATH="$FAKE:$PATH" FAKE_ENGINE=up FAKE_COMPOSE=no helper job-start check)"
for _ in $(seq 1 50); do
  set +e
  result="$(helper job-check "$job" 2>"$WORK/job-err")"
  status=$?
  set -e
  [ "$result" = @running ] || break
  sleep 0.2
done
[ "$status" = 13 ] || fail "failed job status: $status"
grep -q "Docker Compose is missing" "$WORK/job-err" || fail "failed job message: $(cat "$WORK/job-err")"
echo "ok"

if [ -z "$IMAGE" ]; then
  echo
  echo "Checks without Docker passed."
  exit 0
fi

# ---- With Docker -----------------------------------------------------------

# An own project name, port and image tag, so the test never touches a real
# installation on the same machine.
export COMPOSE_PROJECT_NAME="$PROJECT"
docker tag "$IMAGE" "$TEST_TAG"
cat >"$PZ_HOME/.env" <<EOF
COMPOSE_PROJECT_NAME=$PROJECT
APP_VERSION=starter-ci
APP_PORT=4100
EOF
BASE=http://localhost:4100

step "check and status before the first start"
helper check || fail "check"
[ "$(helper status)" = stopped ] || fail "status before start: $(helper status)"
[ -f "$PZ_HOME/docker-compose.yml" ] || fail "docker-compose.yml was not copied"

step "First start"
out="$(helper start)" || fail "first start"
[ "$out" = first ] || fail "first start printed: $out"
curl -fsS "$BASE/health" >/dev/null || fail "app does not answer on $BASE"
[ "$(helper status)" = running ] || fail "status after start: $(helper status)"

step "The first start backed up the keys"
[ "$(backup_count)" = 1 ] || fail "backups after first start: $(backup_count)"
first_backup="$(newest_backup)"
grep -q '^VAULT_KEY=' "$first_backup/secrets.env.backup" || fail "no VAULT_KEY in the backup"
grep -q '^SECRET_KEY_BASE=' "$first_backup/secrets.env.backup" || fail "no SECRET_KEY_BASE in the backup"
[ "$(head -c 5 "$first_backup/backup.dump")" = PGDMP ] || fail "backup.dump is not a database dump"
vault_key="$(grep '^VAULT_KEY=' "$first_backup/secrets.env.backup")"

step "backup-if-due skips a fresh backup"
[ -z "$(helper backup-if-due)" ] || fail "backup-if-due made a backup"
[ "$(backup_count)" = 1 ] || fail "backups: $(backup_count)"

step "Backup"
sleep 1
folder="$(helper backup)" || fail "backup"
[ -d "$folder" ] || fail "backup printed no folder: $folder"
[ "$(backup_count)" = 2 ] || fail "backups: $(backup_count)"
[ -z "$(find "$PZ_BACKUP_DIR" -name '.incomplete-*')" ] || fail "incomplete backup folder left"

step "Restore check: the dump holds the app's tables"
docker compose -f "$PZ_HOME/docker-compose.yml" --project-directory "$PZ_HOME" cp "$folder/backup.dump" db:/tmp/check.dump
# Listed into a variable first: grep -q stops reading at the first match, and
# with pipefail the writer's broken pipe would fail the check at random.
listing="$(docker compose -f "$PZ_HOME/docker-compose.yml" --project-directory "$PZ_HOME" exec -T db \
  pg_restore --list /tmp/check.dump)" || fail "pg_restore cannot read the dump"
grep -q 'TABLE public users' <<<"$listing" || fail "users table missing in the dump"

step "Stop keeps the data, the next start is not a first start"
helper stop || fail "stop"
[ "$(helper status)" = stopped ] || fail "status after stop: $(helper status)"
if curl -fsS "$BASE/health" >/dev/null 2>&1; then fail "app still answers after stop"; fi
out="$(helper start)" || fail "second start"
[ -z "$out" ] || fail "second start printed: $out"
[ "$(helper status)" = running ] || fail "status after second start"

step "Update (with the image already there) backs up first and keeps the keys"
sleep 1
PZ_SKIP_PULL=1 helper update || fail "update"
[ "$(backup_count)" = 3 ] || fail "backups after update: $(backup_count)"
[ "$(grep '^VAULT_KEY=' "$(newest_backup)/secrets.env.backup")" = "$vault_key" ] || fail "VAULT_KEY changed"
[ "$(helper status)" = running ] || fail "status after update"

step "A port used by another program gives a clear message"
helper stop
python3 -m http.server 4101 --bind 0.0.0.0 >/dev/null 2>&1 &
LISTENER=$!
sleep 1
sed -i.bak 's/^APP_PORT=.*/APP_PORT=4101/' "$PZ_HOME/.env"
set +e
helper start >/dev/null 2>"$WORK/port-err"
status=$?
set -e
[ "$status" = 1 ] || fail "start on a used port: status $status"
grep -q "Port 4101 is already used" "$WORK/port-err" || fail "port message: $(cat "$WORK/port-err")"
kill "$LISTENER"
LISTENER=
mv "$PZ_HOME/.env.bak" "$PZ_HOME/.env"
helper start >/dev/null || fail "start after freeing the port"
[ "$(helper status)" = running ] || fail "status after freeing the port"

step "Background job with Docker"
job="$(helper job-start status)"
result=@running
for _ in $(seq 1 100); do
  result="$(helper job-check "$job")" || fail "job-check"
  [ "$result" = @running ] || break
  sleep 0.2
done
[ "$result" = running ] || fail "status job: $result"

echo
echo "Mac starter helper: all checks passed."

#!/usr/bin/env bash
# End-to-end test of the Mac app, run by CI (.github/workflows/ci.yml) on an
# Apple silicon and on an Intel Mac.
#
# Unpacks the download zip and runs the app in its test mode (PZ_SELFTEST:
# no browser, the app reports what it does to a file). Covers the first start
# with admin setup and login, quitting, restarting with the data kept,
# backups, restoring (also a backup with the wrong keys and one from the
# Docker package), leftovers of a crashed app, a busy port and an update.
# The app's data goes to a temporary folder (with spaces in its path, like
# "Application Support"), never to a real installation.
#
# Usage: .github/scripts/mac-app-test.sh dist/Potion-Zeitgeist-Mac.zip
#   MAC_TEST_ARTIFACTS=<folder>  keeps logs and window pictures there
set -euo pipefail

ZIP="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
ADMIN_NAME="Zeit Prüferin"
ADMIN_EMAIL=admin@example.com
ADMIN_PASSWORD=mac-test-password-123

WORK="$(mktemp -d)"
ARTIFACTS="${MAC_TEST_ARTIFACTS:-$WORK/artifacts}"
STATUS_DIR="$WORK/status"
mkdir -p "$ARTIFACTS" "$STATUS_DIR"

export PZ_HOME="$WORK/Library/Application Support/Potion Zeitgeist"
export PZ_LOG_DIR="$WORK/Library/Logs/Potion Zeitgeist"
export PZ_SOCKET_DIR="$WORK/socket"
export PZ_LANG=de
BACKUPS="$PZ_HOME/Backups"
APP_PID=""

step() { printf '\n=== %s\n' "$*"; }

collect() {
  cp -R "$PZ_LOG_DIR" "$ARTIFACTS/logs" 2>/dev/null || true
  cp -R "$STATUS_DIR" "$ARTIFACTS/status" 2>/dev/null || true
}

fail() {
  echo "FAIL: $*" >&2
  for log in launcher server postgres backup; do
    if [ -f "$PZ_LOG_DIR/$log.log" ]; then
      echo "--- $log.log" >&2
      tail -n 60 "$PZ_LOG_DIR/$log.log" >&2
    fi
  done
  exit 1
}

cleanup() {
  if [ -n "$APP_PID" ] && kill -0 "$APP_PID" 2>/dev/null; then
    kill -TERM "$APP_PID" 2>/dev/null || true
    sleep 15
  fi
  # Only the test's own programs (their paths are in the test's folder).
  pkill -9 -f "$PZ_HOME/runtime" 2>/dev/null || true
  collect
  rm -rf "$WORK/Applications"
}
trap cleanup EXIT

# The app as people get it: unpacked from the zip. The files of the runtime
# get the quarantine flag of a download; the app must copy them without it
# (macOS would refuse to run a quarantined program in this test).
step "Unpack the app"
ditto -x -k "$ZIP" "$WORK/Applications"
APP="$WORK/Applications/Potion Zeitgeist.app"
LAUNCHER="$APP/Contents/MacOS/Potion Zeitgeist"
codesign --verify --deep --strict "$APP" || fail "the app's signature is broken"
archs="$(lipo -archs "$LAUNCHER")"
[[ $archs == *arm64* && $archs == *x86_64* ]] || fail "the launcher is not universal: $archs"
quarantine="0083;$(printf '%x' "$(date +%s)");Safari;"
find "$APP/Contents/Resources/runtime" -type f -perm -u+x -print0 | xargs -0 xattr -w com.apple.quarantine "$quarantine"

# Starts the app in test mode. NAME names its status file; more variables
# (VAR=value) may follow.
start_app() {
  local name="$1"
  shift
  : >"$STATUS_DIR/$name"
  mkdir -p "$ARTIFACTS/windows/$name"
  env PZ_SELFTEST="$STATUS_DIR/$name" PZ_SELFTEST_SNAPSHOTS="$ARTIFACTS/windows/$name" "$@" \
    "$LAUNCHER" >>"$ARTIFACTS/launcher-$name.txt" 2>&1 &
  APP_PID=$!
}

# True when the status file NAME has a line "<words>" or "<words> ...".
has_line() { grep -Eq "^$2( |\$)" "$STATUS_DIR/$1" 2>/dev/null; }

# The value of the last "<word> <value>" line of a status file.
status_value() { sed -n "s/^$2 //p" "$STATUS_DIR/$1" | tail -n 1; }

# Waits for a line of the app (NAME WORD [SECONDS]); fails on an error line.
wait_for() {
  local name="$1" word="$2" seconds="${3:-300}" i
  for i in $(seq 1 $((seconds * 2))); do
    has_line "$name" "$word" && return 0
    if [ "$word" != error ] && has_line "$name" error; then
      fail "the app reported: $(grep '^error' "$STATUS_DIR/$name")"
    fi
    kill -0 "$APP_PID" 2>/dev/null || {
      has_line "$name" "$word" && return 0
      fail "the app ended before '$word' ($(tr '\n' '|' <"$STATUS_DIR/$name"))"
    }
    sleep 0.5
  done
  fail "no '$word' from the app within ${seconds}s"
}

# Quits the app like logging out does (SIGTERM) and checks that the database
# and the server stopped with it.
stop_app() {
  local name="$1" i
  kill -TERM "$APP_PID"
  for i in $(seq 1 240); do
    kill -0 "$APP_PID" 2>/dev/null || break
    sleep 0.5
  done
  kill -0 "$APP_PID" 2>/dev/null && fail "the app did not quit within 2 minutes"
  wait "$APP_PID" || true
  APP_PID=""
  has_line "$name" stopped || fail "the app did not report that it stopped"
  no_programs_left
}

# The database, the server and its helpers all run from the copied runtime.
no_programs_left() {
  local left
  left="$(pgrep -fl "$PZ_HOME/runtime" || true)"
  [ -z "$left" ] || fail "programs still run after quitting: $left"
}

runtime_dir() {
  find "$PZ_HOME/runtime" -mindepth 1 -maxdepth 1 -type d ! -name '.*' | head -n 1
}

psql_app() {
  "$(runtime_dir)/pgsql/bin/psql" --host="$PZ_SOCKET_DIR" --username=postgres --no-psqlrc \
    --set=ON_ERROR_STOP=1 --tuples-only --no-align --dbname=potion_zeitgeist "$@"
}

marker() { psql_app --command="SELECT v FROM ci_marker"; }

# Reads a page from stdin and prints its CSRF token.
csrf_token() {
  local html
  html="$(cat)"
  if [[ $html =~ \<meta\ name=\"csrf-token\"\ content=\"([^\"]+)\" ]]; then
    echo "${BASH_REMATCH[1]}"
  fi
}

status_of() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

# Logs in as the admin and checks that the dashboard shows the admin's name,
# which is stored encrypted: this only works with the original VAULT_KEY.
login_and_check() {
  local jar token result page
  jar="$(mktemp)"
  token="$(curl -fsS -c "$jar" -b "$jar" "$BASE/login" | csrf_token)"
  [ -n "$token" ] || fail "no CSRF token on /login"
  result="$(curl -sS -c "$jar" -b "$jar" -o /dev/null -w '%{http_code} %{redirect_url}' \
    --data-urlencode "_csrf_token=$token" \
    --data-urlencode "user[email]=$ADMIN_EMAIL" \
    --data-urlencode "user[password]=$ADMIN_PASSWORD" \
    "$BASE/login")"
  [ "$result" = "302 $BASE/" ] || fail "login failed: $result"
  page="$(curl -fsS -b "$jar" "$BASE/")" || fail "dashboard not reachable after login"
  [[ $page == *"${ADMIN_NAME}"* ]] || fail "dashboard does not show the admin's name"
  rm -f "$jar"
  echo "login ok, admin name readable"
}

# HTTP status of a LiveView websocket handshake sent with the given Origin.
websocket_status() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 3 --http1.1 \
    -H "Connection: Upgrade" -H "Upgrade: websocket" \
    -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
    -H "Origin: $1" "$BASE/live/websocket?vsn=2.0.0" || true
}

step "First start"
start_app first
wait_for first ready 600
BASE="$(status_value first ready)"
BASE="${BASE%/}"
[ "$BASE" = "http://localhost:4747" ] || fail "unexpected address $BASE"
has_line first "runtime-copied" || fail "the runtime was not copied out of the app"
has_line first "keys-generated SECRET_KEY_BASE VAULT_KEY" || fail "keys were not generated"
[ ! -e "$PZ_HOME/runtime/.incoming" ] || fail "an unfinished runtime copy was left"
quarantined="$(xattr -rl "$PZ_HOME/runtime" | grep -c com.apple.quarantine || true)"
[ "$quarantined" = "0" ] || fail "$quarantined files of the copied runtime are quarantined"
[ "$(stat -f '%Lp' "$PZ_HOME/secrets.env")" = "600" ] || fail "secrets.env is not private"
[ "$(stat -f '%Lp' "$PZ_HOME")" = "700" ] || fail "the data folder is not private"
[ "$(stat -f '%Lp' "$PZ_SOCKET_DIR")" = "700" ] || fail "the socket folder is not private"
[ "$(status_value first socket)" = "$PZ_SOCKET_DIR" ] || fail "socket folder: $(status_value first socket)"
cp "$PZ_HOME/secrets.env" "$WORK/secrets.first"

step "Health check, setup page and assets"
[ "$(curl -fsS "$BASE/health")" = "ok" ] || fail "/health"
[ "$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' "$BASE/")" = "302 $BASE/setup" ] || fail "/ does not lead to /setup"
curl -fsS "$BASE/setup" >"$WORK/setup.html"
assets="$(grep -oE '/assets/[^"?]+\.(css|js)' "$WORK/setup.html" | sort -u || true)"
[ "$(echo "$assets" | grep -c .)" -ge 2 ] || fail "setup page links no CSS/JS: $assets"
for asset in $assets /fonts/inter/inter-latin-400-normal.woff2 /images/logo.svg; do
  [ "$(status_of "$BASE$asset")" = "200" ] || fail "asset $asset is not served"
done

step "Create the admin through /setup"
jar="$(mktemp)"
token="$(curl -fsS -c "$jar" -b "$jar" "$BASE/setup" | csrf_token)"
result="$(curl -sS -c "$jar" -b "$jar" -o /dev/null -w '%{http_code} %{redirect_url}' \
  --data-urlencode "_csrf_token=$token" \
  --data-urlencode "user[name]=${ADMIN_NAME}" \
  --data-urlencode "user[email]=$ADMIN_EMAIL" \
  --data-urlencode "user[password]=$ADMIN_PASSWORD" \
  "$BASE/setup")"
[ "$result" = "302 $BASE/login" ] || fail "setup failed: $result"
login_and_check

step "Live pages: allowed and foreign origins"
[ "$(websocket_status "$BASE")" = "101" ] || fail "websocket from localhost refused"
[ "$(websocket_status http://127.0.0.1:4747)" = "101" ] || fail "websocket from 127.0.0.1 refused"
[ "$(websocket_status http://evil.example)" = "403" ] || fail "websocket from a foreign origin accepted"

step "Only this Mac can connect"
listening="$(lsof -nP -a -iTCP -sTCP:LISTEN -c beam || true)"
echo "$listening"
[[ $listening == *"127.0.0.1:4747 (LISTEN)"* ]] || fail "server does not listen on 127.0.0.1:4747"
[ "$(echo "$listening" | grep -c LISTEN)" = "1" ] || fail "server listens on more than 127.0.0.1:4747"
[ -z "$(lsof -nP -a -iTCP -sTCP:LISTEN -c postgres || true)" ] || fail "the database listens on a TCP port"
[ -z "$(pgrep -f "$PZ_HOME/runtime/.*epmd" || true)" ] || fail "epmd runs (Erlang distribution should be off)"

step "Database: time zone, marker for the backup tests"
psql_app --command="SELECT (now() AT TIME ZONE 'Europe/Berlin')::date" || fail "Europe/Berlin unknown to the database"
psql_app --command="CREATE TABLE ci_marker (v text); INSERT INTO ci_marker VALUES ('one')"
[ "$(psql_app --command='SELECT count(*) FROM users')" = "1" ] || fail "expected one user"

step "A second copy of the app only points to the first"
first_pid="$APP_PID"
start_app second
second_pid="$APP_PID"
for i in $(seq 1 60); do
  kill -0 "$second_pid" 2>/dev/null || break
  sleep 0.5
done
kill -0 "$second_pid" 2>/dev/null && fail "the second copy did not end"
APP_PID="$first_pid"
has_line second already-running || fail "the second copy did not see the first"
[ "$(curl -fsS "$BASE/health")" = "ok" ] || fail "the first copy stopped"

step "Quit"
has_line first "open http://localhost:4747/" || fail "the browser would not have been opened"
stop_app first

step "Start again: data and keys kept, first backup, backup from the menu"
start_app again PZ_SELFTEST_ACTION=backup
wait_for again ready
wait_for again backup 300
has_line again keys-generated && fail "keys were generated again"
cmp -s "$WORK/secrets.first" "$PZ_HOME/secrets.env" || fail "secrets.env changed"
login_and_check
auto_backup="$(status_value again backup-auto)"
menu_backup="$(status_value again backup)"
for folder in "$auto_backup" "$menu_backup"; do
  [ -d "$folder" ] || fail "backup folder $folder is missing"
  [[ $folder == "$BACKUPS/"* ]] || fail "backup $folder is not in $BACKUPS"
  for file in potion_zeitgeist.dump secrets.env README.txt; do
    [ -s "$folder/$file" ] || fail "$file missing in $folder"
  done
  cmp -s "$folder/secrets.env" "$PZ_HOME/secrets.env" || fail "the backup's keys differ"
done
[ -z "$(find "$BACKUPS" -maxdepth 1 -name '.incomplete-*')" ] || fail "an incomplete backup was left"
psql_app --command="UPDATE ci_marker SET v = 'two'"
stop_app again

step "Restore the backup"
start_app restore "PZ_SELFTEST_ACTION=restore:$menu_backup"
wait_for restore ready
wait_for restore restored 600
[ "$(marker)" = "one" ] || fail "restored marker: $(marker)"
login_and_check
safety="$(status_value restore safety-backup)"
[[ $safety == *_before-restore* ]] || fail "no safety backup before the restore: $safety"
saved="$("$(runtime_dir)/pgsql/bin/pg_restore" --data-only --table=ci_marker --file=- "$safety/potion_zeitgeist.dump")"
[[ $saved == *$'\ntwo\n'* ]] || fail "the safety backup does not hold the data from before the restore"
[ "$(psql_app --command="SELECT count(*) FROM pg_database WHERE datname LIKE 'potion_zeitgeist_%'")" = "0" ] ||
  fail "databases of the restore were left"
stop_app restore

step "A backup with other keys is refused, the data stays (Docker file names)"
docker_like="$WORK/docker-backup"
mkdir -p "$docker_like"
cp "$menu_backup/potion_zeitgeist.dump" "$docker_like/backup.dump"
sed "s|^VAULT_KEY=.*|VAULT_KEY=$(head -c 32 /dev/urandom | base64)|" "$menu_backup/secrets.env" >"$docker_like/secrets.env.backup"
start_app wrongkey "PZ_SELFTEST_ACTION=restore:$docker_like"
wait_for wrongkey ready
psql_app --command="UPDATE ci_marker SET v = 'three'"
wait_for wrongkey error 600
grep -q "^error Die Schlüssel" "$STATUS_DIR/wrongkey" || fail "unexpected error: $(grep '^error' "$STATUS_DIR/wrongkey")"
sleep 2
kill -0 "$APP_PID" 2>/dev/null || fail "the app ended after the refused restore"
[ "$(curl -fsS "$BASE/health")" = "ok" ] || fail "the server does not run after the refused restore"
[ "$(marker)" = "three" ] || fail "the data changed: $(marker)"
login_and_check
stop_app wrongkey

step "A folder without a backup is refused, the app keeps running"
mkdir -p "$WORK/no-backup"
start_app nodump "PZ_SELFTEST_ACTION=restore:$WORK/no-backup"
wait_for nodump ready
wait_for nodump error 60
grep -q "^error In diesem Ordner ist keine Datensicherung" "$STATUS_DIR/nodump" ||
  fail "unexpected error: $(grep '^error' "$STATUS_DIR/nodump")"
[ "$(curl -fsS "$BASE/health")" = "ok" ] || fail "the server does not run after the refused restore"
[ "$(marker)" = "three" ] || fail "the data changed: $(marker)"
stop_app nodump

step "The same backup with the right keys (Docker file names)"
cp "$menu_backup/secrets.env" "$docker_like/secrets.env.backup"
start_app docker "PZ_SELFTEST_ACTION=restore:$docker_like"
wait_for docker restored 600
[ "$(marker)" = "one" ] || fail "restored marker: $(marker)"
login_and_check
stop_app docker

step "Leftovers of a crashed app are stopped on the next start"
start_app crash
wait_for crash ready
old_server="$(cat "$PZ_HOME/run/server.pid")"
old_database="$(head -n 1 "$PZ_HOME/postgres/postmaster.pid")"
kill -9 "$APP_PID"
wait "$APP_PID" 2>/dev/null || true
APP_PID=""
sleep 1
kill -0 "$old_server" && kill -0 "$old_database" || fail "test setup: server and database did not outlive the app"
start_app aftercrash
wait_for aftercrash ready
[ "$(status_value aftercrash ready)" = "http://localhost:4747/" ] || fail "port changed after the crash"
kill -0 "$old_server" 2>/dev/null && fail "the old server still runs"
[ "$(head -n 1 "$PZ_HOME/postgres/postmaster.pid")" != "$old_database" ] || fail "the old database server still runs"
login_and_check
stop_app aftercrash

step "Another program uses the port"
python3 -m http.server 4747 --bind 127.0.0.1 >/dev/null 2>&1 &
blocker=$!
sleep 2
start_app port
wait_for port ready
[ "$(status_value port ready)" = "http://localhost:4748/" ] || fail "no free port chosen: $(status_value port ready)"
[ "$(tr -d '\n' <"$PZ_HOME/port")" = "4748" ] || fail "the new port was not saved"
stop_app port
kill "$blocker"
wait "$blocker" 2>/dev/null || true

step "Update: backup before the new version, old runtime removed"
build_id="$(cat "$PZ_HOME/version")"
echo "0.0.1-1-old" >"$PZ_HOME/version"
mkdir -p "$PZ_HOME/runtime/0.0.1-1-old/release"
start_app update
wait_for update ready
[[ "$(status_value update backup-auto)" == *_before-update* ]] || fail "no backup before the update"
[ ! -e "$PZ_HOME/runtime/0.0.1-1-old" ] || fail "the old runtime was not removed"
[ "$(cat "$PZ_HOME/version")" = "$build_id" ] || fail "version file: $(cat "$PZ_HOME/version")"
BASE="http://localhost:4748"
login_and_check
stop_app update

step "Logs and window pictures"
for log in launcher server postgres; do
  [ -s "$PZ_LOG_DIR/$log.log" ] || fail "$log.log is missing"
done
pictures="$(find "$ARTIFACTS/windows" -name '*.png' | wc -l | tr -d ' ')"
[ "$pictures" -ge 5 ] || fail "only $pictures window pictures"

step "All Mac app checks passed"

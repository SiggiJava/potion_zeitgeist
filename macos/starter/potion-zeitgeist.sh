#!/bin/bash
# The work behind "Potion Zeitgeist.app", the starter app for macOS.
#
# The app (Potion Zeitgeist.applescript) shows the dialogs and calls this
# script with one action. The app itself runs in Docker with the same
# docker-compose.yml as every other Docker installation (copied from the app's
# Resources folder), so the data lives in the same Docker volumes and
# survives updates of the app and of this starter.
#
#   check          0: Docker is ready, 10: Docker is not installed,
#                  11: Docker is installed but not running, 13: no Compose
#   start-engine   opens Docker Desktop (or OrbStack) and waits until it answers
#   status         prints running, starting or stopped
#   start          starts the app (downloads it on the first start) and waits
#                  until it answers. On the very first start it also backs up
#                  the new keys and prints "first" (or "first-nobackup")
#   update         backup, then downloads the newest version and restarts
#   backup         writes a backup (database and keys), prints its folder
#   backup-if-due  the same, when the last backup is older than 7 days
#   stop           stops the app; the data is kept
#   url            prints the address of the app
#   log-path       prints where the log is
#   msg KEY        prints a text of the app in the user's language
#   job-start ACTION / job-check JOB
#                  run an action in the background, so the app's progress
#                  window stays responsive while it runs
#
# Texts for the user go to stderr (shown in the error dialog); everything else
# goes to the log, ~/Library/Logs/Potion Zeitgeist.log. Written for the bash
# 3.2 that ships with macOS.
#
# For tests the places can be changed: PZ_HOME, PZ_BACKUP_DIR, PZ_LOG_FILE,
# PZ_COMPOSE_FILE; PZ_SKIP_PULL=1 makes "update" use the images already there.

set -u

SELF="$0"
LANG_CODE="${PZ_LANG:-en}"
APP_HOME="${PZ_HOME:-$HOME/Library/Application Support/Potion Zeitgeist}"
BACKUP_ROOT="${PZ_BACKUP_DIR:-$HOME/Documents/Potion Zeitgeist/Backups}"
LOG_FILE="${PZ_LOG_FILE:-$HOME/Library/Logs/Potion Zeitgeist.log}"
COMPOSE_SOURCE="${PZ_COMPOSE_FILE:-$(cd "$(dirname "$0")" && pwd)/docker-compose.yml}"
COMPOSE_FILE_NAME=docker-compose.yml

# Apps started from the Finder get a minimal PATH. Docker Desktop puts its
# command into /usr/local/bin or ~/.docker/bin, OrbStack into ~/.orbstack/bin,
# Homebrew into /opt/homebrew/bin. Appended, so a PATH set by the caller wins.
PATH="$PATH:/usr/local/bin:$HOME/.docker/bin:/opt/homebrew/bin:$HOME/.orbstack/bin:/Applications/Docker.app/Contents/Resources/bin:$HOME/Applications/Docker.app/Contents/Resources/bin"
export PATH

# ---- Texts ---------------------------------------------------------------

# Prints the German or the English text.
m() {
  if [ "$LANG_CODE" = de ]; then printf '%s' "$1"; else printf '%s' "$2"; fi
}

msg() {
  case "$1" in
    title) m "Potion Zeitgeist" "Potion Zeitgeist" ;;
    starting) m "Potion Zeitgeist wird gestartet …" "Starting Potion Zeitgeist …" ;;
    checking_docker) m "Docker wird geprüft." "Checking Docker." ;;
    starting_docker) m "Docker Desktop wird gestartet. Beim ersten Mal bitte das Fenster von Docker Desktop beachten." "Starting Docker Desktop. The first time, please follow the Docker Desktop window." ;;
    starting_app) m "Die App wird gestartet. Beim ersten Start wird sie heruntergeladen (etwa 200 MB), das kann einige Minuten dauern." "Starting the app. On the first start it is downloaded (about 200 MB), which can take a few minutes." ;;
    need_docker) m "Potion Zeitgeist läuft in Docker. Bitte zuerst Docker Desktop installieren und einmal öffnen, danach Potion Zeitgeist wieder starten." "Potion Zeitgeist runs in Docker. Please install Docker Desktop and open it once, then start Potion Zeitgeist again." ;;
    get_docker) m "Docker Desktop laden" "Get Docker Desktop" ;;
    cancel) m "Abbrechen" "Cancel" ;;
    close) m "Schließen" "Close" ;;
    ok) m "OK" "OK" ;;
    run) m "Ausführen" "Run" ;;
    show_log) m "Protokoll anzeigen" "Show log" ;;
    menu_prompt) m "Potion Zeitgeist läuft. Was soll passieren?" "Potion Zeitgeist is running. What would you like to do?" ;;
    menu_open) m "Im Browser öffnen" "Open in browser" ;;
    menu_backup) m "Datensicherung erstellen" "Back up data" ;;
    menu_update) m "Auf die neueste Version aktualisieren" "Update to the newest version" ;;
    menu_stop) m "Beenden (die Daten bleiben erhalten)" "Stop (the data is kept)" ;;
    backing_up) m "Die Datensicherung wird erstellt." "Creating the backup." ;;
    backup_done) m "Die Datensicherung (Datenbank und Schlüssel) liegt im geöffneten Ordner. Bitte zusätzlich an einem anderen Ort aufbewahren, z. B. auf einem USB-Stick." "The backup (database and keys) is in the folder that was just opened. Please keep a copy somewhere else as well, e.g. on a USB stick." ;;
    updating) m "Erst wird eine Datensicherung erstellt, dann die neueste Version geladen und gestartet." "Creating a backup first, then downloading and starting the newest version." ;;
    update_done) m "Potion Zeitgeist ist auf dem neuesten Stand." "Potion Zeitgeist is up to date." ;;
    stopping) m "Potion Zeitgeist wird beendet." "Stopping Potion Zeitgeist." ;;
    stop_done) m "Potion Zeitgeist ist beendet, die Daten bleiben erhalten. Docker Desktop läuft weiter und lässt sich über sein Symbol in der Menüleiste beenden." "Potion Zeitgeist has stopped; the data is kept. Docker Desktop keeps running; quit it from its icon in the menu bar." ;;
    first_start) m "Potion Zeitgeist ist bereit. Beim ersten Öffnen wird das Administrator-Konto angelegt.

Die Daten liegen in Docker Desktop. Wer Docker Desktop deinstalliert oder auf Werkseinstellungen zurücksetzt, löscht sie. Die Schlüssel wurden deshalb schon unter Dokumente › Potion Zeitgeist › Backups gesichert. Bitte regelmäßig eine Datensicherung erstellen (dieses Programm erneut öffnen) und den Ordner auch an einem anderen Ort aufbewahren." "Potion Zeitgeist is ready. On the first visit you create the administrator account.

The data lives in Docker Desktop: uninstalling Docker Desktop or resetting it to factory defaults deletes it. The keys have therefore already been saved to Documents › Potion Zeitgeist › Backups. Please create a backup regularly (open this app again) and keep that folder somewhere else as well." ;;
    first_start_nobackup) m "Potion Zeitgeist ist bereit. Beim ersten Öffnen wird das Administrator-Konto angelegt.

Die Daten liegen in Docker Desktop. Wer Docker Desktop deinstalliert oder auf Werkseinstellungen zurücksetzt, löscht sie. Die erste Datensicherung hat nicht geklappt: Bitte dieses Programm erneut öffnen und „Datensicherung erstellen“ wählen." "Potion Zeitgeist is ready. On the first visit you create the administrator account.

The data lives in Docker Desktop: uninstalling Docker Desktop or resetting it to factory defaults deletes it. The first backup did not work: please open this app again and choose \"Back up data\"." ;;
    backup_warning) m "Die regelmäßige Datensicherung hat nicht geklappt:" "The regular backup did not work:" ;;
    error_title) m "Potion Zeitgeist: Fehler" "Potion Zeitgeist: error" ;;
    err_no_compose) m "Docker ist installiert, aber Docker Compose fehlt. Bitte Docker Desktop installieren oder aktualisieren." "Docker is installed, but Docker Compose is missing. Please install or update Docker Desktop." ;;
    err_engine_timeout) m "Docker Desktop antwortet nicht. Falls es ein Fenster zeigt (z. B. die Nutzungsbedingungen beim ersten Start), dort bitte fertig klicken und Potion Zeitgeist danach wieder starten." "Docker Desktop does not answer. If it shows a window (e.g. its terms on the first start), please finish there and start Potion Zeitgeist again." ;;
    err_no_engine_app) m "Docker Desktop wurde nicht gefunden. Bitte Docker Desktop installieren." "Docker Desktop was not found. Please install Docker Desktop." ;;
    err_port) m "Der Port $(app_port) ist schon von einem anderen Programm belegt. Bitte das andere Programm beenden oder in der Datei .env im Ordner „${APP_HOME}“ eine Zeile APP_PORT=4001 eintragen." "Port $(app_port) is already used by another program. Please quit that program, or add the line APP_PORT=4001 to the file .env in the folder \"${APP_HOME}\"." ;;
    err_start) m "Potion Zeitgeist konnte nicht gestartet werden. Einzelheiten stehen im Protokoll." "Potion Zeitgeist could not be started. The log has the details." ;;
    err_key) m "Potion Zeitgeist startet nicht, weil der Schlüssel (VAULT_KEY) nicht zu den gespeicherten Daten passt. Die Daten sind unverändert. Bitte den Schlüssel aus der letzten Datensicherung wiederherstellen (siehe Anleitung)." "Potion Zeitgeist does not start because the key (VAULT_KEY) does not match the stored data. The data is unchanged. Please restore the key from the last backup (see the instructions)." ;;
    err_download_first) m "Potion Zeitgeist konnte nicht heruntergeladen werden. Besteht eine Internetverbindung?" "Potion Zeitgeist could not be downloaded. Is there an internet connection?" ;;
    err_download) m "Die neue Version konnte nicht geladen werden. Besteht eine Internetverbindung? Potion Zeitgeist läuft in der bisherigen Version weiter." "The new version could not be downloaded. Is there an internet connection? Potion Zeitgeist keeps running in the previous version." ;;
    err_backup) m "Die Datensicherung ist fehlgeschlagen, es wurde nichts verändert. Einzelheiten stehen im Protokoll." "The backup failed; nothing was changed. The log has the details." ;;
    err_backup_access) m "Kein Zugriff auf den Ordner Dokumente. Bitte unter Systemeinstellungen › Datenschutz & Sicherheit › Dateien und Ordner für Potion Zeitgeist erlauben und die Sicherung wiederholen." "No access to the Documents folder. Please allow it for Potion Zeitgeist under System Settings › Privacy & Security › Files and Folders and try again." ;;
    err_not_running) m "Potion Zeitgeist läuft nicht." "Potion Zeitgeist is not running." ;;
    err_stop) m "Potion Zeitgeist konnte nicht beendet werden. Einzelheiten stehen im Protokoll." "Potion Zeitgeist could not be stopped. The log has the details." ;;
    err_files) m "Der Ordner „${APP_HOME}“ kann nicht angelegt werden." "The folder \"${APP_HOME}\" cannot be created." ;;
    err_unknown) m "Etwas ist schiefgegangen. Einzelheiten stehen im Protokoll." "Something went wrong. The log has the details." ;;
    *) printf '%s' "$1" ;;
  esac
}

# ---- Helpers -------------------------------------------------------------

log() {
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_FILE" 2>/dev/null
}

# Runs a command, its output into the log only.
logged() {
  log "\$ $*"
  "$@" >>"$LOG_FILE" 2>&1
}

# Shows the text for KEY to the user (stderr) and stops with status 1.
fail() {
  text="$(msg "$1")"
  log "ERROR: $text"
  printf '%s\n' "$text" >&2
  exit "${2:-1}"
}

# Runs a command and kills it after SECONDS (macOS has no timeout command).
with_timeout() {
  secs="$1"
  shift
  "$@" &
  cmd_pid=$!
  # Its output goes nowhere, so nothing waits for the sleep left behind.
  (sleep "$secs" && kill "$cmd_pid") >/dev/null 2>&1 </dev/null &
  watcher=$!
  wait "$cmd_pid"
  status=$?
  kill "$watcher" >/dev/null 2>&1
  wait "$watcher" 2>/dev/null
  return $status
}

engine_ready() {
  with_timeout 20 docker info >/dev/null 2>&1
}

# The value of NAME in the .env file next to docker-compose.yml, if any.
env_value() {
  if [ -f "$APP_HOME/.env" ]; then
    sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$APP_HOME/.env" | tail -n 1 | tr -d '\r"'"'" | sed 's/[[:space:]]*$//'
  fi
}

app_port() {
  port="$(env_value APP_PORT)"
  printf '%s' "${port:-4000}"
}

app_url() {
  printf 'http://localhost:%s' "$(app_port)"
}

# Puts the docker-compose.yml of this starter into the app's folder.
prepare() {
  mkdir -p "$APP_HOME" 2>/dev/null || fail err_files
  if ! cmp -s "$COMPOSE_SOURCE" "$APP_HOME/$COMPOSE_FILE_NAME"; then
    cp "$COMPOSE_SOURCE" "$APP_HOME/$COMPOSE_FILE_NAME" || fail err_files
    log "Copied $COMPOSE_SOURCE to $APP_HOME"
  fi
  cd "$APP_HOME" || fail err_files
}

dc() {
  docker compose -f "$APP_HOME/$COMPOSE_FILE_NAME" --project-directory "$APP_HOME" "$@"
}

# The image of the app as docker-compose.yml names it (with APP_VERSION).
app_image() {
  dc config --images 2>/dev/null | grep potion_zeitgeist | head -n 1
}

# running, starting or stopped, from the state and health of the app container.
app_state() {
  id="$(dc ps -q app 2>/dev/null | head -n 1)"
  if [ -z "$id" ]; then
    echo stopped
    return
  fi
  state="$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$id" 2>/dev/null)"
  case "$state" in
    "running healthy") echo running ;;
    "running starting" | restarting*) echo starting ;;
    "running "*) echo starting ;;
    *) echo stopped ;;
  esac
}

# Starts the containers and waits until the app is healthy. On failure names
# the most likely cause.
compose_up() {
  if ! docker image inspect "$(app_image)" >/dev/null 2>&1; then
    logged dc pull || fail err_download_first
  fi
  out="$(mktemp "${TMPDIR:-/tmp}/potion-zeitgeist-up.XXXXXX")"
  log "\$ docker compose up -d --wait"
  if dc up -d --wait --wait-timeout 300 >"$out" 2>&1; then
    cat "$out" >>"$LOG_FILE"
    rm -f "$out"
    return 0
  fi
  cat "$out" >>"$LOG_FILE"
  log "--- last lines of the app's log"
  dc logs --no-color --tail 40 app >>"$LOG_FILE" 2>&1
  if grep -qiE 'port is already allocated|address already in use|ports are not available' "$out"; then
    rm -f "$out"
    fail err_port
  fi
  rm -f "$out"
  if dc logs --no-color --tail 40 app 2>/dev/null | grep -q 'VAULT_KEY does not match'; then
    fail err_key
  fi
  fail err_start
}

# True when no backup folder is younger than 7 days.
backup_due() {
  [ -z "$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime -7 2>/dev/null | head -n 1)" ]
}

# ---- Actions -------------------------------------------------------------

do_check() {
  if ! command -v docker >/dev/null 2>&1; then
    log "check: no docker command"
    exit 10
  fi
  if ! engine_ready; then
    log "check: Docker is not running"
    exit 11
  fi
  if ! docker compose version >/dev/null 2>&1; then
    fail err_no_compose 13
  fi
  exit 0
}

do_start_engine() {
  log "Starting the Docker engine"
  if [ -d /Applications/Docker.app ] || [ -d "$HOME/Applications/Docker.app" ]; then
    logged open -a Docker
  elif [ -d /Applications/OrbStack.app ] || [ -d "$HOME/Applications/OrbStack.app" ]; then
    logged open -a OrbStack
  elif command -v colima >/dev/null 2>&1; then
    logged colima start
  else
    fail err_no_engine_app 10
  fi
  # Up to 5 minutes: the first start of Docker Desktop asks the user to
  # accept its terms.
  waited=0
  while [ "$waited" -lt 300 ]; do
    if engine_ready; then
      log "Docker is ready after ${waited}s"
      exit 0
    fi
    sleep 3
    waited=$((waited + 3))
  done
  fail err_engine_timeout 12
}

do_status() {
  prepare
  app_state
}

do_start() {
  prepare
  first=no
  [ -f "$APP_HOME/.started" ] || first=yes
  compose_up
  log "Potion Zeitgeist runs on $(app_url)"
  if [ "$first" = yes ]; then
    date >"$APP_HOME/.started"
    # Back up the keys generated on the first start right away.
    if (do_backup >/dev/null 2>&1); then
      echo first
    else
      log "First backup failed (see above)"
      echo first-nobackup
    fi
  fi
}

# Writes into a folder that only gets its final name (the date) when
# everything is in it, so a failed backup never counts as the latest one.
do_backup() {
  prepare
  name="$(date '+%Y-%m-%d_%H-%M-%S')"
  folder="$BACKUP_ROOT/$name"
  partial="$BACKUP_ROOT/.incomplete-$name"
  log "Backup to $folder"
  if ! mkdir -p "$partial" 2>>"$LOG_FILE"; then
    fail err_backup_access
  fi
  # The database container may be stopped (after "stop").
  logged dc up -d --wait --wait-timeout 120 db || backup_failed err_backup
  logged dc exec -T db pg_dump -U postgres -Fc -f /tmp/backup.dump potion_zeitgeist_prod || backup_failed err_backup
  out="$(dc cp db:/tmp/backup.dump "$partial/backup.dump" 2>&1)"
  status=$?
  printf '%s\n' "$out" >>"$LOG_FILE"
  logged dc exec -T db rm -f /tmp/backup.dump
  if [ "$status" -ne 0 ]; then
    case "$out" in
      *"not permitted"*) backup_failed err_backup_access ;;
      *) backup_failed err_backup ;;
    esac
  fi
  # docker cp also reads from a stopped container.
  app_id="$(dc ps -a -q app 2>/dev/null | head -n 1)"
  [ -n "$app_id" ] || backup_failed err_backup
  logged docker cp "$app_id:/app/data/secrets.env" "$partial/secrets.env.backup" || backup_failed err_backup
  chmod 600 "$partial/secrets.env.backup" 2>/dev/null
  mv "$partial" "$folder" || backup_failed err_backup
  printf '%s\n' "$folder"
}

backup_failed() {
  rm -rf "$partial"
  fail "$1"
}

do_backup_if_due() {
  if backup_due; then
    do_backup
  fi
}

do_update() {
  prepare
  if [ -n "$(dc ps -a -q db 2>/dev/null)" ]; then
    do_backup >/dev/null
  fi
  old_image="$(docker image inspect -f '{{.Id}}' "$(app_image)" 2>/dev/null)"
  if [ "${PZ_SKIP_PULL:-0}" != 1 ]; then
    logged dc pull || fail err_download
  fi
  compose_up
  new_image="$(docker image inspect -f '{{.Id}}' "$(app_image)" 2>/dev/null)"
  # The previous version is no longer needed; free its disk space.
  if [ -n "$old_image" ] && [ "$old_image" != "$new_image" ]; then
    logged docker image rm "$old_image" || true
  fi
  log "Updated"
}

do_stop() {
  prepare
  logged dc stop || fail err_stop
}

# Runs ACTION in the background and prints a folder for job-check.
do_job_start() {
  job="$(mktemp -d "${TMPDIR:-/tmp}/potion-zeitgeist-job.XXXXXX")" || exit 1
  (
    /bin/bash "$SELF" "$1" >"$job/out" 2>"$job/err" </dev/null
    echo $? >"$job/exit.tmp"
    mv "$job/exit.tmp" "$job/exit"
  ) >/dev/null 2>&1 </dev/null &
  printf '%s\n' "$job"
}

# Prints "@running" while the job runs. When it has finished: prints its output
# and exits with its status, its messages on stderr.
do_job_check() {
  job="$1"
  # Only folders made by job-start.
  case "$job" in
    *..*) exit 2 ;;
    "${TMPDIR:-/tmp}"/potion-zeitgeist-job.*) ;;
    *) exit 2 ;;
  esac
  if [ ! -f "$job/exit" ]; then
    echo @running
    exit 0
  fi
  status="$(cat "$job/exit")"
  cat "$job/out"
  cat "$job/err" >&2
  rm -rf "$job"
  exit "$status"
}

action="${1:-}"
case "$action" in
  msg) msg "${2:-}" ;;
  url) app_url ;;
  log-path) printf '%s' "$LOG_FILE" ;;
  job-start) do_job_start "${2:?}" ;;
  job-check) do_job_check "${2:?}" ;;
  *)
    log "=== $action"
    case "$action" in
      check) do_check ;;
      start-engine) do_start_engine ;;
      status) do_status ;;
      start) do_start ;;
      update) do_update ;;
      backup) do_backup ;;
      backup-if-due) do_backup_if_due ;;
      stop) do_stop ;;
      *)
        echo "usage: $0 check|start-engine|status|start|update|backup|backup-if-due|stop|url|msg KEY" >&2
        exit 2
        ;;
    esac
    ;;
esac

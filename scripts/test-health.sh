#!/bin/bash
# Tests for scripts/healthcheck.sh (make health): a healthy server passes, and
# each planted fault is reported.
#
# Everything runs in temporary copies of the repository under tmp/, with their
# own .env, data folder, backups, and log, and stand-ins for docker, launchctl,
# and df. No server runs and Docker is not needed. Your .env, data folder,
# backups, schedule, and server are never read or touched.
#
# Must run on the stock macOS /bin/bash 3.2. Takes under a minute.
# Results are printed and saved under tmp/test-results/ (ignored by Git).
# Exit 0: everything passed. Exit 1: something failed.

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
RESULT_REL="tmp/test-results/health-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"
SENTINEL=health-test-sentinel-value

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT MAKEFLAGS BACKUP_SCHEDULE_NOTIFY BACKUP_SCHEDULE_ANY_STATE

if ! git -C "$ROOT" check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
T=$(mktemp -d "$ROOT/tmp/health-test.XXXXXX") || exit 1
trap 'rm -rf "${T:?}"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
BIN="$T/bin"                  # the stand-ins
BASE="$T/base"                # the copied files every case starts from
LABEL=local.minecraft-mac-server.health-test
CASE=0
WORK=""

PASSED=0
FAILED=0
OUT=""
RC=0
: >"$RESULT"
say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
pass() { PASSED=$((PASSED + 1)); say "PASS  $1"; }
fail() {
  FAILED=$((FAILED + 1))
  say "FAIL  $1"
  [ -z "${2:-}" ] || say "      $2"
}

say "Health check tests (scripts/healthcheck.sh), $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Commit: $(git -C "$ROOT" rev-parse --short HEAD) on $(git -C "$ROOT" rev-parse --abbrev-ref HEAD), $(git -C "$ROOT" status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"
say ""

# shellcheck source=lib/test-record.sh
. "$ROOT/scripts/lib/test-record.sh" || exit 1
mkdir -p "$BASE/config" "$BASE/scripts/lib" "$BIN" || exit 1
cp "$ROOT/Makefile" "$ROOT/compose.yaml" "$ROOT/compose.minecraft.yaml" "$ROOT/VERSION" "$BASE/" || exit 1
cp "$ROOT/config/versions.env" "$BASE/config/" || exit 1
cp "$ROOT"/scripts/{healthcheck,backup-schedule,backup,server,preflight}.sh "$BASE/scripts/" || exit 1
cp "$ROOT"/scripts/lib/*.sh "$BASE/scripts/lib/" || exit 1
MC=$(sed -n 's/^MINECRAFT_VERSION=//p' "$ROOT/config/versions.env")
PAPER=$(sed -n 's/^PAPER_BUILD=//p' "$ROOT/config/versions.env")
JAVA=$(sed -n 's/^JAVA_MAJOR=//p' "$ROOT/config/versions.env")

# --- Stand-ins ----------------------------------------------------------------

# Answers only the read-only commands the health check may use, from one file
# per question. Any other command is written down and fails a check at the end.
cat >"$BIN/docker" <<'STUB'
#!/bin/bash
F=$HEALTH_FAKE
has() { [ -f "$F/$1" ]; }
unexpected() { echo "docker $*" >>"$F/unexpected"; exit 1; }
case "$1" in
  info) ! has docker-down; exit ;;
  compose)
    # The scripts name the settings file: docker compose --env-file FILE ...
    [ "${2:-}" = --env-file ] && [ -f "${3:-}" ] || { echo "no settings file" >&2; exit 1; }
    shift 3
    set -- compose "$@"
    if has compose-invalid; then echo "required variable is missing" >&2; exit 1; fi
    case "$*" in
      "compose config") cat "$F/config" ;;
      "compose config --quiet") ;;
      "compose config --services") echo minecraft ;;
      *) unexpected "$@" ;;
    esac
    exit
    ;;
esac
if has docker-down; then exit 1; fi
case "$1" in
  ps) if ! has no-container; then echo cid; fi ;;
  inspect)
    case "$3" in
      *State.Status*) cat "$F/status" ;;
      *NetworkSettings.Ports*) cat "$F/ports" ;;
      *Mounts*) cat "$F/mount" ;;
      *) unexpected "$@" ;;
    esac
    ;;
  logs) cat "$F/log" ;;
  exec)
    case "$*" in
      "exec cid java -version") cat "$F/java" >&2 ;;
      "exec cid rcon-cli tps")
        if has rcon-down; then echo "connection refused" >&2; exit 1; fi
        cat "$F/tps"
        ;;
      *) unexpected "$@" ;;
    esac
    ;;
  *) unexpected "$@" ;;
esac
STUB
cat >"$BIN/launchctl" <<'STUB'
#!/bin/bash
[ "$1" = print ] || { echo "launchctl $*" >>"$HEALTH_FAKE/unexpected"; exit 1; }
[ ! -f "$HEALTH_FAKE/not-loaded" ]
STUB
cat >"$BIN/df" <<'STUB'
#!/bin/bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
case "$*" in
  *backups*) kb=$(cat "$HEALTH_FAKE/free-backup") ;;
  *) kb=$(cat "$HEALTH_FAKE/free") ;;
esac
echo "/dev/disk 900000000 1 $kb 50% /"
STUB
chmod +x "$BIN/docker" "$BIN/launchctl" "$BIN/df"

# backup_at HOURS LABEL: an archive that old (its content does not matter here).
backup_at() {
  local n when
  case "$1" in -*) when="+${1#-}H" ;; *) when="-${1}H" ;; esac
  n="mcms-$(date -v"$when" +%Y%m%d-%H%M%S)-$2.tar.gz"
  printf 'archive %s\n' "$n" >"$DEST/$n"
  (cd "$DEST" && shasum -a 256 "$n" >"$n.sha256")
}
log_line() { # log_line HOURS TEXT: a result line of the scheduled backup
  printf 'scheduled backup: %s %s\n' "$(date -v-"$1"H '+%Y-%m-%d %H:%M:%S')" "$2" >>"$LOG"
}
# status STATE HEALTH EXIT-CODE RESTARTS OUT-OF-MEMORY
status() { printf '%s|%s|%s|%s|2026-12-22T15:23:59.107Z|%s|/mc-test\n' "$@" >"$FAKE/status"; }
tps() {
  printf '\033[33mTPS from last 1m, 5m, 15m: \033[32m%s\033[0m, \033[32m%s\033[0m, \033[32m%s\n\033[0m\n' "$@" >"$FAKE/tps"
}
properties() { # properties ONLINE-MODE WHITE-LIST ENFORCE-WHITELIST
  printf '#Minecraft server properties\nenforce-whitelist=%s\nonline-mode=%s\nrcon.password=%s\nwhite-list=%s\n' \
    "$3" "$1" "$SENTINEL" "$2" >"$DATA/server.properties"
}
paper_log() { # paper_log MINECRAFT BUILD
  # The lines of a real start.
  cat >"$FAKE/log" <<LOGLINES
[15:24:07 INFO]: [bootstrap] Loading Paper $1-$2-main@abc (2026-12-01T09:41:35Z) for Minecraft $1
[15:24:11 INFO]: Starting minecraft server version $1
[15:24:11 INFO]: This server is running Paper version $1-$2-main@abc (2026-12-01T09:41:35Z) (Implementing API version $1)
LOGLINES
}
schedule_for() { # schedule_for CHECKOUT
  mkdir -p "$AGENTS"
  cat >"$AGENTS/$LABEL.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>ProgramArguments</key><array>
<string>/bin/bash</string><string>$1/scripts/backup-schedule.sh</string><string>run</string>
</array></dict></plist>
PLIST
}

# new_case: a new, healthy copy with a server, but no backup and no schedule.
# Each case gets its own folder, so no case needs to delete anything.
new_case() {
  CASE=$((CASE + 1))
  WORK="$T/case-$CASE/repo"
  # The settings folder of this case. Exported, so nothing here reads yours.
  export MC_CONFIG_DIR="$T/case-$CASE/settings"
  FAKE="$T/case-$CASE/fake"
  AGENTS="$T/case-$CASE/agents"
  DATA="$WORK/runtime/data"
  DEST="$WORK/runtime/backups"
  LOG="$WORK/runtime/logs/backup.log"
  mkdir -p "$T/case-$CASE" "$FAKE" "$MC_CONFIG_DIR" && cp -R "$BASE" "$WORK" || exit 1
  mkdir -p "$DATA/world" "$DEST" "${LOG%/*}" || exit 1
  printf 'level\n' >"$DATA/world/level.dat"
  printf 'MC_DATA_DIR=./runtime/data\nMC_BACKUP_DIR=./runtime/backups\nTAILSCALE_NAME=%s\n' "$SENTINEL" >"$MC_CONFIG_DIR/.env"
  test_record "$WORK" active || exit 1
  cat >"$FAKE/config" <<CONFIG
name: minecraft-mac-server
services:
  minecraft:
    environment:
      ANY: $SENTINEL
    ports:
      - mode: ingress
        host_ip: 127.0.0.1
    volumes:
      - type: bind
        source: $DATA
CONFIG
  status running healthy 0 0 false
  printf '25565/tcp 127.0.0.1:25565\n' >"$FAKE/ports"
  printf '%s\n' "$DATA" >"$FAKE/mount"
  printf 'openjdk version "%s.0.1" 2026-01-20\n' "$JAVA" >"$FAKE/java"
  paper_log "$MC" "$PAPER"
  tps 20.0 20.0 20.0
  properties true true true
  echo 130000000 >"$FAKE/free"
  echo 130000000 >"$FAKE/free-backup"
}
# good: new_case with the schedule and a 2-hour-old backup that it made.
good() {
  new_case
  schedule_for "$WORK"
  backup_at 2 scheduled
  log_line 2 'OK, ./runtime/backups/x.tar.gz (1 KB)'
}

tree_sum() {
  (cd "$T/case-$CASE" && find . -path ./fake -prune -o -print | sort &&
    find . -path ./fake -prune -o -type f -exec shasum {} + | sort) | shasum | cut -c1-40
}

UNEXPECTED=""
CHANGED=""
LEAKED=""
# expect NAME RESULT PATTERN: runs the health check. RESULT is OK (no FAIL, no
# WARN), WARN (one WARN, exit 0), WARNS (one or more), FAIL (one FAIL, exit not
# 0), or FAILS (one or more).
expect() {
  local f w ok=0 before
  before=$(tree_sum)
  OUT=$(PATH="$BIN:$PATH" HEALTH_FAKE="$FAKE" BACKUP_SCHEDULE_LABEL=$LABEL \
    BACKUP_SCHEDULE_AGENTS_DIR="$AGENTS" make --no-print-directory -s -C "$WORK" health 2>&1)
  RC=$?
  [ "$(tree_sum)" = "$before" ] || CHANGED="$CHANGED [$1]"
  [ ! -f "$FAKE/unexpected" ] || UNEXPECTED="$UNEXPECTED [$1] $(tr '\n' ';' <"$FAKE/unexpected")"
  case "$OUT" in *"$SENTINEL"*) LEAKED="$LEAKED [$1]" ;; esac
  f=$(printf '%s\n' "$OUT" | grep -c '^  FAIL  ')
  w=$(printf '%s\n' "$OUT" | grep -c '^  WARN  ')
  case "$2" in
    OK) [ "$RC" -eq 0 ] && [ "$f" -eq 0 ] && [ "$w" -eq 0 ] && ok=1 ;;
    WARN) [ "$RC" -eq 0 ] && [ "$f" -eq 0 ] && [ "$w" -eq 1 ] && ok=1 ;;
    WARNS) [ "$RC" -eq 0 ] && [ "$f" -eq 0 ] && [ "$w" -ge 1 ] && ok=1 ;;
    FAIL) [ "$RC" -ne 0 ] && [ "$f" -eq 1 ] && ok=1 ;;
    FAILS) [ "$RC" -ne 0 ] && [ "$f" -ge 1 ] && ok=1 ;;
  esac
  if [ "$ok" -eq 1 ] && printf '%s\n' "$OUT" | grep -Eq -- "$3"; then
    pass "$1"
  else
    fail "$1" "wanted $2 and /$3/; exit $RC, $f FAIL, $w WARN: $(printf '%s\n' "$OUT" | grep -E '^  (FAIL|WARN)|rror' | head -4 | tr '\n' ' ')"
  fi
}

# --- Healthy --------------------------------------------------------------------

say "A healthy server"
good
expect "Everything passes, exit 0" OK '^health: OK$'
for line in 'Server running and healthy \(since 20' 'No unexpected restart' "Running Java $JAVA" "Running Minecraft $MC" \
  "Running Paper build $PAPER" 'Open only to this Mac' 'Online mode and the allowlist are on' 'Tick rate 20.0' \
  'Free disk space' 'Scheduled backup installed' 'Newest backup is 2 h' 'Free space in the backup folder' \
  'Last scheduled backup worked'; do
  if printf '%s\n' "$OUT" | grep -Eq "^  PASS  $line"; then pass "  one line: $line"; else fail "  one line: $line"; fi
done
new_case
backup_at 2 manual
expect "No schedule and no log: still OK, and it says so" OK 'No scheduled backup is installed'

say ""
say "The server"
good
touch "$FAKE/docker-down"
expect "Docker not running" FAIL 'Docker is not running'
if printf '%s\n' "$OUT" | grep -q 'PASS  Newest backup'; then pass "  backups are still checked"; else fail "  backups are still checked"; fi
good
touch "$FAKE/no-container"
expect "No server container" FAIL 'There is no server container'
good
status exited unhealthy 137 0 true
expect "Server stopped, out of memory" FAIL 'state: exited, exit code 137'
good
status running unhealthy 0 0 false
expect "Server unhealthy" FAIL 'health: unhealthy'
good
status running starting 0 0 false
expect "Server still starting" FAIL 'still starting'
good
status running healthy 0 3 false
expect "Docker restarted it after a crash" WARN 'restarted the server 3 time'
good
paper_log "$MC" 1
expect "Another Paper build" FAIL 'Running Paper build 1, but the pin'
good
paper_log 1.2 "$PAPER"
expect "Another Minecraft version" FAIL 'Running Minecraft 1.2, but the pin'
good
printf 'openjdk version "21.0.1" 2026-01-20\n' >"$FAKE/java"
expect "Another Java" FAIL 'Running Java 21.0.1, but the pin'
good
: >"$FAKE/log"
expect "Versions no longer in the log: a warning, not a failure" WARNS 'Running Paper build could not be read'
good
printf '25565/tcp 0.0.0.0:25565\n' >"$FAKE/ports"
expect "Game port on every interface" FAIL 'Docker publishes: 25565/tcp 0.0.0.0:25565'
good
printf '25565/tcp 192.0.2.10:25565\n' >"$FAKE/ports"
expect "Game port on a network address" FAIL 'FAIL  Open only to this Mac'
good
printf '25565/tcp 127.0.0.1:25565\n25575/tcp 127.0.0.1:25575\n' >"$FAKE/ports"
expect "RCON published" FAIL 'Docker publishes: .*25575'
good
properties false true true
expect "Online mode off" FAIL 'has: online-mode=false'
good
properties true false true
expect "Allowlist off" FAIL 'has: white-list=false'
good
properties true true false
expect "Allowlist not enforced" FAIL 'has: enforce-whitelist=false'
good
mv "$DATA/server.properties" "$DATA/server.properties.gone"
expect "server.properties missing" FAIL 'could not be read'
good
mkdir "$WORK/runtime/other"
cp "$DATA/server.properties" "$WORK/runtime/other/"
printf '%s\n' "$WORK/runtime/other" >"$FAKE/mount"
expect "The server runs on another data folder" WARN 'different data folder'

say ""
say "Tick rate"
good
tps '*20.0' '*20.0' '*20.0'
expect "Slightly above 20 (Paper adds a star)" OK 'Tick rate 20.0'
good
tps 20.0 18.0 20.0
expect "18.0 passes" OK 'Tick rate 18.0'
good
tps 20.0 17.9 20.0
expect "17.9 warns" WARN 'Tick rate 17.9'
good
tps 20.0 15.0 20.0
expect "15.0 warns" WARN 'Tick rate 15.0'
good
tps 20.0 9.5 20.0
expect "9.5 fails" FAIL 'Tick rate 9.5'
good
touch "$FAKE/rcon-down"
expect "No answer through RCON" FAIL 'did not answer through RCON'
good
echo "Unknown command" >"$FAKE/tps"
expect "An answer that cannot be read" WARN 'could not be read from the server'

say ""
say "Disk and backups"
good
echo 10000000 >"$FAKE/free"
expect "10 GB free" FAIL 'Free disk space: 10 GB'
good
echo 0 >"$FAKE/free-backup"
expect "Backup folder full" FAIL 'FAIL  Free space in the backup folder'
good
mv "$DEST" "$DEST-gone"
expect "Backup folder missing" FAIL 'FAIL  Newest backup'
new_case
expect "No backup yet" WARN 'no backup yet'
good
for f in "$DEST"/*.tar.gz; do printf 'x' >>"$f"; done
expect "Newest backup damaged" FAIL 'may be damaged'
good
for f in "$DEST"/*.sha256; do mv "$f" "$f.gone"; done
expect "Newest backup without a checksum file" FAIL 'has no checksum file'
new_case
schedule_for "$WORK"
backup_at 8 scheduled
expect "Newest backup 8 hours old, with the schedule" WARN 'Newest backup is 8 h'
new_case
backup_at 8 manual
expect "Newest backup 8 hours old, without the schedule" OK 'Newest backup is 8 h'
good
backup_at -5 manual
expect "A backup dated in the future" WARN 'dated in the future'
good
schedule_for "$T/elsewhere"
expect "The schedule belongs to another checkout" WARN 'belongs to another checkout'
good
touch "$FAKE/not-loaded"
expect "The schedule is not loaded" WARN 'has not loaded it'
good
log_line 1 'FAILED: The backup folder is full. See runtime/logs/backup.log.'
expect "The last scheduled backup failed" FAIL 'The backup folder is full'
log_line 0 'skipped: the server is not running (exited)'
expect "A later skip does not hide the failure" FAIL 'last scheduled backup failed'
backup_at 0 manual
expect "A good backup after the failure: a warning" WARN 'a newer backup is intact'
good
mv "$LOG" "$LOG.1"
expect "The log was just rotated" OK 'Last scheduled backup worked'

say ""
say "Configuration"
good
mv "$MC_CONFIG_DIR/.env" "$MC_CONFIG_DIR/.env.gone"
expect "No .env" FAILS 'The configuration does not resolve'
good
touch "$FAKE/compose-invalid"
expect "Compose configuration not valid" FAIL 'The configuration does not resolve'
good
touch "$WORK/compose.override.yaml"
expect "A Compose override file" FAIL 'configuration is overridden'
(cd "$WORK" && ./scripts/healthcheck.sh nonsense >/dev/null 2>&1)
if [ $? -eq 2 ]; then pass "An unknown argument is a usage error"; else fail "An unknown argument is a usage error"; fi

say ""
say "Every run above"
if [ -z "$CHANGED" ]; then pass "No file was changed"; else fail "No file was changed" "In:$CHANGED"; fi
if [ -z "$UNEXPECTED" ]; then
  pass "Only read-only docker and launchctl commands were used"
else
  fail "Only read-only docker and launchctl commands were used" "$UNEXPECTED"
fi
if [ -z "$LEAKED" ]; then pass "No setting or password was printed"; else fail "No setting or password was printed" "In:$LEAKED"; fi

say ""
say "Summary: $PASSED passed, $FAILED failed, 0 skipped"
say "Results saved to $RESULT_REL"
if [ "$FAILED" -gt 0 ]; then
  say "Result: FAIL"
  exit 1
fi
say "Result: PASS"

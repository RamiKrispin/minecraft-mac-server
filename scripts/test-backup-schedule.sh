#!/bin/bash
# Tests for the scheduled backup (scripts/backup-schedule.sh, make backup-schedule,
# make backup-unschedule, make backup-schedule-status).
#
# Usage:
#   scripts/test-backup-schedule.sh              everything
#   scripts/test-backup-schedule.sh --no-launchd without the real launchd part
#
# Everything runs in a temporary copy of the repository under tmp/, with its
# own Compose project name, a throwaway .env, and its own data and backup
# folders. No server is booted.
#
# Parts:
#   1. install, reinstall, status, and uninstall against a stand-in launchctl
#      and a temporary LaunchAgents folder;
#   2. the scheduled run itself: skipped while the server is not running, a
#      real backup with the label "scheduled", and a failure that logs a line
#      and calls the notification (a stand-in that records it, so nothing pops
#      up on your screen);
#   3. the real launchd: a test LaunchAgent with its own label, loaded from the
#      temporary folder (never ~/Library/LaunchAgents), started once with
#      "launchctl kickstart", which must write a verified backup to the
#      temporary backup folder; then a failing run, then it is removed.
#
# Your ~/Library/LaunchAgents, your installed schedule (if any), your data
# folder, your backup folder, and your server are never touched.
#
# Needs Docker Desktop running (the Compose configuration is resolved).
# Must run on the stock macOS /bin/bash 3.2.
# Results are printed and saved under tmp/test-results/ (ignored by Git).
# Exit 0: nothing failed. Exit 1: something failed.

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
LAUNCHD=1
case "$#:${1:-}" in
  0:) ;;
  1:--no-launchd) LAUNCHD=0 ;;
  *) echo "Usage: scripts/test-backup-schedule.sh [--no-launchd]" >&2; exit 2 ;;
esac
TEST_PROJECT="mcms-sch-$$"
TEST_LABEL="local.minecraft-mac-server.backup-test-$$"
# shellcheck source=lib/test-record.sh
. "$ROOT/scripts/lib/test-record.sh" || exit 1
REAL_LABEL=local.minecraft-mac-server.backup
DOMAIN="gui/$(id -u)"
RESULT_REL="tmp/test-results/backup-schedule-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT LABEL BACKUP DRY_RUN \
  BACKUP_SCHEDULE_LABEL BACKUP_SCHEDULE_AGENTS_DIR BACKUP_SCHEDULE_LAUNCHCTL \
  BACKUP_SCHEDULE_NOTIFY BACKUP_SCHEDULE_ANY_STATE

if ! git -C "$ROOT" check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
T=$(mktemp -d "$ROOT/tmp/schedule-test.XXXXXX") || exit 1
WORK="$T/repo"
# The settings folder of the copies. Exported, so nothing here reads yours.
SETTINGS="$T/settings"
export MC_CONFIG_DIR="$SETTINGS"
mkdir -p "$SETTINGS" || exit 1
DATA="$WORK/runtime/data"
DEST="$WORK/runtime/backups"
LOG="$WORK/runtime/logs/backup.log"
AGENTS="$T/agents"
SHIMS="$T/shims"
NOTES="$T/notifications.txt"

PASSED=0
FAILED=0
SKIPPED=0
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
skip() {
  SKIPPED=$((SKIPPED + 1))
  say "SKIP  $1"
  [ -z "${2:-}" ] || say "      $2"
}
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }

REAL_PLIST="$HOME/Library/LaunchAgents/$REAL_LABEL.plist"
real_state() {
  printf '%s|%s' "$(shasum "$REAL_PLIST" 2>/dev/null | cut -c1-40)" \
    "$(launchctl print "$DOMAIN/$REAL_LABEL" >/dev/null 2>&1 && echo loaded || echo none)"
}

cleanup() {
  launchctl bootout "$DOMAIN/$TEST_LABEL" >/dev/null 2>&1
  (cd "$WORK" 2>/dev/null && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
  chmod -R u+w "${T:?}" 2>/dev/null
  rm -rf "${T:?}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# mk ARGS...: make in the copy, with the test settings. Sets OUT and RC.
mk() {
  OUT=$(cd "$WORK" && env BACKUP_SCHEDULE_LABEL="$TEST_LABEL" BACKUP_SCHEDULE_AGENTS_DIR="$AGENTS" \
    BACKUP_SCHEDULE_LAUNCHCTL="$SHIMS/launchctl" BACKUP_SCHEDULE_NOTIFY="$SHIMS/notify" make "$@" 2>&1)
  RC=$?
}
# runjob [ENV=VALUE...]: the scheduled run, as launchd starts it. Sets RC.
runjob() {
  (cd "$WORK" && env -i HOME="$HOME" PATH="$JOB_PATH" MC_CONFIG_DIR="$SETTINGS" BACKUP_SCHEDULE_LABEL="$TEST_LABEL" \
    BACKUP_SCHEDULE_NOTIFY="$SHIMS/notify" "$@" /bin/bash ./scripts/backup-schedule.sh run) >/dev/null 2>&1
  RC=$?
}
expect() { # expect NAME WANT_RC PATTERN
  if [ "$RC" -ne "$2" ]; then
    fail "$1" "exit code $RC, expected $2. Output: $(printf '%s' "$OUT" | grep -E 'FAIL|error' | head -2 | tr '\n' ' ')"
  elif ! printf '%s\n' "$OUT" | grep -Eq -- "$3"; then
    fail "$1" "output lacks /$3/. Output: $(printf '%s' "$OUT" | tail -3 | tr '\n' ' ')"
  else
    pass "$1"
  fi
}
set_env() {
  local tmp="$SETTINGS/.env.tmp"
  grep -v "^$1=" "$SETTINGS/.env" >"$tmp"
  printf '%s=%s\n' "$1" "$2" >>"$tmp"
  mv "$tmp" "$SETTINGS/.env"
  chmod 600 "$SETTINGS/.env"
}
results() { if [ -f "$LOG" ]; then grep -c '^scheduled backup: ' "$LOG"; else echo 0; fi; }
last_result() { grep '^scheduled backup: ' "$LOG" 2>/dev/null | tail -1; }
count_backups() { find "$DEST" -maxdepth 1 -type f -name 'mcms-*-scheduled.tar.gz' 2>/dev/null | wc -l | tr -d ' '; }
newest() { find "$DEST" -maxdepth 1 -type f -name 'mcms-*-scheduled.tar.gz' -print 2>/dev/null | sort | tail -1; }

make_data() {
  rm -rf "${DATA:?}"
  mkdir -p "$DATA/world/region" "$DATA/plugins" "$DATA/logs" "$DATA/config"
  printf 'test level data\n' >"$DATA/world/level.dat"
  head -c 100000 /dev/urandom >"$DATA/world/region/r.0.0.mca"
  printf 'level-name=world\nrcon.password=schedule-test-sentinel\n' >"$DATA/server.properties"
  printf 'password=schedule-test-sentinel\n' >"$DATA/.rcon-cli.env"
  for f in whitelist ops banned-players banned-ips usercache; do printf '[]\n' >"$DATA/$f.json"; done
  printf 'latest\n' >"$DATA/logs/latest.log"
}

say "Scheduled backup checks (scripts/backup-schedule.sh), $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Commit: $(git -C "$ROOT" rev-parse --short HEAD) on $(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
say "Uncommitted changes included: $(git -C "$ROOT" status --porcelain -- scripts Makefile | wc -l | tr -d ' ') file(s)"
say "Test project: $TEST_PROJECT, test label: $TEST_LABEL"
say ""

if [ ! -r "$ROOT/scripts/backup-schedule.sh" ] || [ ! -r "$ROOT/scripts/backup.sh" ]; then
  fail "scripts/backup-schedule.sh and scripts/backup.sh are in this checkout"
  say "Result: FAIL"
  exit 1
fi
if ! docker info >/dev/null 2>&1; then
  skip "All checks" "Docker is not running. Start Docker Desktop and run again."
  say "Result: INCOMPLETE"
  exit 1
fi
REAL_BEFORE=$(real_state)

# --- The copy -----------------------------------------------------------------

mkdir -p "$WORK/config" "$WORK/scripts/lib" "$WORK/runtime" "$AGENTS" "$SHIMS" || exit 1
cp "$ROOT/Makefile" "$ROOT/.env.example" "$ROOT/.gitignore" "$ROOT/VERSION" "$ROOT/compose.minecraft.yaml" "$WORK/" || exit 1
cp "$ROOT/config/versions.env" "$WORK/config/" || exit 1
cp "$ROOT/scripts/server.sh" "$ROOT/scripts/backup.sh" "$ROOT/scripts/backup-schedule.sh" "$ROOT/scripts/preflight.sh" "$WORK/scripts/" || exit 1
cp "$ROOT/scripts/lib/"*.sh "$WORK/scripts/lib/" || exit 1
sed "s/^name: .*/name: $TEST_PROJECT/" "$ROOT/compose.yaml" >"$WORK/compose.yaml"
chmod +x "$WORK/scripts/"*.sh
cp "$ROOT/.env.example" "$SETTINGS/.env"
chmod 600 "$SETTINGS/.env"
set_env MC_DATA_DIR ./runtime/data
set_env MC_BACKUP_DIR ./runtime/backups
set_env MC_HEAP_SIZE 2G
printf '| Mac role | development |\n' >"$SETTINGS/site-profile.md"
# The copy is a Git repository of its own, so the manifest's commit line works.
(cd "$WORK" && git init -q && git add -A >/dev/null 2>&1 && git -c user.name=t -c user.email=t@t commit -qm t) >/dev/null 2>&1
make_data
test_record "$WORK" active || exit 1
mkdir -p "$DEST"

# The stand-in launchctl keeps its state in files and records every call.
cat >"$SHIMS/launchctl" <<EOS
#!/bin/bash
S="$T/launchctl-state"
printf '%s\n' "\$*" >>"$T/launchctl-calls.txt"
case "\$1" in
  bootstrap) [ ! -e "\$S" ] || exit 37; plutil -lint "\$3" >/dev/null || exit 5; cp "\$3" "\$S" ;;
  bootout) [ -e "\$S" ] || exit 3; rm -f "\$S" ;;
  print)
    [ -e "\$S" ] || exit 113
    printf '%s = {\n\targuments = {\n' "\$2"
    i=0
    while a=\$(plutil -extract ProgramArguments.\$i raw -o - "\$S" 2>/dev/null); do printf '\t\t%s\n' "\$a"; i=\$((i + 1)); done
    printf '\t}\n\trun interval = %s seconds\n\truns = 0\n}\n' "\$(plutil -extract StartInterval raw -o - "\$S")"
    ;;
  *) exit 64 ;;
esac
EOS
cat >"$SHIMS/notify" <<EOS
#!/bin/bash
printf '%s | %s\n' "\$1" "\$2" >>"$NOTES"
EOS
chmod +x "$SHIMS/launchctl" "$SHIMS/notify"
DOCKER_DIR=$(dirname "$(command -v docker)")
JOB_PATH="$DOCKER_DIR:/usr/bin:/bin:/usr/sbin:/sbin"
calls() { cat "$T/launchctl-calls.txt" 2>/dev/null; }

# --- 1. Install and remove (stand-in launchctl) ---------------------------------

say "1. Install and remove (stand-in launchctl)"
: >"$T/launchctl-calls.txt"
mk backup-schedule DRY_RUN=1
expect "make backup-schedule DRY_RUN=1 shows the LaunchAgent" 0 'Dry run: nothing was installed'
[ ! -e "$AGENTS/$TEST_LABEL.plist" ] && ! calls | grep -q bootstrap
check $? "The dry run writes no file and loads nothing"
printf '%s\n' "$OUT" | sed -n '/^    <?xml/,/^    <\/plist>/p' | sed 's/^    //' >"$T/shown.plist"
plutil -lint "$T/shown.plist" >/dev/null 2>&1
check $? "The LaunchAgent it shows is a valid property list"
P="$T/shown.plist"
[ "$(plutil -extract StartInterval raw -o - "$P" 2>/dev/null)" = 21600 ] &&
  [ "$(plutil -extract RunAtLoad raw -o - "$P" 2>/dev/null)" = false ]
check $? "It runs every 6 hours (21600 s), not at sign-in"
[ "$(plutil -extract ProgramArguments.1 raw -o - "$P" 2>/dev/null)" = "$WORK/scripts/backup-schedule.sh" ] &&
  [ "$(plutil -extract ProgramArguments.2 raw -o - "$P" 2>/dev/null)" = run ] &&
  [ "$(plutil -extract WorkingDirectory raw -o - "$P" 2>/dev/null)" = "$WORK" ]
check $? "It runs this checkout's scripts/backup-schedule.sh run, in this checkout"
[ "$(plutil -extract StandardOutPath raw -o - "$P" 2>/dev/null)" = "$WORK/runtime/logs/backup.log" ]
check $? "Its output goes to runtime/logs/backup.log"
case ":$(plutil -extract EnvironmentVariables.PATH raw -o - "$P" 2>/dev/null):" in
  *":$DOCKER_DIR:"*) pass "Its PATH has the folder of the docker command" ;;
  *) fail "Its PATH has the folder of the docker command" ;;
esac
! plutil -extract EnvironmentVariables.BACKUP_SCHEDULE_ANY_STATE raw -o - "$P" >/dev/null 2>&1 &&
  ! grep -Eq 'RCON|PASSWORD|MINECRAFT_EULA|MC_DATA_DIR|MC_BACKUP_DIR' "$P"
check $? "It holds no .env setting, password, or test-only setting"

set_env MC_BACKUP_DIR ./runtime/no-such-folder
mk backup-schedule
expect "make backup-schedule refuses when the backup folder is missing" 2 'Nothing was installed'
[ ! -e "$AGENTS/$TEST_LABEL.plist" ] && ! calls | grep -q bootstrap
check $? "... and installs nothing"
set_env MC_BACKUP_DIR ./runtime/backups

mk backup-schedule
expect "make backup-schedule installs it" 0 'launchd runs it every 6 hours from this checkout'
[ -f "$AGENTS/$TEST_LABEL.plist" ] && [ "$(stat -f '%Lp' "$AGENTS/$TEST_LABEL.plist")" = 644 ] &&
  cmp -s "$AGENTS/$TEST_LABEL.plist" "$T/shown.plist"
check $? "The installed file is the one the dry run showed (mode 644)"
calls | grep -qx "bootstrap $DOMAIN $AGENTS/$TEST_LABEL.plist" && calls | grep -qx "print $DOMAIN/$TEST_LABEL"
check $? "It loads it in the user's own launchd domain ($DOMAIN) and reads it back"
mk backup-schedule
expect "Installing again replaces it" 0 'already installed here; it is replaced'
calls | grep -qx "bootout $DOMAIN/$TEST_LABEL"
check $? "... after stopping the old one"
mk backup-schedule-status
expect "make backup-schedule-status shows it installed and loaded" 0 'Loaded in launchd'
mk backup-unschedule DRY_RUN=1
expect "make backup-unschedule DRY_RUN=1 shows what it would remove" 0 'Dry run: nothing was removed'
[ -f "$AGENTS/$TEST_LABEL.plist" ]
check $? "... and removes nothing"
printf 'keep\n' >"$DEST/mcms-20260101-000000-manual.tar.gz"
mk backup-unschedule
expect "make backup-unschedule removes it" 0 'Removed. No backup was deleted.'
[ ! -e "$AGENTS/$TEST_LABEL.plist" ] && [ ! -e "$T/launchctl-state" ] && [ -f "$DEST/mcms-20260101-000000-manual.tar.gz" ]
check $? "... the file and the job are gone, the backups stay"
rm -f "$DEST/mcms-20260101-000000-manual.tar.gz"
mk backup-unschedule
expect "make backup-unschedule with nothing installed does nothing" 0 'nothing to do'

# --- 2. The scheduled run ---------------------------------------------------------

say ""
say "2. The scheduled run"
: >"$NOTES"
runjob
[ "$RC" -eq 0 ] && last_result | grep -q 'skipped: the server has no container' && [ "$(count_backups)" = 0 ] && [ ! -s "$NOTES" ]
check $? "With no server running it logs 'skipped', backs up nothing, and shows no notification" "$(last_result)"

# Each server state, with the Docker functions replaced.
states=$(cd "$WORK" && /bin/bash -c '
  . ./scripts/backup-schedule.sh
  resolve_config() { return 0; }
  check_overrides() { return 0; }
  docker_running() { return "$D"; }
  find_container() { SRV_CID=$C; }
  container_status() { ST_STATUS=$S; ST_HEALTH=$H; }
  t() { D=$1 C=$2 S=$3 H=$4; should_back_up >/dev/null 2>&1; printf "%s " $?; }
  t 1 "" x x; t 0 "" x x; t 0 c exited none; t 0 c running starting; t 0 c running healthy; t 0 c running none
' 2>/dev/null)
[ "$states" = "3 3 3 3 0 0 " ]
check $? "Skips when Docker is down, no container, stopped, or starting; backs up when running" "got: $states (want 3 3 3 3 0 0)"

runjob BACKUP_SCHEDULE_ANY_STATE=1
A=$(newest)
[ "$RC" -eq 0 ] && last_result | grep -q 'OK, ./runtime/backups/mcms-[0-9-]*-scheduled.tar.gz' && [ -n "$A" ] && [ ! -s "$NOTES" ]
check $? "A run writes a backup with the label 'scheduled' and logs OK" "$(last_result)"
if [ -n "$A" ]; then
  (cd "$WORK" && ./scripts/backup.sh verify "${A##*/}") >/dev/null 2>&1
  check $? "That backup passes make backup-verify"
else
  fail "That backup passes make backup-verify" "no backup was written"
fi
! grep -qF schedule-test-sentinel "$LOG"
check $? "The log shows no password"

chmod 500 "$DEST"
runjob BACKUP_SCHEDULE_ANY_STATE=1
chmod 700 "$DEST"
[ "$RC" -ne 0 ] && last_result | grep -q 'FAILED: ' && grep -q '^Minecraft backup failed | .*runtime/logs/backup.log' "$NOTES"
check $? "A failed run (read-only backup folder) exits nonzero, logs FAILED, and notifies" "$(last_result) / $(tail -1 "$NOTES" 2>/dev/null)"
[ "$(count_backups)" = 1 ] && [ -z "$(find "$DEST" -name '*.partial' -print)" ]
check $? "... and leaves no new or partial archive"

# The log rolls over instead of growing without end.
head -c 5300000 /dev/zero | tr '\0' 'x' >"$LOG"
runjob
[ -f "$LOG.1" ] && [ "$(stat -f %z "$LOG")" -lt 100000 ]
check $? "A log over 5 MB moves to backup.log.1"

# --- 3. Real launchd --------------------------------------------------------------

say ""
say "3. Real launchd (test label, temporary folder)"
if [ "$LAUNCHD" -eq 0 ]; then
  skip "Real launchd checks" "--no-launchd"
else
  : >"$NOTES"
  rm -f "$LOG" "$LOG.1"
  OUT=$(cd "$WORK" && env BACKUP_SCHEDULE_LABEL="$TEST_LABEL" BACKUP_SCHEDULE_AGENTS_DIR="$AGENTS" \
    BACKUP_SCHEDULE_NOTIFY="$SHIMS/notify" BACKUP_SCHEDULE_ANY_STATE=1 make backup-schedule 2>&1)
  RC=$?
  expect "launchd loads the test LaunchAgent and reports a 6-hour interval" 0 'launchd runs it every 6 hours'
  before=$(count_backups)
  # kickstart_and_wait: starts the job once and waits for its result line.
  kickstart_and_wait() {
    local n=0 lines
    lines=$(results)
    launchctl kickstart "$DOMAIN/$TEST_LABEL" >/dev/null 2>&1 || return 1
    while [ $n -lt 120 ]; do
      [ "$(results)" -gt "$lines" ] && return 0
      sleep 1
      n=$((n + 1))
    done
    return 1
  }
  kickstart_and_wait
  check $? "launchctl kickstart runs the job (a result line appears within 2 minutes)"
  A=$(newest)
  last_result | grep -q 'OK, ' && [ "$(count_backups)" -gt "$before" ] &&
    (cd "$WORK" && ./scripts/backup.sh verify "${A##*/}") >/dev/null 2>&1
  check $? "Run by launchd, it writes a verified backup to the temporary folder" "$(last_result)"
  code=$(launchctl print "$DOMAIN/$TEST_LABEL" 2>/dev/null | sed -n 's/^[[:space:]]*last exit code = //p' | head -1)
  [ "$code" = 0 ]
  check $? "launchd records exit code 0" "last exit code: ${code:-none}"

  chmod 500 "$DEST"
  kickstart_and_wait
  chmod 700 "$DEST"
  last_result | grep -q 'FAILED: ' && grep -q '^Minecraft backup failed' "$NOTES"
  check $? "Run by launchd, a failure logs FAILED and calls the notification" "$(last_result)"

  OUT=$(cd "$WORK" && env BACKUP_SCHEDULE_LABEL="$TEST_LABEL" BACKUP_SCHEDULE_AGENTS_DIR="$AGENTS" make backup-unschedule 2>&1)
  RC=$?
  expect "make backup-unschedule removes the test LaunchAgent" 0 'Removed'
  ! launchctl print "$DOMAIN/$TEST_LABEL" >/dev/null 2>&1 && [ ! -e "$AGENTS/$TEST_LABEL.plist" ]
  check $? "launchd no longer lists it"
fi

# --- Your own setup ---------------------------------------------------------------

say ""
[ "$(real_state)" = "$REAL_BEFORE" ]
check $? "Your own schedule (~/Library/LaunchAgents/$REAL_LABEL.plist and launchd) is unchanged"

say ""
say "Summary: $PASSED passed, $FAILED failed, $SKIPPED skipped"
if [ "$FAILED" -gt 0 ]; then
  say "Result: FAIL"
  rc=1
elif [ "$SKIPPED" -gt 0 ]; then
  say "Result: INCOMPLETE (nothing failed, but something was skipped)"
  rc=0
else
  say "Result: PASS"
  rc=0
fi
say "Saved: $RESULT_REL"
exit "$rc"

#!/bin/bash
# v0.0.3 step 5.2: run your real server on the v0.0.3 code and turn on the real
# 6-hour backup schedule, so that one real scheduled backup can happen before
# the release.
#
# Usage (from any worktree of this repository):
#   scripts/release/v0.0.3-turn-on-schedule.sh          asks before it starts
#   scripts/release/v0.0.3-turn-on-schedule.sh --yes    no prompt
#
# What it does, in the main checkout (where your .env, world, and backups are):
#   1. Checks: no uncommitted changes to tracked files, the branch dev/v0.0.3
#      exists, Docker is running.
#   2. make stop, if your server is running.
#   3. git switch --detach dev/v0.0.3. Your .env, world, and backups are ignored
#      by Git and stay as they are.
#   4. make up on the v0.0.3 code (preflight now checks MC_BACKUP_DIR).
#   5. make backup: a first real backup, which also proves the backup folder.
#   6. make backup-schedule DRY_RUN=1, make backup-schedule, and
#      make backup-schedule-status.
# If step 3 or 4 fails, it switches back to where the main checkout was and
# runs make up there, so your server is running again on the old code.
#
# Afterwards: keep the server running and the Mac awake for 6 hours. A run
# missed while the Mac sleeps happens once at wake. Then
# scripts/test-v0.0.3.sh shows "5.2: a real scheduled backup" as PASS.
# To undo: make backup-unschedule, then git switch main, in the main checkout.
# After v0.0.3 is merged: git switch main && git pull. The schedule keeps working,
# because it runs the main checkout's scripts/backup-schedule.sh.
#
# No setting is printed. Results: printed and saved under
# tmp/test-results/turn-on-schedule-<time>.txt in the main checkout.
# Exit code: 0 PASS, 1 FAIL, 2 usage error or not confirmed.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

YES=0
case "${1:-}" in
  --yes) YES=1 ;;
  "") ;;
  -h | --help) sed -n '6,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "error: unknown option $1" >&2; exit 2 ;;
esac

HERE=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 2
MAIN=$(git -C "$HERE" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && MAIN=${MAIN%/.git}
if [ -z "$MAIN" ] || [ ! -f "$MAIN/Makefile" ]; then
  echo "error: the main checkout could not be found" >&2
  exit 2
fi
unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY TAILSCALE_NAME \
  RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION PAPER_BUILD JAVA_MAJOR \
  COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES COMPOSE_PROFILES DRY_RUN LABEL BACKUP MAKEFLAGS MFLAGS

STAMP=$(date '+%Y%m%d-%H%M%S')
mkdir -p "$MAIN/tmp/test-results" || exit 1
RESULT="$MAIN/tmp/test-results/turn-on-schedule-$STAMP.txt"
LOG="$MAIN/tmp/test-results/turn-on-schedule-$STAMP-make.log"
: >"$RESULT"
N_PASS=0 N_FAIL=0
say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
pass() { N_PASS=$((N_PASS + 1)); say "  PASS  $1"; }
fail() { N_FAIL=$((N_FAIL + 1)); say "  FAIL  $1"; [ -z "${2:-}" ] || say "        $2"; }
finish() {
  say ""
  say "=== Summary"
  say "Steps: $N_PASS passed, $N_FAIL failed"
  if [ "$N_FAIL" -gt 0 ]; then say "Result: FAIL"; rc=1; else say "Result: PASS"; rc=0; fi
  say "Saved: tmp/test-results/turn-on-schedule-$STAMP.txt (make output: ${LOG##*/}) in the main checkout"
  exit "$rc"
}
OUT="" RC=0
mk() { OUT=$(cd "$MAIN" && make --no-print-directory "$@" 2>&1); RC=$?; printf '%s\n' "--- make $*" "$OUT" >>"$LOG"; }
last() { printf '%s\n' "$OUT" | grep -E 'FAIL|REFUSED|error' | head -2 | tr '\n' ' '; }
running() { [ "$(docker inspect -f '{{.State.Running}}' minecraft-mac-server-minecraft-1 2>/dev/null)" = true ]; }

say "v0.0.3 step 5.2: turn on the real backup schedule, $(date '+%Y-%m-%d %H:%M %Z')"
say "Main checkout: $MAIN"

# --- 1. Checks ----------------------------------------------------------------------

say ""
say "=== 1. Checks"
WAS=$(git -C "$MAIN" symbolic-ref -q --short HEAD || git -C "$MAIN" rev-parse --short HEAD)
TARGET=$(git -C "$MAIN" rev-parse -q --verify refs/heads/dev/v0.0.3) || { fail "the branch dev/v0.0.3 exists"; finish; }
pass "the branch dev/v0.0.3 exists ($(git -C "$MAIN" rev-parse --short "$TARGET")); the main checkout is on $WAS"
if [ -n "$(git -C "$MAIN" status --porcelain --untracked-files=no)" ]; then
  fail "the main checkout has no uncommitted changes to tracked files" "commit or put them aside first; nothing was changed"
  finish
fi
pass "the main checkout has no uncommitted changes to tracked files"
docker info >/dev/null 2>&1 || { fail "Docker is running" "start Docker Desktop; nothing was changed"; finish; }
pass "Docker is running"

if [ "$YES" -ne 1 ]; then
  say ""
  say "This stops your server (if it runs), switches the main checkout to dev/v0.0.3,"
  say "starts the server, takes one backup, and installs the 6-hour schedule."
  if [ ! -t 0 ]; then
    say "No terminal to ask: run it again with --yes. Nothing was changed."
    exit 2
  fi
  printf 'Go ahead? [y/N] '
  read -r answer || answer=n
  case "$answer" in y | Y | yes | YES) ;; *) say "Not confirmed. Nothing was changed."; exit 2 ;; esac
fi

# Puts the main checkout back where it was and starts the server there.
go_back() {
  say ""
  say "=== Going back to $WAS"
  git -C "$MAIN" switch -q "$WAS" 2>/dev/null || git -C "$MAIN" switch -q --detach "$WAS" 2>/dev/null
  mk up
  if [ "$RC" -eq 0 ]; then
    say "        your server runs again on $WAS"
  else
    say "        make up on $WAS failed too: run make up in the main checkout yourself"
  fi
}

# --- 2. Stop --------------------------------------------------------------------------

say ""
say "=== 2. Stop the server"
if running; then
  mk stop
  if [ "$RC" -eq 0 ] && ! running; then pass "make stop"; else fail "make stop" "$(last)"; finish; fi
else
  pass "the server was not running"
fi

# --- 3. Switch ------------------------------------------------------------------------

say ""
say "=== 3. Switch the main checkout to dev/v0.0.3"
if out=$(git -C "$MAIN" switch -q --detach "$TARGET" 2>&1); then
  pass "git switch --detach dev/v0.0.3 (to go back: git switch $WAS)"
else
  fail "git switch --detach dev/v0.0.3" "$(printf '%s' "$out" | head -2 | tr '\n' ' ')"
  go_back
  finish
fi

# --- 4. Start -------------------------------------------------------------------------

say ""
say "=== 4. Start the server on the v0.0.3 code"
mk up
if [ "$RC" -eq 0 ] && printf '%s\n' "$OUT" | grep -q '^ready:'; then
  pass "make up: $(printf '%s\n' "$OUT" | grep '^ready:' | tail -1)"
else
  fail "make up on the v0.0.3 code" "$(last)"
  go_back
  finish
fi

# --- 5. First backup ------------------------------------------------------------------

say ""
say "=== 5. A first real backup"
mk backup
if [ "$RC" -eq 0 ]; then
  pass "make backup: $(printf '%s\n' "$OUT" | grep -Eo 'mcms-[0-9]{8}-[0-9]{6}-[A-Za-z0-9._-]+\.tar\.gz' | tail -1)"
else
  fail "make backup" "$(last) (the schedule is not installed; your server keeps running)"
  finish
fi

# --- 6. Schedule ----------------------------------------------------------------------

say ""
say "=== 6. The 6-hour schedule"
mk backup-schedule DRY_RUN=1
if [ "$RC" -eq 0 ]; then pass "make backup-schedule DRY_RUN=1"; else fail "make backup-schedule DRY_RUN=1" "$(last)"; finish; fi
mk backup-schedule
if [ "$RC" -eq 0 ]; then pass "make backup-schedule"; else fail "make backup-schedule" "$(last)"; finish; fi
mk backup-schedule-status
if [ "$RC" -eq 0 ] && printf '%s\n' "$OUT" | grep -q 'PASS  Installed for this checkout' && printf '%s\n' "$OUT" | grep -q 'PASS  Loaded in launchd'; then
  pass "make backup-schedule-status: installed and loaded"
  printf "%s\n" "$OUT" | sed "s/^/        /" | tee -a "$RESULT"
else
  fail "make backup-schedule-status" "$(last)"
fi
say ""
say "        The first scheduled backup runs in about 6 hours ($(date -v+6H '+%H:%M')). Keep the server running"
say "        and the Mac awake until then; make backup-schedule-status shows the result."
finish

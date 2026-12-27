#!/bin/bash
# Release checks for v0.1.1: move to another Mac.
#
# Usage:
#   scripts/test-v0.1.1.sh --no-boot        quick look, about 13 minutes; your
#                                           server keeps running. Always INCOMPLETE
#   scripts/test-v0.1.1.sh --stop-server    every automatic test, about 45 minutes;
#                                           stops your server for the last part of
#                                           them and starts it again at the end
#   scripts/test-v0.1.1.sh --play           guided: the join tests of 0.1.0 again,
#                                           about 15 minutes, before the move
#   scripts/test-v0.1.1.sh --old-mac        guided: gives your REAL world to the
#                                           second Mac. Asks before it does
#   scripts/test-v0.1.1.sh --new-mac        guided, on the second Mac: four failures
#                                           on purpose, the move, and a join
#   scripts/test-v0.1.1.sh --old-mac-after  guided: the first Mac still refuses, and
#                                           runs a development world
#
# Start --new-mac before --old-mac: it shows the code that --old-mac asks for. Every
# guided part can be stopped with Control-C and started again.
#
# A release needs all of them on the same commit with no uncommitted file. Each run
# prints the whole acceptance table. A row that this run did not test is taken from
# the newest earlier run of exactly the same commit that did test it, and says so.
# Results of the second Mac count as well: copy its tmp/test-results/v0.1.1-*.txt
# into tmp/test-results/ here. Result PASS means that every row passed.
#
# --no-boot and --stop-server never move your world: they use two pretend Macs in
# temporary folders (scripts/test-rehearsal.sh), and copies with settings, data, and
# Compose projects of their own.
#
# Keep the lid open during a run: a Mac that sleeps makes tests fail.
#
# Results: tmp/test-results/v0.1.1-<time>.txt, and the full log of each suite in
# tmp/test-results/v0.1.1-<time>/ (ignored by Git). No name, account ID, network
# address, or password is in the results file.
# Exit code: 0 PASS, 1 FAIL or INCOMPLETE, 2 usage error, 130 Control-C.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

usage() { sed -n '4,18p' "$0" | sed 's/^# \{0,1\}//'; }
MODE=""
case "$#:${1:-}" in
  1:--no-boot | 1:--stop-server) MODE=$1 ;;
  1:--play | 1:--old-mac | 1:--new-mac | 1:--old-mac-after) MODE=$1 ;;
  1:-h | 1:--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
case "$MODE" in
  --no-boot | --stop-server) ;;
  *) [ -t 0 ] || { echo "error: $MODE asks questions, so run it in a terminal." >&2; exit 2; } ;;
esac

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 2
cd "$ROOT" || exit 2
# The main checkout is the first entry. Your server runs from it.
MAIN=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
[ -n "$MAIN" ] && [ -d "$MAIN" ] || MAIN=$ROOT
CONTAINER=minecraft-mac-server-minecraft-1
# shellcheck source=lib/test-boot-lock.sh
. scripts/lib/test-boot-lock.sh || exit 2
# shellcheck source=lib/test-awake.sh
. scripts/lib/test-awake.sh || exit 2
STARTED=$(date '+%Y-%m-%d %H:%M:%S')
keep_awake
# Settings in your shell would change what is tested, or stop make up.
unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES DRY_RUN UP_TIMEOUT LABEL BACKUP NAME MAKEFLAGS MFLAGS MAKEOVERRIDES \
  TO SIGN SIGN_TEXT RELEASE FROM ALLOW_VERSION_CHANGE

RUN="v0.1.1-$(date '+%Y%m%d-%H%M%S')"
RESULT_REL="tmp/test-results/$RUN.txt"
RESULT="$ROOT/$RESULT_REL"
LOGS="$ROOT/tmp/test-results/$RUN"
git check-ignore -q "$RESULT_REL" || { echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2; exit 2; }
mkdir -p "$ROOT/tmp/test-results" || exit 2
T=$(mktemp -d "$ROOT/tmp/v0.1.1.XXXXXX") || exit 2
OWN="$T/own"
GUIDED=/dev/null
PLAYED=/dev/null
: >"$RESULT"
: >"$OWN"

N_FAIL=0
say() { printf '%s\n' "$*" | sed "s|${HOME:-/nonexistent}|~|g" | tee -a "$RESULT"; }
own() { printf '%s\n' "$1" >>"$OWN"; }
pass() { own "PASS  $1"; say "  PASS  $1"; }
fail() { N_FAIL=$((N_FAIL + 1)); own "FAIL  $1"; say "  FAIL  $1"; [ -z "${2:-}" ] || say "        $2"; }
skip() { own "SKIP  $1"; say "  SKIP  $1"; [ -z "${2:-}" ] || say "        $2"; }
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }

# --- Your server ----------------------------------------------------------------------

server_running() { [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = true ]; }
server_healthy() { [ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER" 2>/dev/null)" = healthy ]; }
server_state() { docker inspect -f '{{.Id}} {{.State.Status}} {{.State.StartedAt}}' "$CONTAINER" 2>/dev/null || echo none; }
MUST_START=0
stop_server() {
  say ""
  say "=== Stopping your server (make stop in the main checkout)"
  say "        Control-C does nothing until this step is done."
  trap '' INT TERM HUP
  MUST_START=1
  (cd "$MAIN" && make -s stop) </dev/null >"$LOGS/make-stop.log" 2>&1 && ! server_running
  local rc=$?
  check "$rc" "Your server is stopped; it starts again at the end" "See make-stop.log in tmp/test-results/$RUN/."
  traps_on
  return "$rc"
}
start_server() { # does nothing unless this script stopped the server
  [ "$MUST_START" -eq 1 ] || return 0
  trap '' INT TERM HUP
  MUST_START=0
  say ""
  say "=== Starting your server again (make up in the main checkout)"
  say "        Usually a minute or two. Please wait: Control-C does nothing now."
  (cd "$MAIN" && make -s up) </dev/null >"$LOGS/make-up.log" 2>&1 && server_healthy
  check $? "Your server is running and healthy again" "Run make up in the main checkout yourself. See make-up.log in tmp/test-results/$RUN/."
}
FINISHED=0
traps_on() {
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}
on_exit() {
  local rc=$? p
  trap '' INT TERM HUP
  if [ "$FINISHED" -eq 0 ]; then
    # The suites clean up after themselves when they are ended.
    for p in $(jobs -p); do pkill -TERM -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; done
    wait
  fi
  start_server
  boot_unlock
  rm -rf "${T:?}"
  if [ "$FINISHED" -eq 0 ]; then
    say ""
    say "Result: INTERRUPTED"
    say "Saved: $RESULT_REL"
  fi
  exit "$rc"
}
trap '' PIPE
trap on_exit EXIT
traps_on

COMMIT=$(git rev-parse HEAD)
DIRTY=$(git status --porcelain | wc -l | tr -d ' ')
say "v0.1.1 release checks ($MODE), $(date '+%Y-%m-%d %H:%M %Z')"
say "Branch: $(git rev-parse --abbrev-ref HEAD)"
say "Commit: $COMMIT, $DIRTY uncommitted file(s)"
[ "$DIRTY" -eq 0 ] || say "        With uncommitted files, this run cannot be combined with another one."

secrets() {
  say ""
  say "=== Secrets and player data in Git (AT-13)"
  ./scripts/test-secrets.sh >"$T/secrets" 2>&1
  local rc=$?
  sed -nE '/^Scanned/p; /^  (FAIL|WARN|SKIP)/p; /^        /p' "$T/secrets" | sed 's/^Scanned/        Scanned/' | tee -a "$RESULT"
  # A scan without the live server's values has not looked for everything.
  if [ "$rc" -eq 0 ] && grep -q '^  SKIP' "$T/secrets"; then
    skip "AT-13: no secret or player data in Git" "The scan had nothing to compare the real values with."
  else
    check "$rc" "AT-13: no secret or player data in the files or the history" "See the lines above."
  fi
}

# --- The suites -----------------------------------------------------------------------

suite() { # suite NAME SCRIPT [ARG...]
  local name=$1 script=$2 start=$SECONDS rc
  shift 2
  "./scripts/$script" ${1+"$@"} </dev/null >"$LOGS/$name.log" 2>&1
  rc=$?
  printf '%s %s\n' "$rc" "$((SECONDS - start))" >"$LOGS/$name.rc"
  # Its own logs, one per part.
  script=$(grep -Eo 'test-all-[0-9]{8}-[0-9]{6}' "$LOGS/$name.log" | tail -1)
  [ -z "$script" ] || [ ! -d "tmp/test-results/$script" ] || cp -R "tmp/test-results/$script" "$LOGS/$name"
}
# The restore suite counts every container of a restore test on this Mac, so it waits
# for the test server of another suite.
restore_locked() { boot_lock && suite restore test-restore.sh --no-boot; boot_unlock; }
# What a suite leaves out here on purpose. Every other skip counts.
#   without a server    the server part is a run of its own, or needs --stop-server
#   others              shellcheck is not on a stock Mac; commands of later releases
EXPECTED='With a real test server|With real servers|Start failure path|Load a backup in a separate server|Backups of a running server|Real launchd checks|The commands against a real server|make [a-z-]*: documented, its code has not merged here yet|shellcheck'
judge() { # judge NAME: one line for a suite that ended
  local name=$1 log="$LOGS/$1.log" rc=none secs=0 counts fails odd
  read -r rc secs 2>/dev/null <"$LOGS/$name.rc"
  counts=$(grep -Eo '[0-9]+ (cases )?passed, [0-9]+ failed(, [0-9]+ skipped)?' "$log" 2>/dev/null | tail -1)
  fails=$(grep -Ec '^[[:space:]|]*FAIL' "$log" 2>/dev/null)
  odd=$(grep -E '^[[:space:]|]*SKIP' "$log" 2>/dev/null | grep -Ev "$EXPECTED")
  case "$name" in
    server-* | port-*) odd=$(grep -E '^[[:space:]|]*SKIP' "$log" 2>/dev/null | grep -Ev 'shellcheck') ;;
  esac
  if [ -z "$counts" ] || [ "$fails" -ne 0 ] || { [ "$rc" != 0 ] && ! grep -Eq '^Result: INCOMPLETE' "$log"; }; then
    fail "suite $name: ${counts:-ended without a summary} (exit $rc, ${secs}s)" "See $name.log in tmp/test-results/$RUN/."
    grep -E -A1 '^[[:space:]|]*FAIL' "$log" 2>/dev/null | head -8 | while IFS= read -r odd; do say "          $odd"; done
  elif [ -n "$odd" ]; then
    skip "suite $name: $counts (${secs}s)" "Skipped, not expected: $(printf '%s' "$odd" | head -1 | sed 's/^[[:space:]|]*//')"
  else
    pass "suite $name: $counts (${secs}s)"
  fi
}

run_suites() {
  local name lane='' before
  mkdir -p "$LOGS" || exit 2
  before=$(server_state)
  say ""
  say "=== Release files"
  # Later releases keep these checks.
  [ "$(printf '0.1.1\n%s\n' "$(head -1 VERSION | tr -d '\r')" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = 0.1.1 ]
  check $? "VERSION is 0.1.1 or later"
  name=origin/main
  git rev-parse -q --verify "$name" >/dev/null || name=main
  git show "$name:config/versions.env" 2>/dev/null | cmp -s - config/versions.env
  check $? "The version pins are the same as on main (this release changes no pin)"
  lane=""
  for name in world-claim world-recover move-prepare move-out move-in move-abort move-cancel move-status; do
    grep -q "^$name:" Makefile || lane="$lane $name"
  done
  [ -z "$lane" ]
  check $? "The commands of this release exist" "Missing:$lane"
  grep -Eq '^## \[?0\.1\.1' CHANGELOG.md || say "  NOTE  CHANGELOG.md has no 0.1.1 entry yet. It is written before the release."
  secrets

  say ""
  if [ "$MODE" = --no-boot ]; then
    say "=== Suites that boot no server (your server keeps running)"
    say "        About 12 minutes. Nothing is printed until they end ..."
  else
    say "=== Suites that run next to your server"
    say "        About 30 minutes. Nothing is printed until they end ..."
    boot_lock || { fail "One test server at a time" "Another suite's test server did not end in time. Try again later."; return; }
    # At most one test server next to yours.
    (suite server-move-out test-move-out.sh --boot-only
      suite server-move-in test-move-in.sh --part boot
      suite server-recover test-recover.sh --boot-only
      suite server-rehearsal test-rehearsal.sh --part boot
      suite server-play-block test-play-block.sh
      suite server-players test-players.sh
      suite server-rollback test-rollback.sh --port 25612
      suite restore test-restore.sh --no-boot) &
  fi
  (suite move-out test-move-out.sh --no-boot
    suite secrets-self test-secrets.sh --self-test
    [ "$MODE" = --no-boot ] || suite rehearsal-stops test-rehearsal.sh --part stops) &
  (suite rehearsal-moves test-rehearsal.sh --part moves
    suite rehearsal-cases test-rehearsal.sh --part cases) &
  (suite move-in-basic test-move-in.sh --part basic
    suite move-in-net test-move-in.sh --part net
    suite move-in-gates test-move-in.sh --part gates
    suite move-in-stops test-move-in.sh --part stops
    suite recover test-recover.sh --no-boot
    suite preflight test-preflight.sh) &
  (suite real-settings test-all.sh --no-boot --only settings
    suite docs test-docs.sh
    suite settings test-settings.sh
    suite compose test-compose-runtime.sh
    suite preflight-compose test-preflight-compose.sh
    suite lifecycle test-lifecycle.sh
    suite health test-health.sh
    if [ "$MODE" = --no-boot ]; then
      suite backup test-backup.sh --no-boot
      suite schedule test-backup-schedule.sh --no-launchd
      suite players test-players.sh --no-boot
      suite play-block test-play-block.sh --no-boot
      restore_locked
    fi) &
  wait
  for name in "$LOGS"/*.rc; do judge "$(basename "$name" .rc)"; done
  [ "$(server_state)" = "$before" ]
  check $? "Your server was not touched by the suites so far"
  [ "$MODE" = --stop-server ] || return 0

  if server_running; then stop_server || return; fi
  say ""
  say "=== Suites that need the port of your server"
  say "        About 12 minutes. Nothing is printed until they end ..."
  suite port-all test-all.sh --only v0.0.2,restore,backup,schedule
  suite port-persistence test-persistence.sh
  judge port-all
  judge port-persistence
  if [ "$MUST_START" -eq 1 ]; then start_server; traps_on; fi
}

case "$MODE" in
  --no-boot | --stop-server) run_suites ;;
  --play)
    PLAY_RESULT_POINTER="$T/play" ./scripts/test-play.sh
    rc=$?
    PLAYED=$(cat "$T/play" 2>/dev/null)
    [ -f "$PLAYED" ] || PLAYED=/dev/null
    say ""
    say "=== The join tests (scripts/test-play.sh)"
    sed -n '/^=== /,$p' "$PLAYED" | grep -v '^Saved:' >>"$RESULT"
    if grep -q '^Result: PASS' "$PLAYED"; then pass "The join tests: every step was done"
    elif [ "$rc" -eq 130 ] || grep -Eq '^Result: (INCOMPLETE|INTERRUPTED)' "$PLAYED"; then skip "The join tests: not every step was done"
    else fail "The join tests" "See the FAIL lines above."; fi
    secrets
    ;;
  *)
    part=${MODE#--}
    case "$part" in old-mac) part=old ;; new-mac) part=new ;; *) part=after ;; esac
    # Control-C belongs to the guided script, which says how to go on.
    trap : INT
    GUIDED_RESULT_POINTER="$T/guided" ./scripts/test-move-guided.sh "$part"
    rc=$?
    traps_on
    GUIDED=$(cat "$T/guided" 2>/dev/null)
    [ -f "$GUIDED" ] || GUIDED=/dev/null
    say ""
    say "=== The guided part (scripts/test-move-guided.sh $part)"
    sed -n '/^=== /,$p' "$GUIDED" | grep -v '^Saved:' >>"$RESULT"
    if grep -q '^Result: PASS' "$GUIDED"; then pass "The guided part: every step was done"
    elif grep -q '^Result: INCOMPLETE' "$GUIDED"; then skip "The guided part: not every step was done yet" "Run the same command again to go on."
    else fail "The guided part" "See the FAIL lines above."; fi
    # Steps of the same move that an earlier run did, on this commit.
    [ ! -f "tmp/at14/$part.checks" ] || cp "tmp/at14/$part.checks" "$T/checks"
    ;;
esac

# --- Acceptance table -----------------------------------------------------------------

# A requirement is PART:TEXT: a check line with TEXT in the log of PART. PART:* means
# that the part ran and nothing in it failed.
lines_of() {
  case "$1" in
    own) cat "$OWN" ;;
    play) cat "$PLAYED" ;;
    guided) cat "$T/checks" "$GUIDED" ;;
    v0.0.2 | port-restore | port-backup | schedule-real) cat "$LOGS/port-all/$(printf '%s' "$1" | sed 's/^port-//; s/-real$//')"*.log ;;
    *) cat "$LOGS/$1.log" ;;
  esac 2>/dev/null | sed -nE 's/^[[:space:]|]*((PASS|FAIL|SKIP)[[:space:]].*)/\1/p'
}
# earlier ID: the row of the newest earlier run of this commit that tested it.
earlier() {
  local f line
  [ "$DIRTY" -eq 0 ] || return 1
  # By the time in the name: a copied file has a new date.
  for f in $(ls "$ROOT"/tmp/test-results/v0.1.1-2*.txt 2>/dev/null | sort -r); do
    [ "$f" != "$RESULT" ] || continue
    grep -qxF "Commit: $COMMIT, 0 uncommitted file(s)" "$f" || continue
    line=$(sed -n '/^=== Acceptance/,$p' "$f" | grep -E "^  (PASS|FAIL)  $1 " | grep -v ' \[from ' | head -1)
    [ -n "$line" ] || continue
    printf '%s %s' "$(printf '%s' "$line" | cut -c3-6)" "$(basename "$f" .txt)"
    return 0
  done
  return 1
}
AT_PASS=0 AT_FAIL=0 AT_OPEN=0
OPEN=""
at() { # at ID RUN TITLE REQUIREMENT...: RUN is the mode that tests this row
  local id=$1 run=$2 title=$3 req text found status=PASS missing="" old
  shift 3
  for req in "$@"; do
    text=${req#*:}
    found=$(lines_of "${req%%:*}")
    [ "$text" = "*" ] || found=$(printf '%s\n' "$found" | grep -F -- "$text")
    if printf '%s\n' "$found" | grep -q '^FAIL'; then
      status=FAIL
      [ "$text" != "*" ] || text="a check of ${req%%:*}"
      missing="$missing; failed: $text"
    elif ! printf '%s\n' "$found" | grep -q '^PASS'; then
      [ "$status" = FAIL ] || status=OPEN
    fi
  done
  if [ "$status" = OPEN ] && old=$(earlier "$id"); then
    status=${old%% *}
    title="$title [from ${old#* }]"
  fi
  case "$status" in
    PASS) AT_PASS=$((AT_PASS + 1)) ;;
    FAIL) AT_FAIL=$((AT_FAIL + 1)) ;;
    *)
      AT_OPEN=$((AT_OPEN + 1))
      case " $OPEN " in *" $run "*) ;; *) OPEN="$OPEN $run" ;; esac
      title="$title (not tested yet: $run)"
      ;;
  esac
  say "$(printf '  %-4s  %-14s %s' "$status" "$id" "$title")"
  [ -z "$missing" ] || say "                       ${missing#; }"
}

say ""
say "=== Acceptance tests of v0.1.1"
say "  On two Macs, with your world:"
at AT-14-old --old-mac "The old Mac hands the world over, then refuses to run it" \
  "guided:make move-out finishes: the backup is proven" "guided:Old Mac: make up refuses" \
  "guided:Old Mac: make data-init refuses" "guided:make up and make restore refuse in a checkout of v0.1.0 too" \
  "guided:Old Mac: the data folder is renamed, not deleted"
at AT-14-net --new-mac "No connection and a wrong password stop the move" \
  "guided:Unreachable: make move-in stops" "guided:Wrong password: make move-in stops" "guided:Wrong password: make up refuses"
at AT-14-case1 --new-mac "Case 1: an interrupted copy, and the retry" \
  "guided:Case 1: the copy was stopped halfway" "guided:Case 1: make up refuses" "guided:Case 1: make data-init refuses" \
  "guided:Case 1: the same command brings all three files here"
at AT-14-case2 --new-mac "Case 2: a corrupted backup, and the retry" \
  "guided:Case 2: a copy with one changed byte" "guided:Case 2: a checksum file made for" "guided:Case 2: make up refuses" \
  "guided:Case 2: the good file is accepted"
at AT-14-case3 --new-mac "Case 3: an interrupted restore, twice, and the retry" \
  "guided:Case 3: stopped while unpacking" "guided:Case 3: make up refuses" "guided:Case 3: stopped while the isolated" \
  "guided:Case 3, second stop: make up refuses"
at AT-14-case4 --new-mac "Case 4: the new Mac restarts before the last step" \
  "guided:Case 4: every check passed" "guided:Case 4: this Mac was restarted" "guided:Case 4, after the restart: make up refuses" \
  "guided:The move is complete"
at AT-14-new --new-mac "The new Mac runs the world, with the sign and the players" \
  "guided:The move is complete" "guided:Gate 3: your sign is in the world" "guided:Gate 3: the allowlist" \
  "guided:Gate 3: the running versions" "guided:The server starts on this Mac" "guided:After the move this Mac refuses to write a release"
at AT-14-after --old-mac-after "The old Mac still refuses; its copies are unchanged" \
  "guided:Old Mac, after the move: make up refuses" "guided:the renamed folder is unchanged" \
  "guided:the source backup is unchanged" "guided:Remote Login is as it was"
at AT-14-dev --old-mac-after "A separate development world on the old Mac" \
  "guided:Development world: the server starts" "guided:Development world: it refuses the backup" \
  "guided:Development world: the moved world stays retired"
at AT-15 --new-mac "Your account joins on the new Mac" "guided:AT-15: your account joins" "guided:AT-15: it is your world"
say "  In the rehearsal, with two pretend Macs:"
at Moves --stop-server "There, back, and there again; never two Macs that may play" "rehearsal-moves:the world, its players, and its ID" \
  "rehearsal-moves:the first Mac takes it" "rehearsal-moves:Run 11" "server-rehearsal:*"
at Cases --stop-server "The four failure cases, with the checks before and after the retry" "rehearsal-cases:Killed while it copies" \
  "rehearsal-cases:made for it is refused" "rehearsal-cases:Killed while the isolated server runs" "rehearsal-cases:before the retry" \
  "rehearsal-cases:after the retry"
at Stops --stop-server "Stopped at any point of either side, the retry finishes" "rehearsal-stops:*" "move-in-stops:*" "move-out:*"
at Broken --stop-server "A broken record blocks play and makes no new world" "rehearsal-moves:play stays blocked, no new world" "server-play-block:*"
at Cancel --stop-server "Cancelling needs the release file" "rehearsal-moves:refuses without the release file" \
  "rehearsal-moves:with that file it takes the world back" "rehearsal-moves:it refuses that attempt" "server-move-out:The release file"
at Recovery --stop-server "Emergency recovery needs the exact sentence" "rehearsal-moves:Any other sentence is refused" \
  "rehearsal-moves:A damaged record is repaired" "rehearsal-moves:At the last step of a move it refuses" "recover:*" "server-recover:*"
at Network --stop-server "Wrong password, other fingerprint, missing file, no answer" "move-in-net:*"
say "  Still true from earlier releases:"
at AT-01 --stop-server "The Compose configuration is valid" "real-settings:make config: Compose configuration is valid" "compose:*"
at AT-02 --stop-server "The world survives a new container" \
  "port-persistence:it is a different container" "port-persistence:the sign is still there"
at AT-03 --stop-server "make stop saves the world and ends cleanly" \
  "port-persistence:make stop saves the world" "v0.0.2:the log shows the world save and a clean shutdown (AT-03)"
at AT-05 --play "An account that is not on the allowlist is refused" \
  "play:AT-05: a valid account that is not on the allowlist is refused" "play:AT-05: the refused account never enters the world"
at AT-10 --stop-server "Backups are complete, listed, and checked" \
  "port-backup:make backup works while the server runs" "port-backup:Every file matches its checksum in the manifest" \
  "schedule-real:Run by launchd, it writes a verified backup"
at AT-11 --stop-server "A backup loads in a separate server, and can be restored" \
  "port-restore:make restore-test loads the newest backup (AT-11)" "port-restore:The restored world starts with make up"
at AT-13 --stop-server "No secret or player data in Git" "own:AT-13: no secret or player data" "secrets-self:*"
at AT-16 --play "A second device cannot reach the server" \
  "play:AT-16: the second device can reach this Mac" "play:AT-16: a second device cannot reach the server"
at Rollback --stop-server "An upgrade can be rolled back" "server-rollback:*"
if [ "$MODE" = --stop-server ]; then
  if grep -q '^FAIL' "$OWN"; then own "FAIL  every suite"; elif grep -q '^SKIP' "$OWN"; then own "SKIP  every suite"; else own "PASS  every suite"; fi
fi
at Suites --stop-server "Every suite passes, and your server comes back" "own:every suite"

# --- Summary --------------------------------------------------------------------------

FINISHED=1
say ""
say "=== Summary"
say "Acceptance tests: $AT_PASS passed, $AT_FAIL failed, $AT_OPEN not tested yet"
rc=1
if [ "$N_FAIL" -gt 0 ] || [ "$AT_FAIL" -gt 0 ]; then
  ! slept_since "$STARTED" || say "NOTE  The Mac slept during this run. That alone can make tests fail. Run it again with the lid open."
  say "Result: FAIL"
elif [ "$AT_OPEN" -gt 0 ]; then
  say "Result: INCOMPLETE (nothing failed, but not every row was tested)"
  for part in $OPEN; do say "  Still needed: scripts/test-v0.1.1.sh $part"; done
else
  say "Result: PASS"
  rc=0
fi
say "Saved: $RESULT_REL"
exit "$rc"

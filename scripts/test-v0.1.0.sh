#!/bin/bash
# Release checks for v0.1.0: play on the Mac.
#
# Usage:
#   scripts/test-v0.1.0.sh --no-boot      quick look, about 5 minutes; your server
#                                         keeps running. Always INCOMPLETE
#   scripts/test-v0.1.0.sh --stop-server  every automatic test, about 16 minutes;
#                                         stops your server for about 13 of them
#                                         and starts it again at the end
#   scripts/test-v0.1.0.sh --play         the guided part, about 15 minutes, with
#                                         the game and a second device
#
# A release needs --stop-server and --play, in any order, on the same commit with
# no uncommitted file. Each run prints the whole acceptance table. A row that this
# run did not test is taken from the newest earlier run of exactly the same commit
# that did test it, and says so. Result PASS means that every row passed.
#
# What it runs:
#   --no-boot, --stop-server   the release files, scripts/test-secrets.sh (AT-13)
#                              and its self-test, and scripts/test-v0.1.0-all.sh,
#                              which stops and starts your server
#   --play                     scripts/test-play.sh, then scripts/test-secrets.sh
#                              again, now with your player name to look for
#
# Results: tmp/test-results/v0.1.0-<time>.txt (ignored by Git). No name, account
# ID, network address, or password is in it.
# Exit code: 0 PASS, 1 FAIL or INCOMPLETE, 2 usage error, 130 Control-C.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

usage() { sed -n '4,11p' "$0" | sed 's/^# \{0,1\}//'; }
MODE=""
case "$#:${1:-}" in
  1:--no-boot | 1:--stop-server | 1:--play) MODE=$1 ;;
  1:-h | 1:--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
if [ "$MODE" = --play ] && ! [ -t 0 ]; then
  echo "error: --play asks questions, so run it in a terminal." >&2
  exit 2
fi

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 2
cd "$ROOT" || exit 2
RUN="v0.1.0-$(date '+%Y%m%d-%H%M%S')"
RESULT_REL="tmp/test-results/$RUN.txt"
RESULT="$ROOT/$RESULT_REL"
git check-ignore -q "$RESULT_REL" || { echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2; exit 2; }
mkdir -p "$ROOT/tmp/test-results" || exit 2
T=$(mktemp -d "$ROOT/tmp/v0.1.0.XXXXXX") || exit 2
OWN="$T/own"
: >"$RESULT"
: >"$OWN"

N_PASS=0 N_FAIL=0 N_SKIP=0
say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
own() { printf '%s\n' "$1" >>"$OWN"; }
pass() { N_PASS=$((N_PASS + 1)); own "PASS  $1"; say "  PASS  $1"; }
fail() { N_FAIL=$((N_FAIL + 1)); own "FAIL  $1"; say "  FAIL  $1"; [ -z "${2:-}" ] || say "        $2"; }
skip() { N_SKIP=$((N_SKIP + 1)); own "SKIP  $1"; say "  SKIP  $1"; [ -z "${2:-}" ] || say "        $2"; }
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }

# The test that runs restores what it changed before this script goes on: bash
# waits for it, also after Control-C.
STOPPED=0
trap 'STOPPED=130' INT
trap 'STOPPED=143' TERM
trap 'STOPPED=129' HUP
trap '' PIPE
trap 'rm -rf "${T:?}"' EXIT
stop_if_asked() {
  [ "$STOPPED" -ne 0 ] || return 0
  say ""
  say "Interrupted."
  say "Result: INTERRUPTED"
  say "Saved: $RESULT_REL"
  exit "$STOPPED"
}

COMMIT=$(git rev-parse HEAD)
DIRTY=$(git status --porcelain | wc -l | tr -d ' ')
say "v0.1.0 release checks ($MODE), $(date '+%Y-%m-%d %H:%M %Z')"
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

ALL_LOGS=/nonexistent
PLAY_TXT=/dev/null
if [ "$MODE" = --play ]; then
  PLAY_RESULT_POINTER="$T/play" ./scripts/test-play.sh
  play_rc=$?
  PLAY_TXT=$(cat "$T/play" 2>/dev/null)
  [ -f "$PLAY_TXT" ] || PLAY_TXT=/dev/null
  say ""
  say "=== The guided part (scripts/test-play.sh)"
  sed -n '/^=== /,$p' "$PLAY_TXT" | grep -v '^Saved:' >>"$RESULT"
  case "$play_rc" in 129 | 130 | 143) STOPPED=$play_rc ;; esac
  stop_if_asked
  if grep -q '^Result: PASS' "$PLAY_TXT"; then
    pass "The guided part: every step was done"
  elif grep -q '^Result: FAIL' "$PLAY_TXT" || ! grep -q '^Result:' "$PLAY_TXT"; then
    fail "The guided part" "See the FAIL lines above."
  else
    skip "The guided part: not every step was done"
  fi
  secrets
else
  say ""
  say "=== Release files"
  # Later releases keep these checks.
  [ "$(printf '0.1.0\n%s\n' "$(head -1 VERSION | tr -d '\r')" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = 0.1.0 ]
  check $? "VERSION is 0.1.0 or later"
  base=origin/main
  git rev-parse -q --verify "$base" >/dev/null || base=main
  git show "$base:config/versions.env" 2>/dev/null | cmp -s - config/versions.env
  check $? "The version pins are the same as on main (this release changes no pin)"
  missing=""
  for t in players player-add player-remove op-add op-remove health; do grep -q "^$t:" Makefile || missing="$missing $t"; done
  [ -z "$missing" ]
  check $? "The commands of this release exist" "Missing:$missing"
  grep -Eq '^## \[?0\.1\.0' CHANGELOG.md || say "  NOTE  CHANGELOG.md has no 0.1.0 entry yet. It is written before the release (plan step 5.4)."

  secrets
  stop_if_asked
  ./scripts/test-secrets.sh --self-test >"$T/self" 2>&1
  check $? "AT-13: the scan finds planted secrets ($(sed -n 's/^Summary: //p' "$T/self"))" "$(grep '^  FAIL' "$T/self" | head -3 | tr '\n' ' ')"
  stop_if_asked

  say ""
  say "=== Every suite (scripts/test-v0.1.0-all.sh $MODE)"
  ./scripts/test-v0.1.0-all.sh "$MODE" </dev/null 2>&1 |
    (trap '' INT TERM HUP; tee "$T/all" | sed 's/^/    /')   # shows the restart after Control-C
  all_rc=${PIPESTATUS[0]}
  ALL_LOGS="$ROOT/tmp/test-results/$(grep -Eo 'v0\.1\.0-all-[0-9]{8}-[0-9]{6}' "$T/all" | tail -1)"
  [ -d "$ALL_LOGS" ] || ALL_LOGS=/nonexistent
  sed -n '/^=== Summary/,/^Result/p' "$T/all" | sed '/^=== Summary/d; s/^/    /' >>"$RESULT"
  stop_if_asked
  case "$all_rc" in 129 | 130 | 143) STOPPED=$all_rc; stop_if_asked ;; esac
  if [ "$all_rc" -eq 0 ] && grep -q '^Result: PASS' "$T/all"; then
    pass "Every suite passed, and your server is as it was"
  elif [ "$all_rc" -eq 0 ] && grep -q '^Result: INCOMPLETE' "$T/all"; then
    skip "Every suite passed, and your server is as it was" "Nothing failed, but not everything ran."
  else
    fail "Every suite passed, and your server is as it was" "See the logs in tmp/test-results/$(basename "$ALL_LOGS")/."
  fi
fi

# --- Acceptance table -----------------------------------------------------------------

# A requirement is PART:TEXT: a check line with TEXT in the log of PART.
lines_of() {
  case "$1" in
    own) cat "$OWN" ;;
    play) cat "$PLAY_TXT" ;;
    v0.0.2 | restore | backup | schedule) cat "$ALL_LOGS/suites/$1"-*.log ;;
    lifecycle | health) cat "$ALL_LOGS/gate-health/$1.log" ;;
    *) cat "$ALL_LOGS/$1.log" ;;
  esac 2>/dev/null | sed -nE 's/^[[:space:]|]*((PASS|FAIL|SKIP)[[:space:]].*)/\1/p'
}
# earlier ID: the row of the newest earlier run of this commit that tested it.
earlier() {
  local f line
  [ "$DIRTY" -eq 0 ] || return 1
  for f in $(ls -r "$ROOT"/tmp/test-results/v0.1.0-2*.txt 2>/dev/null); do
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
OPEN_AUTO="" OPEN_PLAY=""
at() { # at ID RUN TITLE REQUIREMENT...: RUN is the mode that tests this row
  local id=$1 run=$2 title=$3 req text found status=PASS missing="" old
  shift 3
  for req in "$@"; do
    text=${req#*:}
    found=$(lines_of "${req%%:*}" | grep -F -- "$text")
    if printf '%s\n' "$found" | grep -q '^FAIL'; then
      status=FAIL missing="$missing; failed: $text"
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
      if [ "$run" = --play ]; then OPEN_PLAY="$OPEN_PLAY $id"; else OPEN_AUTO="$OPEN_AUTO $id"; fi
      title="$title (not tested yet: $run)"
      ;;
  esac
  say "$(printf '  %-4s  %-9s %s' "$status" "$id" "$title")"
  [ -z "$missing" ] || say "                  ${missing#; }"
}

say ""
say "=== Acceptance tests of v0.1.0"
at AT-01 --stop-server "The Compose configuration is valid" "settings:make config: Compose configuration is valid"
at AT-02 --stop-server "The world survives a new container" \
  "persistence:it is a different container" "persistence:the sign is still there"
at AT-03 --stop-server "make stop saves the world and ends cleanly" \
  "persistence:make stop saves the world" "v0.0.2:the log shows the world save and a clean shutdown (AT-03)"
at AT-05 --play "An account that is not on the allowlist is refused" \
  "play:AT-05: the account is off the allowlist" "play:AT-05: a valid account that is not on the allowlist is refused" \
  "play:AT-05: the refused account never enters the world" "play:AT-05: the account is back on the allowlist"
at AT-10 --stop-server "Backups are complete, listed, and checked" \
  "backup:make backup works with the server stopped" "backup:make backup works while the server runs" \
  "backup:Every file matches its checksum in the manifest" "backup:make backups lists it with its checksum result" \
  "backup:The real RCON password is nowhere in the archive" "schedule:Run by launchd, it writes a verified backup"
at AT-11 --stop-server "A backup loads in a separate server, and can be restored" \
  "restore:make restore-test loads the newest backup (AT-11)" "restore:restore-test: Publishes no port" \
  "restore:restore-test: Running versions match the manifest" "restore:The restored world starts with make up" \
  "restore:Your data folder is as it was"
at AT-13 "$( [ "$MODE" = --play ] && echo --play || echo --stop-server)" "No secret or player data in Git" "own:AT-13: no secret or player data"
at AT-15 --play "Your account joins, plays, leaves, and joins again" \
  "play:AT-15: online mode and the allowlist are on" "play:AT-15: the account joins (server log)" \
  "play:AT-15: the player moved" "play:AT-15: the player placed a block" "play:AT-15: the account leaves" \
  "play:AT-15: the account joins again" "play:AT-15: online mode and the allowlist stayed on"
at AT-16 --play "A second device cannot reach the server" \
  "play:open on 127.0.0.1 only" "play:nothing listens on the console port" "play:own network address refuses" \
  "play:AT-16: the second device can reach this Mac" "play:AT-16: a second device cannot reach the server"
at Allowlist --stop-server "The allowlist survives a restart and is in a backup" \
  "persistence:the player is still on the allowlist of the new container" "persistence:the player is on the allowlist inside a new backup"
at Gate --stop-server "make up refuses a server without online mode or allowlist" \
  "lifecycle:ONLINE_MODE off: refused and removed" "lifecycle:ENABLE_WHITELIST off: refused and removed" \
  "lifecycle:ENFORCE_WHITELIST off: refused and removed" "lifecycle:white-list=false: refused" \
  "v0.0.2:Online mode and the allowlist are on in the running server"
at Players --stop-server "The player commands work, and refuse bad names" \
  "players:are refused by all four commands" "players:exited: all four commands refuse" \
  "players:make player-add adds an account" "players:make player-remove removes an operator from both lists"
at Health --stop-server "make health passes on your server and finds each planted fault" \
  "gate-health:health: " "gate-health:real server: Server running and healthy" "gate-health:real server: Online mode"
at Rollback --stop-server "An upgrade can be rolled back" \
  "rollback:sign A, from before the upgrade, is there" "rollback:make up after the rollback"
at Suites --stop-server "Every suite passes, and your server comes back" "own:Every suite passed"

# --- Summary --------------------------------------------------------------------------

say ""
say "=== Summary"
say "Acceptance tests: $AT_PASS passed, $AT_FAIL failed, $AT_OPEN not tested yet"
rc=1
if [ "$N_FAIL" -gt 0 ] || [ "$AT_FAIL" -gt 0 ]; then
  say "Result: FAIL"
elif [ "$AT_OPEN" -gt 0 ]; then
  say "Result: INCOMPLETE (nothing failed, but not every row was tested)"
  [ -z "$OPEN_AUTO" ] || say "  Still needed: scripts/test-v0.1.0.sh --stop-server, for:$OPEN_AUTO"
  [ -z "$OPEN_PLAY" ] || say "  Still needed: scripts/test-v0.1.0.sh --play, for:$OPEN_PLAY"
else
  say "Result: PASS"
  rc=0
fi
say "Saved: $RESULT_REL"
exit "$rc"

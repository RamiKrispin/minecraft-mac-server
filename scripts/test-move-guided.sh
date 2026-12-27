#!/bin/bash
# The guided part of v0.1.1: the real move of your world to a second Mac (AT-14),
# and one join there (AT-15). scripts/test-v0.1.1.sh runs it and fills in the
# acceptance table.
#
# Usage:
#   scripts/test-v0.1.1.sh --old-mac        on the Mac that has the world
#   scripts/test-v0.1.1.sh --new-mac        on the Mac that gets it
#   scripts/test-v0.1.1.sh --old-mac-after  on the first Mac, when the move is done
# (this script takes old, new, or after)
#
# Order: start --new-mac, which shows a code. Then --old-mac, which takes the code.
# Then go on with --new-mac. At the end --old-mac-after.
#
# THIS IS NOT A REHEARSAL. --old-mac takes your real world off that Mac. It says so,
# and asks for a typed sentence, before the first step that does it. Everything
# before that only looks, and makes a backup.
#
# Stop at any time with Control-C, and start the same command again: it looks at
# the state of the move and goes on from there. Nothing is ever done twice, because
# every step is an ordinary make command that is safe to repeat.
#
# --new-mac makes the failures of AT-14 happen on purpose, each followed by the
# same checks: a stopped copy, a damaged backup, a stopped restore, and a restart
# of the Mac. They touch only the copies on the new Mac, never the old one.
#
# Kept between two runs in tmp/at14/ (ignored by Git): which steps are done, and on
# the new Mac, for a while, the three files of the move. Those hold player names;
# the last step deletes them.
#
# No name, address, position, or word of the sign is written to the results file:
# tmp/test-results/guided-<part>-<time>.txt.
# Exit code: 0 PASS, 1 FAIL or INCOMPLETE, 2 usage error, 130 Control-C.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

PART=${1:-}
case "$#:$PART" in
  1:old | 1:new | 1:after) ;;
  *) sed -n '6,10p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
if ! [ -t 0 ]; then
  echo "error: this part asks questions, so run it in a terminal." >&2
  exit 2
fi

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 2
cd "$ROOT" || exit 2
unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES DRY_RUN UP_TIMEOUT LABEL BACKUP NAME MAKEFLAGS MFLAGS MAKEOVERRIDES \
  TO SIGN SIGN_TEXT RELEASE FROM ALLOW_VERSION_CHANGE BASH_ENV

RESULT_REL="tmp/test-results/guided-$PART-$(date '+%Y%m%d-%H%M%S').txt"
RESULT="$ROOT/$RESULT_REL"
git check-ignore -q "$RESULT_REL" || { echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2; exit 2; }
AT14="$ROOT/tmp/at14"
mkdir -p "$ROOT/tmp/test-results" "$AT14" && chmod 700 "$AT14" || exit 2
T=$(mktemp -d "$ROOT/tmp/guided.XXXXXX") || exit 2
: >"$RESULT"
[ -z "${GUIDED_RESULT_POINTER:-}" ] || printf '%s\n' "$RESULT" >"$GUIDED_RESULT_POINTER"
COMMIT=$(git rev-parse HEAD)
CONTAINER="$(sed -n 's/^name: *//p' compose.yaml)-minecraft-1"
PROJECT=$(sed -n 's/^name: *//p' compose.yaml)
PORT=$(sed -n 's/^ *published: *"\([0-9]*\)".*/\1/p' compose.minecraft.yaml)
MC=$(sed -n 's/^MINECRAFT_VERSION=//p' config/versions.env)

# --- Output ---------------------------------------------------------------------------

N_PASS=0 N_FAIL=0 N_SKIP=0
CHECKS=""             # every check of this move so far, also of earlier runs
say() { printf '%s\n' "$*" | tee -a "$RESULT"; }      # screen and results file
show() { printf '%s\n' "$*"; }                        # screen only
# The newest result of each check counts: a step that failed may be repeated.
kept() {
  [ -n "$CHECKS" ] || return 0
  { grep -vxF -e "PASS  ${1#??????}" -e "FAIL  ${1#??????}" -e "SKIP  ${1#??????}" "$CHECKS"; printf '%s\n' "$1"; } >"$T/kept" && cp "$T/kept" "$CHECKS"
}
pass() { N_PASS=$((N_PASS + 1)); say "  PASS  $1"; kept "PASS  $1"; }
fail() { N_FAIL=$((N_FAIL + 1)); say "  FAIL  $1"; [ -z "${2:-}" ] || say "        $2"; kept "FAIL  $1"; }
skip() { N_SKIP=$((N_SKIP + 1)); say "  SKIP  $1"; [ -z "${2:-}" ] || say "        $2"; kept "SKIP  $1"; }
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }
title() { say ""; say "=== $1"; }

FINISHED=0
STOP_NOTE="Run the same command again to go on."
summary() {
  local v
  # The results file must hold no name or address. Checked, not assumed.
  for v in "$(id -un)" "$(scutil --get LocalHostName 2>/dev/null)" "$(scutil --get ComputerName 2>/dev/null)" "${FROM_VALUE%%[@:]*}" \
    "$(printf '%s' "${FROM_VALUE#*@}" | sed 's/[.:].*//')" $(sed -n 's/.*"name": *"\([A-Za-z0-9_]*\)".*/\1/p' "${NAMES_FILE:-/dev/null}" 2>/dev/null); do
    if [ "${#v}" -ge 3 ] && grep -qiwF -- "$v" "$RESULT"; then
      V=$v perl -pi -e 's/\Q$ENV{V}\E/<removed>/gi' "$RESULT"
      fail "The results file held a name; it was removed from the file"
    fi
  done
  say ""
  say "Summary: $N_PASS passed, $N_FAIL failed, $N_SKIP skipped"
  if [ "$N_FAIL" -gt 0 ]; then
    say "Result: FAIL"
  elif [ "$FINISHED" -eq 0 ] || [ "$N_SKIP" -gt 0 ]; then
    say "Result: INCOMPLETE (nothing failed, but not every step was done)"
  else
    say "Result: PASS"
  fi
  [ "$FINISHED" -eq 1 ] || show "$STOP_NOTE"
  say "Saved: $RESULT_REL"
}
FROM_VALUE="" NAMES_FILE=""
on_exit() {
  local rc=$?
  trap '' INT TERM HUP
  if [ "$FINISHED" -eq 0 ]; then
    say ""
    say "Stopped before the end."
    [ "$rc" -ne 0 ] || rc=1
  fi
  summary
  [ "$FINISHED" -eq 0 ] || { [ "$N_FAIL" -eq 0 ] && [ "$N_SKIP" -eq 0 ]; rc=$?; }
  clean_net
  rm -rf "${T:?}"
  exit "$rc"
}
# A move-in that was killed on purpose cannot close its connection or remove its
# folder in /tmp, which names the old Mac. Only folders that this run left.
NET_BEFORE=$(ls -d /tmp/mcms-move.?????? 2>/dev/null)
clean_net() {
  local d
  for d in /tmp/mcms-move.??????; do
    [ -d "$d" ] && [ -O "$d" ] || continue
    case "
$NET_BEFORE
" in *"
$d
"*) continue ;; esac
    [ ! -S "$d/c" ] || ssh -F /dev/null -o "ControlPath=$d/c" -O exit x >/dev/null 2>&1
    rm -rf "${d:?}"
  done
}
trap '' PIPE
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
stop_here() { FINISHED=0; exit 1; }

# ask TEXT: the answer in KEY. "q" ends the test.
ask() {
  KEY=""
  printf '%s ' "$1"
  IFS= read -r KEY || { show ""; stop_here; }
  case "$KEY" in q | Q) stop_here ;; esac
}
ready() { ask "$1 Press Return, or q and Return to stop:"; }
# yes_no TEXT: 0 for yes, 1 for no
yes_no() {
  while :; do
    ask "$1 [y/n]"
    case "$KEY" in y | Y | yes) return 0 ;; n | N | no) return 1 ;; esac
  done
}

# --- What this Mac says ---------------------------------------------------------------------

# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 2
# The functions of the project, each time in a shell of its own.
ask_code() { (set +u; . "$ROOT/scripts/server.sh" && eval "$1") 2>/dev/null; }
state() { ask_code 'ws_load; if [ "$WS_STATUS" = ok ]; then printf "%s" "$WS_STATE"; else printf "%s" "$WS_STATUS"; fi'; }
attempt() { ask_code 'ws_load; printf "%s" "$WS_ATTEMPT"'; }
data_folder() { ask_code 'resolve_config >/dev/null && printf "%s" "$SRV_DATA"'; }
backup_folder() { ask_code 'backup_dir_path'; }
remote_login() { if nc -z -G 1 127.0.0.1 22 >/dev/null 2>&1; then echo on; else echo off; fi; }
containers() { docker ps -a -q --filter "label=com.docker.compose.project=$PROJECT" 2>/dev/null; }
listens() { lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1 || nc -z -G 1 127.0.0.1 "$1" >/dev/null 2>&1; }
# Your setup may have made the empty folder already.
no_world_here() { [ -z "$(ls -A "$DATA" 2>/dev/null | grep -v '^\.DS_Store$')" ]; }
tree_sum() {
  (cd "$1" 2>/dev/null && find . -print | sort && find . -type f -exec shasum {} + | sort) | shasum | cut -c1-40
}

# go ...: a make command as you would type it. Its output is on the screen, and in OUT.
go() {
  show ""
  show "  \$ make$(printf ' %s' "$@" | sed 's/^ \(.*\)/ \1/')"
  show ""
  make --no-print-directory "$@" 2>&1 | tee "$T/out"
  RC=${PIPESTATUS[0]}
  OUT=$(cat "$T/out")
  show ""
}
# quiet ...: the same without the screen and without a terminal.
quiet() { OUT=$(make --no-print-directory "$@" </dev/null 2>&1); RC=$?; }
says() { printf '%s\n' "$OUT" | grep -Eq -- "$1"; }

# refuses WHEN: this Mac starts no server and makes no new world. One line each.
refuses() {
  local data before
  data=$(data_folder)
  before=$([ -e "$data" ] && echo there || echo missing)
  quiet up
  [ "$RC" -ne 0 ] && says 'may not run the world now'
  check $? "$1: make up refuses"
  OUT=$(printf 'new world\n' | make --no-print-directory data-init 2>&1)
  RC=$?
  [ "$RC" -ne 0 ] && says 'may not run the world now' && [ "$([ -e "$data" ] && echo there || echo missing)" = "$before" ]
  check $? "$1: make data-init refuses, and no new world is made"
  [ -z "$(containers)" ] && ! listens "$PORT"
  check $? "$1: no server container exists, and nothing listens on port $PORT"
}
# The marker that the move left stops it: it does not know the record.
OLDER_CHECK="make up and make restore refuse in a checkout of v0.1.0 too"
older_release_refuses() {
  local data sum backup
  data=$(data_folder)
  if ! git rev-parse -q --verify v0.1.0 >/dev/null; then
    skip "$OLDER_CHECK" "The tag v0.1.0 is not in this clone. Run 'git fetch --tags'."
  elif [ -z "$data" ] || ! (. scripts/server.sh && ws_is_marker "$data") 2>/dev/null; then
    # It does not know the record, so without the marker it is not even tried.
    fail "$OLDER_CHECK" "Not tried: the marker file of the move is not in the place of the data folder."
  else
    mkdir -p "$T/v010" && git -C "$(git rev-parse --show-toplevel)" archive v0.1.0 | tar -x -C "$T/v010"
    # The project name and port of this checkout.
    cp compose.yaml compose.minecraft.yaml "$T/v010/"
    sum=$(shasum <"$data")
    backup=$(ls "$SETTINGS_DIR"/move/mcms-*-pre-move.tar.gz 2>/dev/null | tail -1)
    OUT=$(make --no-print-directory -C "$T/v010" up </dev/null 2>&1)
    RC=$?
    if [ "$RC" -ne 0 ] && says 'is a file, not a folder'; then
      OUT=$(make --no-print-directory -C "$T/v010" restore BACKUP="$backup" </dev/null 2>&1)
      RC=$?
    fi
    [ "$RC" -ne 0 ] && says 'is a file, not a folder' && [ -f "$data" ] && [ "$(shasum <"$data")" = "$sum" ] && [ -z "$(containers)" ]
    check $? "$OLDER_CHECK"
  fi
}

# --- What is done already ------------------------------------------------------------------------

# One file per part and move: "key=value" lines. A new move starts a new one.
progress() { # progress CODE
  MEMO="$AT14/$PART"
  [ "$PART" != after ] || MEMO="$AT14/old"
  if [ -f "$MEMO" ] && [ "$(recall code)" != "$1" ]; then
    mv "$MEMO" "$MEMO.before-$(date +%Y%m%d-%H%M%S)"
    [ ! -e "$MEMO.checks" ] || mv "$MEMO.checks" "$MEMO.checks.before-$(date +%Y%m%d-%H%M%S)"
  fi
  [ -f "$MEMO" ] || { printf 'code=%s\n' "$1" >"$MEMO"; : >"$MEMO.checks"; }
  # Checks of another commit say nothing about this one.
  if [ "$(recall commit)" != "$COMMIT" ]; then
    [ -z "$(recall commit)" ] || { say "  NOTE  This checkout changed since the last run; the checks from then do not count."; : >"$MEMO.checks"; }
    remember commit "$COMMIT"
  fi
  CHECKS="$MEMO.checks"
}
recall() { sed -n "s/^$1=//p" "$MEMO" 2>/dev/null | tail -1; }
remember() { # remember KEY VALUE
  { sed "/^$1=/d" "$MEMO"; printf '%s=%s\n' "$1" "$2"; } >"$MEMO.new" && mv "$MEMO.new" "$MEMO"
}
did() { [ "$(recall "did_$1")" = yes ]; }
done_now() { remember "did_$1" yes; }

# --- Both Macs, before anything --------------------------------------------------------------------

say "Guided move, part \"$PART\" (AT-14), $(date '+%Y-%m-%d %H:%M %Z')"
say "Commit: $COMMIT, $(git status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"
title "Is this Mac ready? (nothing is changed yet)"
if ! docker info >/dev/null 2>&1; then
  show "  Docker is not ready. After a restart it needs a moment; waiting up to 3 minutes ..."
  i=0
  while [ "$i" -lt 36 ] && ! docker info >/dev/null 2>&1; do sleep 5; i=$((i + 1)); done
fi
docker info >/dev/null 2>&1 || { fail "Docker Desktop is running" "Start Docker Desktop, then run this again."; stop_here; }
pass "Docker Desktop is running"
[ -f "$SETTINGS_ENV" ] || { fail "This Mac has its settings (.env)" "Run 'make settings', edit the file, then run 'make preflight'."; stop_here; }
MAIN=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
for k in MC_DATA_DIR MC_BACKUP_DIR; do
  case "$(sed -n "s/^$k=//p" "$SETTINGS_ENV" | tail -1 | tr -d '\r')" in
    /*) ;;
    '') [ "$k" != MC_BACKUP_DIR ] || { fail "A backup folder is set" "Set MC_BACKUP_DIR in .env."; stop_here; } ;;
    *)
      # "./runtime/data" means another folder in every checkout.
      if [ "$ROOT" != "$MAIN" ]; then
        fail "$k means the same folder in this checkout" "It starts with ./ in .env, so it belongs to the main checkout. Run this test there, on this release."
        stop_here
      fi
      ;;
  esac
done
DATA=$(data_folder)
STORE=$(backup_folder)
[ -n "$DATA" ] || { fail "The settings of this Mac are complete" "Run 'make preflight'."; stop_here; }
pass "The settings of this Mac can be used"
STATE=$(state)

# ======================================================================================================
# The old Mac
# ======================================================================================================

part_old() {
  local code sign text tries line
  case "$STATE" in
    active | missing | retired | handed-off) ;;
    *)
      fail "This is the Mac that has the world" "Its record says: $STATE. Run 'make move-status'. Is this the new Mac? Use --new-mac there."
      stop_here
      ;;
  esac
  if [ "$STATE" = missing ] || [ "$STATE" = active ]; then
    [ -f "$DATA/world/level.dat" ] || { fail "This Mac has a world" "None was found in its data folder."; stop_here; }
    pass "This Mac has a world"
  fi

  show ""
  show "  WHAT THIS TEST DOES"
  show "  It moves your REAL world to your second Mac. At the end this Mac cannot run it"
  show "  any more. The world stays on this Mac in a renamed folder, and in a backup."
  show ""
  show "    1. Look, and make an extra backup.            Nothing is given up."
  show "    2. Ask for the code of the new Mac and a sign. Nothing is given up."
  show "    3. Say what will happen, and ask once more.   Nothing is given up."
  show "    4. make move-out                              <-- this gives up the world"
  show "    5. Check that this Mac refuses to run it."
  show ""
  show "  You can stop before step 4 and play on here as before."
  ready "Go on?"

  if [ "$STATE" = missing ]; then
    title "The record of this Mac (make world-claim)"
    show "  Your setup is from before 0.1.1, so nothing says yet that this Mac runs the world."
    go world-claim
    [ "$RC" -eq 0 ] && [ "$(state)" = active ]
    check $? "This Mac has its record"
    [ "$(state)" = active ] || stop_here
    STATE=active
  fi

  title "The code of the new Mac"
  if [ "$STATE" != active ]; then
    code=$(attempt)
    pass "This move was started before; going on with it"
  else
    show "  On the NEW Mac run:  ./scripts/test-v0.1.1.sh --new-mac"
    show "  It shows a destination code of 16 characters."
    while :; do
      ask "The code:"
      code=$KEY
      [ "$(C=$code ask_code 'ws_valid_attempt "$C" && echo ok')" = ok ] && break
      show "  That is not a complete code. Please look again: 16 characters, 0-9 and a-f."
    done
    pass "The code is complete"
  fi
  progress "$code"
  [ -n "$(recall remote_login)" ] || remember remote_login "$(remote_login)"

  if [ "$STATE" = active ] && ! did backup; then
    title "An extra backup"
    go backup LABEL=pre-at14
    check "$RC" "A backup was made and checked before anything else"
    [ "$RC" -eq 0 ] || stop_here
    done_now backup
  fi

  if [ "$STATE" != handed-off ] || ! ls "$SETTINGS_DIR"/move/mcms-*.handoff >/dev/null 2>&1; then
    title "The sign"
    show "  The move proves that the right world arrived with a sign that you placed in it."
    show "  If there is none yet, start the server ('make up' in another Terminal window), join,"
    show "  place a sign, write a few words on it, and look at the block: F3 shows"
    show "  \"Targeted Block\" with three numbers."
    [ "$STATE" = active ] || show "  Give the same position and words as the first time."
    while :; do
      ask "The three numbers, for example 10 64 -3:"
      sign=$KEY
      [ "$(C=$sign ask_code 'ws_valid_sign "$C" && echo ok')" = ok ] && break
      show "  Three whole numbers with one space between them, please."
    done
    while :; do
      ask "Words that are on the sign:"
      text=$KEY
      [ "$(C=$text ask_code 'ws_valid_sign_text "$C" && echo ok')" = ok ] && break
      show "  A few plain words, please."
    done

    if [ "$STATE" = active ]; then
      title "What will happen"
      go move-out TO="$code" SIGN="$sign" SIGN_TEXT="$text" DRY_RUN=1
      [ "$RC" -eq 0 ] && says 'Dry run: nothing was changed' && [ "$(state)" = active ]
      check $? "make move-out DRY_RUN=1 finds no problem and changes nothing"
      [ "$RC" -eq 0 ] || stop_here
      show "  ==================================================================="
      show "  THE NEXT STEP GIVES UP YOUR REAL WORLD ON THIS MAC."
      show "  The server stops, and players cannot join until the new Mac runs it."
      show "  First the backup is proven. If that fails, nothing is given up."
      show "  Back out later: 'make move-abort' on the new Mac, then 'make move-cancel'"
      show "  here with its release file, as long as the new Mac has not finished."
      show "  ==================================================================="
      tries=0
      while :; do
        ask "Type \"move my world\" to go on, or q to stop:"
        [ "$KEY" != "move my world" ] || break
        tries=$((tries + 1))
        [ "$tries" -lt 3 ] || { show "  Nothing was given up."; stop_here; }
      done
    fi

    title "make move-out"
    go move-out TO="$code" SIGN="$sign" SIGN_TEXT="$text"
    if [ "$RC" -ne 0 ]; then
      fail "make move-out finishes" "See its message above."
      if [ "$(state)" = active ]; then
        show "  Nothing was given up. 'make up' starts your server again."
      else
        show "  This Mac is blocked until it is finished: run this test again."
      fi
      stop_here
    fi
    pass "make move-out finishes: the backup is proven, and the world is handed over"
  fi

  title "This Mac refuses to run the world"
  [ "$(state)" = handed-off ]
  check $? "Old Mac: the record says handed off"
  line=$(ls -d "$DATA".moved-*-"$code" 2>/dev/null)
  [ ! -d "$DATA" ] && [ -f "$line/world/level.dat" ]
  check $? "Old Mac: the data folder is renamed, not deleted"
  NAMES_FILE="$line/whitelist.json"
  [ -n "$(recall moved_sum)" ] || remember moved_sum "$(tree_sum "$line")"
  [ -n "$(recall backup_sum)" ] || remember backup_sum "$(cat "$SETTINGS_DIR"/move/mcms-*-pre-move.tar.gz | shasum -a 256 | cut -c1-64)"
  refuses "Old Mac"
  older_release_refuses
  text=$(sed -n 's/.*"name": *"\([A-Za-z0-9_]*\)".*/\1/p' "$NAMES_FILE")
  line=0
  for tries in $text; do ! grep -qwF -- "$tries" "$SETTINGS_DIR"/move/*.handoff "$SETTINGS_DIR/world-state" || line=1; done
  check "$line" "Old Mac: the handoff file and the record hold no player name"

  title "Next"
  show "  Leave this Terminal window open: the new Mac needs what is below."
  quiet move-status
  printf '%s\n' "$OUT" | sed -n '/^Over the home network/,/^With AirDrop/p' | sed '$d'
  show "  1. Leave Remote Login OFF for now. The first check on the new Mac needs it off."
  show "  2. Go to the NEW Mac and go on there. It says when to turn Remote Login on."
  show "  3. When the new Mac is finished, run here:  ./scripts/test-v0.1.1.sh --old-mac-after"
  FINISHED=1
}

# ======================================================================================================
# The new Mac
# ======================================================================================================

# Stops the real make move-in at a chosen moment, as a power cut would: every
# process of it is killed. bash reads this file first (BASH_ENV), so no script of
# the release is changed for the test. Whatever happens, a run with this file never
# reaches the last step.
write_stopper() {
  cat >"$T/stopper" <<'EOT'
# $0 is not set yet at this point.
case "$(ps -o args= -p $$)" in *scripts/move-in.sh*) ;; *) return 0 ;; esac
at14_kill() { # with everything that this move-in started
  local all p
  all=$(pgrep -P $$)
  for p in $all; do all="$all $(pgrep -P "$p")"; done
  kill -9 $$
  kill -9 $all 2>/dev/null
}
at14_watch() {
  (
    trap - DEBUG
    case "$AT14_STOP" in
      mi_scp | mi_copy_local) until [ -s "$2" ]; do sleep 0.02; done ;;
      unpack_backup) until [ -n "$(find "$1" -type f 2>/dev/null | head -1)" ]; do sleep 0.02; done ;;
      mi_gate_world) until [ -n "$(docker ps -q --filter 'name=^mcms-restore-' 2>/dev/null)" ]; do sleep 0.2; done; sleep 3 ;;
    esac
    at14_kill
  ) >/dev/null 2>&1 &
}
AT14_ON=0
set -T
trap '[ "$AT14_STOP" != probe ] || kill -9 $$; case "${FUNCNAME[0]:-}" in mi_gate_complete | mi_place) kill -9 $$ ;; "$AT14_STOP") if [ "$AT14_ON" = 0 ]; then case "$AT14_STOP:${2:-}" in mi_scp:*.tar.gz.partial | mi_copy_local:*.tar.gz.partial | unpack_backup:* | mi_gate_world:*) AT14_ON=1; at14_watch "$@" ;; esac; fi ;; esac' DEBUG
EOT
}
# stopped_at FUNCTION ARGUMENTS...: make move-in, killed while FUNCTION runs.
stopped_at() {
  local where=$1
  shift
  export BASH_ENV="$T/stopper" AT14_STOP="$where"
  go move-in "$@"
  unset BASH_ENV AT14_STOP
}
# Does it work with the bash of this Mac? "help" changes nothing in any case.
stopper_works() {
  (BASH_ENV="$T/stopper" AT14_STOP=probe ./scripts/move-in.sh help >/dev/null 2>&1) 2>/dev/null
  [ $? -eq 137 ]
}

# After a failure, before the retry: what AT-14 asks for on this Mac.
before_retry() { # before_retry CASE [killed]
  if [ "${2:-}" != killed ]; then
    says 'STOPPED at "' && says "run the same 'make move-in' command again"
    check $? "$1: the message names the step and the retry"
  fi
  [ "$(state)" = setup-incomplete ] && no_world_here
  check $? "$1: there is no world in the data folder, and play is not allowed"
  refuses "$1"
  quiet move-status
  says 'make move-in'
  check $? "$1: make move-status names the retry"
}

ask_from() {
  [ -z "$FROM_VALUE" ] || return 0
  show ""
  show "  The old Mac shows a command: make move-in FROM=\"...\""
  while :; do
    ask "Type or paste what is between the quotes (it is not saved):"
    FROM_VALUE=$(printf '%s' "$KEY" | sed 's/^.*FROM=//; s/^"//; s/"$//')
    [[ "$FROM_VALUE" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*@[A-Za-z0-9][A-Za-z0-9.-]*(:[A-Za-z0-9._/@+\ -]+)?$ ]] && return 0
    show "  It looks like name@old-mac.local, sometimes with a folder behind it."
  done
}

files_in_store() { ls "$STORE"/mcms-*-pre-move.tar.gz.handoff 2>/dev/null | while IFS= read -r f; do
  [ "$(F=$f ask_code 'ws_read_handoff "$F" && ws_doc_get attempt')" = "$CODE" ] && printf '%s' "${f%.handoff}" && break
done; }

part_new() {
  local file f boot mark i
  write_stopper
  stopper_works || { fail "The test can stop make move-in at a chosen moment" "Without that, the failures cannot be made on purpose. Nothing was changed."; stop_here; }
  case "$STATE" in
    missing | setup-incomplete | placing | active) ;;
    handed-off | retired)
      fail "This is the new Mac" "This Mac handed a world over, so it is the old one. Use --old-mac or --old-mac-after here."
      stop_here
      ;;
    *) fail "This Mac can take a world" "Its record says: $STATE. Run 'make move-status'."; stop_here ;;
  esac
  if [ "$STATE" = active ] || [ "$STATE" = placing ]; then
    MEMO="$AT14/new"
    if ! did begin; then
      fail "This Mac has no world yet" "It runs a world of its own, and this test wants an empty Mac. Is this the old Mac? Use --old-mac there."
      stop_here
    fi
    CODE=$(recall code)
    if ! did verified; then
      skip "The failures on purpose" "The move was finished before this test came to all of them. The rehearsal covers them."
      for f in unreachable password case1 case3a case2 case3b verified restarted; do done_now "$f"; done
    fi
  elif ! no_world_here; then
    fail "This Mac has no world yet" "There is something in its data folder. This test wants an empty Mac."
    stop_here
  else
    quiet preflight
    if [ "$RC" -ne 0 ]; then
      printf '%s\n' "$OUT" | grep -A2 'FAIL'
      fail "make preflight passes on this Mac" "Fix what it says, then run this again."
      stop_here
    fi
    pass "make preflight passes on this Mac"

    title "Open the move (make move-prepare)"
    go move-prepare
    [ "$RC" -eq 0 ] && [ "$(state)" = setup-incomplete ]
    check $? "make move-prepare opens the move and shows a code"
    [ "$(state)" = setup-incomplete ] || stop_here
    CODE=$(attempt)
  fi
  progress "$CODE"

  if ! did begin; then
    refuses "New Mac, before the move"
    show ""
    show "  WHAT THIS TEST DOES"
    show "  It brings the world here, and on the way makes these failures happen on purpose:"
    show "  no connection, a wrong password, a stopped copy, a damaged copy, a stopped"
    show "  restore, and a restart of this Mac. After each one it checks that nobody can"
    show "  play here, and then goes on. It takes about 45 minutes. You type the password of"
    show "  the old Mac a few times."
    show ""
    show "  Now go to the OLD Mac and run:  ./scripts/test-v0.1.1.sh --old-mac"
    show "  The code for it:  $CODE"
    ready "When the old Mac is finished and says Next:"
    done_now begin
  fi

  if ! did unreachable; then
    title "The old Mac does not answer"
    show "  Remote Login on the old Mac must still be OFF."
    ask_from
    # Never past the last step, also if it is on.
    stopped_at mi_scp FROM="$FROM_VALUE"
    if says 'does not answer over the network'; then
      pass "Unreachable: make move-in stops with a clear message"
      before_retry "Unreachable"
      done_now unreachable
    else
      skip "Unreachable: make move-in stops with a clear message" "The old Mac answered. Turn Remote Login off there, then run this again."
      if yes_no "Remote Login was on there before this test, and must stay on?"; then done_now unreachable; else stop_here; fi
    fi
  fi

  if ! did password; then
    title "A wrong password"
    show "  Turn Remote Login ON now, on the OLD Mac: System Settings, General, Sharing."
    show "  Allow only your own user."
    ready "When it is on:"
    ask_from
    show "  Compare the fingerprint and type the sentence, as always. Then type a WRONG"
    show "  password, on purpose, each time it asks."
    stopped_at mi_scp FROM="$FROM_VALUE"
    if says 'did not accept the user or the password'; then
      pass "Wrong password: make move-in stops with a clear message"
      before_retry "Wrong password"
      done_now password
    else
      fail "Wrong password: make move-in stops with a clear message" "See its message above. Run this again to repeat the step."
      stop_here
    fi
  fi

  if ! did case1; then
    title "Case 1: the copy is interrupted"
    show "  From now on type the RIGHT password. The copy is stopped halfway, by this test."
    show "  If the old Mac does not answer at once after the wrong passwords, wait two minutes."
    ask_from
    stopped_at mi_scp FROM="$FROM_VALUE"
    if ls "$STORE"/mcms-*.tar.gz.partial >/dev/null 2>&1 && [ -z "$(files_in_store)" ]; then
      pass "Case 1: the copy was stopped halfway; only an unfinished file is here"
      before_retry "Case 1" killed
      done_now case1
    elif [ -n "$(files_in_store)" ]; then
      skip "Case 1: the copy was stopped halfway" "The copy was faster than the test. The rehearsal covers this case."
      done_now case1
    else
      fail "Case 1: the copy was stopped halfway" "It did not get that far. See the message above, then run this again."
      stop_here
    fi
  fi

  if ! did case3a; then
    title "Case 1, the retry. Case 3: the restore is interrupted while unpacking"
    show "  The same command again. This time the copy finishes, and the unpacking is stopped."
    if [ -n "$(files_in_store)" ]; then stopped_at unpack_backup; else
      ask_from
      stopped_at unpack_backup FROM="$FROM_VALUE"
    fi
    if [ -z "$(files_in_store)" ]; then
      fail "Case 1: the same command brings all three files here" "See the message above, then run this again."
      stop_here
    fi
    pass "Case 1: the same command brings all three files here"
    [ -z "$(ls "$STORE" | grep 'partial$')" ]
    check $? "Case 1: no unfinished file is left"
    if [ -d "$DATA.incoming-$CODE" ]; then
      pass "Case 3: stopped while unpacking; an unfinished copy waits under another name"
      before_retry "Case 3" killed
      done_now case3a
    else
      fail "Case 3: stopped while unpacking" "See the message above, then run this again."
      stop_here
    fi
    show "  The files are here now. Turn Remote Login OFF again on the OLD Mac, unless it"
    show "  was on before this test."
    ready "When that is done:"
  fi

  if ! did case2; then
    title "Case 2: the backup is corrupted"
    file=$(files_in_store)
    f=$(basename "${file:-x}")
    if [ -n "$file" ]; then
      # The good files wait outside the backup folder; damaged copies take their place
      # as "the drive".
      rm -rf "${AT14:?}/good" "${AT14:?}/damaged"
      mkdir -p "$AT14/good" "$AT14/damaged"
      if cp "$file" "$file.sha256" "$file.handoff" "$AT14/good/" && cmp -s "$file" "$AT14/good/$f"; then
        rm -f "${file:?}" "${file:?}.sha256" "${file:?}.handoff"
      else
        fail "The files could be copied for this test" "Is the disk full?"
        stop_here
      fi
    fi
    file=$(ls "$AT14"/good/mcms-*.tar.gz 2>/dev/null | head -1)
    [ -n "$file" ] || { fail "The files of the move are here" "Remove tmp/at14/new, then run this again."; stop_here; }
    f=$(basename "$file")
    mkdir -p "$AT14/damaged" && cp "$file" "$file.sha256" "$file.handoff" "$AT14/damaged/"
    perl -e 'open(my $h, "+<", $ARGV[0]) or exit 1; binmode $h; seek($h, 5000, 0); read($h, my $b, 1); seek($h, 5000, 0); print $h chr(ord($b) ^ 1)' "$AT14/damaged/$f"
    show "  One byte of a copy was changed. The good files are kept."
    stopped_at mi_gate_complete BACKUP="$AT14/damaged/$f"
    says 'does not match the handoff file'
    check $? "Case 2: a copy with one changed byte is refused"
    before_retry "Case 2"
    (cd "$AT14/damaged" && shasum -a 256 "$f" >"$f.sha256")
    show "  The same, with a checksum file that was made for the damaged copy."
    stopped_at mi_gate_complete BACKUP="$AT14/damaged/$f"
    says 'does not match the handoff file'
    check $? "Case 2: a checksum file made for the damaged copy does not help"
    before_retry "Case 2, second copy"
    rm -rf "${AT14:?}/damaged"
    done_now case2
  fi

  if ! did case3b; then
    title "Case 2, the retry with the good file. Case 3: stopped while the test server runs"
    show "  This takes a few minutes. The test stops it by itself."
    file=$(ls "$AT14"/good/mcms-*.tar.gz 2>/dev/null | head -1)
    if [ -n "$(files_in_store)" ]; then stopped_at mi_gate_world; else stopped_at mi_gate_world BACKUP="$file"; fi
    [ -n "$(files_in_store)" ]
    check $? "Case 2: the good file is accepted"
    if [ -n "$(docker ps -a -q --filter 'name=^mcms-restore-')" ]; then
      pass "Case 3: stopped while the isolated test server ran"
      [ -z "$(docker ps --filter 'name=^mcms-restore-' --format '{{.Ports}}' | grep -- '->')" ]
      check $? "Case 3: nobody can join that test server: it has no port"
      before_retry "Case 3, second stop" killed
      done_now case3b
    else
      fail "Case 3: stopped while the isolated test server ran" "See the message above, then run this again."
      stop_here
    fi
  fi

  if ! did verified; then
    title "Case 3, the retry. Case 4: stop after every check, before the last step"
    show "  Now every check passes. The test stops it just before the world is put in place."
    stopped_at mi_gate_complete
    if [ "$(state)" != setup-incomplete ] || ! says 'Another Mac gave this world up, for the code of this Mac'; then
      fail "Case 4: every check passed, and the last step was not reached" "See the message above, then run this again."
      stop_here
    fi
    pass "Case 4: every check passed, and the last step was not reached"
    says 'PASS  Sign at '
    check $? "Gate 3: your sign is in the world, read in the isolated test server"
    says 'The allowlist and the operators match the old Mac'
    check $? "Gate 3: the allowlist and the operators match the old Mac"
    says 'Running versions match'
    check $? "Gate 3: the running versions match"
    says 'mcms-restore\|interrupted run left behind' || [ -z "$(docker ps -a -q --filter 'name=^mcms-restore-')" ]
    check $? "Case 3: the test server that was left over is gone"
    before_retry "Case 4, before the restart" killed
    remember boot "$(sysctl -n kern.boottime | sed 's/.*{ sec = \([0-9]*\).*/\1/')"
    done_now verified
  fi

  if ! did restarted; then
    title "Case 4: restart this Mac"
    boot=$(sysctl -n kern.boottime | sed 's/.*{ sec = \([0-9]*\).*/\1/')
    if [ "$boot" = "$(recall boot)" ]; then
      show "  Please restart this Mac now: Apple menu, Restart. Sign in, and wait until Docker"
      show "  Desktop has started. Then run the same command again:"
      show ""
      show "    ./scripts/test-v0.1.1.sh --new-mac"
      STOP_NOTE="This is a planned stop. Everything so far is kept."
      stop_here
    fi
    pass "Case 4: this Mac was restarted"
    before_retry "Case 4, after the restart" killed
    done_now restarted
  fi

  if [ "$(state)" != active ]; then
    title "Case 4, the retry: finish the move (make move-in)"
    go move-in
    if [ "$RC" -ne 0 ] || [ "$(state)" != active ]; then
      fail "The move is complete: all five gates passed" "See the message above, then run this again."
      stop_here
    fi
  fi
  if ! did complete; then
    [ "$(attempt)" = none ] && [ -f "$DATA/world/level.dat" ] && [ ! -e "$DATA.incoming-$CODE" ]
    check $? "The move is complete: all five gates passed"
    quiet move-abort
    [ "$RC" -ne 0 ] && says 'no release file is written' && [ ! -e "$STORE/mcms-$CODE.release" ]
    check $? "After the move this Mac refuses to write a release file"
    done_now complete
  fi
  NAMES_FILE="$DATA/whitelist.json"

  title "Start the server (make up)"
  go up
  check "$RC" "The server starts on this Mac"
  [ "$RC" -eq 0 ] || stop_here
  f=$(lsof -nP -iTCP:"$PORT" -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n//p')
  [ -n "$f" ] && ! printf '%s\n' "$f" | grep -qv -e "^127\.0\.0\.1:$PORT\$" -e "^\[::1\]:$PORT\$" && ! listens 25575
  check $? "The game port is open on this Mac only, and the console port is closed"
  go backup LABEL=post-move
  check "$RC" "This Mac makes its own backup of the world"
  go health
  check "$RC" "make health finds no problem"

  title "Join once (AT-15)"
  show "  The game must be installed on this Mac: until 0.2.0 only the Mac that runs the"
  show "  server can join. Use the $MC installation in the launcher."
  show ""
  show "  1. Multiplayer, Add Server, address: localhost$([ "$PORT" = 25565 ] || printf ':%s' "$PORT")"
  show "  2. Join, walk to your sign, and read it. Then come back here."
  mark=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  ready "When you are in the game:"
  i=0
  until docker logs --since "$mark" "$CONTAINER" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' | grep -Eq '\]: (System chat: )?[A-Za-z0-9_]{3,16}( \(formerly known as [^)]*\))? joined the game'; do
    i=$((i + 1))
    [ "$i" -lt 5 ] || break
    sleep 2
  done
  if [ "$i" -lt 5 ]; then
    pass "AT-15: your account joins on the new Mac (server log)"
    if yes_no "Is it your world, with your sign and its words?"; then
      pass "AT-15: it is your world, with the sign (reported by the operator)"
    else
      fail "AT-15: it is your world, with the sign (reported by the operator)"
    fi
  else
    skip "AT-15: your account joins on the new Mac (server log)" "Nobody joined yet. Run this again when the game is ready."
  fi

  title "Clean up"
  rm -rf "${AT14:?}/good" "${AT14:?}/damaged"
  [ ! -e "$AT14/good" ]
  check $? "The test's own copies of the move files are deleted"
  show ""
  show "  Your world lives on this Mac now. Two things to do later:"
  show "    - make backup-schedule    here, for automatic backups"
  show "    - ./scripts/test-v0.1.1.sh --old-mac-after    on the OLD Mac"
  show "  To get one table for both Macs, copy the results file of this run (named at the"
  show "  very end) into tmp/test-results/ on the old Mac, for example with AirDrop."
  FINISHED=1
}

# ======================================================================================================
# The old Mac, afterwards
# ======================================================================================================

part_after() {
  local moved dev f code
  if [ "$STATE" != handed-off ]; then
    fail "This Mac handed its world over" "Its record says: $STATE. Run --old-mac first, on the Mac that had the world."
    stop_here
  fi
  code=$(attempt)
  progress "$code"
  # Its own checks, next to those of --old-mac.
  CHECKS="$AT14/after.checks"
  : >"$CHECKS"
  pass "This Mac handed its world over"
  yes_no "Is --new-mac finished on the other Mac, and does your world run there?" ||
    { show "  Finish it there first. This part only looks at this Mac, and makes a new test world."; stop_here; }

  title "This Mac still refuses"
  moved=$(ls -d "$DATA".moved-*-"$code" 2>/dev/null)
  NAMES_FILE="$moved/whitelist.json"
  refuses "Old Mac, after the move"
  older_release_refuses
  if [ -n "$(recall moved_sum)" ]; then
    [ "$(tree_sum "$moved")" = "$(recall moved_sum)" ]
    check $? "Old Mac, after the move: the renamed folder is unchanged"
    [ "$(cat "$SETTINGS_DIR"/move/mcms-*-pre-move.tar.gz 2>/dev/null | shasum -a 256 | cut -c1-64)" = "$(recall backup_sum)" ]
    check $? "Old Mac, after the move: the source backup is unchanged"
  else
    skip "Old Mac, after the move: the renamed folder and the source backup are unchanged" "--old-mac did not run in this checkout, so there is nothing to compare with."
  fi

  title "Remote Login"
  f=$(recall remote_login)
  while [ "${f:-off}" = off ] && [ "$(remote_login)" = on ]; do
    show "  Remote Login is still on, and it was off before the test."
    ask "Turn it off (System Settings, General, Sharing), then press Return, or type k to keep it on:"
    [ "$KEY" != k ] || break
  done
  [ "$(remote_login)" = "${f:-off}" ]
  check $? "Remote Login is as it was before the move"

  title "A separate development world on this Mac"
  dev="${AT14_DEV_FOLDER:-$HOME/minecraft-dev-settings}"
  show "  The last check makes a new, disposable world on this Mac, with a settings folder"
  show "  of its own:  $dev"
  show "  Your moved world stays retired. You can keep the new world for development, or"
  show "  delete that folder later."
  if [ -e "$dev" ] && [ ! -e "$dev/.at14" ]; then
    skip "A development world runs next to the retired one" "That folder exists already, and this test did not make it. Move it away, then run this again."
    FINISHED=1
    return
  fi
  yes_no "Make it now?" || { skip "A development world runs next to the retired one" "The operator did not want it."; FINISHED=1; return; }
  # Outside the test, "export MC_CONFIG_DIR=<folder>" does the same.
  mkdir -p "$dev/backups" && : >"$dev/.at14"
  export MC_CONFIG_DIR="$dev"
  go settings
  if ! grep -q "^MC_DATA_DIR=$dev/data\$" "$dev/.env" 2>/dev/null; then
    f=FALSE
    if yes_no "Do you accept the Minecraft EULA (https://aka.ms/MinecraftEULA) for this world too?"; then f=TRUE; fi
    sed -i '' -e "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$dev/data|" -e "s|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=$dev/backups|" \
      -e "s|^MC_HEAP_SIZE=.*|MC_HEAP_SIZE=2G|" -e "s|^MINECRAFT_EULA=.*|MINECRAFT_EULA=$f|" "$dev/.env"
  fi
  quiet profile
  [ ! -f "$dev/site-profile.md" ] || sed -i '' 's/^| *Mac role *|.*|$/| Mac role | development |/' "$dev/site-profile.md"
  show "  When it asks, type: new world"
  go data-init
  [ "$RC" -eq 0 ] && [ -f "$dev/data/world/level.dat" ]
  check $? "Development world: make data-init makes it"
  go up
  check "$RC" "Development world: the server starts"
  quiet stop
  check "$RC" "Development world: the server stops cleanly"
  quiet restore BACKUP="$(ls "$SETTINGS_DIR"/move/mcms-*-pre-move.tar.gz | tail -1)"
  [ "$RC" -ne 0 ] && says 'another world|other world'
  check $? "Development world: it refuses the backup of the moved world"
  unset MC_CONFIG_DIR
  [ -z "$REAL_CONFIG" ] || export MC_CONFIG_DIR="$REAL_CONFIG"
  # The container of the development world, so that this Mac is as it was.
  for f in $(containers); do docker rm "$f" >/dev/null 2>&1; done
  [ "$(state)" = handed-off ] && (. scripts/server.sh && ws_is_marker "$DATA") 2>/dev/null
  check $? "Development world: the moved world stays retired on this Mac"
  show ""
  show "  To use the development world later, in a Terminal window:"
  show "    export MC_CONFIG_DIR=\"$dev\""
  FINISHED=1
}

REAL_CONFIG=${MC_CONFIG_DIR:-}
"part_$PART"

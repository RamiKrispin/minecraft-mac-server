#!/bin/bash
# Runs every v0.1.0 test and the existing suites with one command, also before
# the wave A branches are merged.
#
# Usage:
#   scripts/test-v0.1.0-all.sh                everything; asks once, at the
#                                             start, before stopping your server
#   scripts/test-v0.1.0-all.sh --stop-server  everything, without the question
#   scripts/test-v0.1.0-all.sh --no-boot      your server keeps running; the
#                                             parts that boot a server are left out
#   add --ask-account (not with --no-boot) to type a real Java account name for
#   the optional lookup at Mojang. The name is never saved.
#
# Parts, in order:
#   merge        would the wave A branches merge without conflicts? Nothing is
#                merged, and nothing is written to the repository
#   docs         scripts/test-docs.sh         (milestone/v0.1.0/docs)
#   settings-folder  scripts/test-settings.sh: ~/.config, the migration, and no
#                personal data in the tracked files
#   players      scripts/test-players.sh      (milestone/v0.1.0/players); boots a
#                throwaway server on another port, not with --no-boot
#   gate-health  scripts/test-gate-health.sh  (milestone/v0.1.0/gate-health):
#                make health, the start gate, Compose, preflight, and the
#                no-server parts of backup, restore, and schedule. It also runs
#                make health on your real server, read-only
#   settings     scripts/test-all.sh, your real settings and server (read-only)
#   (your server stops here, unless --no-boot)
#   suites       scripts/test-all.sh: preflight-compose, v0.0.2, restore, backup,
#                schedule. With --no-boot only preflight-compose and schedule,
#                because gate-health already ran the no-server parts of the rest
#   persistence  scripts/test-persistence.sh (AT-02): the world survives a new
#                container. Not with --no-boot
#   rollback     scripts/test-rollback.sh: a newer Paper build and the way back.
#                Not with --no-boot. Needs the internet
#   (your server starts again here)
#
# Where a part runs: in this checkout once its branch is merged here, before that
# in the Git worktree of its branch. Neither found is a FAIL. settings and suites
# run where gate-health runs, because it has the changed start gate and VERSION.
#
# Your server: only this script stops it ("make stop" in the main checkout), once,
# and only with your OK. It starts it again ("make up") at the end, also after a
# failure or Control-C, and checks that it is healthy. If the script is ended with
# "kill", the start waits until the suite that is running has finished; "kill -9"
# or a power loss cannot be caught: run "make up" yourself then.
# Your world is never touched: every suite uses its own copies.
#
# Results: tmp/test-results/v0.1.0-all-<time>.txt, and the full log of each suite
# in tmp/test-results/v0.1.0-all-<time>/ (ignored by Git).
# Result: PASS or INCOMPLETE (nothing failed, but something did not run): exit 0.
# FAIL: exit 1. Usage error: exit 2. Control-C: exit 130.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

usage() { sed -n '5,13p' "$0" | sed 's/^# \{0,1\}//'; }

STOP_SERVER=ask
BOOT=1
ASK_ACCOUNT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --stop-server) STOP_SERVER=yes ;;
    --no-boot) BOOT=0 ;;
    --ask-account) ASK_ACCOUNT=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "error: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
if [ "$BOOT" -eq 0 ] && { [ "$STOP_SERVER" = yes ] || [ "$ASK_ACCOUNT" -eq 1 ]; }; then
  echo "error: --no-boot cannot be combined with --stop-server or --ask-account" >&2
  exit 2
fi
if [ "$ASK_ACCOUNT" -eq 1 ] && ! [ -t 0 ]; then
  echo "error: --ask-account needs a terminal to type the name in" >&2
  exit 2
fi

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 2
cd "$ROOT" || exit 2
# The main checkout is the first entry. Its .env is the one your server uses.
MAIN=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
[ -n "$MAIN" ] && [ -d "$MAIN" ] || MAIN=$ROOT
CONTAINER=minecraft-mac-server-minecraft-1
WAVE_A="docs players gate-health"

# Settings in your shell would change what is tested, or stop make up.
unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES DRY_RUN UP_TIMEOUT LABEL BACKUP NAME MAKEFLAGS MFLAGS MAKEOVERRIDES

RUN="v0.1.0-all-$(date '+%Y%m%d-%H%M%S')"
RESULT_REL="tmp/test-results/$RUN.txt"
RESULT="$ROOT/$RESULT_REL"
LOGS="$ROOT/tmp/test-results/$RUN"
if ! git check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 2
fi
mkdir -p "$LOGS" || exit 2
T=$(mktemp -d "$ROOT/tmp/v0.1.0-all.XXXXXX") || exit 2
: >"$RESULT"

FAILS=0          # failed parts and failed steps of this script
UNEXPECTED=0     # skipped checks that should have run
EXPECTED=0
WARNINGS=0
TOTAL_PASS=0 TOTAL_FAIL=0 TOTAL_SKIP=0
TABLE=""

say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
note() { say "        $1"; }
warn() { WARNINGS=$((WARNINGS + 1)); say "  WARN  $1"; }
row() { # row STATUS PART DETAIL
  TABLE="$TABLE$(printf '  %-5s %-15s %s' "$1" "$2" "$3")
"
}
rel() {
  case "$1" in
    "$MAIN") printf 'main checkout' ;;
    "$MAIN"/*) printf '%s' "${1#"$MAIN"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}
at_commit() { printf '%s at %s' "$(git -C "$1" rev-parse --abbrev-ref HEAD 2>/dev/null)" "$(git -C "$1" rev-parse --short HEAD 2>/dev/null)"; }

# --- Your server ------------------------------------------------------------------

server_running() { [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = true ]; }
server_healthy() { [ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER" 2>/dev/null)" = healthy ]; }
server_state() { docker inspect -f '{{.Id}} {{.State.Status}} {{.State.StartedAt}}' "$CONTAINER" 2>/dev/null || echo none; }

MUST_START=0
traps_on() {
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}
# Control-C in the middle of make stop or make up would leave the server in an
# unknown state, so it is ignored for that moment (make inherits this).
traps_off() { trap '' INT TERM HUP; }

stop_server() {
  say ""
  say "=== Stopping your server (make stop in the main checkout)"
  note "Control-C does nothing until this step is done."
  traps_off
  MUST_START=1
  if (cd "$MAIN" && make -s stop) </dev/null >"$LOGS/make-stop.log" 2>&1 && ! server_running; then
    say "  PASS  your server is stopped; it starts again at the end"
    traps_on
    return 0
  fi
  FAILS=$((FAILS + 1))
  say "  FAIL  make stop did not work: see $(rel "$LOGS/make-stop.log")"
  row FAIL "make stop" "your server could not be stopped; the boot parts did not run"
  traps_on
  return 1
}

start_server() { # does nothing unless this script stopped the server
  [ "$MUST_START" -eq 1 ] || return 0
  traps_off
  MUST_START=0
  say ""
  say "=== Starting your server again (make up in the main checkout)"
  note "Usually a minute or two. Please wait: Control-C does nothing now."
  # make up on a server that still runs only checks it.
  (cd "$MAIN" && make -s up) </dev/null >"$LOGS/make-up.log" 2>&1
  local rc=$?
  if [ "$rc" -eq 0 ] && server_healthy; then
    say "  PASS  your server is running and healthy"
    row PASS "server" "started again and healthy"
  else
    FAILS=$((FAILS + 1))
    say "  FAIL  your server is not back (make up: exit $rc): see $(rel "$LOGS/make-up.log")"
    note "Run make up in the main checkout yourself."
    row FAIL "server" "NOT running and healthy: run make up in the main checkout"
  fi
}

FINISHED=0
on_exit() {
  local rc=$?
  traps_off
  [ "$FINISHED" -eq 1 ] || { say ""; say "Interrupted before the end."; }
  start_server
  rm -rf "${T:?}"
  if [ "$FINISHED" -ne 1 ]; then
    say ""
    say "Result: INTERRUPTED (exit $rc)"
    say "Saved: $(rel "$RESULT")"
  fi
  exit "$rc"
}
trap on_exit EXIT
traps_on

# --- Where a part runs --------------------------------------------------------------

branch_of() { printf 'milestone/v0.1.0/%s' "$1"; }
# The file that shows a branch is merged here. test-docs.sh itself is older than
# the docs branch, so docs is recognized by the page it adds.
marker_of() {
  case "$1" in
    docs) echo docs/10-maintenance.md ;;
    players) echo scripts/test-players.sh ;;
    gate-health) echo scripts/test-gate-health.sh ;;
  esac
}
worktree_of() { # worktree_of BRANCH: prints its folder
  local path="" line
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) path=${line#worktree } ;;
      "branch refs/heads/$1")
        [ -d "$path" ] || return 1
        printf '%s' "$path"
        return 0
        ;;
    esac
  done <<LIST
$(git worktree list --porcelain 2>/dev/null)
LIST
  return 1
}
dir_of() { # dir_of NAME: prints the checkout that part NAME runs in
  if [ -e "$ROOT/$(marker_of "$1")" ]; then printf '%s' "$ROOT"; else worktree_of "$(branch_of "$1")"; fi
}

# --- Run one suite --------------------------------------------------------------------

# Is this skipped check one that has to be skipped in this run?
expected_skip() { # expected_skip PART TEXT
  case "$2" in
    *shellcheck*) return 0 ;;
    *"code has not merged here yet"*) return 0 ;;
  esac
  case "$1:$2" in
    # Run without a server here, and in full in "suites" (without --no-boot).
    gate-health:*"lifecycle: nothing failed"* | gate-health:*"backup: nothing failed"* | \
      gate-health:*"restore: nothing failed"* | gate-health:*"backup-schedule: nothing failed"* | \
      gate-health:*"Start failure path"* | gate-health:*"Backups of a running server"* | \
      gate-health:*"Load a backup in a separate server"* | gate-health:*"Real launchd checks"* | \
      gate-health:*"A test server booted through the new gate"*) return 0 ;;
    players:*"The commands against a real server"*) [ "$BOOT" -eq 0 ] ;;
    *) return 1 ;;
  esac
}

# run_part PART OWNER SCRIPT [ARG...]: OWNER is the wave A branch it belongs to.
run_part() {
  local part=$1 owner=$2 script=$3 dir log rc start secs counts p=0 f=0 s=0 status detail line sub unexpected=0
  shift 3
  say ""
  dir=$(dir_of "$owner")
  if [ -z "$dir" ] || [ ! -x "$dir/scripts/$script" ]; then
    FAILS=$((FAILS + 1))
    say "=== $part"
    say "  FAIL  scripts/$script was not found, in this checkout or in a worktree of $(branch_of "$owner")"
    row FAIL "$part" "script or worktree not found"
    return
  fi
  log="$LOGS/$part.log"
  say "=== $part: scripts/$script${*:+ $*}"
  note "in $(rel "$dir"), $(at_commit "$dir")"
  note "running, full output in $(rel "$log") ..."
  start=$SECONDS
  if [ "$part" = players ] && [ "$ASK_ACCOUNT" -eq 1 ]; then
    # The suite reads the name from the terminal itself; this script never
    # sees it. Its prompt goes to the log, so ask here.
    printf '        Type a real Java account name and press Return (not saved): '
    (cd "$dir" && "./scripts/$script" "$@") >"$log" 2>&1
    rc=$?
    # If the suite did not ask, the typed name must not reach your shell.
    while IFS= read -r -t 1 line; do :; done
    line=""
  else
    (cd "$dir" && "./scripts/$script" "$@") </dev/null >"$log" 2>&1
    rc=$?
  fi
  secs=$((SECONDS - start))

  # Some suites keep a log per sub-suite in their own checkout: copy those too.
  sub=$(grep -Eo '(gate-health|test-all)-[0-9]{8}-[0-9]{6}' "$log" | tail -1)
  if [ -n "$sub" ] && [ -d "$dir/tmp/test-results/$sub" ]; then
    mkdir -p "$LOGS/$part" && cp "$dir/tmp/test-results/$sub"/*.log "$LOGS/$part/" 2>/dev/null
  fi

  counts=$(grep -Eo '[0-9]+ passed, [0-9]+ failed, [0-9]+ skipped' "$log" | tail -1)
  if [ -n "$counts" ]; then
    # shellcheck disable=SC2086
    set -- $counts
    p=$1 f=$3 s=$5
  fi
  TOTAL_PASS=$((TOTAL_PASS + p)) TOTAL_FAIL=$((TOTAL_FAIL + f)) TOTAL_SKIP=$((TOTAL_SKIP + s))

  # The failed and skipped checks, each with its line of explanation.
  awk '
    /^[ \t]*(FAIL|SKIP)[ \t]/ { sub(/^[ \t]*/, ""); print; more = 1; next }
    more && /^      / && !/^[ \t]*(PASS|WARN|===)/ { sub(/^[ \t]*/, ""); print "      " $0 }
    { more = 0 }' "$log" | sed "s|${HOME:-/nonexistent}|~|g" >"$T/lines"
  while IFS= read -r line; do
    case "$line" in
      "SKIP "*)
        if expected_skip "$part" "$line"; then
          EXPECTED=$((EXPECTED + 1))
          say "  SKIP  (expected) ${line#SKIP  }"
        else
          UNEXPECTED=$((UNEXPECTED + 1))
          unexpected=$((unexpected + 1))
          say "  SKIP  (NOT expected) ${line#SKIP  }"
        fi
        ;;
      "FAIL "*) say "  $line" ;;
      *) say "  $line" ;;
    esac
  done <"$T/lines"

  if [ -z "$counts" ]; then
    status=FAIL detail="ended without a summary (exit $rc)"
  elif [ "$f" -gt 0 ]; then
    status=FAIL detail="$counts"
  elif [ "$rc" -ne 0 ] && ! grep -Eq '^Result: (INCOMPLETE|SKIP)' "$log"; then
    status=FAIL detail="$counts, but exit $rc"
  else
    status=PASS detail="$counts"
    # A suite that could not run at all has not passed.
    [ "$p" -gt 0 ] || status=SKIP
    [ "$unexpected" -eq 0 ] || status=SKIP
  fi
  [ "$status" != FAIL ] || FAILS=$((FAILS + 1))
  if [ "$status" = SKIP ] && [ "$unexpected" -eq 0 ]; then UNEXPECTED=$((UNEXPECTED + 1)); fi
  say "  $status  $part: $detail (${secs}s)"
  row "$status" "$part" "$detail (${secs}s)"
}

# --- Would the branches merge? ----------------------------------------------------------

# Merges in memory, one branch after the other as wave C will. New objects go to a
# temporary folder, so the repository is not changed.
check_merge() {
  local cur tree out rc name branch merged="" todo=""
  say ""
  say "=== merge: do the wave A branches merge without conflicts? (nothing is merged)"
  for name in $WAVE_A; do
    branch=$(branch_of "$name")
    if ! git rev-parse -q --verify "refs/heads/$branch" >/dev/null; then
      if [ -e "$ROOT/$(marker_of "$name")" ]; then
        merged="$merged $name"
      else
        FAILS=$((FAILS + 1))
        say "  FAIL  branch $branch does not exist, and its work is not in this checkout"
        row FAIL merge "branch $branch not found"
        return
      fi
    elif git merge-base --is-ancestor "refs/heads/$branch" HEAD; then
      merged="$merged $name"
    else
      todo="$todo $branch"
    fi
  done
  [ -z "$merged" ] || note "already merged here:$merged"
  if [ -z "$todo" ]; then
    say "  PASS  every wave A branch is already merged here"
    row PASS merge "every wave A branch is already merged here"
    return
  fi
  if ! git merge-tree --write-tree HEAD HEAD >/dev/null 2>&1; then
    UNEXPECTED=$((UNEXPECTED + 1))
    say "  SKIP  this git is too old for the check (it needs 2.38 or newer)"
    row SKIP merge "git is older than 2.38"
    return
  fi
  if git rev-parse -q --verify refs/heads/dev/v0.1.0 >/dev/null &&
    ! git merge-base --is-ancestor refs/heads/dev/v0.1.0 HEAD; then
    todo=" dev/v0.1.0$todo"
  fi
  mkdir -p "$T/objects"
  cur=$(git rev-parse HEAD)
  note "starting from $(at_commit "$ROOT")"
  for branch in $todo; do
    out=$(scratch_git merge-tree --write-tree --name-only "$cur" "refs/heads/$branch" 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ]; then
      FAILS=$((FAILS + 1))
      if [ "$rc" -eq 1 ]; then
        out=$(printf '%s\n' "$out" | sed -n '2,/^$/p' | sed '/^$/d' | sort -u | tr '\n' ' ')
        say "  FAIL  $branch conflicts in: $out"
        row FAIL merge "$branch conflicts in: $out"
      else
        say "  FAIL  git could not try the merge of $branch (exit $rc)"
        row FAIL merge "git could not try the merge of $branch"
      fi
      return
    fi
    tree=$(printf '%s\n' "$out" | head -1)
    cur=$(scratch_git commit-tree "$tree" -p "$cur" -p "refs/heads/$branch" -m "trial merge") || {
      FAILS=$((FAILS + 1))
      say "  FAIL  git could not continue after $branch"
      row FAIL merge "git could not continue after $branch"
      return
    }
    say "  PASS  $branch ($(git rev-parse --short "refs/heads/$branch"))"
  done
  row PASS merge "no conflicts, merged one after the other"
}
scratch_git() {
  GIT_OBJECT_DIRECTORY="$T/objects" \
    GIT_ALTERNATE_OBJECT_DIRECTORIES="$(git rev-parse --path-format=absolute --git-common-dir)/objects" \
    GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@localhost \
    GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@localhost git "$@"
}

# --- Run ---------------------------------------------------------------------------------

BEGIN=$SECONDS
say "All v0.1.0 tests, $(date '+%Y-%m-%d %H:%M %Z')"
say "This script: $(at_commit "$ROOT")"
SEEN=""
for name in $WAVE_A; do
  dir=$(dir_of "$name") || dir=""
  if [ -z "$dir" ]; then
    say "  $name: NOT FOUND ($(branch_of "$name"))"
    continue
  fi
  say "$(printf '  %-12s %s (%s)' "$name" "$(at_commit "$dir")" "$(rel "$dir")")"
  if [ "$dir" = "$ROOT" ] && git rev-parse -q --verify "refs/heads/$(branch_of "$name")" >/dev/null &&
    ! git merge-base --is-ancestor "refs/heads/$(branch_of "$name")" HEAD; then
    warn "$(branch_of "$name") has commits that are not merged here; this checkout is tested"
  fi
  case "$SEEN" in *"|$dir|"*) continue ;; esac
  SEEN="$SEEN|$dir|"
  n=$(git -C "$dir" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
  [ "$n" -eq 0 ] || warn "$(rel "$dir") has $n uncommitted file(s): the results are not only about the commit"
done

RUNNING=0
if ! docker info >/dev/null 2>&1; then
  warn "Docker Desktop is not running: most parts will be skipped"
elif server_running; then
  RUNNING=1
fi

# The one question, asked now so that you can leave afterwards.
if [ "$BOOT" -eq 1 ] && [ "$RUNNING" -eq 1 ] && [ "$STOP_SERVER" = ask ]; then
  answer=n
  say ""
  if [ -t 0 ]; then
    say "Your server is running. Part of the tests needs it stopped for several minutes."
    printf 'May I stop it when needed, and start it again at the end? [y/N] '
    IFS= read -r answer || answer=n
  else
    say "Your server is running, and there is no terminal to ask in."
  fi
  case "$answer" in
    y | Y | yes | YES) STOP_SERVER=yes ;;
    *) BOOT=0 ASK_ACCOUNT=0 ;;
  esac
fi
if [ "$BOOT" -eq 0 ]; then
  say "Mode: no boot tests. Your server is not stopped."
elif [ "$RUNNING" -eq 1 ]; then
  say "Mode: everything. Your server is stopped before the last part and started again after it."
else
  say "Mode: everything. Your server is not running, so it is neither stopped nor started."
fi
BEFORE=$(server_state)

check_merge
run_part docs docs test-docs.sh
run_part settings-folder gate-health test-settings.sh
if [ "$BOOT" -eq 1 ]; then
  run_part players players test-players.sh
else
  run_part players players test-players.sh --no-boot
fi
run_part gate-health gate-health test-gate-health.sh
run_part settings gate-health test-all.sh --no-boot --only settings

if [ "$RUNNING" -eq 1 ]; then
  say ""
  if [ "$(server_state)" = "$BEFORE" ]; then
    say "  PASS  your server kept running through every part so far"
  else
    FAILS=$((FAILS + 1))
    say "  FAIL  your server was stopped or restarted during the parts above, not by this script"
    row FAIL server "stopped or restarted during the tests"
  fi
fi
if [ "$BOOT" -eq 1 ] && server_running; then
  stop_server || BOOT=0
fi
if [ "$BOOT" -eq 1 ]; then
  run_part suites gate-health test-all.sh --only preflight-compose,v0.0.2,restore,backup,schedule
  run_part persistence gate-health test-persistence.sh
  run_part rollback gate-health test-rollback.sh
else
  run_part suites gate-health test-all.sh --no-boot --only preflight-compose,schedule
fi
if [ "$MUST_START" -eq 1 ]; then
  start_server
elif [ "$RUNNING" -eq 1 ]; then
  if [ "$(server_state)" = "$BEFORE" ] && server_healthy; then
    say ""
    say "  PASS  your server was never stopped, and it is healthy"
    row PASS server "never stopped, healthy"
  else
    FAILS=$((FAILS + 1))
    say ""
    say "  FAIL  your server is not as it was before the tests, or it is not healthy"
    row FAIL server "not as before the tests, or not healthy"
  fi
fi
traps_on

# --- Summary -------------------------------------------------------------------------------

FINISHED=1
say ""
say "=== Summary"
printf '%s' "$TABLE" | tee -a "$RESULT"
say ""
say "Checks: $TOTAL_PASS passed, $TOTAL_FAIL failed, $TOTAL_SKIP skipped, $WARNINGS warning(s)"
say "        (gate-health, settings, and suites count each suite they run as one check)"
if [ "$EXPECTED" -gt 0 ]; then
  say "Expected skips, nothing to do: shellcheck is not installed; commands in the docs whose"
  say "        code is on another branch or planned later; server parts of gate-health, which"
  say "        'suites' runs in full when your server may be stopped."
fi
[ "$UNEXPECTED" -eq 0 ] || say "Skips that are NOT expected: $UNEXPECTED. Look for '(NOT expected)' above."
MINUTES="$(((SECONDS - BEGIN) / 60)) min $(((SECONDS - BEGIN) % 60)) s"
rc=0
if [ "$FAILS" -gt 0 ]; then
  say "Result: FAIL ($MINUTES)"
  rc=1
elif [ "$BOOT" -eq 0 ]; then
  say "Result: INCOMPLETE (nothing failed; the boot tests did not run) ($MINUTES)"
elif [ "$UNEXPECTED" -gt 0 ]; then
  say "Result: INCOMPLETE (nothing failed, but checks were skipped that should run) ($MINUTES)"
else
  say "Result: PASS ($MINUTES)"
fi
say "Saved: $(rel "$RESULT")"
say "Logs:  $(rel "$LOGS")/"
exit "$rc"

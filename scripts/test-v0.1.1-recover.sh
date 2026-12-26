#!/bin/bash
# Merge check for milestone/v0.1.1/recover: make world-recover, and every existing
# suite it touches, with one command. About 4 minutes, longer when another suite
# holds the only place for a test server.
#
# Usage:  scripts/test-v0.1.1-recover.sh
#
# Your server keeps running and is not touched. Each suite works in temporary
# copies under tmp/ with settings, data, and a Compose project of its own. One of
# them boots small test servers next to yours, one at a time, on a free port.
#
# Not run here: a real second Mac (AT-14); and the parts of the older suites that
# need port 25565, and so your server stopped:
#   scripts/test-all.sh --stop-server --only restore
#
# Every suite prints PASS, FAIL, or SKIP. A skip that is not listed in EXPECTED
# below counts against the result. Results: tmp/test-results/ (ignored by Git).
# Exit code: 0 PASS, 1 otherwise. Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

[ $# -eq 0 ] || { echo "Usage: scripts/test-v0.1.1-recover.sh" >&2; exit 2; }
ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
cd "$ROOT" || exit 1
RUN="v0.1.1-recover-$(date +%Y%m%d-%H%M%S)"
LOGS="tmp/test-results/$RUN"
RESULT="$LOGS.txt"
git check-ignore -q "$RESULT" || { echo "error: tmp/ is not ignored by Git." >&2; exit 1; }
mkdir -p "$LOGS" && : >"$RESULT" || exit 1
say() { printf '%s\n' "$*" | sed "s|${HOME:-/nonexistent}|~|g" | tee -a "$RESULT"; }

EXPECTED='Load a backup in a separate server|With a real test server|shellcheck|make (update|move-prepare|move-in|move-abort|move-out|move-cancel): documented'

trap 'trap "" INT TERM; kill $(jobs -p) 2>/dev/null; wait; echo; echo "Stopped. No result."; exit 130' INT TERM

# shellcheck source=lib/test-boot-lock.sh
. scripts/lib/test-boot-lock.sh || exit 1

suite() { # suite NAME SCRIPT [ARG...]
  local name=$1 script=$2 start=$SECONDS rc
  shift 2
  "./scripts/$script" ${1+"$@"} </dev/null >"$LOGS/$name.log" 2>&1
  rc=$?
  printf '%s %s\n' "$rc" "$((SECONDS - start))" >"$LOGS/$name.rc"
}

# The restore suite counts every restore test server on this Mac, so it runs in the
# lane that boots servers, and holds the lock against the other worktrees.
restore_locked() { boot_lock && suite restore test-restore.sh --no-boot; boot_unlock; }

say "Merge check: recover (v0.1.1), $(date '+%Y-%m-%d %H:%M %Z')"
say "Commit: $(git rev-parse --short HEAD) on $(git rev-parse --abbrev-ref HEAD), $(git status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"
say ""
echo "Running 7 suites, up to three at a time. Nothing is printed until they end ..."

(suite recover-server test-recover.sh --boot-only; restore_locked) &
(suite recover test-recover.sh --no-boot; suite docs test-docs.sh; suite secrets test-secrets.sh) &
(suite health test-health.sh; suite play-block test-play-block.sh --no-boot) &
wait

bad=0 passed=0
for name in recover recover-server restore health play-block docs secrets; do
  log="$LOGS/$name.log"
  read -r rc secs 2>/dev/null <"$LOGS/$name.rc" || { rc=none secs=0; }
  counts=$(grep -Eo '[0-9]+ (cases )?passed, [0-9]+ failed, [0-9]+ skipped' "$log" 2>/dev/null | tail -1)
  fails=$(grep -Ec '^ *FAIL' "$log" 2>/dev/null)
  if [ "$name" = recover-server ]; then
    odd=$(grep -E -A1 '^ *SKIP' "$log" 2>/dev/null)
  else
    odd=$(grep -E '^ *SKIP' "$log" 2>/dev/null | grep -Ev "$EXPECTED")
  fi
  # A suite that skips a part ends with INCOMPLETE and a nonzero exit code.
  if [ -z "$counts" ] || [ "$fails" -ne 0 ] || [ -n "$odd" ] ||
    { [ "$rc" != 0 ] && ! grep -q '^Result: INCOMPLETE' "$log"; }; then
    bad=$((bad + 1))
    say "FAIL  $name: ${counts:-ended without a summary} (exit $rc, ${secs}s)"
    grep -E -A1 '^ *FAIL' "$log" 2>/dev/null | head -10 | while IFS= read -r line; do say "        $line"; done
    [ -z "$odd" ] || say "        not expected: $odd"
  else
    passed=$((passed + 1))
    say "PASS  $name: $counts (${secs}s)"
    # That part of the recover suite runs on its own here.
    [ "$name" != recover ] || continue
    grep -E '^ *SKIP' "$log" | grep -E "$EXPECTED" | while IFS= read -r line; do say "        expected: $(printf '%s' "$line" | sed 's/^ *//')"; done
  fi
done
say ""
say "SKIP  A real second Mac: AT-14"
say ""
say "Summary: $passed suites passed, $bad failed, 1 skipped (expected)"
if [ "$bad" -eq 0 ]; then say "Result: PASS"; else say "Result: FAIL"; fi
echo "Saved to $RESULT, with the full output of each suite in $LOGS/"
[ "$bad" -eq 0 ]

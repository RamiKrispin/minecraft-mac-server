#!/bin/bash
# Merge check for milestone/v0.1.1/move-out: the old Mac's side of a move, and
# every existing suite it touches, with one command. About 10 minutes.
#
# Usage:  scripts/test-v0.1.1-move-out.sh
#
# Your server keeps running and is not touched: no real move happens. Each suite
# works in temporary copies under tmp/ with settings, data, a backup folder, and a
# Compose project of its own, and with stand-ins for the backup schedule, Finder,
# and Remote Login. Two parts boot a small test server next to yours, one after
# the other.
#
# Not run here, because it needs two Macs: a real move (AT-14).
#
# Every suite prints PASS, FAIL, or SKIP. A skip that is not listed in EXPECTED
# below counts against the result. Results: tmp/test-results/ (ignored by Git).
# Exit code: 0 PASS, 1 otherwise. Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

[ $# -eq 0 ] || { echo "Usage: scripts/test-v0.1.1-move-out.sh" >&2; exit 2; }
ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
cd "$ROOT" || exit 1
# shellcheck source=lib/test-boot-lock.sh
. scripts/lib/test-boot-lock.sh || exit 1
RUN="v0.1.1-move-out-$(date +%Y%m%d-%H%M%S)"
LOGS="tmp/test-results/$RUN"
RESULT="$LOGS.txt"
git check-ignore -q "$RESULT" || { echo "error: tmp/ is not ignored by Git." >&2; exit 1; }
mkdir -p "$LOGS" && : >"$RESULT" || exit 1
say() { printf '%s\n' "$*" | sed "s|${HOME:-/nonexistent}|~|g" | tee -a "$RESULT"; }

# The server part of the move suite is a run of its own below. The other parts
# need the real port, and so your server stopped, or are not built yet.
EXPECTED='With a real test server|Start failure path|Load a backup in a separate server|Backups of a running server|Real launchd checks|make [a-z-]*: documented, its code has not merged here yet'

trap 'trap "" INT TERM; kill $(jobs -p) 2>/dev/null; wait; boot_unlock; echo; echo "Stopped. No result."; exit 130' INT TERM

suite() { # suite NAME SCRIPT [ARG...]
  local name=$1 script=$2 start=$SECONDS rc
  shift 2
  "./scripts/$script" ${1+"$@"} </dev/null >"$LOGS/$name.log" 2>&1
  rc=$?
  printf '%s %s\n' "$rc" "$((SECONDS - start))" >"$LOGS/$name.rc"
}

say "Merge check: move-out (v0.1.1), $(date '+%Y-%m-%d %H:%M %Z')"
say "Commit: $(git rev-parse --short HEAD) on $(git rev-parse --abbrev-ref HEAD), $(git status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"
say ""
echo "Running 12 suites, three at a time. Nothing is printed until they end ..."

# The suites that boot a server share one lane, so there is never more than one
# test server next to yours. The restore suite boots none here, but counts every
# container of a restore test on this Mac, so it waits for them in the same lane.
boot_lock || { say "FAIL  Another suite's test server did not end in time"; exit 1; }
(suite server test-move-out.sh --boot-only; suite play-block test-play-block.sh; suite restore test-restore.sh --no-boot) &
(suite move test-move-out.sh --no-boot) &
(suite lifecycle test-lifecycle.sh; suite health test-health.sh
 suite backup test-backup.sh --no-boot; suite schedule test-backup-schedule.sh --no-launchd
 suite compose test-compose-runtime.sh; suite settings test-settings.sh; suite docs test-docs.sh; suite secrets test-secrets.sh) &
wait
boot_unlock

bad=0 passed=0
for name in move server play-block lifecycle health restore backup schedule compose settings docs secrets; do
  log="$LOGS/$name.log"
  read -r rc secs 2>/dev/null <"$LOGS/$name.rc" || { rc=none secs=0; }
  counts=$(grep -Eo '[0-9]+ (cases )?passed, [0-9]+ failed, [0-9]+ skipped' "$log" 2>/dev/null | tail -1)
  fails=$(grep -Ec '^ *FAIL' "$log" 2>/dev/null)
  odd=$(grep -E '^ *SKIP' "$log" 2>/dev/null | grep -Ev "$EXPECTED")
  [ "$name" = move ] || ! grep -q '^SKIP  With a real test server' "$log" || odd="$name did not boot its test server: $(grep -A1 '^SKIP  With a real' "$log" | tail -1)"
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
    grep -E '^ *SKIP' "$log" | grep -E "$EXPECTED" | while IFS= read -r line; do say "        expected: $(printf '%s' "$line" | sed 's/^ *//')"; done
  fi
done
say ""
say "Summary: $passed suites passed, $bad failed"
if [ "$bad" -eq 0 ]; then say "Result: PASS"; else say "Result: FAIL"; fi
echo "Saved to $RESULT, with the full output of each suite in $LOGS/"
[ "$bad" -eq 0 ]

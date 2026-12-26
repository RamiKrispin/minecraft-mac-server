#!/bin/bash
# Merge check for milestone/v0.1.1/play-block: the block on play, and every
# existing suite it touches, with one command. About 5 minutes.
#
# Usage:  scripts/test-v0.1.1-play-block.sh
#
# Your server keeps running and is not touched. Each suite works in temporary
# copies under tmp/ with settings, data, and a Compose project of its own. Three
# of them boot a small test server next to yours, on a free port or on none.
#
# Not run here, because it needs port 25565 and so your server stopped: the parts
# of lifecycle, restore, and backup that boot a server on the real port. This runs
# them, and stops and starts your server by itself:
#   scripts/test-all.sh --stop-server --only v0.0.2,restore,backup,schedule
#
# Every suite prints PASS, FAIL, or SKIP. A skip that is not listed in EXPECTED
# below counts against the result. Results: tmp/test-results/ (ignored by Git).
# Exit code: 0 PASS, 1 otherwise. Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

[ $# -eq 0 ] || { echo "Usage: scripts/test-v0.1.1-play-block.sh" >&2; exit 2; }
ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
cd "$ROOT" || exit 1
RUN="v0.1.1-play-block-$(date +%Y%m%d-%H%M%S)"
LOGS="tmp/test-results/$RUN"
RESULT="$LOGS.txt"
git check-ignore -q "$RESULT" || { echo "error: tmp/ is not ignored by Git." >&2; exit 1; }
mkdir -p "$LOGS" && : >"$RESULT" || exit 1
say() { printf '%s\n' "$*" | sed "s|${HOME:-/nonexistent}|~|g" | tee -a "$RESULT"; }

EXPECTED='Start failure path|Load a backup in a separate server|Backups of a running server|Real launchd checks|make update: documented|shellcheck'

PORT=25640
while nc -z -G 1 127.0.0.1 "$PORT" >/dev/null 2>&1 && [ "$PORT" -lt 25660 ]; do PORT=$((PORT + 1)); done

trap 'trap "" INT TERM; kill $(jobs -p) 2>/dev/null; wait; echo; echo "Stopped. No result."; exit 130' INT TERM

suite() { # suite NAME SCRIPT [ARG...]
  local name=$1 script=$2 start=$SECONDS rc
  shift 2
  "./scripts/$script" ${1+"$@"} </dev/null >"$LOGS/$name.log" 2>&1
  rc=$?
  printf '%s %s\n' "$rc" "$((SECONDS - start))" >"$LOGS/$name.rc"
}

say "Merge check: play-block (v0.1.1), $(date '+%Y-%m-%d %H:%M %Z')"
say "Commit: $(git rev-parse --short HEAD) on $(git rev-parse --abbrev-ref HEAD), $(git status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"
say ""
echo "Running 14 suites, four at a time. Nothing is printed until they end ..."

# Four lanes. The three suites that boot a server share one, so there is never more
# than one test server next to yours.
(suite play-block test-play-block.sh; suite persistence test-persistence.sh --port "$PORT"; suite players test-players.sh) &
(suite lifecycle test-lifecycle.sh; suite health test-health.sh; suite compose test-compose-runtime.sh; suite docs test-docs.sh) &
(suite restore test-restore.sh --no-boot; suite schedule test-backup-schedule.sh --no-launchd; suite settings test-settings.sh; suite secrets test-secrets.sh) &
(suite backup test-backup.sh --no-boot; suite preflight test-preflight.sh; suite preflight-compose test-preflight-compose.sh) &
wait

bad=0 passed=0
for name in play-block persistence lifecycle restore backup schedule health players compose settings preflight preflight-compose docs secrets; do
  log="$LOGS/$name.log"
  read -r rc secs 2>/dev/null <"$LOGS/$name.rc" || { rc=none secs=0; }
  counts=$(grep -Eo '[0-9]+ (cases )?passed, [0-9]+ failed, [0-9]+ skipped' "$log" 2>/dev/null | tail -1)
  fails=$(grep -Ec '^ *FAIL' "$log" 2>/dev/null)
  odd=$(grep -E '^ *SKIP' "$log" 2>/dev/null | grep -Ev "$EXPECTED")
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

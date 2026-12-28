#!/bin/bash
# Merge check for milestone/v0.1.1/review-fixes: the fixes of the final review of
# v0.1.1, and every suite they touch, with one command. About 30 minutes, longer on a
# slow internet connection: every test server downloads its files.
#
# Usage:  scripts/test-v0.1.1-review-fixes.sh
#
# Your server keeps running and is not touched, and no real move happens. Each
# suite works in temporary folders under tmp/ with settings, data, a backup folder,
# and a Compose project of its own. Some parts boot a small test server next to
# yours, one after the other. The real scripts of the releases v0.0.1 to v0.1.0 are
# taken from this repository's tags and run against a pretend moved world.
#
# Not run here: a move between two real Macs (AT-14), and the parts that need the
# port of your server (scripts/test-v0.1.1.sh --stop-server).
#
# Keep the lid open until it ends: a Mac that sleeps makes the server parts fail.
#
# Every suite prints PASS, FAIL, or SKIP. A skip that is not listed in EXPECTED
# below counts against the result. Results: tmp/test-results/ (ignored by Git).
# Exit code: 0 PASS, 1 otherwise. Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

[ $# -eq 0 ] || { echo "Usage: scripts/test-v0.1.1-review-fixes.sh" >&2; exit 2; }
ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
cd "$ROOT" || exit 1
# shellcheck source=lib/test-boot-lock.sh
. scripts/lib/test-boot-lock.sh || exit 1
# shellcheck source=lib/test-awake.sh
. scripts/lib/test-awake.sh || exit 1
STARTED=$(date '+%Y-%m-%d %H:%M:%S')
keep_awake
RUN="v0.1.1-review-fixes-$(date +%Y%m%d-%H%M%S)"
LOGS="tmp/test-results/$RUN"
RESULT="$LOGS.txt"
git check-ignore -q "$RESULT" || { echo "error: tmp/ is not ignored by Git." >&2; exit 1; }
mkdir -p "$LOGS" && : >"$RESULT" || exit 1
say() { printf '%s\n' "$*" | sed "s|${HOME:-/nonexistent}|~|g" | tee -a "$RESULT"; }

# The server parts are runs of their own below. The other parts need the real port,
# and so your server stopped.
EXPECTED='With a real test server|With real servers|Start failure path|Load a backup in a separate server|Backups of a running server|Real launchd checks|The commands against a real server|make update: documented, its code has not merged here yet|shellcheck'

trap 'trap "" INT TERM; for p in $(jobs -p); do pkill -TERM -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; done; wait; boot_unlock; echo; echo "Stopped. No result."; exit 130' INT TERM

suite() { # suite NAME SCRIPT [ARG...]
  local name=$1 script=$2 start=$SECONDS rc
  shift 2
  "./scripts/$script" ${1+"$@"} </dev/null >"$LOGS/$name.log" 2>&1
  rc=$?
  printf '%s %s\n' "$rc" "$((SECONDS - start))" >"$LOGS/$name.rc"
}
real_server() { docker inspect -f '{{.Id}} {{.State.Status}} {{.State.StartedAt}}' minecraft-mac-server-minecraft-1 2>/dev/null || echo none; }

say "Merge check: fixes of the final review (v0.1.1), $(date '+%Y-%m-%d %H:%M %Z')"
say "Commit: $(git rev-parse --short HEAD) on $(git rev-parse --abbrev-ref HEAD), $(git status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"
say ""
echo "Running 27 suites, four at a time. Nothing is printed until they end, about 30 minutes ..."
echo "Keep the lid of the Mac open until then."
BEFORE=$(real_server)

# The suites that boot a server share one lane, so there is never more than one test
# server next to yours. The restore suite counts every container of a restore test
# on this Mac, so it waits for them in the same lane.
boot_lock || { say "FAIL  Another suite's test server did not end in time"; exit 1; }
(suite server-move-out test-move-out.sh --boot-only
  suite server-move-in test-move-in.sh --part boot
  suite server-recover test-recover.sh --boot-only
  suite server-rehearsal test-rehearsal.sh --part boot
  suite server-guided test-rehearsal.sh --part guided
  suite play-block test-play-block.sh
  suite restore test-restore.sh --no-boot) &
(suite rehearsal-moves test-rehearsal.sh --part moves
  suite rehearsal-cases test-rehearsal.sh --part cases) &
(suite move-out test-move-out.sh --no-boot
  suite rehearsal-stops test-rehearsal.sh --part stops) &
(suite move-in-basic test-move-in.sh --part basic
  suite move-in-net test-move-in.sh --part net
  suite move-in-gates test-move-in.sh --part gates
  suite move-in-stops test-move-in.sh --part stops
  suite recover test-recover.sh --no-boot
  suite preflight test-preflight.sh
  suite preflight-compose test-preflight-compose.sh
  suite lifecycle test-lifecycle.sh
  suite health test-health.sh
  suite backup test-backup.sh --no-boot
  suite schedule test-backup-schedule.sh --no-launchd
  suite players test-players.sh --no-boot
  suite compose test-compose-runtime.sh
  suite settings test-settings.sh
  suite docs test-docs.sh
  suite secrets test-secrets.sh) &
wait
boot_unlock

bad=0 passed=0
for name in move-out server-move-out move-in-basic move-in-net move-in-gates move-in-stops server-move-in \
  recover server-recover rehearsal-moves rehearsal-cases rehearsal-stops server-guided server-rehearsal \
  play-block restore lifecycle preflight preflight-compose health backup schedule players \
  compose settings docs secrets; do
  log="$LOGS/$name.log"
  read -r rc secs 2>/dev/null <"$LOGS/$name.rc" || { rc=none secs=0; }
  counts=$(grep -Eo '[0-9]+ (cases )?passed, [0-9]+ failed(, [0-9]+ skipped)?' "$log" 2>/dev/null | tail -1)
  fails=$(grep -Ec '^[[:space:]|]*FAIL' "$log" 2>/dev/null)
  odd=$(grep -E '^[[:space:]|]*SKIP' "$log" 2>/dev/null | grep -Ev "$EXPECTED")
  case "$name" in
    server-* | play-block) odd=$(grep -E '^[[:space:]|]*SKIP' "$log" 2>/dev/null | grep -v shellcheck) ;;
  esac
  # A suite that skips a part ends with INCOMPLETE and a nonzero exit code.
  if [ -z "$counts" ] || [ "$fails" -ne 0 ] || [ -n "$odd" ] ||
    { [ "$rc" != 0 ] && ! grep -q '^Result: INCOMPLETE' "$log"; }; then
    bad=$((bad + 1))
    say "FAIL  $name: ${counts:-ended without a summary} (exit $rc, ${secs}s)"
    grep -E -A1 '^[[:space:]|]*FAIL' "$log" 2>/dev/null | head -10 | while IFS= read -r line; do say "        $line"; done
    [ -z "$odd" ] || say "        not expected: $odd"
  else
    passed=$((passed + 1))
    say "PASS  $name: $counts (${secs}s)"
    grep -E '^[[:space:]|]*SKIP' "$log" | while IFS= read -r line; do say "        expected: $(printf '%s' "$line" | sed 's/^[[:space:]|]*//')"; done
  fi
done
if [ "$(real_server)" = "$BEFORE" ]; then
  passed=$((passed + 1))
  say "PASS  Your server was not touched"
else
  bad=$((bad + 1))
  say "FAIL  Your server is not as it was before this run. Look at: make inspect"
fi
say ""
say "Summary: $passed passed, $bad failed"
if [ "$bad" -ne 0 ] && slept_since "$STARTED"; then
  say "NOTE  The Mac slept during this run. That alone can make tests fail. Run it again with the lid open."
fi
if [ "$bad" -eq 0 ]; then say "Result: PASS"; else say "Result: FAIL"; fi
echo "Saved to $RESULT, with the full output of each suite in $LOGS/"
[ "$bad" -eq 0 ]

# shellcheck shell=bash
# For the test suites only: one test server at a time on this Mac, across all
# worktrees, because Docker has room for one next to the real server. Source it.
#
#   boot_lock      waits until no other suite holds the lock (up to
#                  BOOT_LOCK_WAIT seconds, default 1200). Returns 1 if it cannot.
#   boot_unlock    lets go. Safe to call twice, and without the lock.
#
# A suite started by a script that holds the lock does not wait for it.

BOOT_LOCK="/tmp/mcms-test-boot-$(id -u).lock"
BOOT_LOCKED=0

boot_lock() {
  local pid waited=0 max=${BOOT_LOCK_WAIT:-1200}
  [ -z "${MCMS_BOOT_LOCK_HELD:-}" ] || return 0
  until mkdir "$BOOT_LOCK" 2>/dev/null; do
    pid=$(cat "$BOOT_LOCK/pid" 2>/dev/null)
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      # Its holder was killed. Renamed first, so that only one waiting suite
      # takes it away.
      if mv "$BOOT_LOCK" "$BOOT_LOCK.old-$$" 2>/dev/null; then
        rm -f "$BOOT_LOCK.old-$$/pid"
        rmdir "$BOOT_LOCK.old-$$" 2>/dev/null
      fi
      continue
    fi
    [ "$waited" -lt "$max" ] || return 1
    [ "$waited" -ne 0 ] || echo "(waiting for another suite's test server to end)" >&2
    sleep 2
    waited=$((waited + 2))
  done
  printf '%s\n' "$$" >"$BOOT_LOCK/pid"
  BOOT_LOCKED=1
  export MCMS_BOOT_LOCK_HELD=1
}

boot_unlock() {
  [ "$BOOT_LOCKED" -eq 1 ] || return 0
  BOOT_LOCKED=0
  unset MCMS_BOOT_LOCK_HELD
  rm -f "$BOOT_LOCK/pid"
  rmdir "$BOOT_LOCK" 2>/dev/null
}

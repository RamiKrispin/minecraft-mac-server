# shellcheck shell=bash
# For the test suites only: the world record (ADR-014) of a test's own settings
# folder, written by the real code. Source it.

# A fixed world ID for backups that a suite makes by hand.
# shellcheck disable=SC2034 # read by the suites
TEST_WORLD_ID=7e577e577e577e577e577e577e577e57

# test_record CHECKOUT STATE [WORLD-ID [ATTEMPT]]: replaces the record in
# MC_CONFIG_DIR. Refuses outside a tmp/ folder, so it can never write yours.
test_record() (
  case "${MC_CONFIG_DIR:-}" in
    */tmp/?*) ;;
    *) echo "test_record: MC_CONFIG_DIR is not a test's own folder" >&2; exit 1 ;;
  esac
  # shellcheck source=../server.sh
  . "$1/scripts/server.sh" || exit 1
  rm -f "${WS_FILE:?}"
  ws_create "$2" "${3:-$TEST_WORLD_ID}" "${4:-none}" || { echo "test_record: $WS_ERROR" >&2; exit 1; }
)

# lock_hold: a program that holds the lock of MC_CONFIG_DIR, as another command of
# this release does, until lock_drop. lock_free: does nothing hold it?
lock_hold() {
  /usr/bin/perl -MFcntl=:flock -e '
    open(my $h, ">>", $ARGV[0]) or exit 1; flock($h, LOCK_EX) or exit 1;
    truncate($h, 0); syswrite($h, "$$\n"); sleep 900' "$MC_CONFIG_DIR/.world-lock" &
  LOCK_HOLDER=$!
  until [ "$(cat "$MC_CONFIG_DIR/.world-lock" 2>/dev/null)" = "$LOCK_HOLDER" ]; do
    kill -0 "$LOCK_HOLDER" 2>/dev/null || return 1
    sleep 0.1
  done
}
lock_drop() {
  # shellcheck disable=SC2317
  kill -9 "$LOCK_HOLDER" 2>/dev/null
  wait "$LOCK_HOLDER" 2>/dev/null
  LOCK_HOLDER=""
}
lock_free() { # lock_free [SETTINGS-FOLDER]
  local f="${1:-$MC_CONFIG_DIR}/.world-lock"
  [ -e "$f" ] || return 0
  /usr/bin/perl -MFcntl=:flock -e 'open(my $h, ">>", $ARGV[0]) or exit 1; flock($h, LOCK_EX | LOCK_NB) or exit 1' "$f"
}

# is_marker CHECKOUT PATH [CODE]: is PATH the complete marker of a move?
is_marker() (
  # shellcheck source=../server.sh
  . "$1/scripts/server.sh" && ws_is_marker "$2" "${3:-}"
)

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

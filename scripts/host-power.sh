#!/bin/bash
# Sets the power settings a host Mac needs (decision 3, ADR-006):
#   sudo pmset -c sleep 0        never sleep on AC power while hosting
#   sudo pmset -c autorestart 1  restart by itself after a power failure
#
# Usage:
#   scripts/host-power.sh             show the change, apply it, read it back
#   scripts/host-power.sh --dry-run   show the change only; run no sudo command
# Through make:  make host-power   or   make host-power DRY_RUN=1
#
# This is the only script of the project that changes a Mac setting. It
#   - refuses unless the Mac role in site-profile.md is "host";
#   - changes only the AC-power ("-c") settings named above, never the battery
#     settings, and never touches the display, disk, or any other setting;
#   - shows the current and new values before it runs anything;
#   - runs sudo for each command, which asks for your password itself. This
#     script never reads, stores, or passes a password;
#   - reads the settings back and fails if they are not what it set.
#
# It reuses the detection code of scripts/preflight.sh (sourced, not run).
# Run it as your normal user, not with sudo.
# Exit code: 0 done (or nothing to do, or dry run), 1 refused or failed,
# 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

HP_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# shellcheck source=preflight.sh
. "$HP_DIR/preflight.sh" || exit 1

usage() {
  printf 'Usage: scripts/host-power.sh [--dry-run]\n'
}

refuse() {
  printf 'Refused: %s\n' "$1" >&2
  [ $# -lt 2 ] || printf '  %s\n' "$2" >&2
  return 1
}

sleep_text() {
  case "$1" in
    unknown) printf 'unknown' ;;
    0) printf 'never' ;;
    *) printf 'after %s min' "$1" ;;
  esac
}

restart_text() {
  case "$1" in
    1) printf 'on' ;;
    0) printf 'off' ;;
    not-reported) printf 'not reported' ;;
    *) printf 'unknown' ;;
  esac
}

# Prints the table of current and new values.
show_change() {
  printf '  %-30s %-14s %s\n' "AC-power setting" "Now" "After"
  printf '  %-30s %-14s %s\n' "Sleep on AC power" "$(sleep_text "$PF_AC_SLEEP_MIN")" "never"
  printf '  %-30s %-14s %s\n' "Restart after power failure" "$(restart_text "$PF_AUTORESTART")" "on"
}

# run_pmset ARGS...: runs "sudo pmset -c ARGS". Returns sudo's exit code.
run_pmset() {
  printf '  $ sudo pmset -c %s\n' "$*"
  sudo pmset -c "$@"
}

main() {
  local dry=0 need_sleep=0 need_restart=0 old_sleep old_restart ok=1

  case "$#:${1:-}" in
    0:) ;;
    1:--dry-run) dry=1 ;;
    1:-h | 1:--help)
      usage
      return 0
      ;;
    *)
      usage >&2
      return 2
      ;;
  esac

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  if [ "$(id -u 2>/dev/null)" = "0" ]; then
    refuse "this script runs as root." "Run it as your normal user. It asks for the password itself, through sudo."
    return
  fi
  detect_platform
  case "$PF_PLATFORM" in
    apple-silicon | rosetta) ;;
    *)
      refuse "this is not an Apple Silicon Mac."
      return
      ;;
  esac
  command -v pmset >/dev/null 2>&1 || { refuse "the pmset command was not found."; return; }

  detect_profile_role
  case "$PF_ROLE" in
    host) ;;
    development)
      refuse "this is a development Mac (the 'Mac role' row of site-profile.md)." \
        "Only a host Mac gets these settings. A development Mac keeps its normal sleep settings."
      return
      ;;
    no-profile)
      refuse "site-profile.md was not found, so the Mac role is unknown." \
        "Run 'make profile' (or 'make settings-migrate', if this checkout holds an older one), then enter host in the 'Mac role' row."
      return
      ;;
    *)
      refuse "the 'Mac role' row of site-profile.md is not exactly development or host." \
        "Fix it, then run this again."
      return
      ;;
  esac

  detect_power
  if [ "$PF_AC_SLEEP_MIN" = "unknown" ] && [ "$PF_AUTORESTART" = "unknown" ]; then
    refuse "pmset did not report the current AC-power settings, so the change cannot be shown or checked."
    return
  fi
  old_sleep=$PF_AC_SLEEP_MIN
  old_restart=$PF_AUTORESTART

  [ "$PF_AC_SLEEP_MIN" = "0" ] || need_sleep=1
  [ "$PF_AUTORESTART" = "1" ] || need_restart=1

  printf 'Host power settings for this Mac (role: host). Only AC-power settings change.\n\n'
  show_change
  printf '\n'
  if [ "$need_sleep" -eq 0 ] && [ "$need_restart" -eq 0 ]; then
    printf 'PASS  Both settings are already as a host Mac needs. Nothing to change.\n'
    return 0
  fi
  printf 'Commands:\n'
  [ "$need_sleep" -eq 0 ] || printf '  sudo pmset -c sleep 0\n'
  [ "$need_restart" -eq 0 ] || printf '  sudo pmset -c autorestart 1\n'
  printf '\n'

  if [ "$dry" -eq 1 ]; then
    printf 'Dry run: nothing was changed and no sudo command ran.\n'
    return 0
  fi

  command -v sudo >/dev/null 2>&1 || { refuse "the sudo command was not found."; return; }
  printf 'Applying. sudo asks for your Mac password.\n'
  if [ "$need_sleep" -eq 1 ] && ! run_pmset sleep 0; then
    printf 'FAIL  "pmset -c sleep 0" did not succeed. Nothing more was run.\n'
    printf '      Check the password, or that this account is an administrator, and run it again.\n'
    return 1
  fi
  if [ "$need_restart" -eq 1 ] && ! run_pmset autorestart 1; then
    printf 'FAIL  "pmset -c autorestart 1" did not succeed.\n'
    [ "$need_sleep" -eq 0 ] || printf '      The sleep setting was already changed.\n'
    return 1
  fi

  printf '\nRead back:\n'
  detect_power
  if [ "$PF_AC_SLEEP_MIN" = "0" ]; then
    printf '  PASS  Sleep on AC power: never\n'
  else
    printf '  FAIL  Sleep on AC power: %s (expected never)\n' "$(sleep_text "$PF_AC_SLEEP_MIN")"
    ok=0
  fi
  if [ "$PF_AUTORESTART" = "1" ]; then
    printf '  PASS  Restart after power failure: on\n'
  else
    printf '  FAIL  Restart after power failure: %s (expected on)\n' "$(restart_text "$PF_AUTORESTART")"
    printf '        A Mac that does not report this setting, such as a MacBook, cannot be a host.\n'
    ok=0
  fi

  if [ "$ok" -eq 1 ]; then
    printf '\nTo undo:\n'
    case "$old_sleep" in
      0 | unknown) ;;
      *) printf '  sudo pmset -c sleep %s\n' "$old_sleep" ;;
    esac
    [ "$old_restart" != "0" ] || printf '  sudo pmset -c autorestart 0\n'
    printf '\nDone. Run "make preflight" to confirm.\n'
    return 0
  fi
  return 1
}

main "$@"

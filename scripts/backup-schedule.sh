#!/bin/bash
# The scheduled backup: a user LaunchAgent that backs up every 6 hours (ADR-008).
#
# Usage:
#   scripts/backup-schedule.sh install [--dry-run]    show the LaunchAgent, then install it
#   scripts/backup-schedule.sh uninstall [--dry-run]  remove it (backups and log stay)
#   scripts/backup-schedule.sh status                 read-only: installed, loaded, last result
#   scripts/backup-schedule.sh run                    what the LaunchAgent runs
# Through make:  make backup-schedule [DRY_RUN=1] | make backup-unschedule [DRY_RUN=1]
#                make backup-schedule-status
#
# What the scheduled run does:
#   - Backs up only when this checkout's server is running and healthy. A
#     stopped server, a server that is still starting, or Docker Desktop not
#     running is logged as "skipped", with no notification.
#   - Runs scripts/backup.sh (the code behind "make backup") with the label
#     "scheduled", which the retention rules keep 48 of.
#   - Appends everything to runtime/logs/backup.log, and on any failure shows a
#     macOS notification with the reason.
#
# The LaunchAgent belongs to your Mac user, needs no sudo, and runs only while
# you are signed in, as Docker Desktop does (ADR-002, ADR-006). Its file
# (~/Library/LaunchAgents/<label>.plist) holds this checkout's path; it is
# written there, never in the repository. Installing again from another
# checkout moves the schedule there.
#
# Settings for tests only (never set them for the real schedule):
#   BACKUP_SCHEDULE_LABEL, BACKUP_SCHEDULE_AGENTS_DIR, BACKUP_SCHEDULE_LAUNCHCTL,
#   BACKUP_SCHEDULE_NOTIFY (a command called with TITLE MESSAGE), and
#   BACKUP_SCHEDULE_ANY_STATE=1 (back up a stopped server too; kept in the
#   LaunchAgent so a test job can write a real backup).
#
# Exit code: 0 done (or skipped), 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u

BS_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# The output helpers, the resolved configuration, the container functions, and
# the backup folder checks.
# shellcheck source=backup.sh
. "$BS_DIR/backup.sh"

BS_LABEL=${BACKUP_SCHEDULE_LABEL:-local.minecraft-mac-server.backup}
BS_AGENTS=${BACKUP_SCHEDULE_AGENTS_DIR:-$HOME/Library/LaunchAgents}
BS_LAUNCHCTL=${BACKUP_SCHEDULE_LAUNCHCTL:-launchctl}
BS_INTERVAL=21600             # 6 hours, in seconds
BS_PLIST="$BS_AGENTS/$BS_LABEL.plist"
BS_DOMAIN="gui/$(id -u)"
BS_LOG_REL=runtime/logs/backup.log
BS_LOG_MAX_KB=5120            # the log moves to backup.log.1 above this size
BS_TMP=""

bs_cleanup() { [ -z "$BS_TMP" ] || rm -rf "${BS_TMP:?}"; }

xml_escape() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

# The PATH the job gets: launchd starts it with only /usr/bin:/bin:/usr/sbin:/sbin,
# where Docker Desktop's command is not. The folder docker is in now comes first.
job_path() {
  local p d out=""
  p=$(command -v docker 2>/dev/null) || p=""
  for d in "${p%/*}" "$HOME/.docker/bin" /usr/local/bin /opt/homebrew/bin /usr/bin /bin /usr/sbin /sbin; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    case ":$out:" in *":$d:"*) continue ;; esac
    out="${out:+$out:}$d"
  done
  printf '%s' "$out"
}

# Prints the LaunchAgent for this checkout.
write_plist() {
  local root path extra=""
  root=$(xml_escape "$SRV_ROOT")
  path=$(xml_escape "$(job_path)")
  # launchd does not read your shell, so another settings folder is written down.
  if [ -n "${MC_CONFIG_DIR:-}" ]; then
    extra="
		<key>MC_CONFIG_DIR</key>
		<string>$(xml_escape "$SETTINGS_DIR")</string>"
  fi
  # Test settings only: the real schedule never has them.
  if [ -n "${BACKUP_SCHEDULE_NOTIFY:-}" ]; then
    extra="$extra
		<key>BACKUP_SCHEDULE_NOTIFY</key>
		<string>$(xml_escape "$BACKUP_SCHEDULE_NOTIFY")</string>"
  fi
  if [ "${BACKUP_SCHEDULE_ANY_STATE:-}" = 1 ]; then
    extra="$extra
		<key>BACKUP_SCHEDULE_ANY_STATE</key>
		<string>1</string>"
  fi
  cat <<EOT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$(xml_escape "$BS_LABEL")</string>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/bash</string>
		<string>$root/scripts/backup-schedule.sh</string>
		<string>run</string>
	</array>
	<key>WorkingDirectory</key>
	<string>$root</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key>
		<string>$path</string>$extra
	</dict>
	<key>StartInterval</key>
	<integer>$BS_INTERVAL</integer>
	<key>RunAtLoad</key>
	<false/>
	<key>StandardOutPath</key>
	<string>$root/$BS_LOG_REL</string>
	<key>StandardErrorPath</key>
	<string>$root/$BS_LOG_REL</string>
</dict>
</plist>
EOT
}

loaded() { "$BS_LAUNCHCTL" print "$BS_DOMAIN/$BS_LABEL" >/dev/null 2>&1; }

# The checkout an installed LaunchAgent file points at, or "".
plist_root() {
  local prog
  prog=$(plutil -extract ProgramArguments.1 raw -o - "$BS_PLIST" 2>/dev/null) || return 0
  prog=${prog%/scripts/backup-schedule.sh}
  printf '%s' "$prog"
}

# The settings folder an installed LaunchAgent uses.
plist_settings() {
  local dir
  # plutil prints its "no such key" message on standard output.
  dir=$(plutil -extract EnvironmentVariables.MC_CONFIG_DIR raw -o - "$BS_PLIST" 2>/dev/null) ||
    dir="$HOME/$SETTINGS_DEFAULT_REL"
  printf '%s' "$dir"
}

# --- install ----------------------------------------------------------------

cmd_install() {
  local dry=$1 role out other try
  printf 'Schedule a backup every 6 hours (make backup-schedule%s)\n' "$([ "$dry" -eq 1 ] && printf ' DRY_RUN=1')"
  [ "$(uname -s)" = Darwin ] || refuse "This needs macOS (launchd)" || return 1
  command -v "$BS_LAUNCHCTL" >/dev/null 2>&1 || refuse "launchctl was not found" || return 1

  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  role=$(mac_role)
  # The checks "make backup" runs first. A schedule that would fail every
  # 6 hours is not installed.
  check_destination "$SRV_DATA" "$role" || {
    note "Nothing was installed. Fix the backup folder, then run make backup-schedule again."
    return 1
  }
  command -v docker >/dev/null 2>&1 || refuse "The docker command was not found" || return 1
  pass "The job finds docker in $(show_path "$(dirname "$(command -v docker)")")"

  section "LaunchAgent"
  trap bs_cleanup EXIT
  BS_TMP=$(mktemp -d "${TMPDIR:-/tmp}/mcms-schedule.XXXXXX") || refuse "A temporary folder could not be created" || return 1
  write_plist >"$BS_TMP/agent.plist"
  if ! out=$(plutil -lint "$BS_TMP/agent.plist" 2>&1); then
    refuse "The LaunchAgent file is not valid" "$out"
    return 1
  fi
  info "File: $(show_path "$BS_PLIST")"
  info "Runs: scripts/backup-schedule.sh run, in $(show_path "$SRV_ROOT"), every 6 hours while you are signed in"
  info "Log:  $BS_LOG_REL; a failure also shows a macOS notification"
  printf '\n'
  sed 's/^/    /' "$BS_TMP/agent.plist"
  printf '\n'
  other=""
  if [ -f "$BS_PLIST" ]; then
    other=$(plist_root)
    if [ -n "$other" ] && [ "$other" != "$SRV_ROOT" ]; then
      warn "A schedule is installed for another checkout ($(show_path "$other")); installing moves it here"
    else
      info "A schedule is already installed here; it is replaced"
    fi
  fi
  if [ "$dry" -eq 1 ]; then
    printf '\nDry run: nothing was installed. Run make backup-schedule to install it.\n'
    return 0
  fi

  section "Install"
  mkdir -p "$SRV_ROOT/runtime/logs" "$BS_AGENTS" || refuse "The log or LaunchAgents folder could not be created" || return 1
  if loaded; then
    "$BS_LAUNCHCTL" bootout "$BS_DOMAIN/$BS_LABEL" >/dev/null 2>&1 ||
      refuse "The installed schedule could not be stopped" "Try make backup-unschedule, then this again." || return 1
  fi
  # Written beside the final name, then moved, so launchd never reads half a file.
  cp "$BS_TMP/agent.plist" "$BS_PLIST.new" && chmod 644 "$BS_PLIST.new" && mv -f "$BS_PLIST.new" "$BS_PLIST" ||
    { rm -f "$BS_PLIST.new"; refuse "The LaunchAgent file could not be written"; return 1; }
  pass "Wrote $(show_path "$BS_PLIST")"
  # launchd can refuse a label it has just let go of; try again shortly.
  try=0
  until out=$("$BS_LAUNCHCTL" bootstrap "$BS_DOMAIN" "$BS_PLIST" 2>&1); do
    try=$((try + 1))
    [ "$try" -lt 3 ] || break
    sleep 2
  done
  if [ "$try" -ge 3 ]; then
    refuse "launchctl could not load the schedule" "$out" "The file stays; run make backup-schedule again, or make backup-unschedule."
    return 1
  fi
  # Read back what launchd actually holds.
  out=$("$BS_LAUNCHCTL" print "$BS_DOMAIN/$BS_LABEL" 2>&1) ||
    refuse "launchd does not list the schedule after loading it" || return 1
  if printf '%s\n' "$out" | grep -Eq "run interval = $BS_INTERVAL seconds" &&
    printf '%s\n' "$out" | grep -Fq "$SRV_ROOT/scripts/backup-schedule.sh"; then
    pass "launchd runs it every 6 hours from this checkout ($BS_DOMAIN/$BS_LABEL)"
  else
    fail "launchd loaded the schedule, but not with the expected interval or program"
    return 1
  fi
  printf '\nInstalled. The first scheduled backup runs in about 6 hours, while the server runs.\n'
  printf 'Check it later with make backup-schedule-status or tail %s.\n' "$BS_LOG_REL"
}

# --- uninstall --------------------------------------------------------------

cmd_uninstall() {
  local dry=$1 is_loaded=0 other
  printf 'Remove the scheduled backup (make backup-unschedule%s)\n' "$([ "$dry" -eq 1 ] && printf ' DRY_RUN=1')"
  loaded && is_loaded=1
  if [ ! -e "$BS_PLIST" ] && [ "$is_loaded" -eq 0 ]; then
    pass "No schedule is installed; nothing to do"
    return 0
  fi
  if [ -f "$BS_PLIST" ]; then
    other=$(plist_root)
    [ -z "$other" ] || [ "$other" = "$SRV_ROOT" ] || info "It is the schedule of another checkout: $(show_path "$other")"
  fi
  [ "$is_loaded" -eq 0 ] || info "Stop: $BS_DOMAIN/$BS_LABEL"
  [ ! -e "$BS_PLIST" ] || info "Delete: $(show_path "$BS_PLIST")"
  info "Keep: every backup, and $BS_LOG_REL"
  if [ "$dry" -eq 1 ]; then
    printf '\nDry run: nothing was removed.\n'
    return 0
  fi
  if [ "$is_loaded" -eq 1 ] && ! "$BS_LAUNCHCTL" bootout "$BS_DOMAIN/$BS_LABEL" >/dev/null 2>&1 && loaded; then
    refuse "launchd did not stop the schedule" "Try again, or sign out and in."
    return 1
  fi
  [ "$is_loaded" -eq 0 ] || pass "Stopped the schedule"
  if [ -e "$BS_PLIST" ]; then
    rm -f "$BS_PLIST" || refuse "The LaunchAgent file could not be deleted" || return 1
    pass "Deleted $(show_path "$BS_PLIST")"
  fi
  printf '\nRemoved. No backup was deleted.\n'
}

# --- status -----------------------------------------------------------------

cmd_status() {
  local out other v last
  printf 'Scheduled backup (make backup-schedule-status)\n\n'
  if [ -f "$BS_PLIST" ]; then
    other=$(plist_root)
    if [ "$other" = "$SRV_ROOT" ]; then
      pass "Installed for this checkout: $(show_path "$BS_PLIST")"
      other=$(plist_settings)
      [ "$other" = "$SETTINGS_DIR" ] ||
        warn "It uses another settings folder: $(show_path "$other") ('make backup-schedule' changes it to $(settings_show))"
    else
      warn "Installed for another checkout: $(show_path "${other:-unknown}")"
    fi
  else
    info "Not installed (make backup-schedule installs it)"
  fi
  if out=$("$BS_LAUNCHCTL" print "$BS_DOMAIN/$BS_LABEL" 2>/dev/null); then
    pass "Loaded in launchd ($BS_DOMAIN/$BS_LABEL)"
    v=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*run interval = //p' | head -1)
    [ -z "$v" ] || info "Interval: $v"
    v=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*runs = //p' | head -1)
    [ -z "$v" ] || info "Runs since it was loaded: $v"
    v=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*last exit code = //p' | head -1)
    [ -z "$v" ] || info "Last exit code: $v"
  elif [ -f "$BS_PLIST" ]; then
    warn "The file is there but launchd has not loaded it (sign out and in, or make backup-schedule)"
  fi
  if [ -f "$SRV_ROOT/$BS_LOG_REL" ]; then
    last=$(grep '^scheduled backup: ' "$SRV_ROOT/$BS_LOG_REL" | tail -1)
    info "Last result in $BS_LOG_REL: ${last:-none yet}"
  else
    info "No log yet ($BS_LOG_REL)"
  fi
}

# --- run (the LaunchAgent) --------------------------------------------------

notify() {
  local title=$1 msg=$2
  if [ -n "${BACKUP_SCHEDULE_NOTIFY:-}" ]; then
    "$BACKUP_SCHEDULE_NOTIFY" "$title" "$msg"
  else
    # The text goes in as arguments, never as AppleScript code.
    osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv) sound name "Basso"' \
      -e 'end run' "$title" "$msg" >/dev/null 2>&1
  fi
}

# One result line per run, which status and the tests read.
result() { printf 'scheduled backup: %s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1"; }

failed() {
  result "FAILED: $1"
  notify "Minecraft backup failed" "$1. See $BS_LOG_REL."
  return 1
}

# Decides whether this run backs up. Returns 0 to back up, 3 to skip, 1 on error.
should_back_up() {
  check_overrides || { BS_WHY="the Compose configuration is overridden (see the log)"; return 1; }
  resolve_config || { BS_WHY="the Compose configuration is not valid; run make config"; return 1; }
  if [ "${BACKUP_SCHEDULE_ANY_STATE:-}" = 1 ]; then
    BS_WHY="test mode: backing up whatever the server state"
    return 0
  fi
  docker_running || { BS_WHY="Docker Desktop is not running"; return 3; }
  find_container || { BS_WHY="the server container could not be found; run make inspect"; return 1; }
  [ -n "$SRV_CID" ] || { BS_WHY="the server has no container (make up starts it)"; return 3; }
  container_status "$SRV_CID" || { BS_WHY="the server container could not be inspected"; return 1; }
  [ "$ST_STATUS" = running ] || { BS_WHY="the server is not running ($ST_STATUS)"; return 3; }
  [ "$ST_HEALTH" != starting ] || { BS_WHY="the server is still starting"; return 3; }
  BS_WHY="the server is running"
}

cmd_run() {
  local log="$SRV_ROOT/$BS_LOG_REL" rc reason out
  BS_WHY=""
  mkdir -p "$SRV_ROOT/runtime/logs" || { failed "the log folder could not be created"; return 1; }
  if [ -f "$log" ] && [ "$(($(stat -f %z "$log" 2>/dev/null || echo 0) / 1024))" -gt "$BS_LOG_MAX_KB" ]; then
    mv -f "$log" "$log.1"
  fi
  exec >>"$log" 2>&1
  printf '\n=== %s scheduled backup (%s)\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$BS_LABEL"
  should_back_up
  case $? in
    0) ;;
    3) result "skipped: $BS_WHY"; return 0 ;;
    *) failed "$BS_WHY"; return 1 ;;
  esac
  printf 'Backing up: %s\n' "$BS_WHY"
  # A separate process, with its own traps for "save-on" and cleanup.
  out=$("$SRV_ROOT/scripts/backup.sh" backup scheduled 2>&1)
  rc=$?
  printf '%s\n' "$out"
  if [ "$rc" -eq 0 ]; then
    result "OK, $(printf '%s\n' "$out" | sed -n 's/^saved: //p' | tail -1)"
    return 0
  fi
  reason=$(printf '%s\n' "$out" | sed -n 's/^  FAIL  //p' | head -1)
  failed "${reason:-make backup exited with code $rc}"
}

bs_usage() {
  printf 'Usage: scripts/backup-schedule.sh install [--dry-run] | uninstall [--dry-run] | status | run\n'
}

bs_main() {
  cd "$SRV_ROOT" || exit 1
  case "$#:${1:-}:${2:-}" in
    1:install: | 2:install:--dry-run) cmd_install "$([ $# -eq 2 ] && echo 1 || echo 0)" ;;
    1:uninstall: | 2:uninstall:--dry-run) cmd_uninstall "$([ $# -eq 2 ] && echo 1 || echo 0)" ;;
    1:status:) cmd_status ;;
    1:run:) cmd_run ;;
    1:-h: | 1:--help:) bs_usage ;;
    *)
      bs_usage >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  bs_main "$@"
  exit $?
fi

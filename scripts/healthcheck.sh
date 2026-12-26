#!/bin/bash
# Health check of the server and its backups. Read-only, and it runs only when
# you run it (ADR-011).
#
# Usage:  scripts/healthcheck.sh      Through make:  make health
#
# One line per check, PASS, WARN, or FAIL:
#   - this Mac's record allows it to run the world (ADR-014);
#   - the server container is running and healthy, and was not restarted by
#     Docker after a crash;
#   - the running Java, Minecraft, and Paper versions match the pins;
#   - Docker publishes only TCP 25565, on 127.0.0.1 (so not RCON, 25575);
#   - online mode and the allowlist are on in the running server;
#   - tick rate over 5 minutes: WARN below 18, FAIL below 15;
#   - free disk space, in the same amounts that preflight asks for;
#   - the newest backup matches its checksum, and is not older than 7 hours
#     when the 6-hour schedule is installed;
#   - the last scheduled backup worked.
# A line with "...." is information, not a result.
#
# It changes no file, setting, or container. It asks the running server one
# question ("tps") through RCON inside the container, and reads the RCON
# password nowhere.
#
# Exit code: 0 no FAIL (there may be a WARN), 1 any FAIL, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u

HC_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# The container and version checks (server.sh), the backup folder and archive
# checks (backup.sh), and the schedule (backup-schedule.sh). It sources the rest.
# shellcheck source=backup-schedule.sh
. "$HC_DIR/backup-schedule.sh"
# shellcheck source=lib/recover-common.sh
. "$HC_DIR/lib/recover-common.sh" || exit 1

HC_BIND=127.0.0.1             # the only address allowed before 0.2.0
HC_TPS_WARN=18
HC_TPS_FAIL=15
HC_RCON_TIMEOUT=15
HC_DISK_MIN_GB=20             # MIN_DISK_FREE_GB in preflight.sh
HC_BACKUP_FACTOR=3            # BACKUP_SPACE_FACTOR in preflight.sh
HC_BACKUP_MAX_AGE_S=25200     # 7 hours: one 6-hour interval and some room

HC_WARNED=0
HC_FAILED=0
HC_UP=0                       # 1 when the container is running
HC_HEALTHY=0
HC_SCHEDULED=0                # 1 when this checkout's schedule is installed
HC_NEWEST=""                  # the time stamp of the newest intact backup

# The same lines as server.sh prints, counted.
warn() { HC_WARNED=$((HC_WARNED + 1)); printf '  WARN  %s\n' "$1"; }
fail() { HC_FAILED=$((HC_FAILED + 1)); printf '  FAIL  %s\n' "$1"; }

# Runs a function of the other scripts without its lines or its counts, for a
# check that prints one line of its own. Not a subshell: its variables stay.
quiet() {
  local w=$HC_WARNED f=$HC_FAILED rc
  "$@" >/dev/null 2>&1
  rc=$?
  HC_WARNED=$w
  HC_FAILED=$f
  return "$rc"
}

# --- Checks -----------------------------------------------------------------

# Sets SRV_DATA and the pins. Says nothing when all is well.
hc_config() {
  if ! quiet check_overrides; then
    fail "The Compose configuration is overridden"
    note "Run 'make inspect' to see by what. 'make up' refuses to start."
  fi
  if ! quiet resolve_config; then
    fail "The configuration does not resolve"
    note "Run 'make config' and 'make preflight'."
    SRV_DATA=""
    quiet load_pins
  fi
  # The real server's name, whatever the shell says (as in "make inspect").
  project_name_only
}

hc_record() {
  ws_load
  if ws_allows_play; then
    pass "This Mac may run its world (record: active)"
    if rc_recovered >/dev/null; then
      warn "$(rc_recovered)"
      note "The other Mac must never run this world again. This line stays until the next move."
    fi
  else
    fail "This Mac may run its world"
    note "The record: $(ws_describe)."
    note "$(ws_next)"
  fi
}

hc_server() {
  local n
  if ! command -v docker >/dev/null 2>&1 || ! docker_running; then
    fail "Server running and healthy"
    note "Docker is not running. Start Docker Desktop."
    return
  fi
  if [ -z "$SRV_PROJECT" ] || ! quiet find_container; then
    fail "Server running and healthy"
    note "Its container could not be looked up. Run 'make inspect' and 'docker ps -a'."
    return
  fi
  if [ -z "$SRV_CID" ]; then
    fail "Server running and healthy"
    note "There is no server container. 'make up' starts the server."
    return
  fi
  if ! container_status "$SRV_CID"; then
    fail "Server running and healthy"
    note "The container could not be inspected. Try again."
    return
  fi
  if [ "$ST_STATUS" = running ] && [ "$ST_HEALTH" = healthy ]; then
    pass "Server running and healthy (since $(hc_local_time "$ST_STARTED"))"
    HC_UP=1
    HC_HEALTHY=1
  elif [ "$ST_STATUS" = running ]; then
    fail "Server running and healthy (running, health: $ST_HEALTH)"
    if [ "$ST_HEALTH" = starting ]; then
      note "It is still starting. Try again in a minute."
    else
      note "Run 'make logs' to see why."
    fi
    HC_UP=1
  else
    fail "Server running and healthy (state: $ST_STATUS, exit code $ST_EXIT)"
    if [ "$ST_OOM" = true ]; then note "It ran out of memory."; fi
    note "'make up' starts the server; 'make logs' shows how it stopped."
  fi
  # Docker counts only its own restarts, and starts again from 0 at "make up".
  n=$ST_RESTARTS
  if [ "$n" = 0 ]; then
    pass "No unexpected restart"
  else
    warn "Docker restarted the server $n time(s) after it stopped by itself"
    note "Look for the cause in 'make logs'. The count starts again after 'make stop' and 'make up'."
  fi
}

# The checks that need the running container.
hc_running() {
  local live data mount
  if [ "$HC_UP" -eq 0 ]; then
    info "Not checked while the server is not running: versions, port, allowlist, tick rate"
    return
  fi
  if [ -n "$PIN_JAVA" ] && [ -n "$PIN_MINECRAFT" ] && [ -n "$PIN_PAPER" ]; then
    read_running_versions "$SRV_CID" "$ST_STARTED"
    check_running_versions
  else
    fail "Running versions match the pins"
    note "$SRV_VERSIONS_REL could not be read. Restore it from Git."
  fi

  live=$(docker inspect --format '{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{$p}} {{.HostIp}}:{{.HostPort}}{{println}}{{end}}{{end}}' "$SRV_CID" 2>/dev/null | sed '/^$/d' | tr '\n' ' ')
  if [ "$live" = "$SRV_PORT/tcp $HC_BIND:$SRV_PORT " ]; then
    pass "Open only to this Mac: TCP $SRV_PORT on $HC_BIND (RCON is not published)"
  else
    fail "Open only to this Mac: TCP $SRV_PORT on $HC_BIND"
    note "Docker publishes: ${live:-nothing}"
  fi

  # The folder the running server really uses.
  mount=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$SRV_CID" 2>/dev/null)
  data=${mount:-$SRV_DATA}
  if [ -n "$SRV_DATA" ] && [ "$data" != "$SRV_DATA" ] && ! [ "$data" -ef "$SRV_DATA" ]; then
    warn "The running server uses a different data folder than MC_DATA_DIR"
    note "Backups refuse to run. Run 'make stop' and 'make up', or correct .env."
  fi
  check_access_properties "$data" || note "Run 'make stop', then 'make up', which turns them on again."

  if [ "$HC_HEALTHY" -eq 1 ]; then
    hc_tick_rate
  else
    info "Not checked until the server is healthy: tick rate"
  fi
}

# Paper answers "TPS from last 1m, 5m, 15m: 20.0, 20.0, 20.0", with colours, and
# a "*" before a value above 20.
hc_tick_rate() {
  local tps
  BK_CID=$SRV_CID
  if ! rcon "$HC_RCON_TIMEOUT" tps; then
    fail "Tick rate"
    note "The server did not answer through RCON, which backups need too. Run 'make logs'."
    return
  fi
  tps=$(printf '%s\n' "$BK_OUT" | perl -pe 's/\e\[[0-9;]*m//g' |
    sed -n 's/.*TPS from last 1m, 5m, 15m:[ *]*[0-9.]*,[ *]*\([0-9][0-9]*\.\{0,1\}[0-9]*\),.*/\1/p' | head -1)
  if [ -z "$tps" ]; then
    warn "Tick rate could not be read from the server's answer"
  elif awk -v t="$tps" -v m="$HC_TPS_FAIL" 'BEGIN { exit !(t < m) }'; then
    fail "Tick rate $tps over 5 minutes (normal: 20; at least $HC_TPS_FAIL is needed)"
    note "The game runs slowly for everyone. Check what else uses this Mac, then 'make logs'."
  elif awk -v t="$tps" -v m="$HC_TPS_WARN" 'BEGIN { exit !(t < m) }'; then
    warn "Tick rate $tps over 5 minutes (normal: 20)"
    note "The game may feel slow. Check what else uses this Mac."
  else
    pass "Tick rate $tps over 5 minutes (normal: 20)"
  fi
}

# The disk with the world, and the one with Docker's own disk image (the home
# folder), which is often the same.
hc_disk() {
  local kb home_kb
  home_kb=$(bdest_free_kb "$HOME")
  kb=$home_kb
  if [ -n "$SRV_DATA" ] && [ -d "$SRV_DATA" ]; then
    kb=$(bdest_free_kb "$SRV_DATA")
  fi
  case "$kb:$home_kb" in
    :* | *: | *[!0-9:]*) warn "Free disk space could not be read"; return ;;
  esac
  [ "$home_kb" -ge "$kb" ] || kb=$home_kb
  kb=$((kb * 1024 / 1000000000))
  if [ "$kb" -ge "$HC_DISK_MIN_GB" ]; then
    pass "Free disk space: $kb GB (at least $HC_DISK_MIN_GB GB needed)"
  else
    fail "Free disk space: $kb GB (at least $HC_DISK_MIN_GB GB needed)"
    note "A full disk during a world save can damage the world. 'make up' refuses to start below this."
  fi
}

hc_schedule() {
  local root
  if [ ! -f "$BS_PLIST" ]; then
    info "No scheduled backup is installed ('make backup-schedule' installs it)"
    return
  fi
  root=$(plist_root)
  if [ "$root" != "$SRV_ROOT" ]; then
    warn "The scheduled backup belongs to another checkout: $(show_path "${root:-unknown}")"
    note "It does not back up the server of this checkout. 'make backup-schedule' moves it here."
    return
  fi
  HC_SCHEDULED=1
  if loaded; then
    pass "Scheduled backup installed, every 6 hours"
  else
    warn "The scheduled backup is installed, but macOS has not loaded it"
    note "Sign out and in, or run 'make backup-schedule'."
  fi
}

hc_newest_backup() {
  local name made age text free need
  if ! quiet find_destination; then
    fail "Newest backup"
    note "The backup folder (MC_BACKUP_DIR) is not set, not connected, or cannot be read. Run 'make preflight'."
    return
  fi
  name=$(ar_list "$BK_DEST" | head -1)
  if [ -z "$name" ]; then
    warn "There is no backup yet"
    note "Run 'make backup'."
    return
  fi
  ar_parse_name "$name"
  ar_check_sum "$BK_DEST/$name"
  case $? in
    0) HC_NEWEST=$AR_STAMP ;;
    1)
      fail "Newest backup matches its checksum"
      note "$name may be damaged. Run 'make backup', then 'make backups'."
      return
      ;;
    *)
      fail "Newest backup matches its checksum"
      note "$name has no checksum file. Run 'make backup', then 'make backups'."
      return
      ;;
  esac
  made=$(date -j -f '%Y%m%d-%H%M%S' "$AR_STAMP" +%s 2>/dev/null)
  age=$(($(date +%s) - ${made:-0}))
  if [ -z "$made" ] || [ "$age" -lt -300 ]; then
    warn "The newest backup is dated in the future ($name)"
    note "Check this Mac's date and time."
    return
  fi
  [ "$age" -ge 0 ] || age=0
  text="$((age / 3600)) h $((age % 3600 / 60)) min old"
  [ "$age" -lt 172800 ] || text="$((age / 86400)) days old"
  if [ "$HC_SCHEDULED" -eq 1 ] && [ "$age" -gt "$HC_BACKUP_MAX_AGE_S" ]; then
    warn "Newest backup is $text, though one is scheduled every 6 hours (checksum OK)"
    note "Normal after the server was stopped or the Mac slept. 'make backup' takes one now."
  else
    pass "Newest backup is $text (checksum OK)"
  fi
  free=$(bdest_free_kb "$BK_DEST")
  need=$(($(file_kb "$BK_DEST/$name") * HC_BACKUP_FACTOR))
  if ! [ "${free:-x}" -ge 0 ] 2>/dev/null; then
    warn "Free space in the backup folder could not be read"
  elif [ "$free" -lt "$need" ]; then
    fail "Free space in the backup folder: $(mb "$free") ($(mb "$need") needed)"
    note "The next backup will not run. Free some space there."
  else
    pass "Free space in the backup folder: $(mb "$free") ($(mb "$need") needed)"
  fi
}

# The last scheduled run that did not skip. A skip (the server was stopped) says
# nothing about backups and must not hide a failure before it.
hc_last_scheduled() {
  local line when
  line=$(cat "$SRV_ROOT/$BS_LOG_REL.1" "$SRV_ROOT/$BS_LOG_REL" 2>/dev/null |
    grep -E '^scheduled backup: [0-9: -]+ (OK|FAILED)' | tail -1)
  if [ -z "$line" ]; then
    [ "$HC_SCHEDULED" -eq 0 ] || info "No scheduled backup has run yet"
    return
  fi
  line=${line#scheduled backup: }
  when=${line:0:19}
  case "$line" in
    *" OK"*) pass "Last scheduled backup worked ($when)" ;;
    *)
      # A good backup since then means the cause is probably gone.
      if [ -n "$HC_NEWEST" ] && [[ "$HC_NEWEST" > "$(printf '%s' "$when" | tr -d ':-' | tr ' ' '-')" ]]; then
        warn "The last scheduled backup failed ($when), but a newer backup is intact"
      else
        fail "The last scheduled backup failed ($when)"
      fi
      note "${line#*FAILED: }. See $BS_LOG_REL."
      ;;
  esac
}

hc_local_time() { # hc_local_time 2026-12-22T15:23:59.1Z
  local s
  s=$(date -j -u -f '%Y-%m-%dT%H:%M:%S' "${1%%.*}" +%s 2>/dev/null) && date -r "$s" '+%Y-%m-%d %H:%M' || printf 'unknown'
}

hc_main() {
  if [ $# -gt 0 ]; then
    case "$1" in
      -h | --help) printf 'Usage: scripts/healthcheck.sh   (make health)\n'; return 0 ;;
    esac
    printf 'Usage: scripts/healthcheck.sh   (make health)\n' >&2
    return 2
  fi
  cd "$SRV_ROOT" || return 1
  printf 'Health check (make health), %s, read-only\n' "$(date '+%Y-%m-%d %H:%M')"
  section "Server"
  hc_config
  hc_record
  hc_server
  hc_running
  section "Disk and backups"
  hc_disk
  hc_schedule
  hc_newest_backup
  hc_last_scheduled
  if [ "$HC_FAILED" -gt 0 ]; then
    printf '\nhealth: PROBLEM, %s failed, %s warning(s)\n' "$HC_FAILED" "$HC_WARNED"
    return 1
  fi
  if [ "$HC_WARNED" -gt 0 ]; then
    printf '\nhealth: OK, with %s warning(s)\n' "$HC_WARNED"
  else
    printf '\nhealth: OK\n'
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  hc_main "$@"
  exit $?
fi

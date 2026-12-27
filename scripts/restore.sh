#!/bin/bash
# Puts a backup back as the live world (ADR-009).
#
# Usage (through make):
#   make restore BACKUP=<file>     a path, or a file name in MC_BACKUP_DIR
# ALLOW_VERSION_CHANGE=1 accepts a backup made with older versions than
# config/versions.env; the next 'make up' then upgrades that world for good.
#
# Only while this Mac may run its world (its record says "active", ADR-014), and
# only a backup of that world, by its world ID. A backup from before 0.1.1 has no
# ID and needs a typed confirmation.
#
# Order, so that the live world is never at risk:
#   1. Refuse without that record, while the server runs, or while any container
#      uses the folder.
#   2. Verify the backup, unpack it next to the data folder, and check every file.
#   3. Only then rename the current data folder to
#      <folder>.before-restore-<time>, and put the new one in its place.
# The old folder is never deleted or changed. If a step fails, the data folder is
# left, or put back, as it was. Nothing is started: run 'make up' afterwards.
#
# Exit code: 0 restored, 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

RS_SCRIPTS=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# shellcheck source=scripts/server.sh
. "$RS_SCRIPTS/server.sh" || exit 1
# shellcheck source=scripts/lib/restore-common.sh
. "$RS_SCRIPTS/lib/restore-common.sh" || exit 1

RS_STAGE=""    # the folder this run unpacks into, removed on any failure
RS_COMMAND="make restore"
RS_OVER_MARKER=0  # 1: the restored world may take the place of a move's marker
RS_OLD=""      # where rs_run kept the previous data folder

rs_cleanup() {
  trap '' INT TERM
  case "$RS_STAGE" in
    */?*.restoring-????????-??????) rm -rf "$RS_STAGE" ;;
  esac
  RS_STAGE=""
}

# Refuses unless the server is stopped and nothing else uses the data folder.
rs_check_stopped() {
  docker_running || refuse "Docker is not running, so it cannot be checked that the server is stopped" \
    "Start Docker Desktop, then try again." || return 1
  find_container || return 1
  if [ -n "$SRV_CID" ]; then
    container_status "$SRV_CID" || return 1
    case "$ST_STATUS" in
      created | exited) ;;
      *)
        refuse "The server is $ST_STATUS" "Run 'make stop' first, then '$RS_COMMAND' again. Nothing was changed."
        return 1
        ;;
    esac
  fi
  pass "The server is stopped"
  [ ! -d "$SRV_DATA" ] || check_no_other_user "$SRV_CID"
}

# May this Mac's world be replaced? Asked first, and once more just before the
# folders change. Only scripts/recover.sh (make world-recover), which sources this
# file, puts others in the place of these two and rs_check_world.
rs_may_start() { check_may_play; }
rs_may_replace() { record_still_allows up; }

# Is this backup one of this Mac's own world? After unpack_backup.
rs_check_world() {
  if [ -z "$MF_WORLD_ID" ]; then
    warn "This backup does not say which world it holds: it was made before 0.1.1, or without a world record"
    note "Restore it only if it is a backup of this Mac's own world. A world that moved to another Mac must not be opened here."
    ws_typed "$WS_OWN_PHRASE" || return 1
    pass "Confirmed by you: a backup of this Mac's own world"
    return 0
  fi
  if [ "$MF_WORLD_ID" != "$SRV_WORLD_ID" ]; then
    refuse "The backup is of another world than the one this Mac runs" \
      "World ID in the backup: $(printf '%.40s' "$MF_WORLD_ID" | tr -cd 'a-zA-Z0-9-'). This Mac: $SRV_WORLD_ID." \
      "Only one Mac may run a world. To bring a world here from another Mac, use 'make move-prepare'."
    return 1
  fi
  pass "The backup is of this Mac's own world (same world ID)"
}

rs_swap() {
  local old=$1
  # From here to the end of the swap, Control-C waits.
  trap '' INT TERM
  if [ -n "$old" ]; then
    if [ -e "$old" ] || [ -L "$old" ] || ! mv "$SRV_DATA" "$old"; then
      refuse "The current data folder could not be renamed to $(show_path "$old")" "Nothing was changed."
      return 1
    fi
  fi
  if [ -e "$SRV_DATA" ] || [ -L "$SRV_DATA" ] || ! mv "$RS_STAGE/data" "$SRV_DATA"; then
    fail "The restored folder could not be put in place"
    if [ -z "$old" ]; then
      note "Nothing was changed."
    elif [ ! -e "$SRV_DATA" ] && mv "$old" "$SRV_DATA"; then
      note "The previous data folder was put back. Nothing was changed."
    else
      note "Your previous world is safe in $(show_path "$old"). Rename it back to $(show_path "$SRV_DATA")."
    fi
    return 1
  fi
}

rs_run() {
  local p now old="" left parent marker=0
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  p=$(show_path "$SRV_DATA")
  pass "Data folder: $p"

  # Until the end: no server starts, and no move begins, while folders change.
  ws_lock || return 1

  section "World record"
  rs_may_start || return 1

  section "Server"
  rs_check_stopped || return 1

  section "Data folder"
  world_state "$SRV_DATA"
  case "$SRV_STATE" in
    missing) info "No data folder yet at $p; the restore creates it" ;;
    moved)
      if [ "$RS_OVER_MARKER" -ne 1 ]; then
        refuse_state_for_up
        return 1
      fi
      marker=1
      info "The world that was here moved to another Mac; the restored one takes the place of the file it left"
      ;;
    broken-link | not-folder | unreadable)
      refuse_state_for_up
      return 1
      ;;
    *)
      if [ -L "$SRV_DATA" ]; then
        refuse "The data folder is a link: $p" "Set MC_DATA_DIR in .env to the real folder, then try again."
        return 1
      fi
      ;;
  esac
  parent=${SRV_DATA%/*}
  if on_unmounted_volume "$SRV_DATA"; then
    refuse "The drive for the data folder is not connected: $p" "Connect the drive, then try again."
    return 1
  fi
  case "$SRV_DATA" in
    "$SRV_ROOT"/runtime/?*) mkdir -p "$parent" || return 1 ;;
  esac
  if [ ! -d "$parent" ] || [ ! -w "$parent" ]; then
    refuse "The folder that holds the data folder is missing or not writable: $(show_path "$parent")" \
      "Check MC_DATA_DIR in .env."
    return 1
  fi
  now=$(date +%Y%m%d-%H%M%S)
  if [ "$SRV_STATE" != missing ]; then
    old="$SRV_DATA.before-restore-$now"
    if [ -e "$old" ] || [ -L "$old" ]; then
      refuse "$(show_path "$old") already exists" "Wait a second, then try again."
      return 1
    fi
    [ "$marker" -eq 1 ] || pass "The current folder will be kept as $(show_path "$old")"
  fi

  section "Backup"
  find_backup "$BACKUP" || return 1
  case "$RST_ARCHIVE" in
    "$SRV_DATA"/*)
      refuse "The backup is inside the data folder" "Move it somewhere else first."
      return 1
      ;;
  esac
  check_archive || return 1
  check_space "$parent" 512 || return 1
  load_pins || return 1

  section "Unpack next to the data folder"
  RS_STAGE="$SRV_DATA.restoring-$now"
  if ! mkdir "$RS_STAGE"; then
    RS_STAGE=""
    refuse "Could not create a folder in $(show_path "$parent")"
    return 1
  fi
  unpack_backup "$RS_STAGE" || return 1
  rs_check_world || return 1
  check_pins_match || return 1
  left=$(left_in_files "$RS_STAGE")
  if [ -n "$left" ]; then
    warn "The backup holds files it should leave out: $(printf '%s' "$left" | tr '\n' ',')"
    note "The restore continues. Do not share this backup."
  fi

  section "Replace the live world"
  # Again, because unpacking can take a while.
  rs_may_replace || return 1
  rs_check_stopped || return 1
  rs_swap "$old" || return 1
  world_state "$SRV_DATA"
  if [ "$SRV_STATE" != world ]; then
    refuse "The restored world cannot be read: $p" "${old:+Your previous world is in $(show_path "$old").}"
    return 1
  fi
  pass "Restored ${RST_ARCHIVE##*/} to $p"
  [ "$marker" -eq 0 ] || ! ws_remove_marker "$old" || old=""
  [ -z "$old" ] || pass "The previous folder is kept: $(show_path "$old")"
  RS_OLD=$old
}

rs_done() {
  printf '\nrestore: done. Nothing was started. Run '"'"'make up'"'"' to start the restored world.\n'
  if [ -n "$RS_OLD" ]; then
    printf 'When you are sure the restored world is right, you can delete the previous folder yourself.\n'
  fi
}

rs_main() {
  cd "$SRV_ROOT" || return 1
  if [ $# -ne 0 ] || [ -z "${BACKUP:-}" ]; then
    printf 'Usage: make restore BACKUP=<file>   (a path, or a file name in MC_BACKUP_DIR)\n' >&2
    return 2
  fi
  trap rs_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  printf 'Restore a backup as the live world (make restore)\n'
  rs_run && rs_done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  rs_main "$@"
  exit $?
fi

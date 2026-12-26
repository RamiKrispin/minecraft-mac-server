#!/bin/bash
# The emergency way past the block on play (ADR-014).
#
# Usage (through make):
#   make world-recover BACKUP=<file>   The other Mac is lost or broken, or this Mac
#                                      was replaced or reinstalled: restores that
#                                      backup, then lets this Mac run its world
#   make world-recover                 The record is lost or damaged, and the world
#                                      is still in the data folder: repairs the record
#
# Every other command needs a proof from the other Mac. This one asks the
# operator, because that Mac can no longer answer. A wrong answer can open the same
# world on two Macs, and two worlds that were both played on cannot be merged. So
# it is never suggested as a retry, or as a way to give a move up.
#
# It changes nothing before the whole sentence is typed. No switch answers it.
#
# It refuses while the server runs, and when another command is the right one:
#   active      nothing to recover          retired    make move-cancel or move-out
#   placing     make move-in finishes it    creating   make data-init finishes it
# and for a record from a newer release, or a Mac that cannot be identified.
#
# The restore is the one of make restore, with every check except the two that ask
# the record. The record says "active" last, when the world is in the data folder.
# A stop before that leaves play blocked, and the same command goes on from there.
# Nothing is deleted: the folder that was there becomes .before-restore-<time>, and
# a record that cannot be used becomes world-state.replaced-<time>.
#
# The record keeps the date and what was done. make health and make move-status
# show it as a warning until the next move.
#
# Exit code: 0 done, 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u

RC_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# The server functions, and the restore with its checks.
# shellcheck source=restore.sh
. "$RC_DIR/restore.sh" || exit 1
# shellcheck source=lib/recover-common.sh
. "$RC_DIR/lib/recover-common.sh" || exit 1

RC_PHRASE="the other Mac will never run this world again"
RC_LOCK="$SETTINGS_DIR/.move-lock"     # shared with the move commands
RC_LOCKED=0
RC_SEEN=""              # the record as it was when the operator was asked
RC_ID=""                # the world ID that the record gets
RC_FROM=""              # where RC_ID comes from, for the screen
RC_KNOWN=""             # the world ID that the record is sure of, or ""
RC_MACS=""              # the Macs whose backups count as this Mac's own

rc_cleanup() {
  rs_cleanup
  if [ "$RC_LOCKED" -eq 1 ]; then
    rm -f "${RC_LOCK:?}/pid"
    rmdir "$RC_LOCK" 2>/dev/null
  fi
}

# One command at a time that changes the record of this settings folder.
rc_lock() {
  local pid
  if ! mkdir "$RC_LOCK" 2>/dev/null; then
    [ -d "$RC_LOCK" ] || refuse "The settings folder cannot be written: $(settings_show)" || return 1
    pid=$(cat "$RC_LOCK/pid" 2>/dev/null)
    if [ -z "$pid" ]; then
      # Another command may be between its mkdir and writing its number.
      sleep 2
      pid=$(cat "$RC_LOCK/pid" 2>/dev/null)
    fi
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      refuse "Another move command is running (process $pid)" "Wait for it to finish, then try again."
      return 1
    fi
    note "A command that did not finish left its lock behind; taking it over."
    rm -f "${RC_LOCK:?}/pid"
    rmdir "$RC_LOCK" 2>/dev/null
    mkdir "$RC_LOCK" 2>/dev/null || refuse "Another move command is running" "Wait for it to finish, then try again." || return 1
  fi
  RC_LOCKED=1
  printf '%s\n' "$$" >"$RC_LOCK/pid"
}

# The record file as it is now, whatever it is: a good one, a damaged one, none.
rc_record_print() { { ls -ldT "$WS_FILE" && cat "$WS_FILE"; } 2>/dev/null | shasum | cut -c1-40; }

# --- What is known ----------------------------------------------------------------

# Is this the right command for this record? After ws_load. Sets RC_KNOWN and
# RC_MACS.
rc_check_record() {
  local me
  me=$(ar_mac_id)
  RC_MACS=$me
  case "$WS_STATUS:$WS_STATE" in
    ok:active)
      refuse "There is nothing to recover: this Mac may run its world" \
        "To start it: 'make up'. To go back to a backup: 'make restore BACKUP=<file>'."
      return 1
      ;;
    ok:placing)
      refuse "A move to this Mac is at its last step, and only has to be finished" \
        "Run the same 'make move-in' command again. The world is already meant for this Mac."
      return 1
      ;;
    ok:retired)
      refuse "A move from this Mac is open, and no other Mac can have the world yet" \
        "Run 'make move-cancel' to keep the world here, or 'make move-out' again, as before, to finish the move."
      return 1
      ;;
    ok:creating)
      refuse "The first world of this Mac is not finished" "Run 'make data-init' again to finish it."
      return 1
      ;;
    ok:handed-off) RC_KNOWN=$WS_WORLD ;;
    ok:setup-incomplete | ok:aborted | missing:* | damaged:* | unreadable:*) ;;
    foreign:*)
      # The settings of a Mac that this one replaces. That record is complete, so
      # it can say which world it was, but not that this Mac may run it.
      RC_MACS="$me $(ws_doc_get mac_id)"
      [ "$(ws_doc_get state)" != active ] || RC_KNOWN=$(ws_doc_get world_id)
      ;;
    *)
      ws_refuse
      return 1
      ;;
  esac
  if ! ws_valid_mac "$me"; then
    refuse "This Mac could not be identified" "Restart the Mac, then try again."
    return 1
  fi
}

# "2026-12-26 12:00" from the time in a backup's name.
rc_backup_time() {
  ar_parse_name "$1" || return 1
  date -j -f %Y%m%d-%H%M%S "$AR_STAMP" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '%s' "$AR_STAMP"
}

rc_show() {
  local store newest holds
  printf '  State:          %s\n' "$(ws_describe)"
  [ -z "$RC_KNOWN" ] || printf '  World ID:       %s\n' "$RC_KNOWN"
  case "$SRV_STATE" in
    world) holds="holds a saved world" ;;
    missing) holds="does not exist" ;;
    empty) holds="is empty" ;;
    *) holds="holds no readable world" ;;
  esac
  printf '  Data folder:    %s (%s)\n' "$(show_path "$SRV_DATA")" "$holds"
  store=$(backup_dir_path)
  newest=""
  [ -z "$store" ] || [ ! -d "$store" ] || newest=$(ar_list "$store" | head -1)
  if [ -n "$newest" ]; then
    printf '  Newest backup:  %s (%s)\n' "$(rc_backup_time "$newest")" "$newest"
  else
    printf '  Newest backup:  none found in the backup folder\n'
  fi
}

rc_confirm() {
  section "Confirm"
  info "Only for a Mac that is lost or broken, or for a record that is lost or damaged."
  note "This Mac cannot ask the other one. If that Mac still works, or may come back into use, stop here:"
  note "two copies of a world that were both played on cannot be merged."
  if [ "$WS_STATE" = handed-off ]; then
    note "The world was handed to another Mac. What was played there since is lost, unless you have its backup."
  elif [ "$WS_STATE" = setup-incomplete ]; then
    note "A move to this Mac is open. If the old Mac still works, finish it with 'make move-in', or give it up with 'make move-abort'."
  fi
  ws_typed "$RC_PHRASE"
}

# --- Which world is it? ---------------------------------------------------------------

# For a repair: finds the ID of the world in the data folder. Sets RC_ID and
# RC_FROM. Never guesses between two worlds.
rc_find_id() {
  local store all list ids n name id level
  if [ -n "$RC_KNOWN" ]; then
    RC_ID=$RC_KNOWN
    RC_FROM="from the record"
    return 0
  fi
  store=$(backup_dir_path)
  if [ -z "$store" ] || [ ! -d "$store" ] || [ ! -r "$store" ]; then
    refuse "The backup folder cannot be read, and only the backups say which world this is" \
      "Connect its drive, or correct MC_BACKUP_DIR in .env, then try again. Otherwise 'make restore' would refuse your backups later."
    return 1
  fi
  # The surest answer: a backup, of any Mac, that holds the very same level.dat.
  # That is also what a stopped run with BACKUP= leaves behind.
  all=$(rc_own_backups "$store")
  level=$(ar_sha "$SRV_DATA/$SRV_WORLD/level.dat")
  while IFS=$'\t' read -r id name; do
    if [ -n "$id" ] && ar_manifest "$store/$name" | grep -qxF "$level  data/$SRV_WORLD/level.dat" && ar_check_sum "$store/$name"; then
      RC_ID=$id
      RC_FROM="from $name, which holds this very world"
      return 0
    fi
  done <<EOF
$all
EOF
  # shellcheck disable=SC2086
  list=$(rc_own_backups "$store" $RC_MACS)
  ids=$(printf '%s\n' "$list" | cut -f1 | sed '/^$/d' | sort -u)
  n=$(printf '%s\n' "$ids" | grep -c .)
  if [ "$n" -gt 1 ]; then
    refuse "The backups of this Mac are of $n worlds, so it is not certain which one is in the data folder"
    for id in $ids; do
      note "$id: newest is $(printf '%s\n' "$list" | awk -F'\t' -v i="$id" '$1 == i { print $2; exit }')"
    done
    note "Name the backup of the right world: make world-recover BACKUP=<file>. It is restored, and the folder that is there now is kept."
    return 1
  fi
  while IFS=$'\t' read -r id name; do
    [ -n "$id" ] || continue
    if ar_check_sum "$store/$name"; then
      RC_ID=$id
      RC_FROM="from this Mac's newest undamaged backup, $name"
      return 0
    fi
  done <<EOF
$list
EOF
  if [ "$n" -gt 0 ]; then
    refuse "Every backup that names this Mac's world is damaged" "Run 'make backups'. If a good one is elsewhere, use make world-recover BACKUP=<file>."
    return 1
  fi
  RC_ID=$(ws_new_world_id) || refuse "A world ID could not be made" || return 1
  RC_FROM="new, because no backup of this Mac names its world"
  if [ -n "$all" ]; then
    warn "Backups that another Mac made are in the backup folder, and they name a world"
    note "If this is that world, stop here and use make world-recover BACKUP=<file>. With a new ID, 'make restore' refuses those backups."
  fi
}

# --- The restore, without the record ------------------------------------------------------

# These three take the place of the ones in scripts/restore.sh, where they ask the
# record. Only this file does that; make restore keeps its own.
rs_may_start() {
  check_not_shut_away || return 1
  pass "You confirmed that no other Mac will run this world"
}
rs_check_world() {
  if [ -n "$MF_WORLD_ID" ]; then
    if ! ws_valid_world_id "$MF_WORLD_ID"; then
      refuse "The world ID in the backup is not valid" "Use another backup."
      return 1
    fi
    if [ "$WS_STATE" = handed-off ] && [ "$MF_WORLD_ID" != "$RC_KNOWN" ]; then
      refuse "The backup is of another world than the one that this Mac handed over" \
        "This Mac's world: $RC_KNOWN. For another world, use another settings folder (MC_CONFIG_DIR)."
      return 1
    fi
    RC_ID=$MF_WORLD_ID
    RC_FROM="from the backup"
    pass "The backup names its world: $RC_ID"
    return 0
  fi
  warn "This backup does not say which world it holds: it was made before 0.1.1, or without a world record"
  ws_typed "$WS_OWN_PHRASE" || return 1
  if [ -n "$RC_KNOWN" ]; then
    RC_ID=$RC_KNOWN
    RC_FROM="from the record"
  else
    RC_ID=$(ws_new_world_id) || refuse "A world ID could not be made" || return 1
    RC_FROM="new, because the backup names none"
  fi
}
rs_may_replace() {
  [ "$(rc_record_print)" = "$RC_SEEN" ] ||
    refuse "The world record changed while the backup was being prepared" "Nothing was changed. Run 'make move-status'."
}

# --- Opening play ------------------------------------------------------------------------------

# rc_open WHAT: the record says that this Mac runs the world RC_ID.
rc_open() {
  local step aside
  step="recovered-$(date +%Y%m%d)-$1"
  section "World record"
  world_state "$SRV_DATA"
  if [ "$SRV_STATE" != world ]; then
    refuse "The world in the data folder cannot be read: $(show_path "$SRV_DATA")"
    return 1
  fi
  if [ "$(rc_record_print)" != "$RC_SEEN" ]; then
    refuse "The world record changed in the meantime" "Play stays as that record says. Run 'make move-status'."
    return 1
  fi
  ws_load
  case "$WS_STATUS" in
    ok) ws_update active "$RC_ID" none "$step" ;;
    missing) ws_create active "$RC_ID" none "$step" ;;
    *)
      aside="$WS_FILE.replaced-$(date +%Y%m%d-%H%M%S)"
      if [ -e "$aside" ] || [ -L "$aside" ] || ! mv "$WS_FILE" "$aside"; then
        refuse "The record that cannot be used could not be renamed: $(show_path "$WS_FILE")"
        return 1
      fi
      note "The record that could not be used is kept: $(show_path "$aside")"
      ws_create active "$RC_ID" none "$step"
      ;;
  esac || {
    refuse "The world record could not be written: $WS_ERROR" "Play stays blocked. Run the same command again."
    return 1
  }
  pass "Recorded: this Mac runs this world (world ID $RC_FROM)"
}

# Is the world of BACKUP in the data folder already, from a run that was stopped?
rc_already_there() {
  local manifest
  [ "$SRV_STATE" = world ] && rc_holds "$SRV_DATA" "$RST_ARCHIVE" || return 1
  manifest=$(ar_manifest "$RST_ARCHIVE")
  rc_mf() { printf '%s\n' "$manifest" | ar_manifest_get "$1"; }
  MF_WORLD_ID=$(rc_mf world_id) MF_REPO=$(rc_mf repository_version) MF_IMAGE=$(rc_mf MINECRAFT_IMAGE)
  MF_MINECRAFT=$(rc_mf MINECRAFT_VERSION) MF_PAPER=$(rc_mf PAPER_BUILD) MF_JAVA=$(rc_mf JAVA_MAJOR)
}

# What the backup says about itself, before the operator is asked.
rc_show_backup() {
  local id
  id=$(ar_manifest "$RST_ARCHIVE" | ar_manifest_get world_id)
  ws_valid_world_id "$id" || id="not named (made before 0.1.1, or without a world record)"
  printf '  This backup:    %s, world ID %s\n' "$(rc_backup_time "${RST_ARCHIVE##*/}")" "$id"
}

rc_run() {
  printf 'Let this Mac run its world without the other Mac (make world-recover)\n'
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  check_not_shut_away || return 1
  pass "Data folder: $(show_path "$SRV_DATA")"
  rc_lock || return 1

  section "What is known"
  ws_load
  rc_check_record || return 1
  RC_SEEN=$(rc_record_print)
  world_state "$SRV_DATA"
  rc_show
  rs_check_stopped || return 1

  if [ -n "${BACKUP:-}" ]; then
    find_backup "$BACKUP" || return 1
    check_archive || return 1
    rc_show_backup
    rc_confirm || return 1
    if rc_already_there; then
      pass "The data folder holds exactly this backup already"
      rs_check_world || return 1
      load_pins || return 1
      check_pins_match || return 1
      # Again: the question may have waited for a long time.
      rs_check_stopped || return 1
    else
      rs_run || return 1
    fi
    rc_open restored || return 1
  else
    if [ "$SRV_STATE" != world ]; then
      refuse "There is no saved world in the data folder to go on with: $(show_path "$SRV_DATA")" \
        "Name a backup: make world-recover BACKUP=<file>. 'make backups' lists them." \
        "If the folder is on an external drive, connect it. Check MC_DATA_DIR in .env."
      return 1
    fi
    rc_find_id || return 1
    printf '  This world:     %s\n                  (%s)\n' "$RC_ID" "$RC_FROM"
    rc_confirm || return 1
    # Again: the question may have waited for a long time.
    rs_check_stopped || return 1
    rc_open repaired || return 1
  fi
  printf "\nworld-recover: done. Nothing was started. Next: 'make up', look at the world, then 'make backup'.\n"
  printf 'If the other Mac turns up again, do not start its server: its world is an old copy now.\n'
}

rc_main() {
  cd "$SRV_ROOT" || return 1
  if [ $# -ne 0 ]; then
    printf 'Usage: make world-recover [BACKUP=<file>]\n' >&2
    return 2
  fi
  # shellcheck disable=SC2034 # read by restore.sh
  RS_COMMAND="make world-recover"
  trap rc_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  rc_run
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  rc_main "$@"
  exit $?
fi

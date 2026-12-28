#!/bin/bash
# May this Mac run its world? (ADR-014)
#
# Usage:
#   scripts/world.sh claim    once, on a Mac that ran its world before 0.1.1:
#                             record that this Mac runs it
#   scripts/world.sh status   read-only: the record, what a move left here, and
#                             the next command
# Through make:  make world-claim | make move-status
#
# "claim" writes a record only when there is none, the data folder holds a saved
# world, nothing from a move between Macs is here, no backup of this Mac names its
# world (then the record was lost: make world-recover), and the operator types that
# no other Mac runs this world. It never replaces a record, also not a damaged one,
# and it does not touch the world or the server, which may be running.
#
# Exit code: 0 done (status: always), 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u

WD_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# shellcheck source=server.sh
. "$WD_DIR/server.sh" || exit 1
# shellcheck source=lib/recover-common.sh
. "$WD_DIR/lib/recover-common.sh" || exit 1
# shellcheck source=lib/move-transfer.sh
. "$WD_DIR/lib/move-transfer.sh" || exit 1

wd_claim() {
  local id store
  printf 'Record that this Mac runs its world (make world-claim)\n'
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  pass "Data folder: $(show_path "$SRV_DATA")"

  section "World record"
  ws_lock || return 1
  ws_load
  if ws_allows_play; then
    pass "This Mac already has its record. Nothing to do; nothing was changed."
    note "$(ws_next)"
    return 0
  fi
  if [ "$WS_STATUS" != missing ]; then
    ws_refuse
    return 1
  fi
  check_not_shut_away || return 1
  check_no_move_traces || return 1
  world_state "$SRV_DATA"
  if [ "$SRV_STATE" != world ]; then
    refuse_state_for_up
    return 1
  fi
  # A lost record, or a move, may show only in the backup folder.
  store=$(backup_dir_path)
  if [ -n "$store" ] && { [ ! -d "$store" ] || [ ! -r "$store" ]; }; then
    refuse "The backup folder cannot be read, and it may say that this world had a record or moved: $(show_path "$store")" \
      "Connect its drive, or correct MC_BACKUP_DIR in .env, then try again."
    return 1
  fi
  # A new ID would make "make restore" refuse the backups that name this world.
  if [ -n "$(rc_own_backups "$store" "$(ar_mac_id)")" ]; then
    refuse "This Mac had a record before: its backups name their world" \
      "The record was lost. 'make world-claim' is only for a setup from before 0.1.1." \
      "If no other Mac will run this world, 'make world-recover' writes the record again, for the same world."
    return 1
  fi
  pass "No record yet, and a saved world at $(show_path "$SRV_DATA")/$SRV_WORLD"

  section "Confirm"
  info "Only one Mac may run a world. If this world was copied or moved to another Mac and is played there, stop now."
  ws_typed "$WS_CLAIM_PHRASE" || return 1
  # Again: the question may have waited for a long time.
  check_no_move_traces || return 1
  id=$(ws_new_world_id) || refuse "A world ID could not be made" || return 1
  if ! ws_create active "$id" none; then
    refuse "The world record could not be written: $WS_ERROR" "Run 'make move-status'."
    return 1
  fi
  pass "Recorded: this Mac runs this world"
  printf "\nworld-claim: done. Next: 'make backup', so that a backup names this world, and 'make up'.\n"
  printf 'Backups from before now do not name their world. Restoring one asks you to confirm it.\n'
}

wd_status() {
  local traces="" line
  printf 'World record and move (read-only: nothing is changed)\n\n'
  ws_load
  printf '  Settings:          %s\n' "$(settings_show)"
  printf '  State:             %s\n' "$(ws_describe)"
  if [ "$WS_STATUS" = ok ]; then
    [ "$WS_WORLD" = none ] || printf '  World ID:          %s\n' "$WS_WORLD"
    [ "$WS_ATTEMPT" = none ] || printf '  Destination code:  %s\n' "$WS_ATTEMPT"
    if [ "$WS_STATE" != active ] && [ "$WS_STEP" != none ]; then
      printf '  Last step started: %s\n' "$WS_STEP"
    fi
    printf '  Last change:       %s\n' "$WS_UPDATED"
    if rc_recovered >/dev/null; then
      warn "$(rc_recovered)"
      note "The other Mac must never run this world again. Do not start its server if it turns up."
    fi
  fi
  if check_overrides >/dev/null 2>&1 && resolve_config >/dev/null 2>&1; then
    printf '  Data folder:       %s\n' "$(show_path "$SRV_DATA")"
    traces=$(ws_move_traces "$SRV_DATA" "$(backup_dir_path)")
  else
    warn "The data folder is not known: the configuration does not resolve ('make config' says why)"
  fi
  if [ -n "$traces" ]; then
    printf '  Files of a move:\n'
    while IFS= read -r line; do
      printf '    %s\n' "$(show_path "$line")"
    done <<EOT
$traces
EOT
  fi
  printf '\n  Next: %s\n' "$(ws_next)"
  [ "$WS_STATUS" != ok ] || wd_old_mac
  return 0
}

# On the old Mac: how the files get to the new one, and Remote Login. After
# "handed-off" there is no other command on this Mac that shows it.
wd_old_mac() {
  local f attempt=$WS_ATTEMPT found=""
  case "$WS_STATE" in retired | handed-off) ;; *) return 0 ;; esac
  if [ "$WS_STATE" = handed-off ]; then
    for f in "$WS_MOVE_DIR"/mcms-*.handoff; do
      [ -f "$f" ] && ws_read_handoff "$f" && [ "$(ws_doc_get attempt)" = "$attempt" ] || continue
      found=${f%.handoff}
    done
    if [ -n "$found" ]; then
      mt_show "$found"
    else
      printf '\n'
      warn "The handoff file is not in the move folder: run 'make move-out' again, as before, to write it"
    fi
  fi
  if mt_remote_login_on; then
    printf '\n'
    warn "Remote Login is on, on this Mac: others on your network can reach its sign-in"
    note "Turn it off when the files have arrived, unless you use it otherwise ($MT_SHARING)."
  fi
}

wd_main() {
  cd "$SRV_ROOT" || return 1
  case "$#:${1:-}" in
    1:claim) wd_claim ;;
    1:status) wd_status ;;
    *)
      printf 'Usage: scripts/world.sh claim|status   (make world-claim, make move-status)\n' >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  wd_main "$@"
  exit $?
fi

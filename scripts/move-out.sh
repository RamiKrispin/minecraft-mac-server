#!/bin/bash
# The old Mac's side of a move to another Mac (ADR-014).
#
# Usage (through make):
#   make move-out TO=<destination code> SIGN="X Y Z" SIGN_TEXT="words" [DRY_RUN=1]
#       Stops the server, makes a "pre-move" backup, proves it in the isolated
#       test server with that sign, gives up the world on this Mac, and writes the
#       handoff file for the Mac that printed the code.
#   make move-cancel [RELEASE=<file>]
#       Takes the world back. Before the handoff nothing else is needed. After it,
#       only with the release file that "make move-abort" wrote on the new Mac.
#
# The order is the safety. Up to and including the proof, the record says
# "active" and nothing is changed except that the server is stopped. Then:
#   1. record "retired"          from here on this Mac cannot start the world
#   2. remove the container      Docker Desktop has nothing left to start
#   3. rename the data folder    to <folder>.moved-<time>-<code>, and leave a
#                                marker file in its place: releases before 0.1.1
#                                do not know the record, and would restore an old
#                                backup into a folder that is missing. Then the
#                                world is compared with the backup once more
#   4. remove the backup schedule, if it is the one of this settings folder
#   5. record "handed-off", then write the handoff file
# A stop before 1 leaves this Mac active. A stop after 1 leaves it blocked, and
# the new Mac too, because the handoff file is the last thing written. The same
# command then finishes the move.
#
# A retry trusts nothing from before: it looks for the backup that holds exactly
# the world in the folder, file by file, and proves that backup again. If the
# world changed after its backup (somebody started a server on it), it refuses.
#
# Nothing is deleted except the stopped container, the LaunchAgent, and this
# command's own unfinished copies and marker. The world is renamed, never removed.
#
# The lock (ws_lock) is held to the end, so that no server starts and nothing is
# restored in the meantime.
#
# Exit code: 0 done, 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u

MO_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# The output helpers, the container functions, the record, the backup folder, and
# the LaunchAgent.
# shellcheck source=backup-schedule.sh
. "$MO_DIR/backup-schedule.sh" || exit 1
# shellcheck source=lib/move-transfer.sh
. "$MO_DIR/lib/move-transfer.sh" || exit 1

MO_LABEL=pre-move
MO_TMP=""
MO_ATTEMPT=""
MO_WORLD=""             # the world ID
MO_FOLDER=""            # where the world is now: the data folder, or its .moved- name
MO_ARCHIVE=""           # the proven backup
MO_SHA=""
MO_STARTED=""           # when the stopped container last started

mo_cleanup() {
  trap '' INT TERM HUP
  [ -z "$MO_TMP" ] || rm -rf "${MO_TMP:?}"
  [ "$WS_LOCKED" -ne 1 ] || rm -f "${WS_MOVE_DIR:?}"/.mcms-copy.??????
}

mo_start() {
  umask 077
  trap mo_cleanup EXIT
  trap 'printf "\nInterrupted. Run '"'make move-status'"' to see where the move is.\n"; exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  trap '' PIPE
}

# mo_step NAME: from "retired" on, records which step starts now.
mo_step() {
  if ! ws_update "$WS_STATE" "$MO_WORLD" "$MO_ATTEMPT" "$1"; then
    refuse "The world record could not be written: $WS_ERROR" "Nothing more was changed. Run 'make move-status'."
    return 1
  fi
}

# The folders this attempt renamed the world to (there should be one, or none).
mo_moved_folders() {
  local f
  for f in "$SRV_DATA".moved-*-"$MO_ATTEMPT"; do
    { [ -e "$f" ] || [ -L "$f" ]; } && printf '%s\n' "$f"
  done
  return 0
}

# Sets MO_FOLDER to the folder that holds this world: the data folder, or the
# one this attempt renamed (then only this attempt's marker may be at the old
# place). Refuses when there are both, or neither.
mo_find_folder() {
  local moved n
  moved=$(mo_moved_folders)
  n=$(printf '%s\n' "$moved" | sed '/^$/d' | wc -l | tr -d ' ')
  world_state "$SRV_DATA"
  if [ "$n" -eq 1 ] && [ "$SRV_STATE" = moved ] && ws_is_marker "$SRV_DATA" "$MO_ATTEMPT"; then
    SRV_STATE=missing
  fi
  if [ "$n" -eq 1 ] && { [ "$SRV_STATE" = moved ] || [ "$SRV_STATE" = not-folder ]; }; then
    refuse "A file that is not from this move, or is damaged, is in the place of the data folder: $(show_path "$SRV_DATA")" \
      "Nothing was changed. Move that file aside, then run the command again. The world is safe in $(show_path "$moved")."
    return 1
  fi
  if [ "$n" -gt 1 ] || { [ "$n" -eq 1 ] && [ "$SRV_STATE" != missing ]; }; then
    refuse "The world of this move is there more than once, so it is not certain which one is right" \
      "$(show_path "$SRV_DATA")" "$(show_path "$SRV_DATA").moved-...-$MO_ATTEMPT" \
      "Nothing was changed. Move aside the one that does not belong there, then run the command again."
    return 1
  fi
  MO_FOLDER=$SRV_DATA
  if [ "$n" -eq 1 ]; then
    MO_FOLDER=$moved
    world_state "$MO_FOLDER"
  fi
  if [ "$SRV_STATE" != world ]; then
    refuse "The saved world of this Mac was not found at $(show_path "$MO_FOLDER") ($SRV_STATE)" \
      "Check MC_DATA_DIR in .env, and that its drive is connected. Nothing was changed."
    return 1
  fi
}

# Can the data folder be renamed later? Asked before anything is given up.
mo_can_rename() {
  local parent=${SRV_DATA%/*}
  if [ ! -w "$parent" ] || [ "$(stat -f %d "$SRV_DATA" 2>/dev/null)" != "$(stat -L -f %d "$parent" 2>/dev/null)" ]; then
    refuse "The data folder cannot be renamed: $(show_path "$SRV_DATA")" \
      "It must be a normal folder in a folder that you can write, not a whole drive."
    return 1
  fi
  pass "The data folder can be renamed"
}

mo_eula() {
  case "${MINECRAFT_EULA:-$(sed -n 's/^MINECRAFT_EULA=//p' "$SETTINGS_ENV" | tail -1 | tr -d '\r')}" in
    [Tt][Rr][Uu][Ee]) return 0 ;;
  esac
  refuse "The Minecraft EULA is not accepted (MINECRAFT_EULA in .env)" "The test server that proves the backup needs it."
}

# --- The world and its backup --------------------------------------------------

# What must not change between the backup and the handoff: every file of the world,
# the allowlist, the operators, and the bans. One "checksum  path" line per file.
MO_KEPT='^[0-9a-f]{64}  data/(world/|whitelist\.json$|ops\.json$|banned-players\.json$|banned-ips\.json$)'
mo_folder_sums() {
  (
    cd "$1" || exit 1
    # shellcheck disable=SC2046
    find "$SRV_WORLD" $(ls whitelist.json ops.json banned-players.json banned-ips.json 2>/dev/null) -type f -print0 |
      sort -z | xargs -0 shasum -a 256 | sed 's|  |  data/|' | sort
  )
}
mo_backup_sums() { ar_manifest "$1" | sed '1,/^files:$/d' | grep -E "$MO_KEPT" | sort; }

# mo_holds_world ARCHIVE: is it a backup of this world, and does it hold exactly
# what is in the folder? Needs MO_TMP/world, written by mo_folder_sums.
mo_holds_world() {
  [ "$(ar_manifest "$1" | ar_manifest_get world_id)" = "$MO_WORLD" ] || return 1
  mo_backup_sums "$1" >"$MO_TMP/backup" 2>/dev/null
  [ -s "$MO_TMP/world" ] && cmp -s "$MO_TMP/world" "$MO_TMP/backup"
}

# For a retry: the pre-move backup that holds exactly the world in MO_FOLDER, in
# the move folder or the backup folder. Sets MO_ARCHIVE.
mo_find_archive() {
  local dir name backups
  backups=$(backup_dir_path)
  mo_folder_sums "$MO_FOLDER" >"$MO_TMP/world" || refuse "The world could not be read" || return 1
  for dir in "$WS_MOVE_DIR" "$backups"; do
    [ -n "$dir" ] && [ -d "$dir" ] || continue
    for name in $(ar_list "$dir"); do
      ar_parse_name "$name" && [ "$AR_LABEL" = "$MO_LABEL" ] || continue
      ar_check_sum "$dir/$name" && mo_holds_world "$dir/$name" || continue
      MO_ARCHIVE="$dir/$name"
      pass "The backup holds exactly this world: $name"
      return 0
    done
  done
  refuse "No undamaged pre-move backup holds exactly the world that is on this Mac now" \
    "Either the backup is not connected (move folder: $(show_path "$WS_MOVE_DIR"); backup folder: ${backups:+$(show_path "$backups")})," \
    "or a server ran on the world after the backup. Then a move would lose what was played since."
  if [ "$WS_STATE" = retired ]; then
    note "To start over with a fresh backup: 'make move-cancel', then this command again."
  else
    note "To start over: 'make move-abort' on the new Mac, then 'make move-cancel RELEASE=<file>' here."
  fi
  return 1
}

# Loads MO_ARCHIVE in the isolated server of make restore-test, with the sign.
mo_prove() {
  local sum
  MO_SHA=$(ar_sha "$MO_ARCHIVE")
  if ! env -u ALLOW_VERSION_CHANGE BACKUP="$MO_ARCHIVE" SIGN="$SIGN" SIGN_TEXT="$SIGN_TEXT" "$MO_DIR/restore-test.sh" 9>&-; then
    printf '\n'
    refuse "The backup was not proven, so the world is not given up"
    return 1
  fi
  sum=$(ar_sha "$MO_ARCHIVE")
  if ! ws_valid_sha "$MO_SHA" || [ "$sum" != "$MO_SHA" ]; then
    refuse "The backup changed while it was tested"
    return 1
  fi
}

# mo_place SOURCE TARGET: a complete copy, under its final name only at the end.
mo_place() {
  local tmp
  tmp=$(mktemp "$WS_MOVE_DIR/.mcms-copy.XXXXXX" 2>/dev/null) || return 1
  if { cp -c "$1" "$tmp" 2>/dev/null || cp "$1" "$tmp" 2>/dev/null; } && cmp -s "$1" "$tmp" &&
    chmod 600 "$tmp" && mv -f "$tmp" "$2"; then
    return 0
  fi
  rm -f "${tmp:?}"
  return 1
}

# Puts the proven backup and its checksum in the move folder. MO_ARCHIVE is the
# copy there afterwards.
mo_fill_folder() {
  local to="$WS_MOVE_DIR/${MO_ARCHIVE##*/}"
  if { [ -e "$WS_MOVE_DIR" ] || [ -L "$WS_MOVE_DIR" ]; } && { [ -L "$WS_MOVE_DIR" ] || [ ! -d "$WS_MOVE_DIR" ]; }; then
    refuse "The move folder is not a plain folder: $(show_path "$WS_MOVE_DIR")"
    return 1
  fi
  mkdir -p "$WS_MOVE_DIR" && chmod 700 "$WS_MOVE_DIR" || refuse "The move folder could not be created" || return 1
  if [ "$MO_ARCHIVE" != "$to" ] && ! { [ -f "$to" ] && [ "$(ar_sha "$to")" = "$MO_SHA" ]; }; then
    if ! mo_place "$MO_ARCHIVE" "$to"; then
      refuse "The backup could not be copied to the move folder: $(show_path "$WS_MOVE_DIR")" "Is the disk full?"
      return 1
    fi
  fi
  printf '%s  %s\n' "$MO_SHA" "${to##*/}" >"$MO_TMP/sum"
  if ! mo_place "$MO_TMP/sum" "$to.sha256" || [ "$(ar_sha "$to")" != "$MO_SHA" ] || ! ar_check_sum "$to"; then
    refuse "The files in the move folder are not complete" "Is the disk full?"
    return 1
  fi
  MO_ARCHIVE=$to
  pass "The backup and its checksum are in $(show_path "$WS_MOVE_DIR")"
}

# --- The server ------------------------------------------------------------------

# Sets SRV_CID. Refuses unless it is stopped; with "stop" it stops it first.
mo_server() {
  docker_running || refuse "Docker is not running, so it is not certain that the server is stopped" "Start Docker Desktop, then try again." || return 1
  find_container || return 1
  MO_STARTED=none
  if [ -n "$SRV_CID" ]; then
    container_status "$SRV_CID" || refuse "The server container could not be inspected" || return 1
    case "$ST_STATUS" in
      created | exited) ;;
      running | restarting | paused)
        if [ "$1" != stop ]; then
          refuse "The server is running" "Somebody started it. Nothing more was changed. Run the command again."
          return 1
        fi
        clean_stop "$SRV_CID" || return 1
        ;;
      *) refuse "The server container is $ST_STATUS" "Run 'make inspect'."; return 1 ;;
    esac
    MO_STARTED=$ST_STARTED
  fi
  [ "$1" != stop ] || pass "The server is stopped"
}

# --- Giving up the world ------------------------------------------------------------

mo_remove_container() {
  mo_step remove-container || return 1
  mo_server check || return 1
  if [ -n "$SRV_CID" ] && ! docker rm "$SRV_CID" >/dev/null 2>&1; then
    refuse "The server container could not be removed" "Is it running? See 'make inspect'."
    return 1
  fi
  find_container || return 1
  [ -z "$SRV_CID" ] || refuse "The server container is still there" || return 1
  pass "The server container is removed: nothing can start it again by itself"
}

mo_rename() {
  local to
  mo_step rename-data || return 1
  if [ "$MO_FOLDER" = "$SRV_DATA" ]; then
    check_no_other_user "" || return 1
    to="$SRV_DATA.moved-$(date +%Y%m%d-%H%M%S)-$MO_ATTEMPT"
    if [ -e "$to" ] || [ -L "$to" ] || ! /usr/bin/perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$SRV_DATA" "$to"; then
      refuse "The data folder could not be renamed: $(show_path "$SRV_DATA")"
      return 1
    fi
    MO_FOLDER=$to
  fi
  if ! mo_mark || [ ! -s "$MO_FOLDER/$SRV_WORLD/level.dat" ]; then
    refuse "The data folder was not shut away as expected: $(show_path "$SRV_DATA")" "${WS_ERROR:-Something is in its place.}"
    return 1
  fi
  pass "The world is shut away: $(show_path "$MO_FOLDER")"
  pass "A marker file is in its place, so that no older release opens an old copy there"
}

# The marker of this attempt in the place of the data folder. Never replaces
# anything.
mo_mark() {
  WS_ERROR=""
  if [ ! -e "$SRV_DATA" ] && [ ! -L "$SRV_DATA" ]; then
    ws_write_marker "$SRV_DATA" "$MO_ATTEMPT" "$MO_WORLD" || return 1
  fi
  ws_is_marker "$SRV_DATA" "$MO_ATTEMPT"
}

# Up to the rename, a release that does not know the lock could have started a
# server on the world. From here on nothing can, so this comparison counts.
mo_unchanged() {
  check_no_other_user "" || return 1
  mo_folder_sums "$MO_FOLDER" >"$MO_TMP/world" || refuse "The world could not be read" || return 1
  if ! mo_holds_world "$MO_ARCHIVE"; then
    refuse "The world changed after its backup, so nothing was handed over" \
      "Did somebody start a server on it? To start over with a fresh backup: 'make move-cancel', then this command again."
    return 1
  fi
  pass "The world that was shut away is exactly the one in the backup"
}

# Only the schedule that uses this settings folder. A schedule of a separate world
# (another MC_CONFIG_DIR) is not part of this move.
mo_remove_schedule() {
  local dir
  mo_step remove-schedule || return 1
  if [ ! -e "$BS_PLIST" ]; then
    pass "No backup schedule is installed"
    return 0
  fi
  dir=$(plist_settings)
  if [ "$dir" != "$SETTINGS_DIR" ] && ! [ "$dir" -ef "$SETTINGS_DIR" ]; then
    pass "The installed backup schedule belongs to another settings folder; it stays"
    return 0
  fi
  if ! "$MO_DIR/backup-schedule.sh" uninstall >"$MO_TMP/schedule" 2>&1 || [ -e "$BS_PLIST" ]; then
    refuse "The backup schedule could not be removed" "$(sed -n 's/^  FAIL  //p' "$MO_TMP/schedule" | head -1)"
    return 1
  fi
  pass "The backup schedule is removed"
}

# The handoff file of MO_ARCHIVE, if it is complete and for this move.
mo_handoff_good() {
  ws_read_handoff "$1" && [ "$(ws_doc_get attempt)" = "$MO_ATTEMPT" ] && [ "$(ws_doc_get world_id)" = "$MO_WORLD" ] &&
    [ "$1" = "$WS_MOVE_DIR/$(ws_doc_get backup).handoff" ]
}

mo_hand_off() {
  local file="$MO_ARCHIVE.handoff" allow ops
  allow=$(ws_accounts_sum "$MO_FOLDER/whitelist.json" "$MO_WORLD") && ops=$(ws_accounts_sum "$MO_FOLDER/ops.json" "$MO_WORLD") ||
    refuse "The allowlist or the operators could not be read" || return 1
  # The record first: once the file exists, this Mac needs a release file to
  # become active again.
  if ! ws_update handed-off "$MO_WORLD" "$MO_ATTEMPT" write-handoff; then
    refuse "The world record could not be written: $WS_ERROR"
    return 1
  fi
  pass "Recorded: handed off"
  # The backup and the rename are on the disk before a file says that this Mac has
  # given up the world.
  sync
  # Only a file that is not a good handoff of this move can be here.
  [ ! -e "$file" ] || rm -f "${file:?}" || return 1
  if ! ws_write_handoff "$file" <<EOT; then
attempt=$MO_ATTEMPT
world_id=$MO_WORLD
from_mac=$(ar_mac_id)
created=$(ws_now)
backup=${MO_ARCHIVE##*/}
backup_sha256=$MO_SHA
MINECRAFT_IMAGE=$PIN_IMAGE
MINECRAFT_VERSION=$PIN_MINECRAFT
PAPER_BUILD=$PIN_PAPER
JAVA_MAJOR=$PIN_JAVA
allowlist_sha256=$allow
operators_sha256=$ops
sign=$SIGN
sign_text=$SIGN_TEXT
EOT
    refuse "The handoff file could not be written: $WS_ERROR" "Is the disk full?"
    return 1
  fi
  pass "Written: the handoff file for destination code $MO_ATTEMPT"
}

# --- move-out -----------------------------------------------------------------------

mo_retry_note() {
  note "This Mac stays blocked, and so does the new one. Run the same 'make move-out' command again to finish."
}
mo_active_note() {
  note "Nothing was given up: this Mac still runs its world. 'make up' starts the server again."
}

mo_finish() {
  local name=${MO_ARCHIVE##*/}
  printf '\nmove-out: done. This Mac has given up the world; only the new Mac can open it.\n'
  mt_show "$MO_ARCHIVE"
  if open -R "$WS_MOVE_DIR/$name" "$WS_MOVE_DIR/$name.sha256" "$WS_MOVE_DIR/$name.handoff" >/dev/null 2>&1; then
    printf 'The files are also shown in Finder, for AirDrop.\n'
  fi
  printf 'They hold player names: delete the copies in the move folder when the move is complete.\n'
}

mo_out() {
  local dry=0 size released
  [ -z "${DRY_RUN:-}" ] || dry=1
  printf 'Move the world to another Mac: this is the old Mac (make move-out%s)\n' "$([ "$dry" -eq 0 ] || printf ' DRY_RUN=1')"
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  pass "Data folder: $(show_path "$SRV_DATA")"

  section "World record"
  mo_start
  [ "$dry" -eq 1 ] || ws_lock || return 1
  ws_load
  case "$WS_STATUS:$WS_STATE" in
    ok:active)
      check_may_play || return 1
      ;;
    ok:retired | ok:handed-off)
      if [ "$WS_ATTEMPT" != "$TO" ]; then
        refuse "A move with another destination code is open on this Mac: $WS_ATTEMPT" \
          "Finish it with that code, or cancel it first with 'make move-cancel'."
        return 1
      fi
      pass "This move was started before; going on with it ($(ws_describe))"
      ;;
    *)
      ws_refuse
      return 1
      ;;
  esac
  MO_ATTEMPT=$TO
  MO_WORLD=$WS_WORLD
  released="$WS_MOVE_DIR/mcms-$TO.release"
  if [ -e "$released" ]; then
    refuse "The new Mac has given up this destination code, so it can no longer be used" \
      "$([ "$WS_STATE" = active ] && printf "Run 'make move-prepare' on the new Mac for a new code." || printf "Finish the cancelling here: make move-cancel RELEASE=\"%s\"" "$(show_path "$released")")"
    return 1
  fi
  mo_find_folder || return 1
  pass "Saved world: $(show_path "$MO_FOLDER")/$SRV_WORLD"

  # Everything that can be known before the server is stopped.
  section "Before anything changes"
  command -v docker >/dev/null 2>&1 && docker_running || refuse "Docker is not running" "Start Docker Desktop, then try again." || return 1
  mo_eula || return 1
  [ "$MO_FOLDER" != "$SRV_DATA" ] || mo_can_rename || return 1
  if [ "$WS_STATE" = active ]; then
    if [ "$MO_FOLDER" != "$SRV_DATA" ]; then
      refuse "The record says that this Mac runs the world, but the world is shut away: $(show_path "$MO_FOLDER")"
      return 1
    fi
    check_destination "$SRV_DATA" "$(mac_role)" || return 1
    [ "$dry" -eq 1 ] || mkdir -p "$SRV_ROOT/runtime" || return 1
    size=$(ar_size_kb "$SRV_DATA")
    [ ! -d "$SRV_ROOT/runtime" ] || check_space "$size" || return 1
  fi
  if [ "$dry" -eq 1 ]; then
    mo_dry_run
    return 0
  fi
  mkdir -p "$SRV_ROOT/runtime" || return 1
  # Left over from a run that was killed. It holds checksums only.
  find "$SRV_ROOT/runtime" -maxdepth 1 -type d -name '.move-out.??????' -mtime +1 -exec rm -rf {} + 2>/dev/null
  MO_TMP=$(mktemp -d "$SRV_ROOT/runtime/.move-out.XXXXXX") || refuse "A temporary folder could not be created" || return 1

  # Done before, completely? Then only show it again.
  if [ "$WS_STATE" = handed-off ] && mo_done_before; then
    mo_finish
    return 0
  fi

  if [ "$WS_STATE" = active ]; then
    mo_until_proven || { mo_active_note; return 1; }
    section "Give up the world on this Mac"
    if ! ws_update retired "$MO_WORLD" "$MO_ATTEMPT" retire; then
      refuse "The world record could not be written: $WS_ERROR"
      # A record that was written but does not read back is not active.
      ws_load
      if ws_allows_play; then mo_active_note; else mo_retry_note; fi
      return 1
    fi
    pass "Recorded: retired. This Mac cannot start the world any more"
  else
    mo_prove_again || { mo_retry_note; return 1; }
    section "Give up the world on this Mac (going on)"
  fi
  # A retry that was already handed off has these steps behind it; they find
  # nothing to do, or repair what was undone by hand.
  if ! { mo_remove_container && mo_rename && mo_unchanged && mo_remove_schedule && mo_hand_off; }; then
    mo_retry_note
    return 1
  fi
  mo_finish
}

mo_dry_run() {
  printf '\nDry run: nothing was changed, and the server was not stopped. Without DRY_RUN=1 this would:\n'
  if [ "$WS_STATE" = active ]; then
    printf '  - stop the server, and make a backup with the label "%s"\n' "$MO_LABEL"
  else
    printf '  - find the backup of this move, and check that the world did not change since\n'
  fi
  printf '  - load that backup in the separate test server, and look for the sign at %s\n' "$SIGN"
  printf '  - record that this Mac has given up the world, and remove the server container\n'
  [ "$MO_FOLDER" != "$SRV_DATA" ] || printf '  - rename the data folder to %s.moved-<time>-%s\n' "$(show_path "$SRV_DATA")" "$MO_ATTEMPT"
  printf '  - leave a small marker file in its place, so that no older release opens an old copy there\n'
  printf '  - remove the backup schedule, if this settings folder has one\n'
  printf '  - write the handoff file and show the three files in %s\n' "$(show_path "$WS_MOVE_DIR")"
}

# From a running server to a proven backup. The record stays "active".
mo_until_proven() {
  local out name seal=$WS_SEAL
  section "Stop the server"
  mo_server stop || return 1

  section "Backup"
  out=$("$MO_DIR/backup.sh" backup "$MO_LABEL" 2>&1)
  if [ $? -ne 0 ]; then
    printf '%s\n' "$out" | grep -A3 '^  FAIL'
    refuse "The backup failed" "Run 'make backup' to see all of its output."
    return 1
  fi
  name=$(printf '%s\n' "$out" | sed -n 's/^saved: .*\(mcms-[0-9]*-[0-9]*-'"$MO_LABEL"'\.tar\.gz\).*/\1/p' | tail -1)
  MO_ARCHIVE="$BK_DEST/$name"
  [ -n "$name" ] && [ -f "$MO_ARCHIVE" ] || refuse "The new backup was not found" || return 1
  pass "Backup made and read back: $name"

  section "Prove the backup"
  mo_prove || return 1

  section "Move folder"
  mo_fill_folder || return 1
  mo_folder_sums "$MO_FOLDER" >"$MO_TMP/world" || refuse "The world could not be read" || return 1
  if ! mo_holds_world "$MO_ARCHIVE"; then
    refuse "The world changed after the backup, so the backup is not complete" "Did somebody start the server? Run the command again."
    return 1
  fi
  # Nobody started it meanwhile, not even for a moment.
  out=$MO_STARTED
  mo_server check || return 1
  if [ "$MO_STARTED" != "$out" ]; then
    refuse "The server was started during the move" "Run the command again."
    return 1
  fi
  ws_load
  if ! ws_allows_play || [ "$WS_SEAL" != "$seal" ]; then
    refuse "The world record changed during the move" "Run 'make move-status'."
    return 1
  fi
  pass "The proven backup holds exactly the world that is on this Mac"
}

# For a retry after "retired".
mo_prove_again() {
  section "Stop the server"
  mo_server stop || return 1
  section "The backup of this move"
  mo_find_archive || return 1
  mo_prove || return 1
  section "Move folder"
  mo_fill_folder
}

# After "handed-off": is everything in place, so that nothing is left to do?
mo_done_before() {
  local f sum
  [ "$MO_FOLDER" != "$SRV_DATA" ] || return 1
  find_container && [ -z "$SRV_CID" ] || return 1
  for f in "$WS_MOVE_DIR"/mcms-*.handoff; do
    [ -f "$f" ] && mo_handoff_good "$f" || continue
    MO_ARCHIVE=${f%.handoff}
    sum=$(ws_doc_get backup_sha256)
    [ -f "$MO_ARCHIVE" ] && [ "$(ar_sha "$MO_ARCHIVE")" = "$sum" ] && ar_check_sum "$MO_ARCHIVE" || continue
    mo_mark || return 1
    pass "Done before: the backup, its checksum, and the handoff file are complete"
    return 0
  done
  MO_ARCHIVE=""
  return 1
}

# --- move-cancel ---------------------------------------------------------------------

# The release file: complete, for this attempt and this world, from another Mac.
mo_check_release() {
  local world
  if ! ws_read_release "$RELEASE"; then
    refuse "The release file cannot be used: $WS_ERROR" "$(show_path "$RELEASE")" "Copy it again from the new Mac. Never edit it."
    return 1
  fi
  world=$(ws_doc_get world_id)
  if [ "$(ws_doc_get attempt)" != "$MO_ATTEMPT" ]; then
    refuse "The release file is for another move ($(ws_doc_get attempt)), not for this one ($MO_ATTEMPT)"
    return 1
  fi
  if [ "$world" != none ] && [ "$world" != "$MO_WORLD" ]; then
    refuse "The release file is for another world"
    return 1
  fi
  if [ "$(ws_doc_get from_mac)" = "$(ar_mac_id)" ]; then
    refuse "The release file was not written by another Mac"
    return 1
  fi
  pass "The new Mac has given up its copy (release file for $MO_ATTEMPT)"
}

mo_cancel() {
  local f keep
  printf 'Cancel a move: take the world back on this Mac (make move-cancel)\n'
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  pass "Data folder: $(show_path "$SRV_DATA")"

  section "World record"
  mo_start
  ws_lock || return 1
  ws_load
  case "$WS_STATUS:$WS_STATE" in
    ok:active)
      pass "No move is open: this Mac runs its world. Nothing was changed."
      return 0
      ;;
    ok:retired | ok:handed-off) pass "A move from this Mac is open ($(ws_describe))" ;;
    ok:setup-incomplete | ok:placing | ok:aborted)
      refuse "This is the new Mac of a move ($(ws_describe))" "make move-cancel is for the old Mac. $(ws_next)"
      return 1
      ;;
    *)
      ws_refuse
      return 1
      ;;
  esac
  MO_ATTEMPT=$WS_ATTEMPT
  MO_WORLD=$WS_WORLD

  section "May this Mac take it back?"
  if [ -n "${RELEASE:-}" ]; then
    mo_check_release || return 1
  else
    if [ "$WS_STATE" = handed-off ]; then
      refuse "The world was handed off, so the new Mac may already run it" \
        "Run 'make move-abort' on the new Mac. It gives up its copy and writes mcms-$MO_ATTEMPT.release." \
        "Bring that file here, then run: make move-cancel RELEASE=<file>" \
        "If the new Mac says that the move is complete, there is nothing to cancel."
      return 1
    fi
    for f in "$WS_MOVE_DIR"/mcms-*.handoff; do
      if [ -f "$f" ] && mo_handoff_good "$f"; then
        refuse "There is a handoff file of this move, although the record says that there is none" \
          "The new Mac may have it. Run 'make move-abort' there, then: make move-cancel RELEASE=<file>"
        return 1
      fi
    done
    pass "No handoff file was written, so the new Mac cannot open the world"
  fi
  mo_find_folder || return 1
  if docker_running; then
    mo_server check || return 1
  fi

  section "Take the world back"
  if [ -n "${RELEASE:-}" ]; then
    # Kept, so that this code is never used for another move-out.
    keep="$WS_MOVE_DIR/mcms-$MO_ATTEMPT.release"
    mkdir -p "$WS_MOVE_DIR" && { [ "$RELEASE" -ef "$keep" ] || mo_place "$RELEASE" "$keep"; } ||
      refuse "The release file could not be kept in the move folder" || return 1
  fi
  mo_step cancel || return 1
  for f in "$WS_MOVE_DIR"/mcms-*.handoff; do
    if [ -f "$f" ] && mo_handoff_good "$f"; then
      rm -f "${f:?}" || refuse "The handoff file could not be deleted: ${f##*/}" || return 1
      pass "Deleted the handoff file of this move"
    fi
  done
  if [ "$MO_FOLDER" != "$SRV_DATA" ]; then
    ws_remove_marker "$SRV_DATA"
    if [ -e "$SRV_DATA" ] || [ -L "$SRV_DATA" ] ||
      ! /usr/bin/perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$MO_FOLDER" "$SRV_DATA"; then
      refuse "The world could not be put back at $(show_path "$SRV_DATA")" "It is still at $(show_path "$MO_FOLDER"). Run the command again."
      return 1
    fi
  fi
  world_state "$SRV_DATA"
  [ "$SRV_STATE" = world ] || refuse "The saved world is not in the data folder ($SRV_STATE)" || return 1
  pass "The world is at $(show_path "$SRV_DATA")"
  if ! ws_update active "$MO_WORLD" none; then
    refuse "The world record could not be written: $WS_ERROR" "This Mac stays blocked. Run the command again."
    return 1
  fi
  pass "Recorded: this Mac runs this world again"
  printf "\nmove-cancel: done. 'make up' starts the server.\n"
  printf "Run 'make backup-schedule-status', and 'make backup-schedule' if the schedule is not installed.\n"
  if mt_remote_login_on; then
    printf 'Remote Login is on, on this Mac. Turn it off unless you use it otherwise (%s).\n' "$MT_SHARING"
  fi
}

# --- Main -----------------------------------------------------------------------------

mo_usage() {
  printf 'Usage: make move-out TO=<destination code> SIGN="X Y Z" SIGN_TEXT="words" [DRY_RUN=1]\n'
  printf '       make move-cancel [RELEASE=<file>]\n'
}

mo_arguments() {
  local bad=0
  if ! ws_valid_attempt "${TO:-}"; then
    printf 'TO must be the destination code that "make move-prepare" printed on the new Mac: 16 characters, 0-9 and a-f.\n' >&2
    [ -z "${TO:-}" ] || printf 'The code you gave has a typing mistake.\n' >&2
    bad=1
  fi
  if ! ws_valid_sign "${SIGN:-}"; then
    printf 'SIGN must be the position of a sign in the world: three whole numbers, for example SIGN="10 64 -3".\n' >&2
    bad=1
  fi
  if ! ws_valid_sign_text "${SIGN_TEXT:-}"; then
    printf 'SIGN_TEXT must be words on that sign, for example SIGN_TEXT="moving day".\n' >&2
    bad=1
  fi
  [ "$bad" -eq 0 ] || { mo_usage >&2; return 2; }
}

mo_main() {
  cd "$SRV_ROOT" || return 1
  case "$#:${1:-}" in
    1:out)
      mo_arguments || return 2
      mo_out
      ;;
    1:cancel) mo_cancel ;;
    *)
      mo_usage >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  mo_main "$@"
  exit $?
fi

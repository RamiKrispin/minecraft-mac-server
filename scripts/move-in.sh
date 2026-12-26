#!/bin/bash
# The new Mac's side of a move from another Mac (ADR-014).
#
# Usage (through make):
#   make move-prepare
#       Records that a move to this Mac is open, which blocks play here, and
#       prints the destination code for make move-out on the old Mac.
#   make move-in FROM=<user>@<old-mac>.local[:<folder>] [DRY_RUN=1]
#   make move-in BACKUP=<file> [DRY_RUN=1]
#       Brings the three files of the move into MC_BACKUP_DIR, over the home
#       network or from a drive or folder, checks them, and puts the world in
#       place. Run it again after any failure. When the files are already here,
#       "make move-in" alone is enough.
#   make move-abort
#       Gives the move up for good, and writes the release file that lets the old
#       Mac run its world again.
#
# Five gates, in this order. The first that fails stops the move, with play
# still blocked:
#   1. preflight passes on this Mac
#   2. the copied backup has the checksum in the handoff file
#   3. the unpacked world is the right one: every file, the world ID, the players,
#      and in the isolated test server the versions and the sign
#   4. the handoff file, read once more, is from another Mac and for this code
#   5. the record says "placing". Only then the world goes into the data folder,
#      and only when it is there does the record say "active"
#
# Until gate 5 the world waits in <data folder>.incoming-<code>, a name that
# nothing opens for play. A file that is still being copied is named .partial.
#
# A retry trusts nothing from before: it reads and checks every file again. What
# was on this Mac is never deleted: a world in the data folder is renamed to
# <data folder>.before-move-<time>, and a damaged copy in the backup folder to
# <name>.damaged-<time>. Deleted are only this command's own unfinished copies,
# and a stopped server container, so that Docker Desktop has nothing to start.
#
# The network: this Mac fetches, over SSH, and reads only the files of this move.
# You compare the fingerprint before a password can be typed, and every
# connection after that accepts only that key. ssh itself asks for the password,
# once. No password, key, name, or address is saved. How a file came here is
# never taken as proof of anything: the gates are the same for every way.
#
# Exit code: 0 done, 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u

MI_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# shellcheck source=server.sh
. "$MI_DIR/server.sh" || exit 1
# shellcheck source=lib/restore-common.sh
. "$MI_DIR/lib/restore-common.sh" || exit 1

MI_LOCK="$SETTINGS_DIR/.move-lock"     # shared with the old Mac's commands
MI_LOCKED=0
MI_CLOSE_PHRASE="close the world on this Mac"
MI_BACK_PHRASE="the other Mac has the world now"
MI_MATCH_PHRASE="the fingerprints match"
MI_DEFAULT_FOLDER="$SETTINGS_DEFAULT_REL/move"

MI_DRY=0
MI_STEP=""              # the step that runs now, in words
MI_STORE=""             # the backup folder
MI_PARTIAL=""           # the file that is being copied now
MI_ATTEMPT=""
MI_INCOMING=""
MI_ARCHIVE=""           # the backup in the backup folder
MI_HANDOFF=""           # its handoff file there
MI_TMP=""               # a private folder in /tmp, for a network copy
MI_NET=0                # 1 while a connection to the old Mac may be open
# The values of the handoff file (mi_take_handoff).
HO_WORLD="" HO_BACKUP="" HO_SHA="" HO_PLAYERS="" HO_OPS="" HO_SIGN="" HO_TEXT="" HO_SEAL=""

# --- Start and end ------------------------------------------------------------

mi_cleanup() {
  trap '' INT TERM HUP
  mi_net_close
  [ -z "$MI_PARTIAL" ] || rm -f "${MI_PARTIAL:?}"
  case "$MI_TMP" in /tmp/mcms-move.??????) rm -rf "${MI_TMP:?}" ;; esac
  if [ "$MI_LOCKED" -eq 1 ]; then
    rm -f "${MI_LOCK:?}/pid"
    rmdir "$MI_LOCK" 2>/dev/null
  fi
}

mi_start() {
  umask 077
  trap mi_cleanup EXIT
  trap 'printf "\nInterrupted. Run '"'make move-status'"' to see where the move is.\n"; exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

# One move command at a time in this settings folder.
mi_lock() {
  local pid
  if ! mkdir "$MI_LOCK" 2>/dev/null; then
    [ -d "$MI_LOCK" ] || refuse "The settings folder cannot be written: $(settings_show)" || return 1
    pid=$(cat "$MI_LOCK/pid" 2>/dev/null)
    if [ -z "$pid" ]; then
      # Another command may be between its mkdir and writing its number.
      sleep 2
      pid=$(cat "$MI_LOCK/pid" 2>/dev/null)
    fi
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      refuse "Another move command is running (process $pid)" "Wait for it to finish, then try again."
      return 1
    fi
    note "A move command that did not finish left its lock behind; taking it over."
    rm -f "${MI_LOCK:?}/pid"
    rmdir "$MI_LOCK" 2>/dev/null
    mkdir "$MI_LOCK" 2>/dev/null || refuse "Another move command is running" "Wait for it to finish, then try again." || return 1
  fi
  MI_LOCKED=1
  printf '%s\n' "$$" >"$MI_LOCK/pid"
}

# mi_step NAME WORDS: the step that starts now, for the message after a failure
# and, in the record, for make move-status.
mi_step() {
  MI_STEP=$2
  section "$2"
  [ "$MI_DRY" -eq 0 ] || return 0
  if ! ws_update setup-incomplete none "$MI_ATTEMPT" "$1"; then
    refuse "The world record could not be written: $WS_ERROR" "Run 'make move-status'."
    return 1
  fi
}

# --- This Mac -------------------------------------------------------------------

# Refuses while this Mac's server runs. A stopped container is removed, so that
# neither Docker Desktop's Start button nor a restart can start one later.
mi_no_server() {
  docker_running || refuse "Docker is not running" "Start Docker Desktop, then try again." || return 1
  find_container || return 1
  if [ -z "$SRV_CID" ]; then
    pass "No server container exists on this Mac"
    return 0
  fi
  container_status "$SRV_CID" || return 1
  case "$ST_STATUS" in
    created | exited) ;;
    *)
      refuse "The server on this Mac is $ST_STATUS" "Run 'make stop' first, then this command again."
      return 1
      ;;
  esac
  if [ "$MI_DRY" -eq 1 ]; then
    info "The stopped server container would be removed"
    return 0
  fi
  if ! docker rm "$SRV_CID" >/dev/null 2>&1; then
    refuse "The stopped server container could not be removed" "Remove $ST_NAME in Docker Desktop, then try again."
    return 1
  fi
  SRV_CID=""
  pass "Removed the stopped server container ($ST_NAME), so nothing can start it"
}

# The data folder must be a name that can be renamed to and from, next to it.
mi_check_place() {
  local parent=${SRV_DATA%/*}
  check_not_shut_away || return 1
  if on_unmounted_volume "$SRV_DATA"; then
    refuse "The drive for the data folder is not connected: $(show_path "$SRV_DATA")" "Connect the drive, then try again."
    return 1
  fi
  if [ -L "$SRV_DATA" ]; then
    refuse "The data folder is a link: $(show_path "$SRV_DATA")" "Set MC_DATA_DIR in .env to the real folder, then try again."
    return 1
  fi
  if [ -e "$SRV_DATA" ] && [ ! -d "$SRV_DATA" ]; then
    refuse "The data folder path is a file, not a folder: $(show_path "$SRV_DATA")" "Check MC_DATA_DIR in .env."
    return 1
  fi
  case "$SRV_DATA" in
    "$SRV_ROOT"/runtime/?*) [ "$MI_DRY" -eq 1 ] || mkdir -p "$parent" || return 1 ;;
  esac
  if [ -d "$parent" ] && [ -w "$parent" ]; then
    if [ -d "$SRV_DATA" ] && [ "$(stat -f %d "$SRV_DATA")" != "$(stat -L -f %d "$parent")" ]; then
      refuse "The data folder is a whole drive: $(show_path "$SRV_DATA")" "Set MC_DATA_DIR in .env to a folder on it."
      return 1
    fi
  elif [ "$MI_DRY" -eq 0 ] || [ -e "$parent" ]; then
    refuse "The folder that holds the data folder is missing or not writable: $(show_path "$parent")" "Check MC_DATA_DIR in .env."
    return 1
  fi
}

# Sets MI_STORE, the backup folder, as an absolute path.
mi_store() {
  MI_STORE=$(backup_dir_path)
  if [ -z "$MI_STORE" ]; then
    refuse "MC_BACKUP_DIR is not set" "Set it in .env. The files of a move are kept there."
    return 1
  fi
  if [ ! -d "$MI_STORE" ] || [ ! -r "$MI_STORE" ] || [ ! -w "$MI_STORE" ]; then
    refuse "The backup folder is missing or cannot be used: $(show_path "$MI_STORE")" \
      "Check MC_BACKUP_DIR in .env. If it is on an external drive or a NAS, connect it."
    return 1
  fi
}

# --- The handoff file -------------------------------------------------------------

# mi_take_handoff FILE: reads FILE, checks that it belongs to this move and this
# release, and keeps its values. WS_DOC is not kept: ws_load uses it too.
mi_take_handoff() {
  local k have
  if ! ws_read_handoff "$1"; then
    refuse "The handoff file is damaged or incomplete: ${1##*/} ($WS_ERROR)" "Copy it again from the old Mac."
    return 1
  fi
  if [ "$(ws_doc_get attempt)" != "$MI_ATTEMPT" ]; then
    refuse "The handoff file is for another move, not for this one" \
      "Its code: $(ws_doc_get attempt). The code of this Mac: $MI_ATTEMPT." \
      "On the old Mac, 'make move-out' must get the code of this Mac as TO=."
    return 1
  fi
  if [ "$(ws_doc_get from_mac)" = "$(ar_mac_id)" ]; then
    refuse "The handoff file was written on this Mac" "The old Mac and the new Mac cannot be the same one."
    return 1
  fi
  for k in MINECRAFT_IMAGE MINECRAFT_VERSION PAPER_BUILD JAVA_MAJOR; do
    case "$k" in
      MINECRAFT_IMAGE) have=$PIN_IMAGE ;;
      MINECRAFT_VERSION) have=$PIN_MINECRAFT ;;
      PAPER_BUILD) have=$PIN_PAPER ;;
      *) have=$PIN_JAVA ;;
    esac
    if [ "$(ws_doc_get "$k")" != "$have" ]; then
      refuse "The old Mac runs other versions than this checkout ($k differs)" \
        "Check out the same release of this repository on both Macs, then try again."
      return 1
    fi
  done
  HO_WORLD=$(ws_doc_get world_id)
  HO_BACKUP=$(ws_doc_get backup)
  HO_SHA=$(ws_doc_get backup_sha256)
  HO_PLAYERS=$(ws_doc_get allowlist_sha256)
  HO_OPS=$(ws_doc_get operators_sha256)
  HO_SIGN=$(ws_doc_get sign)
  HO_TEXT=$(ws_doc_get sign_text)
  HO_SEAL=$(ws_doc_get sum)
}

# The handoff file of this move that is already in the backup folder, or "".
mi_local_handoff() {
  local f
  for f in "$MI_STORE"/mcms-*.handoff; do
    [ -f "$f" ] && [ ! -L "$f" ] && ws_read_handoff "$f" && [ "$(ws_doc_get attempt)" = "$MI_ATTEMPT" ] || continue
    printf '%s' "$f"
    return 0
  done
  return 0
}

# --- Bringing the files here ----------------------------------------------------------

# mi_keep PARTIAL FINAL: gives a checked copy its final name. A file of that name
# with other contents is renamed, never overwritten.
mi_keep() {
  if [ -e "$2" ] || [ -L "$2" ]; then
    if [ -f "$2" ] && [ ! -L "$2" ] && cmp -s "$1" "$2"; then
      rm -f "${1:?}"
      return 0
    fi
    local aside
    aside="$2.damaged-$(date +%Y%m%d-%H%M%S)"
    if [ -e "$aside" ] || [ -L "$aside" ] || ! mv "$2" "$aside"; then
      refuse "A damaged ${2##*/} is in the way in the backup folder" "Move it away, then try again."
      return 1
    fi
    note "The backup folder held another ${2##*/}. It was renamed to ${aside##*/}."
  fi
  if ! mv -n "$1" "$2" || [ -e "$1" ]; then
    refuse "${2##*/} could not be written in the backup folder"
    return 1
  fi
}

# mi_bring COPY-COMMAND: brings the archive, its checksum file, and the handoff
# file into the backup folder, the handoff file last. "COPY-COMMAND NAME TARGET"
# copies one file. HO_* are set.
mi_bring() {
  local copy=$1 handoff=$2 name sum
  for name in "$HO_BACKUP" "$HO_BACKUP.sha256"; do
    MI_PARTIAL="$MI_STORE/$name.partial"
    rm -f "${MI_PARTIAL:?}"
    info "Copying $name"
    "$copy" "$name" "$MI_PARTIAL" || return 1
    if [ "$name" = "$HO_BACKUP" ]; then
      sum=$(ar_sha "$MI_PARTIAL")
      if [ "$sum" != "$HO_SHA" ]; then
        refuse "The copied backup does not match the handoff file: it is damaged or incomplete" \
          "The copy was removed. Bring the backup here again from the old Mac, then run the command again."
        return 1
      fi
    elif [ "$(cut -c1-64 "$MI_PARTIAL" | head -1)" != "$HO_SHA" ]; then
      refuse "The checksum file does not match the handoff file: $name" "Bring all three files here again from the old Mac."
      return 1
    fi
    mi_keep "$MI_PARTIAL" "$MI_STORE/$name" || return 1
    MI_PARTIAL=""
  done
  MI_PARTIAL="$MI_STORE/$HO_BACKUP.handoff.partial"
  if ! cp "$handoff" "$MI_PARTIAL" 2>/dev/null || ! cmp -s "$handoff" "$MI_PARTIAL"; then
    refuse "The handoff file could not be written in the backup folder" "Is the disk full?"
    return 1
  fi
  mi_keep "$MI_PARTIAL" "$MI_STORE/$HO_BACKUP.handoff" || return 1
  MI_PARTIAL=""
  MI_ARCHIVE="$MI_STORE/$HO_BACKUP"
  MI_HANDOFF="$MI_ARCHIVE.handoff"
  pass "The three files of the move are in $(show_path "$MI_STORE")"
}

# From a drive or a folder.
MI_SOURCE=""
mi_copy_local() { # mi_copy_local NAME TARGET
  if ! cp "$MI_SOURCE/$1" "$2" 2>/dev/null; then
    refuse "The file could not be copied completely: $1" "Is the drive still connected, and is there room in the backup folder?"
    return 1
  fi
}
mi_from_folder() {
  local want=$BACKUP name f missing="" size free
  case "$want" in
    "~/"*) want="${HOME:-}/${want#??}" ;;
    */*) ;;
    *) want="$MI_STORE/$want" ;;
  esac
  name=${want##*/}
  if ! ws_valid_backup_name "$name"; then
    refuse "Not the backup of a move: ${name:-$want}" "Name the .tar.gz file that 'make move-out' made: BACKUP=<folder>/mcms-<date>-<time>-pre-move.tar.gz"
    return 1
  fi
  for f in "$want" "$want.sha256" "$want.handoff"; do
    [ -f "$f" ] && [ ! -L "$f" ] && [ -r "$f" ] || missing="$missing ${f##*/}"
  done
  if [ -n "$missing" ]; then
    refuse "Not all three files of the move are in $(show_path "${want%/*}")" "Missing or not readable:$missing" \
      "Copy all three from the move folder of the old Mac, with the names they have there."
    return 1
  fi
  mi_take_handoff "$want.handoff" || return 1
  if [ "$HO_BACKUP" != "$name" ]; then
    refuse "The handoff file belongs to another backup: $HO_BACKUP" "Keep the names that the files have on the old Mac."
    return 1
  fi
  MI_SOURCE=$(CDPATH='' cd "${want%/*}" >/dev/null 2>&1 && pwd -P) || refuse "The folder cannot be opened: $(show_path "${want%/*}")" || return 1
  pass "All three files are in $(show_path "$MI_SOURCE"), and the handoff file is for this move"
  if [ "$MI_SOURCE" -ef "$MI_STORE" ]; then
    MI_ARCHIVE="$MI_STORE/$name"
    MI_HANDOFF="$MI_ARCHIVE.handoff"
    info "They are in this Mac's backup folder already"
    return 0
  fi
  size=$(stat -f %z "$want")
  free=$(df -Pk "$MI_STORE" 2>/dev/null | awk 'NR == 2 { print $4 }')
  case "$free" in
    '' | *[!0-9]*) ;;
    *)
      if [ $((free * 1024)) -le "$size" ]; then
        refuse "Not enough room in the backup folder: $((size / 1048576 + 1)) MB needed, $((free / 1024)) MB free"
        return 1
      fi
      ;;
  esac
  if [ "$MI_DRY" -eq 1 ]; then
    info "Reading the whole backup"
    if [ "$(ar_sha "$want")" != "$HO_SHA" ]; then
      refuse "The backup does not match the handoff file: it is damaged or incomplete" "Copy it again from the old Mac."
      return 1
    fi
    pass "The backup matches the handoff file"
    return 0
  fi
  mi_bring mi_copy_local "$want.handoff"
}

# From the old Mac, over SSH.
MI_TARGET=""            # <user>@<host>
MI_HOST=""
MI_FOLDER=""
mi_parse_from() {
  local folder=$MI_DEFAULT_FOLDER target=$FROM
  case "$target" in
    *:*)
      folder=${target#*:}
      target=${target%%:*}
      ;;
  esac
  case "$folder" in "~/"*) folder=${folder#??} ;; esac
  while :; do case "$folder" in ?*/) folder=${folder%/} ;; *) break ;; esac; done
  # Nothing here may look like an option, or mean something to a shell.
  if ! [[ "$target" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*@[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
    printf 'FROM must be <user>@<old-mac>.local, as make move-out printed it.\n' >&2
    return 1
  fi
  if ! [[ "$folder" =~ ^[A-Za-z0-9._/][A-Za-z0-9._/@+\ -]*$ ]] || [[ "/$folder/" == */../* ]]; then
    printf 'The folder in FROM holds characters that a network copy cannot use. Bring the files with AirDrop or a drive.\n' >&2
    return 1
  fi
  MI_TARGET=$target
  MI_HOST=${target#*@}
  MI_FOLDER=$folder
}

# What every connection has in common: no settings or keys of this user, and only
# the host key that the operator compared.
mi_ssh_options() {
  MI_OPTS=(-F /dev/null -o "UserKnownHostsFile=$MI_TMP/known" -o GlobalKnownHostsFile=/dev/null
    -o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519 -o UpdateHostKeys=no
    -o "ControlPath=$MI_TMP/c" -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=3
    -o ForwardAgent=no -o ForwardX11=no)
}

mi_net_close() {
  [ "$MI_NET" -eq 1 ] || return 0
  MI_NET=0
  ssh "${MI_OPTS[@]}" -O exit "$MI_TARGET" >/dev/null 2>&1
}

# Shows the fingerprint of the old Mac. Nothing is sent but the question for it.
mi_net_key() {
  local prints
  MI_TMP=$(mktemp -d /tmp/mcms-move.XXXXXX) || return 1
  mi_ssh_options
  info "Asking the old Mac for its fingerprint"
  # Twice: the first answer of a Mac that was idle can be too late.
  ssh-keyscan -T 10 -t ed25519 "$MI_HOST" 2>/dev/null | grep -v '^#' >"$MI_TMP/known"
  [ -s "$MI_TMP/known" ] || { sleep 2; ssh-keyscan -T 10 -t ed25519 "$MI_HOST" 2>/dev/null | grep -v '^#' >"$MI_TMP/known"; }
  if [ ! -s "$MI_TMP/known" ]; then
    refuse "The old Mac does not answer over the network" \
      "Check that both Macs are on the same home network, that the old Mac is awake, and the name after the @." \
      "On the old Mac, Remote Login must be on: System Settings, General, Sharing, Remote Login." \
      "After wrong passwords the old Mac may refuse to answer for a while: wait two minutes." \
      "Or bring the files with AirDrop or a drive, and use BACKUP=<file>."
    return 1
  fi
  prints=$(ssh-keygen -lf "$MI_TMP/known" 2>/dev/null | awk '$2 ~ /^SHA256:/ { print $2 }' | sort -u)
  if [ "$(printf '%s\n' "$prints" | grep -c .)" -ne 1 ]; then
    refuse "The old Mac's fingerprint could not be read"
    return 1
  fi
  printf '\n  Fingerprint of the Mac that answered:\n    %s\n' "$prints"
  note "It must be the one that 'make move-out' or 'make move-status' shows on the old Mac."
}

# One connection, with one password, that every copy below uses.
mi_net_open() {
  local rc
  if ! ws_typed "$MI_MATCH_PHRASE"; then
    note "If they differ, another device answered. Check the name after the @, and do not type a password."
    return 1
  fi
  printf '\n  Now the password of that user on the OLD Mac. It is not saved.\n'
  MI_NET=1
  ssh "${MI_OPTS[@]}" -M -o ControlPersist=120 -o PubkeyAuthentication=no \
    -o PreferredAuthentications=keyboard-interactive,password -o NumberOfPasswordPrompts=3 \
    -f -N "$MI_TARGET" 2>"$MI_TMP/err"
  rc=$?
  [ "$rc" -ne 0 ] || { pass "Connected to the old Mac"; return 0; }
  if grep -qi 'host key verification failed\|identification has changed' "$MI_TMP/err"; then
    refuse "The old Mac now shows another fingerprint than the one you compared" "No password was sent. Do not go on. Check the network and the name after the @."
  elif grep -qi 'permission denied\|too many authentication' "$MI_TMP/err"; then
    refuse "The old Mac did not accept the user or the password" \
      "Use the password of that user on the old Mac. Under Remote Login there, the user must be allowed."
  else
    refuse "The connection to the old Mac could not be made" "Check the network and Remote Login, then try again."
  fi
  return 1
}

mi_scp() { # mi_scp REMOTE-NAME TARGET
  scp "${MI_OPTS[@]}" -o ControlMaster=no -o BatchMode=yes "$MI_TARGET:$MI_FOLDER/$1" "$2" 2>"$MI_TMP/err"
}
mi_net_alive() { ssh "${MI_OPTS[@]}" -O check "$MI_TARGET" >/dev/null 2>&1; }
mi_net_lost() {
  refuse "The connection to the old Mac was lost" "Check the network and Remote Login on the old Mac, then run the same command again."
}
mi_copy_net() { # mi_copy_net NAME TARGET
  mi_scp "$1" "$2" && return 0
  if ! mi_net_alive; then
    mi_net_lost
  elif grep -qi 'no such file' "$MI_TMP/err"; then
    refuse "The old Mac does not have the file $1 in its move folder" "Run 'make move-out' there again, as before. It puts all three files there."
  else
    refuse "The file could not be copied completely: $1" "Is there room in the backup folder? $(tail -1 "$MI_TMP/err")"
  fi
  return 1
}

mi_from_network() {
  local f found=""
  mi_net_key || return 1
  if [ "$MI_DRY" -eq 1 ]; then
    info "A real run asks you to compare it, asks for the password, and copies the three files"
    return 0
  fi
  mi_net_open || return 1
  mkdir "$MI_TMP/h" || return 1
  if ! mi_scp 'mcms-*.handoff' "$MI_TMP/h/" && [ -z "$(ls "$MI_TMP/h")" ]; then
    mi_net_alive || { mi_net_lost; return 1; }
    refuse "The old Mac has no handoff file in its move folder" \
      "'make move-out' writes it as its last step. Check on the old Mac that it finished: 'make move-status'." \
      "If it uses another settings folder, copy the whole FROM= value that 'make move-out' printed."
    return 1
  fi
  # Files of an earlier move may still be there.
  for f in "$MI_TMP"/h/mcms-*.handoff; do
    if ws_read_handoff "$f" && [ "$(ws_doc_get attempt)" = "$MI_ATTEMPT" ]; then found=$f; fi
  done
  if [ -z "$found" ]; then
    refuse "The old Mac has a handoff file, but not for this move" \
      "On the old Mac, 'make move-out' must get the code of this Mac: TO=$MI_ATTEMPT"
    return 1
  fi
  mi_take_handoff "$found" || return 1
  pass "The old Mac has the handoff file for this move"
  mi_bring mi_copy_net "$found" || return 1
  mi_net_close
}

# The files of a move that are here already, from an earlier run, and complete.
mi_files_here() {
  MI_HANDOFF=$(mi_local_handoff)
  [ -n "$MI_HANDOFF" ] || return 1
  mi_take_handoff "$MI_HANDOFF" >/dev/null 2>&1 || return 1
  MI_ARCHIVE="$MI_STORE/$HO_BACKUP"
  [ "$MI_HANDOFF" = "$MI_ARCHIVE.handoff" ] && [ -f "$MI_ARCHIVE" ] && [ ! -L "$MI_ARCHIVE" ] &&
    [ "$(ar_sha "$MI_ARCHIVE")" = "$HO_SHA" ] && ar_check_sum "$MI_ARCHIVE"
}

# BACKUP= names a handoff file that differs from the one here: the operator
# brought a new one, so the old one is not used.
mi_other_source() {
  local src=${BACKUP:-}
  case "$src" in "~/"*) src="${HOME:-}/${src#??}" ;; */*) ;; *) return 1 ;; esac
  [ -r "$src.handoff" ] && ! cmp -s "$src.handoff" "$MI_HANDOFF"
}

# The files that are here agree with each other, but not with what is in the
# backup. Without its name, the next run does not take this handoff file again.
mi_set_aside() {
  mv -n "$MI_HANDOFF" "$MI_HANDOFF.damaged-$(date +%Y%m%d-%H%M%S)" 2>/dev/null
}

mi_get_files() {
  if mi_files_here && ! mi_other_source; then
    pass "The three files of this move are in the backup folder already, and complete"
    return 0
  fi
  if [ -n "${BACKUP:-}" ]; then
    mi_from_folder
  elif [ -n "${FROM:-}" ]; then
    mi_from_network
  else
    refuse "The files of this move are not in the backup folder, or are damaged" \
      "Say where they are: make move-in FROM=<user>@<old-mac>.local, or make move-in BACKUP=<file>"
  fi
}

# --- The gates ----------------------------------------------------------------------------

mi_gate_backup() {
  find_backup "$MI_ARCHIVE" || return 1
  if [ "$(ar_sha "$RST_ARCHIVE")" != "$HO_SHA" ]; then
    refuse "The backup does not match the handoff file: it is damaged or incomplete" \
      "Bring the three files here again from the old Mac, then run the command again."
    return 1
  fi
  pass "The backup is the one that the old Mac handed over (checksum in the handoff file)"
  check_archive
}

# Removes this move's own waiting copy.
mi_drop_incoming() {
  [ -e "$MI_INCOMING" ] || [ -L "$MI_INCOMING" ] || return 0
  case "$MI_INCOMING" in
    /*/?*.incoming-????????????????) rm -rf "${MI_INCOMING:?}" ;;
  esac
  if [ -e "$MI_INCOMING" ] || [ -L "$MI_INCOMING" ]; then
    refuse "The waiting copy could not be removed: $(show_path "$MI_INCOMING")"
    return 1
  fi
}

# Unpacks the backup next to the data folder, and checks every file.
mi_unpack() {
  mi_drop_incoming || return 1
  check_space "${SRV_DATA%/*}" 512 || return 1
  if ! mkdir "$MI_INCOMING"; then
    refuse "Could not create a folder in $(show_path "${SRV_DATA%/*}")"
    return 1
  fi
  unpack_backup "$MI_INCOMING" || return 1
  if [ "$MF_WORLD_ID" != "$HO_WORLD" ]; then
    refuse "The backup is of another world than the handoff file names" \
      "Run 'make move-out' on the old Mac again, as before, and bring the three files here again."
    mi_set_aside
    return 1
  fi
  pass "The backup holds the world that the old Mac handed over (same world ID)"
  check_pins_match
}

mi_gate_world() {
  local players ops
  mi_unpack || return 1
  players=$(ws_accounts_sum "$MI_INCOMING/data/whitelist.json" "$HO_WORLD") || players=""
  ops=$(ws_accounts_sum "$MI_INCOMING/data/ops.json" "$HO_WORLD") || ops=""
  if [ "$players" != "$HO_PLAYERS" ] || [ "$ops" != "$HO_OPS" ]; then
    refuse "The allowlist or the operators in the backup are not those of the old Mac" \
      "Run 'make move-out' on the old Mac again, as before, and bring the three files here again."
    mi_set_aside
    return 1
  fi
  pass "The allowlist and the operators match the old Mac"
  info "Now the isolated test server (make restore-test). No player can join it."
  printf '\n'
  if ! env -u ALLOW_VERSION_CHANGE -u FROM BACKUP="$MI_ARCHIVE" SIGN="$HO_SIGN" SIGN_TEXT="$HO_TEXT" "$MI_DIR/restore-test.sh"; then
    printf '\n'
    refuse "The world was not proven in the isolated test server"
    return 1
  fi
  printf '\n'
  pass "The world loads, with the versions and the sign of the old Mac"
}

# The proof that the old Mac gave its world up, once more: a long time may have
# passed since it was read.
mi_gate_handoff() {
  local seal=$HO_SEAL
  mi_take_handoff "$MI_HANDOFF" || return 1
  if [ "$HO_SEAL" != "$seal" ] || [ "$MI_ARCHIVE" != "$MI_STORE/$HO_BACKUP" ]; then
    refuse "The handoff file changed during the move" "Run the command again."
    return 1
  fi
  pass "Another Mac gave this world up, for the code of this Mac"
}

# mi_holds FOLDER: does FOLDER, as a data folder, hold exactly the files of the
# backup? Every file is read.
mi_holds() {
  local sums want have
  [ -d "$1" ] && [ ! -L "$1" ] || return 1
  sums=$(ar_manifest "$MI_ARCHIVE" | sed '1,/^files:$/d')
  want=$(printf '%s\n' "$sums" | grep -Ec '^[0-9a-f]{64}  data/.')
  have=$(find "$1" -type f ! -name .DS_Store -print | wc -l | tr -d ' ')
  [ "$want" -gt 0 ] && [ "$want" = "$have" ] || return 1
  (cd "$1" && printf '%s\n' "$sums" | sed 's|^\([0-9a-f]*  \)data/|\1|' | shasum -a 256 -c --status 2>/dev/null)
}

# The record says "placing": puts the world into the data folder, then opens
# play. Safe to run again after a stop at any point.
mi_place() {
  local old p
  p=$(show_path "$SRV_DATA")
  if ! mi_holds "$SRV_DATA"; then
    if ! mi_holds "$MI_INCOMING/data"; then
      info "The waiting copy is not complete; unpacking the backup again"
      mi_unpack || return 1
    fi
    # From here to the end of the swap, Control-C waits.
    trap '' INT TERM HUP
    if [ -d "$SRV_DATA" ] && folder_is_empty "$SRV_DATA"; then
      rm -f "$SRV_DATA/.DS_Store"
      rmdir "$SRV_DATA" 2>/dev/null
    fi
    if [ -e "$SRV_DATA" ] || [ -L "$SRV_DATA" ]; then
      old="$SRV_DATA.before-move-$(date +%Y%m%d-%H%M%S)"
      if [ -e "$old" ] || [ -L "$old" ] || ! mv "$SRV_DATA" "$old"; then
        refuse "The current data folder could not be renamed to $(show_path "$old")" "Nothing in it was changed."
        return 1
      fi
      pass "What was in the data folder is kept: $(show_path "$old")"
    fi
    if [ -e "$SRV_DATA" ] || ! mv "$MI_INCOMING/data" "$SRV_DATA"; then
      refuse "The world could not be put into the data folder: $p"
      return 1
    fi
  fi
  world_state "$SRV_DATA"
  if [ "$SRV_STATE" != world ]; then
    refuse "The world in the data folder cannot be read: $p"
    return 1
  fi
  pass "The world is in the data folder: $p"
  mi_drop_incoming || return 1
  if ! ws_update active "$HO_WORLD" none; then
    refuse "The world record could not be written: $WS_ERROR"
    return 1
  fi
  pass "Recorded: this Mac runs this world"
}

mi_gate_complete() {
  if ! mi_holds "$MI_INCOMING/data"; then
    refuse "The waiting copy of the world changed since it was checked" "Run the command again."
    return 1
  fi
  mi_no_server || return 1
  ws_load
  if [ "$WS_STATUS:$WS_STATE:$WS_ATTEMPT" != "ok:setup-incomplete:$MI_ATTEMPT" ]; then
    refuse "The world record changed during the move" "It is now: $(ws_describe)" "Run 'make move-status'."
    return 1
  fi
  if ! ws_update placing "$HO_WORLD" "$MI_ATTEMPT" place-world; then
    refuse "The world record could not be written: $WS_ERROR" "Run 'make move-status'."
    return 1
  fi
  pass "Recorded: the move is complete, and the world is being put in place"
  mi_place
}

# --- make move-prepare -----------------------------------------------------------------------

mi_show_code() {
  printf '\nDestination code: %s\n\n' "$MI_ATTEMPT"
  printf 'On the OLD Mac, with the position and the words of a sign in your world:\n\n'
  printf '  make move-out TO=%s SIGN="X Y Z" SIGN_TEXT="words"\n\n' "$MI_ATTEMPT"
  printf "Then bring the files here with 'make move-in'. Play is blocked on this Mac until that is done.\n"
}

mi_prepare() {
  local confirm="" seal
  printf 'Start a move to this Mac (make move-prepare)\n'
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  mi_check_place || return 1
  pass "The world will go to $(show_path "$SRV_DATA")"
  mi_lock || return 1

  section "World record"
  ws_load
  world_state "$SRV_DATA"
  case "$WS_STATUS:$WS_STATE" in
    ok:setup-incomplete)
      MI_ATTEMPT=$WS_ATTEMPT
      pass "A move to this Mac is open already. Its code stays the same."
      mi_no_server || return 1
      mi_show_code
      return 0
      ;;
    missing:*)
      check_no_move_traces || return 1
      if [ "$SRV_STATE" = missing ] || [ "$SRV_STATE" = empty ]; then
        pass "This Mac has no world yet"
      else
        warn "There is a data folder on this Mac already: $(show_path "$SRV_DATA")"
        confirm=$MI_CLOSE_PHRASE
      fi
      ;;
    ok:active)
      warn "This Mac runs a world now"
      confirm=$MI_CLOSE_PHRASE
      ;;
    ok:handed-off)
      info "The world moved from this Mac to another one. This starts a move back."
      confirm=$MI_BACK_PHRASE
      ;;
    ok:aborted)
      # The old Mac may still need the release file of the move that was given up.
      MI_ATTEMPT=$WS_ATTEMPT
      mi_store || return 1
      mi_release || return 1
      pass "The last move to this Mac was given up; this is a new one"
      ;;
    *)
      ws_refuse
      return 1
      ;;
  esac
  seal=$WS_SEAL

  section "Server"
  mi_no_server || return 1

  if [ "$confirm" = "$MI_CLOSE_PHRASE" ]; then
    section "Confirm"
    info "Is this the NEW Mac? On the Mac whose world you want to move, stop here: the command there is 'make move-out'."
    note "If you go on, the world that is on this Mac now cannot be played any more. It is kept, but another world takes its place."
    note "To have it back later you need a backup. If you have none, stop here and run 'make backup' first."
    note "To keep playing it, stop here, and use another settings folder (MC_CONFIG_DIR) for the moved world."
    ws_typed "$confirm" || return 1
  elif [ -n "$confirm" ]; then
    section "Confirm"
    info "Go on only if the move to the other Mac was completed there, and you want the world back here."
    note "If you want to give up a move that is not complete, stop here: use 'make move-abort' on the other Mac, then 'make move-cancel' here."
    ws_typed "$confirm" || return 1
  fi

  section "Start the move"
  MI_ATTEMPT=$(ws_new_attempt) && ws_valid_attempt "$MI_ATTEMPT" || refuse "A destination code could not be made" || return 1
  # The question may have waited for a long time.
  ws_load
  if [ "$WS_SEAL" != "$seal" ]; then
    refuse "The world record changed in the meantime" "Nothing was changed. Run 'make move-status'."
    return 1
  fi
  if [ "$WS_STATUS" = missing ]; then
    ws_create setup-incomplete none "$MI_ATTEMPT" prepare
  else
    ws_update setup-incomplete none "$MI_ATTEMPT" prepare
  fi || {
    refuse "The world record could not be written: $WS_ERROR" "Run 'make move-status'."
    return 1
  }
  pass "Recorded: a move to this Mac is open, and play is blocked here"
  # Again: a server may have been started since.
  mi_no_server || return 1
  if ./scripts/preflight.sh >/dev/null 2>&1; then
    pass "Preflight passes on this Mac"
  else
    warn "Preflight does not pass on this Mac yet"
    note "Run 'make preflight' and fix what it says before you run 'make move-out' on the old Mac: 'make move-in' needs it."
  fi
  mi_show_code
}

# --- make move-in --------------------------------------------------------------------------------

# Is this the Mac that a completed move brought its world to?
mi_was_completed() {
  local f
  MI_STORE=$(backup_dir_path)
  [ "$WS_STATE" = active ] && [ -d "$MI_STORE" ] || return 1
  for f in "$MI_STORE"/mcms-*.handoff; do
    [ -f "$f" ] && ws_read_handoff "$f" && [ "$(ws_doc_get world_id)" = "$WS_WORLD" ] &&
      [ "$(ws_doc_get from_mac)" != "$(ar_mac_id)" ] && return 0
  done
  return 1
}

mi_done() {
  printf '\nmove-in: done. The world is on this Mac, and only this Mac may run it.\n'
  printf "Next: 'make up', then 'make health'. Join once and look at your sign. Then 'make backup' and 'make backup-schedule'.\n"
  printf 'On the old Mac, turn Remote Login off if you turned it on for this move.\n'
  printf 'The files of the move hold player names. Delete the copies outside the backup folder.\n'
}

mi_run() {
  if [ "$MI_DRY" -eq 1 ]; then
    printf 'What make move-in would do (DRY_RUN=1: nothing is changed)\n'
  else
    printf 'Bring the world to this Mac (make move-in)\n'
  fi
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  mi_check_place || return 1
  pass "The world will go to $(show_path "$SRV_DATA")"
  [ "$MI_DRY" -eq 1 ] || mi_lock || return 1

  section "World record"
  ws_load
  case "$WS_STATUS:$WS_STATE" in
    ok:setup-incomplete | ok:placing) ;;
    ok:active)
      if mi_was_completed; then
        pass "The move is complete already: this Mac runs the world. Nothing was changed."
        note "$(ws_next)"
        return 0
      fi
      refuse "No move to this Mac is open: it runs its own world" "To move a world here, start with 'make move-prepare'."
      return 1
      ;;
    missing:*)
      check_no_move_traces || return 1
      refuse "No move to this Mac is open" "Start with 'make move-prepare'. It prints the code that the old Mac needs."
      return 1
      ;;
    *)
      ws_refuse
      return 1
      ;;
  esac
  MI_ATTEMPT=$WS_ATTEMPT
  MI_INCOMING="$SRV_DATA.incoming-$MI_ATTEMPT"
  MI_OPEN=1
  pass "A move to this Mac is open (code $MI_ATTEMPT)"

  if [ "$WS_STATE" = placing ]; then
    MI_STEP="Gate 5 of 5: put the world in place"
    section "$MI_STEP"
    info "The gates were passed before. This finishes the last step."
    if [ "$MI_DRY" -eq 1 ]; then
      printf '\nmove-in: dry run. Nothing was changed.\n'
      return 0
    fi
    local world=$WS_WORLD
    mi_store || return 1
    if ! mi_files_here || [ "$HO_WORLD" != "$world" ]; then
      ws_load
      mi_get_files || return 1
    fi
    if [ "$HO_WORLD" != "$world" ]; then
      refuse "The handoff file names another world than the record"
      return 1
    fi
    ws_load
    mi_gate_backup || return 1
    mi_no_server || return 1
    mi_place || return 1
    mi_done
    return 0
  fi

  mi_step preflight "Gate 1 of 5: this Mac is ready" || return 1
  mi_no_server || return 1
  run_preflight || return 1
  mi_store || return 1

  mi_step copy-files "The files of the move" || return 1
  mi_get_files || return 1
  if [ "$MI_DRY" -eq 1 ]; then
    section "Then"
    info "Gate 2: compare the backup with the handoff file"
    info "Gate 3: unpack it to $(show_path "$MI_INCOMING"), and load it in an isolated test server"
    info "Gate 4: check that the old Mac gave the world up for this Mac"
    info "Gate 5: record the move as complete, and put the world into $(show_path "$SRV_DATA")"
    [ ! -e "$SRV_DATA" ] || folder_is_empty "$SRV_DATA" || note "What is there now would be renamed, not deleted."
    printf '\nmove-in: dry run. Nothing was changed.\n'
    return 0
  fi

  mi_step check-backup "Gate 2 of 5: the backup is the one the old Mac handed over" || return 1
  mi_gate_backup || return 1
  mi_step check-world "Gate 3 of 5: the world is the right one" || return 1
  mi_gate_world || return 1
  mi_step check-handoff "Gate 4 of 5: the old Mac gave the world up" || return 1
  mi_gate_handoff || return 1
  # The backup was read in gate 2, and the test server read it again since.
  [ "$(ar_sha "$MI_ARCHIVE")" = "$HO_SHA" ] || refuse "The backup changed during the move" "Run the command again." || return 1
  mi_step complete "Gate 5 of 5: put the world in place" || return 1
  mi_gate_complete || return 1
  mi_done
}

MI_OPEN=0
mi_in() {
  mi_run && return 0
  if [ "$MI_OPEN" -eq 1 ] && [ "$MI_DRY" -eq 0 ]; then
    printf '\nmove-in: STOPPED at "%s". Play stays blocked on this Mac.\n' "${MI_STEP:-World record}"
    printf "Nothing that was on this Mac before was deleted. When the cause is fixed, run the same 'make move-in' command again.\n"
  fi
  return 1
}

# --- make move-abort ----------------------------------------------------------------------------------

# The release file of the attempt that the record gives up. Writes it, or finds
# the one that is there. After ws_load, in state aborted. Prints its path.
mi_release() {
  local f="$MI_STORE/mcms-$MI_ATTEMPT.release" aside
  MI_RELEASE=$f
  if [ -e "$f" ] || [ -L "$f" ]; then
    if [ ! -L "$f" ] && ws_read_release "$f" && [ "$(ws_doc_get attempt)" = "$MI_ATTEMPT" ] && [ "$(ws_doc_get world_id)" = "$WS_WORLD" ]; then
      pass "The release file is there: $(show_path "$f")"
      return 0
    fi
    aside="$f.damaged-$(date +%Y%m%d-%H%M%S)"
    if [ -e "$aside" ] || ! mv "$f" "$aside"; then
      refuse "A damaged release file is in the way: $(show_path "$f")" "Move it away, then run the command again."
      return 1
    fi
    note "A damaged release file was renamed to ${aside##*/}."
  fi
  if ! printf 'attempt=%s\nworld_id=%s\nfrom_mac=%s\ncreated=%s\n' "$MI_ATTEMPT" "$WS_WORLD" "$(ar_mac_id)" "$(ws_now)" | ws_write_release "$f"; then
    refuse "The release file could not be written: $WS_ERROR" "The move is given up all the same. Run 'make move-abort' again to write the file."
    return 1
  fi
  pass "Wrote the release file: $(show_path "$f")"
}

mi_abort() {
  local world=none f
  printf 'Give up the move to this Mac (make move-abort)\n'
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  mi_store || return 1
  mi_lock || return 1

  section "World record"
  ws_load
  case "$WS_STATUS:$WS_STATE" in
    ok:setup-incomplete)
      MI_ATTEMPT=$WS_ATTEMPT
      f=$(mi_local_handoff)
      if [ -n "$f" ] && ws_read_handoff "$f"; then world=$(ws_doc_get world_id); fi
      if ! ws_update aborted "$world" "$MI_ATTEMPT" abort; then
        refuse "The world record could not be written: $WS_ERROR" "Nothing was changed. Run 'make move-status'."
        return 1
      fi
      pass "Recorded: this move is given up for good. This Mac refuses its files from now on"
      ;;
    ok:aborted)
      MI_ATTEMPT=$WS_ATTEMPT
      pass "The move was given up before"
      ;;
    ok:placing)
      refuse "The move can no longer be given up: every gate was passed, and the world belongs to this Mac" \
        "Run the same 'make move-in' command again to finish it. To send the world back afterwards, start a new move."
      return 1
      ;;
    ok:active)
      refuse "There is no move to give up: this Mac runs its world" \
        "After a completed move, no release file is written. To send the world to the other Mac, start a new move: 'make move-prepare' there."
      return 1
      ;;
    missing:*)
      check_no_move_traces || return 1
      refuse "There is no move to give up on this Mac"
      return 1
      ;;
    *)
      ws_refuse
      return 1
      ;;
  esac

  section "This Mac's copy"
  MI_INCOMING="$SRV_DATA.incoming-$MI_ATTEMPT"
  # Before the release file, which tells the old Mac that no copy can be opened.
  mi_drop_incoming || { note "Run 'make move-abort' again. Without the release file the old Mac stays blocked."; return 1; }
  pass "No unpacked copy of the world is left on this Mac"

  section "Release file"
  mi_release || return 1
  printf '\nmove-abort: done. Bring that file to the OLD Mac, with AirDrop or a drive, and run there:\n\n'
  printf '  make move-cancel RELEASE=<folder>/%s\n\n' "${MI_RELEASE##*/}"
  printf "If 'make move-out' never finished on the old Mac, 'make move-cancel' alone is enough there.\n"
  printf "To try again, start over with 'make move-prepare' on this Mac.\n"
}

# --- Main -------------------------------------------------------------------------------------------------

mi_main() {
  cd "$SRV_ROOT" || return 1
  # A move never changes the version, whatever the shell says.
  unset ALLOW_VERSION_CHANGE
  case "$#:${1:-}" in
    1:prepare)
      mi_start
      mi_prepare
      ;;
    1:in)
      case "${DRY_RUN:-}" in '' | 0) ;; *) MI_DRY=1 ;; esac
      if [ -n "${FROM:-}" ] && [ -n "${BACKUP:-}" ]; then
        printf 'Give FROM= or BACKUP=, not both.\n' >&2
        return 2
      fi
      [ -z "${FROM:-}" ] || mi_parse_from || return 2
      mi_start
      mi_in
      ;;
    1:abort)
      mi_start
      mi_abort
      ;;
    *)
      printf 'Usage: scripts/move-in.sh prepare|in|abort   (make move-prepare, make move-in, make move-abort)\n' >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  mi_main "$@"
  exit $?
fi

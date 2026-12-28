#!/bin/bash
# Backups: take one, list them, check one.
#
# Usage:
#   scripts/backup.sh backup [LABEL]   take, check, and keep a backup, then
#                                      prune old ones (default label: manual)
#   scripts/backup.sh list             every backup, its pins, and its checksum
#   scripts/backup.sh verify BACKUP    check one backup (a path, or a file name
#                                      in the backup folder)
# Through make:  make backup [LABEL=...] | make backups | make backup-verify BACKUP=...
#
# Rules this script keeps (ADR-007, ADR-010):
#   - The server may be running or stopped. While it runs, world saving is
#     paused (RCON "save-off") only for the local copy, and is turned back on
#     whatever happens: after the copy, on any error or Control-C, and, if this
#     script itself is killed, by a timer inside the container.
#   - The live data folder is only read, never changed.
#   - An archive is written under a ".partial" name, read back, and compared
#     file by file with its manifest before it gets its final name.
#   - Pruning runs only after that, only for backups this Mac made with the
#     label "scheduled" or "manual", and never deletes a backup unless the ones
#     that stand in for it pass their checksum.
#
# Secrets: passwords are blanked or left out of the copy (scripts/lib/archive.sh)
# and never printed.
#
# Exit code: 0 done, 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u

BK_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# The output helpers, the resolved configuration, and the container functions.
# shellcheck source=server.sh
. "$BK_DIR/server.sh"
# shellcheck source=lib/backup-dest.sh
. "$BK_DIR/lib/backup-dest.sh"
# shellcheck source=lib/archive.sh
. "$BK_DIR/lib/archive.sh"

# In the settings folder, because every checkout that shares the settings backs
# up the same server.
BK_LOCK="$SETTINGS_DIR/.backup-lock"
BK_TOKEN_FILE=/tmp/mcms-backup-save-off     # inside the container, not in /data
BK_TIMER_S=900                # the timer in the container turns saving on again after this
BK_RCON_TIMEOUT=30
BK_FLUSH_TIMEOUT=300

BK_DEST=""                    # the backup folder, absolute
BK_TMP=""                     # staging folder of this run
BK_LOCKED=0
BK_PARTIAL=""                 # unfinished archive, without the .partial ending
BK_SAVE_OFF=0                 # 1 from just before "save-off" until "save-on" worked
BK_CID=""                     # the running server's container, or ""
BK_OUT=""

# --- Cleanup ----------------------------------------------------------------

bk_cleanup() {
  trap '' INT TERM HUP
  if [ "$BK_SAVE_OFF" -eq 1 ]; then
    save_on
  fi
  if [ -n "$BK_PARTIAL" ]; then
    rm -f "${BK_PARTIAL:?}.partial" "${BK_PARTIAL:?}.sha256.partial"
  fi
  [ -z "$BK_TMP" ] || rm -rf "${BK_TMP:?}"
  if [ "$BK_LOCKED" -eq 1 ]; then
    rm -f "${BK_LOCK:?}/pid"
    rmdir "$BK_LOCK" 2>/dev/null
  fi
}

bk_traps() {
  trap bk_cleanup EXIT
  trap 'printf "\nInterrupted.\n"; exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  # "make backup | head" must not kill this script while saving is paused.
  trap '' PIPE
}

# One backup at a time on this Mac.
bk_lock() {
  local pid boot
  mkdir -p "$SRV_ROOT/runtime" || refuse "The runtime folder could not be created" || return 1
  if ! mkdir "$BK_LOCK" 2>/dev/null; then
    pid=$(cat "$BK_LOCK/pid" 2>/dev/null)
    if [ -z "$pid" ]; then
      # Another run may be between its mkdir and writing its number.
      sleep 2
      pid=$(cat "$BK_LOCK/pid" 2>/dev/null)
    fi
    # A number from before the Mac last started belongs to another program now.
    boot=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/^{ sec = \([0-9]*\),.*/\1/p')
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && [ "$(stat -f %m "$BK_LOCK" 2>/dev/null || echo 0)" -ge "${boot:-0}" ]; then
      refuse "Another backup is running (process $pid)" "Wait for it to finish, then try again."
      return 1
    fi
    note "A backup that did not finish left its lock behind; taking it over."
    rm -f "${BK_LOCK:?}/pid"
    rmdir "$BK_LOCK" 2>/dev/null
    mkdir "$BK_LOCK" 2>/dev/null || refuse "Another backup is running" "Wait for it to finish, then try again." || return 1
  fi
  BK_LOCKED=1
  printf '%s\n' "$$" >"$BK_LOCK/pid"
}

# --- Configuration ----------------------------------------------------------

# Sets BK_VALUE to MC_BACKUP_DIR: the shell first, then .env, as Compose does.
backup_dir_value() {
  if [ -n "${MC_BACKUP_DIR:-}" ]; then
    BK_VALUE=$MC_BACKUP_DIR
  else
    BK_VALUE=$(sed -n 's/^MC_BACKUP_DIR=//p' "$SETTINGS_ENV" 2>/dev/null | tail -1 | tr -d '\r')
  fi
}

# The Mac role from the site profile, read by preflight's own code.
mac_role() {
  (
    # shellcheck source=preflight.sh
    . "$BK_DIR/preflight.sh" && detect_profile_role && printf '%s' "$PF_ROLE"
  ) 2>/dev/null
}

# Checks the backup folder and sets BK_DEST. DATA may be "".
check_destination() {
  local data=$1 role=$2 level msg extra rc=0 out
  backup_dir_value
  out=$(bdest_check "$BK_VALUE" "$data" "$SRV_ROOT" "$role") || rc=1
  while IFS=$'\t' read -r level msg extra; do
    case "$level" in
      PASS) pass "$msg" ;;
      WARN) warn "$msg" ;;
      *) fail "$msg" ;;
    esac
    [ -z "$extra" ] || note "$extra"
  done <<EOT
$out
EOT
  [ "$rc" -eq 0 ] || return 1
  BK_DEST=$(CDPATH='' cd "$(bdest_path "$BK_VALUE" "$SRV_ROOT")" && pwd -P)
}

# Finds the backup folder for the read-only commands, without writing a probe.
find_destination() {
  local dir
  backup_dir_value
  case "$BK_VALUE" in
    ./?* | /?*) ;;
    *) refuse "MC_BACKUP_DIR is not set to a folder" "Set it in .env. See .env.example."; return 1 ;;
  esac
  dir=$(bdest_path "$BK_VALUE" "$SRV_ROOT")
  if bdest_unmounted "$dir"; then
    refuse "The drive or share for MC_BACKUP_DIR is not connected" "Connect it, then try again."
    return 1
  fi
  BK_DEST=$(CDPATH='' cd "$dir" 2>/dev/null && pwd -P) && [ -r "$BK_DEST" ] ||
    refuse "The MC_BACKUP_DIR folder does not exist or cannot be read" "Check the path in .env."
}

mb() { awk -v k="$1" 'BEGIN { if (k < 1024) printf "%d KB", k; else if (k < 1048576) printf "%.1f MB", k / 1024; else printf "%.1f GB", k / 1048576 }'; }
file_kb() { echo $((($(stat -f %z "$1" 2>/dev/null || echo 0) + 1023) / 1024)); }

# Room at the destination (3 times the last backup, or the world before the
# first) and on the Mac's disk (staging copy plus the unpacked check).
check_space() {
  local size=$1 last need free what
  last=$(ar_list "$BK_DEST" | head -1)
  if [ -n "$last" ]; then
    need=$(($(file_kb "$BK_DEST/$last") * 3))
    what="3 times the last backup"
  else
    need=$((size * 3))
    what="3 times the size of the world and settings"
  fi
  free=$(bdest_free_kb "$BK_DEST")
  if ! [ "${free:-x}" -ge "$need" ] 2>/dev/null; then
    refuse "Not enough free space in the backup folder: $(mb "${free:-0}") free, $(mb "$need") needed ($what)" \
      "Free some space there. Nothing is pruned to make room."
    return 1
  fi
  pass "Free space in the backup folder: $(mb "$free") ($(mb "$need") needed)"
  free=$(bdest_free_kb "$SRV_ROOT/runtime")
  need=$((size * 2 + 102400))
  if ! [ "${free:-x}" -ge "$need" ] 2>/dev/null; then
    refuse "Not enough free space on this Mac for the temporary copy: $(mb "${free:-0}") free, $(mb "$need") needed"
    return 1
  fi
}

# --- The running server -----------------------------------------------------

# rcon SECONDS COMMAND...: runs a server command. Sets BK_OUT to its answer.
rcon() {
  local limit=$1
  shift
  BK_OUT=$(perl -e 'alarm shift; exec @ARGV or exit 127' "$limit" \
    docker exec "$BK_CID" rcon-cli "$@" </dev/null 2>&1)
}

server_running() {
  [ "$(docker inspect --format '{{.State.Running}}' "$BK_CID" 2>/dev/null)" = true ]
}

# Starts the timer in the container. It watches a file there: when the file is
# gone, saving is on again and it ends. Otherwise it turns saving on itself.
start_save_timer() {
  local token
  token="$$-$(date +%s)"
  docker exec "$BK_CID" sh -c "printf %s '$token' > $BK_TOKEN_FILE" >/dev/null 2>&1 &&
    docker exec -d "$BK_CID" sh -c "
      n=0
      while [ \$n -lt $((BK_TIMER_S / 5)) ]; do
        sleep 5
        [ \"\$(cat $BK_TOKEN_FILE 2>/dev/null)\" = '$token' ] || exit 0
        n=\$((n + 1))
      done
      rcon-cli save-on && rm -f $BK_TOKEN_FILE" >/dev/null 2>&1
}

save_off() {
  BK_SAVE_OFF=1
  rcon "$BK_RCON_TIMEOUT" save-off || return 1
  case "$BK_OUT" in
    *"saving is now disabled"*) ;;
    *"already turned off"*) warn "World saving was already off; this backup turns it on again" ;;
    *) return 1 ;;
  esac
}

# Turns saving on again and confirms it. Keeps BK_SAVE_OFF at 1 if it cannot.
save_on() {
  local try=0
  while [ "$try" -lt 5 ]; do
    if rcon "$BK_RCON_TIMEOUT" save-on; then
      case "$BK_OUT" in
        *"saving is now enabled"* | *"already turned on"*)
          docker exec "$BK_CID" rm -f "$BK_TOKEN_FILE" >/dev/null 2>&1
          BK_SAVE_OFF=0
          pass "World saving is on again"
          return 0
          ;;
      esac
    fi
    if ! server_running; then
      BK_SAVE_OFF=0
      warn "The server stopped during the backup. World saving is on whenever it starts."
      return 0
    fi
    try=$((try + 1))
    sleep 2
  done
  fail "World saving could not be turned on again: the server may not be saving the world"
  note "Run 'docker exec $ST_NAME rcon-cli save-on', or 'make stop' (it saves the world) and then 'make up'."
  return 1
}

# Finds the server and decides how to copy. Sets BK_CID when it is running.
check_server() {
  local mount
  docker_running || refuse "Docker is not running, so it is not certain that the server is stopped" "Start Docker Desktop, then try again." || return 1
  find_container || return 1
  BK_CID=""
  BK_STARTED=none
  if [ -n "$SRV_CID" ]; then
    container_status "$SRV_CID" || refuse "The server container could not be inspected" || return 1
    BK_STARTED=$ST_STARTED
    case "$ST_STATUS" in
      created | exited) ;;
      running)
        if [ "$ST_HEALTH" = starting ]; then
          refuse "The server is still starting" "Wait until 'make inspect' shows it healthy, then try again."
          return 1
        fi
        BK_CID=$SRV_CID
        ;;
      *) refuse "The server container is $ST_STATUS" "Run 'make inspect'."; return 1 ;;
    esac
  fi
  check_no_other_user "$SRV_CID" || return 1
  if [ -z "$BK_CID" ]; then
    pass "The server is stopped; the saved world is copied as it is"
    return 0
  fi
  mount=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$BK_CID" 2>/dev/null)
  if [ "$mount" != "$SRV_DATA" ] && ! [ "$mount" -ef "$SRV_DATA" ]; then
    refuse "The running server uses a different data folder than MC_DATA_DIR" "Run 'make stop' and 'make up', or correct .env."
    return 1
  fi
  pass "The server is running ($ST_NAME) and keeps running"
}

# The container's own version settings, for the manifest.
read_container_pins() {
  local env
  CT_IMAGE=none CT_MINECRAFT=none CT_PAPER=none
  [ -n "$SRV_CID" ] || return 0
  CT_IMAGE=$(docker inspect --format '{{.Config.Image}}' "$SRV_CID" 2>/dev/null)
  env=$(docker inspect --format '{{range .Config.Env}}{{$k := index (split . "=") 0}}{{if or (eq $k "VERSION") (eq $k "PAPER_BUILD")}}{{println .}}{{end}}{{end}}' "$SRV_CID" 2>/dev/null)
  CT_MINECRAFT=$(printf '%s\n' "$env" | sed -n 's/^VERSION=//p' | tail -1)
  CT_PAPER=$(printf '%s\n' "$env" | sed -n 's/^PAPER_BUILD=//p' | tail -1)
  if [ "$CT_IMAGE" != "$PIN_IMAGE" ] || [ "$CT_MINECRAFT" != "$PIN_MINECRAFT" ] || [ "$CT_PAPER" != "$PIN_PAPER" ]; then
    warn "The server last ran with other versions than $SRV_VERSIONS_REL pins"
    note "It ran Minecraft $CT_MINECRAFT, Paper $CT_PAPER; the pins are $PIN_MINECRAFT, $PIN_PAPER. The manifest records both."
    note "For a backup before an upgrade, take it before you check out the new version."
  fi
}

# Copies the data folder to the staging folder, with saving paused if the
# server runs. Nothing else happens while saving is off.
take_copy() {
  local id_before start copied took=0 rc=0
  id_before=$(stat -L -f %d:%i "$SRV_DATA")
  if [ -n "$BK_CID" ]; then
    start_save_timer || refuse "The safety timer could not be started in the server container" || return 1
    start=$(date +%s)
    if ! save_off; then
      fail "World saving could not be paused (RCON)"
      note "The server may be busy or not ready. Run 'make inspect' and 'make logs'."
      return 1
    fi
    if ! rcon "$BK_FLUSH_TIMEOUT" save-all flush || [[ "$BK_OUT" != *"Saved the game"* ]]; then
      fail "The server did not confirm that it saved the world"
      return 1
    fi
  fi
  ar_copy "$SRV_DATA" "$BK_TMP/stage"
  rc=$?
  if [ -n "$BK_CID" ]; then
    copied=$(date +%s)
    took=$((copied - start))
    save_on || rc=2
  fi
  case "$rc" in
    1) fail "$AR_ERROR"; return 1 ;;
    2) return 1 ;;
  esac
  # Was this one quiet moment of one world?
  if [ "$took" -ge "$BK_TIMER_S" ]; then
    refuse "The copy took ${took}s, longer than saving may stay paused (${BK_TIMER_S}s)"
    return 1
  fi
  find_container || return 1
  if [ -n "$SRV_CID" ]; then container_status "$SRV_CID" || ST_STARTED=unknown; else ST_STARTED=none; fi
  if [ "$ST_STARTED" != "$BK_STARTED" ] || { [ -n "$BK_CID" ] && ! server_running; }; then
    refuse "The server started, stopped, or restarted during the copy" "The copy may be mixed, so it is not kept. Run the backup again."
    return 1
  fi
  if [ "$(stat -L -f %d:%i "$SRV_DATA" 2>/dev/null)" != "$id_before" ]; then
    refuse "The data folder was replaced during the copy" "Run the backup again."
    return 1
  fi
  if [ -n "$BK_CID" ]; then
    pass "Copied the world and settings (world saving was paused for ${took}s)"
  else
    pass "Copied the world and settings"
  fi
}

# Prints the name of a text file in the copy that holds the live RCON password.
# The password goes to grep through a pipe, never on a command line. World files
# are compressed and never hold settings, so they are not searched.
leaked_password() {
  local pw
  pw=$(
    {
      sed -n 's/^password[=:][[:space:]]*//p' "$SRV_DATA/.rcon-cli.env" "$SRV_DATA/.rcon-cli.yaml"
      sed -n 's/^rcon\.password=//p' "$SRV_DATA/server.properties"
    } 2>/dev/null | tr -d "\"'\r" | awk 'length($0) >= 8' | sort -u
  )
  [ -n "$pw" ] || return 1
  printf '%s\n' "$pw" >"$BK_TMP/check/.pw"
  (cd "$1" && find data -type f ! -path "data/$AR_WORLD/*" -print0 |
    xargs -0 grep -lF -f "$BK_TMP/check/.pw" 2>/dev/null | head -1) | grep .
  set -- $?
  rm -f "${BK_TMP:?}/check/.pw"
  return "$1"
}

# --- backup -----------------------------------------------------------------

cmd_backup() {
  local label=${1:-manual} role size stamp name commit mac_id leak sum state=stopped world_line=""
  if ! [[ "$label" =~ $AR_LABEL_RE ]]; then
    printf 'The label may hold letters, digits, ".", "_", and "-", up to 50 characters, and starts with a letter or digit.\n' >&2
    return 2
  fi
  umask 077
  printf 'Back up the world (make backup)\n'
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  role=$(mac_role)
  check_destination "$SRV_DATA" "$role" || return 1

  section "World and server"
  world_state "$SRV_DATA"
  if [ "$SRV_STATE" != world ]; then
    refuse "No usable saved world in the data folder ($SRV_STATE)" "Run 'make inspect'. Nothing was backed up, and no old backup was pruned."
    return 1
  fi
  if [ -L "$SRV_DATA/$SRV_WORLD" ]; then
    refuse "The world folder is a symbolic link" "Move the world into the data folder itself."
    return 1
  fi
  pass "Saved world present: $(show_path "$SRV_DATA")/$SRV_WORLD"
  bk_traps
  bk_lock || return 1
  check_server || return 1
  read_container_pins
  size=$(ar_size_kb "$SRV_DATA")
  check_space "$size" || return 1

  section "Copy"
  # Left over from a run that was killed. The lock says no other run uses them.
  find "$SRV_ROOT/runtime" -maxdepth 1 -type d -name '.backup-staging.??????' -exec rm -rf {} + 2>/dev/null
  find "$BK_DEST" -maxdepth 1 -type f -name 'mcms-*.partial' -mtime +1 -exec rm -f {} + 2>/dev/null
  BK_TMP=$(mktemp -d "$SRV_ROOT/runtime/.backup-staging.XXXXXX") || refuse "The staging folder could not be created" || return 1
  mkdir "$BK_TMP/stage" "$BK_TMP/check" || return 1
  stamp=$(date +%Y%m%d-%H%M%S)
  take_copy || return 1
  [ -z "$BK_CID" ] || state=running

  if ! ar_clean "$BK_TMP/stage"; then
    fail "$AR_ERROR"
    return 1
  fi
  if leak=$(leaked_password "$BK_TMP/stage"); then
    refuse "The RCON password appears in $leak, so the backup was not written" "Remove it from that file in the data folder, then try again."
    return 1
  fi
  pass "Left out passwords, keys, and files the server downloads again"
  [ "$AR_LINKS" -eq 0 ] || warn "$AR_LINKS link(s) or special file(s) in the data folder are not in the backup"

  section "Archive"
  name="mcms-$stamp-$label.tar.gz"
  if [ -e "$BK_DEST/$name" ] || [ -e "$BK_DEST/$name.sha256" ]; then
    refuse "$name already exists" "Run the backup again."
    return 1
  fi
  commit=$(git -C "$SRV_ROOT" rev-parse HEAD 2>/dev/null) || commit=unknown
  mac_id=$(ar_mac_id) || mac_id=unknown
  # The ID of the world, so that a restore on another Mac can refuse it. Only from
  # a record that says that this Mac runs it: a guess would be worse than none.
  ws_load
  if ws_allows_play; then
    world_line=$'\n'"world_id=$WS_WORLD"
  else
    warn "This backup does not record which world it holds ($(ws_describe))"
    note "It is complete all the same. Restoring it will ask you to confirm the world. $(ws_next)"
  fi
  if ! ar_write_manifest "$BK_TMP/stage" <<EOT; then
created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
label=$label
repository_version=$(head -1 VERSION 2>/dev/null | tr -d '\r')
git_commit=$commit
MINECRAFT_IMAGE=$PIN_IMAGE
MINECRAFT_VERSION=$PIN_MINECRAFT
PAPER_BUILD=$PIN_PAPER
JAVA_MAJOR=$PIN_JAVA
world=$SRV_WORLD$world_line
role=${role:-unknown}
mac_id=$mac_id
server_state=$state
server_image=$CT_IMAGE
server_minecraft=$CT_MINECRAFT
server_paper=$CT_PAPER
EOT
    fail "$AR_ERROR"
    return 1
  fi
  BK_PARTIAL="$BK_DEST/$name"
  if ! ar_pack "$BK_TMP/stage" "$BK_PARTIAL.partial"; then
    fail "$AR_ERROR"
    return 1
  fi
  rm -rf "${BK_TMP:?}/stage"
  sync
  if ! ar_verify_contents "$BK_PARTIAL.partial" "$BK_TMP/check"; then
    fail "The new archive did not pass its check: $AR_ERROR"
    note "It was removed. Older backups were not touched."
    return 1
  fi
  sum=$(ar_sha "$BK_PARTIAL.partial")
  # The checksum file gets its name first, so a final name always has one.
  if [ ${#sum} -ne 64 ] ||
    ! printf '%s  %s\n' "$sum" "$name" >"$BK_PARTIAL.sha256.partial" 2>/dev/null ||
    ! mv -n "$BK_PARTIAL.sha256.partial" "$BK_PARTIAL.sha256" 2>/dev/null ||
    ! mv -n "$BK_PARTIAL.partial" "$BK_PARTIAL" 2>/dev/null ||
    [ -e "$BK_PARTIAL.partial" ]; then
    [ -e "$BK_PARTIAL" ] || rm -f "${BK_PARTIAL:?}.sha256"
    refuse "The archive could not be given its final name" "Is the backup folder full or disconnected? Older backups were not touched."
    return 1
  fi
  BK_PARTIAL=""
  pass "Written, read back, and every file matches its checksum ($AR_FILES files)"

  section "Retention"
  if ! prune "$name" "$label" "$mac_id"; then
    printf '\nsaved: %s (%s), but see the problem above\n' "$(show_path "$BK_DEST/$name")" "$(mb "$(file_kb "$BK_DEST/$name")")"
    return 1
  fi
  printf '\nsaved: %s (%s)\n' "$(show_path "$BK_DEST/$name")" "$(mb "$(file_kb "$BK_DEST/$name")")"
}

# --- Retention --------------------------------------------------------------

# Prints the names pruning may consider, newest first: label "scheduled" or
# "manual", with a checksum file, and made by this Mac.
prune_pool() {
  local dir=$1 mac_id=$2 n
  ar_list "$dir" | while IFS= read -r n; do
    ar_parse_name "$n"
    ar_label_is_pruned "$AR_LABEL" || continue
    [ -f "$dir/$n.sha256" ] && [ ! -L "$dir/$n.sha256" ] || continue
    [ "$(ar_manifest "$dir/$n" | ar_manifest_get mac_id)" = "$mac_id" ] || continue
    printf '%s\n' "$n"
  done
}

# prune NEW LABEL MAC_ID: applies the retention rule after NEW was verified.
prune() {
  local new=$1 label=$2 mac_id=$3 plan n tiers instead rep ok pruned=0 good=" $1 " bad=" " rc=0
  if ! ar_label_is_pruned "$label"; then
    pass "Nothing pruned: a backup labelled '$label' is kept until you delete it yourself"
    return 0
  fi
  if [ "$mac_id" = unknown ]; then
    warn "Nothing pruned: this Mac could not be identified"
    return 0
  fi
  plan=$(prune_pool "$BK_DEST" "$mac_id" | ar_retention)
  if ! printf '%s\n' "$plan" | cut -f1 | grep -qxF "$new"; then
    refuse "Nothing pruned: the new backup is missing from the backup folder's list"
    return 1
  fi
  while IFS=$'\t' read -r n tiers instead; do
    [ "$tiers" = - ] && [ "$n" != "$new" ] || continue
    ok=1
    if [ "$instead" != - ]; then
      for rep in $instead; do
        case "$good" in *" $rep "*) continue ;; esac
        case "$bad" in
          *" $rep "*) ok=0 ;;
          *)
            if ar_check_sum "$BK_DEST/$rep"; then
              good="$good$rep "
            else
              bad="$bad$rep "
              ok=0
              rc=1
              fail "$rep does not match its checksum: it may be damaged"
              note "The older backups it would replace are kept. Run 'make backups', then delete or replace the damaged one."
            fi
            ;;
        esac
      done
    fi
    [ "$ok" -eq 1 ] || continue
    # Only an exact backup name gets here, and never through a link.
    if ar_parse_name "$n" && [ -f "$BK_DEST/$n" ] && [ ! -L "$BK_DEST/$n" ] &&
      rm -f "${BK_DEST:?}/${n:?}" && [ ! -e "$BK_DEST/$n" ]; then
      rm -f "${BK_DEST:?}/${n:?}.sha256"
      pruned=$((pruned + 1))
      note "Pruned $n"
    else
      fail "$n could not be deleted"
      rc=1
    fi
  done <<EOT
$plan
EOT
  [ "$rc" -eq 0 ] || return 1
  pass "Pruned $pruned; kept the newest $AR_KEEP_RECENT, $AR_KEEP_DAILY daily, $AR_KEEP_WEEKLY weekly, $AR_KEEP_MONTHLY monthly, and every named backup"
}

# --- list and verify --------------------------------------------------------

cmd_list() {
  local names plan mac_id n manifest tier sum bad=0 count=0 other
  settings_ready "$SRV_ROOT" || refuse "$SETTINGS_WHY" "$SETTINGS_FIX" || return 1
  find_destination || return 1
  printf 'Backups in %s (read-only)\n\n' "$(show_path "$BK_DEST")"
  names=$(ar_list "$BK_DEST")
  if [ -z "$names" ]; then
    printf "No backups yet. Run 'make backup'.\n"
    return 0
  fi
  mac_id=$(ar_mac_id) || mac_id=unknown
  plan=$(prune_pool "$BK_DEST" "$mac_id" | ar_retention)
  while IFS= read -r n; do
    count=$((count + 1))
    ar_parse_name "$n"
    manifest=$(ar_manifest "$BK_DEST/$n")
    ar_check_sum "$BK_DEST/$n"
    case $? in
      0) sum="checksum OK" ;;
      1) sum="CHECKSUM FAILED"; bad=$((bad + 1)) ;;
      *) sum="NO CHECKSUM FILE"; bad=$((bad + 1)) ;;
    esac
    tier=$(printf '%s\n' "$plan" | awk -F'\t' -v n="$n" '$1 == n { print $2 }')
    if ! ar_label_is_pruned "$AR_LABEL"; then
      tier="kept until you delete it"
    elif [ -z "$tier" ]; then
      other=$(printf '%s\n' "$manifest" | ar_manifest_get mac_id)
      if [ -n "$other" ] && [ "$other" != "$mac_id" ]; then
        tier="made by another Mac, never pruned here"
      else
        tier="never pruned"
      fi
    elif [ "$tier" = - ]; then
      tier="pruned at the next backup"
    fi
    printf '%s-%s-%s %s:%s  %-22s %9s  %s\n' "${AR_STAMP:0:4}" "${AR_STAMP:4:2}" "${AR_STAMP:6:2}" "${AR_STAMP:9:2}" "${AR_STAMP:11:2}" \
      "$AR_LABEL" "$(mb "$(file_kb "$BK_DEST/$n")")" "$sum"
    if [ -n "$manifest" ]; then
      printf '    Minecraft %s, Paper %s, Java %s; tier: %s\n' \
        "$(printf '%s\n' "$manifest" | ar_manifest_get MINECRAFT_VERSION)" \
        "$(printf '%s\n' "$manifest" | ar_manifest_get PAPER_BUILD)" \
        "$(printf '%s\n' "$manifest" | ar_manifest_get JAVA_MAJOR)" "$tier"
    else
      printf '    The manifest cannot be read; tier: %s\n' "$tier"
    fi
    printf '    %s\n' "$n"
  done <<EOT
$names
EOT
  printf '\n%s backup(s), %s with a problem\n' "$count" "$bad"
  [ "$bad" -eq 0 ]
}

cmd_verify() {
  local file=$1 m
  umask 077
  case "$file" in
    */*) ;;
    *)
      find_destination || return 1
      file="$BK_DEST/$file"
      ;;
  esac
  if [ ! -f "$file" ]; then
    refuse "No such backup: $(show_path "$file")" "Run 'make backups' to see them."
    return 1
  fi
  printf 'Check a backup (read-only): %s\n\n' "${file##*/}"
  bk_traps
  ar_check_sum "$file"
  case $? in
    0) pass "The archive matches its checksum file" ;;
    1) refuse "The archive does not match its checksum file" "It may be damaged. Do not restore it."; return 1 ;;
    *) refuse "There is no checksum file next to the archive" "Copy ${file##*/}.sha256 along with the archive."; return 1 ;;
  esac
  mkdir -p "$SRV_ROOT/runtime" && BK_TMP=$(mktemp -d "$SRV_ROOT/runtime/.backup-verify.XXXXXX") && mkdir "$BK_TMP/check" ||
    refuse "A temporary folder could not be created" || return 1
  ar_verify_contents "$file" "$BK_TMP/check" || { fail "$AR_ERROR"; return 1; }
  pass "Every file matches the manifest ($AR_FILES files), and no passwords or keys are inside"
  section "Manifest"
  sed '/^files:$/,$d' "$BK_TMP/check/manifest.txt" | sed 's/^/  /'
  section "Contents"
  (
    cd "$BK_TMP/check/data" || exit 1
    for m in * .[!.]*; do
      if [ -d "$m" ]; then
        printf '  %-24s %s files, %s\n' "$m/" "$(find "$m" -type f | wc -l | tr -d ' ')" "$(mb "$(du -sk "$m" | cut -f1)")"
      elif [ -f "$m" ]; then
        printf '  %s\n' "$m"
      fi
    done
  )
  printf '\nverified: %s\n' "${file##*/}"
}

bk_usage() {
  printf 'Usage: scripts/backup.sh backup [LABEL] | list | verify BACKUP\n'
}

bk_main() {
  cd "$SRV_ROOT" || exit 1
  case "$#:${1:-}" in
    1:backup | 2:backup) cmd_backup "${2:-}" ;;
    1:list) cmd_list ;;
    2:verify) cmd_verify "$2" ;;
    1:-h | 1:--help) bk_usage ;;
    *)
      bk_usage >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  bk_main "$@"
  exit $?
fi

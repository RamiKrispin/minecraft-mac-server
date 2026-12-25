#!/bin/bash
# Players: who may join the server, and who is an operator.
#
# Usage:
#   scripts/players.sh list             read-only: allowlist, operators, online
#   scripts/players.sh add NAME         put a Java account on the allowlist
#   scripts/players.sh remove NAME      take it off, remove operator rights, and
#                                       disconnect it if it is online
#   scripts/players.sh op-add NAME      make an allowlisted player an operator
#   scripts/players.sh op-remove NAME   take operator rights away
# Through make:  make players | make player-add NAME=... | make player-remove NAME=...
#                make op-add NAME=... | make op-remove NAME=...
#
# Rules this script keeps (ADR-012):
#   - A name is 3 to 16 letters, digits, or "_". Anything else is refused before
#     it reaches the server, so no text can become another console command.
#   - Changes go only through the running server's own console (rcon-cli inside
#     the container). The JSON files are read, never written.
#   - Success is judged by reading the lists back, not by the server's reply.
#   - Only this project's own container is used, and only when it runs on the
#     configured data folder.
#
# Secrets: the RCON password is never read here. An unexpected reply of the
# server is not repeated on the screen.
#
# Exit code: 0 done, 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u

PL_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# The output helpers, the resolved configuration, and the container functions.
# shellcheck source=server.sh
. "$PL_DIR/server.sh"

PL_NAME_RE='^[A-Za-z0-9_]{3,16}$'
PL_RCON_TIMEOUT=30            # seconds; an unknown name is looked up at Mojang
PL_SETTLE=5                   # tries, one second apart, for a list to show a change

PL_TAB=$(printf '\t')
PL_CID=""                     # the running server's container, or ""
PL_WHY=""                     # why there is none
PL_OUT=""                     # the last reply of the server
PL_ENTRIES=""                 # the last list read: "uuid<TAB>name" lines

# --- Names and lists --------------------------------------------------------

check_name() {
  if [ -z "$1" ]; then
    printf "error: name the player, for example: make %s NAME=<name>\n" "$2" >&2
    return 2
  fi
  if ! [[ "$1" =~ $PL_NAME_RE ]]; then
    # The refused text is not repeated: it may hold control characters.
    printf 'error: not a Java account name. A name is 3 to 16 letters, digits, or "_". Nothing was sent to the server.\n' >&2
    return 2
  fi
}

# read_entries FILE: sets PL_ENTRIES from whitelist.json or ops.json in the data
# folder. A missing file is an empty list. Returns 1 when it cannot be read.
read_entries() {
  local f="$SRV_DATA/$1"
  PL_ENTRIES=""
  [ -e "$f" ] || return 0
  PL_ENTRIES=$(/usr/bin/perl -MJSON::PP -e '
    local $/; open(my $h, "<", $ARGV[0]) or exit 1;
    my $l = eval { decode_json(<$h>) }; ref $l eq "ARRAY" or exit 1;
    for (@$l) {
      ref $_ eq "HASH" or exit 1;
      my ($u, $n) = map { my $v = $_ // ""; $v =~ s/[^A-Za-z0-9_.-]/?/g; $v } @$_{"uuid", "name"};
      print "$u\t$n\n";
    }' "$f" 2>/dev/null)
}

# load FILE: read_entries, with a FAIL line when it cannot be read. A read can
# meet the server in the middle of writing, so it is tried more than once.
load() {
  read_entries "$1" || { sleep 1; read_entries "$1"; } ||
    refuse "$1 in the data folder cannot be read" "Run 'make inspect' and 'make logs'."
}

# Account names are the same in any letter case.
has_name() { printf '%s\n' "$2" | cut -f2 | grep -qixF -- "$1"; }
has_uuid() { printf '%s\n' "$2" | cut -f1 | grep -qixF -- "$1"; }
name_of() { printf '%s\n' "$2" | cut -f2 | grep -ixF -- "$1" | head -1; }
# The lines of list $1 that are not in list $2.
only_in_first() {
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    has_uuid "${line%%"$PL_TAB"*}" "$2" || printf '%s\n' "$line"
  done <<EOT
$1
EOT
}
count() { printf '%s\n' "$1" | sed '/^$/d' | wc -l | tr -d ' '; }

# --- The server -------------------------------------------------------------

# rcon COMMAND...: runs a server command. Sets PL_OUT to its reply.
rcon() {
  PL_OUT=$(perl -e 'alarm shift; exec @ARGV or exit 127' "$PL_RCON_TIMEOUT" \
    docker exec "$PL_CID" rcon-cli "$@" </dev/null 2>&1)
}

rcon_failed() {
  refuse "The server did not answer" "It may be busy or stopping. Run 'make inspect' and 'make logs', then try again."
}

# Sets PL_ONLINE to the names of the players online, one per line.
read_online() {
  PL_ONLINE=""
  rcon list || return 1
  case "$PL_OUT" in *"players online:"*) ;; *) return 1 ;; esac
  PL_ONLINE=$(printf '%s\n' "${PL_OUT##*players online:}" | tr ',' '\n' | tr -cd 'A-Za-z0-9_.\n' | sed '/^$/d')
}
is_online() { printf '%s\n' "$PL_ONLINE" | grep -qixF -- "$1"; }

# Reads the configuration and finds the server. Sets PL_CID when it is ready,
# or PL_WHY when it is not running. Returns 1 on a problem.
find_server() {
  local out mount
  PL_CID="" PL_WHY=""
  # Quiet unless it refuses.
  out=$(check_overrides) || { printf '%s\n' "$out"; return 1; }
  resolve_config || return 1
  if ! docker_running; then
    PL_WHY="Docker is not running, so the server is stopped"
    return 0
  fi
  find_container || refuse "The server container could not be looked up" || return 1
  if [ -z "$SRV_CID" ]; then
    PL_WHY="The server is stopped"
    return 0
  fi
  container_status "$SRV_CID" || refuse "The server container could not be inspected" || return 1
  if [ "$ST_STATUS" != running ]; then
    PL_WHY="The server is stopped"
    case "$ST_STATUS" in created | exited) ;; *) PL_WHY="The server is not running (container: $ST_STATUS)" ;; esac
    return 0
  fi
  mount=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$SRV_CID" 2>/dev/null)
  if [ "$mount" != "$SRV_DATA" ] && ! [ "$mount" -ef "$SRV_DATA" ]; then
    refuse "The running server uses a different data folder than MC_DATA_DIR" "Run 'make stop' and 'make up', or correct .env."
    return 1
  fi
  if [ "$ST_HEALTH" = starting ]; then
    PL_WHY="The server is still starting"
    return 0
  fi
  PL_CID=$SRV_CID
}

# find_server for a command that changes a list: the server must be ready.
need_server() {
  find_server || return 1
  [ -z "$PL_CID" ] || return 0
  case "$PL_WHY" in
    *starting) refuse "$PL_WHY" "Wait until 'make inspect' shows it healthy, then try again. Nothing was changed." ;;
    *) refuse "$PL_WHY" "The lists are changed through the running server. Run 'make up', then try again. Nothing was changed." ;;
  esac
}

# --- list -------------------------------------------------------------------

cmd_players() {
  local allowed ops line name mark listed bad=0
  printf 'Players (read-only)\n'
  find_server || return 1
  load whitelist.json || return 1
  allowed=$PL_ENTRIES
  load ops.json || return 1
  ops=$PL_ENTRIES

  section "Allowlist ($(count "$allowed"))"
  [ -n "$allowed" ] || printf "  Nobody. 'make player-add NAME=<name>' adds a player.\n"
  while IFS=$'\t' read -r line name; do
    [ -n "$name" ] || continue
    mark=""
    ! has_uuid "$line" "$ops" || mark="  (operator)"
    printf '  %s%s\n' "$name" "$mark"
  done <<EOT
$(printf '%s\n' "$allowed" | sort -f -k2)
EOT

  section "Operators ($(count "$ops"))"
  [ -n "$ops" ] || printf '  Nobody.\n'
  while IFS=$'\t' read -r line name; do
    [ -n "$name" ] || continue
    printf '  %s\n' "$name"
    if ! has_uuid "$line" "$allowed"; then
      warn "$name is an operator but not on the allowlist, and may still be able to join"
      note "Run 'make op-remove NAME=$name' to take the rights away."
    fi
  done <<EOT
$(printf '%s\n' "$ops" | sort -f -k2)
EOT

  if [ -z "$PL_CID" ]; then
    section "Online"
    printf '  %s. The lists above are the saved ones.\n' "$PL_WHY"
    return 0
  fi
  if read_online; then
    section "Online ($(count "$PL_ONLINE"))"
    if [ -n "$PL_ONLINE" ]; then printf '%s\n' "$PL_ONLINE" | sed 's/^/  /'; else printf '  Nobody.\n'; fi
  else
    section "Online"
    rcon_failed
    bad=1
  fi
  # The file is what a restart and a backup use; the server may hold another list.
  if [ "$bad" -eq 0 ]; then
    if read_server_allowlist; then
      listed=$(printf '%s\n' "$allowed" | cut -f2 | sed '/^$/d' | sort -f)
      if [ "$listed" != "$(printf '%s\n' "$PL_LISTED" | sort -f)" ]; then
        printf '\n'
        warn "The running server's allowlist differs from the saved whitelist.json shown above"
        note "Was the file edited by hand? 'make stop' and 'make up' load the saved one."
      fi
    else
      rcon_failed
      bad=1
    fi
  fi
  [ "$bad" -eq 0 ]
}

# Sets PL_LISTED to the allowlist in the running server's memory, one per line.
read_server_allowlist() {
  PL_LISTED=""
  rcon whitelist list || return 1
  case "$PL_OUT" in
    *"no whitelisted players"*) ;;
    *"whitelisted player(s):"*)
      PL_LISTED=$(printf '%s\n' "${PL_OUT##*whitelisted player(s):}" | tr ',' '\n' | tr -cd 'A-Za-z0-9_.\n' | sed '/^$/d')
      ;;
    *) return 1 ;;
  esac
}

# --- add and remove ---------------------------------------------------------

# allowlist_shows yes|no NAME: do the server and the saved file both show, or
# both not show, NAME? Waits a moment for the file. Sets PL_ENTRIES.
allowlist_shows() {
  local want=$1 name=$2 try=0 a b
  while [ "$try" -lt "$PL_SETTLE" ]; do
    [ "$try" -eq 0 ] || sleep 1
    try=$((try + 1))
    read_server_allowlist && read_entries whitelist.json || continue
    a=no b=no
    ! printf '%s\n' "$PL_LISTED" | grep -qixF -- "$name" || a=yes
    ! has_name "$name" "$PL_ENTRIES" || b=yes
    [ "$a" = "$want" ] && [ "$b" = "$want" ] && return 0
  done
  return 1
}

cmd_add() {
  local name=$1 reply
  printf 'Add %s to the allowlist\n\n' "$name"
  need_server || return 1
  rcon whitelist add "$name" || rcon_failed || return 1
  reply=$PL_OUT
  case "$reply" in
    *"player does not exist"*)
      refuse "The server found no Minecraft: Java Edition account named $name" \
        "Check the spelling. The Mac must be online: the server asks Mojang for the account." \
        "Nothing was changed."
      return 1
      ;;
  esac
  if allowlist_shows yes "$name"; then
    case "$reply" in
      *"already whitelisted"*) pass "$(name_of "$name" "$PL_ENTRIES") was already on the allowlist" ;;
      *) pass "$(name_of "$name" "$PL_ENTRIES") is on the allowlist (read back from the server and whitelist.json)" ;;
    esac
    return 0
  fi
  case "$reply" in
    *"already whitelisted"*)
      # The server compares account IDs; a renamed account keeps its old name.
      pass "The account is already on the allowlist, under a name it had before"
      note "To list it as $name: 'make player-remove NAME=$name', then 'make player-add NAME=$name'."
      return 0
      ;;
  esac
  refuse "$name does not show on the allowlist after the change" "Run 'make players' and 'make logs'."
}

# Takes operator rights from NAME. Prints a line only when something changed or
# failed. Sets PL_CHANGED to 1 when rights were removed.
drop_op() {
  local name=$1 before gone try=0
  PL_CHANGED=0
  load ops.json || return 1
  before=$PL_ENTRIES
  [ -n "$before" ] || return 0
  # Asked for even when the name is not listed: a renamed account is listed
  # under its old name, and the server finds it by its account ID.
  rcon deop "$name" || rcon_failed || return 1
  while :; do
    load ops.json || return 1
    gone=$(only_in_first "$before" "$PL_ENTRIES")
    if [ -n "$gone" ] && ! has_name "$name" "$PL_ENTRIES"; then
      PL_CHANGED=1
      pass "$(printf '%s\n' "$gone" | cut -f2 | head -1) is no longer an operator"
      return 0
    fi
    # Nothing to wait for unless the name is listed or the server said it did it.
    if ! has_name "$name" "$before"; then
      case "$PL_OUT" in *"no longer a server operator"*) ;; *) return 0 ;; esac
    fi
    try=$((try + 1))
    [ "$try" -lt "$PL_SETTLE" ] || break
    sleep 1
  done
  refuse "$name is still an operator" "$(renamed_note)" "Run 'make players' and 'make logs'."
}

renamed_note() {
  printf 'If the account was renamed, use its new name: the server looks accounts up at Mojang, so the Mac must be online.'
}

cmd_remove() {
  local name=$1 before gone was_op=0 bad=0 try alias=""
  printf 'Remove %s from the allowlist\n\n' "$name"
  need_server || return 1
  load whitelist.json || return 1
  before=$PL_ENTRIES
  # Rights first: an operator may be let in without being on the allowlist.
  # A failure here does not stop the removal, but the command still fails.
  drop_op "$name" || bad=1
  was_op=$PL_CHANGED

  rcon whitelist remove "$name" || rcon_failed || return 1
  if ! allowlist_shows no "$name"; then
    refuse "$name is still on the allowlist and can join" "$(renamed_note)" "Run 'make players' and 'make logs'."
    return 1
  fi
  gone=$(only_in_first "$before" "$PL_ENTRIES")
  if [ -n "$gone" ]; then
    alias=$(printf '%s\n' "$gone" | cut -f2 | head -1)
    pass "$alias is off the allowlist (read back from the server and whitelist.json)"
  fi

  # The server should disconnect a removed player itself. Make sure.
  try=0
  while :; do
    read_online || rcon_failed || return 1
    is_online "$name" || { [ -n "$alias" ] && is_online "$alias"; } || break
    if [ "$try" -ge "$PL_SETTLE" ]; then
      refuse "$name is still online" "Run 'make stop' to disconnect everyone, then 'make up'."
      return 1
    fi
    [ "$try" -gt 0 ] || info "Still online; disconnecting"
    is_online "$name" && rcon kick "$name"
    [ -z "$alias" ] || ! is_online "$alias" || rcon kick "$alias"
    try=$((try + 1))
    sleep 1
  done
  [ "$bad" -eq 0 ] || return 1
  if [ -z "$gone" ] && [ "$was_op" -eq 0 ]; then
    refuse "$name was not on the allowlist, so nothing was removed" \
      "Check the spelling with 'make players'."
    return 1
  fi
  [ -n "$gone" ] || note "$name was not on the allowlist."
  pass "$name is not online"
}

# --- Operators --------------------------------------------------------------

cmd_op_add() {
  local name=$1 allowed before new id try=0
  printf 'Make %s an operator\n\n' "$name"
  need_server || return 1
  load whitelist.json || return 1
  allowed=$PL_ENTRIES
  if ! has_name "$name" "$allowed"; then
    refuse "$name is not on the allowlist, so it cannot be made an operator" \
      "Check 'make players'. To add the player first: 'make player-add NAME=$name'."
    return 1
  fi
  printf '  An operator can run every server command: change the world and the game mode,\n'
  printf '  teleport, kick and ban, change the allowlist, make other operators, and stop\n'
  printf '  the server. Playing needs none of this. Undo: make op-remove NAME=%s\n\n' "$name"
  load ops.json || return 1
  before=$PL_ENTRIES
  id=$(printf '%s\n' "$allowed" | awk -F'\t' -v n="$name" 'tolower($2) == tolower(n) { print $1; exit }')
  if has_uuid "$id" "$before"; then
    pass "$(name_of "$name" "$allowed") was already an operator"
    return 0
  fi
  rcon op "$name" || rcon_failed || return 1
  while :; do
    load ops.json || return 1
    if has_uuid "$id" "$PL_ENTRIES"; then
      pass "$(name_of "$name" "$allowed") is an operator (read back from ops.json)"
      return 0
    fi
    # The name now belongs to another account than the one on the allowlist.
    new=$(only_in_first "$PL_ENTRIES" "$before")
    if [ -n "$new" ]; then
      fail "The name $name now belongs to another account than the one on the allowlist"
      if drop_op "$name"; then
        note "The rights were taken back. Remove the old account with its new name, then add $name again."
      fi
      return 1
    fi
    try=$((try + 1))
    [ "$try" -lt "$PL_SETTLE" ] || break
    sleep 1
  done
  refuse "$name did not become an operator" "$(renamed_note)" "Run 'make players' and 'make logs'."
}

cmd_op_remove() {
  local name=$1
  printf 'Take operator rights from %s\n\n' "$name"
  need_server || return 1
  drop_op "$name" || return 1
  if [ "$PL_CHANGED" -eq 0 ]; then
    refuse "$name is not an operator, so nothing was removed" "Check the spelling with 'make players'."
    return 1
  fi
  note "The allowlist was not changed. 'make player-remove NAME=$name' also stops the player from joining."
}

# --- Main -------------------------------------------------------------------

pl_usage() {
  printf 'Usage: scripts/players.sh list | add NAME | remove NAME | op-add NAME | op-remove NAME\n'
}

pl_main() {
  cd "$SRV_ROOT" || exit 1
  case "$#:${1:-}" in
    1:list) cmd_players ;;
    2:add) check_name "$2" player-add && cmd_add "$2" ;;
    2:remove) check_name "$2" player-remove && cmd_remove "$2" ;;
    2:op-add) check_name "$2" op-add && cmd_op_add "$2" ;;
    2:op-remove) check_name "$2" op-remove && cmd_op_remove "$2" ;;
    1:-h | 1:--help) pl_usage ;;
    *)
      pl_usage >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  pl_main "$@"
  exit $?
fi

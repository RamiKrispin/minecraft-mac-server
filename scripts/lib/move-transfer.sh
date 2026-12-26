# shellcheck shell=bash
# What the old Mac shows so that the three files of a move can travel: the
# command for the new Mac, this Mac's SSH fingerprint, and Remote Login. Shared
# by scripts/move-out.sh and make move-status. Source it after server.sh.
#
# The user name and the name of this Mac go to the screen only. Nothing here
# writes a file, opens a connection to another Mac, or turns Remote Login on or
# off: that is the operator's switch.
# Must run on the stock macOS /bin/bash 3.2.

MT_HOST_KEY=/etc/ssh/ssh_host_ed25519_key.pub     # macOS makes it when Remote Login is first turned on
MT_SHARING="System Settings, General, Sharing, Remote Login"

# Does anything on this Mac answer on the SSH port? The setting itself can only
# be read with sudo.
mt_remote_login_on() { nc -z -G 1 127.0.0.1 22 >/dev/null 2>&1; }

# The FROM= value for make move-in, or "" when a name cannot be read. The folder
# is added only when it is not the default one.
mt_from() {
  local user host folder=""
  user=$(id -un 2>/dev/null)
  host=$(scutil --get LocalHostName 2>/dev/null)
  [ -n "$user" ] && [ -n "$host" ] || return 0
  if [ "$WS_MOVE_DIR" != "${HOME:-}/$SETTINGS_DEFAULT_REL/move" ]; then
    case "$WS_MOVE_DIR" in
      "${HOME:-/nonexistent}"/*) folder=":${WS_MOVE_DIR#"$HOME"/}" ;;
      *) folder=":$WS_MOVE_DIR" ;;
    esac
  fi
  printf '%s@%s.local%s' "$user" "$host" "$folder"
}

# The fingerprint of this Mac's SSH host key, or "" when there is no key yet.
mt_fingerprint() {
  [ -r "$MT_HOST_KEY" ] || return 0
  ssh-keygen -lf "$MT_HOST_KEY" 2>/dev/null | awk '$2 ~ /^SHA256:/ { print $2; exit }'
}

# mt_show ARCHIVE: how to bring the files of ARCHIVE to the new Mac.
mt_show() {
  local name=${1##*/} from print
  from=$(mt_from)
  print=$(mt_fingerprint)
  printf '\nThe three files are in %s:\n' "$(show_path "${1%/*}")"
  printf '  %s\n  %s.sha256\n  %s.handoff\n' "$name" "$name" "$name"
  printf '\nOver the home network. On the NEW Mac run:\n\n  make move-in FROM="%s"\n\n' "${from:-<user>@<this Mac>.local}"
  if mt_remote_login_on; then
    printf 'Remote Login is on, on this Mac. Turn it off when the files have arrived, unless you use it otherwise.\n'
  else
    printf 'First turn on Remote Login on this Mac (%s), for your own user only.\n' "$MT_SHARING"
    printf 'Turn it off again when the files have arrived.\n'
  fi
  if [ -n "$print" ]; then
    printf 'The new Mac shows a fingerprint. Go on only if it is this one:\n  %s\n' "$print"
  else
    printf "This Mac has no SSH fingerprint yet. Once Remote Login is on, 'make move-status' here shows it.\n"
  fi
  printf '\nWith AirDrop or a drive: bring all three files over, then run on the NEW Mac:\n\n  make move-in BACKUP=<folder>/%s\n\n' "$name"
}

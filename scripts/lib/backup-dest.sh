# shellcheck shell=bash
# Checks on the backup folder (MC_BACKUP_DIR), shared by scripts/backup.sh and
# scripts/preflight.sh. Source it; it runs nothing by itself.
#
# bdest_check VALUE DATA ROOT ROLE
#   VALUE  MC_BACKUP_DIR as written in .env
#   DATA   the data folder, as an absolute path ("" skips the checks against it)
#   ROOT   the repository root, as an absolute path without symbolic links
#   ROLE   the Mac role from the site profile: development, host, or other text
# Prints one line per result, for the caller to show in its own style:
#   LEVEL<TAB>MESSAGE<TAB>NOTE      LEVEL is PASS, WARN, or FAIL; NOTE may be empty
# Messages never contain the path, only the setting's name. Returns 1 on any FAIL.
# It writes one small probe file in the folder and removes it, because a folder
# that looks writable may not be (a NAS share, or a drive in read-only mode). It
# never creates the folder.
#
# bdest_path VALUE ROOT   prints the folder as an absolute path
# bdest_free_kb DIR       prints the free space in KiB
#
# Must run on the stock macOS /bin/bash 3.2.

BDEST_VOLUMES_ROOT=/Volumes     # external drives and NAS shares mount here (tests replace it)

bdest_path() {
  case "$1" in
    ./*) printf '%s/%s' "$2" "${1#./}" ;;
    *) printf '%s' "$1" ;;
  esac
}

bdest_free_kb() {
  df -k "$1" 2>/dev/null | awk 'NR == 2 { for (i = 2; i <= NF; i++) if ($i ~ /%$/) { print $(i - 1); exit } }'
}

bdest_line() { printf '%s\t%s\t%s\n' "$1" "$2" "${3:-}"; }

# Is PATH under /Volumes/<drive>, where <drive> is missing or only a plain
# folder on the startup disk? macOS can leave such a folder behind.
bdest_unmounted() {
  local rest vol
  case "$1" in
    "$BDEST_VOLUMES_ROOT"/?*) ;;
    *) return 1 ;;
  esac
  rest=${1#"$BDEST_VOLUMES_ROOT"/}
  vol="$BDEST_VOLUMES_ROOT/${rest%%/*}"
  [ -d "$vol" ] || return 0
  # "Macintosh HD" is a link to /, which is mounted.
  [ -L "$vol" ] && return 1
  [ "$(stat -L -f %d "$vol" 2>/dev/null)" = "$(stat -L -f %d "$BDEST_VOLUMES_ROOT" 2>/dev/null)" ]
}

# Is the folder INNER the same as OUTER, or inside it? Both must exist. -ef also
# copes with symbolic links and letter case.
bdest_within() {
  local walk
  walk=$(CDPATH='' cd "$1" 2>/dev/null && pwd -P) || return 1
  while :; do
    [ "$walk" -ef "$2" ] && return 0
    [ "$walk" = / ] && return 1
    walk=${walk%/*}
    [ -n "$walk" ] || walk=/
  done
}

bdest_check() {
  local value=$1 data=$2 root=$3 role=$4 dir probe bad=0 data_at
  case "$value" in
    '')
      bdest_line FAIL "MC_BACKUP_DIR is not set" "Set it in .env to a folder on an external drive or NAS. See .env.example."
      return 1
      ;;
    ./?* | /?*) ;;
    *)
      bdest_line FAIL "MC_BACKUP_DIR must start with './' (relative to the repository) or '/' (absolute)" "See .env.example."
      return 1
      ;;
  esac
  case "/$value/" in
    */../*)
      bdest_line FAIL "MC_BACKUP_DIR must not contain '..'" "Write the full path of the folder."
      return 1
      ;;
  esac
  dir=$(bdest_path "$value" "$root")

  if bdest_unmounted "$dir"; then
    bdest_line FAIL "The drive or share for MC_BACKUP_DIR is not connected" "Connect it, check that it shows in Finder, then try again."
    return 1
  fi
  if [ ! -e "$dir" ]; then
    case "$value" in
      ./runtime/*) bdest_line FAIL "The MC_BACKUP_DIR folder does not exist" "Create it: mkdir -p $value" ;;
      *) bdest_line FAIL "The MC_BACKUP_DIR folder does not exist" "Check the path in .env. If it is right, create the folder yourself." ;;
    esac
    return 1
  fi
  if [ ! -d "$dir" ]; then
    bdest_line FAIL "MC_BACKUP_DIR is a file, not a folder" "Check the path in .env."
    return 1
  fi

  # Where it is. Checked before anything is written there.
  if [ -n "$data" ] && [ -d "$data" ]; then
    if bdest_within "$dir" "$data"; then
      bdest_line FAIL "MC_BACKUP_DIR is inside the data folder" "A backup there would be lost with the world, and would be copied into the next backup."
      return 1
    fi
    if bdest_within "$data" "$dir"; then
      bdest_line FAIL "MC_BACKUP_DIR contains the data folder" "Use a folder of its own for backups."
      return 1
    fi
  fi
  if bdest_within "$dir" "$root"; then
    if [ "$dir" -ef "$root/runtime" ] || ! bdest_within "$dir" "$root/runtime"; then
      bdest_line FAIL "MC_BACKUP_DIR is inside the repository but not in a folder under ./runtime/" "Git ignores ./runtime/. Use ./runtime/backups, or a folder outside the repository."
      return 1
    fi
  fi

  if probe=$(mktemp "$dir/.mcms-write-test.XXXXXX" 2>/dev/null) && printf 'test\n' >"$probe" 2>/dev/null; then
    rm -f "$probe"
    bdest_line PASS "MC_BACKUP_DIR exists and can be written to"
  else
    [ -z "$probe" ] || rm -f "$probe"
    bdest_line FAIL "MC_BACKUP_DIR cannot be written to" "It may be read-only or full, or your account may lack permission."
    return 1
  fi

  # A data folder that does not exist yet counts as being on its nearest parent.
  data_at=$data
  while [ -n "$data_at" ] && [ ! -d "$data_at" ]; do data_at=${data_at%/*}; done
  if [ -n "$data_at" ]; then
    if [ "$(stat -L -f %d "$dir" 2>/dev/null)" != "$(stat -L -f %d "$data_at" 2>/dev/null)" ]; then
      bdest_line PASS "Backups go to a different disk volume than the world"
    elif [ "$role" = development ]; then
      bdest_line WARN "Backups are on the same disk as the world" "Fine for test worlds on a development Mac. If this disk fails, both are lost."
    else
      bdest_line FAIL "Backups are on the same disk as the world" "If this disk fails, both are lost. Use an external drive or NAS. Only a Mac whose role in config/site-profile.md is development may do this."
      bad=1
    fi
  fi
  [ "$bad" -eq 0 ]
}

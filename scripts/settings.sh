#!/bin/bash
# The settings folder of this Mac: outside the repository, by default
# ~/.config/minecraft-mac-server (scripts/lib/settings.sh, ADR-013).
#
# Usage:
#   scripts/settings.sh init                show the folder; create a missing
#                                           .env there from .env.example
#   scripts/settings.sh migrate [--dry-run] [--from FOLDER]
#                                           copy the .env and site profile an
#                                           older release kept in a checkout
# Through make:  make settings
#                make settings-migrate [DRY_RUN=1] [FROM=<checkout folder>]
# MC_CONFIG_DIR=<folder> uses another settings folder, here and everywhere.
#
# Rules this script keeps:
#   - It never overwrites a file and never deletes one. After a migration the
#     old files stay where they were, unused, until you delete them.
#   - Migration runs only when you ask for it. A "./" folder in MC_DATA_DIR or
#     MC_BACKUP_DIR is written as a full path, because the new file is no longer
#     tied to one checkout. Nothing else in the files changes.
#   - It prints names of settings, never their values.
#
# Exit code: 0 done (or nothing to do), 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

ST_ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 1
# shellcheck source=lib/settings.sh
. "$ST_ROOT/scripts/lib/settings.sh" || exit 1
ST_TMP=""

pass() { printf '  PASS  %s\n' "$1"; }
info() { printf '  ....  %s\n' "$1"; }
note() { printf '        %s\n' "$1"; }
refuse() {
  printf '  FAIL  %s\n' "$1"
  shift
  while [ $# -gt 0 ]; do note "$1"; shift; done
  return 1
}

# Creates the settings folder, readable by its owner only. An existing folder
# keeps its permissions.
make_folder() {
  [ -d "$SETTINGS_DIR" ] || (umask 077 && mkdir -p "$SETTINGS_DIR") 2>/dev/null ||
    refuse "The settings folder could not be created: $(settings_show)"
}

# place SOURCE TARGET: a copy only its owner can read, that never replaces a file.
place() {
  local new
  new=$(umask 077 && mktemp "$2.new.XXXXXX" 2>/dev/null) || refuse "Could not write in $(settings_show)" || return 1
  if cat "$1" >"$new" && chmod 600 "$new" && ln "$new" "$2" 2>/dev/null && cmp -s "$1" "$2"; then
    rm -f "$new"
    return 0
  fi
  rm -f "$new"
  refuse "Could not write $(settings_show "$2")"
}

cmd_init() {
  printf 'Settings folder (make settings)\n'
  [ -z "$SETTINGS_ERROR" ] || refuse "$SETTINGS_ERROR" || return 1
  info "Folder: $(settings_show)"
  if [ -f "$SETTINGS_ENV" ]; then
    pass ".env is there; it was not changed"
  elif [ -f "$ST_ROOT/.env" ]; then
    settings_ready "$ST_ROOT"
    refuse "$SETTINGS_WHY" "$SETTINGS_FIX"
    return 1
  else
    make_folder && place "$ST_ROOT/.env.example" "$SETTINGS_ENV" || return 1
    pass "Created .env from .env.example, readable by you only"
    note "Edit it now: MC_BACKUP_DIR is empty, and only you can accept the Minecraft EULA there."
  fi
  if [ -f "$SETTINGS_PROFILE" ]; then
    pass "site-profile.md is there"
  else
    info "site-profile.md is not there yet: 'make profile' creates it"
  fi
}

# Writes the .env of the checkout FROM with full paths for its "./" folders.
convert_env() { # convert_env FROM
  MIGRATE_FROM=$1 awk '
    /^(MC_DATA_DIR|MC_BACKUP_DIR)=\.\/./ {
      i = index($0, "=")
      print substr($0, 1, i) ENVIRON["MIGRATE_FROM"] "/" substr($0, i + 3)
      next
    }
    { print }' "$1/.env"
}

cmd_migrate() { # cmd_migrate DRY FROM
  local dry=$1 from=$2 key n i src dst todo=0 bad=0
  printf 'Copy settings out of a checkout (make settings-migrate%s)\n' "$([ "$dry" -eq 0 ] || printf ' DRY_RUN=1')"
  [ -z "$SETTINGS_ERROR" ] || refuse "$SETTINGS_ERROR" || return 1
  from=$(CDPATH='' cd "$from" 2>/dev/null && pwd -P) || refuse "The folder to copy from does not exist" || return 1
  info "From: $(settings_show "$from")"
  info "To:   $(settings_show)"
  if [ ! -f "$from/.env" ] && [ ! -f "$from/config/site-profile.md" ]; then
    refuse "There is no .env and no config/site-profile.md to copy there" \
      "In a Git worktree, name the main checkout: make settings-migrate FROM=<folder>"
    return 1
  fi

  ST_TMP=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/mcms-settings.XXXXXX") || refuse "No temporary folder could be created" || return 1
  trap 'rm -rf "${ST_TMP:?}"' EXIT
  if [ -f "$from/.env" ]; then
    # The settings format has no quoting, so a path with such characters stays.
    case "$from" in
      *[!A-Za-z0-9/._\ -]*)
        cat "$from/.env" >"$ST_TMP/env" || return 1
        ! grep -Eq '^(MC_DATA_DIR|MC_BACKUP_DIR)=\./' "$ST_TMP/env" ||
          note "The folder name has special characters, so './' folders stay relative to the checkout you run make in."
        ;;
      *)
        convert_env "$from" >"$ST_TMP/env" || refuse "The old .env could not be read" || return 1
        for key in $(sed -n 's/^\(MC_DATA_DIR\)=\.\/..*/\1/p; s/^\(MC_BACKUP_DIR\)=\.\/..*/\1/p' "$from/.env" | sort -u); do
          info "$key: './' becomes the full path of the same folder. No data moves."
        done
        ;;
    esac
  fi
  [ ! -f "$from/config/site-profile.md" ] || cat "$from/config/site-profile.md" >"$ST_TMP/profile" || return 1

  # Look at everything before the first write.
  for i in env profile; do
    src="$ST_TMP/$i"
    if [ "$i" = env ]; then dst=$SETTINGS_ENV; else dst=$SETTINGS_PROFILE; fi
    n=${dst##*/}
    if [ ! -f "$src" ]; then
      info "$n: none in the old place"
    elif [ ! -e "$dst" ] && [ ! -L "$dst" ]; then
      todo=1
      info "$n: will be copied"
    elif cmp -s "$src" "$dst"; then
      rm -f "$src"
      pass "$n: already there, with the same content"
    else
      bad=1
      refuse "$n: a different file is already in the settings folder" "Nothing is overwritten. Compare the two yourself and keep one."
    fi
  done
  if [ "$bad" -eq 1 ]; then
    printf '\nNothing was copied.\n'
    return 1
  fi
  if [ "$dry" -eq 1 ]; then
    printf '\nDry run: nothing was copied.\n'
    return 0
  fi
  if [ "$todo" -eq 1 ]; then
    make_folder || return 1
    if [ -f "$ST_TMP/env" ]; then place "$ST_TMP/env" "$SETTINGS_ENV" && pass "Copied .env" || return 1; fi
    if [ -f "$ST_TMP/profile" ]; then place "$ST_TMP/profile" "$SETTINGS_PROFILE" && pass "Copied site-profile.md" || return 1; fi
  fi
  printf '\nThe old files were not changed. A checkout of 0.0.3 or older still reads them.\n'
  printf 'Next: run make preflight. Delete the old files yourself once every checkout is on 0.1.0 or later.\n'
}

usage() { printf 'Usage: scripts/settings.sh init | migrate [--dry-run] [--from FOLDER]\n'; }

main() {
  local cmd=${1:-} dry=0 from=$ST_ROOT
  [ $# -eq 0 ] || shift
  while [ $# -gt 0 ]; do
    case "$cmd:$1" in
      migrate:--dry-run) dry=1 ;;
      migrate:--from) [ -n "${2:-}" ] || { usage >&2; return 2; }; from=$2; shift ;;
      *) usage >&2; return 2 ;;
    esac
    shift
  done
  case "$cmd" in
    init) cmd_init ;;
    migrate) cmd_migrate "$dry" "$from" ;;
    -h | --help) usage ;;
    *) usage >&2; return 2 ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
  exit $?
fi

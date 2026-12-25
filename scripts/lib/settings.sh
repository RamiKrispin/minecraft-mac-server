# shellcheck shell=sh
# Where this Mac's own settings live: outside the repository, so a clone or a
# fork never holds them. Sourced by the scripts, their tests, and the Makefile
# (which uses /bin/sh, so keep this file POSIX). It prints nothing by itself.
#
#   Default folder:  ~/.config/minecraft-mac-server
#   Another folder:  MC_CONFIG_DIR=<absolute path, or ~/...> in the shell
#
# The folder holds:
#   .env              machine settings (from .env.example)
#   site-profile.md   the profile of this Mac (from config/site-profile.example.md)
#   profile-backups/  earlier profiles, written by "make profile"
#
# A copy of these files inside the repository is never read. "make
# settings-migrate" copies such files here; nothing does it by itself.
#
# Sets SETTINGS_DIR, SETTINGS_ENV, SETTINGS_PROFILE, and SETTINGS_ERROR ("" when
# the folder path is usable; otherwise the paths point at nothing).

SETTINGS_DEFAULT_REL=.config/minecraft-mac-server

settings_locate() {
  SETTINGS_ERROR=""
  SETTINGS_DIR=${MC_CONFIG_DIR:-}
  if [ -z "$SETTINGS_DIR" ]; then
    case "${HOME:-}" in
      /*) SETTINGS_DIR="$HOME/$SETTINGS_DEFAULT_REL" ;;
      *) SETTINGS_ERROR="HOME is not set, so the settings folder is unknown" ;;
    esac
  fi
  # A "~/" that the shell did not expand, as in: make up MC_CONFIG_DIR=~/x
  case "$SETTINGS_DIR" in
    "~/"*) SETTINGS_DIR="${HOME:-}/${SETTINGS_DIR#??}" ;;
  esac
  while :; do
    case "$SETTINGS_DIR" in
      ?*/) SETTINGS_DIR=${SETTINGS_DIR%/} ;;
      *) break ;;
    esac
  done
  if [ -z "$SETTINGS_ERROR" ]; then
    case "$SETTINGS_DIR" in
      /) SETTINGS_ERROR="MC_CONFIG_DIR must not be the root of the disk" ;;
      /*) ;;
      *) SETTINGS_ERROR="MC_CONFIG_DIR must be an absolute path, or start with ~/" ;;
    esac
  fi
  # /dev/null is not a folder, so nothing can exist or be made below it.
  [ -z "$SETTINGS_ERROR" ] || SETTINGS_DIR=/dev/null/no-settings-folder
  SETTINGS_ENV="$SETTINGS_DIR/.env"
  SETTINGS_PROFILE="$SETTINGS_DIR/site-profile.md"
}
settings_locate

# settings_show [PATH]: the settings folder, or PATH, for the screen.
settings_show() {
  set -- "${1:-$SETTINGS_DIR}"
  case "$1" in
    "${HOME:-/nonexistent}"/*) printf '~/%s' "${1#"$HOME"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# settings_ready ROOT: is there a .env in the settings folder? If not, sets
# SETTINGS_WHY and SETTINGS_FIX. ROOT is this checkout.
settings_ready() {
  SETTINGS_WHY=""
  SETTINGS_FIX=""
  if [ -n "$SETTINGS_ERROR" ]; then
    SETTINGS_WHY=$SETTINGS_ERROR
    SETTINGS_FIX="Correct or unset MC_CONFIG_DIR."
    return 1
  fi
  [ ! -f "$SETTINGS_ENV" ] || return 0
  # shellcheck disable=SC2034 # read by the callers
  SETTINGS_WHY=".env not found in the settings folder, $(settings_show)"
  if [ -f "$1/.env" ]; then
    # shellcheck disable=SC2034
    SETTINGS_FIX="This checkout still holds an old .env. Run 'make settings-migrate DRY_RUN=1' to see what would be copied, then 'make settings-migrate'."
  else
    # shellcheck disable=SC2034
    SETTINGS_FIX="Run 'make settings' to create it from .env.example, then fill in the required values."
  fi
  return 1
}

# docker compose with the settings file. A .env in the repository is not read.
settings_compose() { docker compose --env-file "$SETTINGS_ENV" "$@"; }

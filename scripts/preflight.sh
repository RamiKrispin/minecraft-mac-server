#!/bin/bash
# Host readiness preflight for Apple Silicon Macs.
#
# Usage:
#   scripts/preflight.sh                  check this Mac, .env, and the profile
#   scripts/preflight.sh --write-profile  write the detected rows of the profile
#
# This script changes nothing on the Mac in either mode. No sudo, no settings
# writes, no apps started or opened, no images pulled, no containers run.
# (scripts/host-power.sh is the only script that changes a Mac setting. It
# sources this file for its detection functions and never runs main.)
# The default run is READ-ONLY: its only writes are short-lived temporary
# files, removed before it exits. One of them is a small probe file in the backup
# folder, the only way to know that a drive or NAS share really accepts writes.
# Only --write-profile writes files that stay: site-profile.md, and a copy of
# the previous one under profile-backups/, both in the settings folder
# (scripts/lib/settings.sh), outside the repository.
#
# .env and .env.example are parsed as text and are never sourced.
#
# Never print or collect serial numbers, hardware UUIDs, usernames, home
# paths, or IP addresses other than loopback. Never print secrets, or any value
# from .env or the profile that has not been validated. Raw tool errors can
# contain private data, so they are classified here and never echoed.
#
# Layout:
#   detect_*          set PF_* variables and print nothing.
#   check_*           judge those variables and print PASS / WARN / FAIL lines.
#   profile_write*    the only code that writes the profile.
#
# Exit code: 0 when nothing failed (warnings allowed), 1 on any FAIL,
# 2 on a usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

# Repository root, from this script's location. Never printed.
PF_ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || PF_ROOT=.

# --- Release rules ----------------------------------------------------------

RELEASE_FILE_REL=VERSION      # the one tracked place that names this checkout's release
PF_TARGET_RELEASE=""          # the release this checkout is validated for (from VERSION)
PF_LAN_RELEASE=0.2.0          # before this, MC_BIND_ADDRESS must be loopback
PF_EULA_RELEASE=0.0.2         # from this, MINECRAFT_EULA must be TRUE

# Memory rule (all sizes in MiB; M and G in .env mean MiB and GiB):
#   overhead = the larger of 1 GiB and a quarter of the heap. This is memory
#              Java and the container use outside the heap.
#   1. heap + overhead <= installed RAM - 4 GiB (kept for macOS and apps)
#   2. DOCKER_VM_MEMORY <= installed RAM - 4 GiB
#   3. heap + overhead <= DOCKER_VM_MEMORY
#   4. heap + overhead <= the memory the running Docker engine reports, with no
#      tolerance. The engine reports a little less than the Docker Desktop
#      setting (8G shows as about 7.7 GiB), and that is the memory the server
#      really gets.
PF_MACOS_RESERVE_MIB=4096
PF_MIN_OVERHEAD_MIB=1024
PF_ENGINE_MATCH_LOW_PCT=90    # engine below this share of DOCKER_VM_MEMORY: WARN
PF_ENGINE_MATCH_HIGH_PCT=105  # engine above this share: WARN

# This Mac's settings, outside the repository (SETTINGS_ENV, SETTINGS_PROFILE).
# shellcheck source=lib/settings.sh
. "$PF_ROOT/scripts/lib/settings.sh" || exit 1
PROFILE_BACKUP_DIR="$SETTINGS_DIR/profile-backups"

# --- Files, relative to the repository root ---------------------------------

ENV_EXAMPLE_REL=.env.example
VERSIONS_REL=config/versions.env
BACKUP_DEST_REL=scripts/lib/backup-dest.sh   # destination checks, shared with "make backup"
PROFILE_TEMPLATE_REL=config/site-profile.example.md
PROFILE_BACKUP_KEEP=10        # "make profile" keeps this many backups
PROFILE_SECTION="## Detected by preflight"

# --- Thresholds and system locations ----------------------------------------

MIN_RAM_GIB=16        # docs/02: 16 GB recommended. Below this: WARN.
MIN_DISK_FREE_GB=20   # docs/02: at least 20 GB free SSD space. Below this: FAIL.
BACKUP_SPACE_FACTOR=3 # free space needed, in times the last backup (or the world)
DOCKER_TIMEOUT=20     # seconds
TOOL_TIMEOUT=30       # seconds

SOCKETFILTERFW=/usr/libexec/ApplicationFirewall/socketfilterfw
PLUTIL=/usr/bin/plutil
APPLICATIONS_DIR=/Applications
DOCKER_SETTINGS_DIR="${HOME:-}/Library/Group Containers/group.com.docker"

# --- Detected values --------------------------------------------------------

PF_OS=unknown                    # uname -s
PF_ARCH=unknown                  # uname -m
PF_PLATFORM=unknown              # apple-silicon | rosetta | unsupported-os | unsupported-arch
PF_MODEL_NAME=unknown
PF_MODEL_ID=unknown
PF_CHIP=unknown
PF_MACOS_VERSION=unknown
PF_RAM_BYTES=unknown
PF_RAM_GIB=unknown               # whole GiB, rounded down
PF_DISK_FREE_BYTES=unknown
PF_DISK_FREE_GB=unknown          # whole decimal GB, rounded down
PF_DOCKER_ENGINE=unknown         # ready | cli-missing | not-running | permission-denied | timeout | error
PF_DOCKER_SERVER_VERSION=unknown
PF_DOCKER_OSTYPE=unknown
PF_DOCKER_ARCH=unknown
PF_DOCKER_PLATFORM=unknown       # for example "Docker Desktop"
PF_DOCKER_VM_MEM_BYTES=unknown
PF_DOCKER_APP=unknown            # installed | not-installed
PF_FIREWALL=unknown              # enabled | disabled | unknown
PF_AC_SLEEP_MIN=unknown          # minutes on AC power, 0 = never
PF_AUTORESTART=unknown           # 0 | 1 | not-reported | unknown
PF_TAILSCALE=unknown             # installed | not-installed
PF_DOCKER_AUTOSTART=unknown      # on | off | unknown
PF_DOCKER_AUTOSTART_REASON=""
PF_ROLE=unknown                  # development | host | no-profile | blank | invalid | unknown

# --- Helpers ----------------------------------------------------------------

PF_PASS_COUNT=0
PF_WARN_COUNT=0
PF_FAIL_COUNT=0

section() { printf '\n%s\n' "$1"; }
pass() { PF_PASS_COUNT=$((PF_PASS_COUNT + 1)); printf '  PASS  %s\n' "$1"; }
warn() { PF_WARN_COUNT=$((PF_WARN_COUNT + 1)); printf '  WARN  %s\n' "$1"; }
fail() { PF_FAIL_COUNT=$((PF_FAIL_COUNT + 1)); printf '  FAIL  %s\n' "$1"; }
note() { printf '        %s\n' "$1"; }

is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

PF_TMP=""
PF_CHILD_PID=""
PF_RUN_OUT=""
PF_RUN_ERR=""
PF_NEW_PROFILE=""                # unfinished profile copy, removed on exit

cleanup() {
  if [ -n "$PF_CHILD_PID" ]; then
    kill -KILL "$PF_CHILD_PID" 2>/dev/null
    PF_CHILD_PID=""
  fi
  if [ -n "$PF_TMP" ]; then
    rm -rf "$PF_TMP"
    PF_TMP=""
  fi
  if [ -n "$PF_NEW_PROFILE" ]; then
    rm -f "$PF_NEW_PROFILE"
    PF_NEW_PROFILE=""
  fi
}

# Creates the temporary directory once. Call it directly, not inside $(...).
ensure_tmp() {
  [ -n "$PF_TMP" ] && return 0
  PF_TMP=$(mktemp -d "${TMPDIR:-/tmp}/preflight.XXXXXX" 2>/dev/null) || {
    PF_TMP=""
    return 1
  }
}

# run_with_timeout SECONDS COMMAND [ARG...]
# Sets PF_RUN_OUT and PF_RUN_ERR. Returns the command's exit code, 124 on
# timeout, or 125 if no temporary directory could be created. Output goes to
# files rather than a pipe, so a leftover grandchild cannot keep us waiting.
# Call it directly, not inside $(...), so the variables survive.
run_with_timeout() {
  local limit=$(($1 * 5)) ticks=0 rc=0
  shift
  PF_RUN_OUT=""
  PF_RUN_ERR=""
  ensure_tmp || return 125
  "$@" </dev/null >"$PF_TMP/out" 2>"$PF_TMP/err" &
  PF_CHILD_PID=$!
  while kill -0 "$PF_CHILD_PID" 2>/dev/null; do
    if [ "$ticks" -ge "$limit" ]; then
      kill -TERM "$PF_CHILD_PID" 2>/dev/null
      sleep 1
      kill -KILL "$PF_CHILD_PID" 2>/dev/null
      wait "$PF_CHILD_PID" 2>/dev/null
      PF_CHILD_PID=""
      return 124
    fi
    sleep 0.2
    ticks=$((ticks + 1))
  done
  wait "$PF_CHILD_PID" 2>/dev/null
  rc=$?
  PF_CHILD_PID=""
  PF_RUN_OUT=$(cat "$PF_TMP/out" 2>/dev/null)
  PF_RUN_ERR=$(cat "$PF_TMP/err" 2>/dev/null)
  return "$rc"
}

# --- 4.1 Detection: platform and hardware -----------------------------------

detect_platform() {
  local arm64_hw translated
  PF_OS=$(uname -s 2>/dev/null) || PF_OS=unknown
  PF_ARCH=$(uname -m 2>/dev/null) || PF_ARCH=unknown
  if [ "$PF_OS" != "Darwin" ]; then
    PF_PLATFORM=unsupported-os
    return
  fi
  arm64_hw=$(sysctl -n hw.optional.arm64 2>/dev/null) || arm64_hw=0
  translated=$(sysctl -n sysctl.proc_translated 2>/dev/null) || translated=0
  if [ "$arm64_hw" != "1" ]; then
    PF_PLATFORM=unsupported-arch
  elif [ "$PF_ARCH" = "arm64" ]; then
    PF_PLATFORM=apple-silicon
  elif [ "$translated" = "1" ]; then
    PF_PLATFORM=rosetta
  else
    PF_PLATFORM=unsupported-arch
  fi
}

# Prints one named field from the last system_profiler output.
profiler_field() {
  printf '%s\n' "$PF_RUN_OUT" | awk -F': ' -v key="$1" '
    { name = $1; sub(/^[ \t]+/, "", name) }
    name == key { print $2; exit }'
}

detect_model() {
  local value
  # "-detailLevel mini" omits identifying data such as the serial number and
  # hardware UUID. Only the three named fields are kept, in any case.
  if run_with_timeout "$TOOL_TIMEOUT" system_profiler -detailLevel mini SPHardwareDataType; then
    value=$(profiler_field "Model Name")
    [ -n "$value" ] && PF_MODEL_NAME=$value
    value=$(profiler_field "Model Identifier")
    [ -n "$value" ] && PF_MODEL_ID=$value
    value=$(profiler_field "Chip")
    [ -n "$value" ] && PF_CHIP=$value
  fi
  PF_RUN_OUT=""
  if [ "$PF_MODEL_ID" = "unknown" ]; then
    value=$(sysctl -n hw.model 2>/dev/null) && [ -n "$value" ] && PF_MODEL_ID=$value
  fi
  if [ "$PF_CHIP" = "unknown" ]; then
    value=$(sysctl -n machdep.cpu.brand_string 2>/dev/null) && [ -n "$value" ] && PF_CHIP=$value
  fi
}

detect_macos_version() {
  local value
  value=$(sw_vers -productVersion 2>/dev/null) && [ -n "$value" ] && PF_MACOS_VERSION=$value
}

detect_ram() {
  local bytes
  bytes=$(sysctl -n hw.memsize 2>/dev/null) || return
  is_uint "$bytes" || return
  PF_RAM_BYTES=$bytes
  PF_RAM_GIB=$((bytes / 1073741824))
}

# detect_disk_free [DIRECTORY]
# Free space on the volume holding DIRECTORY. The default is the home folder,
# where Docker Desktop keeps its disk image unless it has been moved.
detect_disk_free() {
  local dir=${1:-${HOME:-/}} kib
  PF_DISK_FREE_BYTES=unknown
  PF_DISK_FREE_GB=unknown
  # The available column is the one before the capacity percentage. Counting
  # from there survives file system names that contain spaces.
  kib=$(df -Pk "$dir" 2>/dev/null | awk 'NR == 2 {
    for (i = 2; i <= NF; i++) if ($i ~ /^[0-9]+%$/) { print $(i - 1); exit }
  }')
  is_uint "$kib" || return
  PF_DISK_FREE_BYTES=$((kib * 1024))
  PF_DISK_FREE_GB=$((PF_DISK_FREE_BYTES / 1000000000))
}

# --- 4.2 Detection: Docker, firewall, power, Tailscale, autostart -----------

detect_docker_engine() {
  local rc=0 line version ostype arch mem platform
  if ! command -v docker >/dev/null 2>&1; then
    PF_DOCKER_ENGINE=cli-missing
    return
  fi
  run_with_timeout "$DOCKER_TIMEOUT" docker info --format \
    '{{.ServerVersion}}|{{.OSType}}|{{.Architecture}}|{{.MemTotal}}|{{.OperatingSystem}}' || rc=$?
  if [ "$rc" -eq 124 ]; then
    PF_DOCKER_ENGINE=timeout
    return
  fi
  line=$(printf '%s\n' "$PF_RUN_OUT" | head -n 1)
  IFS='|' read -r version ostype arch mem platform <<EOF
$line
EOF
  # Some Docker CLI versions exit 0 when the engine is down, so also require
  # a server version.
  if [ "$rc" -eq 0 ] && [ -n "$version" ]; then
    PF_DOCKER_ENGINE=ready
    PF_DOCKER_SERVER_VERSION=$version
    PF_DOCKER_OSTYPE=${ostype:-unknown}
    PF_DOCKER_ARCH=${arch:-unknown}
    PF_DOCKER_VM_MEM_BYTES=${mem:-unknown}
    PF_DOCKER_PLATFORM=${platform:-unknown}
    return
  fi
  case "$PF_RUN_ERR" in
    *"permission denied"*) PF_DOCKER_ENGINE=permission-denied ;;
    *"Cannot connect"* | *"cannot connect"* | *"failed to connect"* | *"daemon running"* | *"daemon is not running"*)
      PF_DOCKER_ENGINE=not-running
      ;;
    *) PF_DOCKER_ENGINE=error ;;
  esac
}

# app_installed NAME: true if NAME.app is in the system or user Applications.
app_installed() {
  [ -d "$APPLICATIONS_DIR/$1.app" ] || [ -d "${HOME:-}/Applications/$1.app" ]
}

detect_docker_app() {
  if app_installed Docker; then
    PF_DOCKER_APP=installed
  else
    PF_DOCKER_APP=not-installed
  fi
}

detect_firewall() {
  PF_FIREWALL=unknown
  [ -x "$SOCKETFILTERFW" ] || return
  run_with_timeout "$TOOL_TIMEOUT" "$SOCKETFILTERFW" --getglobalstate || return
  case "$PF_RUN_OUT" in
    *"State = 0"*) PF_FIREWALL=disabled ;;
    *"State = 1"* | *"State = 2"*) PF_FIREWALL=enabled ;;
    *"is disabled"*) PF_FIREWALL=disabled ;;
    *"is enabled"*) PF_FIREWALL=enabled ;;
  esac
}

# Prints the value of one setting in the "AC Power" section of the last
# "pmset -g custom" output.
pmset_ac_value() {
  printf '%s\n' "$PF_RUN_OUT" | awk -v key="$1" '
    /^[^ \t].*:[ \t]*$/ { ac = ($0 ~ /^AC Power:/); next }
    ac && $1 == key { print $2; exit }'
}

detect_power() {
  local value
  PF_AC_SLEEP_MIN=unknown
  PF_AUTORESTART=unknown
  run_with_timeout "$TOOL_TIMEOUT" pmset -g custom || return
  printf '%s\n' "$PF_RUN_OUT" | grep -q '^AC Power:' || return
  value=$(pmset_ac_value sleep)
  is_uint "$value" && PF_AC_SLEEP_MIN=$value
  value=$(pmset_ac_value autorestart)
  if [ -z "$value" ]; then
    PF_AUTORESTART=not-reported
  elif [ "$value" = "0" ] || [ "$value" = "1" ]; then
    PF_AUTORESTART=$value
  fi
}

detect_tailscale() {
  # Presence only. The Tailscale app and CLI are never run.
  if command -v tailscale >/dev/null 2>&1 || app_installed Tailscale; then
    PF_TAILSCALE=installed
  else
    PF_TAILSCALE=not-installed
  fi
}

# Reads only the start-at-sign-in key from Docker Desktop's settings file.
# "-o -" sends the result to stdout; without it plutil would rewrite the file.
detect_docker_autostart() {
  local file key rc
  PF_DOCKER_AUTOSTART=unknown
  if [ -e "$DOCKER_SETTINGS_DIR/settings-store.json" ]; then
    file="$DOCKER_SETTINGS_DIR/settings-store.json"
    key=AutoStart
  elif [ -e "$DOCKER_SETTINGS_DIR/settings.json" ]; then
    file="$DOCKER_SETTINGS_DIR/settings.json"
    key=autoStart
  else
    PF_DOCKER_AUTOSTART_REASON="no Docker Desktop settings file found"
    return
  fi
  rc=0
  run_with_timeout "$TOOL_TIMEOUT" "$PLUTIL" -extract "$key" raw -o - "$file" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$key" = "autoStart" ]; then
    rc=0
    run_with_timeout "$TOOL_TIMEOUT" "$PLUTIL" -extract AutoStart raw -o - "$file" || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    case "$PF_RUN_OUT" in
      true) PF_DOCKER_AUTOSTART=on ;;
      false) PF_DOCKER_AUTOSTART=off ;;
      *) PF_DOCKER_AUTOSTART_REASON="the setting is not true or false" ;;
    esac
  elif [ "$rc" -eq 124 ]; then
    PF_DOCKER_AUTOSTART_REASON="reading the settings file timed out (a macOS permission prompt may be waiting)"
  else
    case "$PF_RUN_OUT $PF_RUN_ERR" in
      *"not permitted"* | *"permission"*)
        PF_DOCKER_AUTOSTART_REASON="macOS denied this process access to the settings file"
        ;;
      *"No value at that key path"*)
        PF_DOCKER_AUTOSTART_REASON="the setting is not recorded in the settings file"
        ;;
      *) PF_DOCKER_AUTOSTART_REASON="the settings file could not be read" ;;
    esac
  fi
  PF_RUN_OUT=""
  PF_RUN_ERR=""
}

# --- Checks -----------------------------------------------------------------

# Returns 1 when the platform is unsupported and no further check makes sense.
check_platform() {
  case "$PF_PLATFORM" in
    apple-silicon) pass "Platform: macOS on Apple Silicon (arm64)" ;;
    rosetta)
      warn "Platform: Apple Silicon, but this shell runs under Rosetta ($PF_ARCH)"
      note "Run preflight from a native arm64 terminal."
      ;;
    unsupported-os)
      fail "Platform: $PF_OS is not macOS. Only Apple Silicon Macs are supported."
      return 1
      ;;
    *)
      fail "Platform: this Mac is not Apple Silicon (reported architecture: $PF_ARCH)."
      note "Only Apple Silicon Macs are supported."
      return 1
      ;;
  esac
}

check_model() {
  if [ "$PF_MODEL_NAME" = "unknown" ] && [ "$PF_MODEL_ID" = "unknown" ]; then
    warn "Mac model: could not be detected"
  else
    pass "Mac model: $PF_MODEL_NAME ($PF_MODEL_ID), chip: $PF_CHIP"
  fi
}

check_macos_version() {
  if [ "$PF_MACOS_VERSION" = "unknown" ]; then
    warn "macOS version: could not be detected"
  else
    pass "macOS version: $PF_MACOS_VERSION"
  fi
}

check_ram() {
  if [ "$PF_RAM_GIB" = "unknown" ]; then
    warn "Installed RAM: could not be detected"
  elif [ "$PF_RAM_GIB" -ge "$MIN_RAM_GIB" ]; then
    pass "Installed RAM: $PF_RAM_GIB GB (baseline: $MIN_RAM_GIB GB)"
  else
    warn "Installed RAM: $PF_RAM_GIB GB is below the recommended $MIN_RAM_GIB GB"
  fi
}

check_disk() {
  if [ "$PF_DISK_FREE_BYTES" = "unknown" ]; then
    warn "Free disk space: could not be detected"
  elif [ "$PF_DISK_FREE_BYTES" -ge $((MIN_DISK_FREE_GB * 1000000000)) ]; then
    pass "Free disk space (home folder volume): $PF_DISK_FREE_GB GB (minimum: $MIN_DISK_FREE_GB GB)"
  else
    fail "Free disk space (home folder volume): $PF_DISK_FREE_GB GB, at least $MIN_DISK_FREE_GB GB is required"
    note "A full disk during a world save can damage player data."
  fi
}

check_docker_engine() {
  local mem
  case "$PF_DOCKER_ENGINE" in
    ready)
      pass "Docker engine: responding (server $PF_DOCKER_SERVER_VERSION)"
      if [ "$PF_DOCKER_OSTYPE" = "linux" ] &&
        { [ "$PF_DOCKER_ARCH" = "aarch64" ] || [ "$PF_DOCKER_ARCH" = "arm64" ]; }; then
        pass "Docker engine platform: linux/$PF_DOCKER_ARCH"
      else
        fail "Docker engine platform: $PF_DOCKER_OSTYPE/$PF_DOCKER_ARCH, expected linux ARM64"
      fi
      if [ "$PF_DOCKER_PLATFORM" != "Docker Desktop" ]; then
        warn "Docker runtime: the engine does not report Docker Desktop (ADR-002)"
      fi
      if is_uint "$PF_DOCKER_VM_MEM_BYTES"; then
        mem=$(awk -v b="$PF_DOCKER_VM_MEM_BYTES" 'BEGIN { printf "%.1f", b / 1073741824 }')
        note "Memory available to the Docker engine: $mem GB"
      fi
      ;;
    cli-missing)
      fail "Docker engine: the docker command was not found"
      if [ "$PF_DOCKER_APP" = "installed" ]; then
        note "Docker Desktop is installed; check its command line tool settings."
      else
        note "Install Docker Desktop for Apple Silicon."
      fi
      ;;
    not-running)
      fail "Docker engine: not running"
      note "Start Docker Desktop, wait until it is ready, and run preflight again."
      ;;
    timeout)
      fail "Docker engine: no response within $DOCKER_TIMEOUT seconds"
      note "Check Docker Desktop, then run preflight again."
      ;;
    permission-denied)
      fail "Docker engine: permission denied when connecting"
      note "Run preflight as the user who runs Docker Desktop, without sudo."
      ;;
    *)
      fail "Docker engine: 'docker info' did not succeed"
      note "Run 'docker info' yourself to see the error."
      ;;
  esac
}

check_firewall() {
  case "$PF_FIREWALL" in
    enabled) pass "macOS firewall: enabled" ;;
    disabled)
      warn "macOS firewall: disabled (docs/07-security.md requires it on a server)"
      note "System Settings > Network > Firewall"
      ;;
    *) warn "macOS firewall: state unknown" ;;
  esac
}

# Power settings matter for a host Mac only: it must not sleep while hosting and
# must come back after a power failure (ADR-006). On a development Mac, and
# whenever the role is not known, a wrong setting is a warning.
check_power() {
  local host=0 fixed=0
  [ "$PF_ROLE" = "host" ] && host=1
  case "$PF_AC_SLEEP_MIN" in
    unknown) warn "Sleep on AC power: unknown" ;;
    0) pass "Sleep on AC power: never" ;;
    *)
      if [ "$host" -eq 1 ]; then
        fail "Sleep on AC power: after $PF_AC_SLEEP_MIN min. A host Mac must never sleep while hosting."
        fixed=1
      else
        warn "Sleep on AC power: after $PF_AC_SLEEP_MIN min (a host Mac must stay awake while hosting)"
      fi
      ;;
  esac
  case "$PF_AUTORESTART" in
    1) pass "Restart after power failure: on" ;;
    0)
      if [ "$host" -eq 1 ]; then
        fail "Restart after power failure: off. A host Mac must restart by itself after an outage (ADR-006)."
        fixed=1
      else
        warn "Restart after power failure: off (expected on for a host Mac, ADR-006)"
      fi
      ;;
    not-reported)
      if [ "$host" -eq 1 ]; then
        fail "Restart after power failure: not reported by pmset on this Mac (ADR-006)"
        note "A host Mac must report it as on. MacBooks do not report this setting, so a MacBook cannot be a host."
        fixed=1
      else
        warn "Restart after power failure: not reported by pmset on this Mac (ADR-006)"
      fi
      ;;
    *) warn "Restart after power failure: unknown" ;;
  esac
  [ "$fixed" -eq 0 ] || note "Run 'make host-power' to set them ('make host-power DRY_RUN=1' shows the change first)."
}

check_tailscale() {
  if [ "$PF_TAILSCALE" = "installed" ]; then
    pass "Tailscale: installed (not launched or queried)"
  else
    warn "Tailscale: not installed (needed for private remote play)"
  fi
}

check_docker_autostart() {
  case "$PF_DOCKER_AUTOSTART" in
    on) pass "Docker Desktop start at sign-in: on" ;;
    off)
      if [ "$PF_ROLE" = "host" ]; then
        fail "Docker Desktop start at sign-in: off. A host Mac needs it on (ADR-002)."
        note "Turn it on in Docker Desktop: Settings > General > Start Docker Desktop when you sign in."
      else
        warn "Docker Desktop start at sign-in: off (expected on for a host Mac, ADR-002)"
      fi
      ;;
    *)
      warn "Docker Desktop start at sign-in: unknown, $PF_DOCKER_AUTOSTART_REASON"
      note "Check in Docker Desktop: Settings > General > Start Docker Desktop when you sign in."
      ;;
  esac
}

# --- Shared validation helpers ----------------------------------------------

matches() { [[ "$1" =~ $2 ]]; }

# version_ge A B: true when release A is the same as or later than B (X.Y.Z).
version_ge() {
  local a1 a2 a3 b1 b2 b3
  IFS=. read -r a1 a2 a3 <<EOF
$1
EOF
  IFS=. read -r b1 b2 b3 <<EOF
$2
EOF
  if [ $((10#$a1)) -ne $((10#$b1)) ]; then
    [ $((10#$a1)) -gt $((10#$b1)) ]
  elif [ $((10#$a2)) -ne $((10#$b2)) ]; then
    [ $((10#$a2)) -gt $((10#$b2)) ]
  else
    [ $((10#$a3)) -ge $((10#$b3)) ]
  fi
}

# git_ignored PATH (absolute, or relative to the repository root). A path
# outside the repository gives 2, which no caller treats as a problem.
# 0: ignored and not tracked. 1: tracked or not ignored. 2: cannot tell.
git_ignored() {
  local tracked rc=0
  command -v git >/dev/null 2>&1 || return 2
  git -C "$PF_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 2
  tracked=$(git -C "$PF_ROOT" ls-files -- "$1" 2>/dev/null) || return 2
  [ -z "$tracked" ] || return 1
  git -C "$PF_ROOT" check-ignore -q -- "$1" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) return 1 ;;
    *) return 2 ;;
  esac
}

# --- 4.3 Settings (.env) ----------------------------------------------------

PF_ENV_KEYS=""       # lines of "KEY required-from-release" or "KEY optional"
# Settings no release reads any more. Preflight never requires them, even while
# .env.example still lists them, and warns when .env still holds a value
# (decision 1: the image generates the RCON password at every start).
PF_RETIRED_KEYS="RCON_PASSWORD"
PF_ENV_VALUE=""
PF_ENV_COUNT=0

# Reads the annotations in .env.example. Returns 1 if any line breaks the
# convention documented in that file.
env_read_annotations() {
  local line mark="" bad=0 key
  local required_re='^# @required from=([0-9]+\.[0-9]+\.[0-9]+)$'
  local key_re='^([A-Z_][A-Z0-9_]*)='
  PF_ENV_KEYS=""
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    if [[ "$line" =~ $required_re ]]; then
      mark=${BASH_REMATCH[1]}
    elif [ "$line" = "# @optional" ]; then
      mark=optional
    elif [[ "$line" =~ $key_re ]]; then
      key=${BASH_REMATCH[1]}
      if [ -z "$mark" ]; then
        bad=1
      else
        PF_ENV_KEYS="$PF_ENV_KEYS$key $mark
"
      fi
      mark=""
    else
      mark=""
    fi
  done <"$PF_ROOT/$ENV_EXAMPLE_REL"
  [ "$bad" -eq 0 ] && [ -n "$PF_ENV_KEYS" ]
}

# env_get KEY: sets PF_ENV_VALUE and PF_ENV_COUNT from .env. As in Compose, the
# last occurrence wins.
env_get() {
  local line
  PF_ENV_VALUE=""
  PF_ENV_COUNT=0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in
      "$1="*)
        PF_ENV_VALUE=${line#*=}
        PF_ENV_COUNT=$((PF_ENV_COUNT + 1))
        ;;
    esac
  done <"$SETTINGS_ENV"
}

# Reports lines that are not KEY=VALUE, by line number only: the content of a
# bad line could be a secret.
check_env_lines() {
  local line n=0
  local blank_re='^[[:space:]]*(#.*)?$'
  local setting_re='^[A-Za-z_][A-Za-z0-9_]*='
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line%$'\r'}
    matches "$line" "$blank_re" && continue
    matches "$line" "$setting_re" && continue
    fail "Settings: line $n of .env is not in KEY=VALUE form (no leading spaces, 'export', or spaces around '=')"
  done <"$SETTINGS_ENV"
}

# env_value_format_ok VALUE: the format documented in .env.example.
env_value_format_ok() {
  case "$1" in
    [[:space:]]* | *[[:space:]] | \"* | \'* | *[[:space:]]"#"* | *'$'*) return 1 ;;
  esac
  return 0
}

# Sets PF_SIZE_MIB from a whole number followed by M or G.
size_to_mib() {
  local size_re='^([1-9][0-9]{0,6})([MG])$'
  PF_SIZE_MIB=""
  [[ "$1" =~ $size_re ]] || return 1
  if [ "${BASH_REMATCH[2]}" = "G" ]; then
    PF_SIZE_MIB=$((BASH_REMATCH[1] * 1024))
  else
    PF_SIZE_MIB=$((BASH_REMATCH[1]))
  fi
}

gib() { awk -v m="$1" 'BEGIN { printf "%.1f GiB", m / 1024 }'; }

jvm_overhead_mib() {
  local quarter=$(($1 / 4))
  if [ "$quarter" -gt "$PF_MIN_OVERHEAD_MIB" ]; then
    printf '%s' "$quarter"
  else
    printf '%s' "$PF_MIN_OVERHEAD_MIB"
  fi
}

# Largest heap, in MiB, whose heap + overhead fits in LIMIT MiB (0 if none).
max_heap_mib() {
  local a=$(($1 - PF_MIN_OVERHEAD_MIB)) b=$(($1 * 4 / 5))
  [ "$b" -lt "$a" ] && a=$b
  [ "$a" -lt 0 ] && a=0
  printf '%s' "$a"
}

# Before the LAN release, only 127.0.0.1 passes: macOS answers on no other
# 127.x.x.x address, so another one would give a server nobody can reach.
check_bind_address() {
  local value=$1 octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  case "$value" in
    0.0.0.0 | :: | "[::]" | "*")
      fail "MC_BIND_ADDRESS is a wildcard address, which listens on every interface"
      note "Set MC_BIND_ADDRESS=127.0.0.1 in .env."
      return
      ;;
  esac
  if [ "$value" = "127.0.0.1" ]; then
    pass "MC_BIND_ADDRESS: loopback ($value)"
  elif version_ge "$PF_TARGET_RELEASE" "$PF_LAN_RELEASE" &&
    ! matches "$value" '^127\.' &&
    matches "$value" "^[1-9][0-9]{0,2}(\\.$octet){3}\$"; then
    warn "MC_BIND_ADDRESS: not loopback; preflight does not yet verify this address"
  else
    fail "MC_BIND_ADDRESS is not 127.0.0.1; release $PF_TARGET_RELEASE allows only 127.0.0.1"
    note "Set MC_BIND_ADDRESS=127.0.0.1 in .env. macOS answers on no other loopback address. Home network access arrives in $PF_LAN_RELEASE."
  fi
}

check_data_dir() {
  local value=$1 abs rest segment path="" probe tail="" real walk rel="" inside=0 rc=0
  local form="Use a folder under ./runtime/ (default ./runtime/data) or an absolute path outside the repository."
  case "$value" in
    *:*) fail "MC_DATA_DIR must not contain ':'"; note "$form"; return ;;
    ./?*) abs="$PF_ROOT/${value#./}" ;;
    /?*) abs=$value ;;
    *) fail "MC_DATA_DIR must start with './' (relative to the repository) or '/' (absolute)"; note "$form"; return ;;
  esac
  case "/$value/" in
    */../*) fail "MC_DATA_DIR must not contain '..'"; note "$form"; return ;;
  esac

  # Drop empty and "." components.
  rest=$abs
  while [ -n "$rest" ]; do
    segment=${rest%%/*}
    if [ "$segment" = "$rest" ]; then rest=""; else rest=${rest#*/}; fi
    case "$segment" in
      '' | .) ;;
      *) path="$path/$segment" ;;
    esac
  done
  if [ -z "$path" ]; then
    fail "MC_DATA_DIR must not be the root of the disk"
    note "$form"
    return
  fi

  # Resolve symlinks in the part that already exists.
  probe=$path
  while [ ! -e "$probe" ]; do
    if [ -L "$probe" ]; then
      fail "MC_DATA_DIR goes through a broken symbolic link"
      return
    fi
    tail="/${probe##*/}$tail"
    probe=${probe%/*}
    [ -n "$probe" ] || probe=/
  done
  # A move leaves a marker in the place of the folder (scripts/lib/world-state.sh).
  # The place is right, and it is free for a world that moves back.
  if [ -z "$tail" ] && [ -f "$probe" ] && [ "$(head -c 20 "$probe" 2>/dev/null)" = "format=mcms-moved-1" ]; then
    tail="/${probe##*/}"
    probe=${probe%/*}
    [ -n "$probe" ] || probe=/
  fi
  if [ ! -d "$probe" ]; then
    fail "MC_DATA_DIR is not a folder: a file is in the way"
    return
  fi
  real=$(cd "$probe" 2>/dev/null && pwd -P) || {
    fail "MC_DATA_DIR: the folder cannot be accessed"
    return
  }

  # Is it inside the repository? -ef also copes with symlinks and letter case.
  walk=$real
  while :; do
    if [ "$walk" -ef "$PF_ROOT" ]; then
      inside=1
      break
    fi
    [ "$walk" = "/" ] && break
    rel="/${walk##*/}$rel"
    walk=${walk%/*}
    [ -n "$walk" ] || walk=/
  done

  if [ "$inside" -eq 0 ]; then
    walk=$PF_ROOT
    while :; do
      if [ -z "$tail" ] && [ "$walk" -ef "$real" ]; then
        fail "MC_DATA_DIR must not be a folder that contains the repository"
        note "$form"
        return
      fi
      [ "$walk" = "/" ] && break
      walk=${walk%/*}
      [ -n "$walk" ] || walk=/
    done
    pass "MC_DATA_DIR: a folder outside the repository"
    [ -z "$tail" ] || note "It does not exist yet."
    return
  fi

  rel="$rel$tail"
  rel=${rel#/}
  case "$rel" in
    runtime/?*) ;;
    *)
      fail "MC_DATA_DIR is inside the repository but not in a folder under ./runtime/"
      note "$form"
      return
      ;;
  esac
  git_ignored "$rel" && git_ignored "$rel/preflight-probe" || rc=$?
  case "$rc" in
    0) pass "MC_DATA_DIR: inside the repository under ./runtime/, ignored by Git" ;;
    1)
      fail "MC_DATA_DIR is inside the repository and Git would not ignore it"
      note "World data must never be committed. Check .gitignore, or use ./runtime/data."
      ;;
    *) warn "MC_DATA_DIR: under ./runtime/, but Git could not confirm it is ignored" ;;
  esac
}

# Prints the size in KiB (rounded up) of the newest backup in DIRECTORY, or
# nothing when there is none. The name starts with the time, so the last name
# is the newest. Symbolic links and other files are ignored.
last_backup_kib() {
  local path name newest="" bytes
  local backup_re='^mcms-[0-9]{8}-[0-9]{6}-[A-Za-z0-9._-]+\.tar\.gz$'
  for path in "$1"/mcms-*.tar.gz; do
    name=${path##*/}
    [[ "$name" =~ $backup_re ]] && [ -f "$path" ] && [ ! -L "$path" ] || continue
    newest=$path
  done
  [ -n "$newest" ] || return 0
  bytes=$(stat -f '%z' "$newest" 2>/dev/null)
  is_uint "$bytes" && printf '%s' $(((bytes + 1023) / 1024))
}

# Prints the size in KiB of the saved world in DATA_FOLDER, or nothing. The
# folder name must match LEVEL in compose.minecraft.yaml.
world_kib() {
  local kib
  [ -d "$1/world" ] || return 0
  kib=$(du -sk "$1/world" 2>/dev/null | awk 'END { print $1 }')
  is_uint "$kib" && printf '%s' "$kib"
}

# show_kib KIB: a size for people.
show_kib() {
  awk -v k="$1" 'BEGIN {
    if (k >= 1048576) printf "%.1f GiB", k / 1048576
    else if (k >= 1024) printf "%.0f MiB", k / 1024
    else printf "%d KiB", k
  }'
}

# check_backup_dir BACKUP_VALUE DATA_VALUE (DATA_VALUE is empty when it already
# failed its own check). The checks come from the file shared with "make backup";
# the free space rule is applied here.
check_backup_dir() {
  local data="" dir out level message hint rc=0 free need basis="the last backup"
  # shellcheck source=lib/backup-dest.sh
  [ -r "$PF_ROOT/$BACKUP_DEST_REL" ] && . "$PF_ROOT/$BACKUP_DEST_REL" || {
    fail "MC_BACKUP_DIR: not checked, because $BACKUP_DEST_REL is missing"
    note "Restore it from Git."
    return
  }
  case "$1" in
    ./runtime/?*)
      git_ignored "${1#./}/preflight-probe"
      if [ $? -eq 1 ]; then
        fail "MC_BACKUP_DIR is inside the repository and Git would not ignore it"
        note "Backups must never be committed. Check .gitignore, or use ./runtime/backups."
        return
      fi
      ;;
  esac
  [ -z "$2" ] || data=$(bdest_path "$2" "$PF_ROOT")
  out=$(bdest_check "$1" "$data" "$PF_ROOT" "$PF_ROLE") || rc=1
  while IFS=$'\t' read -r level message hint; do
    case "$level" in
      PASS) pass "$message" ;;
      WARN) warn "$message" ;;
      FAIL) fail "$message" ;;
      *) continue ;;
    esac
    [ -z "$hint" ] || note "$hint"
  done <<EOF
$out
EOF
  [ "$rc" -eq 0 ] || return

  dir=$(bdest_path "$1" "$PF_ROOT")
  need=$(last_backup_kib "$dir")
  if [ -z "$need" ] && [ -n "$data" ]; then
    need=$(world_kib "$data")
    basis="the world"
  fi
  free=$(bdest_free_kb "$dir")
  if ! is_uint "$free"; then
    warn "Backup free space: could not be detected"
  elif [ -z "$need" ]; then
    pass "Backup free space: $(show_kib "$free") (no backup or world to compare with yet)"
  else
    need=$((need * BACKUP_SPACE_FACTOR))
    if [ "$free" -lt "$need" ]; then
      fail "Backup free space: $(show_kib "$free"), but $(show_kib "$need") is needed ($BACKUP_SPACE_FACTOR times $basis)"
      note "Free some space on that volume, or set another folder for MC_BACKUP_DIR in .env."
    else
      pass "Backup free space: $(show_kib "$free") ($(show_kib "$need") needed, $BACKUP_SPACE_FACTOR times $basis)"
    fi
  fi
}

# check_memory HEAP_VALUE VM_VALUE (either may be empty when already reported)
check_memory() {
  local heap="" vm="" overhead="" need="" ram="" limit="" engine=""
  if [ -n "$1" ]; then
    if size_to_mib "$1"; then
      heap=$PF_SIZE_MIB
    else
      fail "MC_HEAP_SIZE has an invalid format: use a whole number followed by M or G, for example 4G"
    fi
  fi
  if [ -n "$2" ]; then
    if size_to_mib "$2"; then
      vm=$PF_SIZE_MIB
    else
      fail "DOCKER_VM_MEMORY has an invalid format: use a whole number followed by M or G, for example 8G"
    fi
  fi
  if is_uint "$PF_RAM_BYTES"; then
    ram=$((PF_RAM_BYTES / 1048576))
    limit=$((ram - PF_MACOS_RESERVE_MIB))
  else
    warn "Memory settings: not compared with installed RAM, which could not be detected"
  fi
  if [ "$PF_DOCKER_ENGINE" = "ready" ] && is_uint "$PF_DOCKER_VM_MEM_BYTES"; then
    engine=$((PF_DOCKER_VM_MEM_BYTES / 1048576))
  fi

  if [ -n "$heap" ]; then
    overhead=$(jvm_overhead_mib "$heap")
    need=$((heap + overhead))
    if [ -n "$limit" ] && [ "$need" -gt "$limit" ]; then
      fail "MC_HEAP_SIZE=$1 is too large for this Mac: heap plus overhead is $(gib "$need"), RAM is $(gib "$ram") and $(gib "$PF_MACOS_RESERVE_MIB") is kept for macOS"
      note "Lower MC_HEAP_SIZE in .env (at most $(max_heap_mib "$limit")M on this Mac)."
    elif [ -n "$limit" ]; then
      pass "MC_HEAP_SIZE=$1: fits this Mac's RAM (heap plus overhead: $(gib "$need"))"
    fi
  fi

  if [ -n "$vm" ] && [ -n "$limit" ]; then
    if [ "$vm" -gt "$limit" ]; then
      fail "DOCKER_VM_MEMORY=$2 leaves less than $(gib "$PF_MACOS_RESERVE_MIB") for macOS on this Mac ($(gib "$ram") RAM)"
      note "Lower it in .env and in Docker Desktop: Settings > Resources."
    else
      pass "DOCKER_VM_MEMORY=$2: leaves room for macOS"
    fi
  fi

  if [ -n "$need" ] && [ -n "$vm" ]; then
    if [ "$need" -gt "$vm" ]; then
      fail "MC_HEAP_SIZE=$1 does not fit in DOCKER_VM_MEMORY=$2: heap plus overhead is $(gib "$need")"
      note "Lower MC_HEAP_SIZE (at most $(max_heap_mib "$vm")M), or raise the Docker VM memory in Docker Desktop and .env."
    else
      pass "Heap plus overhead fits in DOCKER_VM_MEMORY"
    fi
  fi

  if [ -z "$engine" ]; then
    note "The Docker engine's actual memory was not checked (engine not available)."
    return
  fi
  if [ -n "$need" ]; then
    if [ "$engine" -lt "$need" ]; then
      fail "MC_HEAP_SIZE=$1 does not fit in the running Docker engine: heap plus overhead is $(gib "$need"), the engine has $(gib "$engine")"
      note "Lower MC_HEAP_SIZE (at most $(max_heap_mib "$engine")M), or raise the memory in Docker Desktop: Settings > Resources."
    else
      pass "Heap plus overhead fits the running Docker engine ($(gib "$engine"))"
    fi
  fi
  if [ -n "$vm" ]; then
    if [ $((engine * 100)) -lt $((vm * PF_ENGINE_MATCH_LOW_PCT)) ] ||
      [ $((engine * 100)) -gt $((vm * PF_ENGINE_MATCH_HIGH_PCT)) ]; then
      warn "DOCKER_VM_MEMORY=$2 does not match the running Docker engine ($(gib "$engine"))"
      note "Make Docker Desktop (Settings > Resources) and .env agree."
    fi
  fi
}

# file_mode FILE: prints the permission bits in octal, such as 600.
file_mode() {
  stat -f '%Lp' "$1" 2>/dev/null || stat -c '%a' "$1" 2>/dev/null
}

# .env holds machine settings and must be readable by its owner only.
check_env_mode() {
  local mode
  mode=$(file_mode "$SETTINGS_ENV") && is_uint "$mode" || {
    warn "Settings: the permissions of .env could not be read"
    return
  }
  if [ $((8#$mode & 8#077)) -ne 0 ]; then
    fail "Settings: .env can be read by other users (mode $mode)"
    note "Run 'chmod 600' on it: $(settings_show "$SETTINGS_ENV")"
  else
    pass "Settings: .env is readable by its owner only (mode $mode)"
  fi
}

# Warns about a retired setting that .env still holds. Never prints the value.
check_retired_keys() {
  local key
  for key in $PF_RETIRED_KEYS; do
    env_get "$key"
    if [ "$PF_ENV_COUNT" -gt 0 ] && [ -n "${PF_ENV_VALUE//[[:space:]]/}" ]; then
      warn "$key is still set in .env, but nothing uses it any more"
      case "$key" in
        RCON_PASSWORD)
          note "The server image generates a new RCON password at every start. Delete the line from .env."
          ;;
        *) note "Delete the line from .env." ;;
      esac
    fi
  done
  PF_ENV_VALUE=""
}

# A version pin set in the shell or in .env would override config/versions.env
# and run versions that were not tested together. Same rule as "make config".
# Prints no value.
check_pins() {
  local file="$PF_ROOT/$VERSIONS_REL" keys key found=0 bad=0
  if [ ! -r "$file" ]; then
    fail "Version pins: $VERSIONS_REL is missing or unreadable"
    note "Restore it from Git."
    return
  fi
  keys=$(sed -n 's/^\([A-Z0-9_]*\)=.*/\1/p' "$file")
  for key in $keys; do
    found=$((found + 1))
    if printenv "$key" >/dev/null 2>&1; then
      bad=1
      fail "Version pin $key is set in your shell and would override $VERSIONS_REL"
      note "Run 'unset $key'."
    fi
    if [ -r "$SETTINGS_ENV" ] &&
      grep -Eq "^[[:space:]]*(export[[:space:]]+)?$key[[:space:]]*[=:]" "$SETTINGS_ENV"; then
      bad=1
      fail "Version pin $key is set in .env and would override $VERSIONS_REL"
      note "Delete the $key line from .env. Pins change only in $VERSIONS_REL."
    fi
  done
  if [ "$found" -eq 0 ]; then
    fail "Version pins: $VERSIONS_REL holds no pins"
  elif [ "$bad" -eq 0 ]; then
    pass "Version pins: $found pins from $VERSIONS_REL, none overridden in the shell or .env"
  fi
}

# Reads the release this checkout is validated for. Returns 1 when it cannot.
read_target_release() {
  local line=""
  PF_TARGET_RELEASE=""
  [ -r "$PF_ROOT/$RELEASE_FILE_REL" ] || return 1
  IFS= read -r line <"$PF_ROOT/$RELEASE_FILE_REL" || [ -n "$line" ]
  line=${line%$'\r'}
  matches "$line" '^[0-9]+\.[0-9]+\.[0-9]+$' || return 1
  PF_TARGET_RELEASE=$line
}

check_env() {
  local key mark required=0 present=0 bad=0 shell_value
  local bind="" data="" backup="" fails heap="" vm="" eula=""
  if [ ! -r "$PF_ROOT/$ENV_EXAMPLE_REL" ] || ! env_read_annotations; then
    fail "Settings: .env.example is missing, unreadable, or a setting lacks its @required/@optional line"
    note "Restore .env.example from Git."
    return
  fi
  if ! settings_ready "$PF_ROOT"; then
    fail "Settings: $SETTINGS_WHY"
    note "$SETTINGS_FIX"
    return
  fi
  if [ ! -r "$SETTINGS_ENV" ]; then
    fail "Settings: .env is not readable. Fix its file permissions."
    return
  fi
  git_ignored "$SETTINGS_ENV"
  if [ $? -eq 1 ]; then
    fail "Settings: .env is tracked or not ignored by Git. It holds machine settings: fix .gitignore."
  fi
  pass "Settings folder: $(settings_show)"
  if [ -f "$PF_ROOT/.env" ] && ! [ "$PF_ROOT/.env" -ef "$SETTINGS_ENV" ]; then
    warn "Settings: this checkout also holds an old .env, which nothing reads any more"
    note "Delete it once every checkout is on 0.1.0 or later, so nobody edits the wrong file."
  fi
  check_env_mode
  check_env_lines
  check_retired_keys

  while read -r key mark; do
    [ -n "$key" ] || continue
    case " $PF_RETIRED_KEYS " in *" $key "*) continue ;; esac
    env_get "$key"
    if [ "$PF_ENV_COUNT" -gt 1 ]; then
      warn "$key appears $PF_ENV_COUNT times in .env; the last one is used"
    fi
    # Compose prefers a variable exported in the shell over .env.
    if shell_value=$(printenv "$key" 2>/dev/null) && [ "$shell_value" != "$PF_ENV_VALUE" ]; then
      fail "$key is exported in this shell with a value that differs from .env, and would override it"
      note "Run 'unset $key', then run preflight again."
    fi
    shell_value=""
    if [ "$mark" != "optional" ] && version_ge "$PF_TARGET_RELEASE" "$mark"; then
      required=$((required + 1))
      if [ "$PF_ENV_COUNT" -eq 0 ] || [ -z "${PF_ENV_VALUE//[[:space:]]/}" ]; then
        bad=1
        if [ "$PF_ENV_COUNT" -eq 0 ]; then
          fail "Required setting $key is missing from .env (required from $mark)"
        else
          fail "Required setting $key is empty in .env (required from $mark)"
        fi
        note "Set $key=<value> in .env. .env.example explains the value."
        continue
      fi
      present=$((present + 1))
    fi
    [ -n "$PF_ENV_VALUE" ] || continue
    if ! env_value_format_ok "$PF_ENV_VALUE"; then
      bad=1
      fail "$key has an invalid format: no quotes, no leading or trailing spaces, no inline comment, no '\$'"
      continue
    fi
    case "$key" in
      MC_BIND_ADDRESS) bind=$PF_ENV_VALUE ;;
      MC_DATA_DIR) data=$PF_ENV_VALUE ;;
      MC_BACKUP_DIR) backup=$PF_ENV_VALUE ;;
      MC_HEAP_SIZE) heap=$PF_ENV_VALUE ;;
      DOCKER_VM_MEMORY) vm=$PF_ENV_VALUE ;;
      MINECRAFT_EULA) eula=$PF_ENV_VALUE ;;
    esac
  done <<EOF
$PF_ENV_KEYS
EOF
  PF_ENV_VALUE=""

  if [ "$present" -eq "$required" ] && [ "$bad" -eq 0 ]; then
    pass "Required settings for release $PF_TARGET_RELEASE: all $required present"
  fi
  [ -z "$bind" ] || check_bind_address "$bind"
  fails=$PF_FAIL_COUNT
  [ -z "$data" ] || check_data_dir "$data"
  [ "$PF_FAIL_COUNT" -eq "$fails" ] || data=""
  [ -z "$backup" ] || check_backup_dir "$backup" "$data"
  check_memory "$heap" "$vm"
  case "$eula" in
    '') ;;
    [Tt][Rr][Uu][Ee]) pass "MINECRAFT_EULA: accepted by the operator" ;;
    [Ff][Aa][Ll][Ss][Ee])
      if version_ge "$PF_TARGET_RELEASE" "$PF_EULA_RELEASE"; then
        fail "MINECRAFT_EULA is FALSE; the server needs TRUE from release $PF_EULA_RELEASE"
        note "Read https://www.minecraft.net/eula and change it yourself if you accept it."
      else
        pass "MINECRAFT_EULA: FALSE (allowed in release $PF_TARGET_RELEASE)"
      fi
      ;;
    *) fail "MINECRAFT_EULA must be TRUE or FALSE" ;;
  esac
}

# --- 4.4 Site profile: reading ----------------------------------------------

# Shared awk code for the two-column Markdown tables. In a cell, "\|" is a
# literal pipe and "\\" a literal backslash.
PF_AWK_TABLE='
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function split_row(line,   i, c, nx, n, cur, len) {
  split("", cell)
  line = trim(line)
  if (substr(line, 1, 1) != "|") return -1
  n = 0; cur = ""; len = length(line); i = 2
  while (i <= len) {
    c = substr(line, i, 1)
    if (c == "\\" && i < len) {
      nx = substr(line, i + 1, 1)
      if (nx == "|" || nx == "\\") { cur = cur nx; i += 2; continue }
    }
    if (c == "|") { cell[++n] = trim(cur); cur = ""; i++; continue }
    cur = cur c; i++
  }
  if (trim(cur) != "") return -1
  return n
}
function esc(s,   i, c, out) {
  out = ""
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (c == "\\" || c == "|") out = out "\\"
    out = out c
  }
  return out
}
'

# Reads the role row. Sets PF_ROLE and prints nothing.
detect_profile_role() {
  local file="$SETTINGS_PROFILE" out
  PF_ROLE=unknown
  if [ ! -f "$file" ]; then
    PF_ROLE=no-profile
    return
  fi
  [ -r "$file" ] || return
  out=$(awk "$PF_AWK_TABLE"'
    /^\|/ {
      n = split_row($0)
      if (cell[1] == "Mac role") { rows++; value = (n == 2) ? cell[2] : "?" }
    }
    END {
      if (rows != 1) print "invalid"
      else if (value == "") print "blank"
      else if (value == "development" || value == "host") print value
      else print "invalid"
    }' "$file" 2>/dev/null) || return
  PF_ROLE=$out
}

# Prints "label<TAB>value" for every row preflight owns in the detected table.
# A value containing the word "unknown" is wholly or partly undetected.
profile_detected_rows() {
  local model chip ram disk docker_state sleep_text restart_text tailscale

  if [ "$PF_MODEL_NAME" = "unknown" ] && [ "$PF_MODEL_ID" = "unknown" ]; then
    model=unknown
  else
    model="$PF_MODEL_NAME ($PF_MODEL_ID)"
  fi
  case "$PF_PLATFORM" in
    apple-silicon | rosetta) chip="$PF_CHIP, arm64" ;;
    *) chip=unknown ;;
  esac
  ram=unknown
  [ "$PF_RAM_GIB" = "unknown" ] || ram="$PF_RAM_GIB GB"
  disk=unknown
  [ "$PF_DISK_FREE_GB" = "unknown" ] || disk="$PF_DISK_FREE_GB GB free (home folder volume)"
  case "$PF_DOCKER_ENGINE" in
    ready) docker_state="ready (server $PF_DOCKER_SERVER_VERSION, $PF_DOCKER_OSTYPE/$PF_DOCKER_ARCH)" ;;
    not-running) docker_state="not ready (not running)" ;;
    cli-missing) docker_state="not ready (docker command not found)" ;;
    *) docker_state=unknown ;;
  esac
  case "$PF_AC_SLEEP_MIN" in
    unknown) sleep_text=unknown ;;
    0) sleep_text=never ;;
    *) sleep_text="after $PF_AC_SLEEP_MIN min" ;;
  esac
  case "$PF_AUTORESTART" in
    1) restart_text=on ;;
    0) restart_text=off ;;
    not-reported) restart_text="not reported" ;;
    *) restart_text=unknown ;;
  esac
  case "$PF_TAILSCALE" in
    installed) tailscale=yes ;;
    not-installed) tailscale=no ;;
    *) tailscale=unknown ;;
  esac

  profile_row "Mac model" "$model"
  profile_row "Chip and architecture" "$chip"
  profile_row "macOS version" "$PF_MACOS_VERSION"
  profile_row "Installed RAM" "$ram"
  profile_row "Free storage" "$disk"
  profile_row "Docker engine readiness" "$docker_state"
  profile_row "Firewall state" "$PF_FIREWALL"
  profile_row "Sleep settings" "sleep on AC power: $sleep_text; restart after power failure: $restart_text"
  profile_row "Tailscale installed" "$tailscale"
  profile_row "Docker Desktop start at sign-in" "$PF_DOCKER_AUTOSTART"
}

# profile_row LABEL VALUE: strips control characters so a value stays on one row.
profile_row() {
  local value
  value=$(printf '%s' "$2" | tr '\t\r\n' '   ' | tr -d '\000-\037\177')
  printf '%s\t%s\n' "$1" "${value:-unknown}"
}

# profile_table MODE PROFILE_FILE (needs $PF_TMP/detected)
#   validate  print the reason and exit 3 if the detected table is malformed
#   compare   print "status<TAB>label<TAB>detected value" for each owned row
#             status: same | blank | differs | volatile | kept | undetected
#   write     print the whole file with blank, differs, and volatile rows filled
profile_table() {
  awk -v mode="$1" -v heading="$PROFILE_SECTION" "$PF_AWK_TABLE"'
    function bad(reason) { if (problem == "") problem = reason }
    function status(label, old,   new) {
      new = want[label]
      if (old == new) return (new ~ /unknown/) ? "undetected" : "same"
      if (old == "") return "blank"
      # Never replace a known value with one that is wholly or partly unknown.
      if (new ~ /unknown/ && old !~ /unknown/) return "kept"
      # Free storage changes all the time: refreshed on write, never reported.
      if (label == "Free storage" && old !~ /unknown/) return "volatile"
      return "differs"
    }
    FNR == NR {
      t = index($0, "\t")
      label = substr($0, 1, t - 1)
      want[label] = substr($0, t + 1)
      order[++labels] = label
      next
    }
    {
      line = $0
      bare = trim(line)
      out = line
      if (bare == heading) {
        sections++; inside = 1; rows = 0; ended = 0
      } else if (inside && bare ~ /^##? /) {
        inside = 0
      } else if (inside && bare ~ /^\|/) {
        rows++
        n = split_row(line)
        if (ended) bad("the table is split into pieces")
        else if (n != 2) bad("line " FNR " does not have exactly two columns (write a literal pipe as \\|)")
        else if (rows == 1) {
          if (cell[1] != "Detected field" || cell[2] != "Value") bad("the table header is not \"| Detected field | Value |\"")
        } else if (rows == 2) {
          if (cell[1] !~ /^:?-+:?$/ || cell[2] !~ /^:?-+:?$/) bad("the separator line under the header is missing")
        } else if (cell[1] in want) {
          label = cell[1]
          if (seen[label]++) bad("the row \"" label "\" appears twice")
          s = status(label, cell[2])
          if (mode == "compare") result[label] = s
          if (mode == "write" && (s == "blank" || s == "differs" || s == "volatile")) {
            out = "| " label " | " esc(want[label]) " |"
            if (line ~ /\r$/) out = out "\r"
          }
        }
      } else if (inside) {
        if (rows > 0) ended = 1
      }
      if (mode == "write") print out
    }
    END {
      if (sections == 0) bad("the section \"" heading "\" is missing")
      if (sections > 1) bad("the section \"" heading "\" appears twice")
      for (i = 1; i <= labels; i++) if (!(order[i] in seen)) bad("the row \"" order[i] "\" is missing")
      if (problem != "") {
        if (mode == "validate") print problem
        exit 3
      }
      if (mode == "compare")
        for (i = 1; i <= labels; i++) print result[order[i]] "\t" order[i] "\t" want[order[i]]
    }' "$PF_TMP/detected" "$2" 2>/dev/null
}

profile_prepare() {
  ensure_tmp && profile_detected_rows >"$PF_TMP/detected"
}

check_profile_role() {
  case "$PF_ROLE" in
    development | host) pass "Mac role: $PF_ROLE" ;;
    blank)
      fail "Site profile: the Mac role is empty"
      note "Enter development or host in the 'Mac role' row of site-profile.md."
      ;;
    invalid)
      fail "Site profile: the 'Mac role' row is missing, repeated, or not exactly development or host"
      note "Keep one row: | Mac role | development |  (or host), in site-profile.md."
      ;;
    *) fail "Site profile: site-profile.md could not be read" ;;
  esac
}

# Default run: validates the profile and reports differences. Writes nothing.
check_profile() {
  local file="$SETTINGS_PROFILE" reason state label value changed=0 shown=""
  if [ "$PF_ROLE" = "no-profile" ] && [ -f "$PF_ROOT/config/site-profile.md" ]; then
    fail "Site profile: site-profile.md not found in the settings folder, so the Mac role is unknown"
    note "This checkout still holds an old one. Run 'make settings-migrate' to copy it."
    return
  fi
  if [ "$PF_ROLE" = "no-profile" ]; then
    fail "Site profile: site-profile.md not found, so the Mac role is unknown"
    note "Run 'make profile' to create it, then enter development or host in the 'Mac role' row."
    return
  fi
  git_ignored "$SETTINGS_PROFILE"
  if [ $? -eq 1 ]; then
    fail "Site profile: site-profile.md is tracked or not ignored by Git. Fix .gitignore."
  fi
  check_profile_role
  [ -r "$file" ] || return
  if ! profile_prepare; then
    warn "Site profile: detected values not compared (no temporary directory)"
    return
  fi
  if ! reason=$(profile_table validate "$file"); then
    fail "Site profile: the detected table is malformed: ${reason:-it could not be read}"
    note "Repair it by hand, using config/site-profile.example.md. Preflight did not change the file."
    return
  fi
  profile_table compare "$file" >"$PF_TMP/compare" || {
    warn "Site profile: detected values could not be compared"
    return
  }
  # Only detected values are printed, never what the file holds.
  while IFS=$'\t' read -r state label value; do
    case "$state" in
      blank)
        changed=$((changed + 1))
        shown="$shown$label: not recorded; detected: $value
"
        ;;
      differs)
        changed=$((changed + 1))
        shown="$shown$label: recorded value differs; detected: $value
"
        ;;
      kept) note "$label: not compared, because it could not be fully detected." ;;
    esac
  done <"$PF_TMP/compare"
  if [ "$changed" -eq 0 ]; then
    pass "Site profile: detected rows match this Mac"
    return
  fi
  warn "Site profile: $changed detected row(s) differ or are not recorded"
  while IFS= read -r label; do
    [ -z "$label" ] || note "$label"
  done <<EOF
$shown
EOF
  note "Run 'make profile' to update the detected rows."
}

# --- 4.4 Site profile: writing ----------------------------------------------
# Decision 2 (2026-12-05, option C): reached only through --write-profile.
# Nothing in the default run calls anything in this section.

# Deletes all but the newest PROFILE_BACKUP_KEEP backups. Only regular files
# named exactly site-profile-YYYYMMDD-HHMMSS-PID.md are ever removed: the name
# starts with the time, so sorting by name sorts by age. Sets PF_PRUNED.
PF_PRUNED=0
profile_prune_backups() {
  local dir="$PROFILE_BACKUP_DIR" name="" total=0 drop=0 path
  local backup_re='^site-profile-[0-9]{8}-[0-9]{6}-[0-9]+\.md$'
  PF_PRUNED=0
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
  for path in "$dir"/site-profile-*.md; do
    name=${path##*/}
    [[ "$name" =~ $backup_re ]] && [ -f "$path" ] && [ ! -L "$path" ] || continue
    total=$((total + 1))
  done
  drop=$((total - PROFILE_BACKUP_KEEP))
  [ "$drop" -gt 0 ] || return 0
  for path in "$dir"/site-profile-*.md; do
    [ "$drop" -gt 0 ] || break
    name=${path##*/}
    [[ "$name" =~ $backup_re ]] && [ -f "$path" ] && [ ! -L "$path" ] || continue
    rm -f -- "$path" 2>/dev/null || continue
    drop=$((drop - 1))
    PF_PRUNED=$((PF_PRUNED + 1))
  done
}

profile_write_error() {
  printf '  FAIL  Profile not written: %s\n' "$1"
  return 1
}

# Writes the detected rows. Never touches the role, the operator inputs, or any
# other line. Creates the profile from the template if it is missing.
profile_write() {
  local file="$SETTINGS_PROFILE" template="$PF_ROOT/$PROFILE_TEMPLATE_REL"
  local source reason state label value changed=0 backup="" exists=0 rc=0

  [ -z "$SETTINGS_ERROR" ] || { profile_write_error "$SETTINGS_ERROR"; return 1; }
  [ ! -L "$file" ] || { profile_write_error "site-profile.md is a symbolic link"; return 1; }
  if [ -e "$file" ]; then
    [ -f "$file" ] && [ -r "$file" ] && [ -w "$file" ] ||
      { profile_write_error "site-profile.md is not a readable, writable file"; return 1; }
    exists=1
    source=$file
  else
    [ -r "$template" ] || { profile_write_error "the template config/site-profile.example.md is missing"; return 1; }
    [ ! -f "$PF_ROOT/config/site-profile.md" ] ||
      { profile_write_error "this checkout still holds an old one; run 'make settings-migrate' to copy it first"; return 1; }
    source=$template
  fi
  git_ignored "$SETTINGS_PROFILE" || rc=$?
  [ "$rc" -ne 1 ] || { profile_write_error "site-profile.md is tracked or not ignored by Git"; return 1; }
  rc=0
  git_ignored "$PROFILE_BACKUP_DIR/probe.md" || rc=$?
  [ "$rc" -ne 1 ] || { profile_write_error "profile-backups/ is not ignored by Git"; return 1; }

  profile_prepare || { profile_write_error "no temporary directory could be created"; return 1; }
  if ! reason=$(profile_table validate "$source"); then
    profile_write_error "the detected table is malformed: ${reason:-it could not be read}"
    note "Nothing was changed. Repair the table by hand, using config/site-profile.example.md."
    return 1
  fi
  profile_table compare "$source" >"$PF_TMP/compare" ||
    { profile_write_error "the detected values could not be compared"; return 1; }

  while IFS=$'\t' read -r state label value; do
    case "$state" in
      blank | differs | volatile)
        changed=$((changed + 1))
        note "$label: $value"
        ;;
      kept) note "$label: kept the recorded value, because it could not be fully detected." ;;
    esac
  done <"$PF_TMP/compare"
  if [ "$exists" -eq 1 ] && [ "$changed" -eq 0 ]; then
    printf '  PASS  Profile already up to date; nothing was written\n'
    return 0
  fi

  (umask 077 && mkdir -p "$PROFILE_BACKUP_DIR") 2>/dev/null ||
    { profile_write_error "the settings folder or its profile-backups/ could not be created"; return 1; }
  PF_NEW_PROFILE=$(mktemp "$PROFILE_BACKUP_DIR/.new-profile.XXXXXX" 2>/dev/null) ||
    { PF_NEW_PROFILE=""; profile_write_error "no working file could be created"; return 1; }
  # Copy first so the new file keeps the old file's permissions.
  cp -p "$source" "$PF_NEW_PROFILE" 2>/dev/null &&
    profile_table write "$source" 2>/dev/null >"$PF_NEW_PROFILE" &&
    profile_table validate "$PF_NEW_PROFILE" >/dev/null ||
    { profile_write_error "the new content could not be prepared"; return 1; }

  if [ "$exists" -eq 1 ]; then
    backup="$PROFILE_BACKUP_DIR/site-profile-$(date +%Y%m%d-%H%M%S)-$$.md"
    cp -p "$file" "$backup" 2>/dev/null && cmp -s "$file" "$backup" ||
      { profile_write_error "the previous profile could not be backed up"; return 1; }
  fi
  mv -f "$PF_NEW_PROFILE" "$file" 2>/dev/null ||
    { profile_write_error "site-profile.md could not be replaced"; return 1; }
  PF_NEW_PROFILE=""

  if [ "$exists" -eq 1 ]; then
    printf '  PASS  Profile updated: %d detected row(s) written to %s\n' "$changed" "$(settings_show "$SETTINGS_PROFILE")"
    note "Previous copy: $(settings_show "$backup")"
    profile_prune_backups
    [ "$PF_PRUNED" -eq 0 ] ||
      note "Removed $PF_PRUNED older backup(s); the newest $PROFILE_BACKUP_KEEP are kept."
  else
    printf '  PASS  Profile created from the template: %s\n' "$(settings_show "$SETTINGS_PROFILE")"
  fi
}

profile_write_main() {
  printf 'Minecraft host preflight: writing the detected rows of %s\n' "$(settings_show "$SETTINGS_PROFILE")"
  printf 'No Mac setting is changed.\n\n'
  detect_platform
  case "$PF_PLATFORM" in
    apple-silicon | rosetta) ;;
    *) profile_write_error "this is not an Apple Silicon Mac"; return 1 ;;
  esac
  detect_all
  profile_write || return 1
  detect_profile_role
  case "$PF_ROLE" in
    development | host) ;;
    *)
      printf '  WARN  The Mac role is not set to development or host\n'
      note "Enter it in the 'Mac role' row of site-profile.md."
      ;;
  esac
}

# --- Main -------------------------------------------------------------------

# Everything detected about the Mac itself (after detect_platform).
detect_all() {
  detect_model
  detect_macos_version
  detect_ram
  detect_disk_free
  detect_docker_app
  detect_docker_engine
  detect_docker_autostart
  detect_firewall
  detect_power
  detect_tailscale
}

print_summary() {
  printf '\nSummary: %d passed, %d warnings, %d failed\n' \
    "$PF_PASS_COUNT" "$PF_WARN_COUNT" "$PF_FAIL_COUNT"
  if [ "$PF_FAIL_COUNT" -gt 0 ]; then
    printf 'Result: NOT READY\n'
  else
    printf 'Result: READY (review any warnings)\n'
  fi
}

finish() {
  print_summary
  [ "$PF_FAIL_COUNT" -eq 0 ]
}

usage() {
  printf 'Usage: scripts/preflight.sh [--write-profile]\n'
}

main() {
  local mode=check
  case "$#:${1:-}" in
    0:) ;;
    1:--write-profile) mode=write ;;
    1:-h | 1:--help)
      usage
      return 0
      ;;
    *)
      usage >&2
      return 2
      ;;
  esac

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  if [ "$mode" = "write" ]; then
    profile_write_main
    return
  fi

  if ! read_target_release; then
    printf 'Minecraft host preflight (read-only: nothing is changed)\n'
    section "Release"
    fail "The release could not be read: $RELEASE_FILE_REL is missing or is not a version such as 0.0.2"
    note "Restore $RELEASE_FILE_REL from Git."
    finish
    return
  fi
  printf 'Minecraft host preflight, release %s (read-only: nothing is changed)\n' "$PF_TARGET_RELEASE"

  section "Hardware and macOS"
  detect_platform
  if ! check_platform; then
    finish
    return
  fi
  detect_all
  detect_profile_role
  check_model
  check_macos_version
  check_ram
  check_disk

  section "Docker"
  check_docker_engine
  check_docker_autostart

  section "Network and power"
  check_firewall
  check_power
  check_tailscale

  section "Version pins"
  check_pins

  section "Settings (.env)"
  check_env

  section "Site profile"
  check_profile

  finish
}

# Run only when executed, so tests and later steps can source the functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi

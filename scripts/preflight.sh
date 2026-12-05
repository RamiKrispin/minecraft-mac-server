#!/bin/bash
# Host readiness preflight for Apple Silicon Macs.
#
# READ-ONLY: this script changes nothing on the Mac. No sudo, no settings
# writes, no apps started or opened, no images pulled, no containers run.
# Its only writes are short-lived temporary files, removed before it exits.
#
# Never print or collect serial numbers, hardware UUIDs, usernames, home
# paths, or IP addresses. Raw tool errors can contain them, so they are
# classified here and never echoed.
#
# Layout:
#   detect_*  set PF_* variables and print nothing.
#   check_*   judge those variables and print PASS / WARN / FAIL lines.
#
# Exit code: 0 when nothing failed (warnings allowed), 1 on any FAIL.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

# --- Thresholds and system locations ----------------------------------------

MIN_RAM_GIB=16        # docs/02: 16 GB recommended. Below this: WARN.
MIN_DISK_FREE_GB=20   # docs/02: at least 20 GB free SSD space. Below this: FAIL.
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

cleanup() {
  if [ -n "$PF_CHILD_PID" ]; then
    kill -KILL "$PF_CHILD_PID" 2>/dev/null
    PF_CHILD_PID=""
  fi
  if [ -n "$PF_TMP" ]; then
    rm -rf "$PF_TMP"
    PF_TMP=""
  fi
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
  if [ -z "$PF_TMP" ]; then
    PF_TMP=$(mktemp -d "${TMPDIR:-/tmp}/preflight.XXXXXX" 2>/dev/null) || {
      PF_TMP=""
      return 125
    }
  fi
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

check_power() {
  case "$PF_AC_SLEEP_MIN" in
    unknown) warn "Sleep on AC power: unknown" ;;
    0) pass "Sleep on AC power: never" ;;
    *) warn "Sleep on AC power: after $PF_AC_SLEEP_MIN min (a host Mac must stay awake while hosting)" ;;
  esac
  case "$PF_AUTORESTART" in
    1) pass "Restart after power failure: on" ;;
    0) warn "Restart after power failure: off (expected on for a host Mac, ADR-006)" ;;
    not-reported)
      warn "Restart after power failure: not reported by pmset on this Mac (ADR-006)"
      ;;
    *) warn "Restart after power failure: unknown" ;;
  esac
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
    off) warn "Docker Desktop start at sign-in: off (expected on for a host Mac, ADR-002)" ;;
    *)
      warn "Docker Desktop start at sign-in: unknown, $PF_DOCKER_AUTOSTART_REASON"
      note "Check in Docker Desktop: Settings > General > Start Docker Desktop when you sign in."
      ;;
  esac
}

# --- Main -------------------------------------------------------------------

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

main() {
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  printf 'Minecraft host preflight (read-only: no settings are changed)\n'

  section "Hardware and macOS"
  detect_platform
  if ! check_platform; then
    finish
    return
  fi
  detect_model
  check_model
  detect_macos_version
  check_macos_version
  detect_ram
  check_ram
  detect_disk_free
  check_disk

  section "Docker"
  detect_docker_app
  detect_docker_engine
  check_docker_engine
  detect_docker_autostart
  check_docker_autostart

  section "Network and power"
  detect_firewall
  check_firewall
  detect_power
  check_power
  detect_tailscale
  check_tailscale

  finish
}

# Run only when executed, so tests and later steps can source the functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi

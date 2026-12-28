#!/bin/bash
# Tests for preflight (.env, backup folder, pins, power, profile) and for
# host-power, plus shellcheck on the scripts when it is installed.
#
# Everything runs in a temporary copy of the repository files, with the Mac
# detection functions replaced by fixed values. The operator's .env, profile,
# and data are never read or written, and Docker is never called. host-power
# runs against stand-in "sudo" and "pmset" commands, so no real Mac setting is
# read or changed and the real sudo never runs. The drive checks attach small
# disk images inside the temporary folder (never under /Volumes) and detach them.
#
# Each case prints PASS, FAIL, or SKIP, followed by a summary. The output is also
# saved to tmp/test-results/preflight-<time>.txt (ignored by Git). Exit code 0
# only if every case passed.
# Must run on the stock macOS /bin/bash 3.2. Needs git and an Apple Silicon Mac.

set -u
export LC_ALL=C

SOURCE_ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1

# Outer run: repeats this script and saves a copy of its output.
if [ -z "${PREFLIGHT_TEST_INNER:-}" ]; then
  RESULT_REL="tmp/test-results/preflight-$(date +%Y%m%d-%H%M%S).txt"
  if ! git -C "$SOURCE_ROOT" check-ignore -q "$RESULT_REL"; then
    echo "error: tmp/ is not ignored by Git, so no results file was written." >&2
    exit 1
  fi
  mkdir -p "$SOURCE_ROOT/tmp/test-results" || exit 1
  PREFLIGHT_TEST_INNER=1 "${BASH_SOURCE[0]}" 2>&1 | tee "$SOURCE_ROOT/$RESULT_REL"
  status=${PIPESTATUS[0]}
  printf '\nResults saved to %s\n' "$RESULT_REL"
  exit "$status"
fi

T=$(mktemp -d "${TMPDIR:-/tmp}/preflight-test.XXXXXX") || exit 1
T=$(CDPATH='' cd "$T" && pwd -P) || exit 1
MOUNTS="$T/volumes"                # stands in for /Volumes
cleanup() {
  local m
  for m in "$MOUNTS"/*; do
    [ -d "$m" ] && is_mounted "$m" && hdiutil detach "$m" -force >/dev/null 2>&1
  done
  # Never delete through a drive that is still attached.
  for m in "$MOUNTS"/*; do
    [ -d "$m" ] && is_mounted "$m" && { echo "warning: a test disk image is still attached" >&2; return; }
  done
  rm -rf "$T"
}
is_mounted() { [ "$(stat -f %d "$1")" != "$(stat -f %d "$MOUNTS")" ]; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
REPO="$T/repo"
# The default settings folder of the test user, whose home is $T/home.
SET="$T/home/.config/minecraft-mac-server"
PROFILE="$SET/site-profile.md"
SECRET=test-only-sentinel-value
PASSED=0          # assertions
FAILED=0
CASES_PASSED=0
CASES_FAILED=0
CASES_SKIPPED=0
CASE_LAST=""
CASE_BAD=0
NAME=""
OUT=""
RC=0

cat >"$T/stubs.sh" <<'EOF'
detect_platform() { PF_OS=Darwin; PF_ARCH=arm64; PF_PLATFORM=apple-silicon; }
detect_model() { PF_MODEL_NAME=${STUB_MODEL:-Test Mac}; PF_MODEL_ID=Test1,1; PF_CHIP="Apple Test"; }
detect_macos_version() { PF_MACOS_VERSION=${STUB_MACOS:-15.0}; }
detect_ram() { PF_RAM_GIB=${STUB_RAM_GIB:-16}; PF_RAM_BYTES=$((PF_RAM_GIB * 1073741824)); }
detect_disk_free() { PF_DISK_FREE_GB=${STUB_DISK_GB:-100}; PF_DISK_FREE_BYTES=$((PF_DISK_FREE_GB * 1000000000)); }
detect_docker_app() { PF_DOCKER_APP=installed; }
detect_docker_engine() {
  PF_DOCKER_ENGINE=ready; PF_DOCKER_SERVER_VERSION=1.0; PF_DOCKER_OSTYPE=linux
  PF_DOCKER_ARCH=aarch64; PF_DOCKER_PLATFORM="Docker Desktop"
  PF_DOCKER_VM_MEM_BYTES=${STUB_ENGINE_BYTES:-8319438848}
}
detect_docker_autostart() { PF_DOCKER_AUTOSTART=${STUB_AUTOSTART:-on}; PF_DOCKER_AUTOSTART_REASON="stub"; }
detect_firewall() { PF_FIREWALL=enabled; }
detect_power() { PF_AC_SLEEP_MIN=${STUB_SLEEP:-0}; PF_AUTORESTART=${STUB_AUTORESTART:-1}; }
detect_tailscale() { PF_TAILSCALE=installed; }
EOF
# The copy's destination library, with test hooks added at the end. The
# temporary folders share one volume, so "stat -f %d" reports the backup folder
# as another one unless STUB_REAL_VOLUMES=1.
cat >"$T/dest-hooks.sh" <<'EOF'
BDEST_VOLUMES_ROOT=$TEST_MOUNTS
if [ -z "${STUB_REAL_VOLUMES:-}" ]; then
  stat() {
    case "$*" in
      "-L -f %d "*/backups*) echo 2 ;;
      "-L -f %d "*) echo 1 ;;
      *) command stat "$@" ;;
    esac
  }
fi
if [ -n "${STUB_BACKUP_FREE_KIB:-}" ]; then
  bdest_free_kb() { printf '%s' "$STUB_BACKUP_FREE_KIB"; }
fi
EOF

# A fresh repository copy with a valid .env and no profile.
reset_repo() {
  rm -rf "$REPO"
  rm -rf "$T/backups" "$T/home/.config"
  mkdir -p "$REPO/scripts/lib" "$REPO/config" "$SET" "$T/tmp" "$T/backups" "$MOUNTS"
  cp "$SOURCE_ROOT/scripts/preflight.sh" "$SOURCE_ROOT/scripts/host-power.sh" "$REPO/scripts/"
  cp "$SOURCE_ROOT/scripts/lib/settings.sh" "$REPO/scripts/lib/"
  cat "$SOURCE_ROOT/scripts/lib/backup-dest.sh" "$T/dest-hooks.sh" >"$REPO/scripts/lib/backup-dest.sh"
  cp "$SOURCE_ROOT/.env.example" "$SOURCE_ROOT/.gitignore" "$SOURCE_ROOT/VERSION" "$REPO/"
  cp "$SOURCE_ROOT/config/site-profile.example.md" "$SOURCE_ROOT/config/versions.env" "$REPO/config/"
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$REPO" init -q || exit 1
  cp "$REPO/.env.example" "$SET/.env"
  chmod 600 "$SET/.env"
  set_env MINECRAFT_EULA TRUE
  set_env MC_BACKUP_DIR "$T/backups"
}

# set_release X.Y.Z: the release this copy is validated for.
set_release() { printf '%s\n' "$1" >"$REPO/VERSION"; }

# drop_env_key KEY: removes the setting and its annotation from .env.example
# and .env, as if the release no longer listed it.
drop_env_key() {
  local f
  for f in "$REPO/.env.example" "$SET/.env"; do
    awk -v k="$1=" '
      { lines[NR] = $0 }
      END {
        for (i = 1; i <= NR; i++) {
          if (index(lines[i], k) == 1) { skip[i] = 1; if (lines[i - 1] ~ /^# @(required|optional)/) skip[i - 1] = 1 }
        }
        for (i = 1; i <= NR; i++) if (!skip[i]) print lines[i]
      }' "$f" >"$T/env.new" && cp "$T/env.new" "$f"
  done
}

# set_env KEY VALUE
set_env() {
  awk -v k="$1" -v v="$2" 'index($0, k "=") == 1 { print k "=" v; next } { print }' \
    "$SET/.env" >"$T/env.new" && cp "$T/env.new" "$SET/.env"
}

remove_env() { grep -v "^$1=" "$SET/.env" >"$T/env.new"; cp "$T/env.new" "$SET/.env"; }

# replace_row LABEL VALUE (raw cell text, without "|" or "&")
replace_row() {
  sed "s|^\| $1 \|.*|\| $1 \| $2 \||" "$PROFILE" >"$T/profile.new" && cp "$T/profile.new" "$PROFILE"
}

# preflight [NAME=VALUE...] [-- ARG...]: sets OUT and RC.
preflight() {
  local vars=""
  : >"$T/vars"
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    printf 'export %s=%q\n' "${1%%=*}" "${1#*=}" >>"$T/vars"
    shift
  done
  [ $# -eq 0 ] || shift
  OUT=$(env -i PATH="$PATH" HOME="$T/home" TMPDIR="$T/tmp" TEST_MOUNTS="$MOUNTS" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    /bin/bash -c '. "$1/vars"; . "$0/scripts/preflight.sh"; . "$1/stubs.sh"; shift; main "$@"' \
    "$REPO" "$T" "$@" 2>&1)
  RC=$?
  case "$OUT" in
    *"$SECRET"*) bad "the password appeared in the output" ;;
    *"$T"*) bad "a local path appeared in the output" ;;
  esac
}

# Prints the result line of the case that just ended.
flush_case() {
  [ -n "$CASE_LAST" ] || return 0
  if [ "$CASE_BAD" -eq 0 ]; then
    CASES_PASSED=$((CASES_PASSED + 1))
    printf '  PASS  %s\n' "$CASE_LAST"
  else
    CASES_FAILED=$((CASES_FAILED + 1))
  fi
}

start_case() {
  [ "$NAME" = "$CASE_LAST" ] && return 0
  flush_case
  CASE_LAST=$NAME
  CASE_BAD=0
}

ok() { start_case; PASSED=$((PASSED + 1)); }
bad() {
  start_case
  [ "$CASE_BAD" -eq 1 ] || printf '  FAIL  %s\n' "$NAME"
  CASE_BAD=1
  FAILED=$((FAILED + 1))
  printf '    problem: %s\n' "$1"
  printf '%s\n' "$OUT" | sed 's/^/    | /'
}

# skip NAME REASON
skip() {
  flush_case
  CASE_LAST=""
  CASES_SKIPPED=$((CASES_SKIPPED + 1))
  printf '  SKIP  %s\n    %s\n' "$1" "$2"
}

# expect EXIT-CODE [TEXT]
expect() {
  if [ "$RC" -ne "$1" ]; then
    bad "exit $RC, expected $1"
  elif [ -n "${2:-}" ] && ! printf '%s\n' "$OUT" | grep -qF -- "$2"; then
    bad "output lacks: $2"
  else
    ok
  fi
}

lacks() {
  if printf '%s\n' "$OUT" | grep -qF -- "$1"; then bad "output contains: $1"; else ok; fi
}

check() { if "$@"; then ok; else bad "assertion failed: $*"; fi; }

# env_case NAME EXIT TEXT KEY VALUE: one changed setting on a good setup.
env_case() {
  NAME=$1
  ready
  set_env "$4" "$5"
  preflight
  expect "$2" "$3"
}

# A fresh copy that passes: valid .env and a development profile.
ready() {
  reset_repo
  preflight -- --write-profile
  replace_row "Mac role" development
}

NAME="valid setup"
ready
preflight
RELEASE=$(head -1 "$SOURCE_ROOT/VERSION")
expect 0 "Required settings for release $RELEASE: all 6 present"
expect 0 "Minecraft host preflight, release $RELEASE"

NAME="missing .env"
ready
rm "$SET/.env"
preflight
expect 1 ".env not found"

NAME="required setting removed"
ready
remove_env MC_HEAP_SIZE
preflight
expect 1 "Required setting MC_HEAP_SIZE is missing"

env_case "required setting empty" 1 "Required setting MC_HEAP_SIZE is empty" MC_HEAP_SIZE ""
env_case "quoted value" 1 "MC_HEAP_SIZE has an invalid format" MC_HEAP_SIZE '"4G"'
env_case "bad size" 1 "DOCKER_VM_MEMORY has an invalid format" DOCKER_VM_MEMORY 8GB
env_case "heap over RAM" 1 "is too large for this Mac" MC_HEAP_SIZE 64G
env_case "VM over RAM" 1 "leaves less than" DOCKER_VM_MEMORY 14G
env_case "heap over VM" 1 "does not fit in DOCKER_VM_MEMORY" MC_HEAP_SIZE 7G
# The stub engine reports 7934 MiB. The largest heap that fits is 6347M
# (6347 + overhead 1586 = 7933), and there is no tolerance above that.
env_case "largest heap for the engine" 0 "fits the running Docker engine" MC_HEAP_SIZE 6347M
env_case "heap one MiB too large for the engine" 1 "does not fit in the running Docker engine" MC_HEAP_SIZE 6348M
env_case "engine failure names the largest heap" 1 "at most 6347M" MC_HEAP_SIZE 6400M

NAME="engine smaller than the heap"
ready
preflight STUB_ENGINE_BYTES=4000000000
expect 1 "does not fit in the running Docker engine"

env_case "IPv4 wildcard" 1 "wildcard address" MC_BIND_ADDRESS 0.0.0.0
env_case "IPv6 wildcard" 1 "wildcard address" MC_BIND_ADDRESS ::
env_case "LAN address" 1 "is not 127.0.0.1" MC_BIND_ADDRESS 192.0.2.10
lacks 192.0.2.10
env_case "loopback look-alike" 1 "is not 127.0.0.1" MC_BIND_ADDRESS 127.example.test
env_case "127.0.0.2 is not accepted" 1 "is not 127.0.0.1" MC_BIND_ADDRESS 127.0.0.2
env_case "IPv6 loopback is not accepted" 1 "is not 127.0.0.1" MC_BIND_ADDRESS ::1
env_case "localhost is not accepted" 1 "is not 127.0.0.1" MC_BIND_ADDRESS localhost
env_case "127.0.0.1 is accepted" 0 "loopback (127.0.0.1)" MC_BIND_ADDRESS 127.0.0.1

NAME="LAN address is refused in 0.1.0"
ready
set_release 0.1.0
set_env MC_BIND_ADDRESS 192.0.2.10
preflight
expect 1 "is not 127.0.0.1"

NAME="LAN address warns from 0.2.0"
ready
set_release 0.2.0
set_env MC_BIND_ADDRESS 192.0.2.10
preflight
expect 0 "WARN  MC_BIND_ADDRESS: not loopback"

NAME="127.0.0.2 still fails from 0.2.0"
set_env MC_BIND_ADDRESS 127.0.0.2
preflight
expect 1 "is not 127.0.0.1"

env_case "data dir without ./" 1 "must start with" MC_DATA_DIR runtime/data
env_case "data dir with .." 1 "must not contain '..'" MC_DATA_DIR ./runtime/../config
env_case "data dir outside runtime" 1 "not in a folder under ./runtime/" MC_DATA_DIR ./config/world
env_case "data dir is the repository" 1 "not in a folder under ./runtime/" MC_DATA_DIR "$T/repo/./"
env_case "data dir contains the repository" 1 "contains the repository" MC_DATA_DIR "$T"
env_case "data dir outside the repository" 0 "outside the repository" MC_DATA_DIR "$T/home/world data"

# After a move away from this Mac a marker file is there. A move back needs
# preflight to pass with it.
(. "$SOURCE_ROOT/scripts/server.sh" && ws_write_marker "$T/home/marked" "$(ws_new_attempt)" "$(ws_new_world_id)") || exit 1
env_case "data dir is the marker of a move" 0 "outside the repository" MC_DATA_DIR "$T/home/marked"
NAME="data dir is the marker of a move, in the repository"
ready
mkdir -p "$REPO/runtime" && cp "$T/home/marked" "$REPO/runtime/marked"
set_env MC_DATA_DIR ./runtime/marked
preflight
expect 0 "inside the repository under ./runtime/"
env_case "data dir below the marker of a move" 1 "a file is in the way" MC_DATA_DIR "$T/home/marked/world"
printf 'not a marker\n' >"$T/home/marked"
env_case "data dir is another file" 1 "a file is in the way" MC_DATA_DIR "$T/home/marked"
rm -f "$T/home/marked"

NAME="data dir not ignored by Git"
ready
grep -v '^runtime/$' "$REPO/.gitignore" | grep -v '^data/$' >"$T/gi" && cp "$T/gi" "$REPO/.gitignore"
preflight
expect 1 "Git would not ignore it"

NAME="data dir symlink back into the repository"
ready
ln -s "$REPO/config" "$T/home/link"
set_env MC_DATA_DIR "$T/home/link/world"
preflight
expect 1 "not in a folder under ./runtime/"
rm "$T/home/link"

# --- Backup folder (MC_BACKUP_DIR, required from 0.0.3) -----------------------

NAME="backup folder: required from 0.0.3"
ready
set_env MC_BACKUP_DIR ""
preflight
expect 1 "Required setting MC_BACKUP_DIR is empty in .env (required from 0.0.3)"

NAME="backup folder: not required in 0.0.2"
set_release 0.0.2
preflight
expect 0 "Required settings for release 0.0.2: all 5 present"

NAME="backup folder: a good folder passes and nothing is left in it"
ready
preflight
expect 0 "PASS  MC_BACKUP_DIR exists and can be written to"
expect 0 "PASS  Backups go to a different disk volume than the world"
expect 0 "no backup or world to compare with yet"
check [ -z "$(ls -A "$T/backups")" ]

NAME="backup folder: ./runtime/backups works on a development Mac, with a warning"
ready
set_env MC_BACKUP_DIR ./runtime/backups
mkdir -p "$REPO/runtime/backups"
preflight STUB_REAL_VOLUMES=1
expect 0 "WARN  Backups are on the same disk as the world"

NAME="backup folder: the same volume fails on a host Mac"
replace_row "Mac role" host
preflight STUB_REAL_VOLUMES=1
expect 1 "FAIL  Backups are on the same disk as the world"

NAME="backup folder: a missing ./runtime/backups fails and is not created"
ready
set_env MC_BACKUP_DIR ./runtime/backups
preflight
expect 1 "FAIL  The MC_BACKUP_DIR folder does not exist"
expect 1 "mkdir -p ./runtime/backups"
check [ ! -e "$REPO/runtime/backups" ]

env_case "backup folder: a missing folder fails" 1 "The MC_BACKUP_DIR folder does not exist" MC_BACKUP_DIR "$T/home/none"
env_case "backup folder: without ./" 1 "MC_BACKUP_DIR must start with" MC_BACKUP_DIR runtime/backups
env_case "backup folder: with .." 1 "MC_BACKUP_DIR must not contain '..'" MC_BACKUP_DIR ./runtime/../backups
NAME="backup folder: in the repository outside runtime"
ready
mkdir "$REPO/backups"
set_env MC_BACKUP_DIR ./backups
preflight
expect 1 "MC_BACKUP_DIR is inside the repository but not"
NAME="backup folder: contains the data folder"
ready
mkdir -p "$REPO/runtime/data"
set_env MC_BACKUP_DIR ./runtime
preflight
expect 1 "FAIL  MC_BACKUP_DIR contains the data folder"

NAME="backup folder: a file in its place fails"
ready
rm -rf "$T/backups"
: >"$T/backups"
preflight
expect 1 "MC_BACKUP_DIR is a file, not a folder"
rm -f "$T/backups"

NAME="backup folder: inside the data folder fails"
ready
mkdir -p "$REPO/runtime/data/backups"
set_env MC_BACKUP_DIR ./runtime/data/backups
preflight
expect 1 "FAIL  MC_BACKUP_DIR is inside the data folder"

NAME="backup folder: the data folder itself, through a link, fails"
ln -s "$REPO/runtime/data" "$T/home/data-link"
set_env MC_BACKUP_DIR "$T/home/data-link"
preflight
expect 1 "FAIL  MC_BACKUP_DIR is inside the data folder"
rm "$T/home/data-link"

NAME="backup folder: read-only fails"
ready
chmod 500 "$T/backups"
preflight
expect 1 "FAIL  MC_BACKUP_DIR cannot be written to"
chmod 700 "$T/backups"

NAME="backup folder: a bad data folder is reported once"
ready
set_env MC_DATA_DIR runtime/data
preflight
expect 1 "1 failed"

NAME="backup folder: not ignored by Git fails"
ready
grep -Ev '^(runtime|backups)/$' "$REPO/.gitignore" >"$T/gi" && cp "$T/gi" "$REPO/.gitignore"
mkdir -p "$REPO/runtime/backups"
set_env MC_DATA_DIR "$T/home/world data"
set_env MC_BACKUP_DIR ./runtime/backups
preflight
expect 1 "FAIL  MC_BACKUP_DIR is inside the repository and Git would not ignore it"

NAME="backup folder: the shared checks are missing"
ready
rm "$REPO/scripts/lib/backup-dest.sh"
preflight
expect 1 "FAIL  MC_BACKUP_DIR: not checked"

# Free space: 3 times the last backup, or 3 times the world before the first.
NAME="backup folder: too little space for 3 times the world"
ready
mkdir -p "$REPO/runtime/data/world"
dd if=/dev/zero of="$REPO/runtime/data/world/level.dat" bs=1024 count=1024 2>/dev/null
preflight STUB_BACKUP_FREE_KIB=3000
expect 1 "3 times the world"
NAME="backup folder: enough space for 3 times the world"
preflight STUB_BACKUP_FREE_KIB=4000
expect 0 "3 times the world"

NAME="backup folder: the last backup decides, not older ones or other files"
dd if=/dev/zero of="$T/backups/mcms-20260101-000000-scheduled.tar.gz" bs=1024 count=5000 2>/dev/null
dd if=/dev/zero of="$T/backups/mcms-20260102-000000-scheduled.tar.gz" bs=1024 count=100 2>/dev/null
dd if=/dev/zero of="$T/backups/mcms-20260103-000000-scheduled.tar.gz.partial" bs=1024 count=5000 2>/dev/null
dd if=/dev/zero of="$T/backups/mcms-notes.tar.gz" bs=1024 count=5000 2>/dev/null
ln -s "$T/backups/mcms-notes.tar.gz" "$T/backups/mcms-20260104-000000-scheduled.tar.gz"
preflight STUB_BACKUP_FREE_KIB=300
expect 0 "300 KiB needed, 3 times the last backup"
preflight STUB_BACKUP_FREE_KIB=299
expect 1 "299 KiB, but 300 KiB is needed (3 times the last backup)"

# A full drive is reported as unwritable or as too little space, depending on
# whether the last few bytes still fit.
matches_full() { printf '%s\n' "$OUT" | grep -qE 'FAIL  (MC_BACKUP_DIR cannot be written to|Backup free space: )'; }

# Real drives: small disk images attached under $MOUNTS.
# drive NAME SIZE [ATTACH-OPTION...]: creates and attaches an image.
drive() {
  local name=$1 size=$2
  shift 2
  [ -e "$T/$name.dmg" ] ||
    hdiutil create -size "$size" -fs HFS+ -volname "$name" "$T/$name.dmg" >/dev/null 2>&1 || return 1
  mkdir -p "$MOUNTS/$name"
  hdiutil attach "$T/$name.dmg" -nobrowse -noautoopen -owners off -mountpoint "$MOUNTS/$name" "$@" >/dev/null 2>&1
}
undrive() { hdiutil detach "$MOUNTS/$1" >/dev/null 2>&1 || hdiutil detach "$MOUNTS/$1" -force >/dev/null 2>&1; }

NAME="drive: never connected fails"
ready
set_env MC_BACKUP_DIR "$MOUNTS/NoDrive/backups"
preflight STUB_REAL_VOLUMES=1
expect 1 "FAIL  The drive or share for MC_BACKUP_DIR is not connected"

NAME="drive: an empty folder left behind by macOS fails, and nothing is written"
mkdir -p "$MOUNTS/Leftover/backups"
set_env MC_BACKUP_DIR "$MOUNTS/Leftover/backups"
preflight STUB_REAL_VOLUMES=1
expect 1 "FAIL  The drive or share for MC_BACKUP_DIR is not connected"
check [ -z "$(ls -A "$MOUNTS/Leftover/backups")" ]
set_env MC_BACKUP_DIR "$MOUNTS/Leftover"
preflight STUB_REAL_VOLUMES=1
expect 1 "FAIL  The drive or share for MC_BACKUP_DIR is not connected"

if ! drive BackupDrive 20m; then
  skip "drive: connected, read-only, full, and unplugged" "A test disk image could not be created or attached (hdiutil)."
else
  NAME="drive: a connected drive passes on a host Mac"
  mkdir "$MOUNTS/BackupDrive/backups"
  set_env MC_BACKUP_DIR "$MOUNTS/BackupDrive/backups"
  replace_row "Mac role" host
  preflight STUB_REAL_VOLUMES=1
  expect 0 "PASS  Backups go to a different disk volume than the world"

  NAME="drive: a full drive fails"
  dd if=/dev/zero of="$MOUNTS/BackupDrive/filler" bs=1048576 count=30 2>/dev/null
  dd if=/dev/zero of="$MOUNTS/BackupDrive/filler2" bs=4096 count=1000 2>/dev/null
  mkdir -p "$REPO/runtime/data/world"
  dd if=/dev/zero of="$REPO/runtime/data/world/level.dat" bs=1024 count=1024 2>/dev/null
  preflight STUB_REAL_VOLUMES=1
  expect 1 "FAIL  "
  check matches_full
  rm -f "$MOUNTS/BackupDrive/filler" "$MOUNTS/BackupDrive/filler2"
  undrive BackupDrive

  NAME="drive: unplugged fails"
  preflight STUB_REAL_VOLUMES=1
  expect 1 "FAIL  The drive or share for MC_BACKUP_DIR is not connected"

  NAME="drive: read-only fails"
  if drive BackupDrive 20m -readonly; then
    preflight STUB_REAL_VOLUMES=1
    expect 1 "FAIL  MC_BACKUP_DIR cannot be written to"
    undrive BackupDrive
  else
    bad "the disk image could not be attached read-only"
  fi
fi

env_case "EULA FALSE fails from 0.0.2" 1 "MINECRAFT_EULA is FALSE" MINECRAFT_EULA FALSE

NAME="EULA FALSE in 0.0.1"
ready
set_release 0.0.1
set_env MINECRAFT_EULA FALSE
preflight
expect 0 "FALSE (allowed"
expect 0 "release 0.0.1"
env_case "EULA junk" 1 "must be TRUE or FALSE" MINECRAFT_EULA yes

NAME="shell variable overrides .env"
ready
preflight MC_BIND_ADDRESS=0.0.0.0
expect 1 "is exported in this shell"

NAME="release comparison is numeric"
reset_repo
OUT=$(/bin/bash -c '. "$0/scripts/preflight.sh"
  version_ge 0.10.0 0.9.0 && ! version_ge 0.0.1 0.0.2 && version_ge 0.2.0 0.2.0 && echo yes' "$REPO" 2>&1)
RC=$?
expect 0 yes

NAME="missing profile: default run reports and writes nothing"
reset_repo
preflight
expect 1 "site-profile.md not found"
check [ ! -e "$PROFILE" ]
check [ ! -e "$REPO/runtime" ]

NAME="write creates the profile from the template"
preflight -- --write-profile
expect 0 "Profile created from the template"
check grep -qF '| Mac model | Test Mac (Test1,1) |' "$PROFILE"
preflight
expect 1 "the Mac role is empty"

NAME="invalid role"
replace_row "Mac role" server
preflight
expect 1 "not exactly development or host"

NAME="autostart off: warning on a development Mac"
ready
preflight STUB_AUTOSTART=off
expect 0 "WARN  Docker Desktop start at sign-in: off"

NAME="autostart off: failure on a host Mac"
replace_row "Mac role" host
preflight STUB_AUTOSTART=off
expect 1 "FAIL  Docker Desktop start at sign-in: off"

NAME="autostart unknown: warning on a host Mac"
preflight STUB_AUTOSTART=unknown
expect 0 "WARN  Docker Desktop start at sign-in: unknown"

NAME="free storage changes are not drift"
ready
preflight STUB_DISK_GB=55
expect 0 "detected rows match this Mac"

NAME="drift is reported without writing"
cp "$PROFILE" "$T/before"
preflight STUB_MACOS=16.0
expect 0 "macOS version: recorded value differs; detected: 16.0"
check cmp -s "$PROFILE" "$T/before"

NAME="write changes only detected rows and keeps a backup"
replace_row "Hosting schedule" "weekends only"
cp "$PROFILE" "$T/before"
preflight STUB_MACOS=16.0 -- --write-profile
expect 0 "Profile updated: 1 detected row(s)"
check [ "$(diff "$T/before" "$PROFILE" | grep -c '^>')" -eq 1 ]
check grep -qF '| macOS version | 16.0 |' "$PROFILE"
check cmp -s "$T/before" "$SET"/profile-backups/site-profile-*.md

NAME="unknown never replaces a known value"
cp "$PROFILE" "$T/before"
preflight STUB_MACOS=16.0 STUB_AUTOSTART=unknown -- --write-profile
expect 0 "already up to date"
check cmp -s "$PROFILE" "$T/before"

NAME="special characters stay inside their cell"
preflight 'STUB_MODEL=A|B \ & C' -- --write-profile
expect 0 "Profile updated"
check grep -qF '| Mac model | A\|B \\ & C (Test1,1) |' "$PROFILE"
preflight 'STUB_MODEL=A|B \ & C'
expect 0 "detected rows match this Mac"

# malformed NAME SED-SCRIPT
malformed() {
  NAME="malformed table: $1"
  ready
  sed "$2" "$PROFILE" >"$T/profile.new" && cp "$T/profile.new" "$PROFILE"
  cp "$PROFILE" "$T/before"
  preflight STUB_MACOS=16.0 -- --write-profile
  expect 1 "the detected table is malformed"
  check cmp -s "$PROFILE" "$T/before"
  check [ ! -e "$SET/profile-backups/.new-profile"* ]
  preflight
  expect 1 "the detected table is malformed"
}
malformed "missing row" '/^| Chip and architecture |/d'
malformed "duplicate row" '/^| Chip and architecture |/p'
malformed "extra column" 's/^| Firewall state |.*/| Firewall state | a | b |/'
malformed "unclosed row" 's/^| Firewall state |.*/| Firewall state | a/'
malformed "split table" 's/^| Firewall state |.*/&\
/'
malformed "missing heading" '/^## Detected by preflight/d'


# --- Release (one source: VERSION) -------------------------------------------

NAME="release comes from VERSION"
ready
set_release 0.0.1
preflight
expect 0 "Minecraft host preflight, release 0.0.1"

NAME="VERSION missing"
ready
rm "$REPO/VERSION"
preflight
expect 1 "The release could not be read"

NAME="VERSION not a release number"
ready
set_release 0.0
preflight
expect 1 "The release could not be read"

# --- .env permissions ---------------------------------------------------------

mode_case() { # mode_case MODE EXIT TEXT
  NAME="$1 mode 600 check: $2"
  ready
  chmod "$2" "$SET/.env"
  preflight
  expect "$3" "$4"
}
mode_case x 600 0 "readable by its owner only (mode 600)"
mode_case x 400 0 "readable by its owner only (mode 400)"
mode_case x 644 1 "can be read by other users (mode 644)"
mode_case x 640 1 "can be read by other users (mode 640)"
mode_case x 660 1 "can be read by other users (mode 660)"
mode_case x 604 1 "can be read by other users (mode 604)"

# --- Version pins -------------------------------------------------------------

NAME="pins: none overridden"
ready
preflight
expect 0 "PASS  Version pins: 4 pins"

NAME="pin overridden in the shell"
preflight PAPER_BUILD=1
expect 1 "FAIL  Version pin PAPER_BUILD is set in your shell"
lacks "=1"

NAME="pin overridden in .env"
ready
printf 'MINECRAFT_VERSION=1.0\n' >>"$SET/.env"
preflight
expect 1 "FAIL  Version pin MINECRAFT_VERSION is set in .env"

NAME="pin overridden in .env with export and spaces"
ready
printf '  export JAVA_MAJOR = 21\n' >>"$SET/.env"
preflight
expect 1 "Version pin JAVA_MAJOR is set in .env"

NAME="pin overridden in the image setting"
ready
printf 'MINECRAFT_IMAGE:other\n' >>"$SET/.env"
preflight
expect 1 "Version pin MINECRAFT_IMAGE is set in .env"

NAME="a similar name is not an override"
ready
printf 'PAPER_BUILD_NOTE=x\n' >>"$SET/.env"
preflight
expect 0 "none overridden"

NAME="pins file missing"
ready
rm "$REPO/config/versions.env"
preflight
expect 1 "config/versions.env is missing or unreadable"

# --- RCON password (decision 1): not required, warned about -------------------

NAME="an old RCON password in .env is a warning and is never shown"
ready
printf 'RCON_PASSWORD=%s\n' "$SECRET" >>"$SET/.env"
preflight
expect 0 "WARN  RCON_PASSWORD is still set in .env"
expect 0 "Delete the line from .env"

NAME="a blank RCON_PASSWORD line is not reported"
ready
preflight
lacks "RCON_PASSWORD is still set"
lacks "Required setting RCON_PASSWORD"

NAME="release without the RCON_PASSWORD key"
ready
drop_env_key RCON_PASSWORD
check [ -z "$(grep -l "^RCON_PASSWORD=" "$REPO/.env.example" "$SET/.env")" ]
preflight
expect 0 "all 6 present"
lacks "RCON"

NAME="an RCON password in the shell is not a conflict"
ready
preflight RCON_PASSWORD=from-the-shell
expect 0
lacks "from-the-shell"

# --- Power settings by role (2.5) ----------------------------------------------

NAME="development Mac: sleep after 1 minute is a warning"
ready
preflight STUB_SLEEP=1
expect 0 "WARN  Sleep on AC power: after 1 min"
lacks "make host-power"

NAME="development Mac: autorestart off is a warning"
preflight STUB_AUTORESTART=0
expect 0 "WARN  Restart after power failure: off"

NAME="development Mac: autorestart not reported is a warning"
preflight STUB_AUTORESTART=not-reported
expect 0 "WARN  Restart after power failure: not reported"

NAME="host Mac: correct settings pass"
replace_row "Mac role" host
preflight
expect 0 "PASS  Sleep on AC power: never"
expect 0 "PASS  Restart after power failure: on"

NAME="host Mac: sleep after 1 minute fails and names make host-power"
preflight STUB_SLEEP=1
expect 1 "FAIL  Sleep on AC power: after 1 min"
expect 1 "make host-power"

NAME="host Mac: autorestart off fails"
preflight STUB_AUTORESTART=0
expect 1 "FAIL  Restart after power failure: off"

NAME="host Mac: autorestart not reported fails"
preflight STUB_AUTORESTART=not-reported
expect 1 "FAIL  Restart after power failure: not reported"
expect 1 "MacBook"

NAME="host Mac: autorestart unknown is a warning"
preflight STUB_AUTORESTART=unknown
expect 0 "WARN  Restart after power failure: unknown"

NAME="host Mac: sleep unknown is a warning"
preflight STUB_SLEEP=unknown
expect 0 "WARN  Sleep on AC power: unknown"

# --- Profile backups: at most 10 (1.3) ------------------------------------------

backup_dir="$SET/profile-backups"
# Regular files only: a symbolic link is never counted or removed.
count_backups() { find "$backup_dir" -maxdepth 1 -type f -name 'site-profile-*.md' | grep -Ec '/site-profile-[0-9]{8}-[0-9]{6}-[0-9]+\.md$'; }

NAME="profile backups: the oldest are removed beyond 10"
ready
preflight STUB_MACOS=15.1 -- --write-profile
mkdir -p "$backup_dir"
for n in 01 02 03 04 05 06 07 08 09 10 11 12; do
  printf 'old %s\n' "$n" >"$backup_dir/site-profile-2001${n}01-000000-1.md"
done
printf 'keep me\n' >"$backup_dir/site-profile-notes.md"
printf 'keep me\n' >"$backup_dir/site-profile-20010101-000000-1.md.keep"
printf 'keep me\n' >"$backup_dir/README.txt"
printf 'target\n' >"$T/outside.md"
ln -s "$T/outside.md" "$backup_dir/site-profile-20000101-000000-5.md"
preflight STUB_MACOS=15.2 -- --write-profile
expect 0 "Removed 4 older backup(s); the newest 10 are kept."
check [ "$(count_backups)" -eq 10 ]
check [ ! -e "$backup_dir/site-profile-20010101-000000-1.md" ]
check [ ! -e "$backup_dir/site-profile-20010301-000000-1.md" ]
check [ -e "$backup_dir/site-profile-20010501-000000-1.md" ]
check [ -e "$backup_dir/site-profile-20011201-000000-1.md" ]
check [ -e "$backup_dir/site-profile-notes.md" ]
check [ -e "$backup_dir/site-profile-20010101-000000-1.md.keep" ]
check [ -e "$backup_dir/README.txt" ]
check [ -L "$backup_dir/site-profile-20000101-000000-5.md" ]
check [ -f "$T/outside.md" ]
check grep -q 'old 12' "$backup_dir/site-profile-20011201-000000-1.md"

NAME="profile backups: nothing removed at 10 or fewer"
ready
preflight STUB_MACOS=15.1 -- --write-profile
mkdir -p "$backup_dir"
for n in 01 02 03 04 05 06 07 08; do
  printf 'old\n' >"$backup_dir/site-profile-2001${n}01-000000-1.md"
done
preflight STUB_MACOS=15.2 -- --write-profile
expect 0 "Profile updated"
lacks "Removed"
check [ "$(count_backups)" -eq 10 ]

NAME="unknown option"
preflight -- --nope
expect 2 "Usage"

# --- host-power (6.1) ------------------------------------------------------------
# Runs scripts/host-power.sh against stand-in "pmset" and "sudo" commands in
# $T/bin, which come first in PATH. The stand-in pmset keeps its AC settings in
# files under $T/pm; the stand-in sudo logs each call and then runs the command
# it was given (the stand-in pmset). The real sudo and pmset never run.

mkdir -p "$T/bin" "$T/pm"
cat >"$T/bin/pmset" <<'STUB'
#!/bin/bash
# Stand-in: "pmset -g custom", "pmset -c sleep N", "pmset -c autorestart N".
case "$*" in
  "-g custom")
    echo "Battery Power:"; echo " sleep                1"
    echo "AC Power:"; echo " sleep                $(cat "$PM_DIR/sleep")"
    [ "$(cat "$PM_DIR/autorestart")" = none ] || echo " autorestart          $(cat "$PM_DIR/autorestart")"
    ;;
  "-c sleep "[0-9]*) printf '%s\n' "$3" >"$PM_DIR/sleep" ;;
  "-c autorestart "[01])
    [ "${PM_IGNORE_AUTORESTART:-0}" = 1 ] || printf '%s\n' "$3" >"$PM_DIR/autorestart"
    ;;
  *) echo "unexpected pmset call: $*" >&2; exit 64 ;;
esac
STUB
cat >"$T/bin/sudo" <<'STUB'
#!/bin/bash
printf 'sudo %s\n' "$*" >>"$PM_DIR/sudo.log"
[ "${SUDO_FAIL:-0}" != 1 ] || exit 1
exec "$@"
STUB
chmod +x "$T/bin/pmset" "$T/bin/sudo"

# power SLEEP AUTORESTART: the stand-in Mac's AC settings ("none": not reported).
power() { printf '%s\n' "$1" >"$T/pm/sleep"; printf '%s\n' "$2" >"$T/pm/autorestart"; : >"$T/pm/sudo.log"; }

# hostpower [NAME=VALUE...] [-- ARG...]: sets OUT and RC.
hostpower() {
  local vars=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do vars+=("$1"); shift; done
  [ $# -eq 0 ] || shift
  OUT=$(env -i PATH="$T/bin:$PATH" HOME="$T/home" TMPDIR="$T/tmp" PM_DIR="$T/pm" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 ${vars[@]+"${vars[@]}"} \
    /bin/bash "$REPO/scripts/host-power.sh" "$@" 2>&1)
  RC=$?
  case "$OUT" in *"$T"*) bad "a local path appeared in the output" ;; esac
}

sudo_calls() { grep -c . "$T/pm/sudo.log"; }

NAME="host-power: refuses on a development Mac"
ready
power 1 none
hostpower
expect 1 "this is a development Mac"
check [ "$(sudo_calls)" -eq 0 ]
check [ "$(cat "$T/pm/sleep")" = 1 ]

NAME="host-power: dry run on a development Mac also refuses"
hostpower -- --dry-run
expect 1 "this is a development Mac"

NAME="host-power: refuses without a profile"
reset_repo
hostpower
expect 1 "Mac role is unknown"
check [ "$(sudo_calls)" -eq 0 ]

NAME="host-power: refuses with an invalid role"
ready
replace_row "Mac role" server
hostpower
expect 1 "not exactly development or host"

NAME="host-power: dry run shows the change and runs nothing"
ready
replace_row "Mac role" host
power 1 0
hostpower -- --dry-run
expect 0 "after 1 min"
expect 0 "sudo pmset -c sleep 0"
expect 0 "sudo pmset -c autorestart 1"
expect 0 "Dry run: nothing was changed"
check [ "$(sudo_calls)" -eq 0 ]
check [ "$(cat "$T/pm/sleep")" = 1 ]
check [ "$(cat "$T/pm/autorestart")" = 0 ]

NAME="host-power: applies both settings, reads them back, shows how to undo"
hostpower
expect 0 "PASS  Sleep on AC power: never"
expect 0 "PASS  Restart after power failure: on"
expect 0 "sudo pmset -c sleep 1"
expect 0 "sudo pmset -c autorestart 0"
check [ "$(cat "$T/pm/sleep")" = 0 ]
check [ "$(cat "$T/pm/autorestart")" = 1 ]
check [ "$(sudo_calls)" -eq 2 ]
check grep -qx 'sudo pmset -c sleep 0' "$T/pm/sudo.log"
check grep -qx 'sudo pmset -c autorestart 1' "$T/pm/sudo.log"

NAME="host-power: nothing to do when already set"
: >"$T/pm/sudo.log"
hostpower
expect 0 "Nothing to change"
check [ "$(sudo_calls)" -eq 0 ]

NAME="host-power: changes only what is wrong"
power 0 0
hostpower
expect 0 "PASS  Restart after power failure: on"
check [ "$(sudo_calls)" -eq 1 ]
check grep -qx 'sudo pmset -c autorestart 1' "$T/pm/sudo.log"

NAME="host-power: a refused password stops the change"
power 1 0
hostpower SUDO_FAIL=1
expect 1 'did not succeed'
check [ "$(cat "$T/pm/sleep")" = 1 ]
check [ "$(sudo_calls)" -eq 1 ]

NAME="host-power: fails when autorestart is still not reported"
power 0 none
hostpower PM_IGNORE_AUTORESTART=1
expect 1 "FAIL  Restart after power failure: not reported"
expect 1 "cannot be a host"

NAME="host-power: unknown option"
hostpower -- --apply
expect 2 "Usage"

NAME="make host-power passes DRY_RUN as --dry-run"
OUT=$(cd "$SOURCE_ROOT" && make -n host-power DRY_RUN=1 2>&1)
RC=$?
expect 0 "./scripts/host-power.sh --dry-run"
OUT=$(cd "$SOURCE_ROOT" && make -n host-power 2>&1)
RC=$?
lacks "--dry-run"

# --- Script lint ---------------------------------------------------------------

if command -v shellcheck >/dev/null 2>&1; then
  NAME="shellcheck: no errors in scripts/"
  OUT=$(cd "$SOURCE_ROOT" && find scripts -name '*.sh' -exec shellcheck -x -S error {} + 2>&1)
  RC=$?
  expect 0
else
  skip "shellcheck" "Not installed. To add this check: brew install shellcheck"
fi

flush_case
printf '\nSummary: %d cases passed, %d failed, %d skipped (%d checks, %d failed)\n' \
  "$CASES_PASSED" "$CASES_FAILED" "$CASES_SKIPPED" "$((PASSED + FAILED))" "$FAILED"
if [ "$FAILED" -eq 0 ] && [ "$CASES_FAILED" -eq 0 ]; then
  printf 'Result: PASS\n'
else
  printf 'Result: FAIL\n'
  exit 1
fi

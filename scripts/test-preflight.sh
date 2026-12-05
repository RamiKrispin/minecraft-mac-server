#!/bin/bash
# Tests for preflight's .env validation and site profile handling.
#
# Everything runs in a temporary copy of the repository files, with the Mac
# detection functions replaced by fixed values. The operator's .env, profile,
# and data are never read or written, and Docker is never called.
# Must run on the stock macOS /bin/bash 3.2. Needs git.

set -u
export LC_ALL=C

SOURCE_ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
T=$(mktemp -d "${TMPDIR:-/tmp}/preflight-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
REPO="$T/repo"
PROFILE="$REPO/config/site-profile.md"
SECRET=test-only-sentinel-value
PASSED=0
FAILED=0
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
detect_power() { PF_AC_SLEEP_MIN=0; PF_AUTORESTART=1; }
detect_tailscale() { PF_TAILSCALE=installed; }
EOF

# A fresh repository copy with a valid .env and no profile.
reset_repo() {
  rm -rf "$REPO"
  mkdir -p "$REPO/scripts" "$REPO/config" "$T/home" "$T/tmp"
  cp "$SOURCE_ROOT/scripts/preflight.sh" "$REPO/scripts/"
  cp "$SOURCE_ROOT/.env.example" "$SOURCE_ROOT/.gitignore" "$REPO/"
  cp "$SOURCE_ROOT/config/site-profile.example.md" "$REPO/config/"
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$REPO" init -q || exit 1
  cp "$REPO/.env.example" "$REPO/.env"
  set_env RCON_PASSWORD "$SECRET"
}

# set_env KEY VALUE
set_env() {
  awk -v k="$1" -v v="$2" 'index($0, k "=") == 1 { print k "=" v; next } { print }' \
    "$REPO/.env" >"$T/env.new" && cp "$T/env.new" "$REPO/.env"
}

remove_env() { grep -v "^$1=" "$REPO/.env" >"$T/env.new"; cp "$T/env.new" "$REPO/.env"; }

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
  OUT=$(env -i PATH="$PATH" HOME="$T/home" TMPDIR="$T/tmp" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    /bin/bash -c '. "$1/vars"; . "$0/scripts/preflight.sh"; . "$1/stubs.sh"; shift; main "$@"' \
    "$REPO" "$T" "$@" 2>&1)
  RC=$?
  case "$OUT" in
    *"$SECRET"*) bad "the password appeared in the output" ;;
    *"$T"*) bad "a local path appeared in the output" ;;
  esac
}

ok() { PASSED=$((PASSED + 1)); }
bad() {
  FAILED=$((FAILED + 1))
  printf 'FAIL: %s: %s\n' "$NAME" "$1"
  printf '%s\n' "$OUT" | sed 's/^/    | /'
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
expect 0 "Required settings for release 0.0.1: all 6 present"

NAME="missing .env"
ready
rm "$REPO/.env"
preflight
expect 1 ".env not found"

NAME="required setting removed"
ready
remove_env MC_HEAP_SIZE
preflight
expect 1 "Required setting MC_HEAP_SIZE is missing"

env_case "required setting empty" 1 "Required setting RCON_PASSWORD is empty" RCON_PASSWORD ""
env_case "quoted value" 1 "MC_HEAP_SIZE has an invalid format" MC_HEAP_SIZE '"4G"'
env_case "bad size" 1 "DOCKER_VM_MEMORY has an invalid format" DOCKER_VM_MEMORY 8GB
env_case "heap over RAM" 1 "is too large for this Mac" MC_HEAP_SIZE 64G
env_case "VM over RAM" 1 "leaves less than" DOCKER_VM_MEMORY 14G
env_case "heap over VM" 1 "does not fit in DOCKER_VM_MEMORY" MC_HEAP_SIZE 7G
env_case "largest heap for an 8G VM" 0 "fits the running Docker engine" MC_HEAP_SIZE 6553M

NAME="engine smaller than the heap"
ready
preflight STUB_ENGINE_BYTES=4000000000
expect 1 "does not fit in the running Docker engine"

env_case "IPv4 wildcard" 1 "wildcard address" MC_BIND_ADDRESS 0.0.0.0
env_case "IPv6 wildcard" 1 "wildcard address" MC_BIND_ADDRESS ::
env_case "LAN address" 1 "is not a loopback address" MC_BIND_ADDRESS 192.0.2.10
lacks 192.0.2.10
env_case "loopback look-alike" 1 "is not a loopback address" MC_BIND_ADDRESS 127.example.test
env_case "IPv6 loopback" 0 "loopback (::1)" MC_BIND_ADDRESS ::1

env_case "data dir without ./" 1 "must start with" MC_DATA_DIR runtime/data
env_case "data dir with .." 1 "must not contain '..'" MC_DATA_DIR ./runtime/../config
env_case "data dir outside runtime" 1 "not in a folder under ./runtime/" MC_DATA_DIR ./config/world
env_case "data dir is the repository" 1 "not in a folder under ./runtime/" MC_DATA_DIR "$T/repo/./"
env_case "data dir contains the repository" 1 "contains the repository" MC_DATA_DIR "$T"
env_case "data dir outside the repository" 0 "outside the repository" MC_DATA_DIR "$T/home/world data"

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

env_case "EULA FALSE in 0.0.1" 0 "FALSE (allowed" MINECRAFT_EULA FALSE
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
expect 1 "config/site-profile.md not found"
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
check cmp -s "$T/before" "$REPO"/runtime/profile-backups/site-profile-*.md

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
  check [ ! -e "$REPO/runtime/profile-backups/.new-profile"* ]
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

NAME="unknown option"
preflight -- --nope
expect 2 "Usage"

printf 'preflight tests: %d passed, %d failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]

#!/bin/bash
# Tests for preflight (.env, pins, power, profile) and for host-power.
#
# Everything runs in a temporary copy of the repository files, with the Mac
# detection functions replaced by fixed values. The operator's .env, profile,
# and data are never read or written, and Docker is never called. host-power
# runs against stand-in "sudo" and "pmset" commands, so no real Mac setting is
# read or changed and the real sudo never runs.
#
# Each case prints PASS or FAIL, followed by a summary. The output is also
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
trap 'rm -rf "$T"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
REPO="$T/repo"
PROFILE="$REPO/config/site-profile.md"
SECRET=test-only-sentinel-value
PASSED=0          # assertions
FAILED=0
CASES_PASSED=0
CASES_FAILED=0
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

# A fresh repository copy with a valid .env and no profile.
reset_repo() {
  rm -rf "$REPO"
  mkdir -p "$REPO/scripts" "$REPO/config" "$T/home" "$T/tmp"
  cp "$SOURCE_ROOT/scripts/preflight.sh" "$SOURCE_ROOT/scripts/host-power.sh" "$REPO/scripts/"
  cp "$SOURCE_ROOT/.env.example" "$SOURCE_ROOT/.gitignore" "$SOURCE_ROOT/VERSION" "$REPO/"
  cp "$SOURCE_ROOT/config/site-profile.example.md" "$SOURCE_ROOT/config/versions.env" "$REPO/config/"
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$REPO" init -q || exit 1
  cp "$REPO/.env.example" "$REPO/.env"
  chmod 600 "$REPO/.env"
  set_env MINECRAFT_EULA TRUE
}

# set_release X.Y.Z: the release this copy is validated for.
set_release() { printf '%s\n' "$1" >"$REPO/VERSION"; }

# drop_env_key KEY: removes the setting and its annotation from .env.example
# and .env, as if the release no longer listed it.
drop_env_key() {
  local f
  for f in "$REPO/.env.example" "$REPO/.env"; do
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
expect 0 "Required settings for release 0.0.2: all 5 present"
expect 0 "Minecraft host preflight, release 0.0.2"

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

NAME="LAN address warns from 0.2.0"
ready
set_release 0.2.0
set_env MC_BACKUP_DIR "$T/backups"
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

env_case "EULA FALSE fails in 0.0.2" 1 "MINECRAFT_EULA is FALSE" MINECRAFT_EULA FALSE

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
  chmod "$2" "$REPO/.env"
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
printf 'MINECRAFT_VERSION=1.0\n' >>"$REPO/.env"
preflight
expect 1 "FAIL  Version pin MINECRAFT_VERSION is set in .env"

NAME="pin overridden in .env with export and spaces"
ready
printf '  export JAVA_MAJOR = 21\n' >>"$REPO/.env"
preflight
expect 1 "Version pin JAVA_MAJOR is set in .env"

NAME="pin overridden in the image setting"
ready
printf 'MINECRAFT_IMAGE:other\n' >>"$REPO/.env"
preflight
expect 1 "Version pin MINECRAFT_IMAGE is set in .env"

NAME="a similar name is not an override"
ready
printf 'PAPER_BUILD_NOTE=x\n' >>"$REPO/.env"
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
printf 'RCON_PASSWORD=%s\n' "$SECRET" >>"$REPO/.env"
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
check [ -z "$(grep -l "^RCON_PASSWORD=" "$REPO/.env.example" "$REPO/.env")" ]
preflight
expect 0 "all 5 present"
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

backup_dir="$REPO/runtime/profile-backups"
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

flush_case
printf '\nSummary: %d cases passed, %d failed (%d checks, %d failed)\n' \
  "$CASES_PASSED" "$CASES_FAILED" "$((PASSED + FAILED))" "$FAILED"
if [ "$FAILED" -eq 0 ] && [ "$CASES_FAILED" -eq 0 ]; then
  printf 'Result: PASS\n'
else
  printf 'Result: FAIL\n'
  exit 1
fi

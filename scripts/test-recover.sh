#!/bin/bash
# Tests for make world-recover (v0.1.1, step 2.7, ADR-014), and for what it changes
# in make world-claim, make restore, make move-status, and make health.
#
# Usage:  scripts/test-recover.sh            everything, about 4 minutes
#         scripts/test-recover.sh --no-boot  without the part that boots a server,
#                                            about a minute
#         scripts/test-recover.sh --boot-only   only that part
#
# Your server keeps running. Everything happens in a temporary copy of the
# repository under tmp/, with its own Compose project, settings folders, data
# folders, and a free port. Your .env, record, world, backups, and server are never
# changed; the last checks confirm it. A second Mac is played by a stand-in for the
# command that identifies this one.
#
# Needs Docker Desktop running and the pinned image on this Mac. Must run on the
# stock macOS /bin/bash 3.2. Results: tmp/test-results/ (ignored by Git).

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
REAL_PROJECT=minecraft-mac-server
TEST_PROJECT="mcms-rc-$$"
BOOT=1
FAST=1
case "$#:${1:-}" in
  0:) ;;
  1:--no-boot) BOOT=0 ;;
  1:--boot-only) FAST=0 ;;
  *) echo "Usage: scripts/test-recover.sh [--no-boot | --boot-only]" >&2; exit 2 ;;
esac
# The two halves may start in the same second, so each has a name of its own.
RESULT_REL="tmp/test-results/recover-$(date +%Y%m%d-%H%M%S)$(printf '%s' "${1:-}" | sed 's/^-//').txt"
RESULT="$ROOT/$RESULT_REL"

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT BACKUP LABEL SIGN SIGN_TEXT ALLOW_VERSION_CHANGE MAKEFLAGS

git -C "$ROOT" check-ignore -q "$RESULT_REL" || { echo "error: tmp/ is not ignored by Git." >&2; exit 1; }
mkdir -p "$ROOT/tmp/test-results" || exit 1
# Your real settings folder, looked up before this script switches to its own.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 1
REAL_SETTINGS=$SETTINGS_DIR
REAL_ENV=$SETTINGS_ENV
# shellcheck source=lib/test-record.sh
. "$ROOT/scripts/lib/test-record.sh" || exit 1
T=$(mktemp -d "$ROOT/tmp/recover.XXXXXX") || exit 1
WORK="$T/repo"
export MC_CONFIG_DIR="$T/settings"     # nothing below reads yours
W2=22222222222222222222222222222222    # another world
: >"$RESULT"

# Every result line goes to a file first, so that groups can run side by side.
LOG="$T/log.main"
say() { printf '%s\n' "$*" | sed "s|${HOME:-/nonexistent}|~|g" >>"$LOG"; }
pass() { say "PASS  $1"; }
fail() { say "FAIL  $1"; [ -z "${2:-}" ] || say "      $2"; }
skip() { say "SKIP  $1"; [ -z "${2:-}" ] || say "      $2"; }
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }
show() { cat "$@" | tee -a "$RESULT"; }

containers() { # containers PROJECT
  docker ps -a --no-trunc --filter "label=com.docker.compose.project=$1" --format '{{.ID}} {{.State}}' 2>/dev/null | sort
}
cleanup() {
  local id
  trap '' INT TERM
  # shellcheck disable=SC2046
  kill $(jobs -p) 2>/dev/null
  for id in $(docker ps -a -q --filter "label=com.docker.compose.project=$TEST_PROJECT" 2>/dev/null); do
    docker rm -f "$id" >/dev/null 2>&1
  done
  docker network rm "${TEST_PROJECT}_default" >/dev/null 2>&1
  boot_unlock 2>/dev/null
  chmod -R u+rwX "$T" 2>/dev/null
  case "$T" in "$ROOT"/tmp/recover.??????) rm -rf "${T:?}" ;; esac
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

finish() {
  local p f s
  p=$(grep -c '^PASS' "$RESULT") f=$(grep -c '^FAIL' "$RESULT") s=$(grep -c '^SKIP' "$RESULT")
  {
    printf '\nSummary: %s passed, %s failed, %s skipped\n' "$p" "$f" "$s"
    if [ "$f" -ne 0 ]; then echo "Result: FAIL"; elif [ "$s" -ne 0 ]; then echo "Result: INCOMPLETE (nothing failed, but something was skipped)"; else echo "Result: PASS"; fi
  } | tee -a "$RESULT"
  printf 'Saved to %s\n' "$RESULT_REL"
  [ "$f" -eq 0 ] && [ "$s" -eq 0 ]
  exit $?
}

# Checksums and names of everything below a folder, or of a file. The lock file
# stays after a command and holds its number, so it is left out.
tree_sum() {
  [ -e "$1" ] || { printf missing; return; }
  if [ -f "$1" ]; then shasum <"$1" | cut -c1-40; return; fi
  (cd "$1" && find . ! -name .world-lock -print | sort && find . -type f ! -name .world-lock -exec shasum {} + | sort) | shasum | cut -c1-40
}
real_settings_sum() { [ ! -d "$REAL_SETTINGS" ] || (cd "$REAL_SETTINGS" && find . ! -path './.backup-lock*' -type f -exec shasum {} + 2>/dev/null | sort | shasum); }

{
  printf 'The emergency way past the block (make world-recover), %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
  printf 'Commit: %s on %s, %s uncommitted file(s)\n\n' "$(git -C "$ROOT" rev-parse --short HEAD)" "$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)" "$(git -C "$ROOT" status --porcelain | wc -l | tr -d ' ')"
} | tee -a "$RESULT"

IMAGE=$(sed -n 's/^MINECRAFT_IMAGE=//p' "$ROOT/config/versions.env")
if ! docker info >/dev/null 2>&1 || ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  skip "All checks" "Docker is not running, or the pinned image is not on this Mac."
  show "$LOG"
  finish
fi
REAL_BEFORE=$(containers "$REAL_PROJECT")
REAL_SETTINGS_BEFORE=$(real_settings_sum)
PORT=25640
while nc -z -G 1 127.0.0.1 "$PORT" >/dev/null 2>&1 && [ "$PORT" -lt 25660 ]; do PORT=$((PORT + 1)); done

# --- The copy --------------------------------------------------------------------

mkdir -p "$WORK/config" "$WORK/scripts/lib" "$MC_CONFIG_DIR" || exit 1
cp "$ROOT/Makefile" "$ROOT/.gitignore" "$ROOT/VERSION" "$WORK/" && cp "$ROOT/config/versions.env" "$WORK/config/" &&
  cp "$ROOT"/scripts/*.sh "$WORK/scripts/" && cp "$ROOT"/scripts/lib/*.sh "$WORK/scripts/lib/" || exit 1
sed "s/^name: .*/name: $TEST_PROJECT/" "$ROOT/compose.yaml" >"$WORK/compose.yaml"
# Only the port on this Mac changes; the start gate of the copy expects it.
sed "s/published: \"25565\"/published: \"$PORT\"/" "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
sed -i '' 's/\$SRV_BIND:\$SRV_PORT/$SRV_BIND:'"$PORT"'/g' "$WORK/scripts/server.sh"
# Stand-in preflight: the real one has its own tests. MEANWHILE is a command that
# runs while make up is on its way, as another Terminal window would.
cat >"$WORK/scripts/preflight.sh" <<'EOF'
#!/bin/bash
[ "${BASH_SOURCE[0]}" = "$0" ] || { detect_profile_role() { PF_ROLE=development; }; return 0; }
echo "stand-in preflight"
[ -z "${MEANWHILE:-}" ] || /bin/bash -c "$MEANWHILE" >&2 || exit 1
EOF
chmod +x "$WORK"/scripts/*.sh
if ! grep -qx "name: $TEST_PROJECT" "$WORK/compose.yaml" || ! grep -q "published: \"$PORT\"" "$WORK/compose.minecraft.yaml"; then
  fail "The copy has its own project name and port" "Nothing else was run."
  show "$LOG"
  finish
fi

# new_setup NAME [no-world]: a settings, data, and backup folder of its own, all
# on the same copy. Call it in the subshell of a group.
new_setup() {
  export MC_CONFIG_DIR="$T/s-$1/settings"
  DATA="$T/s-$1/data" STORE="$T/s-$1/backups" REC="$MC_CONFIG_DIR/world-state"
  mkdir -p "$MC_CONFIG_DIR" "$STORE" || exit 1
  sed -e "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$DATA|" -e "s|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=$STORE|" \
    -e 's|^MC_HEAP_SIZE=.*|MC_HEAP_SIZE=1G|' "$ROOT/.env.example" >"$MC_CONFIG_DIR/.env"
  [ "${2:-}" = no-world ] || { mkdir -p "$DATA/world" && printf 'level %s\n' "$1" >"$DATA/world/level.dat"; }
}
mk() { OUT=$(make --no-print-directory -C "$WORK" "$@" </dev/null 2>&1); RC=$?; }
mk_typed() { # mk_typed WORDS TARGET...
  local words=$1
  shift
  OUT=$(printf '%s\n' "$words" | make --no-print-directory -C "$WORK" "$@" 2>&1)
  RC=$?
}
why() { printf 'exit %s: %s' "$RC" "$(printf '%s\n' "$OUT" | grep -A1 'FAIL' | head -3 | tr '\n' ' ')"; }
expect() { # expect NAME ok|refused PATTERN
  local good=1
  if [ "$2" = ok ]; then [ "$RC" -eq 0 ] || good=0; else [ "$RC" -ne 0 ] || good=0; fi
  [ "$good" -eq 1 ] && printf '%s\n' "$OUT" | grep -Eq -- "$3"
  check $? "$1" "$(why)"
}
record_of() { sed -n "s/^$1=//p" "$REC" | head -1; }
# seal: a record body on standard input, with a correct sum line.
seal() { perl -MDigest::SHA=sha256_hex -0777 -ne 'print $_, "sum=", sha256_hex($_), "\n"'; }
# edit SED: changes the record and gives it a correct sum, as a careful hand would.
edit() { sed -e '/^sum=/d' -e "$1" "$REC" | seal >"$REC.new" && mv "$REC.new" "$REC"; }
ATT=$(. "$WORK/scripts/server.sh" && ws_new_attempt)
export ATT


PHRASE="the other Mac will never run this world again"
W1=11111111111111111111111111111111
export W2
ME=$(. "$WORK/scripts/server.sh" && ar_mac_id)
mkdir -p "$T/othermac" "$T/nomac"
printf '#!/bin/bash\necho %s\n' "'  \"IOPlatformUUID\" = \"00000000-OTHER\"'" >"$T/othermac/ioreg"
printf '#!/bin/bash\nexit 1\n' >"$T/nomac/ioreg"
chmod +x "$T/othermac/ioreg" "$T/nomac/ioreg"

make_backup_file() { # make_backup_file NAME WORLD-LINE [LEVEL [MAC]]: a small backup in $STORE
  local s="$T/stage-$(basename "${MC_CONFIG_DIR%/*}")-$1"
  mkdir -p "$s/data/world" && printf 'level %s\n' "${3:-restored}" >"$s/data/world/level.dat"
  {
    printf 'format=1\ncreated=2026-12-26T12:00:00Z\nlabel=manual\nrepository_version=0.1.1\ngit_commit=x\n'
    grep -E '^(MINECRAFT_IMAGE|MINECRAFT_VERSION|PAPER_BUILD|JAVA_MAJOR)=' "$ROOT/config/versions.env"
    printf 'world=world\n%smac_id=%s\nrole=development\nfiles:\n' "${2:+$2$'\n'}" "${4:-0123456789abcdef}"
    (cd "$s" && find data -type f -exec shasum -a 256 {} +)
  } >"$s/manifest.txt"
  COPYFILE_DISABLE=1 tar -czf "$STORE/$1" -C "$s" manifest.txt data && (cd "$STORE" && shasum -a 256 "$1" >"$1.sha256")
}


B1=mcms-20261226-120000-pre-move.tar.gz
state_sum() { { ls -ld "$REC" && cat "$REC"; } 2>/dev/null | shasum; }
snap() { S_REC=$(state_sum) S_ALL=$(tree_sum "${MC_CONFIG_DIR%/*}"); }
same() { # nothing at all changed: record, world, backups, no new folder or lock
  [ "$(state_sum)" = "$S_REC" ] && [ "$(tree_sum "${MC_CONFIG_DIR%/*}")" = "$S_ALL" ]
  check $? "  nothing was changed: record, world, and folders"
}
recovered() { # recovered ID restored|repaired: the record it must leave
  [ "$(record_of state):$(record_of world_id):$(record_of attempt):$(record_of step)" = "active:$1:none:recovered-$(date +%Y%m%d)-$2" ]
  check $? "  the record: active, the right world ID, the date, and \"$2\"" "$(cat "$REC" 2>&1 | head -7 | tr '\n' ' ')"
}
level() { [ "$(cat "$DATA/world/level.dat" 2>/dev/null)" = "level $1" ]; check $? "  the world in the data folder is ${2:-the right one}"; }

# --- A backup, on a Mac that has nothing ------------------------------------------------

new_mac_group() {
  local w
  say "" && say "Only a backup is left: a new or reinstalled Mac"
  new_setup new no-world
  make_backup_file "$B1" "world_id=$W1"
  snap
  mk world-recover BACKUP="$B1"
  expect "Without the typed sentence it refuses" refused 'Not confirmed'
  same
  for w in yes "The other Mac will never run this world again" "$PHRASE." "$PHRASE " "no other Mac runs this world"; do
    mk_typed "$w" world-recover BACKUP="$B1"
    [ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q 'Not confirmed'
    check $? "Not enough: \"$w\"" "$(why)"
  done
  same
  mk world-recover BACKUP="$B1" FORCE=1 YES=1 CONFIRM="$PHRASE"
  expect "No switch answers for you" refused 'Not confirmed'
  same
  printf '%s\n' "$OUT" | grep -q 'State: .*no record' && printf '%s\n' "$OUT" | grep -q "This backup: .*2026-12-26 12:00, world ID $W1" &&
    printf '%s\n' "$OUT" | grep -q "Newest backup: .*2026-12-26 12:00"
  check $? "It shows the state, the world ID, and the backup's date before it asks"
  mk_typed "$PHRASE" world-recover
  expect "Without BACKUP= there is no world to go on with" refused 'no saved world in the data folder'
  same
  mk_typed "$PHRASE" world-recover BACKUP="$B1"
  expect "With the sentence the backup is restored" ok 'world-recover: done'
  recovered "$W1" restored
  level restored
  mk health
  printf '%s\n' "$OUT" | grep -q "WARN  Play was opened by 'make world-recover' on $(date +%Y-%m-%d): a backup was restored"
  check $? "make health warns about it, with the date" "$(printf '%s\n' "$OUT" | head -5 | tr '\n' ' ')"
  mk move-status
  expect "make move-status warns too" ok "WARN  Play was opened by 'make world-recover'"
  lock_free && [ -z "$(ls -d "$DATA".* 2>/dev/null)" ]
  check $? "No lock and no unfinished folder is left"
  snap
  mk_typed "$PHRASE" world-recover BACKUP="$B1"
  expect "A second time there is nothing to recover" refused 'nothing to recover'
  same
  sleep 1
  mk restore BACKUP="$B1"
  expect "make restore works again, for this world" ok 'same world ID'
  mk backup
  expect "make backup works" ok '^saved: '
  tar -xOzf "$(ls "$STORE"/mcms-*manual.tar.gz | head -1)" manifest.txt | grep -qx "world_id=$W1"
  check $? "  and names the same world"
  # The next move ends the warning.
  test_record "$WORK" active "$W1"
  mk move-status
  ! printf '%s\n' "$OUT" | grep -q 'WARN'
  check $? "The warning ends with the next change of the record"

  new_setup new-old no-world
  make_backup_file "$B1" ""
  snap
  mk_typed "$PHRASE" world-recover BACKUP="$B1"
  expect "A backup from before 0.1.1 also needs \"this is my world\"" refused 'Not confirmed'
  same
  mk_typed "$PHRASE
this is my world" world-recover BACKUP="$B1"
  expect "  with both sentences it is restored" ok 'world-recover: done'
  w=$(record_of world_id)
  [ ${#w} -eq 32 ] && printf '%s\n' "$OUT" | grep -q 'new, because the backup names none'
  check $? "  with a new world ID, and it says so"
}

# --- Every record that it may replace -----------------------------------------------------

put_record() { # put_record KIND
  case "$1" in
    missing) rm -f "$REC" ;;
    empty) : >"$REC" ;;
    cut) test_record "$WORK" active "$W1" && head -c 120 "$REC" >"$REC.n" && mv "$REC.n" "$REC" ;;
    text) printf 'active\n' >"$REC" ;;
    unreadable) test_record "$WORK" active "$W1" && chmod 000 "$REC" ;;
    link) test_record "$WORK" active "$W1" && mv "$REC" "$MC_CONFIG_DIR/elsewhere" && ln -s "$MC_CONFIG_DIR/elsewhere" "$REC" ;;
    folder) mkdir "$REC" ;;
    foreign) PATH="$T/othermac:$PATH" test_record "$WORK" active "$W1" ;;
    copied) test_record "$WORK" active "$W1" && edit 's/^folder_id=.*/folder_id=0123456789abcdef/' ;;
    foreign-off) PATH="$T/othermac:$PATH" test_record "$WORK" handed-off "$W1" "$ATT" ;;
    unknown) test_record "$WORK" active "$W1" && edit 's/^format=.*/format=mcms-world-state-2/' ;;
    no-mac-id) test_record "$WORK" active "$W1" ;;
    creating) test_record "$WORK" creating "$W1" ;;
    active) test_record "$WORK" active "$W1" ;;
    setup-incomplete) test_record "$WORK" setup-incomplete none "$ATT" ;;
    aborted) test_record "$WORK" aborted none "$ATT" ;;
    *) test_record "$WORK" "$1" "$W1" "$ATT" ;;
  esac
}
allowed() { # allowed KIND DESCRIPTION
  local old kept
  say "" && say "$2"
  new_setup "a-$1"
  make_backup_file "$B1" "world_id=$W1" restored "$ME"
  put_record "$1"
  old=$(cat "$REC" 2>/dev/null | shasum)
  snap
  mk_typed yes world-recover BACKUP="$B1"
  expect "Other words change nothing" refused 'Not confirmed'
  same
  mk_typed "$PHRASE" world-recover BACKUP="$B1"
  expect "With the sentence the backup is restored" ok 'world-recover: done'
  recovered "$W1" restored
  level restored
  [ "$(cat "$DATA".before-restore-*/world/level.dat)" = "level a-$1" ]
  check $? "  the folder that was there is kept"
  kept=$(ls -d "$REC".replaced-* 2>/dev/null)
  case "$1" in
    missing | setup-incomplete | aborted | handed-off) [ -z "$kept" ]; check $? "  no copy of the record is needed" ;;
    folder) [ -d "$kept" ]; check $? "  what was in its place is kept as world-state.replaced-<time>" ;;
    *)
      chmod u+r "$kept" 2>/dev/null
      [ "$(cat "$kept" | shasum)" = "$(case_sum "$1" "$old")" ]
      check $? "  the record that could not be used is kept as it was"
      ;;
  esac
}
# An unreadable file has no checksum before it is readable: compare with what it was.
case_sum() { if [ "$1" = unreadable ]; then cat "$REC".replaced-* | shasum; else printf '%s\n' "$2"; fi; }

refused() { # refused KIND DESCRIPTION PATTERN
  local path=$PATH bad="" form
  new_setup "r-$1"
  make_backup_file "$B1" "world_id=$W1" restored "$ME"
  put_record "$1"
  [ "$1" != no-mac-id ] || path="$T/nomac:$PATH"
  snap
  for form in "" "BACKUP=$B1"; do
    # shellcheck disable=SC2086
    OUT=$(printf '%s\n' "$PHRASE" | PATH=$path make --no-print-directory -C "$WORK" world-recover $form 2>&1)
    RC=$?
    [ "$RC" -ne 0 ] && printf '%s\n' "$OUT" | grep -Eq "$3" || bad="$bad [${form:-no backup}: $(why)]"
    ! printf '%s\n' "$OUT" | grep -q 'Type "' || bad="$bad [${form:-no backup}: it asked]"
    [ "$(state_sum)" = "$S_REC" ] && [ "$(tree_sum "${MC_CONFIG_DIR%/*}")" = "$S_ALL" ] || bad="$bad [${form:-no backup}: changed something]"
  done
  [ -z "$bad" ]
  check $? "$2: refused before it asks, with and without a backup, and nothing changed" "$bad"
}

# --- The record is lost or damaged, the world is here --------------------------------------

repair_group() {
  local w k n
  say "" && say "The world is in the data folder: only the record is repaired"
  for k in missing empty cut foreign; do
    new_setup "rep-$k"
    make_backup_file mcms-20261226-110000-scheduled.tar.gz "world_id=$W1" older "$ME"
    make_backup_file mcms-20261226-120000-scheduled.tar.gz "world_id=$W2" other-mac
    put_record "$k"
    n=$(tree_sum "$DATA")
    snap
    mk world-recover
    expect "Record $k: asks first" refused 'Not confirmed'
    same
    mk_typed "$PHRASE" world-recover
    expect "  with the sentence it is repaired" ok 'world-recover: done'
    recovered "$W1" repaired
    [ "$(tree_sum "$DATA")" = "$n" ] && [ -z "$(ls -d "$DATA".* 2>/dev/null)" ]
    check $? "  the world was not touched"
  done
  mk move-status
  expect "make move-status says that the record was repaired" ok 'the record was repaired'

  new_setup rep-damaged
  make_backup_file mcms-20261226-100000-scheduled.tar.gz "world_id=$W1" older "$ME"
  make_backup_file mcms-20261226-110000-scheduled.tar.gz "world_id=$W1" newer "$ME"
  printf 'x' >>"$STORE/mcms-20261226-110000-scheduled.tar.gz"
  mk_typed "$PHRASE" world-recover
  expect "A damaged newest backup is passed over" ok 'mcms-20261226-100000-scheduled'
  recovered "$W1" repaired
  rm -f "$REC"
  printf 'x' >>"$STORE/mcms-20261226-100000-scheduled.tar.gz"
  snap
  mk_typed "$PHRASE" world-recover
  expect "When every backup is damaged it does not invent a new ID" refused 'Every backup .* is damaged'
  same

  new_setup rep-two
  make_backup_file mcms-20261226-100000-scheduled.tar.gz "world_id=$W1" one "$ME"
  make_backup_file mcms-20261226-110000-scheduled.tar.gz "world_id=$W2" two "$ME"
  snap
  mk_typed "$PHRASE" world-recover
  expect "This Mac's backups are of two worlds: it does not guess" refused 'backups of this Mac are of 2 worlds'
  same
  printf '%s\n' "$OUT" | grep -q "$W1: newest is mcms-20261226-100000" && printf '%s\n' "$OUT" | grep -q "$W2: newest is mcms-20261226-110000" && printf '%s\n' "$OUT" | grep -q 'BACKUP='
  check $? "  it shows both, and how to name one"
  printf 'level one\n' >"$DATA/world/level.dat"
  mk_typed "$PHRASE" world-recover
  expect "  unless one of them holds exactly the world that is here" ok 'holds this very world'
  recovered "$W1" repaired

  new_setup rep-none
  make_backup_file mcms-20261226-100000-scheduled.tar.gz "" old "$ME"
  mk_typed "$PHRASE" world-recover
  expect "No backup names the world: a new ID, and it says so" ok 'new, because no backup'
  w=$(record_of world_id)
  [ ${#w} -eq 32 ] && [ "$(record_of state)" = active ]
  check $? "  the record is active"

  new_setup rep-others
  make_backup_file "$B1" "world_id=$W1" elsewhere
  snap
  mk world-recover
  expect "Only another Mac's backup names a world: a warning before the question" refused 'WARN  Backups that another Mac made'
  same

  new_setup rep-drive
  mv "$STORE" "$STORE-away"
  snap
  mk_typed "$PHRASE" world-recover
  expect "The backup folder is not there: refused, because the ID would be lost" refused 'backup folder cannot be read'
  same

  new_setup rep-off
  test_record "$WORK" handed-off "$W1" "$ATT"
  mv "$DATA" "$DATA.moved-20261226-120000-$ATT"
  snap
  mk_typed "$PHRASE" world-recover
  expect "A Mac that handed its world over: the .moved- folder is not used" refused 'Name a backup: make world-recover BACKUP='
  same
  make_backup_file "$B1" "world_id=$W2"
  snap
  mk_typed "$PHRASE" world-recover BACKUP="$B1"
  expect "  a backup of another world is refused" refused 'another world than the one that this Mac handed over'
  same
  sed -i '' "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$DATA.moved-20261226-120000-$ATT|" "$MC_CONFIG_DIR/.env"
  snap
  mk_typed "$PHRASE" world-recover
  expect "  nor when MC_DATA_DIR names it" refused 'belongs to a move'
  same
}

# --- The checks of the restore ----------------------------------------------------------------

checks_group() {
  local n pid
  say "" && say "The restore keeps its checks"
  new_setup chk
  make_backup_file "$B1" "world_id=$W1"
  make_backup_file mcms-20261226-120001-manual.tar.gz "world_id=$W1"
  printf 'x' >>"$STORE/mcms-20261226-120001-manual.tar.gz"
  make_backup_file mcms-20261226-120002-manual.tar.gz "world_id=$W1"
  rm "$STORE/mcms-20261226-120002-manual.tar.gz.sha256"
  make_backup_file mcms-20261226-120003-manual.tar.gz "world_id=xyz"
  n="$T/versions.saved"
  cp "$ROOT/config/versions.env" "$n"
  snap
  try() { # try NAME PATTERN FILE
    mk_typed "$PHRASE" world-recover BACKUP="$3"
    expect "$1" refused "$2"
    same
  }
  try "A damaged backup" 'checksum does not match' mcms-20261226-120001-manual.tar.gz
  try "A backup without its checksum file" 'checksum file is missing' mcms-20261226-120002-manual.tar.gz
  try "A backup with a damaged world ID" 'world ID in the backup is not valid' mcms-20261226-120003-manual.tar.gz
  try "A backup that is not there" 'does not exist' mcms-20261226-120009-manual.tar.gz
  # Older versions than the pins, in a folder where the world is there already too.
  (
    mkdir -p "$T/oldpins/config" && sed 's/^PAPER_BUILD=.*/PAPER_BUILD=1/' "$ROOT/config/versions.env" >"$T/oldpins/config/versions.env"
    ROOT="$T/oldpins" && make_backup_file mcms-20261226-120004-manual.tar.gz "world_id=$W1" chk
  )
  snap
  try "A backup made with other versions" 'made with other versions' mcms-20261226-120004-manual.tar.gz
  mk_typed "$PHRASE" world-recover BACKUP=mcms-20261226-120004-manual.tar.gz ALLOW_VERSION_CHANGE=1
  expect "  with ALLOW_VERSION_CHANGE=1 it is accepted, as in make restore" ok 'holds exactly this backup already'
  recovered "$W1" restored

  new_setup chk-lock
  make_backup_file "$B1" "world_id=$W1"
  lock_hold
  snap
  mk_typed "$PHRASE" world-recover BACKUP="$B1"
  expect "While a move command runs it refuses" refused 'Another command is working with the world'
  same
  lock_drop
  printf '1\n' >"$MC_CONFIG_DIR/.world-lock"
  mk world-recover BACKUP="$B1"
  expect "When that command was killed, nothing is left to take over" refused 'Not confirmed'
  lock_free
  check $? "  and the lock is free afterwards"

  new_setup chk-strict
  make_backup_file "$B1" "world_id=$W1" x "$ME"
  test_record "$WORK" handed-off "$W1" "$ATT"
  snap
  mk_typed "$PHRASE" restore BACKUP="$B1"
  expect "make restore itself is as strict as before" refused 'may not run the world now'
  same
  rm -f "$REC"
  snap
  mk_typed "no other Mac runs this world" world-claim
  expect "make world-claim refuses when a backup of this Mac names its world" refused 'make world-recover'
  same
}

# --- Stops, and changes on the way --------------------------------------------------------------

# inject FUNCTION-TEXT: runs world-recover with one function replaced.
inject() {
  OUT=$(printf '%s\n' "$PHRASE" | (cd "$WORK" && BACKUP=$B1 INJECT=$1 TL="$ROOT/scripts/lib/test-record.sh" /bin/bash -c '. scripts/recover.sh
    eval "$INJECT"
    rc_main') 2>&1)
  RC=$?
}
stops_group() {
  local k n
  say "" && say "Killed on the way"
  for k in handed-off missing cut; do
    new_setup "stop-$k" no-world
    make_backup_file "$B1" "world_id=$W1"
    put_record "$k"
    n=$(state_sum)
    inject 'rs_swap() { kill -9 $$; }'
    [ "$RC" -ne 0 ] && [ "$(state_sum)" = "$n" ] && [ ! -e "$DATA" ]
    check $? "Record $k, killed before the world is put in place: no world, and the record is as it was"
    mk up
    expect "  play is blocked" refused 'FAIL'
    inject 'rc_open() { kill -9 $$; }'
    [ "$RC" -ne 0 ] && [ "$(state_sum)" = "$n" ] && [ -e "$DATA/world/level.dat" ]
    check $? "  killed when the world is in place: the record is as it was"
    mk up
    expect "  play is still blocked" refused 'FAIL'
    if [ "$k" = missing ]; then
      mk_typed "$PHRASE" world-recover
      expect "  without BACKUP= only the record is repaired" ok 'holds this very world|from the record'
      recovered "$W1" repaired
    else
      mk_typed "$PHRASE" world-recover BACKUP="$B1"
      expect "  the same command finishes it" ok 'holds exactly this backup already'
      recovered "$W1" restored
    fi
    level restored
    [ -z "$(ls -d "$DATA".before-restore-* 2>/dev/null)" ]
    check $? "  and does not restore a second time"
  done

  new_setup stop-aside
  make_backup_file "$B1" "world_id=$W1" x "$ME"
  put_record cut
  inject 'ws_create() { kill -9 $$; }'
  [ "$RC" -ne 0 ] && [ ! -e "$REC" ] && [ -n "$(ls "$REC".replaced-*)" ]
  check $? "Killed after the damaged record was renamed: no record, so play is blocked"
  sleep 1
  mk_typed "$PHRASE" world-recover
  expect "  a second run repairs it" ok 'world-recover: done'
  recovered "$W1" repaired

  new_setup stop-change
  make_backup_file "$B1" "world_id=$W1"
  test_record "$WORK" aborted none "$ATT"
  n=$(tree_sum "$DATA")
  inject 'check_pins_match() { . "$TL"; test_record . placing "$W2" "$ATT"; }'
  expect "The record changes while the backup is unpacked" refused 'record changed while'
  [ "$(tree_sum "$DATA")" = "$n" ] && [ "$(record_of state)" = placing ] && [ -z "$(ls -d "$DATA".* 2>/dev/null)" ]
  check $? "  the world and the new record stay"
}

# A move left its marker in the place of the data folder.
marker_group() {
  local k
  say "" && say "The other Mac is lost, and a move left its marker in the place of the data folder"
  for k in handed-off active; do
    new_setup "marker-$k" no-world
    make_backup_file "$B1" "world_id=$W1" restored "$ME"
    put_record "$k"
    (. "$WORK/scripts/server.sh" && ws_write_marker "$DATA" "$ATT" "$W1")
    snap
    mk restore BACKUP="$B1"
    expect "Record $k: make restore refuses" refused 'may not run the world now|moved to another Mac'
    mk world-recover BACKUP="$B1"
    expect "  make world-recover asks, and says what may be lost" refused 'What was played there since is lost'
    same
    inject 'rs_swap() { trap "" INT; mv "$SRV_DATA" "$1"; kill -9 $$; }'
    [ "$RC" -ne 0 ] && [ ! -d "$DATA" ] && [ "$(record_of state)" = "$k" ]
    check $? "  killed while the marker is replaced: no world is there"
    mk up
    expect "  and play is blocked" refused 'FAIL'
    # As it was before that stop.
    mv "$DATA".before-restore-* "$DATA"
    sleep 1
    mk_typed "$PHRASE" world-recover BACKUP="$B1"
    expect "  with the sentence the backup is restored" ok 'world-recover: done'
    recovered "$W1" restored
    level restored
    [ -z "$(find "${DATA%/*}" -maxdepth 1 -name 'data.before-restore-*')" ]
    check $? "  the marker is gone, and no other folder was made"
  done
  new_setup marker-no-backup no-world
  put_record handed-off
  (. "$WORK/scripts/server.sh" && ws_write_marker "$DATA" "$ATT" "$W1")
  snap
  mk_typed "$PHRASE" world-recover
  expect "Without BACKUP= there is no world to go on with" refused 'its world moved to another Mac'
  same
}

server_group() {
  local id
  say "" && say "While the server runs"
  new_setup run
  make_backup_file "$B1" "world_id=$W1" x "$ME"
  snap
  id=$(docker run -d --network none --entrypoint sleep --label "com.docker.compose.project=$TEST_PROJECT" \
    --label "com.docker.compose.service=$(. "$WORK/scripts/server.sh" && printf '%s' "$SRV_SERVICE")" "$IMAGE" 120)
  mk_typed "$PHRASE" world-recover
  expect "A repair is refused" refused 'The server is running'
  printf '%s\n' "$OUT" | grep -q "then 'make world-recover' again"
  check $? "  the message names this command"
  same
  mk_typed "$PHRASE" world-recover BACKUP="$B1"
  expect "A restore is refused" refused 'The server is running'
  same
  docker rm -f "$id" >/dev/null
}

# --- With a real server --------------------------------------------------------------------

boot_blocker() {
  local f eula=1 total used
  [ "$BOOT" -eq 1 ] || { echo "--no-boot was given."; return; }
  for f in "$REAL_ENV" "$ROOT/.env" "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)/../.env"; do
    [ ! -r "$f" ] || { sed -n 's/^MINECRAFT_EULA=//p' "$f" | tail -1 | tr -d '\r' | grep -qix true && eula=0; break; }
  done
  [ "$eula" -eq 0 ] || { echo "The Minecraft EULA is not accepted in your .env."; return; }
  total=$(($(docker info --format '{{.MemTotal}}') / 1048576))
  used=$(docker stats --no-stream --format '{{.MemUsage}}' | awk '{ v = $1 + 0; if ($1 ~ /GiB/) v *= 1024; else if ($1 !~ /MiB/) v = 0; u += v } END { printf "%d", u }')
  [ $((total - used)) -ge 2500 ] || echo "Docker has only $((total - used)) MB free; a test server needs 2500 MB."
}
boot_group() {
  local w b old
  say "" && say "With a real test server on port $PORT"
  new_setup boot no-world
  sed -i '' 's/^MINECRAFT_EULA=.*/MINECRAFT_EULA=TRUE/' "$MC_CONFIG_DIR/.env"
  mk_typed "new world" data-init
  expect "This Mac makes a first world" ok 'data-init: done'
  [ "$RC" -eq 0 ] || return
  w=$(record_of world_id)
  sleep 1
  mk backup
  expect "  and backs it up" ok '^saved: '
  b=$(ls -t "$STORE"/mcms-*.tar.gz | head -1)
  : >"$REC"
  mk up
  expect "Its record is damaged: make up refuses" refused 'cannot be used'
  mk_typed "$PHRASE" world-recover
  expect "make world-recover repairs it" ok 'world-recover: done'
  recovered "$w" repaired
  mk up
  expect "make up starts the world" ok '^ready: '
  mk health
  printf '%s\n' "$OUT" | grep -q "WARN  Play was opened" && printf '%s\n' "$OUT" | grep -q 'PASS  Server running and healthy'
  check $? "make health shows the warning next to a healthy server"
  mk stop
  expect "It stops cleanly" ok 'the world was saved'
  (cd "$WORK" && docker compose --env-file "$MC_CONFIG_DIR/.env" down >/dev/null 2>&1)

  # Another Mac, with nothing but the backup.
  old=$(shasum <"$DATA/world/level.dat")
  new_setup boot2 no-world
  sed -i '' 's/^MINECRAFT_EULA=.*/MINECRAFT_EULA=TRUE/' "$MC_CONFIG_DIR/.env"
  cp "$b" "$b.sha256" "$STORE/"
  export PATH="$T/othermac:$PATH"
  mk up
  expect "Another Mac with only the backup: make up refuses" refused 'no record that it may run a world'
  mk_typed "$PHRASE" world-recover BACKUP="${b##*/}"
  expect "make world-recover restores the backup" ok 'world-recover: done'
  recovered "$w" restored
  mk up
  expect "make up starts that world" ok '^ready: '
  mk stop
  expect "It stops cleanly" ok 'the world was saved'
}

# --- Run -------------------------------------------------------------------------------------

group() { # group NAME FUNCTION [ARG...]: in the background, with a log of its own
  local name=$1
  shift
  (
    trap - EXIT INT TERM
    LOG="$T/log.$name"
    : >"$LOG"
    "$@" 2>"$T/err.$name"
    printf 'done\n' >"$T/end.$name"
  ) &
}
gather() { # gather NAME...: prints the logs in order, once each group has ended
  local name
  wait
  for name in "$@"; do
    [ ! -s "$T/log.$name" ] || show "$T/log.$name"
    if [ ! -e "$T/end.$name" ]; then printf 'FAIL  The group "%s" ran to its end\n' "$name" | tee -a "$RESULT"; fi
    if grep -Eq 'unbound variable|syntax error|command not found' "$T/err.$name" 2>/dev/null; then
      printf 'FAIL  No script error in the group "%s"\n      %s\n' "$name" "$(grep -E 'unbound variable|syntax error|command not found' "$T/err.$name" | head -1)" | tee -a "$RESULT"
    fi
  done
}


if [ "$FAST" -eq 1 ]; then
group new new_mac_group
group repair repair_group
group checks checks_group
group stops stops_group
group marker marker_group
gather new repair checks stops marker

printf '\nRecords that block for good without this command\n' | tee -a "$RESULT"
names="" n=0
while IFS='|' read -r how kind what pattern; do
  group "$how-$kind" "$how" "$kind" "$what" "$pattern"
  names="$names $how-$kind"
  n=$((n + 1))
  # Six at a time: each runs Docker Compose several times.
  if [ $((n % 6)) -eq 0 ]; then
    # shellcheck disable=SC2086
    gather $names
    names=""
  fi
done <<EOF
allowed|missing|No record, and another world in the data folder|
allowed|setup-incomplete|State setup-incomplete: the old Mac broke during the move|
allowed|handed-off|State handed-off: the new Mac is lost|
allowed|aborted|State aborted|
allowed|empty|An empty record|
allowed|cut|A cut-off record|
allowed|text|A record that is only the word "active"|
allowed|unreadable|An unreadable record|
allowed|link|A link in its place|
allowed|folder|A folder in its place|
allowed|foreign|The record of the Mac that this one replaces|
allowed|copied|The record of a settings folder that was moved or renamed|
allowed|foreign-off|The record of another Mac that gave its world away|
refused|active|State active|nothing to recover
refused|placing|State placing|make move-in
refused|retired|State retired|make move-cancel
refused|creating|State creating|make data-init
refused|unknown|A record from a newer release|newer release
refused|no-mac-id|This Mac cannot be identified|Restart the Mac
EOF
# shellcheck disable=SC2086
[ -z "$names" ] || gather $names

# This one uses the project's only container.
group server server_group
gather server
fi

LOG="$T/log.boot0"
: >"$LOG"
# shellcheck source=lib/test-boot-lock.sh
. "$ROOT/scripts/lib/test-boot-lock.sh"
blocker=""
if [ "$BOOT" -eq 1 ] && ! boot_lock; then blocker="Another suite holds the only place for a test server."; fi
[ -n "$blocker" ] || blocker=$(boot_blocker)
if [ -n "$blocker" ]; then
  say "" && skip "With a real test server" "$blocker"
  show "$LOG"
else
  printf '\n(booting a test server next to yours; this takes a few minutes)\n'
  group boot boot_group
  gather boot
fi
boot_unlock

LOG="$T/log.end"
say "" && say "Your own setup"
[ "$(containers "$REAL_PROJECT")" = "$REAL_BEFORE" ]
check $? "Your server container is as it was"
[ "$(real_settings_sum)" = "$REAL_SETTINGS_BEFORE" ]
check $? "Your settings folder is as it was"
! grep -Eq '/Users/|IOPlatformUUID' "$RESULT"
check $? "The results name no home folder"
show "$LOG"
finish

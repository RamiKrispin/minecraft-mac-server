#!/bin/bash
# Tests for the new Mac's side of a move (v0.1.1, steps 2.3 to 2.6, ADR-014):
# make move-prepare, make move-in with its five gates, make move-abort, and the
# copy over the home network.
#
# Usage:  scripts/test-move-in.sh             everything, about 8 minutes
#         scripts/test-move-in.sh --no-boot   without the part that boots servers
#         scripts/test-move-in.sh --part <basic|net|gates|stops|boot>  one part
#
# Your server keeps running. Everything happens in temporary copies of the
# repository under tmp/, with their own Compose projects, settings, data, and
# backup folders, and a free port. Your .env, record, world, backups, and server
# are never changed; the last checks confirm it. Only the line MINECRAFT_EULA in
# your .env is read: the boot part needs your own acceptance.
#
# The old Mac is played by files that this script writes, and by a stand-in for
# the command that identifies a Mac. The network copy is tested against a small
# SSH server of its own: on 127.0.0.1 only, on a free port, for a key that exists
# only during the test, and for file copies only. Remote Login is not read, used,
# or changed. Not tested here: typing a real password (AT-14, on two Macs).
#
# Needs Docker Desktop running and the pinned image on this Mac. Must run on the
# stock macOS /bin/bash 3.2. Results: tmp/test-results/ (ignored by Git).

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
REAL_PROJECT=minecraft-mac-server
TEST_PROJECT="mcms-mi-$$"
RESULT_REL="tmp/test-results/move-in-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"
PARTS=" basic net gates stops boot "
case "$#:${1:-}:${2:-}" in
  0::) ;;
  1:--no-boot:) PARTS=" basic net gates stops " ;;
  2:--part:basic | 2:--part:net | 2:--part:gates | 2:--part:stops | 2:--part:boot)
    PARTS=" $2 "
    RESULT_REL="${RESULT_REL%.txt}-$2.txt"
    RESULT="$ROOT/$RESULT_REL"
    ;;
  *) echo "Usage: scripts/test-move-in.sh [--no-boot | --part basic|net|gates|stops|boot]" >&2; exit 2 ;;
esac
runs() { case "$PARTS" in *" $1 "*) return 0 ;; esac; return 1; }

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT BACKUP FROM DRY_RUN LABEL SIGN SIGN_TEXT ALLOW_VERSION_CHANGE MAKEFLAGS

git -C "$ROOT" check-ignore -q "$RESULT_REL" || { echo "error: tmp/ is not ignored by Git." >&2; exit 1; }
mkdir -p "$ROOT/tmp/test-results" || exit 1
# Your real settings folder, looked up before this script switches to its own.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 1
REAL_SETTINGS=$SETTINGS_DIR
REAL_ENV=$SETTINGS_ENV
# shellcheck source=lib/test-record.sh
. "$ROOT/scripts/lib/test-record.sh" || exit 1
# shellcheck source=lib/test-boot-lock.sh
. "$ROOT/scripts/lib/test-boot-lock.sh" || exit 1
T=$(mktemp -d "$ROOT/tmp/move-in.XXXXXX") || exit 1
NET=$(mktemp -d /tmp/mcms-mi-test.XXXXXX) || exit 1     # keys of the test SSH server
WORK="$T/repo"
export MC_CONFIG_DIR="$T/settings"     # nothing below reads yours
: >"$RESULT"

# Every result line goes to a file first, so that groups can run side by side.
LOG="$T/log.main"
say() { printf '%s\n' "$*" | sed -e "s|$T|<test folder>|g" -e "s|${HOME:-/nonexistent}|~|g" >>"$LOG"; }
pass() { say "PASS  $1"; }
fail() { say "FAIL  $1"; [ -z "${2:-}" ] || say "      $2"; }
skip() { say "SKIP  $1"; [ -z "${2:-}" ] || say "      $2"; }
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }
show() { cat "$@" | tee -a "$RESULT"; }

containers() { # containers PROJECT
  docker ps -a --no-trunc --filter "label=com.docker.compose.project=$1" --format '{{.ID}} {{.State}}' 2>/dev/null | sort
}
stop_sshd() { [ ! -f "$NET/pid" ] || kill "$(cat "$NET/pid")" 2>/dev/null; }
cleanup() {
  local id
  trap '' INT TERM
  # shellcheck disable=SC2046
  kill $(jobs -p) 2>/dev/null
  stop_sshd
  for id in $(docker ps -a -q --filter "label=com.docker.compose.project=$TEST_PROJECT" 2>/dev/null); do
    docker rm -f "$id" >/dev/null 2>&1
  done
  docker network rm "${TEST_PROJECT}_default" >/dev/null 2>&1
  chmod -R u+rwX "$T" 2>/dev/null
  case "$T" in "$ROOT"/tmp/move-in.??????) rm -rf "${T:?}" ;; esac
  case "$NET" in /tmp/mcms-mi-test.??????) rm -rf "${NET:?}" ;; esac
  boot_unlock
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
  printf 'Move to this Mac (make move-prepare, move-in, move-abort), %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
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
free_port() { # free_port FROM
  local p=$1
  while nc -z -G 1 127.0.0.1 "$p" >/dev/null 2>&1; do p=$((p + 1)); done
  printf '%s' "$p"
}
PORT=$(free_port 25620)

# --- The copies ------------------------------------------------------------------

new_copy() { # new_copy FOLDER
  mkdir -p "$1/config" "$1/scripts/lib" || exit 1
  cp "$ROOT/Makefile" "$ROOT/.gitignore" "$ROOT/VERSION" "$1/" && cp "$ROOT/config/versions.env" "$1/config/" &&
    cp "$ROOT"/scripts/*.sh "$1/scripts/" && cp "$ROOT"/scripts/lib/*.sh "$1/scripts/lib/" || exit 1
  sed "s/^name: .*/name: $TEST_PROJECT/" "$ROOT/compose.yaml" >"$1/compose.yaml"
  # Only the port on this Mac changes; the start gate of the copy expects it.
  sed "s/published: \"25565\"/published: \"$PORT\"/" "$ROOT/compose.minecraft.yaml" >"$1/compose.minecraft.yaml"
  sed -i '' 's/\$SRV_BIND:\$SRV_PORT/$SRV_BIND:'"$PORT"'/g' "$1/scripts/server.sh"
  # Stand-in preflight: the real one has its own tests. BAD_MAC makes it fail.
  cat >"$1/scripts/preflight.sh" <<'EOS'
#!/bin/bash
[ "${BASH_SOURCE[0]}" = "$0" ] || { detect_profile_role() { PF_ROLE=development; }; return 0; }
echo "stand-in preflight"
[ -z "${BAD_MAC:-}" ] || { echo "  FAIL  stand-in"; exit 1; }
EOS
  chmod +x "$1"/scripts/*.sh
}
new_copy "$WORK"
new_copy "$T/real"      # with the real isolated test server
if ! grep -qx "name: $TEST_PROJECT" "$WORK/compose.yaml" || ! grep -q "published: \"$PORT\"" "$WORK/compose.minecraft.yaml"; then
  fail "The copy has its own project name and port" "Nothing else was run."
  show "$LOG"
  finish
fi

# In the first copy the isolated server is a stand-in: it notes what it was given,
# and fails, or kills move-in, when told to.
cat >"$WORK/scripts/restore-test.sh" <<'EOS'
#!/bin/bash
printf '%s|%s|%s|%s\n' "${BACKUP##*/}" "$SIGN" "$SIGN_TEXT" "${ALLOW_VERSION_CHANGE:-unset}" >>"$MC_CONFIG_DIR/../proof"
[ "${KILL_AT:-}" != proof ] || { kill -9 "$PPID"; exit 1; }
[ -z "${BAD_WORLD:-}" ] || { echo "  FAIL  stand-in: no sign found"; exit 1; }
echo "stand-in isolated server"
EOS
# ... and move-in can be stopped at any point: "at NAME" does what AT_CMD says, or
# kills the command as a power cut would.
perl -0777 -i -pe '
  my $n = 0;
  $n += s/\nset -u\n/\nset -u\nat() { [ "\${KILL_AT:-}" = "\$1" ] || return 0; if [ -n "\${AT_CMD:-}" ]; then eval "\$AT_CMD"; else kill -9 \$\$; fi; }\n/;
  $n += s/(    refuse "The world record could not be written: \$WS_ERROR" "Run .make move-status.\."\n    return 1\n  fi\n)(\}\n\n# --- This Mac)/$1  at "\$1"\n$2/;
  $n += s/(mi_copy_local\(\) \{[^\n]*\n)/$1  [ "\${KILL_AT:-}" != half ] || { head -c 900 "\$MI_SOURCE\/\$1" >"\$2"; kill -9 \$\$; }\n/;
  $n += s/(mi_copy_net\(\) \{[^\n]*\n)/$1  at net-copy\n/;
  $n += s/(  unpack_backup "\$MI_INCOMING" )/  [ "\${KILL_AT:-}" != unpack ] || { tar -xzf "\$MI_ARCHIVE" -C "\$MI_INCOMING"; rm -f "\$MI_INCOMING\/data\/world\/level.dat"; kill -9 \$\$; }\n$1/;
  $n += s/(  pass "Recorded: the move is complete[^\n]*\n)/$1  at placed-record\n/;
  $n += s/(      pass "What was in the data folder is kept[^\n]*\n)/$1      at renamed\n/;
  $n += s/(    ws_remove_marker "\$SRV_DATA"\n)/$1    at marker-gone\n/;
  $n += s/(  world_state "\$SRV_DATA"\n  if \[ "\$SRV_STATE" != world \]; then\n    refuse "The world in the data)/  at in-place\n$1/;
  $n += s/(  if ! ws_update active )/  at before-active\n$1/;
  $n += s/(  if ! ws_update aborted )/  at before-abort\n$1/;
  $n += s/(  section "Release file"\n)/  at before-release\n$1/;
  $n == 12 or die "only $n of 12 stop points\n";' "$WORK/scripts/move-in.sh" && bash -n "$WORK/scripts/move-in.sh" ||
  { fail "The copy got its stop points" "Nothing else was run."; show "$LOG"; finish; }

# The old Mac: a stand-in for the command that identifies a Mac.
mkdir -p "$T/oldmac"
printf '#!/bin/bash\necho %s\n' "'  \"IOPlatformUUID\" = \"00000000-OLD\"'" >"$T/oldmac/ioreg"
chmod +x "$T/oldmac/ioreg"

# new_setup NAME [world]: settings, data, and backup folders of its own.
new_setup() {
  export MC_CONFIG_DIR="$T/s-$1/settings"
  HERE="$T/s-$1" DATA="$T/s-$1/data" STORE="$T/s-$1/backups" REC="$MC_CONFIG_DIR/world-state"
  mkdir -p "$MC_CONFIG_DIR" "$STORE" || exit 1
  sed -e "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$DATA|" -e "s|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=$STORE|" \
    -e 's|^MC_HEAP_SIZE=.*|MC_HEAP_SIZE=1G|' "$ROOT/.env.example" >"$MC_CONFIG_DIR/.env"
  [ "${2:-}" != world ] || { mkdir -p "$DATA/world" && printf 'level %s\n' "$1" >"$DATA/world/level.dat"; }
}
COPY=$WORK
mk() { OUT=$(make --no-print-directory -C "$COPY" "$@" </dev/null 2>&1); RC=$?; }
mk_typed() { # mk_typed WORDS TARGET...
  local words=$1
  shift
  OUT=$(printf '%s\n' "$words" | make --no-print-directory -C "$COPY" "$@" 2>&1)
  RC=$?
}
why() { printf 'exit %s: %s' "$RC" "$(printf '%s\n' "$OUT" | grep -A1 'FAIL' | head -3 | tr '\n' ' ')"; }
expect() { # expect NAME ok|refused PATTERN
  local good=1
  if [ "$2" = ok ]; then [ "$RC" -eq 0 ] || good=0; else [ "$RC" -ne 0 ] || good=0; fi
  [ "$good" -eq 1 ] && printf '%s\n' "$OUT" | grep -Eq -- "$3"
  check $? "$1" "$(why)"
}
record_of() { sed -n "s/^$1=//p" "$REC" 2>/dev/null | head -1; }
seal() { perl -MDigest::SHA=sha256_hex -0777 -ne 'print $_, "sum=", sha256_hex($_), "\n"'; }

ID1=11111111-1111-4111-8111-111111111111 ID2=22222222-2222-4222-8222-222222222222
NAME=mcms-20261226-120000-pre-move.tar.gz

# old_mac FOLDER CODE [KEY=VALUE...]: what make move-out leaves in its move
# folder. KEY=VALUE changes a line of the handoff file, which stays well formed.
old_mac() {
  local dir=$1 code=$2 s="$1.stage" kv i
  shift 2
  rm -rf "$s" "$dir"
  mkdir -p "$dir" "$s/data/world/region" "$s/data/config" || return 1
  printf 'level from the old Mac\n' >"$s/data/world/level.dat"
  i=0
  while [ "$i" -lt 20 ]; do head -c 3000 /dev/urandom >"$s/data/world/region/r.0.$i.mca"; i=$((i + 1)); done
  printf 'motd=x\n' >"$s/data/server.properties"
  printf '[{"uuid":"%s","name":"One"},{"uuid":"%s","name":"Two"}]' "$ID1" "$ID2" >"$s/data/whitelist.json"
  printf '[{"uuid":"%s","name":"One","level":4}]' "$ID1" >"$s/data/ops.json"
  {
    printf 'format=1\ncreated=2026-12-26T12:00:00Z\nlabel=pre-move\nrepository_version=0.1.1\ngit_commit=x\n'
    grep -E '^(MINECRAFT_IMAGE|MINECRAFT_VERSION|PAPER_BUILD|JAVA_MAJOR)=' "$ROOT/config/versions.env"
    printf 'world=world\nworld_id=%s\nrole=development\nfiles:\n' "$TEST_WORLD_ID"
    (cd "$s" && find data -type f -exec shasum -a 256 {} +)
  } >"$s/manifest.txt"
  COPYFILE_DISABLE=1 tar -czf "$dir/$NAME" -C "$s" manifest.txt data && (cd "$dir" && shasum -a 256 "$NAME" >"$NAME.sha256")
  write_handoff "$dir" "$code" "$s/data" ${1+"$@"}
}
write_handoff() { # write_handoff FOLDER CODE DATA [KEY=VALUE...]
  (
    dir=$1 code=$2 data=$3
    shift 3
    # shellcheck disable=SC2030
    PATH="$T/oldmac:$PATH"
    . "$ROOT/scripts/server.sh"
    set +u
    {
      printf 'format=mcms-handoff-1\nattempt=%s\nworld_id=%s\nfrom_mac=%s\ncreated=%s\nbackup=%s\nbackup_sha256=%s\n' \
        "$code" "$TEST_WORLD_ID" "$(ar_mac_id)" "$(ws_now)" "$NAME" "$(ar_sha "$dir/$NAME")"
      grep -E '^(MINECRAFT_IMAGE|MINECRAFT_VERSION|PAPER_BUILD|JAVA_MAJOR)=' "$ROOT/config/versions.env"
      printf 'allowlist_sha256=%s\noperators_sha256=%s\nsign=5 200 -5\nsign_text=Our sign = "here"\n' \
        "$(ws_accounts_sum "$data/whitelist.json" "$TEST_WORLD_ID")" "$(ws_accounts_sum "$data/ops.json" "$TEST_WORLD_ID")"
    } >"$dir/h"
    for kv in ${1+"$@"}; do sed -i '' "s|^${kv%%=*}=.*|$kv|" "$dir/h"; done
    seal <"$dir/h" >"$dir/$NAME.handoff"
    rm -f "$dir/h"
    ws_read_handoff "$dir/$NAME.handoff"
  ) || say "FAIL  The stand-in for the old Mac wrote a good handoff file"
}
open_move() { # open_move [KEY=VALUE...]: move-prepare here, move-out there
  mk move-prepare
  CODE=$(record_of attempt)
  OLD="$HERE/old/move"
  mkdir -p "$HERE/old"
  old_mac "$OLD" "$CODE" ${1+"$@"}
  OLD_SUM=$(tree_sum "$OLD")
}

# blocked WHAT: nobody can play here, and nothing makes a new world. BEFORE is the
# tree sum of the data folder that must still be there ("missing" for none).
blocked() {
  local bad="" s
  s=$(record_of state)
  [ "$s" != active ] || bad="$bad record-active"
  mk up
  [ "$RC" -ne 0 ] && printf '%s\n' "$OUT" | grep -q 'may not run the world now' || bad="$bad up($(why))"
  mk_typed "new world" data-init
  [ "$RC" -ne 0 ] && printf '%s\n' "$OUT" | grep -q 'may not run the world now' || bad="$bad data-init"
  [ -z "$(containers "$TEST_PROJECT")" ] || bad="$bad container"
  [ "$(tree_sum "$DATA")" = "$BEFORE" ] || bad="$bad data-folder"
  [ "$(tree_sum "$OLD")" = "$OLD_SUM" ] || bad="$bad old-mac-files"
  [ -z "$bad" ]
  check $? "  ${1:-play stays blocked, no new world, and the data is as it was}" "$bad"
}
# moved WHAT: the world of the old Mac is in the data folder, and may be played.
moved() {
  local bad=""
  [ "$(record_of state):$(record_of world_id):$(record_of attempt)" = "active:$TEST_WORLD_ID:none" ] || bad="$bad record($(record_of state))"
  [ "$(tree_sum "$DATA")" = "$(tree_sum "$OLD.stage/data")" ] || bad="$bad world"
  [ -z "$(ls -d "$DATA".incoming-* 2>/dev/null)" ] || bad="$bad waiting-copy-left"
  [ -z "$(ls "$STORE" | grep partial)" ] || bad="$bad partial-left"
  lock_free || bad="$bad lock-held"
  [ -z "$bad" ]
  check $? "  ${1:-the world of the old Mac is in place, and only now play is allowed}" "$bad"
}

# --- 2.3 make move-prepare ------------------------------------------------------------

prepare_group() {
  local code n s
  say "" && say "2.3 make move-prepare"
  new_setup prep
  mk move-in BACKUP=/nowhere/$NAME
  expect "move-in without an open move points to move-prepare" refused "make move-prepare"
  [ ! -e "$REC" ]
  check $? "  and writes no record"
  mk move-prepare
  expect "A new Mac: a move is opened" ok '^Destination code: [0-9a-f]{16}$'
  code=$(record_of attempt)
  [ "$(record_of state):$(record_of world_id)" = setup-incomplete:none ] && printf '%s\n' "$OUT" | grep -q "make move-out TO=$code"
  check $? "  the record blocks play, and the command for the old Mac has the same code"
  mk move-prepare
  [ "$RC" -eq 0 ] && [ "$(record_of attempt)" = "$code" ] && printf '%s\n' "$OUT" | grep -q "^Destination code: $code"
  check $? "Again: the same code, not a new one"
  BAD_MAC=1 mk move-status
  printf '%s\n' "$OUT" | grep -q "make move-in"
  check $? "make move-status names the next command"

  new_setup prep-bad
  export BAD_MAC=1
  mk move-prepare
  unset BAD_MAC
  expect "A Mac that is not ready yet is told so before the old Mac stops" ok 'Preflight does not pass'

  new_setup prep-active world
  test_record "$WORK" active
  n=$(cat "$REC")
  mk_typed "yes" move-prepare
  expect "On a Mac that runs a world it asks, and says that the old Mac needs move-out" refused 'make move-out'
  [ "$(cat "$REC")" = "$n" ]
  check $? "  any other answer changes nothing"
  mk_typed "close the world on this Mac" move-prepare
  expect "  with the typed words it goes on" ok '^Destination code'
  [ -f "$DATA/world/level.dat" ]
  check $? "  and the world stays where it is"

  new_setup prep-claimless world
  mk_typed "" move-prepare
  expect "A world without a record is not closed without the typed words" refused 'Not confirmed'
  [ ! -e "$REC" ]
  check $? "  no record is written"

  new_setup prep-back
  test_record "$WORK" handed-off "$TEST_WORLD_ID" "$(. "$WORK/scripts/server.sh" && ws_new_attempt)"
  mk move-prepare
  expect "A move back asks first whether the other move was completed" refused 'move-abort'
  mk_typed "the other Mac has the world now" move-prepare
  expect "  and then opens" ok '^Destination code'

  new_setup prep-trace
  mkdir "$DATA.incoming-0000000000000000"
  mk move-prepare
  expect "A lost record with files of a move here: refused" refused 'no world record, but files of a move'
  for s in retired placing creating; do
    new_setup "prep-$s"
    n=none
    [ "$s" = creating ] || n=$(. "$WORK/scripts/server.sh" && ws_new_attempt)
    test_record "$WORK" "$s" "$TEST_WORLD_ID" "$n"
    n=$(cat "$REC")
    mk_typed "close the world on this Mac" move-prepare
    [ "$RC" -ne 0 ] && [ "$(cat "$REC")" = "$n" ]
    check $? "In the state $s it refuses and changes nothing" "$(why)"
  done
  new_setup prep-damaged
  printf 'x' >"$REC"
  mk move-prepare
  [ "$RC" -ne 0 ] && [ "$(cat "$REC")" = x ]
  check $? "A damaged record is never replaced"
}

# --- 2.3 and 2.4 A good move, and what each gate refuses --------------------------------------

good_group() {
  say "" && say "2.3 and 2.4 A move from a folder"
  new_setup good world
  test_record "$WORK" active 33333333333333333333333333333333
  mk_typed "close the world on this Mac" move-prepare
  mv "$REC" "$REC.k" && cp "$REC.k" "$REC" && rm "$REC.k"
  CODE=$(record_of attempt)
  OLD="$HERE/old/move" && mkdir -p "$HERE/old"
  old_mac "$OLD" "$CODE"
  OLD_SUM=$(tree_sum "$OLD")
  BEFORE=$(tree_sum "$DATA")
  local was
  was=$(tree_sum "$HERE")
  mk move-in BACKUP="$OLD/$NAME" DRY_RUN=1
  expect "DRY_RUN=1 checks the files and says what would happen" ok 'Nothing was changed'
  [ "$(tree_sum "$HERE")" = "$was" ]
  check $? "  and changes nothing"
  mk move-in
  expect "Without FROM or BACKUP it asks where the files are" refused 'Say where they are'
  mk move-in BACKUP="$OLD/$NAME"
  expect "make move-in passes all five gates" ok '^move-in: done'
  printf '%s\n' "$OUT" | grep '^Gate' | tr '\n' '|' | grep -q '^Gate 1 of 5.*Gate 2 of 5.*Gate 3 of 5.*Gate 4 of 5.*Gate 5 of 5'
  check $? "  in order"
  moved
  [ "$(cat "$HERE/proof")" = "$NAME|5 200 -5|Our sign = \"here\"|unset" ]
  check $? "  the isolated server got this backup, the sign, and its words" "$(cat "$HERE/proof" 2>/dev/null)"
  [ "$(tree_sum "$(ls -d "$DATA".before-move-*)")" = "$BEFORE" ]
  check $? "  the world that was here before is kept, unchanged"
  [ -f "$STORE/$NAME" ] && [ -f "$STORE/$NAME.sha256" ] && [ -f "$STORE/$NAME.handoff" ] && [ "$(tree_sum "$OLD")" = "$OLD_SUM" ]
  check $? "  the three files are in the backup folder, and the source is unchanged"
  mk move-in BACKUP="$OLD/$NAME"
  expect "Once more: complete already, nothing to do" ok 'complete already'
  mk move-abort
  expect "After a completed move no release file is written" refused 'no release file is written'
  [ -z "$(ls "$STORE" | grep release)" ] && [ "$(record_of state)" = active ]
  check $? "  and the record stays active"

  new_setup inplace
  open_move
  cp "$OLD"/mcms-* "$STORE/"
  BEFORE=missing
  mk move-in
  expect "Files that are in the backup folder already are used" ok '^move-in: done'
  moved
}

# refusal KIND WORDS PATTERN: sets a fault up, sees it refused with play blocked,
# then the good files finish the move.
refusal() {
  local kind=$1 what=$2 pattern=$3 src other
  new_setup "r-$kind"
  src="$HERE/usb"
  other=$(. "$WORK/scripts/server.sh" && ws_new_attempt)
  open_move
  BEFORE=missing
  cp -R "$OLD" "$src"
  case "$kind" in
    cut) head -c 20000 "$OLD/$NAME" >"$src/$NAME" ;;
    byte | byte-sum)
      perl -0777 -i -pe 'substr($_, 5000, 1) ^= "\x01"' "$src/$NAME"
      [ "$kind" = byte ] || (cd "$src" && shasum -a 256 "$NAME" >"$NAME.sha256")
      ;;
    sum) printf '%064d  %s\n' 0 "$NAME" >"$src/$NAME.sha256" ;;
    no-handoff) rm "$src/$NAME.handoff" ;;
    no-sum) rm "$src/$NAME.sha256" ;;
    cut-handoff) head -c 300 "$OLD/$NAME.handoff" >"$src/$NAME.handoff" ;;
    other-code) write_handoff "$src" "$other" "$OLD.stage/data" ;;
    this-mac) write_handoff "$src" "$CODE" "$OLD.stage/data" "from_mac=$(. "$WORK/scripts/server.sh" && ar_mac_id)" ;;
    versions) write_handoff "$src" "$CODE" "$OLD.stage/data" PAPER_BUILD=272 ;;
    world) write_handoff "$src" "$CODE" "$OLD.stage/data" world_id=22222222222222222222222222222222 ;;
    players) write_handoff "$src" "$CODE" "$OLD.stage/data" "allowlist_sha256=$(printf x | shasum -a 256 | cut -c1-64)" ;;
    operators) write_handoff "$src" "$CODE" "$OLD.stage/data" "operators_sha256=$(printf x | shasum -a 256 | cut -c1-64)" ;;
    renamed) for other in "" .sha256 .handoff; do mv "$src/$NAME$other" "$src/mcms-20261226-120001-pre-move.tar.gz$other"; done ;;
    preflight) export BAD_MAC=1 ;;
    sign) export BAD_WORLD=1 ;;
    running)
      docker create --name "$TEST_PROJECT-run" --label "com.docker.compose.project=$TEST_PROJECT" --label com.docker.compose.service=minecraft \
        --entrypoint sleep "$IMAGE" 300 >/dev/null && docker start "$TEST_PROJECT-run" >/dev/null
      ;;
  esac
  if [ "$kind" = renamed ]; then mk move-in BACKUP="$src/mcms-20261226-120001-pre-move.tar.gz"; else mk move-in BACKUP="$src/$NAME"; fi
  unset BAD_MAC BAD_WORLD
  if [ "$kind" = running ]; then docker rm -f "$TEST_PROJECT-run" >/dev/null 2>&1; fi
  expect "$what: refused" refused "$pattern"
  printf '%s\n' "$OUT" | grep -q 'STOPPED at "' && printf '%s\n' "$OUT" | grep -q "run the same 'make move-in' command again"
  check $? "  the message names the step and the retry"
  [ -z "$(ls "$STORE" | grep partial)" ] || fail "  no unfinished copy is left"
  blocked
  mk move-in BACKUP="$OLD/$NAME"
  expect "  the good files then finish the move" ok '^move-in: done'
  moved
}

# --- Stopped at every step -----------------------------------------------------------------------

killed() { # killed POINT WORDS [with a world here before]
  local at=$1 what=$2 s
  new_setup "k-$at" ${3:+world}
  if [ -n "${3:-}" ]; then test_record "$WORK" active; mk_typed "close the world on this Mac" move-prepare; fi
  open_move
  BEFORE=$(tree_sum "$DATA")
  OLDER=$BEFORE
  export KILL_AT=$at
  mk move-in BACKUP="$OLD/$NAME"
  unset KILL_AT
  s=$(record_of state)
  [ "$RC" -ne 0 ] && ! printf '%s\n' "$OUT" | grep -q '^move-in: done'
  check $? "$what: stopped there (record: $s)"
  case "$at" in
    renamed) BEFORE=missing ;;
    in-place | before-active) BEFORE=$(tree_sum "$OLD.stage/data") ;;
  esac
  blocked
  case "$s" in
    placing)
      mk move-abort
      expect "  it can no longer be given up" refused 'can no longer be given up'
      [ -z "$(ls "$STORE" | grep release)" ] || fail "  no release file"
      ;;
  esac
  # As the message says, the same command; and without the drive, when the files
  # are here already.
  if [ -f "$STORE/$NAME.handoff" ]; then mk move-in; else mk move-in BACKUP="$OLD/$NAME"; fi
  expect "  the same command finishes the move" ok '^move-in: done'
  moved
  if [ -n "${3:-}" ]; then
    [ "$(tree_sum "$(ls -d "$DATA".before-move-*)")" = "$OLDER" ]
    check $? "  the world that was here before is kept, unchanged"
  fi
}

# A move back to a Mac that gave its world away before: its marker is in the place
# of the data folder, next to the folder of that move.
back_killed() { # back_killed POINT WORDS
  local at=$1 what=$2 other kept
  new_setup "back-$at" world
  other=$(. "$WORK/scripts/server.sh" && ws_new_attempt)
  kept="$DATA.moved-20261201-120000-$other"
  mv "$DATA" "$kept"
  (. "$WORK/scripts/server.sh" && ws_write_marker "$DATA" "$other" "$TEST_WORLD_ID")
  OLDER=$(tree_sum "$kept")
  BEFORE=$(tree_sum "$DATA")
  test_record "$WORK" handed-off "$TEST_WORLD_ID" "$other"
  mk_typed "the other Mac has the world now" move-prepare
  expect "Back: move-prepare goes on with the marker there" ok '^Destination code'
  open_move
  is_marker "$WORK" "$DATA" "$other"
  check $? "  and leaves it in place"
  mk move-in BACKUP="$OLD/$NAME" DRY_RUN=1
  expect "  DRY_RUN=1 goes through" ok 'Nothing was changed'
  KILL_AT=$at mk move-in BACKUP="$OLD/$NAME"
  [ "$RC" -ne 0 ] && [ "$(record_of state)" = placing ]
  check $? "$what: stopped there"
  case "$at" in
    marker-gone) BEFORE=missing ;;
    before-active) BEFORE=$(tree_sum "$OLD.stage/data") ;;
  esac
  blocked
  mk move-in
  expect "  the same command finishes the move" ok '^move-in: done'
  moved
  [ "$(tree_sum "$kept")" = "$OLDER" ] && [ -z "$(ls -d "$DATA".before-move-* 2>/dev/null)" ]
  check $? "  the folder of the earlier move is kept, and the marker is gone"
}

damage_group() {
  say "" && say "Damage between two runs"
  new_setup damage
  open_move
  BEFORE=missing
  KILL_AT=check-world mk move-in BACKUP="$OLD/$NAME"
  perl -0777 -i -pe 'substr($_, 5000, 1) ^= "\x01"' "$STORE/$NAME"
  mk move-in
  expect "A copy that was damaged after it arrived is noticed" refused 'or are damaged'
  mk move-in BACKUP="$OLD/$NAME"
  expect "  the good file takes its place" ok '^move-in: done'
  [ -n "$(ls "$STORE" | grep "^$NAME.damaged-")" ]
  check $? "  and the damaged one is kept under another name"
  moved

  new_setup damage2 world
  test_record "$WORK" active
  mk_typed "close the world on this Mac" move-prepare
  open_move
  BEFORE=$(tree_sum "$DATA")
  KILL_AT=placed-record mk move-in BACKUP="$OLD/$NAME"
  rm -rf "$DATA.incoming-$CODE"
  mk move-in
  expect "The waiting copy is gone at the last step: it is unpacked again" ok '^move-in: done'
  moved
  [ "$(tree_sum "$(ls -d "$DATA".before-move-*)")" = "$BEFORE" ]
  check $? "  and the world that was here is not taken for the moved one"

  new_setup changed
  open_move
  BEFORE=missing
  AT_CMD='printf changed >>"$MI_INCOMING/data/world/level.dat"' KILL_AT=complete mk move-in BACKUP="$OLD/$NAME"
  expect "The waiting copy changes after it was checked: refused" refused 'changed since it was checked'
  blocked
  AT_CMD='sed -i "" s/^state=.*/state=aborted/ "$WS_FILE"' KILL_AT=complete mk move-in
  expect "The record is damaged on the way: refused" refused 'The world record'
  [ "$(record_of state)" != active ] && [ ! -e "$DATA" ]
  check $? "  and the world is not put in place"

  new_setup locked
  open_move
  BEFORE=missing
  lock_hold
  mk move-in BACKUP="$OLD/$NAME"
  expect "While another move command runs: refused" refused 'Another command is working with the world'
  ! lock_free
  check $? "  and the lock of the other one stays"
  lock_drop
  docker create --name "$TEST_PROJECT-old" --label "com.docker.compose.project=$TEST_PROJECT" --label com.docker.compose.service=minecraft \
    --entrypoint sleep "$IMAGE" 1 >/dev/null
  mk move-in BACKUP="$OLD/$NAME"
  expect "A stopped server container is removed, so that Docker Desktop cannot start it" ok 'Removed the stopped server container'
  [ -z "$(containers "$TEST_PROJECT")" ]
  check $? "  none is left"
  moved
}

# --- 2.5 make move-abort ------------------------------------------------------------------------------

abort_group() {
  local rel n
  say "" && say "2.5 make move-abort"
  read_release() { (. "$WORK/scripts/server.sh" && set +u && ws_read_release "$1" && printf '%s %s %s' "$(ws_doc_get attempt)" "$(ws_doc_get world_id)" "$([ "$(ws_doc_get from_mac)" = "$(ar_mac_id)" ] && echo this)"); }
  new_setup ab-early
  mk move-abort
  expect "Without a move there is nothing to give up" refused 'no move to give up'
  open_move
  mk move-abort
  expect "Before any file arrived" ok 'move-abort: done'
  rel="$STORE/mcms-$CODE.release"
  [ "$(read_release "$rel")" = "$CODE none this" ] && [ "$(record_of state)" = aborted ]
  check $? "  the release file names the attempt, and the record says aborted"
  BEFORE=missing
  blocked
  mk move-in BACKUP="$OLD/$NAME"
  expect "The attempt is refused from then on, also with its good files" refused 'may not run the world now'

  new_setup ab-late world
  test_record "$WORK" active
  mk_typed "close the world on this Mac" move-prepare
  open_move
  BEFORE=$(tree_sum "$DATA")
  KILL_AT=complete mk move-in BACKUP="$OLD/$NAME"
  [ -d "$DATA.incoming-$CODE" ] || fail "  (the waiting copy is there)"
  rel="$STORE/mcms-$CODE.release"
  KILL_AT=before-abort mk move-abort
  [ "$(record_of state)" = setup-incomplete ] && [ ! -e "$rel" ]
  check $? "Stopped before the record: the move is still open, and there is no release file"
  KILL_AT=before-release mk move-abort
  [ "$(record_of state)" = aborted ] && [ ! -e "$rel" ]
  check $? "Stopped after the record: given up, no release file yet"
  blocked
  mk move-abort
  expect "Again: the release file is written" ok 'move-abort: done'
  [ "$(read_release "$rel")" = "$CODE $TEST_WORLD_ID this" ] && [ -z "$(ls -d "$DATA".incoming-* 2>/dev/null)" ]
  check $? "  it names the world, and no copy is left here"
  n=$(cat "$rel")
  mk move-abort
  [ "$RC" -eq 0 ] && [ "$(cat "$rel")" = "$n" ]
  check $? "Once more: the same file"
  printf x >"$rel"
  mk move-abort
  [ "$RC" -eq 0 ] && [ "$(read_release "$rel")" = "$CODE $TEST_WORLD_ID this" ]
  check $? "A damaged release file is written anew"
  rm "$rel"
  n=$(record_of attempt)
  mk move-prepare
  expect "A new move can start" ok '^Destination code'
  [ "$(record_of attempt)" != "$n" ] && [ "$(read_release "$rel")" = "$n $TEST_WORLD_ID this" ]
  check $? "  with another code, and the release file of the last one is there"
  mk move-in BACKUP="$OLD/$NAME"
  expect "  the files of the attempt that was given up are refused" refused 'for another move'
  blocked
}

# --- 2.6 The copy over the network -------------------------------------------------------------------------

start_sshd() { /usr/sbin/sshd -f "$NET/cfg" -E "$NET/log" && sleep 1; }
sshd_only_on() { # sshd_only_on ADDRESS: starts the server there and nowhere else
  sed "s/^ListenAddress .*/ListenAddress $1/" "$NET/cfg" >"$NET/cfg.new" && mv "$NET/cfg.new" "$NET/cfg"
  start_sshd && nc -z "$1" "$SSH_PORT" >/dev/null 2>&1
}
net_group() {
  local me from n s print
  say "" && say "2.6 The copy over the network, from a test SSH server on this Mac only"
  new_setup net
  SSH_PORT=$(free_port 22900)
  me=$(id -un)
  ssh-keygen -q -t ed25519 -N '' -f "$NET/host" && ssh-keygen -q -t ed25519 -N '' -f "$NET/other" && ssh-keygen -q -t ed25519 -N '' -f "$NET/user"
  cp "$NET/user.pub" "$NET/allowed"
  cat >"$NET/cfg" <<EOS
Port $SSH_PORT
ListenAddress 127.0.0.1
HostKey $NET/host
AuthorizedKeysFile $NET/allowed
PidFile $NET/pid
UsePAM no
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
Subsystem sftp internal-sftp
ForceCommand internal-sftp
AllowTcpForwarding no
EOS
  # Stand-ins that only add the port, and a key in the place of the password.
  mkdir -p "$NET/bin"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>%s/calls\nexec /usr/bin/ssh -p %s -i %s/user -o IdentitiesOnly=yes -o PubkeyAuthentication=yes -o PreferredAuthentications=publickey "$@"\n' "$NET" "$SSH_PORT" "$NET" >"$NET/bin/ssh"
  printf '#!/bin/bash\n[ ! -e %s/liar ] || { sed "s/^/[localhost]:%s /" %s/other.pub; exit; }\nexec /usr/bin/ssh-keyscan -p %s "$@"\n' "$NET" "$SSH_PORT" "$NET" "$SSH_PORT" >"$NET/bin/ssh-keyscan"
  chmod +x "$NET/bin/ssh" "$NET/bin/ssh-keyscan"
  # shellcheck disable=SC2031
  PATH="$NET/bin:$PATH"
  open_move
  BEFORE=missing
  from="$me@localhost:$OLD"
  n=$(ls -d /tmp/mcms-move.* 2>/dev/null)

  mk move-in FROM="$from"
  expect "An old Mac that does not answer: refused" refused 'does not answer'
  blocked
  # "localhost" has two addresses, and which one comes first depends on the network
  # of the day. The name must work when only one of them answers, whichever it is.
  print=$(ssh-keygen -lf "$NET/host.pub" | awk '{ print $2 }' | sed 's/[+/]/./g')
  if ! sshd_only_on ::1; then
    skip "The rest of the network copy" "The test SSH server could not start on IPv6."
    return
  fi
  mk move-in FROM="$from" DRY_RUN=1
  expect "An old Mac that answers only on IPv6 is found" ok "$print"
  stop_sshd
  sleep 1
  if ! sshd_only_on 127.0.0.1; then
    skip "The rest of the network copy" "The test SSH server could not start."
    return
  fi
  mk move-in FROM="$from" DRY_RUN=1
  expect "An old Mac that answers only on IPv4 is found" ok "$print"
  for s in "-oProxyCommand=x@y" "a@-b" "a b@c" "a@b;c" "nobody" "$me@localhost:../x" "$me@localhost:x;y" "$me@localhost:\$x" "$me@localhost:-x"; do
    OUT=$(cd "$WORK" && FROM="$s" ./scripts/move-in.sh in </dev/null 2>&1)
    [ $? -eq 2 ] || fail "FROM=$s is refused" "$(printf '%s\n' "$OUT" | head -2)"
  done
  [ ! -s "$NET/calls" ]
  check $? "A FROM that is no user, host, and plain folder is refused before anything connects"
  s=$(tree_sum "$HERE")
  mk move-in FROM="$from" DRY_RUN=1
  expect "DRY_RUN=1 shows the fingerprint and connects no further" ok "$print"
  [ "$(tree_sum "$HERE")" = "$s" ] && [ ! -s "$NET/calls" ]
  check $? "  and changes nothing"
  mk_typed "yes" move-in FROM="$from"
  expect "Without the typed confirmation of the fingerprint: refused" refused 'do not type a password'
  [ ! -s "$NET/calls" ]
  check $? "  no sign-in was tried"
  touch "$NET/liar"
  mk_typed "the fingerprints match" move-in FROM="$from"
  expect "Another key than the one that was compared: refused" refused 'shows another fingerprint'
  rm "$NET/liar"
  cp "$NET/other.pub" "$NET/allowed"
  mk_typed "the fingerprints match" move-in FROM="$from"
  expect "A sign-in that is not accepted: refused" refused 'did not accept the user or the password'
  cp "$NET/user.pub" "$NET/allowed"
  mk_typed "the fingerprints match" move-in FROM="$me@localhost:$HERE/nowhere"
  expect "No handoff file there: refused" refused 'has no handoff file'
  mv "$OLD/$NAME.handoff" "$HERE/keep"
  write_handoff "$OLD" "$(. "$WORK/scripts/server.sh" && ws_new_attempt)" "$OLD.stage/data"
  mk_typed "the fingerprints match" move-in FROM="$from"
  expect "Only the handoff file of another move: refused" refused 'but not for this move'
  mv "$OLD/$NAME.handoff" "$OLD/mcms-20261220-120000-pre-move.tar.gz.handoff"
  mv "$HERE/keep" "$OLD/$NAME.handoff"
  mv "$OLD/$NAME" "$HERE/keep"
  mk_typed "the fingerprints match" move-in FROM="$from"
  expect "The backup is missing there: refused" refused 'does not have the file'
  head -c 20000 "$HERE/keep" >"$OLD/$NAME"
  mk_typed "the fingerprints match" move-in FROM="$from"
  expect "The backup is cut off there: refused" refused 'does not match the handoff file'
  mv "$HERE/keep" "$OLD/$NAME"
  export AT_CMD="for p in \$(pgrep -P \$(cat '$NET/pid')); do pkill -9 -P \$p; kill -9 \$p; done; kill \$(cat '$NET/pid'); sleep 2" KILL_AT=net-copy
  mk_typed "the fingerprints match" move-in FROM="$from"
  unset AT_CMD KILL_AT
  expect "The connection is lost during the copy: refused" refused 'connection to the old Mac was lost'
  [ -z "$(ls "$STORE")" ]
  check $? "Nothing of these is left in the backup folder" "$(ls "$STORE" | head -3 | tr '\n' ' ')"
  OLD_SUM=$(tree_sum "$OLD")
  blocked
  nc -z 127.0.0.1 "$SSH_PORT" || start_sshd
  : >"$NET/calls"
  mk_typed "the fingerprints match" move-in FROM="$from"
  expect "The same command then fetches the files and finishes the move" ok '^move-in: done'
  moved
  [ "$(grep -c -- '-f -N' "$NET/calls")" = 1 ]
  check $? "  with one sign-in"
  [ ! -e "$STORE/mcms-20261220-120000-pre-move.tar.gz.handoff" ]
  check $? "  and only the files of this move"
  [ "$(ls -d /tmp/mcms-move.* 2>/dev/null)" = "$n" ] && ! pgrep -f 'ssh.*/tmp/mcms-move' >/dev/null
  check $? "No connection and no temporary file is left"
  ! grep -rqF "@localhost" "$MC_CONFIG_DIR" "$STORE" 2>/dev/null
  check $? "The user and the address are saved nowhere"

  new_setup net2
  open_move
  BEFORE=missing
  cp "$OLD"/mcms-* "$STORE/"
  : >"$NET/calls"
  mk move-in FROM="$me@localhost:$OLD"
  expect "When the files are here already, nothing is fetched" ok '^move-in: done'
  [ ! -s "$NET/calls" ]
  check $? "  and no connection is made"
  stop_sshd
}

# --- With real servers -------------------------------------------------------------------------------------------

boot_blocker() {
  local f eula=1 total used
  for f in "$REAL_ENV" "$ROOT/.env" "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)/../.env"; do
    [ ! -r "$f" ] || { sed -n 's/^MINECRAFT_EULA=//p' "$f" | tail -1 | tr -d '\r' | grep -qix true && eula=0; break; }
  done
  [ "$eula" -eq 0 ] || { echo "The Minecraft EULA is not accepted in your .env."; return; }
  total=$(($(docker info --format '{{.MemTotal}}') / 1048576))
  used=$(docker stats --no-stream --format '{{.MemUsage}}' | awk '{ v = $1 + 0; if ($1 ~ /GiB/) v *= 1024; else if ($1 !~ /MiB/) v = 0; u += v } END { printf "%d", u }')
  [ $((total - used)) -ge 2500 ] || echo "Docker has only $((total - used)) MB free; a test server needs 2500 MB."
}
in_server() { docker exec "$(docker ps -q --filter "label=com.docker.compose.project=$TEST_PROJECT")" rcon-cli "$@" 2>&1; }
boot_group() {
  local arch p n
  say "" && say "With real servers: a world with a sign, moved to a second settings folder (port $PORT)"
  COPY="$T/real"
  new_setup boot-old
  sed -i '' 's/^MINECRAFT_EULA=.*/MINECRAFT_EULA=TRUE/' "$MC_CONFIG_DIR/.env"
  mk_typed "new world" data-init
  expect "The old Mac makes a world" ok 'data-init: done'
  [ "$RC" -eq 0 ] || return
  mk up
  in_server "forceload add 5 5" >/dev/null
  sleep 3
  in_server 'setblock 5 200 5 minecraft:oak_sign{front_text:{messages:["moved sign","","",""]}}' >/dev/null
  in_server "forceload remove 5 5" >/dev/null
  mk stop
  mk backup LABEL=pre-move
  expect "  and backs it up" ok '^saved: '
  (cd "$COPY" && docker compose --env-file "$MC_CONFIG_DIR/.env" down >/dev/null 2>&1)
  arch=$(ls "$STORE"/mcms-*-pre-move.tar.gz)
  TEST_WORLD_ID=$(record_of world_id)
  NAME=${arch##*/}
  p="$STORE" n="$DATA"

  new_setup boot-new
  sed -i '' 's/^MINECRAFT_EULA=.*/MINECRAFT_EULA=TRUE/' "$MC_CONFIG_DIR/.env"
  mk move-prepare
  CODE=$(record_of attempt)
  OLD="$HERE/usb" && mkdir "$OLD"
  cp "$arch" "$arch.sha256" "$OLD/"
  OLD_SUM=
  write_handoff "$OLD" "$CODE" "$n" "sign=5 200 5" "sign_text=another sign"
  OLD_SUM=$(tree_sum "$OLD")
  BEFORE=missing
  mk move-in BACKUP="$OLD/$NAME"
  expect "The sign in the world is another one: gate 3 refuses" refused "the text is not 'another sign'"
  blocked
  # The good files, and the run is killed while the isolated server is up.
  write_handoff "$OLD" "$CODE" "$n" "sign=5 200 5" "sign_text=moved sign"
  OLD_SUM=$(tree_sum "$OLD")
  rm -f "$STORE"/mcms-*
  make --no-print-directory -C "$COPY" move-in BACKUP="$OLD/$NAME" </dev/null >"$T/killed.log" 2>&1 &
  n=0
  while [ "$n" -lt 120 ] && ! grep -q 'Waiting until the world is loaded' "$T/killed.log"; do sleep 1; n=$((n + 1)); done
  p=$(cat "$MC_CONFIG_DIR/.world-lock" 2>/dev/null)
  # The isolated server's script first: nothing cleans up, as after a power cut.
  # shellcheck disable=SC2046
  [ -n "$p" ] && kill -9 $(pgrep -P "$p") "$p" 2>/dev/null
  wait $! 2>/dev/null
  [ -n "$(docker ps -q --filter 'name=^mcms-restore-')" ]
  check $? "Killed while the isolated server runs: that server is left over"
  [ -z "$(docker ps --filter 'name=^mcms-restore-' --format '{{.Ports}}' | grep -- '->')" ]
  check $? "  nobody can join it: it has no port on this Mac"
  blocked
  mk move-in BACKUP="$OLD/$NAME"
  expect "The same command finishes the move, with the sign read in the isolated server" ok '^move-in: done'
  printf '%s\n' "$OUT" | grep -q 'an interrupted run left behind' && [ -z "$(docker ps -a -q --filter 'name=^mcms-restore-')" ]
  check $? "  the server that was left over is removed"
  printf '%s\n' "$OUT" | grep -q 'PASS  Sign at 5 200 5 (overworld): .*moved sign'
  check $? "  the sign is there"
  [ "$(record_of state):$(record_of world_id)" = "active:$TEST_WORLD_ID" ]
  check $? "  this Mac may run the world, with the same world ID"
  mk up
  expect "make up starts the moved world" ok '^ready: '
  if [ "$RC" -eq 0 ]; then
    in_server "forceload add 5 5" >/dev/null
    sleep 3
    in_server "data get block 5 200 5 front_text.messages" | grep -q 'moved sign'
    check $? "  with the sign"
    mk move-prepare
    expect "While the server runs, no new move is opened" refused 'make stop'
    mk stop
  fi
  (cd "$COPY" && docker compose --env-file "$MC_CONFIG_DIR/.env" down >/dev/null 2>&1)
}

# --- Run ---------------------------------------------------------------------------------------------------------------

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
several() { # several PREFIX FUNCTION: one group for each line KIND|WORDS|MORE, eight at a time
  local prefix=$1 fn=$2 a b c names="" n=0
  while IFS='|' read -r a b c; do
    group "$prefix-$a" "$fn" "$a" "$b" "$c"
    names="$names $prefix-$a"
    n=$((n + 1))
    # shellcheck disable=SC2086
    if [ $((n % 8)) -eq 0 ]; then gather $names; names=""; fi
  done
  # shellcheck disable=SC2086
  [ -z "$names" ] || gather $names
}

echo "(results are printed in blocks)"
names=""
if runs basic; then
  group prepare prepare_group
  group good good_group
  group abort abort_group
  group damage damage_group
  names="prepare good abort damage"
fi
if runs net; then
  group net net_group
  names="$names net"
fi
# shellcheck disable=SC2086
gather $names

if runs gates; then
printf '\n2.3 and 2.4 What each gate refuses, and the retry\n' | tee -a "$RESULT"
several r refusal <<EOF
cut|A backup that is cut off|does not match the handoff file
byte|A backup with one changed byte|does not match the handoff file
byte-sum|The same, with a checksum file made for it|does not match the handoff file
sum|A checksum file for another backup|checksum file does not match
no-handoff|No handoff file|Missing or not readable: .*handoff
no-sum|No checksum file|Missing or not readable: .*sha256
cut-handoff|A cut-off handoff file|damaged or incomplete
other-code|A handoff file for another code|for another move
this-mac|A handoff file that this Mac wrote|written on this Mac
versions|An old Mac with another Paper build|other versions
world|A backup of another world than the handoff file names|another world
players|Another allowlist than on the old Mac|allowlist or the operators
operators|Other operators than on the old Mac|allowlist or the operators
renamed|Renamed files|belongs to another backup
preflight|A Mac that does not pass preflight|Preflight did not pass
sign|A world that the isolated server does not prove|not proven
EOF
# This one makes a container of the shared project, so it runs alone.
several r refusal <<EOF
running|A server that runs on this Mac|make stop
EOF
fi

if runs stops; then
printf '\nStopped at every step, as by a power cut\n' | tee -a "$RESULT"
several k killed <<EOF
preflight|At gate 1|
copy-files|Before the copy|
half|Halfway through the copy|
check-backup|At gate 2|
unpack|While unpacking|
check-world|At gate 3|
proof|While the isolated server runs|
check-handoff|At gate 4|
complete|At gate 5, before it is recorded|
placed-record|Right after gate 5 is recorded|world
renamed|After the old folder was renamed|world
in-place|After the world was put in place|world
before-active|Before the record opens play|world
EOF
several b back_killed <<EOF
placed-record|Right after the last gate|
marker-gone|When the marker has made room|
before-active|When the world is in place|
EOF
fi

LOG="$T/log.boot0"
: >"$LOG"
blocker=""
if ! runs boot; then
  blocker="--no-boot was given."
elif ! boot_lock; then
  blocker="Another suite kept its test server running for too long."
else
  blocker=$(boot_blocker)
fi
if [ "${1:-}" = --part ] && ! runs boot; then
  :
elif [ -n "$blocker" ]; then
  say "" && skip "With real servers" "$blocker"
  show "$LOG"
else
  printf '\n(booting test servers next to yours; this takes a few minutes)\n'
  group boot boot_group
  gather boot
  boot_unlock
fi

LOG="$T/log.end"
say "" && say "Your own setup"
[ "$(containers "$REAL_PROJECT")" = "$REAL_BEFORE" ]
check $? "Your server container is as it was"
[ "$(real_settings_sum)" = "$REAL_SETTINGS_BEFORE" ]
check $? "Your settings folder is as it was"
[ -z "$(containers "$TEST_PROJECT")" ]
check $? "No test container is left"
! grep -Eq '/Users/|IOPlatformUUID|@localhost' "$RESULT"
check $? "The results name no home folder, user, or address"
show "$LOG"
finish

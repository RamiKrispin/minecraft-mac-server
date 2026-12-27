#!/bin/bash
# Tests for the block on play (v0.1.1, steps 1.1 to 1.5, ADR-014): the world
# record, the handoff and release files, make up, make data-init, make restore,
# make world-claim, make move-status, and the state in make inspect and health.
#
# Usage:  scripts/test-play-block.sh            everything, about 4 minutes
#         scripts/test-play-block.sh --no-boot  without the part that boots a
#                                               server, about a minute
#
# Your server keeps running. Everything happens in a temporary copy of the
# repository under tmp/, with its own Compose project, settings folder, data
# folder, and a free port. Your .env, record, world, backups, and server are
# never changed; the last checks confirm it. Only the line MINECRAFT_EULA in your
# .env is read: the boot part needs your own acceptance.
#
# Needs Docker Desktop running and the pinned image on this Mac. Must run on the
# stock macOS /bin/bash 3.2. Results: tmp/test-results/ (ignored by Git).

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
REAL_PROJECT=minecraft-mac-server
TEST_PROJECT="mcms-pb-$$"
RESULT_REL="tmp/test-results/play-block-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"
BOOT=1
case "$#:${1:-}" in
  0:) ;;
  1:--no-boot) BOOT=0 ;;
  *) echo "Usage: scripts/test-play-block.sh [--no-boot]" >&2; exit 2 ;;
esac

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
T=$(mktemp -d "$ROOT/tmp/play-block.XXXXXX") || exit 1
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
  chmod -R u+rwX "$T" 2>/dev/null
  case "$T" in "$ROOT"/tmp/play-block.??????) rm -rf "${T:?}" ;; esac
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
  printf 'Block on play (scripts/lib/world-state.sh, make up, data-init, restore, world-claim), %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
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
PORT=25600
while nc -z -G 1 127.0.0.1 "$PORT" >/dev/null 2>&1 && [ "$PORT" -lt 25620 ]; do PORT=$((PORT + 1)); done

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

# --- 1.1 The formats ----------------------------------------------------------------

unit() {
  local s w a st bad ids id i n
  . "$WORK/scripts/server.sh"
  set +u
  # The suite's own result lines, not the ones of server.sh.
  pass() { say "PASS  $1"; }
  fail() { say "FAIL  $1"; [ -z "${2:-}" ] || say "      $2"; }
  say "1.1 The record and the two files of a move"
  load() { ws_load; printf '%s' "$WS_STATUS"; }

  bad=""
  for s in active:$W2:none creating:$W2:none setup-incomplete:none:$ATT placing:$W2:$ATT retired:$W2:$ATT handed-off:$W2:$ATT aborted:none:$ATT aborted:$W2:$ATT; do
    IFS=: read -r st w a <<<"$s"
    rm -f "$WS_FILE"
    ws_create "$st" "$w" "$a" some-step || bad="$bad $st(write)"
    [ "$(load)" = ok ] || bad="$bad $st(read)"
    ws_load
    [ "$WS_STATE:$WS_WORLD:$WS_ATTEMPT:$WS_STEP" = "$st:$w:$a:some-step" ] || bad="$bad $st(values)"
    if [ "$st" = active ]; then ws_allows_play || bad="$bad active-blocked"; else ! ws_allows_play || bad="$bad $st-PLAYS"; fi
  done
  [ -z "$bad" ]
  check $? "Every state is written and read back, and only active allows play" "$bad"
  [ "$(stat -f %Lp "$WS_FILE")" = 600 ] && [ -z "$(ls -A "$SETTINGS_DIR" | grep '^\.world-state')" ]
  check $? "The record is readable only by you, and no temporary file is left"

  bad=""
  for s in active:none:none active:$W2:$ATT creating:none:none setup-incomplete:$W2:$ATT setup-incomplete:none:none placing:none:$ATT retired:$W2:none handed-off:none:$ATT aborted:none:none sleeping:$W2:none; do
    IFS=: read -r st w a <<<"$s"
    rm -f "$WS_FILE"
    ! ws_create "$st" "$w" "$a" && [ ! -e "$WS_FILE" ] || bad="$bad $s(written)"
    printf 'format=mcms-world-state-1\nstate=%s\nworld_id=%s\nattempt=%s\nmac_id=%s\nfolder_id=%s\nstep=none\nupdated=2026-01-01T00:00:00Z\n' "$st" "$w" "$a" "$(ar_mac_id)" "$(ws_folder_id)" | seal >"$WS_FILE"
    [ "$(load)" != ok ] || bad="$bad $s(read)"
  done
  [ -z "$bad" ]
  check $? "Values that do not belong together are neither written nor accepted" "$bad"

  rm -f "$WS_FILE"
  ws_create active "$W2" none
  n=$(cat "$WS_FILE")
  ! ws_create retired "$W2" "$ATT" && [ "$(cat "$WS_FILE")" = "$n" ]
  check $? "A new record never replaces one that is there"
  ws_load
  (ws_load && ws_update retired "$W2" "$ATT")
  ! ws_update active "$W2" none && ws_load && [ "$WS_STATE" = retired ]
  check $? "An update is refused when the record changed since it was read"
  printf 'x' >"$WS_FILE"
  ws_load
  ! ws_update active "$W2" none && [ "$(cat "$WS_FILE")" = x ]
  check $? "An update never repairs a damaged record"
  rm -f "$WS_FILE"
  mkdir "$WS_FILE"
  ! ws_create active "$W2" none && [ -z "$(ls -A "$WS_FILE")" ] && [ "$(load)" != ok ]
  check $? "A folder in the place of the record: nothing is written, play is blocked"
  rmdir "$WS_FILE"

  for i in 1 2 3 4 5 6 7 8; do (ws_create active "$(ws_new_world_id)" none && echo won) & done >"$T/race" 2>/dev/null
  wait
  [ "$(grep -c won "$T/race")" = 1 ] && [ "$(load)" = ok ]
  check $? "Eight first records at the same moment: exactly one is written"
  ws_load
  (i=0; while [ "$i" -lt 40 ]; do i=$((i + 1)); ws_load; ws_update active "$W2" none "step-$i"; done) &
  id=$!
  bad=0 n=0
  while kill -0 "$id" 2>/dev/null; do ws_load; n=$((n + 1)); [ "$WS_STATUS" = ok ] || bad=$((bad + 1)); done
  wait "$id"
  [ "$bad" -eq 0 ] && [ "$n" -gt 0 ]
  check $? "Reading while another command writes never sees half a record" "$bad of $n reads"

  ws_valid_attempt "$ATT" && ! ws_valid_attempt "${ATT:0:11}$(printf '%s' "${ATT:11:1}" | tr '0-9a-f' '1-9a-f0')${ATT:12}" &&
    ! ws_valid_attempt "${ATT:0:15}" && ! ws_valid_attempt "" && ! ws_valid_attempt none
  check $? "A destination code with a typing mistake is refused"

  id=11111111-1111-4111-8111-aaaaaaaaaaaa ids=22222222-2222-4222-8222-222222222222
  printf '[{"uuid":"%s","name":"NameOne"},{"uuid":"%s","name":"NameTwo"}]' "$id" "$ids" >"$T/w1"
  printf '[ {"name":"Renamed","uuid":"%s"},\n {"uuid":"%s"}]' "$ids" "$(printf '%s' "$id" | tr a-f A-F)" >"$T/w2"
  printf '[{"uuid":"%s","name":"NameOne"}]' "$id" >"$T/w3"
  printf '[]' >"$T/w4"
  printf '[{"uuid":"%s","level":4}]' "$id" >"$T/o1"
  printf '[{"uuid":"%s","level":1}]' "$id" >"$T/o2"
  [ "$(ws_accounts_sum "$T/w1" $W2)" = "$(ws_accounts_sum "$T/w2" $W2)" ] && [ "$(ws_accounts_sum "$T/w1" $W2)" != "$(ws_accounts_sum "$T/w3" $W2)" ] &&
    [ "$(ws_accounts_sum "$T/w4" $W2)" = "$(ws_accounts_sum "$T/none" $W2)" ] && [ "$(ws_accounts_sum "$T/o1" $W2)" != "$(ws_accounts_sum "$T/o2" $W2)" ]
  check $? "The checksum of a player list follows the accounts, not their order or names"
  bad=""
  for s in '' '{}' '[{"name":"x"}]' '[{"uuid":"x"}]' '[{"uuid"'; do printf '%s' "$s" >"$T/w5"; ! ws_accounts_sum "$T/w5" $W2 >/dev/null || bad="$bad [$s]"; done
  [ -z "$bad" ]
  check $? "A damaged player list has no checksum" "$bad"

  id=$(printf 'x' | shasum -a 256 | cut -c1-64)
  handoff() { printf 'attempt=%s\nworld_id=%s\nfrom_mac=%s\ncreated=%s\nbackup=mcms-20261226-120000-pre-move.tar.gz\nbackup_sha256=%s\n' "$ATT" $W2 "$(ar_mac_id)" "$(ws_now)" "$id"
    grep -E '^(MINECRAFT_IMAGE|MINECRAFT_VERSION|PAPER_BUILD|JAVA_MAJOR)=' "$WORK/config/versions.env"
    printf 'allowlist_sha256=%s\noperators_sha256=%s\nsign=%s\nsign_text=%s\n' "$id" "$id" "${1:--5 200 12}" "${2:-Our first sign = here}"; }
  f="$T/a.handoff"
  handoff | ws_write_handoff "$f" && ws_read_handoff "$f" && [ "$(ws_doc_get sign_text)" = "Our first sign = here" ] && [ "$(ws_doc_get attempt)" = "$ATT" ]
  check $? "A handoff file is written and read back" "$WS_ERROR"
  n=$(shasum <"$f")
  ! handoff "1 2 3" | ws_write_handoff "$f" && [ "$(shasum <"$f")" = "$n" ]
  check $? "An existing handoff file is never replaced"
  ! handoff "1 2" | ws_write_handoff "$T/b.handoff" && ! handoff "1 2 3" "$(printf 'a\tb')" | ws_write_handoff "$T/b.handoff" && [ ! -e "$T/b.handoff" ]
  check $? "A handoff file with a wrong value is not left behind"
  head -c 300 "$f" >"$T/c.handoff"
  sed 's/^backup_sha256=./backup_sha256=0/' "$f" >"$T/d.handoff"
  ! ws_read_handoff "$T/c.handoff" && ! ws_read_handoff "$T/d.handoff" && ! ws_read_release "$f" && ! ws_read_handoff "$T/none"
  check $? "A cut-off, changed, missing, or other file is not a handoff file"
  release() { printf 'attempt=%s\nworld_id=%s\nfrom_mac=%s\ncreated=%s\n' "$ATT" "$1" "$(ar_mac_id)" "$(ws_now)"; }
  release none | ws_write_release "$T/a.release" && ws_read_release "$T/a.release" && release $W2 | ws_write_release "$T/b.release" &&
    ! release x | ws_write_release "$T/c.release" && ! ws_read_handoff "$T/a.release"
  check $? "A release file is written and read back, with and without a world ID" "$WS_ERROR"

  f="$T/marker"
  ws_write_marker "$f" "$ATT" $W2 && ws_is_marker "$f" && ws_is_marker "$f" "$ATT" && ! ws_is_marker "$f" "$(ws_new_attempt)" && ! ws_read_release "$f"
  check $? "The marker of a move is written and recognised, for its own move only" "$WS_ERROR"
  n=$(shasum <"$f")
  ! ws_write_marker "$f" "$ATT" $W2 && [ "$(shasum <"$f")" = "$n" ]
  check $? "An existing marker is never replaced"
  bad=""
  head -c 200 "$f" >"$T/m-cut"
  sed 's/^world_id=./world_id=e/' "$f" >"$T/m-changed"
  { cat "$f" && printf 'more\n'; } >"$T/m-longer"
  printf 'format=mcms-moved-1\n' >"$T/m-first-line"
  : >"$T/m-empty"
  ln -s "$f" "$T/m-link"
  mkdir "$T/m-folder"
  for n in cut changed longer first-line empty link folder; do
    ! ws_is_marker "$T/m-$n" && ! ws_remove_marker "$T/m-$n" && { [ -e "$T/m-$n" ] || [ -L "$T/m-$n" ]; } || bad="$bad $n"
  done
  [ -z "$bad" ]
  check $? "Anything else is not taken for a marker, and never removed" "$bad"
  ws_remove_marker "$f" && [ ! -e "$f" ]
  check $? "A marker is removed when its place is needed"

  ws_lock && ! lock_free "$SETTINGS_DIR" && ws_lock && ws_unlock && lock_free "$SETTINGS_DIR"
  check $? "The lock holds until it is let go"
  (ws_lock && exec sleep 30) >/dev/null 2>&1 &
  id=$!
  n=0
  while lock_free "$SETTINGS_DIR" && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
  ! (refuse() { return 1; }; ws_lock) >/dev/null 2>&1
  check $? "A second command does not get it"
  kill -9 "$id" 2>/dev/null
  wait "$id" 2>/dev/null
  (refuse() { return 1; }; ws_lock) >/dev/null 2>&1
  check $? "  and gets it as soon as the first one was killed"
  : >"$T/turns"
  for i in 1 2 3 4 5 6; do
    (ws_lock && echo in >>"$T/turns" && sleep 0.2 && echo out >>"$T/turns") >/dev/null 2>&1 &
    eval "p$i=$!"
  done
  for i in 1 2 3 4 5 6; do eval "wait \$p$i"; done
  [ "$(tr '\n' ' ' <"$T/turns" | sed 's/in out //g')" = "" ] && [ "$(grep -c in "$T/turns")" = 6 ]
  check $? "Six commands at the same moment take turns" "$(tr '\n' ' ' <"$T/turns")"

  # A backup drive without hard links, as most USB drives and many NAS folders.
  if hdiutil create -quiet -size 8m -fs ExFAT -volname mcmsx "$T/x.dmg" && mkdir "$T/x" && hdiutil attach -quiet -nobrowse -mountpoint "$T/x" "$T/x.dmg"; then
    release none | ws_write_release "$T/x/a.release" && ws_read_release "$T/x/a.release"
    check $? "On an ExFAT drive a release file is written too" "$WS_ERROR"
    n=$(shasum <"$T/x/a.release")
    ! release $W2 | ws_write_release "$T/x/a.release" && [ "$(shasum <"$T/x/a.release")" = "$n" ] && [ "$(ls -A "$T/x" | grep -c '^\.a\.release')" = 0 ]
    check $? "  and never replaced, and no unfinished file is left"
    ws_write_marker "$T/x/data" "$ATT" $W2 && ws_is_marker "$T/x/data"
    check $? "  and so is the marker of a move" "$WS_ERROR"
    hdiutil detach -quiet -force "$T/x"
  else
    skip "A release file on an ExFAT drive" "A small test disk could not be made."
  fi
}

# Every cut and every changed byte, in its own process: 700 reads.
fuzz() { # fuzz cut|change
  local n i kinds="" played=0
  . "$WORK/scripts/server.sh"
  ws_create active "$W2" none
  cp "$WS_FILE" "$T/good-$1"
  n=$(wc -c <"$T/good-$1")
  i=0
  while [ "$i" -lt "$((n))" ]; do
    if [ "$1" = cut ]; then
      head -c "$i" "$T/good-$1" >"$WS_FILE"
    else
      perl -0777 -pe 'substr($_, '"$i"', 1) ^= "\x01"' "$T/good-$1" >"$WS_FILE"
    fi
    ws_load
    ! ws_allows_play || played=$((played + 1))
    i=$((i + 1))
  done
  pass() { say "PASS  $1"; }
  fail() { say "FAIL  $1"; say "      ${2:-}"; }
  if [ "$1" = cut ]; then
    [ "$played" -eq 0 ] && [ "$i" -gt 200 ]
    check $? "The record cut off after any of its $((n)) bytes blocks play" "$played allowed it"
  else
    [ "$played" -eq 0 ] && [ "$i" -gt 200 ]
    check $? "The record with any single byte changed blocks play" "$played allowed it"
  fi
}

# --- 1.2 Every record that must block, against every command ---------------------------

# Another Mac: a stand-in for the command that identifies this one.
mkdir -p "$T/othermac" "$T/nomac"
printf '#!/bin/bash\necho %s\n' "'  \"IOPlatformUUID\" = \"00000000-OTHER\"'" >"$T/othermac/ioreg"
printf '#!/bin/bash\nexit 1\n' >"$T/nomac/ioreg"
chmod +x "$T/othermac/ioreg" "$T/nomac/ioreg"

blocked() { # blocked KIND DESCRIPTION PATTERN
  local kind=$1 what=$2 pattern=$3 before rec cmd bad="" path=$PATH
  new_setup "b-$kind"
  test_record "$WORK" active || { fail "$what: the case could be set up"; return; }
  case "$kind" in
    missing) rm -f "$REC" ;;
    empty) : >"$REC" ;;
    cut) head -c 120 "$REC" >"$REC.n" && mv "$REC.n" "$REC" ;;
    text) printf 'active\n' >"$REC" ;;
    unreadable) chmod 000 "$REC" ;;
    link) mv "$REC" "$T/s-b-link/elsewhere" && ln -s "$T/s-b-link/elsewhere" "$REC" ;;
    folder) rm -f "$REC" && mkdir "$REC" ;;
    crlf) perl -i -pe 's/\n/\r\n/' "$REC" ;;
    nul) printf '\0' >>"$REC" ;;
    unknown-state) edit 's/^state=.*/state=resting/' ;;
    unknown-format) edit 's/^format=.*/format=mcms-world-state-2/' ;;
    extra-key) { sed '/^sum=/d' "$REC" && printf 'force=yes\n'; } | seal >"$REC.n" && mv "$REC.n" "$REC" ;;
    twice) edit '/^state=/p' ;;
    foreign) PATH="$T/othermac:$PATH" test_record "$WORK" active ;;
    copied) edit 's/^folder_id=.*/folder_id=0123456789abcdef/' ;;
    no-mac-id) path="$T/nomac:$PATH" ;;
    creating) test_record "$WORK" creating ;;
    setup-incomplete) test_record "$WORK" setup-incomplete none "$ATT" ;;
    aborted) test_record "$WORK" aborted none "$ATT" ;;
    *) test_record "$WORK" "$kind" "$TEST_WORLD_ID" "$ATT" ;;
  esac
  rec=$(ls -ld "$REC" 2>/dev/null; cat "$REC" 2>/dev/null | shasum)
  before=$(tree_sum "$T/s-b-$kind/data")
  for cmd in up data-init restore world-claim; do
    # The right words are typed, so that only the record can refuse.
    case "$cmd:$kind" in
      world-claim:missing | data-init:creating) continue ;; # allowed; tested below
    esac
    OUT=$(printf 'new world\nno other Mac runs this world\nthis is my world\n' | tr '\n' '\n' | PATH=$path make --no-print-directory -C "$WORK" "$cmd" BACKUP="$GOOD_BACKUP" 2>&1)
    RC=$?
    if [ "$RC" -eq 0 ]; then bad="$bad $cmd(ALLOWED)"; fi
    case "$cmd" in data-init) [ "$kind" = missing ] || printf '%s\n' "$OUT" | grep -Eq "$pattern" || bad="$bad $cmd(message: $(why))" ;;
      *) printf '%s\n' "$OUT" | grep -Eq "$pattern" || bad="$bad $cmd(message: $(why))" ;; esac
    [ "$(ls -ld "$REC" 2>/dev/null; cat "$REC" 2>/dev/null | shasum)" = "$rec" ] || bad="$bad $cmd(record-changed)"
    [ "$(tree_sum "$DATA")" = "$before" ] || bad="$bad $cmd(world-changed)"
    [ -z "$(ls -d "$DATA".* 2>/dev/null)" ] || bad="$bad $cmd(new-folder)"
  done
  chmod u+rw "$REC" 2>/dev/null
  [ -z "$bad" ]
  check $? "$what: up, data-init, restore, and world-claim refuse and change nothing" "$bad"
}

# --- 1.2 and 1.3 The commands ------------------------------------------------------------

make_backup_file() { # make_backup_file NAME WORLD-LINE: a small backup in $STORE
  local s="$T/stage-$1"
  mkdir -p "$s/data/world" && printf 'level restored\n' >"$s/data/world/level.dat"
  {
    printf 'format=1\ncreated=2026-12-26T12:00:00Z\nlabel=manual\nrepository_version=0.1.1\ngit_commit=x\n'
    grep -E '^(MINECRAFT_IMAGE|MINECRAFT_VERSION|PAPER_BUILD|JAVA_MAJOR)=' "$ROOT/config/versions.env"
    printf 'world=world\n%srole=development\nfiles:\n' "${2:+$2$'\n'}"
    (cd "$s" && find data -type f -exec shasum -a 256 {} +)
  } >"$s/manifest.txt"
  COPYFILE_DISABLE=1 tar -czf "$STORE/$1" -C "$s" manifest.txt data && (cd "$STORE" && shasum -a 256 "$1" >"$1.sha256")
}

restore_group() {
  local before n
  say "" && say "1.2 and 1.3 make restore: only this Mac's own world"
  new_setup restore
  test_record "$WORK" active
  make_backup_file mcms-20261226-120000-manual.tar.gz "world_id=$TEST_WORLD_ID"
  make_backup_file mcms-20261226-120001-manual.tar.gz "world_id=$W2"
  make_backup_file mcms-20261226-120002-manual.tar.gz ""
  make_backup_file mcms-20261226-120003-manual.tar.gz "world_id=$(printf 'none\033[31m')"
  before=$(tree_sum "$DATA")
  same() { [ "$(tree_sum "$DATA")" = "$before" ] && [ -z "$(ls -d "$DATA".* 2>/dev/null)" ]; check $? "  the world is unchanged and nothing is left"; }
  mk_typed "this is my world" restore BACKUP=mcms-20261226-120001-manual.tar.gz
  expect "A backup of another world is refused, whatever is typed" refused 'another world than the one this Mac runs'
  same
  mk_typed "this is my world" restore BACKUP=mcms-20261226-120003-manual.tar.gz
  expect "A backup with a damaged world ID is refused" refused 'another world than the one this Mac runs'
  mk restore BACKUP=mcms-20261226-120002-manual.tar.gz
  expect "A backup from before 0.1.1 needs a typed confirmation" refused 'Not confirmed'
  same
  mk_typed yes restore BACKUP=mcms-20261226-120002-manual.tar.gz
  expect "  ... and \"yes\" is not enough" refused 'Not confirmed'
  same
  # The record changes while the backup is being unpacked.
  OUT=$(cd "$WORK" && BACKUP=mcms-20261226-120000-manual.tar.gz TL="$ROOT/scripts/lib/test-record.sh" /bin/bash -c '. scripts/restore.sh
    rs_check_world() { . "$TL"; test_record . retired "" "$ATT"; }
    rs_main' 2>&1)
  RC=$?
  expect "A record that changes while the backup is unpacked stops the restore" refused 'record changed while'
  same
  test_record "$WORK" active
  mk restore BACKUP=mcms-20261226-120000-manual.tar.gz
  expect "A backup of this Mac's own world is restored" ok 'same world ID'
  [ "$(cat "$DATA/world/level.dat")" = "level restored" ] && [ "$(record_of world_id)" = "$TEST_WORLD_ID" ]
  check $? "  the world is there, and the record is as before"
  sleep 1
  mk_typed "this is my world" restore BACKUP=mcms-20261226-120002-manual.tar.gz
  expect "A backup from before 0.1.1 is restored after the typed confirmation" ok 'Confirmed by you'
}

claim_group() {
  local n t
  say "" && say "1.3 make world-claim: a setup from 0.1.0"
  new_setup claim
  mk up
  expect "A 0.1.0 setup is blocked, and the message names make world-claim" refused "make world-claim"
  mk backup
  expect "It can still be backed up; the backup says that it names no world" ok 'does not record which world'
  ! tar -xOzf "$(ls "$STORE"/mcms-*.tar.gz | head -1)" manifest.txt | grep -q '^world_id='
  check $? "  and it names none"
  mk world-claim
  expect "Without typed words nothing is claimed" refused 'Not confirmed'
  mk_typed "No other mac runs this world" world-claim
  expect "Other words are not enough" refused 'Not confirmed'
  [ ! -e "$REC" ]
  check $? "  no record was written"
  mk_typed "no other Mac runs this world" world-claim
  expect "With the typed words the record is written" ok 'world-claim: done'
  n=$(shasum <"$REC")
  mk world-claim
  [ "$RC" -eq 0 ] && [ "$(shasum <"$REC")" = "$n" ]
  check $? "Running it again changes nothing"
  sleep 1
  mk backup
  [ "$RC" -eq 0 ] && tar -xOzf "$(ls -t "$STORE"/mcms-*.tar.gz | head -1)" manifest.txt | grep -qx "world_id=$(record_of world_id)"
  check $? "The next backup names this world" "$(why)"

  new_setup claim-away
  mv "$STORE" "$STORE.x"
  mk_typed "no other Mac runs this world" world-claim
  [ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q 'backup folder cannot be read' && [ ! -e "$REC" ]
  check $? "With the backup drive away, world-claim refuses: it cannot see what is there" "$(why)"
  mv "$STORE.x" "$STORE"

  new_setup trace-marker no-world
  (. "$WORK/scripts/server.sh" && ws_write_marker "$DATA" "$ATT" "$W2")
  n=$(tree_sum "$DATA")
  mk_typed "no other Mac runs this world" world-claim
  [ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q 'files of a move' && [ ! -e "$REC" ]
  RC1=$?
  mk_typed "new world" data-init
  [ "$RC1" -eq 0 ] && [ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q 'files of a move' && [ ! -e "$REC" ] && [ "$(tree_sum "$DATA")" = "$n" ]
  check $? "No record, but the marker of a move in the place of the data folder: both refuse" "$(why)"
  test_record "$WORK" active
  mk up
  expect "The marker stops make up with an active record too" refused 'world that was here moved to another Mac'

  for t in moved incoming move-folder handoff release; do
    new_setup "trace-$t"
    case "$t" in
      moved) mkdir "$DATA.moved-20261226-120000" ;;
      incoming) mkdir "$DATA.incoming-$ATT" ;;
      move-folder) mkdir "$MC_CONFIG_DIR/move" && : >"$MC_CONFIG_DIR/move/x" ;;
      handoff) : >"$STORE/mcms-20261226-120000-pre-move.tar.gz.handoff" ;;
      release) : >"$STORE/mcms-$ATT.release" ;;
    esac
    mk_typed "no other Mac runs this world" world-claim
    [ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q 'files of a move' && [ ! -e "$REC" ]
    RC1=$?
    rm -rf "${DATA:?}/world" && rmdir "$DATA"
    mk_typed "new world" data-init
    [ "$RC1" -eq 0 ] && [ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q 'files of a move' && [ ! -e "$REC" ] && [ ! -e "$DATA" ]
    check $? "No record, but a trace of a move ($t): world-claim and data-init refuse" "$(why)"
  done
  new_setup claim-none no-world
  mk_typed "no other Mac runs this world" world-claim
  expect "Without a saved world there is nothing to claim" refused 'data folder does not exist'
}

folder_group() {
  say "" && say "1.2 Folders and commands around the record"
  new_setup shut
  test_record "$WORK" active
  mv "$DATA" "$DATA.moved-20261226-120000"
  sed -i '' "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$DATA.moved-20261226-120000|" "$MC_CONFIG_DIR/.env"
  mk up
  expect "A folder that a move shut away is not opened, even with an active record" refused 'belongs to a move'
  ln -s "$DATA.moved-20261226-120000" "$T/s-shut/innocent"
  sed -i '' "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$T/s-shut/innocent|" "$MC_CONFIG_DIR/.env"
  mk up
  expect "  ... also not through a link" refused 'belongs to a move'
  sed -i '' "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$DATA|" "$MC_CONFIG_DIR/.env"
  # What 0.1.0 does on a retired Mac: it does not know the record.
  mkdir -p "$T/old" && git -C "$ROOT" archive v0.1.0 scripts config Makefile VERSION compose.yaml compose.minecraft.yaml 2>/dev/null | tar -xf - -C "$T/old" 2>/dev/null
  if [ -f "$T/old/scripts/server.sh" ]; then
    sed -i '' "s/^name: .*/name: $TEST_PROJECT/" "$T/old/compose.yaml"
    printf '#!/bin/bash\n' >"$T/old/scripts/preflight.sh"
    OUT=$(make --no-print-directory -C "$T/old" up </dev/null 2>&1)
    RC=$?
    expect "A checkout of 0.1.0 refuses too, once the data folder has been renamed" refused 'data folder does not exist'
  else
    skip "A checkout of 0.1.0 refuses too" "The tag v0.1.0 is not in this repository."
  fi
  (cd "$WORK" && docker compose --env-file "$MC_CONFIG_DIR/.env" -p "$TEST_PROJECT-hand" up -d >/dev/null 2>&1)
  RC=$?
  [ "$RC" -ne 0 ] && [ ! -e "$DATA" ] && [ -z "$(docker ps -q --filter "label=com.docker.compose.project=$TEST_PROJECT-hand")" ]
  check $? "docker compose up by hand does not create the missing data folder or start a server"
  (cd "$WORK" && docker compose --env-file "$MC_CONFIG_DIR/.env" -p "$TEST_PROJECT-hand" down >/dev/null 2>&1)

  new_setup status
  test_record "$WORK" retired "" "$ATT"
  n=$(tree_sum "$T/s-status")
  mk move-status
  expect "make move-status shows the state, the code, and the next command" ok 'retired'
  printf '%s\n' "$OUT" | grep -q "$ATT" && printf '%s\n' "$OUT" | grep -q "Next: .*make move-out"
  check $? "  code and next command"
  mk inspect
  expect "make inspect shows the state" ok 'World record: +retired'
  mk health
  expect "make health fails with the state" refused 'FAIL  This Mac may run its world'
  [ "$(tree_sum "$T/s-status")" = "$n" ]
  check $? "  none of the three changed a file"
  test_record "$WORK" active
  mk health
  printf '%s\n' "$OUT" | grep -q 'PASS  This Mac may run its world'
  check $? "make health passes that line on the Mac that runs the world"
  : >"$REC"
  mk move-status
  expect "make move-status works with a damaged record" ok 'cannot be used \(it is empty\)'
}

# These use the one test container, so they run one after another.
start_group() {
  local id
  say "" && say "1.2 make up and make data-init, up to the start of the container"
  none() { [ -z "$(containers "$TEST_PROJECT")" ]; check $? "  no container is left"; }
  new_setup start
  test_record "$WORK" active
  OUT=$(MEANWHILE=". '$ROOT/scripts/lib/test-record.sh'; test_record '$WORK' retired '' '$ATT'" make --no-print-directory -C "$WORK" up </dev/null 2>&1)
  RC=$?
  expect "The record changes after make up read it: the created container is not started" refused 'record changed while'
  printf '%s\n' "$OUT" | grep -q 'nothing was started' && ! printf '%s\n' "$OUT" | grep -q 'PASS  Started'
  check $? "  the output says that nothing was started"
  none
  test_record "$WORK" active
  OUT=$(MEANWHILE=". '$ROOT/scripts/lib/test-record.sh'; test_record '$WORK' active $W2" make --no-print-directory -C "$WORK" up </dev/null 2>&1)
  RC=$?
  expect "  ... also when it names another world by then" refused 'record changed while'
  none
  # Docker does not answer the question which containers run.
  mkdir -p "$T/nodocker"
  printf '#!/bin/bash\n[ "$*" != "ps -q --no-trunc" ] || exit 1\nexec "%s" "$@"\n' "$(command -v docker)" >"$T/nodocker/docker"
  chmod +x "$T/nodocker/docker"
  test_record "$WORK" active
  OUT=$(PATH="$T/nodocker:$PATH" make --no-print-directory -C "$WORK" up </dev/null 2>&1)
  RC=$?
  expect "When Docker cannot say which containers run, nothing is started" refused 'does not say which containers are running'
  none
  lock_hold
  mk up
  expect "While a move or a restore holds the lock, make up starts nothing" refused 'Another command is working with the world'
  none
  lock_drop
  # The Minecraft EULA is not accepted here, so the server ends by itself.
  test_record "$WORK" active
  OUT=$(UP_TIMEOUT=90 make --no-print-directory -C "$WORK" up </dev/null 2>&1)
  RC=$?
  printf '%s\n' "$OUT" | grep -q 'PASS  The record still allows it' && printf '%s\n' "$OUT" | grep -q 'PASS  Started'
  check $? "With an active record the container is started" "$(why)"
  (cd "$WORK" && docker compose --env-file "$MC_CONFIG_DIR/.env" down >/dev/null 2>&1)

  new_setup init no-world
  mk data-init
  expect "data-init without a record asks before it creates a world" refused 'Not confirmed'
  [ ! -e "$DATA" ] && [ ! -e "$REC" ]
  check $? "  no folder and no record"
  # A container that the gate refuses: everything this run made is taken back.
  cp "$WORK/compose.minecraft.yaml" "$T/compose.saved"
  sed -i '' 's|^      VERSION: .*|      VERSION: "26.2"|' "$WORK/compose.minecraft.yaml"
  mk_typed "new world" data-init
  expect "With the typed words it goes on to the start gate" refused 'FAIL  Paper build'
  [ ! -e "$DATA" ] && [ ! -e "$REC" ]
  check $? "  a refused start leaves no folder and no record"
  test_record "$WORK" creating
  mk data-init
  expect "An unfinished first world goes on without asking again" refused 'FAIL  Paper build'
  [ "$(record_of state)" = creating ]
  check $? "  its record stays"
  none
  cp "$T/compose.saved" "$WORK/compose.minecraft.yaml"
  mkdir -p "$DATA/world" && printf 'level\n' >"$DATA/world/level.dat"
  mk up
  expect "make up does not open an unfinished first world" refused 'make data-init'
  mk data-init
  [ "$RC" -eq 0 ] && [ "$(record_of state)" = active ] && [ "$(record_of world_id)" = "$TEST_WORLD_ID" ]
  check $? "data-init records a first world that is saved by now" "$(why)"
  rm -rf "${DATA:?}"
  mk_typed "new world" data-init
  expect "An active Mac whose world is missing gets no new, empty world" refused 'has a world, but it is not in the data folder'
  [ ! -e "$DATA" ]
  check $? "  no folder"
  new_setup init-world
  mk_typed "new world" data-init
  expect "A world without a record: data-init refuses and names make world-claim" refused 'make world-claim'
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
  local world n
  say "" && say "With a real test server on port $PORT"
  new_setup boot no-world
  sed -i '' 's/^MINECRAFT_EULA=.*/MINECRAFT_EULA=TRUE/' "$MC_CONFIG_DIR/.env"
  mk_typed "new world" data-init
  expect "make data-init makes a first world" ok 'data-init: done'
  [ "$RC" -eq 0 ] || return
  world=$(record_of world_id)
  [ "$(record_of state)" = active ] && [ ${#world} -eq 32 ]
  check $? "  and records that this Mac runs it"
  # As an upgrade from 0.1.0 finds it: a world, but no record.
  rm -f "$REC"
  mk up
  expect "Without a record make up refuses" refused 'no record that it may run a world'
  mk_typed "no other Mac runs this world" world-claim
  expect "make world-claim records it" ok 'world-claim: done'
  mk up
  expect "Then make up starts the server as before" ok '^ready: '
  [ "$RC" -eq 0 ] || return
  mk backup
  expect "make backup works while it runs" ok '^saved: '
  tar -xOzf "$(ls -t "$STORE"/mcms-*.tar.gz | head -1)" manifest.txt | grep -qx "world_id=$(record_of world_id)"
  check $? "  and names the world"
  n=$(cat "$REC")
  test_record "$WORK" retired "$(record_of world_id)" "$ATT"
  mk up
  expect "A server that still runs after the record changed is pointed out" refused "running all the same"
  mk stop
  expect "make stop works whatever the record says" ok 'the world was saved'
  mk up
  expect "A stopped server does not start again" refused 'may not run the world now'
  [ "$(containers "$TEST_PROJECT" | awk '{ print $2 }')" = exited ]
  check $? "  it stays stopped"
  printf '%s\n' "$n" >"$REC"
  mk restore BACKUP="$(ls -t "$STORE"/mcms-*.tar.gz | head -1)"
  expect "The backup is restored on the Mac that runs the world" ok 'restore: done'
  mk up
  expect "  and starts" ok '^ready: '
  mk stop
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

(new_setup kit && make_backup_file mcms-20261226-110000-manual.tar.gz "world_id=$TEST_WORLD_ID")
GOOD_BACKUP="$T/s-kit/backups/mcms-20261226-110000-manual.tar.gz"
for g in unit cut change; do mkdir -p "$T/u-$g"; done
MC_CONFIG_DIR="$T/u-unit" group unit unit
MC_CONFIG_DIR="$T/u-cut" group cut fuzz cut
MC_CONFIG_DIR="$T/u-change" group change fuzz change
group restore restore_group
group claim claim_group
group folder folder_group
gather unit cut change restore claim folder

printf '\n1.2 and 1.5 Records that must block play\n' | tee -a "$RESULT"
DAMAGED='cannot be used'
names="" n=0
while IFS='|' read -r kind what pattern; do
  group "b-$kind" blocked "$kind" "$what" "$pattern"
  names="$names b-$kind"
  n=$((n + 1))
  # Five at a time: each runs Docker Compose several times.
  if [ $((n % 5)) -eq 0 ]; then
    # shellcheck disable=SC2086
    gather $names
    names=""
  fi
done <<EOF
missing|No record|no record that
empty|An empty record|$DAMAGED
cut|A cut-off record|$DAMAGED
text|A record that is only the word "active"|$DAMAGED
unreadable|An unreadable record|$DAMAGED
link|A record that is a link to a good one|$DAMAGED
folder|A folder in its place|$DAMAGED
crlf|Windows line ends|$DAMAGED
nul|A NUL byte at the end|$DAMAGED
unknown-state|An unknown state, correctly sealed|$DAMAGED
unknown-format|A newer format, correctly sealed|$DAMAGED
extra-key|An unknown line, correctly sealed|$DAMAGED
twice|The state twice, correctly sealed|$DAMAGED
foreign|The record of another Mac|another Mac
copied|The record of another settings folder|another settings folder
no-mac-id|This Mac cannot be identified|$DAMAGED
creating|State creating|may not run the world now
setup-incomplete|State setup-incomplete|may not run the world now
placing|State placing|may not run the world now
retired|State retired|may not run the world now
handed-off|State handed-off|may not run the world now
aborted|State aborted|may not run the world now
EOF
# shellcheck disable=SC2086
[ -z "$names" ] || gather $names
LOG="$T/log.after"
: >"$LOG"
[ -z "$(containers "$TEST_PROJECT")" ]
check $? "None of these created a container"
show "$LOG"

group start start_group
gather start
LOG="$T/log.boot0"
blocker=$(boot_blocker)
if [ -n "$blocker" ]; then
  say "" && skip "With a real test server" "$blocker"
  show "$LOG"
else
  printf '\n(booting a test server next to yours; this takes a few minutes)\n'
  group boot boot_group
  gather boot
fi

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

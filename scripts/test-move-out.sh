#!/bin/bash
# Tests for the old Mac's side of a move (v0.1.1, steps 2.1, 2.2, and 2.6):
# make move-out, make move-cancel, the move folder, and make move-status.
#
# Usage:  scripts/test-move-out.sh            everything
#         scripts/test-move-out.sh --no-boot  without the part that boots a real
#                                             test server
#         scripts/test-move-out.sh --boot-only  only that part
#
# Your server keeps running. Every group works in a copy of the repository under
# tmp/, with its own Compose project, settings, data, and backup folders, a free
# port, and stand-ins for launchd, Finder, SSH, and the names of this Mac. Your
# settings, world, backups, schedule, and server are never changed; the last
# checks confirm it. Only the line MINECRAFT_EULA in your .env is read.
#
# Interruptions: the copy can be killed (kill -9) before any single command of
# move-out and move-cancel. After each kill the suite checks what the plan
# promises: never two Macs that may play, exactly one copy of the world, a readable
# record, and the same command finishes.
#
# Needs Docker Desktop and the pinned image. Must run on the stock macOS
# /bin/bash 3.2. Results: tmp/test-results/ (ignored by Git).

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
REAL_PROJECT=minecraft-mac-server
TEST_PROJECT="mcms-mo-$$"
RESULT_REL="tmp/test-results/move-out-$(date +%Y%m%d-%H%M%S)-$$.txt"
RESULT="$ROOT/$RESULT_REL"
BOOT=1
QUICK=1
case "$#:${1:-}" in
  0:) ;;
  1:--no-boot) BOOT=0 ;;
  1:--boot-only) QUICK=0 ;;
  *) echo "Usage: scripts/test-move-out.sh [--no-boot | --boot-only]" >&2; exit 2 ;;
esac

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT BACKUP LABEL SIGN SIGN_TEXT ALLOW_VERSION_CHANGE MAKEFLAGS \
  TO RELEASE DRY_RUN FROM DIE_AT DIE_IN COUNT MEANWHILE SSH_ON BOOTOUT_FAILS

git -C "$ROOT" check-ignore -q "$RESULT_REL" || { echo "error: tmp/ is not ignored by Git." >&2; exit 1; }
mkdir -p "$ROOT/tmp/test-results" || exit 1
# Your real settings folder, looked up before this script switches to its own.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh"
REAL_SETTINGS=$SETTINGS_DIR
REAL_ENV=$SETTINGS_ENV
REAL_AGENT="$HOME/Library/LaunchAgents/local.minecraft-mac-server.backup.plist"
# shellcheck source=lib/test-record.sh
. "$ROOT/scripts/lib/test-record.sh" || exit 1
# shellcheck source=lib/test-old-releases.sh
. "$ROOT/scripts/lib/test-old-releases.sh" || exit 1
# shellcheck source=lib/test-boot-lock.sh
. "$ROOT/scripts/lib/test-boot-lock.sh" || exit 1
T=$(mktemp -d "$ROOT/tmp/move-out.XXXXXX") || exit 1
export MC_CONFIG_DIR="$T/settings"     # nothing below reads yours
mkdir -p "$MC_CONFIG_DIR"
: >"$RESULT"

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
test_containers() {
  docker ps -a --format '{{.ID}} {{.Names}}' 2>/dev/null | awk -v p="$TEST_PROJECT-" 'index($2, p) == 1 { print $1 }'
}
cleanup() {
  local id v
  trap '' INT TERM
  # shellcheck disable=SC2046
  kill $(jobs -p) 2>/dev/null
  for id in $(test_containers); do docker rm -f "$id" >/dev/null 2>&1; done
  for id in $(docker network ls --format '{{.Name}}' | grep "^$TEST_PROJECT-"); do docker network rm "$id" >/dev/null 2>&1; done
  boot_unlock
  for v in "$T"/vol-*; do [ ! -d "$v" ] || hdiutil detach -quiet -force "$v" >/dev/null 2>&1; done
  chmod -R u+rwX "$T" 2>/dev/null
  case "$T" in "$ROOT"/tmp/move-out.??????) rm -rf "${T:?}" ;; esac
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
real_agent_sum() { [ ! -f "$REAL_AGENT" ] || shasum <"$REAL_AGENT"; }

{
  printf "The old Mac's side of a move (make move-out, make move-cancel), %s\n" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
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
REAL_AGENT_BEFORE=$(real_agent_sum)

# --- Stand-ins --------------------------------------------------------------------

# On PATH before the real ones: this Mac and its names, Finder, the SSH port, and
# launchd. Nothing here reaches the real ones, except nc for another port.
BIN="$T/bin"
mkdir -p "$BIN" "$T/othermac"
printf '#!/bin/bash\necho %s\n' "'  \"IOPlatformUUID\" = \"00000000-OLD\"'" >"$BIN/ioreg"
printf '#!/bin/bash\necho %s\n' "'  \"IOPlatformUUID\" = \"00000000-NEW\"'" >"$T/othermac/ioreg"
printf '#!/bin/bash\necho test-old-mac\n' >"$BIN/scutil"
printf '#!/bin/bash\n[ "$*" = -un ] && { echo tester; exit 0; }\nexec /usr/bin/id "$@"\n' >"$BIN/id"
printf '#!/bin/bash\nprintf "%%s\\n" "$@" >>"${OPEN_LOG:-/dev/null}"\n' >"$BIN/open"
printf '#!/bin/bash\n[ "${*: -1}" = 22 ] || exec /usr/bin/nc "$@"\n[ -n "${SSH_ON:-}" ]\n' >"$BIN/nc"
cat >"$BIN/launchctl" <<'EOT'
#!/bin/bash
# A launchd that knows one job, when the file $AGENTS/loaded exists.
case "$1" in
  print) [ -e "$AGENTS/loaded" ] ;;
  bootout) [ -z "${BOOTOUT_FAILS:-}" ] && rm -f "${AGENTS:?}/loaded" ;;
  *) exit 1 ;;
esac
EOT
chmod +x "$BIN"/* "$T/othermac/ioreg"
export PATH="$BIN:$PATH"
ssh-keygen -q -t ed25519 -N '' -C test -f "$T/host_key"
FINGERPRINT=$(ssh-keygen -lf "$T/host_key.pub" | awk '{ print $2 }')
export BACKUP_SCHEDULE_LABEL="local.mcms-test.$$" BACKUP_SCHEDULE_LAUNCHCTL="$BIN/launchctl"

# --- The copies --------------------------------------------------------------------

PORT=25600
while nc -z -G 1 127.0.0.1 "$PORT" >/dev/null 2>&1 && [ "$PORT" -lt 25620 ]; do PORT=$((PORT + 1)); done

# In the copy only: a hook at the start of mo_main that can kill the script before
# command number DIE_AT or before the first command of the function DIE_IN, or
# write every command's number and function to the file COUNT.
cat >"$T/hook" <<'EOT'
  HOOK_N=0
  if [ -n "${DIE_AT:-}${DIE_IN:-}${COUNT:-}" ]; then
    set -T
    trap 'HOOK_N=$((HOOK_N + 1)); [ "$HOOK_N" != "${DIE_AT:-}" ] || kill -9 $$; [ "${FUNCNAME[0]:-}" != "${DIE_IN:-none}" ] || kill -9 $$; [ -z "${COUNT:-}" ] || printf "%s %s\n" "$HOOK_N" "${FUNCNAME[0]:-}" >>"$COUNT"' DEBUG
  fi
EOT

# new_setup NAME: a Mac of its own that runs a small world: a copy of the
# repository, settings, data and backup folders, a schedule, and a stopped server
# container. The proof in the test server is a stand-in: it checks what it is
# given, and then does what MEANWHILE says, as another Terminal window would.
new_setup() {
  local name=$1
  S="$T/s-$name" WORK="$T/s-$name/repo"
  export MC_CONFIG_DIR="$S/settings" BACKUP_SCHEDULE_AGENTS_DIR="$S/agents" AGENTS="$S/agents" OPEN_LOG="$S/open.log"
  DATA="$S/data" STORE="$S/backups" REC="$MC_CONFIG_DIR/world-state" MOVE="$MC_CONFIG_DIR/move"
  PROJECT="$TEST_PROJECT-$name" BS_FILE="$AGENTS/$BACKUP_SCHEDULE_LABEL.plist"
  mkdir -p "$WORK/config" "$WORK/scripts/lib" "$MC_CONFIG_DIR" "$STORE" "$AGENTS" "$DATA/world/region" || exit 1
  cp "$ROOT/Makefile" "$ROOT/.gitignore" "$ROOT/VERSION" "$WORK/" && cp "$ROOT/config/versions.env" "$WORK/config/" &&
    cp "$ROOT"/scripts/*.sh "$WORK/scripts/" && cp "$ROOT"/scripts/lib/*.sh "$WORK/scripts/lib/" || exit 1
  sed "s/^name: .*/name: $PROJECT/" "$ROOT/compose.yaml" >"$WORK/compose.yaml"
  sed "s/published: \"25565\"/published: \"$PORT\"/" "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
  sed -i '' 's/\$SRV_BIND:\$SRV_PORT/$SRV_BIND:'"$PORT"'/g' "$WORK/scripts/server.sh"
  sed -i '' "s|^MT_HOST_KEY=.*|MT_HOST_KEY=$T/host_key.pub|" "$WORK/scripts/lib/move-transfer.sh"
  sed -i '' "/^mo_main() {\$/r $T/hook" "$WORK/scripts/move-out.sh"
  cp "$WORK/scripts/restore-test.sh" "$WORK/scripts/restore-test.real"
  cat >"$WORK/scripts/restore-test.sh" <<'EOT'
#!/bin/bash
printf '%s|%s|%s\n' "${BACKUP##*/}" "$SIGN" "$SIGN_TEXT" >>"$MC_CONFIG_DIR/../proofs"
[ "$SIGN_TEXT" = "moving day" ] || { echo "  FAIL  Sign: the text is not '$SIGN_TEXT'"; exit 1; }
[ -z "${MEANWHILE:-}" ] || /bin/bash -c "$MEANWHILE" >&2 || exit 1
echo "stand-in: the backup loads, and the sign is there"
EOT
  cat >"$WORK/scripts/preflight.sh" <<'EOT'
#!/bin/bash
[ "${BASH_SOURCE[0]}" = "$0" ] || { detect_profile_role() { PF_ROLE=development; }; return 0; }
echo "stand-in preflight"
EOT
  chmod +x "$WORK"/scripts/*.sh
  sed -e "s|^MC_DATA_DIR=.*|MC_DATA_DIR=$DATA|" -e "s|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=$STORE|" \
    -e 's|^MC_HEAP_SIZE=.*|MC_HEAP_SIZE=1G|' -e 's|^MINECRAFT_EULA=.*|MINECRAFT_EULA=TRUE|' "$ROOT/.env.example" >"$MC_CONFIG_DIR/.env"
  printf 'level %s\n' "$name" >"$DATA/world/level.dat"
  head -c 200000 /dev/urandom >"$DATA/world/region/r.0.0.mca"
  printf '[{"uuid":"11111111-1111-1111-1111-111111111111","name":"TestPlayerOne"}]\n' >"$DATA/whitelist.json"
  printf '[{"uuid":"11111111-1111-1111-1111-111111111111","name":"TestPlayerOne","level":4}]\n' >"$DATA/ops.json"
  printf 'online-mode=true\nrcon.password=\n' >"$DATA/server.properties"
  test_record "$WORK" active || exit 1
  add_schedule
  add_container
  WORLD_SUM=$(tree_sum "$DATA")
}
add_schedule() {
  : >"$AGENTS/loaded"
  (cd "$WORK" && . scripts/backup-schedule.sh && write_plist >"$BS_PLIST")
}
add_container() { # as "make up" and "make stop" leave it
  docker create --label "com.docker.compose.project=$PROJECT" --label com.docker.compose.service=minecraft \
    --name "$PROJECT-minecraft-1" -v "$DATA:/data" "$IMAGE" >/dev/null || exit 1
}
mk() { OUT=$(make --no-print-directory -C "$WORK" "$@" </dev/null 2>&1); RC=$?; }
CODE=$(. "$ROOT/scripts/server.sh" && ws_new_attempt)
CODE2=$(. "$ROOT/scripts/server.sh" && ws_new_attempt)
out() { mk move-out TO="$CODE" SIGN="5 200 -5" SIGN_TEXT="moving day" "$@"; }
why() { printf 'exit %s: %s' "$RC" "$(printf '%s\n' "$OUT" | grep -A2 'FAIL' | head -4 | tr '\n' ' ')"; }
expect() { # expect NAME ok|refused PATTERN
  local good=1
  if [ "$2" = ok ]; then [ "$RC" -eq 0 ] || good=0; else [ "$RC" -ne 0 ] || good=0; fi
  [ "$good" -eq 1 ] && printf '%s\n' "$OUT" | grep -Eq -- "$3"
  check $? "$1" "$(why)"
}
says() { printf '%s\n' "$OUT" | grep -Eq -- "$1"; }
shows_print() { printf '%s\n' "$OUT" | grep -qF -- "$FINGERPRINT"; }
record_of() { sed -n "s/^$1=//p" "$REC" | head -1; }
state_now() { (cd "$WORK" && . scripts/server.sh && ws_load && printf '%s' "$WS_STATUS:$WS_STATE"); }
handoffs() { ls "$MOVE"/mcms-*.handoff 2>/dev/null | wc -l | tr -d ' '; }
moved() { ls -d "$DATA".moved-* 2>/dev/null; }
# The folders that hold the world. The marker of a move is a file, so it is none.
places() {
  local p
  for p in "$DATA" "$DATA".moved-*; do [ ! -d "$p" ] || printf '%s\n' "$p"; done
}
marked() { is_marker "$WORK" "$DATA" "$CODE"; }
seal() { perl -MDigest::SHA=sha256_hex -0777 -ne 'print $_, "sum=", sha256_hex($_), "\n"'; }

# problems: which promises of the plan are broken, in any state. Prints nothing
# when all is well.
problems() {
  local state where n
  state=$(state_now)
  case "$state" in ok:active | ok:retired | ok:handed-off) ;; *) printf 'record %s; ' "$state" ;; esac
  where=$(places)
  n=$(printf '%s\n' "$where" | sed '/^$/d' | wc -l | tr -d ' ')
  if [ "$n" != 1 ]; then
    printf 'the world is there %s times; ' "$n"
  elif [ "$(tree_sum "$where")" != "$WORLD_SUM" ]; then
    printf 'the world is not as it was; '
  fi
  if [ "$(handoffs)" -gt 0 ]; then
    [ "$state" = ok:handed-off ] || printf 'a handoff file in state %s; ' "$state"
    [ ! -d "$DATA" ] || printf 'a handoff file while the data folder is in place; '
    marked || printf 'a handoff file without the marker in the place of the data folder; '
    [ -z "$(containers "$PROJECT")" ] || printf 'a handoff file while a container exists; '
    [ ! -e "$BS_FILE" ] || printf 'a handoff file while the schedule is installed; '
  fi
  if [ "$state" != ok:active ] && ! ls "$STORE" | grep -q 'pre-move\.tar\.gz$'; then printf 'given up without a backup; '; fi
}
# unfinished: what is not as it should be after a finished move.
unfinished() {
  local f
  problems
  f=$(ls "$MOVE"/mcms-*.handoff 2>/dev/null)
  [ "$(state_now)" = ok:handed-off ] || printf 'state %s; ' "$(state_now)"
  [ "$(handoffs)" = 1 ] || { printf '%s handoff files; ' "$(handoffs)"; return; }
  [ -z "$(ls -A "$MOVE" | grep '^\.')" ] || printf 'an unfinished file is left; '
  lock_free || printf 'the lock is still held; '
  (
    cd "$WORK" && . scripts/server.sh && ws_read_handoff "$f" && [ "$(ws_doc_get attempt)" = "$CODE" ] &&
      [ "$(ws_doc_get backup_sha256)" = "$(ar_sha "${f%.handoff}")" ] && ar_check_sum "${f%.handoff}" &&
      [ "$(ws_doc_get world_id)" = "$(ar_manifest "${f%.handoff}" | ar_manifest_get world_id)" ] &&
      [ "$(ws_doc_get allowlist_sha256)" = "$(ws_accounts_sum "$(moved)/whitelist.json" "$(ws_doc_get world_id)")" ] &&
      [ "$(ws_doc_get operators_sha256)" = "$(ws_accounts_sum "$(moved)/ops.json" "$(ws_doc_get world_id)")" ] &&
      [ "$(ws_doc_get sign)|$(ws_doc_get sign_text)" = "5 200 -5|moving day" ] && [ "$(ws_doc_get from_mac)" = "$(ar_mac_id)" ] &&
      ar_manifest "${f%.handoff}" | grep -qF "$(cd "$(moved)" && shasum -a 256 world/level.dat | sed 's|  |  data/|')"
  ) || printf 'the handoff file does not fit the backup and the world; '
}
complete() { local bad; bad=$(unfinished); [ -z "$bad" ]; check $? "$1" "$bad"; }
# back: what is not as it should be when this Mac runs its world again.
back() {
  [ "$(state_now)" = ok:active ] || printf 'state %s; ' "$(state_now)"
  [ "$(places)" = "$DATA" ] && [ "$(tree_sum "$DATA")" = "$WORLD_SUM" ] || printf 'the world is not back as it was; '
  [ "$(handoffs)" = 0 ] || printf 'a handoff file is left; '
  [ "$(record_of world_id)" = "$TEST_WORLD_ID" ] || printf 'another world ID; '
}
is_back() { local bad; bad=$(back); [ -z "$bad" ]; check $? "$1" "$bad"; }
release() { # release FILE CODE WORLD: what make move-abort writes on the new Mac
  (
    PATH="$T/othermac:$PATH"
    cd "$WORK" && . scripts/server.sh && rm -f "${1:?}" &&
      printf 'attempt=%s\nworld_id=%s\nfrom_mac=%s\ncreated=%s\n' "$2" "$3" "$(ar_mac_id)" "$(ws_now)" | ws_write_release "$1"
  )
}

# --- 2.1 A whole move -----------------------------------------------------------------

everything() { printf '%s' "$(tree_sum "$MC_CONFIG_DIR")$(tree_sum "$(places)")$(tree_sum "$STORE")$(tree_sum "$AGENTS")$(containers "$PROJECT")"; }
whole() {
  local before n bad
  new_setup whole
  say "2.1 make move-out"
  before=$(everything)
  out DRY_RUN=1
  expect "DRY_RUN=1 lists what would happen" ok 'Dry run: nothing was changed'
  [ "$before" = "$(everything)" ]
  check $? "  and changes nothing"
  bad=""
  for n in "TO=" "TO=0123456789abcdef" "TO=${CODE%?}x" "SIGN=" "SIGN=1 2" "SIGN=a b c" "SIGN_TEXT="; do
    out "$n"
    says 'Usage' && [ "$RC" -ne 0 ] || bad="$bad [$n: $RC]"
  done
  [ -z "$bad" ] && [ ! -e "$S/proofs" ]
  check $? "A missing or mistyped code, sign, or text is refused at once" "$bad"

  out
  expect "make move-out finishes" ok 'move-out: done'
  complete "  the backup, the handoff file, and the shut-away world fit together"
  [ "$(cat "$S/proofs")" = "$(ls "$STORE" | grep 'pre-move.tar.gz$')|5 200 -5|moving day" ]
  check $? "  the proof got this backup, the sign, and its words"
  case "$(moved)" in "$DATA".moved-20[0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-"$CODE") n=0 ;; *) n=1 ;; esac
  check "$n" "  the folder is named .moved-<time>-<code>"
  [ -z "$(containers "$PROJECT")" ] && [ ! -e "$BS_FILE" ] && [ ! -e "$AGENTS/loaded" ]
  check $? "  the container and the schedule are gone"
  [ "$(stat -f %Lp "$MOVE")" = 700 ] && [ -z "$(find "$MOVE" -type f ! -perm 600)" ]
  check $? "  only you can read the move folder"
  ! grep -Eqi 'TestPlayer|11111111-1111|tester|test-old-mac' "$MOVE"/*.handoff "$REC"
  check $? "  the handoff file and the record name no player, user, or Mac"
  says 'make move-in FROM="tester@test-old-mac\.local:' && shows_print && says 'First turn on Remote Login'
  check $? "2.6 It prints the command for the new Mac, the fingerprint, and that Remote Login is off"
  [ "$(sed -n '1p' "$OPEN_LOG")" = -R ] && [ "$(sed 1d "$OPEN_LOG" | sort)" = "$(ls "$MOVE"/* | sort)" ]
  check $? "  it shows exactly the three files in Finder"
  mk up
  expect "make up refuses afterwards" refused 'may not run the world now'
  mk data-init
  expect "make data-init refuses" refused 'FAIL'
  mk restore BACKUP="$(ls "$STORE"/*pre-move.tar.gz)"
  expect "make restore refuses" refused 'may not run the world now'
  mk move-status
  says 'make move-in FROM=' && shows_print && says "Destination code:  $CODE" && ! says 'WARN  Remote Login'
  check $? "make move-status shows the command and the fingerprint again"
  export SSH_ON=1
  mk move-status
  says 'WARN  Remote Login is on'
  check $? "  and warns while Remote Login is on"
  unset SSH_ON
  before=$(everything)
  out
  expect "make move-out a second time has nothing to do" ok 'Done before'
  [ "$before" = "$(everything)" ] && [ "$(wc -l <"$S/proofs" | tr -d ' ')" = 1 ]
  check $? "  and changes nothing"
  out TO="$CODE2"
  expect "Another code is refused while this move is open" refused 'another destination code is open'
  rm -f "${MOVE:?}"/*.handoff
  mk move-status
  says 'The handoff file is not in the move folder'
  check $? "make move-status says when the handoff file is gone"
  printf 'x' >>"$(ls "$MOVE"/*.tar.gz)"
  out
  expect "A lost handoff file and a damaged copy are made again from the backup" ok 'move-out: done'
  complete "  complete again"
}

# --- An older release ---------------------------------------------------------------------

# The real scripts of every release before 0.1.1, after a move.
older() {
  local tag n=0 bad="" backup
  say "" && say "Older releases on the Mac that gave its world up"
  if ! old_releases_here "$ROOT"; then
    skip "The scripts of older releases refuse after the move" "Not all of these tags are in this clone: $OLD_RELEASES"
    return
  fi
  new_setup older
  out
  backup=$(ls "$STORE"/*pre-move.tar.gz)
  marked
  check $? "A complete marker file is in the place of the data folder"
  [ "$(stat -f %Lp "$DATA")" = 600 ] && grep -q '^note=This is not a world' "$DATA" && ! grep -Eqi 'TestPlayer|tester|test-old-mac|/' "$DATA"
  check $? "  it says what it is, and names no player, user, Mac, or folder"
  # All at the same time: each has a project of its own, and none may change anything.
  for tag in $OLD_RELEASES; do
    n=$((n + 1))
    (old_checkout "$ROOT" "$tag" "$S-old/$tag" "$PROJECT-$n" "$PORT" && old_opens "$S-old/$tag" "$PROJECT-$n" "$DATA" "$backup"
      echo "ended") >"$T/old.$tag" 2>&1 &
  done
  wait
  for tag in $OLD_RELEASES; do
    [ "$(cat "$T/old.$tag")" = ended ]
    check $? "$tag: make up, data-init, restore, and docker compose up open nothing" "$(tail -2 "$T/old.$tag" | tr '\n' ' ')"
  done
  complete "  the move is as it was"
  # Without the marker they do, so the cases above can fail.
  mv "$DATA" "$S/marker"
  make --no-print-directory -C "$S-old/v0.1.0" restore BACKUP="$backup" </dev/null >/dev/null 2>&1
  [ -f "$DATA/world/level.dat" ]
  check $? "(without the marker, make restore of v0.1.0 does put the old copy back)"
  out
  expect "With such a copy in the way, make move-out refuses" refused 'there more than once'
  mk move-cancel
  expect "  and move-cancel too" refused 'may already run it|there more than once'
  rm -rf "${DATA:?}"
  out
  expect "Without the marker, make move-out writes it again" ok 'Done before'
  marked
  check $? "  and it is complete"
  printf 'x' >>"$DATA"
  bad=$(shasum "$DATA")
  out
  expect "A damaged marker is not taken for one" refused 'in the place of the data folder'
  says 'Move that file aside' && [ "$bad" = "$(shasum "$DATA")" ]
  check $? "  it says what to do, and leaves the file alone"
  rm -f "${DATA:?}"
  out
  complete "  and then the move is complete again"
}

# --- Refused before anything is given up -----------------------------------------------------

# still NAME: this Mac runs its world as before, with nothing handed over.
still() {
  local bad
  bad=$(problems)
  [ "$(state_now)" = ok:active ] || bad="${bad}state $(state_now); "
  [ -d "$DATA" ] && [ -e "$BS_FILE" ] && [ -n "$(containers "$PROJECT")" ] || bad="${bad}something was given up; "
  [ -z "$bad" ]
  check $? "$1" "$bad"
}
early() {
  local s bad=""
  new_setup early
  say "" && say "A failure before the world is given up"
  mv "$STORE" "$STORE.away"
  out
  expect "A missing backup folder is refused before the server is stopped" refused 'MC_BACKUP_DIR folder does not exist'
  ! says 'Stop the server'
  check $? "  nothing was stopped"
  mv "$STORE.away" "$STORE"
  still "  nothing was given up"
  chmod 500 "$STORE"
  out
  expect "A read-only backup folder is refused" refused 'cannot be written'
  chmod 700 "$STORE"
  out SIGN_TEXT="other words"
  expect "A backup without the sign is not proven" refused 'not proven, so the world is not given up'
  says 'this Mac still runs its world'
  check $? "  it says that this Mac still runs its world"
  still "  nothing was given up"
  MEANWHILE="printf changed >>'$DATA/world/level.dat'" out
  expect "A world that changed after its backup is noticed" refused 'world changed after the backup'
  WORLD_SUM=$(tree_sum "$DATA")
  still "  nothing was given up"
  MEANWHILE="printf x >'$DATA/world/region/r.1.1.mca'" out
  expect "  also when only a new file appeared" refused 'world changed after the backup'
  WORLD_SUM=$(tree_sum "$DATA")
  MEANWHILE="docker rm $PROJECT-minecraft-1; docker run -d --name $PROJECT-other -v '$DATA:/data' --entrypoint sleep $IMAGE 60" out
  [ "$RC" -ne 0 ] && [ "$(state_now)" = ok:active ]
  check $? "A server container that is replaced during the move is noticed" "$(why)"
  out
  expect "Another container on the data folder is refused" refused 'Another running container|backup failed'
  docker rm -f "$PROJECT-other" >/dev/null 2>&1
  add_container
  lock_hold
  out
  expect "A second move command at the same time is refused" refused 'Another command is working with the world'
  ! lock_free
  check $? "  and leaves the lock of the first alone"
  lock_drop
  for s in creating setup-incomplete placing aborted; do
    case "$s" in
      creating) test_record "$WORK" creating ;;
      setup-incomplete) test_record "$WORK" setup-incomplete none "$CODE" ;;
      *) test_record "$WORK" "$s" "$TEST_WORLD_ID" "$CODE" ;;
    esac
    out
    [ "$RC" -ne 0 ] && says 'may not run the world now' || bad="$bad $s"
    mk move-cancel
    [ "$RC" -ne 0 ] || bad="$bad $s(cancel)"
  done
  [ -z "$bad" ]
  check $? "move-out and move-cancel refuse in the states of a new Mac" "$bad"
  rm -f "${REC:?}"
  out
  expect "move-out refuses without a record" refused 'no record that it may run a world'
  mk move-cancel
  expect "  and move-cancel too" refused 'no record that it may run a world'
  printf 'state=active\n' >"$REC"
  out
  expect "move-out refuses with a damaged record" refused 'cannot be used'
  mk move-cancel
  expect "  and move-cancel too" refused 'cannot be used'
  rm -f "${REC:?}"
  test_record "$WORK" active
  mv "$DATA" "$DATA.x"
  out
  expect "A missing world is refused" refused 'saved world of this Mac was not found'
  mv "$DATA.x" "$DATA"
  still "After all of these nothing was given up"
  out
  expect "  and the move still works" ok 'move-out: done'
}

# Small disk images stand in for full drives.
full() {
  local v
  new_setup full
  for v in backups settings; do
    mkdir "$T/vol-$v" && hdiutil create -quiet -size 3m -fs HFS+ -volname "mcms-$v" "$S/$v.dmg" &&
      hdiutil attach -quiet -nobrowse -mountpoint "$T/vol-$v" "$S/$v.dmg" || { fail "A small test disk is made"; return; }
  done
  sed -i '' "s|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=$T/vol-backups|" "$MC_CONFIG_DIR/.env"
  fill "$T/vol-backups"
  out
  expect "A full backup drive is refused before the server is stopped" refused 'Not enough free space in the backup folder|cannot be written'
  ! says 'Stop the server'
  check $? "  nothing was stopped"
  still "  nothing was given up"
  # The settings folder on a full disk: the backup is fine, but its copy is not.
  sed -i '' "s|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=$STORE|" "$MC_CONFIG_DIR/.env"
  cp -Rp "$MC_CONFIG_DIR/." "$T/vol-settings/" && export MC_CONFIG_DIR="$T/vol-settings"
  test_record "$WORK" active
  REC="$MC_CONFIG_DIR/world-state" MOVE="$MC_CONFIG_DIR/move"
  add_schedule
  fill "$T/vol-settings"
  out
  expect "No room for the copy in the move folder" refused 'could not be copied to the move folder'
  still "  nothing was given up"
  rm -f "${T:?}/vol-settings/filler"
  out
  expect "  with room again, the same command works" ok 'move-out: done'
  hdiutil detach -quiet -force "$T/vol-settings"
  hdiutil detach -quiet -force "$T/vol-backups"
}
fill() { # leaves about 80 KB
  dd if=/dev/zero of="$1/filler" bs=1024 count="$(($(df -Pk "$1" | awk 'NR == 2 { print $4 }') - 80))" 2>/dev/null
}

# --- Killed ---------------------------------------------------------------------------------

kill_at() { # kill_at WHERE COMMAND...: in:<function> or at:<number>
  case "$1" in in:*) export DIE_IN=${1#in:} ;; at:*) export DIE_AT=${1#at:} ;; esac
  shift
  "$@"
  unset DIE_IN DIE_AT
}

# killed NAME WHERE retry|cancel: kills move-out, checks the promises, and then
# finishes the move, for "cancel" after taking the world back first.
killed() {
  local name=$1 where=$2 how=$3 state bad
  new_setup "$name"
  kill_at "$where" out
  state=$(state_now)
  bad=$(problems)
  [ "$RC" -ne 0 ] || bad="${bad}it was not killed; "
  if [ "$state" != ok:active ]; then
    mk up
    [ "$RC" -ne 0 ] || bad="${bad}make up started; "
  fi
  if [ "$how" = cancel ] && [ "$state" != ok:handed-off ]; then
    mk move-cancel
    [ "$RC" -eq 0 ] || bad="${bad}cancel: $(why); "
    bad="$bad$(back)"
    [ -n "$(containers "$PROJECT")" ] || add_container
    [ -e "$BS_FILE" ] || add_schedule
  fi
  out
  [ "$RC" -eq 0 ] || bad="${bad}the same command: $(why); "
  bad="$bad$(unfinished)"
  printf '%s|%s|%s\n' "$where" "${state#ok:}" "$bad" >"$T/kill.$name"
  docker rm -f "$PROJECT-minecraft-1" >/dev/null 2>&1
  rm -rf "${S:?}"
}
# cancel_killed NAME WHERE: kills move-cancel after a handoff, then runs it again.
cancel_killed() {
  local name=$1 where=$2 state bad
  new_setup "$name"
  out
  release "$S/r" "$CODE" "$TEST_WORLD_ID"
  kill_at "$where" mk move-cancel RELEASE="$S/r"
  state=$(state_now)
  bad=$(problems)
  if [ "$state" = ok:active ]; then bad="$bad$(back)"; else
    # A released code never goes on, once the release file was accepted.
    if [ -e "$MOVE/mcms-$CODE.release" ]; then
      out
      [ "$RC" -ne 0 ] && says 'has given up this destination code' || bad="${bad}move-out went on: $(why); "
    fi
    mk move-cancel RELEASE="$S/r"
    [ "$RC" -eq 0 ] || bad="${bad}the same cancel: $(why); "
    bad="$bad$(back)"
  fi
  printf '%s|%s|%s\n' "$where" "${state#ok:}" "$bad" >"$T/kill.$name"
  rm -rf "${S:?}"
}

# --- 2.2 Cancel -------------------------------------------------------------------------------

cancel_before() {
  new_setup before
  say "" && say "2.2 make move-cancel"
  mk move-cancel
  expect "Without a move there is nothing to cancel" ok 'No move is open'
  kill_at in:mo_remove_schedule out
  [ "$(state_now)" = ok:retired ] && [ -n "$(moved)" ]
  check $? "(a move that stopped after the world was shut away)"
  mk up
  expect "This Mac is blocked now" refused 'may not run the world now'
  mk move-cancel
  expect "Before the handoff, move-cancel alone is enough" ok 'move-cancel: done'
  is_back "  the world is back, unchanged, with its ID"
  add_container
  kill_at in:mo_rename out
  # Somebody starts a server on it by hand.
  printf 'played on\n' >>"$DATA/world/level.dat"
  WORLD_SUM=$(tree_sum "$DATA")
  out
  expect "A world that was played on after its backup is not handed over by a retry" refused 'holds exactly the world'
  [ "$(handoffs)" = 0 ] && [ "$(state_now)" = ok:retired ] && says "make move-cancel"
  check $? "  no handoff file, still blocked, and it names make move-cancel"
  mk move-cancel
  expect "  cancel, and" ok 'move-cancel: done'
  [ -n "$(containers "$PROJECT")" ] || add_container
  out
  expect "  the same code works with a fresh backup" ok 'move-out: done'
  complete "  complete, with the newest world"
}

cancel_after() {
  local rel
  new_setup after
  out
  mk move-cancel
  expect "After the handoff, move-cancel alone is refused" refused 'the new Mac may already run it'
  says 'make move-abort'
  check $? "  it names make move-abort"
  complete "  nothing changed"
  rel="$S/mcms-$CODE.release"
  bad_release() { # bad_release NAME PATTERN
    local before
    before=$(everything)
    mk move-cancel RELEASE="$rel"
    [ "$RC" -ne 0 ] && says "$2" && [ "$before" = "$(everything)" ]
    check $? "$1 is refused, and nothing changed" "$(why)"
  }
  bad_release "A release file that is not there" 'release file cannot be used'
  release "$rel" "$CODE2" none
  bad_release "A release file for another attempt" 'for another move'
  release "$rel" "$CODE" 22222222222222222222222222222222
  bad_release "A release file for another world" 'for another world'
  release "$rel" "$CODE" "$TEST_WORLD_ID"
  cp "$rel" "$S/good"
  sed -i '' '$d' "$rel"
  bad_release "A cut-off release file" 'release file cannot be used'
  sed "s/^created=.*/created=2020-01-01T00:00:00Z/" "$S/good" >"$rel"
  bad_release "A changed release file" 'release file cannot be used'
  : >"$rel"
  bad_release "An empty release file" 'release file cannot be used'
  cp "$(ls "$MOVE"/*.handoff)" "$rel"
  bad_release "The handoff file in its place" 'release file cannot be used'
  (cd "$WORK" && . scripts/server.sh && ar_mac_id) >"$S/own"
  sed -e '/^sum=/d' -e "s/^from_mac=.*/from_mac=$(cat "$S/own")/" "$S/good" | seal >"$rel"
  bad_release "A release file from this same Mac" 'not written by another Mac'
  cp "$S/good" "$rel"
  mk move-cancel RELEASE="$rel"
  expect "With the right release file, this Mac takes the world back" ok 'move-cancel: done'
  is_back "  active, the world unchanged, and no handoff file"
  add_container
  add_schedule
  out
  expect "The released code is never used again" refused 'has given up this destination code'
  is_back "  nothing was given up"
  mk move-cancel RELEASE="$rel"
  expect "Cancelling twice changes nothing" ok 'No move is open'
  CODE=$CODE2
  out
  expect "A new code works" ok 'move-out: done'
  complete "  complete"
}

# --- Other commands at the same time ---------------------------------------------------------------

# What another Terminal window, an older release, or a copy of the settings does
# while the move runs, or before the same command finishes it.
meanwhile() {
  local backup copy
  new_setup meanwhile
  say "" && say "Other commands at the same time"
  mk backup
  backup=$(ls "$STORE"/*manual.tar.gz)
  copy="$S/copy"
  cp -Rp "$MC_CONFIG_DIR" "$copy"
  printf '1\n' >"$MC_CONFIG_DIR/.world-lock"
  MEANWHILE="make -C '$WORK' restore BACKUP='$backup' >'$S/restore' 2>&1; make -C '$WORK' up >'$S/up' 2>&1; make -C '$WORK' move-cancel >'$S/cancel' 2>&1; true" out
  expect "A lock file with the number of another running program stops nothing" ok 'move-out: done'
  complete "  the move is complete"
  grep -q 'Another command is working with the world' "$S/restore"
  check $? "make restore during the move is refused" "$(tail -3 "$S/restore" | tr '\n' ' ')"
  grep -q 'Another command is working with the world' "$S/up" && ! grep -q 'PASS  Started' "$S/up"
  check $? "make up during the move starts nothing" "$(tail -3 "$S/up" | tr '\n' ' ')"
  grep -q 'Another command is working with the world' "$S/cancel"
  check $? "make move-cancel during the move is refused"

  (
    export MC_CONFIG_DIR="$copy"
    mk up
    expect "A copy of the settings folder from before the move: make up refuses" refused 'written for another settings folder'
    mk restore BACKUP="$backup"
    expect "  make restore refuses" refused 'written for another settings folder'
    mk data-init
    expect "  make data-init refuses" refused 'written for another settings folder'
    mk world-claim
    expect "  make world-claim refuses" refused 'written for another settings folder'
    out
    expect "  make move-out refuses" refused 'written for another settings folder'
  )
  complete "  the move is as it was"
  # The record of before the move, put back in its own folder, as Time Machine would.
  cp "$copy/world-state" "$REC"
  mk up
  expect "The record from before the move, put back by hand: make up refuses" refused 'world that was here moved to another Mac'
  mk restore BACKUP="$backup"
  expect "  make restore refuses" refused 'world that was here moved to another Mac'
  mk data-init
  expect "  make data-init refuses" refused 'world that was here moved to another Mac'
  marked && [ "$(places)" = "$(moved)" ]
  check $? "  the marker and the shut-away world are as they were"

  # Until the folder is renamed, a release that does not know the lock can still
  # start a server on the world.
  new_setup late
  kill_at in:mo_rename out
  MEANWHILE="printf 'played on' >>'$DATA/world/level.dat'" out
  expect "A world that changes during the proof of a retry is not handed over" refused 'nothing was handed over'
  [ "$(handoffs)" = 0 ] && [ "$(state_now)" = ok:retired ] && says 'make move-cancel'
  check $? "  no handoff file, still blocked, and it names make move-cancel"
  WORLD_SUM=$(tree_sum "$(moved)")
  mk move-cancel
  is_back "  move-cancel takes back the newest world"
  add_container
  kill_at in:mo_rename out
  MEANWHILE="docker run -d --name $PROJECT-other -v '$DATA:/data' --entrypoint sleep $IMAGE 60 >/dev/null" out
  expect "A container that uses the world by then stops the move" refused 'Another running container uses this data folder'
  [ "$(handoffs)" = 0 ]
  check $? "  no handoff file"
  docker rm -f "$PROJECT-other" >/dev/null 2>&1
  out
  expect "  without it, the same command finishes" ok 'move-out: done'
  complete "  complete"
}

# --- The schedule --------------------------------------------------------------------------------

schedule() {
  new_setup sched
  mkdir "$S/another"
  (export MC_CONFIG_DIR="$S/another" && add_schedule)
  out
  expect "The backup schedule of another settings folder stays" ok 'belongs to another settings folder'
  [ -e "$BS_FILE" ] && [ -e "$AGENTS/loaded" ]
  check $? "  it is still installed"
  new_setup sched2
  BOOTOUT_FAILS=1 out
  expect "A schedule that cannot be removed stops the move" refused 'schedule could not be removed'
  [ "$(handoffs)" = 0 ] && [ "$(state_now)" = ok:retired ] && [ "$(record_of step)" = remove-schedule ]
  check $? "  no handoff file, blocked, and the record names the step"
  out
  expect "  the same command finishes" ok 'move-out: done'
  complete "  complete"
}

# --- With a real server ------------------------------------------------------------------------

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
rcon() { docker exec "$PROJECT-minecraft-1" rcon-cli "$@" 2>&1; }
boot_group() {
  local rel world
  new_setup boot
  say "" && say "With a real test server on port $PORT"
  mv "$WORK/scripts/restore-test.real" "$WORK/scripts/restore-test.sh" && chmod +x "$WORK/scripts/restore-test.sh"
  docker rm "$PROJECT-minecraft-1" >/dev/null
  rm -rf "${DATA:?}" "${REC:?}"
  OUT=$(printf 'new world\n' | make --no-print-directory -C "$WORK" data-init 2>&1)
  RC=$?
  expect "A first world is made" ok 'data-init: done'
  [ "$RC" -eq 0 ] || return
  mk up
  expect "It starts" ok '^ready: '
  rcon 'forceload add 5 -5' >/dev/null
  rcon 'setblock 5 200 -5 minecraft:oak_sign{front_text:{messages:["moving day","","",""]}}' >/dev/null
  world=$(record_of world_id)
  out SIGN_TEXT="other words"
  expect "With other words than on the sign, the proof fails" refused 'not proven, so the world is not given up'
  [ "$(state_now)" = ok:active ] && [ -d "$DATA" ] && [ "$(handoffs)" = 0 ]
  check $? "  this Mac still runs its world"
  mk up
  expect "  and starts it again" ok '^ready: '
  out
  expect "make move-out stops the running server and finishes" ok 'move-out: done'
  says 'log of this stop shows the world save' && says 'Sign at 5 200 -5 .*moving day'
  check $? "  the world was saved, and the sign was read in the isolated server"
  WORLD_SUM=$(tree_sum "$(moved)")
  complete "  the backup, the handoff file, and the shut-away world fit together"
  mk up
  expect "make up refuses" refused 'may not run the world now'
  out
  expect "A second run has nothing to do" ok 'Done before'
  rel="$S/mcms-$CODE.release"
  release "$rel" "$CODE" "$world"
  mk move-cancel RELEASE="$rel"
  expect "The release file of the new Mac gives the world back" ok 'move-cancel: done'
  mk up
  expect "  it starts" ok '^ready: '
  rcon 'forceload add 5 -5' >/dev/null
  sleep 3
  rcon 'data get block 5 200 -5 front_text.messages' | grep -q 'moving day'
  check $? "  and the sign is there"
  mk stop
}

# --- Run ------------------------------------------------------------------------------------------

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

quick() {
  group whole whole
  group early early
  group before cancel_before
  group after cancel_after
  group older older
  group full full
  group sched schedule
  group meanwhile meanwhile
  # The numbers of the commands of an undisturbed move, and of a cancel after it.
  counts() {
    new_setup count
    COUNT="$T/count.out" out
    release "$S/r" "$CODE" "$TEST_WORLD_ID"
    COUNT="$T/count.cancel" mk move-cancel RELEASE="$S/r"
  }
  group counts counts
  gather whole older early meanwhile full before after sched counts

  # Where to kill: before the first command of each function that gives something
  # up, and at points spread evenly over everything from the first change of the
  # record on.
  printf '\nKilled (kill -9) at every step, then the same command again\n' | tee -a "$RESULT"
  spread() { # spread FILE LAST-FUNCTION POINTS
    local first last i
    first=$(awk '$2 == "ws_update" { print $1; exit }' "$1" 2>/dev/null)
    last=$(awk -v f="$2" '$2 == f { n = $1 } END { print n }' "$1" 2>/dev/null)
    [ "${first:-0}" -gt 0 ] && [ "${last:-0}" -gt "$first" ] || return 1
    for i in $(seq 0 $(($3 - 1))); do printf 'at:%s ' "$((first + (last - first) * i / ($3 - 1)))"; done
  }
  at_cancel=""
  if ! at_out=$(spread "$T/count.out" mo_hand_off 24) || ! at_cancel=$(spread "$T/count.cancel" mo_cancel 12); then
    printf 'FAIL  The commands of a move are counted\n' | tee -a "$RESULT"
  fi
  n=0
  start_kill() { # start_kill FUNCTION WHERE [HOW]
    n=$((n + 1))
    group "k$n" "$1" "k$n" "$2" "${3:-}"
    printf '%s\n' "$1" >"$T/kind.k$n"
    # Six at a time, so that the Mac stays usable.
    [ $((n % 6)) -ne 0 ] || wait
  }
  for where in in:mo_server in:mo_prove in:mo_fill_folder in:mo_remove_container in:mo_rename in:mo_mark in:ws_write_marker in:mo_unchanged in:mo_remove_schedule in:mo_hand_off in:ws_write_handoff in:mo_finish $at_out; do
    if [ $((n % 2)) -eq 0 ]; then start_kill killed "$where" retry; else start_kill killed "$where" cancel; fi
  done
  for where in in:ws_remove_marker $at_cancel; do start_kill cancel_killed "$where"; done
  wait
  LOG="$T/log.kills"
  : >"$LOG"
  for i in $(seq 1 "$n"); do
    what=move-out
    [ "$(cat "$T/kind.k$i")" = killed ] || what=move-cancel
    where="" state="" bad="no result"
    [ ! -s "$T/kill.k$i" ] || IFS='|' read -r where state bad <"$T/kill.k$i"
    where=$(printf '%s' "$where" | sed 's/^in:/before /; s/^at:/before command /')
    [ -z "$bad" ]
    check $? "$what killed $where, left $state: one world, one Mac at most, and it finishes" "$bad"
  done
  show "$LOG"
}
[ "$QUICK" -eq 0 ] || quick

LOG="$T/log.boot0"
: >"$LOG"
blocker=""
[ "$BOOT" -eq 0 ] || boot_lock || blocker="Another suite's test server did not end in time."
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
[ "$(real_agent_sum)" = "$REAL_AGENT_BEFORE" ]
check $? "Your backup schedule is as it was"
! grep -Eq '/Users/|IOPlatformUUID|TestPlayer' "$RESULT"
check $? "The results name no home folder and no player"
show "$LOG"
finish
